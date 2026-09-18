#!/bin/bash

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, date/curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
# ============================================================
# progressive-import.sh — command do bus-executor
#
# Importa os episodes de um SEASON PACK conforme cada file termina de
# baixar — pra assistir o ep 1 sem esperar o pack inteiro. A cada INTERVALO
# olha a queue do Sonarr DAQUELA series; para cada pack (torrent com varios eps),
# pega os files 100% baixados (bytesCompleted == length) e manda um
# ManualImport (API v3) so dos que ainda nao estao na biblioteca
# (filterExistingFiles=true). O downloadId vai junto, entao quando o pack
# completar o Sonarr entende que aqueles eps ja foram importados — nao vira
# "import falhou" nem re-importa. O import pede importMode=hardlink: mover
# tiraria o file do torrent em andamento.
#
# Input: WEBHOOK_BUS_EVENT (JSON) com titulo, series_id e, se houver,
#        download_id/tvdb_id.
# Output: importa os eps que ja terminaram e PUBLICA um Download por ep no hub
#         (media.imported), porque o ManualImport do Sonarr nao emite webhook —
#         sem isso o ep entra na biblioteca e nunca e traduzido.
# APIs por env (nunca fixas no codigo):
#   SONARR_URL, SONARR_API_KEY, TRANSMISSION_URL,
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth).
# Output: stdout/stderr (o hub guarda em tentativas.output). Sem log em file.
# Sincrono: sem background, sem lock — o container morre quando o command
# retorna e o timeout_ms do subscriber cobre a espera. Exit 0 em success/no-op;
# != 0 em failure de configuracao.
#
# Env opcional:
#   IMPORT_PROGRESSIVO_INTERVALO=60  segundos entre checagens
#   IMPORT_PROGRESSIVO_MAX_CICLOS=720 limite de ciclos
#   IMPORT_PROGRESSIVO_TIMEOUT=280   teto de relogio (s) pra sair 0 antes do
#                                    timeout_ms do subscriber (300000 ms)
# ============================================================
set -u

SONARR_URL="${SONARR_URL:?SONARR_URL nao definido}"
SONARR_API_KEY="${SONARR_API_KEY:?SONARR_API_KEY nao definido}"
TRANSMISSION_URL="${TRANSMISSION_URL:?TRANSMISSION_URL nao definido}"
INTERVALO="${IMPORT_PROGRESSIVO_INTERVALO:-60}"
MAX_CICLOS="${IMPORT_PROGRESSIVO_MAX_CICLOS:-720}"
DEADLINE="${IMPORT_PROGRESSIVO_TIMEOUT:-280}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*"; }

# ---------- event ----------
EVENT_JSON="${WEBHOOK_BUS_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "sem WEBHOOK_BUS_EVENT — nada a fazer"
  exit 2
fi
SID=$(printf '%s' "$EVENT_JSON" | jq -r '.series_id // empty' 2>/dev/null)
TITLE=$(printf '%s' "$EVENT_JSON" | jq -r '.title // "?"' 2>/dev/null)
DOWNLOAD_ID=$(printf '%s' "$EVENT_JSON" | jq -r '.download_id // empty' 2>/dev/null)
TVDB_ID=$(printf '%s' "$EVENT_JSON" | jq -r '.tvdb_id // empty' 2>/dev/null)
# hub de events — para onde publicamos o Download dos eps importados daqui (ver publica_importados)
BUS_URL="${BUS_URL:-http://bus:8095}"

[ -n "$SID" ] || { log "sem series_id no event — nada a fazer"; exit 0; }

# ---------- RPC do Transmission (handshake do session-id) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS:-}")
fi

TR_SID=""
tr_call() {
  local body="$1" out code
  out=$(curl -s -m 20 -w $'\n%{http_code}' "${TR_AUTH[@]}" \
             -H "X-Transmission-Session-Id: $TR_SID" \
             -H 'Content-Type: application/json' -d "$body" "$TRANSMISSION_URL" 2>/dev/null)
  code=$(printf '%s' "$out" | tail -n1)
  if [ "$code" = "409" ]; then
    TR_SID=$(curl -s -m 20 -o /dev/null -D - "${TR_AUTH[@]}" \
                  -H 'Content-Type: application/json' \
                  -d '{"method":"session-get"}' "$TRANSMISSION_URL" 2>/dev/null \
             | awk 'BEGIN{IGNORECASE=1} /^X-Transmission-Session-Id:/{print $2}' | tr -d '\r')
    out=$(curl -s -m 20 -w $'\n%{http_code}' "${TR_AUTH[@]}" \
               -H "X-Transmission-Session-Id: $TR_SID" \
               -H 'Content-Type: application/json' -d "$body" "$TRANSMISSION_URL" 2>/dev/null)
  fi
  printf '%s' "$out" | sed '$d'
}

