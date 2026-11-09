#!/bin/bash

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, date/curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
# ============================================================
# progressive-import.sh — command do hub-executor (one pass per tick)
#
# Importa os episodes de um SEASON PACK conforme cada file termina de baixar —
# pra assistir o ep 1 sem esperar o pack inteiro. Roda UMA passada por tick: a
# atividade `progressive-import-tick` publica `import.tick` a cada 20 s e o
# subscriber entrega este command com timeout_ms 60000. Nada de laco/sleep
# longo: cada tick e um container novo e o estado e a propria queue do Sonarr.
#
# A passada olha a queue do Sonarr, acha os packs (torrent com varios eps),
# pega os files 100% baixados (bytesCompleted == length) e manda um
# ManualImport (API v3) so dos que ainda nao estao na biblioteca
# (filterExistingFiles=true). O downloadId vai junto, entao quando o pack
# completar o Sonarr entende que aqueles eps ja foram importados — nao vira
# "import falhou" nem re-importa. O import pede importMode=hardlink: mover
# tiraria o file do torrent em andamento.
#
# Relogio: a atividade fica SEMPRE ativa, a cada 20 s. Sem pack em voo a
# passada e' ociosa: loga "idle pass" no stderr e sai 0 — nao pausa, nao
# retoma, nao fala com o hub. Um tick ocioso custa o spawn do container
# (330-357 ms quente), ja' medido no hub.
#
# Declarativo: este script NAO faz HTTP de controle — nenhum POST
# /activities/<slug>/pause, nenhum POST /events/<topico>. Cada ep importado
# vira UMA linha JSON num buffer e, no fim, o stdout carrega UM array JSON com
# todos os eventos. O subscriber declara
# `outputs: [{"kind":"event","topic":"media.imported"}]` e o hub publica item a
# item: entrega duravel, idempotencia cmd:<sub>:<event_id>:<topico>:<indice> e
# retry do caminho de delivery. O unico stdout deste script e' esse array
# (vazio = nada publicado); todo log vai pro stderr.
#
# Falha de API do Sonarr (queue ilegivel) NUNCA publica nada: exit 3, o hub
# retenta com backoff. Publicar num erro desligaria o import em silencio.
#
# Input: EVENT_HUB_EVENT (JSON) OPCIONAL. O tick manda {"reason":"schedule"} e
#        esse e o caso normal (passada global). Se o JSON trouxer `series_id`
#        (uso manual/depuracao), a queue e filtrada por essa serie.
# Output: importa os eps que ja terminaram e devolve um Download por ep no
#         stdout (media.imported), porque o ManualImport do Sonarr nao emite
#         webhook — sem isso o ep entra na biblioteca e nunca e traduzido.
# APIs por env (nunca fixas no codigo):
#   SONARR_URL, SONARR_API_KEY, TRANSMISSION_URL,
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth).
# Env opcional:
#   IMPORT_PASS_DEADLINE=45                        teto (s) desta passada; se
#                                                  estourar, o proximo tick
#                                                  continua os packs restantes
#   IMPORT_FILE_WAIT=20                            teto (s) esperando o
#                                                  episodeFileId aparecer
#                                                  depois do ManualImport
# Exit: 0 em success/no-op (mesmo importando 0 files); 3 quando a queue do
#       Sonarr esta ilegivel (o hub retenta); != 0 so em failure de config.
# ============================================================
set -u

SONARR_URL="${SONARR_URL:?SONARR_URL nao definido}"
SONARR_API_KEY="${SONARR_API_KEY:?SONARR_API_KEY nao definido}"
TRANSMISSION_URL="${TRANSMISSION_URL:?TRANSMISSION_URL nao definido}"
PASS_DEADLINE="${IMPORT_PASS_DEADLINE:-45}"
FILE_WAIT="${IMPORT_FILE_WAIT:-20}"

# Scratch da passada: o buffer de events vive aqui e morre junto com o run.
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/progressive-import.XXXXXX")
trap 'rm -rf "$WORK_DIR"' EXIT
EVENT_BUFFER="$WORK_DIR/events.jsonl"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | progressive-import | $*" >&2; }

# ---------- event (opcional) ----------
# O tick publica {"reason":"schedule"}: sem series_id a passada e global.
# JSON quebrado/ausente nao e erro — so nao restringe nada.
EVENT_JSON="${EVENT_HUB_EVENT:-}"
EVENT_SERIES_ID=""
if [ -n "$EVENT_JSON" ]; then
  EVENT_SERIES_ID=$(printf '%s' "$EVENT_JSON" \
    | jq -r 'if type == "object" then (.series_id // empty) else empty end' 2>/dev/null)
  [ -n "$EVENT_SERIES_ID" ] || EVENT_SERIES_ID=""
