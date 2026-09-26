#!/bin/bash

# O hub pode entregar um ambiente com MEDIA_PATH reduzido (o runner herda o env do
# container) — sem isto, date/curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
# ============================================================
# jellyfin-refresh.sh — command do hub-executor (flavor STACK=jellyfin)
#
# Mantem o Jellyfin sincronizado com o Sonarr. O Jellyfin NAO watcheia o
# filesystem e NAO remove item cujo file sumiu (scan so adiciona/updates —
# item orfao vira fantasma). Este command cobre os dois sentidos:
#   Download/Upgrade   -> file importado/movido p/ /animes: refresh da lib
#   SeriesDelete       -> series removida do Sonarr: apaga o item no Jellyfin
#                         (match por TVDB id) e restarts o Sonarr (bug #8770)
#   EpisodeFileDelete  -> episode removido: apaga o item (match por Path)
#
# Antes era CustomScript direto no Sonarr; agora o hub delivery o event e este
# command decide pelo campo `event`. O MESMO command assina os tres topics
# (media.imported, series.removed e file.removed) — o fan-out que era do
# script virou fan-out do hub.
#
# Input: EVENT_HUB_EVENT (JSON) com event, titulo, tvdb_id e path.
# APIs por env (nunca fixas no codigo; nada de /config/config.xml):
#   JELLYFIN_URL (default http://jellyfin:8096), JELLYFIN_API_KEY,
#   SONARR_URL, SONARR_API_KEY (so no SeriesDelete, p/ o restart).
# Output: stdout/stderr (o hub guarda em tentativas.output). Sem background.
# Exit 0 em success E no no-op (item nao found = nada a fazer);
# != 0 so em error real (HTTP nao-2xx, env faltando).
# ============================================================
set -u

JELLYFIN_URL="${JELLYFIN_URL:-http://jellyfin:8096}"
BASE="${JELLYFIN_URL%/}"
JELLYFIN_API_KEY="${JELLYFIN_API_KEY:?JELLYFIN_API_KEY nao definido}"
AUTH="Authorization: MediaBrowser Token=\"${JELLYFIN_API_KEY}\""

# builtin do bash para o timestamp: sem subprocess e sem depender de `date`.
log() { printf '%(%F %T)T %s\n' -1 "$*"; }

ok_code() {
  case "$1" in
    2[0-9][0-9]) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- event ----------
EVENT_JSON="${EVENT_HUB_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "sem EVENT_HUB_EVENT — nada a fazer"
  exit 2
fi
EVENT=$(printf '%s' "$EVENT_JSON" | jq -r '.event // empty' 2>/dev/null)
TITLE=$(printf '%s' "$EVENT_JSON" | jq -r '.title // "?"' 2>/dev/null)
TVDB=$(printf '%s' "$EVENT_JSON" | jq -r '.tvdb_id // empty' 2>/dev/null)
MEDIA_PATH=$(printf '%s' "$EVENT_JSON" | jq -r '.path // empty' 2>/dev/null)

# ---------- HTTP do Jellyfin ----------
# jf_call <method> <path> [data]: corpo em JF_BODY, codigo HTTP em JF_CODE.
JF_CODE=""
JF_BODY=""
jf_call() {
  local method="$1" path="$2" data="${3:-}" out code
  if [ "$method" = "GET" ]; then
    out=$(curl -s -w $'\n%{http_code}' --max-time 30 -H "$AUTH" \
          "$BASE$path" 2>/dev/null || printf '\n000')
  elif [ -n "$data" ]; then
    out=$(curl -s -w $'\n%{http_code}' --max-time 30 -X "$method" -H "$AUTH" \
          -H 'Content-Type: application/json' -d "$data" \
          "$BASE$path" 2>/dev/null || printf '\n000')
  else
    out=$(curl -s -w $'\n%{http_code}' --max-time 30 -X "$method" -H "$AUTH" \
          "$BASE$path" 2>/dev/null || printf '\n000')
  fi
  code="${out##*$'\n'}"   # ultima linha, sem depender de `tail`
  [ -n "$code" ] || code=000
  JF_CODE="$code"
  JF_BODY="${out%$'\n'*}"   # tudo menos a ultima linha, sem depender de `sed`
  # Resposta fora do 2xx some sem explicacao no log (so o codigo aparecia). O corpo do
  # Jellyfin costuma dizer o motivo — em 17/09 um 500 so foi entendido porque o log do
  # container dizia "SQLite Error 11: database disk image is malformed". Uma linha aqui
  # poupa arqueologia depois.
  case "$code" in
    2*) ;;
    *) log "  jf_call $method $path -> HTTP $code: $(printf '%s' "$JF_BODY" | tr '\n' ' ' | cut -c1-200)" ;;
  esac
}

# ---------- restart do Sonarr (bug #8770) ----------
# POST /system/shutdown restarts o app por dentro (o s6 do container sobe de
# new em ~5s) e limpa o CACHE EM MEMORIA de tracked downloads: sem isso, um
# re-grab cujo hash JA foi importado nasce com stage=Imported e nunca importa.
# So faz sentido no SeriesDelete (o ciclo delete->re-adicionar->find e o
# gatilho). Best-effort: o shutdown responde e derruba a conexao, entao o
# codigo nao e confiavel — error real aqui e so env faltando.
sonarr_restart() {  # sonarr_restart <titulo>
  local titulo="$1" code
  if [ -z "${SONARR_URL:-}" ] || [ -z "${SONARR_API_KEY:-}" ]; then
    log "sonarr_restart series=$titulo sem SONARR_URL/SONARR_API_KEY"
    return 1
  fi
  log "sonarr_restart series=$titulo disparado (cache de tracked downloads)"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST \
    -H "X-Api-Key: ${SONARR_API_KEY}" \
    "${SONARR_URL%/}/api/v3/system/shutdown" 2>/dev/null || echo 000)
  log "sonarr_restart series=$titulo shutdown_http=$code"
  return 0
}