# ---------- publica o Download dos eps importados ----------
# O ManualImport do Sonarr NAO emite o webhook de Download. Sem isto, todo ep que entra por
# aqui fica na biblioteca so com a legenda original e nunca e traduzido (o evento simplesmente
# nao nasce). Publicamos no topico media.imported — o mesmo caminho dos eventos nativos, entao
# quem ja reage a ele (translator, jellyfin-refresh) reage sem saber de onde veio. Um event por
# file, esperando o file aparecer na biblioteca (o import e async do lado do Sonarr).
publica_evento() {  # publica_evento <path> <season> <episode>
  local path="$1" season="${2:-0}" episode="${3:-0}" corpo s
  corpo=$(jq -nc --arg p "$path" --arg t "$TITLE" --argjson sid "${SID:-0}" \
                 --argjson tvdb "${TVDB_ID:-0}" --argjson se "$season" --argjson ep "$episode" \
                 --arg h "${DOWNLOAD_ID:-}" \
    '{source:"progressive-import", event:"Download", title:$t, series_id:$sid, tvdb_id:$tvdb,
      path:$p, season:$se, episodes:$ep, download_id:$h}')
  s=$(curl -s -m 20 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
        -d "$corpo" "$BUS_URL/events/media.imported")
  log "series=$TITLE | Download publicado: $(basename "$path") (hub HTTP $s)"
}

publica_importados() {  # publica_importados <payload do ManualImport>
  local ids id ep fid path season epnum tent
  ids=$(printf '%s' "$1" | jq -r '.files[].episodeIds[]' 2>/dev/null)
  for id in $ids; do
    [ -n "$id" ] || continue
    # o hardlink do import e rapido, mas e async: espera curta (ate ~30s) pelo episodeFileId
    ep=""; fid=""
    for tent in $(seq 1 10); do
      ep=$(curl -s -m 20 -H "X-Api-Key: $SONARR_API_KEY" \
             "$SONARR_URL/api/v3/episode/$id" 2>/dev/null)
      fid=$(printf '%s' "$ep" | jq -r '.episodeFileId // 0' 2>/dev/null)
      [ -n "$fid" ] && [ "$fid" != "0" ] && break
      sleep 3
    done
    if [ -z "$fid" ] || [ "$fid" = "0" ]; then
      log "series=$TITLE | ep $id ainda sem file apos a espera — Download nao publicado"
      continue
    fi
    season=$(printf '%s' "$ep" | jq -r '.seasonNumber // 0' 2>/dev/null)
    epnum=$(printf '%s' "$ep" | jq -r '.episodeNumber // 0' 2>/dev/null)
    path=$(curl -s -m 20 -H "X-Api-Key: $SONARR_API_KEY" \
             "$SONARR_URL/api/v3/episodefile/$fid" 2>/dev/null | jq -r '.path // empty' 2>/dev/null)
    [ -n "$path" ] && publica_evento "$path" "$season" "$epnum"
  done
}

