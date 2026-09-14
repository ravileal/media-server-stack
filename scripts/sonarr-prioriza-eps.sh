#!/bin/bash
# ============================================================
# sonarr-prioriza-eps.sh
# Faz os PRIMEIROS episodios de um anime baixarem primeiro, EM ORDEM.
#
# Problema: quando uma serie com varios episodios ja lancados e adicionada, o
# Sonarr dispara os grabs quase juntos e o Transmission escolhe a ordem — muitas
# vezes o ultimo ep vem primeiro, e quem quer assistir desde o ep 1 espera a
# fila toda.
#
# Solucao: no Grab, um worker reordena a fila do Transmission DAQUELA SERIE por
# temporada/episodio (S01E01, S01E02, ...), da prioridade alta de banda aos
# primeiros N e — para torrents que cobrem varios episodios (season pack) — liga
# o download sequencial, pra o ep 1 ficar pronto antes. Com a fila de downloads
# do Transmission ligada (download-queue-size), sao justo os primeiros a rodar.
#
# O worker roda em BACKGROUND com retry: no instante do Grab a fila do Sonarr
# ainda nao tem o item (leva alguns segundos), entao o evento do Sonarr nao fica
# preso esperando.
#
# Acionado pelo Sonarr via Custom Script (evento: On Grab).
# Env opcional (no container do Sonarr):
#   PRIORIZA_EPS_PRIMEIROS=3   quantos episodios ganham prioridade alta de banda
#   PRIORIZA_EPS_BAIXOS=0      1 = o resto vai pra prioridade BAIXA (util quando
#                              a fila do Transmission esta desligada e tudo baixa
#                              junto — assim os primeiros ganham a banda)
#   PRIORIZA_EPS_SEQUENCIAL=1  1 = pack de episodios baixa os pedacos em ordem
#   PRIORIZA_EPS_TENTATIVAS=24 tentativas de 5s esperando a fila do Sonarr
#
# Idempotente: reordenar de novo converge pro mesmo estado.
# ============================================================

LOG="/config/prioriza-eps.log"
SONARR_URL="http://localhost:8989"
TRPC="http://transmission:9091/transmission/rpc"
PRIMEIROS="${PRIORIZA_EPS_PRIMEIROS:-3}"
SEQUENCIAL="${PRIORIZA_EPS_SEQUENCIAL:-1}"
TENTATIVAS="${PRIORIZA_EPS_TENTATIVAS:-24}"

# o Sonarr entrega as variaveis em minusculas no Linux; aceita as duas formas
EVENTO="${sonarr_eventtype:-${Sonarr_EventType:-}}"
SID="${sonarr_series_id:-${Sonarr_Series_Id:-}}"
TITULO="${sonarr_series_title:-${Sonarr_Series_Title:-?}}"
TMP_EPS="${sonarr_release_seasonnumber:-${Sonarr_Release_SeasonNumber:-0}}"
EP_EPS="${sonarr_release_episodenumbers:-${Sonarr_Release_EpisodeNumbers:-?}}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*" >> "$LOG"; }

case "$EVENTO" in
  Test)
    echo "sonarr-prioriza-eps: ok (reordena a fila por episodio no grab)"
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
  local tent=0 fila itens=() item i prio extra packs=0
  while [ "$tent" -lt "$TENTATIVAS" ]; do
    fila=$(curl -s -m 20 -H "X-Api-Key: $API_KEY" \
            "$SONARR_URL/api/v3/queue?seriesId=$SID&includeEpisode=true&pageSize=250")
    itens=()
    while IFS= read -r linha; do
      [ -n "$linha" ] && itens+=("$linha")
    done < <(printf '%s' "$fila" | jq -r '
      [ .records[]?
        | select(.downloadId != null and (.downloadId | test("^[0-9a-fA-F]{40}$")))
        | {s: (.episode.seasonNumber // 0), e: (.episode.episodeNumber // 0),
           h: .downloadId} ]
      | group_by(.h)                   # um torrent pode cobrir varios episodios
      | map({s: (map(.s) | min), e: (map(.e) | min), h: .[0].h, n: length})
      | sort_by(.s, .e)
      | .[] | "\(.s) \(.e) \(.h) \(.n)"' 2>/dev/null)
    if [ "${#itens[@]}" -gt 0 ]; then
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
        if [ "${qtd:-1}" -gt 1 ] && [ "$SEQUENCIAL" = "1" ]; then
          extra=',"sequential_download":true'    # pack: ep 1 pronto primeiro
          packs=$((packs + 1))
        fi
        tr_call "{\"method\":\"torrent-set\",\"arguments\":{\"ids\":[\"$hash\"],\"queuePosition\":$i,\"bandwidthPriority\":$prio$extra}}" >/dev/null
        i=$((i + 1))
      done
      read -r s0 e0 _ <<< "${itens[0]}"
      log "serie=$TITULO grab=S${TMP_EPS}E${EP_EPS} | fila ordenada: ${#itens[@]} torrent(s), ${PRIMEIROS} com prioridade alta, ${packs} pack(s) sequencial (primeiro = S${s0}E${e0})"
      return 0
    fi
    tent=$((tent + 1))
    sleep 5
  done
  log "serie=$TITULO grab=S${TMP_EPS}E${EP_EPS} | fila do Sonarr vazia apos ${TENTATIVAS} tentativas — nada feito"
}

# no Grab, joga o trabalho pro background e devolve o evento pro Sonarr na hora
( trabalha ) >/dev/null 2>&1 &
disown 2>/dev/null || true
exit 0