case "$EVENT" in
  Download|Upgrade)
    # import concluido (file ja movido pra /animes) -> refresh na hora;
    # atraso curto garante que o rename/move terminou no disco
    sleep 2
    jf_call POST "/Library/Refresh"
    if ok_code "$JF_CODE"; then
      log "event=$EVENT series=$TITLE refresh_http=$JF_CODE"
      exit 0
    fi
    log "event=$EVENT series=$TITLE refresh_http=$JF_CODE (error)"
    exit 1
    ;;
  SeriesDelete)
    if [ -n "$TVDB" ]; then
      # Fields=ProviderIds + validacao do id no cliente: o AnyProviderIdEquals do Jellyfin
      # ignora filtro que nao casa e devolve a biblioteca INTEIRA — pegar .Items[0] sem
      # conferir apagava a serie errada (aconteceu no e2e: tvdb sintetico 12345 mirou a
      # primeira serie da biblioteca). Sem match real = nada a fazer.
      jf_call GET "/Items?Recursive=true&IncludeItemTypes=Series&Fields=ProviderIds&AnyProviderIdEquals=tvdb%3A${TVDB}"
      if ! ok_code "$JF_CODE"; then
        log "event=SeriesDelete series=$TITLE tvdb=$TVDB busca_http=$JF_CODE (error)"
        exit 1
      fi
      id=$(printf '%s' "$JF_BODY" | jq -r --arg t "$TVDB" \
             '[ .Items[]? | select((.ProviderIds.Tvdb // "") == $t) | .Id ] | first // empty' 2>/dev/null)
      if [ -n "$id" ]; then
        # NAO apagar pelo Jellyfin. `DELETE /Items/{id}` apaga os ARQUIVOS do item e
        # IGNORA o `deleteFromFileSystem=false` (provado em 17/09: item de teste apagado
        # com o flag em false levou o .mkv e a pasta junto — foi assim que a pasta de
        # 9,7 GB do Kijin sumiu no e2e). O event do Sonarr nao diz se os arquivos foram
        # apagados (`deleteFiles` nao esta no contrato), entao apagar daqui e' aposta:
        # se o usuario removeu a serie mas ficou com os arquivos, a midia some.
        # Serie "missing" no Jellyfin e' reversivel; arquivo apagado nao e'.
        log "event=SeriesDelete series=$TITLE tvdb=$TVDB found=$id acao=nenhuma (a API apaga arquivos; nao removemos daqui)"
      else
        log "event=SeriesDelete series=$TITLE tvdb=$TVDB nao_found_no_jellyfin"
      fi
    else
      log "event=SeriesDelete series=$TITLE sem_tvdbid"
    fi
    # limpa o cache de tracked downloads (bug #8770): o proximo re-add/busca
    # do mesmo release re-importa em vez de nascer morto na queue
    sonarr_restart "$TITLE" || exit 1
    exit 0
    ;;
  EpisodeFileDelete)
    if [ -z "$MEDIA_PATH" ]; then
      log "event=EpisodeFileDelete series=$TITLE sem_path"
      exit 0
    fi
    jf_call GET "/Items?Recursive=true&IncludeItemTypes=Episode&Fields=Path&Limit=1000"
    if ! ok_code "$JF_CODE"; then
      log "event=EpisodeFileDelete series=$TITLE busca_http=$JF_CODE (error)"
      exit 1
    fi
    ids=$(printf '%s' "$JF_BODY" \
      | jq -r --arg p "$MEDIA_PATH" '.Items[] | select(.Path == $p) | .Id' 2>/dev/null)
    if [ -z "$ids" ]; then
      log "event=EpisodeFileDelete series=$TITLE nao_found: $MEDIA_PATH"
      exit 0
    fi
    for id in $ids; do
      # Aqui o match e' por MEDIA_PATH exato, e o Sonarr ja' removeu o arquivo — entao isto e'
      # so limpeza do registro. Sem o `deleteFromFileSystem=false`: a API ignora esse
      # parametro (apaga o caminho do item), entao mante-lo dava falsa sensacao de seguranca.
      jf_call DELETE "/Items/$id"
      if ok_code "$JF_CODE"; then
        log "event=EpisodeFileDelete series=$TITLE deleted=$id http=$JF_CODE"
      else
        log "event=EpisodeFileDelete series=$TITLE deleted=$id http=$JF_CODE (error)"
        exit 1
      fi
    done
    exit 0
    ;;
  Test)
    jf_call POST "/Library/Refresh"
    if ok_code "$JF_CODE"; then
      log "event=Test refresh_http=$JF_CODE"
      exit 0
    fi
    log "event=Test refresh_http=$JF_CODE (error)"
    exit 1
    ;;
  *)
    log "event unknown: ${EVENT:-empty} (nada a fazer)"
    exit 0
    ;;
esac