# ---------- importa o que ja baixou de um pack ----------
importa_pack() {  # importa_pack <hash>
  local hash="$1" cand completos comarquivo payload n s
  # 1. files 100% baixados do torrent (basename)
  completos=$(tr_call "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$hash\"],\"fields\":[\"files\",\"fileStats\"]}}" \
    | jq -c '[ .arguments.torrents[0] as $t
               | range(0; ($t.files | length)) as $i
               | select($t.fileStats[$i].bytesCompleted == $t.files[$i].length)
               | ($t.files[$i].name | split("/") | last) ]' 2>/dev/null)
  [ -n "$completos" ] || return 0
  [ "$completos" = "[]" ] && return 0

  # 2. episodes que JA tem file na biblioteca -> nao re-importar
  #    (o filterExistingFiles do Sonarr nao deu conta: re-submetia o mesmo ep)
  comarquivo=$(curl -s -m 60 -H "X-Api-Key: $SONARR_API_KEY" \
               "$SONARR_URL/api/v3/episode?seriesId=$SID" \
               | jq -c '[ .[] | select((.episodeFileId // 0) > 0) | .id ]' 2>/dev/null)
  [ -n "$comarquivo" ] || comarquivo='[]'

  # 3. candidatos do Sonarr (ele parseia name/qualidade/episode);
  #    filterExistingFiles=true pula o que ja esta na biblioteca (idempotente)
  cand=$(curl -s -m 60 -H "X-Api-Key: $SONARR_API_KEY" \
         "$SONARR_URL/api/v3/manualimport?downloadId=$hash&filterExistingFiles=true")
  [ -n "$cand" ] || return 0

  # 4. monta o command so com os files completos, elegiveis e sem file
  payload=$(jq -n --argjson sid "$SID" --arg hash "$hash" --argjson comp "$completos" \
             --argjson com "$comarquivo" --argjson cand "$cand" '
    { name: "ManualImport",
      files: [ $cand[]
               | select(.series != null and .series.id == $sid)
               | select((.rejections // []) | length == 0)
               | select((.path | split("/") | last) as $b | ($comp | index($b)) != null)
               | select([ .episodes[].id ] | any(. as $e | ($com | index($e)) != null) | not)
               | { path: .path, seriesId: .series.id,
                   episodeIds: [ .episodes[].id ],
                   quality: .quality, languages: .languages,
                   releaseGroup: .releaseGroup, downloadId: $hash,
                   importMode: "hardlink" } ] }' 2>/dev/null)
  [ -n "$payload" ] || return 0
  n=$(printf '%s' "$payload" | jq '.files | length' 2>/dev/null)
  [ "${n:-0}" -gt 0 ] || return 0

  s=$(curl -s -m 60 -o /dev/null -w '%{http_code}' -X POST \
        -H "X-Api-Key: $SONARR_API_KEY" -H 'Content-Type: application/json' \
        -d "$payload" "$SONARR_URL/api/v3/command")
  if [ "$s" = "201" ] || [ "$s" = "200" ]; then
    eps=$(printf '%s' "$payload" | jq -r '[.files[].episodeIds[]] | length' 2>/dev/null)
    names=$(printf '%s' "$payload" | jq -r '[.files[].path | split("/") | last] | join(", ")' 2>/dev/null)
    log "series=$TITLE pack=${hash:0:8} | mandei importar ${n} arq(s)/${eps} ep(s): ${names}"
    # o Sonarr nao emite webhook para ManualImport: publicamos o Download dos eps importados
    publica_importados "$payload"
  else
    log "series=$TITLE pack=${hash:0:8} | ManualImport HTTP $s"
  fi
}

# ---------- ciclo (sincrono, sem background) ----------
inicio=$(date +%s)
log "series=$TITLE | import progressive iniciado (a cada ${INTERVALO}s, teto ${DEADLINE}s)"

# o pack do proprio event (se vier) entra primeiro — idempotente
[ -n "$DOWNLOAD_ID" ] && importa_pack "$DOWNLOAD_ID"

i=0
while [ "$i" -lt "$MAX_CICLOS" ]; do
  i=$((i + 1))
  queue=$(curl -s -m 20 -H "X-Api-Key: $SONARR_API_KEY" \
          "$SONARR_URL/api/v3/queue?seriesId=$SID&includeEpisode=true&pageSize=250")
  # hashes de packs (mesmo downloadId com mais de 1 episode)
  packs=$(printf '%s' "$queue" | jq -r '
    [ .records[]? | select(.downloadId != null and (.downloadId | test("^[0-9a-fA-F]{40}$")))
      | {h: .downloadId} ] | group_by(.h) | map(select(length > 1) | .[0].h) | .[]' 2>/dev/null)
  if [ -z "$packs" ]; then
    log "series=$TITLE | nada mais na queue — encerrando o import progressive"
    exit 0
  fi
  for h in $packs; do
    importa_pack "$h"
  done
  agora=$(date +%s)
  if [ $((agora - inicio)) -ge "$DEADLINE" ]; then
    log "series=$TITLE | teto de ${DEADLINE}s atingido — encerrando (queue ainda tem pack; idempotente)"
    exit 0
  fi
  sleep "$INTERVALO"
done
log "series=$TITLE | atingiu o maximo de ${MAX_CICLOS} ciclos — encerrando"
exit 0
