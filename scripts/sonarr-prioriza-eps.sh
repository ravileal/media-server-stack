#!/bin/bash
# ============================================================
# sonarr-prioritize-episodes.sh
# Faz os PRIMEIROS episodes de um anime baixarem primeiro, EM ORDEM.
#
# Problema: quando uma series com varios episodes ja lancados e adicionada, o
# Sonarr dispara os grabs quase juntos e o Transmission escolhe a ordem — muitas
# vezes o ultimo ep vem primeiro, e quem quer assistir desde o ep 1 espera a
# queue toda.
#
# Solucao: no Grab, um worker reordena a queue do Transmission DAQUELA SERIE por
# season/episode (S01E01, S01E02, ...), da prioridade alta de banda aos
# primeiros N e — para torrents que cobrem varios episodes (season pack) — liga
# o download sequencial, pra o ep 1 ficar pronto antes. Com a queue de downloads
# do Transmission ligada (download-queue-size), sao justo os primeiros a rodar.
#
# O worker roda em BACKGROUND com retry: no instante do Grab a queue do Sonarr
# ainda nao tem o item (leva alguns segundos), entao o event do Sonarr nao fica
# preso esperando.
#
# Acionado pelo Sonarr via Custom Script (event: On Grab).
# Env opcional (no container do Sonarr):
#   PRIORIZA_EPS_PRIMEIROS=3   quantos episodes ganham prioridade alta de banda
#   PRIORIZA_EPS_BAIXOS=0      1 = o resto vai pra prioridade BAIXA (util quando
#                              a queue do Transmission esta desligada e tudo baixa
#                              junto — assim os primeiros ganham a banda)
#   PRIORIZA_EPS_SEQUENCIAL=1  1 = pack de episodes baixa os pedacos em ordem
#   PRIORIZA_EPS_POR_ARQUIVO=1 1 = em season pack, marca ARQUIVO por file:
#                              os primeiros eps com prioridade alta, o resto
#                              baixa depois (em ordem) — ou seja, ep por ep
#   PRIORIZA_EPS_PRIMEIROS_PACK=2  quantos files do pack entram na frente
#   PRIORIZA_EPS_TENTATIVAS=24 tentativas de 5s esperando a queue do Sonarr
#
# Idempotente: reordenar de new converge pro mesmo estado.
# ============================================================

LOG="/config/prioritize-episodes.log"
SONARR_URL="http://localhost:8989"
TRPC="http://transmission:9091/transmission/rpc"
PRIMEIROS="${PRIORIZA_EPS_PRIMEIROS:-3}"
SEQUENCIAL="${PRIORIZA_EPS_SEQUENCIAL:-1}"
POR_ARQUIVO="${PRIORIZA_EPS_POR_ARQUIVO:-1}"
PRIMEIROS_PACK="${PRIORIZA_EPS_PRIMEIROS_PACK:-2}"
TENTATIVAS="${PRIORIZA_EPS_TENTATIVAS:-24}"

# o Sonarr delivery as variaveis em minusculas no Linux; aceita as duas formas
EVENT="${sonarr_eventtype:-${Sonarr_EventType:-}}"
SID="${sonarr_series_id:-${Sonarr_Series_Id:-}}"
TITULO="${sonarr_series_title:-${Sonarr_Series_Title:-?}}"
TMP_EPS="${sonarr_release_seasonnumber:-${Sonarr_Release_SeasonNumber:-0}}"
EP_EPS="${sonarr_release_episodenumbers:-${Sonarr_Release_EpisodeNumbers:-?}}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*" >> "$LOG"; }

