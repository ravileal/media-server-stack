#!/bin/bash
# ============================================================
# import-progressivo.sh — comando do bus-executor
#
# Importa os episodios de um SEASON PACK conforme cada arquivo termina de
# baixar — pra assistir o ep 1 sem esperar o pack inteiro. A cada INTERVALO
# olha a fila do Sonarr DAQUELA serie; para cada pack (torrent com varios eps),
# pega os arquivos 100% baixados (bytesCompleted == length) e manda um
# ManualImport (API v3) so dos que ainda nao estao na biblioteca
# (filterExistingFiles=true). O downloadId vai junto, entao quando o pack
# completar o Sonarr entende que aqueles eps ja foram importados — nao vira
# "import falhou" nem re-importa. O import pede importMode=hardlink: mover
# tiraria o arquivo do torrent em andamento.
#
# Entrada: WEBHOOK_BUS_EVENTO (JSON) com titulo, series_id e, se houver,
#          download_id (o pack alvo do evento).
# APIs por env (nunca fixas no codigo):
#   SONARR_URL, SONARR_API_KEY, TRANSMISSION_URL,
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth).
# Saida: stdout/stderr (o hub guarda em tentativas.saida). Sem log em arquivo.
# Sincrono: sem background, sem lock — o container morre quando o comando
# retorna e o timeout_ms do assinante cobre a espera. Exit 0 em sucesso/no-op;
# != 0 em falha de configuracao.
#
# Env opcional:
#   IMPORT_PROGRESSIVO_INTERVALO=60  segundos entre checagens
#   IMPORT_PROGRESSIVO_MAX_CICLOS=720 limite de ciclos
#   IMPORT_PROGRESSIVO_TIMEOUT=280   teto de relogio (s) pra sair 0 antes do
#                                    timeout_ms do assinante (300000 ms)
# ============================================================
set -u

SONARR_URL="${SONARR_URL:?SONARR_URL nao definido}"
SONARR_API_KEY="${SONARR_API_KEY:?SONARR_API_KEY nao definido}"
TRANSMISSION_URL="${TRANSMISSION_URL:?TRANSMISSION_URL nao definido}"
INTERVALO="${IMPORT_PROGRESSIVO_INTERVALO:-60}"
MAX_CICLOS="${IMPORT_PROGRESSIVO_MAX_CICLOS:-720}"
DEADLINE="${IMPORT_PROGRESSIVO_TIMEOUT:-280}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*"; }

# ---------- evento ----------
EVENTO_JSON="${WEBHOOK_BUS_EVENTO:-}"
if [ -z "$EVENTO_JSON" ]; then
  log "sem WEBHOOK_BUS_EVENTO — nada a fazer"
  exit 2
fi
SID=$(printf '%s' "$EVENTO_JSON" | jq -r '.series_id // empty' 2>/dev/null)
TITULO=$(printf '%s' "$EVENTO_JSON" | jq -r '.titulo // "?"' 2>/dev/null)
DOWNLOAD_ID=$(printf '%s' "$EVENTO_JSON" | jq -r '.download_id // empty' 2>/dev/null)

[ -n "$SID" ] || { log "sem series_id no evento — nada a fazer"; exit 0; }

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

# ---------- importa o que ja baixou de um pack ----------
importa_pack() {  # importa_pack <hash>
  local hash="$1" cand completos comarquivo payload n s
  # 1. arquivos 100% baixados do torrent (basename)
  completos=$(tr_call "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$hash\"],\"fields\":[\"files\",\"fileStats\"]}}" \
    | jq -c '[ .arguments.torrents[0] as $t
               | range(0; ($t.files | length)) as $i
               | select($t.fileStats[$i].bytesCompleted == $t.files[$i].length)
               | ($t.files[$i].name | split("/") | last) ]' 2>/dev/null)
  [ -n "$completos" ] || return 0
  [ "$completos" = "[]" ] && return 0

  # 2. episodios que JA tem arquivo na biblioteca -> nao re-importar
  #    (o filterExistingFiles do Sonarr nao deu conta: re-submetia o mesmo ep)
  comarquivo=$(curl -s -m 60 -H "X-Api-Key: $SONARR_API_KEY" \
               "$SONARR_URL/api/v3/episode?seriesId=$SID" \
               | jq -c '[ .[] | select((.episodeFileId // 0) > 0) | .id ]' 2>/dev/null)
  [ -n "$comarquivo" ] || comarquivo='[]'

  # 3. candidatos do Sonarr (ele parseia nome/qualidade/episodio);
  #    filterExistingFiles=true pula o que ja esta na biblioteca (idempotente)
  cand=$(curl -s -m 60 -H "X-Api-Key: $SONARR_API_KEY" \
         "$SONARR_URL/api/v3/manualimport?downloadId=$hash&filterExistingFiles=true")
  [ -n "$cand" ] || return 0

  # 4. monta o comando so com os arquivos completos, elegiveis e sem arquivo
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
    nomes=$(printf '%s' "$payload" | jq -r '[.files[].path | split("/") | last] | join(", ")' 2>/dev/null)
    log "serie=$TITULO pack=${hash:0:8} | mandei importar ${n} arq(s)/${eps} ep(s): ${nomes}"
  else
    log "serie=$TITULO pack=${hash:0:8} | ManualImport HTTP $s"
  fi
}

# ---------- ciclo (sincrono, sem background) ----------
inicio=$(date +%s)
log "serie=$TITULO | import progressivo iniciado (a cada ${INTERVALO}s, teto ${DEADLINE}s)"

# o pack do proprio evento (se vier) entra primeiro — idempotente
[ -n "$DOWNLOAD_ID" ] && importa_pack "$DOWNLOAD_ID"

i=0
while [ "$i" -lt "$MAX_CICLOS" ]; do
  i=$((i + 1))
  fila=$(curl -s -m 20 -H "X-Api-Key: $SONARR_API_KEY" \
          "$SONARR_URL/api/v3/queue?seriesId=$SID&includeEpisode=true&pageSize=250")
  # hashes de packs (mesmo downloadId com mais de 1 episodio)
  packs=$(printf '%s' "$fila" | jq -r '
    [ .records[]? | select(.downloadId != null and (.downloadId | test("^[0-9a-fA-F]{40}$")))
      | {h: .downloadId} ] | group_by(.h) | map(select(length > 1) | .[0].h) | .[]' 2>/dev/null)
  if [ -z "$packs" ]; then
    log "serie=$TITULO | nada mais na fila — encerrando o import progressivo"
    exit 0
  fi
  for h in $packs; do
    importa_pack "$h"
  done
  agora=$(date +%s)
  if [ $((agora - inicio)) -ge "$DEADLINE" ]; then
    log "serie=$TITULO | teto de ${DEADLINE}s atingido — encerrando (fila ainda tem pack; idempotente)"
    exit 0
  fi
  sleep "$INTERVALO"
done
log "serie=$TITULO | atingiu o maximo de ${MAX_CICLOS} ciclos — encerrando"
exit 0
