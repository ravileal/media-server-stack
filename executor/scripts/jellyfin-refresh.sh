#!/bin/bash
# ============================================================
# jellyfin-refresh.sh — comando do bus-executor (flavor STACK=jellyfin)
#
# Mantem o Jellyfin sincronizado com o Sonarr. O Jellyfin NAO watcheia o
# filesystem e NAO remove item cujo arquivo sumiu (scan so adiciona/atualiza —
# item orfao vira fantasma). Este comando cobre os dois sentidos:
#   Download/Upgrade   -> arquivo importado/movido p/ /animes: refresh da lib
#   SeriesDelete       -> serie removida do Sonarr: apaga o item no Jellyfin
#                         (match por TVDB id) e reinicia o Sonarr (bug #8770)
#   EpisodeFileDelete  -> episodio removido: apaga o item (match por Path)
#
# Antes era CustomScript direto no Sonarr; agora o hub entrega o evento e este
# comando decide pelo campo `evento`. O MESMO comando assina os tres topicos
# (midia.importada, serie.removida e arquivo.removido) — o fan-out que era do
# script virou fan-out do hub.
#
# Entrada: WEBHOOK_BUS_EVENTO (JSON) com evento, titulo, tvdb_id e caminho.
# APIs por env (nunca fixas no codigo; nada de /config/config.xml):
#   JELLYFIN_URL (default http://jellyfin:8096), JELLYFIN_API_KEY,
#   SONARR_URL, SONARR_API_KEY (so no SeriesDelete, p/ o restart).
# Saida: stdout/stderr (o hub guarda em tentativas.saida). Sem background.
# Exit 0 em sucesso E no no-op (item nao encontrado = nada a fazer);
# != 0 so em erro real (HTTP nao-2xx, env faltando).
# ============================================================
set -u

JELLYFIN_URL="${JELLYFIN_URL:-http://jellyfin:8096}"
BASE="${JELLYFIN_URL%/}"
JELLYFIN_API_KEY="${JELLYFIN_API_KEY:?JELLYFIN_API_KEY nao definido}"
AUTH="X-Emby-Token: ${JELLYFIN_API_KEY}"

log() { echo "$(date '+%F %T') $*"; }

ok_code() {
  case "$1" in
    2[0-9][0-9]) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- evento ----------
EVENTO_JSON="${WEBHOOK_BUS_EVENTO:-}"
if [ -z "$EVENTO_JSON" ]; then
  log "sem WEBHOOK_BUS_EVENTO — nada a fazer"
  exit 2
fi
EVENTO=$(printf '%s' "$EVENTO_JSON" | jq -r '.evento // empty' 2>/dev/null)
TITULO=$(printf '%s' "$EVENTO_JSON" | jq -r '.titulo // "?"' 2>/dev/null)
TVDB=$(printf '%s' "$EVENTO_JSON" | jq -r '.tvdb_id // empty' 2>/dev/null)
CAMINHO=$(printf '%s' "$EVENTO_JSON" | jq -r '.caminho // empty' 2>/dev/null)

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
  code=$(printf '%s' "$out" | tail -n1)
  [ -n "$code" ] || code=000
  JF_CODE="$code"
  JF_BODY=$(printf '%s' "$out" | sed '$d')
}

# ---------- restart do Sonarr (bug #8770) ----------
# POST /system/shutdown reinicia o app por dentro (o s6 do container sobe de
# novo em ~5s) e limpa o CACHE EM MEMORIA de tracked downloads: sem isso, um
# re-grab cujo hash JA foi importado nasce com stage=Imported e nunca importa.
# So faz sentido no SeriesDelete (o ciclo deletar->re-adicionar->buscar e o
# gatilho). Best-effort: o shutdown responde e derruba a conexao, entao o
# codigo nao e confiavel — erro real aqui e so env faltando.
sonarr_restart() {  # sonarr_restart <titulo>
  local titulo="$1" code
  if [ -z "${SONARR_URL:-}" ] || [ -z "${SONARR_API_KEY:-}" ]; then
    log "sonarr_restart serie=$titulo sem SONARR_URL/SONARR_API_KEY"
    return 1
  fi
  log "sonarr_restart serie=$titulo disparado (cache de tracked downloads)"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST \
    -H "X-Api-Key: ${SONARR_API_KEY}" \
    "${SONARR_URL%/}/api/v3/system/shutdown" 2>/dev/null || echo 000)
  log "sonarr_restart serie=$titulo shutdown_http=$code"
  return 0
}