fi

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

# ---------- bufferiza o Download dos eps importados ----------
# O ManualImport do Sonarr NAO emite o webhook de Download. Sem isto, todo ep que entra por
# aqui fica na biblioteca so com a legenda original e nunca e traduzido (o evento simplesmente
# nao nasce). Cada ep vira UMA linha JSON no buffer; no fim da passada o stdout entrega o array
# inteiro e o hub publica no topico media.imported — o mesmo caminho dos eventos nativos, entao
# quem ja reage a ele (translator, jellyfin-refresh) reage sem saber de onde veio. Um event por
# episode, esperando o file aparecer na biblioteca (o import e async do lado do Sonarr).
publica_evento() {  # publica_evento <path> <season> <episode> <title> <series_id> <tvdb_id> <download_id>
  local path="$1" season="${2:-0}" episode="${3:-0}" title="$4" sid="$5" tvdb="$6" hash="$7" corpo
  corpo=$(jq -nc --arg p "$path" --arg t "$title" --argjson sid "${sid:-0}" \
                 --argjson tvdb "${tvdb:-0}" --argjson se "$season" --argjson ep "$episode" \
                 --arg h "$hash" \
    '{source:"progressive-import", event:"Download", title:$t, series_id:$sid, tvdb_id:$tvdb,
      path:$p, season:$se, episodes:$ep, download_id:$h}')
  printf '%s\n' "$corpo" >> "$EVENT_BUFFER"
  log "series=$title | Download emitted: $(basename "$path")"
}

# Uma espera CONJUNTA pelo episodeFileId (o import e async do lado do Sonarr):
# um GET da serie a cada 2 s, e bufferiza o event de todo episodio do payload que
# ja tenha file. Para quando todos tem file ou quando estoura o IMPORT_FILE_WAIT.
publica_importados() {  # publica_importados <payload> <series_id> <title> <tvdb_id> <download_id>
  local payload="$1" sid="$2" title="$3" tvdb="$4" hash="$5"
  local ids id remaining resp table line fid season epnum path elapsed missing
  ids=$(printf '%s' "$payload" | jq -r '.files[].episodeIds[]' 2>/dev/null | sort -un)
  [ -n "$ids" ] || return 0
  remaining="$ids"
  elapsed=0
  while :; do
    resp=$(curl -s -m 20 -H "X-Api-Key: $SONARR_API_KEY" \
             "$SONARR_URL/api/v3/episode?seriesId=$sid" 2>/dev/null)
    table=$(printf '%s' "$resp" \
      | jq -r '.[]? | [.id, (.episodeFileId // 0), (.seasonNumber // 0), (.episodeNumber // 0)] | @tsv' 2>/dev/null)
    missing=""
    for id in $remaining; do
      line=$(printf '%s\n' "$table" | awk -F'\t' -v want="$id" '$1 == want {print; exit}')
      fid=$(printf '%s' "$line" | cut -f2)
      if [ -n "$fid" ] && [ "$fid" != "0" ]; then
        season=$(printf '%s' "$line" | cut -f3)
        epnum=$(printf '%s' "$line" | cut -f4)
        path=$(curl -s -m 20 -H "X-Api-Key: $SONARR_API_KEY" \
                 "$SONARR_URL/api/v3/episodefile/$fid" 2>/dev/null | jq -r '.path // empty' 2>/dev/null)
        if [ -n "$path" ]; then
          publica_evento "$path" "$season" "$epnum" "$title" "$sid" "$tvdb" "$hash"
        else
          missing="$missing $id"
        fi
      else
        missing="$missing $id"
      fi
    done
    remaining="${missing# }"
    [ -z "$remaining" ] && break
    [ "$elapsed" -ge "$FILE_WAIT" ] && break
    sleep 2
    elapsed=$((elapsed + 2))
  done
  for id in $remaining; do
    log "ep $id still has no file after ${FILE_WAIT}s — event not emitted"
  done
}