case "$EVENT" in
  Test)
    echo "sonarr-prioritize-episodes: ok (reordena a queue por episode no grab)"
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
tr_call() {  # tr_call '<json com method+arguments>' -> corpo da resposta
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

# ---------- trabalho (roda no background) ----------
trabalha() {
  local tent=0 queue itens=() item i prio extra packs=0
  while [ "$tent" -lt "$TENTATIVAS" ]; do
    queue=$(curl -s -m 20 -H "X-Api-Key: $API_KEY" \
            "$SONARR_URL/api/v3/queue?seriesId=$SID&includeEpisode=true&pageSize=250")
    itens=()
    while IFS= read -r line; do
      [ -n "$line" ] && itens+=("$line")
    done < <(printf '%s' "$queue" | jq -r '
      [ .records[]?
        | select(.downloadId != null and (.downloadId | test("^[0-9a-fA-F]{40}$")))
        | {s: (.episode.seasonNumber // 0), e: (.episode.episodeNumber // 0),
           h: .downloadId} ]
      | group_by(.h)                   # um torrent pode cobrir varios episodes
      | map({s: (map(.s) | min), e: (map(.e) | min), h: .[0].h, n: length})
      | sort_by(.s, .e)
      | .[] | "\(.s) \(.e) \(.h) \(.n)"' 2>/dev/null)
    if [ "${#itens[@]}" -gt 0 ]; then
      read -r s0 e0 _ <<< "${itens[0]}"
      i=0; packs=0
      for item in "${itens[@]}"; do
        read -r _ _ hash qtd <<< "$item"
        if [ "$i" -lt "$PRIMEIROS" ]; then
          prio=1                                 # alta
        elif [ "${PRIORIZA_EPS_BAIXOS:-0}" = "1" ]; then
          prio=-1                                # baixa
        else
          prio=0                                 # normal
        fi
        extra=""
        if [ "${qtd:-1}" -gt 1 ]; then
          [ "$SEQUENCIAL" = "1" ] && extra=',"sequential_download":true'
          packs=$((packs + 1))
        fi
        tr_call "{\"method\":\"torrent-set\",\"arguments\":{\"ids\":[\"$hash\"],\"queuePosition\":$i,\"bandwidthPriority\":$prio$extra}}" >/dev/null

        # season pack: prioridade ARQUIVO por file (varios eps num torrent so).
        # Os primeiros files = primeiros episodes (a ordem dos files no
        # torrent segue a ordem dos eps); os demais vao pra prioridade baixa e
        # baixam depois, na ordem.
        if [ "${qtd:-1}" -gt 1 ] && [ "$POR_ARQUIVO" = "1" ]; then
          lista=$(tr_call "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$hash\"],\"fields\":[\"files\"]}}" \
                  | jq -r '.arguments.torrents[0].files // [] | to_entries[]
                           | select(.value.name | test("\\.(mkv|mp4|m4v|avi|ts)$"; "i"))
                           | "\(.key)\t\(.value.name)"' 2>/dev/null)
          idx=(); names=()
          while IFS=$'\t' read -r k n; do
            [ -n "$k" ] && { idx+=("$k"); names+=("$n"); }
          done <<< "$lista"
          total=${#idx[@]}
          if [ "$total" -gt 1 ]; then
            altos=$PRIMEIROS_PACK
            [ "$altos" -ge "$total" ] && altos=$((total - 1))
            a_arr=$(printf '%s,' "${idx[@]:0:$altos}" | sed 's/,$//')
            b_arr=$(printf '%s,' "${idx[@]:$altos}" | sed 's/,$//')
            tr_call "{\"method\":\"torrent-set\",\"arguments\":{\"ids\":[\"$hash\"],\"priority-high\":[$a_arr],\"priority-low\":[$b_arr]}}" >/dev/null
            log "  pack S${s0:-?}: ${total} arq(s) de video | alta: ${altos} primeiro(s) ($(basename "${names[0]}")) | baixa: resto (ultimo: $(basename "${names[total-1]}"))"
          fi
        fi
        i=$((i + 1))
      done
      read -r s0 e0 _ <<< "${itens[0]}"
      log "series=$TITULO grab=S${TMP_EPS}E${EP_EPS} | queue ordenada: ${#itens[@]} torrent(s), ${PRIMEIROS} com prioridade alta, ${packs} pack(s) sequencial (primeiro = S${s0}E${e0})"
      return 0
    fi
    tent=$((tent + 1))
    sleep 5
  done
  log "series=$TITULO grab=S${TMP_EPS}E${EP_EPS} | queue do Sonarr vazia apos ${TENTATIVAS} tentativas — nada feito"
}

# no Grab, joga o trabalho pro background e devolve o event pro Sonarr na hora
( trabalha ) >/dev/null 2>&1 &
disown 2>/dev/null || true
exit 0