case "$EVENTO" in
  Download|Upgrade)
    # import concluido (arquivo ja movido pra /animes) -> refresh na hora;
    # atraso curto garante que o rename/move terminou no disco
    sleep 2
    jf_call POST "/Library/Refresh"
    if ok_code "$JF_CODE"; then
      log "evento=$EVENTO serie=$TITULO refresh_http=$JF_CODE"
      exit 0
    fi
    log "evento=$EVENTO serie=$TITULO refresh_http=$JF_CODE (erro)"
    exit 1
    ;;
  SeriesDelete)
    if [ -n "$TVDB" ]; then
      jf_call GET "/Items?Recursive=true&IncludeItemTypes=Series&AnyProviderIdEquals=tvdb%3A${TVDB}"
      if ! ok_code "$JF_CODE"; then
        log "evento=SeriesDelete serie=$TITULO tvdb=$TVDB busca_http=$JF_CODE (erro)"
        exit 1
      fi
      id=$(printf '%s' "$JF_BODY" | jq -r '.Items[0].Id // empty' 2>/dev/null)
      if [ -n "$id" ]; then
        jf_call DELETE "/Items/$id?deleteFromFileSystem=false"
        if ok_code "$JF_CODE"; then
          log "evento=SeriesDelete serie=$TITULO tvdb=$TVDB deleted=$id http=$JF_CODE"
        else
          log "evento=SeriesDelete serie=$TITULO tvdb=$TVDB deleted=$id http=$JF_CODE (erro)"
          exit 1
        fi
      else
        log "evento=SeriesDelete serie=$TITULO tvdb=$TVDB nao_encontrado_no_jellyfin"
      fi
    else
      log "evento=SeriesDelete serie=$TITULO sem_tvdbid"
    fi
    # limpa o cache de tracked downloads (bug #8770): o proximo re-add/busca
    # do mesmo release re-importa em vez de nascer morto na fila
    sonarr_restart "$TITULO" || exit 1
    exit 0
    ;;
  EpisodeFileDelete)
    if [ -z "$CAMINHO" ]; then
      log "evento=EpisodeFileDelete serie=$TITULO sem_path"
      exit 0
    fi
    jf_call GET "/Items?Recursive=true&IncludeItemTypes=Episode&Fields=Path&Limit=1000"
    if ! ok_code "$JF_CODE"; then
      log "evento=EpisodeFileDelete serie=$TITULO busca_http=$JF_CODE (erro)"
      exit 1
    fi
    ids=$(printf '%s' "$JF_BODY" \
      | jq -r --arg p "$CAMINHO" '.Items[] | select(.Path == $p) | .Id' 2>/dev/null)
    if [ -z "$ids" ]; then
      log "evento=EpisodeFileDelete serie=$TITULO nao_encontrado: $CAMINHO"
      exit 0
    fi
    for id in $ids; do
      jf_call DELETE "/Items/$id?deleteFromFileSystem=false"
      if ok_code "$JF_CODE"; then
        log "evento=EpisodeFileDelete serie=$TITULO deleted=$id http=$JF_CODE"
      else
        log "evento=EpisodeFileDelete serie=$TITULO deleted=$id http=$JF_CODE (erro)"
        exit 1
      fi
    done
    exit 0
    ;;
  Test)
    jf_call POST "/Library/Refresh"
    if ok_code "$JF_CODE"; then
      log "evento=Test refresh_http=$JF_CODE"
      exit 0
    fi
    log "evento=Test refresh_http=$JF_CODE (erro)"
    exit 1
    ;;
  *)
    log "evento desconhecido: ${EVENTO:-vazio} (nada a fazer)"
    exit 0
    ;;
esac