# ---------- importa o que ja baixou de um pack ----------
# series_id/title/tvdb_id vem do PACK (nao de uma global): numa passada global
# a queue tem varios packs e usar um $SID unico importaria a serie errada.
importa_pack() {  # importa_pack <hash> <series_id> <title> <tvdb_id>
  local hash="$1" sid="$2" title="$3" tvdb="$4"
  local completos comarquivo cand payload n eps names s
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
               "$SONARR_URL/api/v3/episode?seriesId=$sid" \
               | jq -c '[ .[] | select((.episodeFileId // 0) > 0) | .id ]' 2>/dev/null)
  [ -n "$comarquivo" ] || comarquivo='[]'

  # 3. candidatos do Sonarr (ele parseia name/qualidade/episode);
  #    filterExistingFiles=true pula o que ja esta na biblioteca (idempotente)
  cand=$(curl -s -m 60 -H "X-Api-Key: $SONARR_API_KEY" \
         "$SONARR_URL/api/v3/manualimport?downloadId=$hash&filterExistingFiles=true")
  [ -n "$cand" ] || return 0

  # 4. monta o command so com os files completos, elegiveis e sem file
  payload=$(jq -n --argjson sid "$sid" --arg hash "$hash" --argjson comp "$completos" \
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
    log "series=$title pack=${hash:0:8} | sent import for ${n} file(s)/${eps} episode(s): ${names}"
    # o Sonarr nao emite webhook para ManualImport: bufferizamos o Download dos eps importados
    publica_importados "$payload" "$sid" "$title" "$tvdb" "$hash"
  else
    log "series=$title pack=${hash:0:8} | manual import HTTP $s"
  fi
}

# ---------- one pass per tick ----------
start=$(date +%s)
log "one pass per tick (deadline ${PASS_DEADLINE}s, file wait ${FILE_WAIT}s)"
[ -n "$EVENT_SERIES_ID" ] && log "event restricts the pass to series_id=$EVENT_SERIES_ID"

queue_url="$SONARR_URL/api/v3/queue?pageSize=250&includeEpisode=true&includeSeries=true"
[ -n "$EVENT_SERIES_ID" ] && queue_url="$queue_url&seriesId=$EVENT_SERIES_ID"

queue_raw=$(curl -s -m 20 -w $'\n%{http_code}' -H "X-Api-Key: $SONARR_API_KEY" "$queue_url" 2>/dev/null)
queue_code="${queue_raw##*$'\n'}"
queue_body="${queue_raw%$'\n'*}"
[ -n "$queue_code" ] || queue_code=000

# "queue vazia" (JSON valido com totalRecords) e' diferente de "Sonarr falhou"
# (HTTP != 200, HTML, corpo vazio). Falha de API nunca pausa o relogio.
if [ "$queue_code" != "200" ] \
   || ! printf '%s' "$queue_body" | jq -e 'type == "object" and has("totalRecords")' >/dev/null 2>&1; then
  log "sonarr queue unavailable: $queue_code $(printf '%s' "$queue_body" | tr '\n' ' ' | cut -c1-200)"
  exit 3
fi

# packs = mesmo downloadId (40 hex) em mais de uma linha da queue
packs=$(printf '%s' "$queue_body" | jq -c '
  [ (.records // [])[]
    | select((.downloadId | type) == "string" and (.downloadId | test("^[0-9a-fA-F]{40}$")))
    | { h: .downloadId,
        sid: (.seriesId // .series.id // 0),
        title: (.series.title // ""),
        tvdb: (.series.tvdbId // 0) } ]
  | group_by(.h)
  | map(select(length > 1) | .[0])
  | .[]' 2>/dev/null)

if [ -z "$packs" ]; then
  log "no pack in flight — idle pass"
  exit 0
fi

while IFS= read -r pack; do
  [ -n "$pack" ] || continue
  hash=$(printf '%s' "$pack" | jq -r '.h // empty' 2>/dev/null)
  [ -n "$hash" ] || continue
  psid=$(printf '%s' "$pack" | jq -r '.sid // 0' 2>/dev/null)
  ptitle=$(printf '%s' "$pack" | jq -r '.title // ""' 2>/dev/null)
  ptvdb=$(printf '%s' "$pack" | jq -r '.tvdb // 0' 2>/dev/null)
  importa_pack "$hash" "$psid" "$ptitle" "$ptvdb" || true
  now=$(date +%s)
  if [ $((now - start)) -ge "$PASS_DEADLINE" ]; then
    log "pass deadline (${PASS_DEADLINE}s) reached — next tick continues"
    break
  fi
done <<< "$packs"

# stdout: UM array JSON com todos os events bufferizados. Buffer vazio = stdout
# vazio = nada publicado (o hub registra um info e segue).
if [ -s "$EVENT_BUFFER" ]; then
  jq -cs . "$EVENT_BUFFER"
fi

exit 0
