#!/bin/bash
# ============================================================
# sonarr-progressive-import.sh
# Importa os episodes de um SEASON PACK conforme cada file termina de
# baixar — pra assistir o ep 1 sem esperar o pack inteiro.
#
# Por que existe: o Sonarr so importa um torrent quando ele COMPLETA. Num pack
# de 12 eps, o ep 1 termina de baixar em minutos, mas nao aparece na biblioteca
# (Jellyfin/Plex) ate o pack todo terminar. Aqui, quando o file de um ep fica
# 100% baixado, o episode e importado na hora.
#
# Como funciona: a cada INTERVALO olha a queue do Sonarr DAQUELA series; para cada
# pack (torrent com varios eps), pega os files 100% baixados
# (bytesCompleted == length) e manda um ManualImport (API v3) so dos que ainda
# nao estao na biblioteca (filterExistingFiles=true). O downloadId vai junto,
# entao quando o pack completar o Sonarr entende que aqueles eps ja foram
# importados — nao vira "import falhou" nem re-importa.
#
# O import pede importMode=hardlink: mover (default do Sonarr quando
# copyUsingHardlinks=false) tiraria o file do torrent em andamento.
#
# Custom Script do Sonarr (event On Grab). Roda em background, com lock por
# series (1 watcher por series) e sai sozinho quando a series sai da queue.
# Env: IMPORT_PROGRESSIVO_INTERVALO=60   segundos entre checagens
#      IMPORT_PROGRESSIVO_MAX_CICLOS=720 (12h a 60s)
# ============================================================

LOG="/config/progressive-import.log"
SONARR_URL="http://localhost:8989"
TRPC="http://transmission:9091/transmission/rpc"
INTERVALO="${IMPORT_PROGRESSIVO_INTERVALO:-60}"
MAX_CICLOS="${IMPORT_PROGRESSIVO_MAX_CICLOS:-720}"

EVENT="${sonarr_eventtype:-${Sonarr_EventType:-}}"
SID="${sonarr_series_id:-${Sonarr_Series_Id:-}}"
TITULO="${sonarr_series_title:-${Sonarr_Series_Title:-?}}"
TMP_EPS="${sonarr_release_seasonnumber:-${Sonarr_Release_SeasonNumber:-0}}"
EP_EPS="${sonarr_release_episodenumbers:-${Sonarr_Release_EpisodeNumbers:-?}}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*" >> "$LOG"; }

case "$EVENT" in
  Test)
    echo "sonarr-progressive-import: ok (importa eps de pack conforme terminam)"
    exit 0
    ;;
  Grab) ;;
  *) exit 0 ;;
esac
[ -n "$SID" ] || { log "sem sonarr_series_id — nada a fazer"; exit 0; }

API_KEY=$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' /config/config.xml)
[ -n "$API_KEY" ] || { log "sem ApiKey em /config/config.xml — nada a fazer"; exit 0; }

# ---------- RPC do Transmission (handshake do session-id) ----------
TR_SID=""
tr_call() {
  local body="$1" out code
  out=$(curl -s -m 20 -w $'\n%{http_code}' -H "X-Transmission-Session-Id: $TR_SID" \
             -H 'Content-Type: application/json' -d "$body" "$TRPC" 2>/dev/null)
  code=$(printf '%s' "$out" | tail -n1)
  if [ "$code" = "409" ]; then
    TR_SID=$(curl -s -m 20 -o /dev/null -D - -H 'Content-Type: application/json' \
                  -d '{"method":"session-get"}' "$TRPC" 2>/dev/null \
             | awk 'BEGIN{IGNORECASE=1} /^X-Transmission-Session-Id:/{print $2}' | tr -d '\r')
    out=$(curl -s -m 20 -w $'\n%{http_code}' -H "X-Transmission-Session-Id: $TR_SID" \
               -H 'Content-Type: application/json' -d "$body" "$TRPC" 2>/dev/null)
  fi
  printf '%s' "$out" | sed '$d'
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
  comarquivo=$(curl -s -m 60 -H "X-Api-Key: $API_KEY" \
               "$SONARR_URL/api/v3/episode?seriesId=$SID" \
               | jq -c '[ .[] | select((.episodeFileId // 0) > 0) | .id ]' 2>/dev/null)
  [ -n "$comarquivo" ] || comarquivo='[]'

  # 3. candidatos do Sonarr (ele parseia name/qualidade/episode);
  #    filterExistingFiles=true pula o que ja esta na biblioteca (idempotente)
  cand=$(curl -s -m 60 -H "X-Api-Key: $API_KEY" \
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
        -H "X-Api-Key: $API_KEY" -H 'Content-Type: application/json' \
        -d "$payload" "$SONARR_URL/api/v3/command")
  if [ "$s" = "201" ] || [ "$s" = "200" ]; then
    eps=$(printf '%s' "$payload" | jq -r '[.files[].episodeIds[]] | length' 2>/dev/null)
    names=$(printf '%s' "$payload" | jq -r '[.files[].path | split("/") | last] | join(", ")' 2>/dev/null)
    log "series=$TITULO pack=${hash:0:8} | mandei importar ${n} arq(s)/${eps} ep(s): ${names}"
  else
    log "series=$TITULO pack=${hash:0:8} | ManualImport HTTP $s"
  fi
}

# ---------- ciclo (roda no background) ----------
ciclo() {
  local lock="/config/.progressive-import-$SID.lock" i=0 queue packs h
  mkdir "$lock" 2>/dev/null || { log "series=$TITULO | ja tem watcher rodando — saindo"; return 0; }
  trap 'rmdir "$lock" 2>/dev/null' EXIT
  log "series=$TITULO | watcher de import progressive iniciado (a cada ${INTERVALO}s)"

  while [ "$i" -lt "$MAX_CICLOS" ]; do
    i=$((i + 1))
    queue=$(curl -s -m 20 -H "X-Api-Key: $API_KEY" \
            "$SONARR_URL/api/v3/queue?seriesId=$SID&includeEpisode=true&pageSize=250")
    # hashes de packs (mesmo downloadId com mais de 1 episode)
    packs=$(printf '%s' "$queue" | jq -r '
      [ .records[]? | select(.downloadId != null and (.downloadId | test("^[0-9a-fA-F]{40}$")))
        | {h: .downloadId} ] | group_by(.h) | map(select(length > 1) | .[0].h) | .[]' 2>/dev/null)
    if [ -z "$packs" ]; then
      log "series=$TITULO | nada mais na queue — encerrando o import progressive"
      return 0
    fi
    for h in $packs; do
      importa_pack "$h"
    done
    sleep "$INTERVALO"
  done
  log "series=$TITULO | atingiu o maximo de ${MAX_CICLOS} ciclos — encerrando"
}

# no Grab: devolve o event pro Sonarr na hora e trabalha em background
( ciclo ) >/dev/null 2>&1 &
disown 2>/dev/null || true
exit 0
