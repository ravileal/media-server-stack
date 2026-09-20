#!/bin/bash

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, date/curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
# ============================================================
# prioritize-episodes.sh — command do bus-executor (topic episode.grabbed)
#
# Faz os PRIMEIROS episodes de um anime baixarem primeiro, EM ORDEM:
# reordena a queue do Transmission DAQUELA series por season/episode
# (S01E01, S01E02, ...), da prioridade alta de banda aos primeiros N e, para
# torrents que cobrem varios episodes (season pack), liga o download
# sequencial pra o ep 1 ficar pronto antes.
#
# Input: WEBHOOK_BUS_EVENT (JSON) com titulo, series_id, episodes,
#          download_id, season.
# APIs por env (nunca fixas no codigo):
#   SONARR_URL, SONARR_API_KEY, TRANSMISSION_URL,
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth).
# Output: stdout/stderr (o hub guarda em tentativas.output). Sem log em file.
# Sincrono: o polling roda em foreground; o timeout_ms do subscriber cobre a
# espera. Exit 0 no success/no-op; != 0 em failure de configuracao.
#
# Env opcional (mesmos names de antes):
#   PRIORIZA_EPS_PRIMEIROS=3   quantos eps ganham prioridade alta de banda
#   PRIORIZA_EPS_BAIXOS=0      1 = o resto vai pra prioridade BAIXA
#   PRIORIZA_EPS_SEQUENCIAL=1  1 = pack de episodes baixa os pedacos em ordem
#   PRIORIZA_EPS_POR_ARQUIVO=1 1 = em season pack, marca ARQUIVO por file
#   PRIORIZA_EPS_PRIMEIROS_PACK=2 quantos files do pack entram na frente
#   PRIORIZA_EPS_TENTATIVAS=20 tentativas de 5s esperando a queue do Sonarr
#
# ACOPLAMENTO COM O TIMEOUT DO HUB (importante): estas tentativas sao a ESPERA MAXIMA deste
# script — 20 x 5s = 100s. O `timeout_ms` do subscriber no events.json tem que ser MAIOR que
# isso, porque depois de achar a fila o script ainda faz chamadas de rede (fila do Sonarr +
# handshake de 2 etapas do Transmission, 2 requisicoes por torrent). Se o timeout for proximo
# dos 100s, a fila pode encher na ultima tentativa e o hub mata o processo no meio do trabalho
# real. Medido em 20/09/2026: estava 120s (folga de 20s, apertado) -> ajustado para 240s.
#
# Ao mudar PRIORIZA_EPS_TENTATIVAS, ajuste o `timeout_ms` do subscriber `prioritize-episodes`.
#
# Idempotente: reordenar de new converge pro mesmo estado.
# ============================================================
set -u

SONARR_URL="${SONARR_URL:?SONARR_URL nao definido}"
SONARR_API_KEY="${SONARR_API_KEY:?SONARR_API_KEY nao definido}"
TRANSMISSION_URL="${TRANSMISSION_URL:?TRANSMISSION_URL nao definido}"
PRIMEIROS="${PRIORIZA_EPS_PRIMEIROS:-3}"
SEQUENCIAL="${PRIORIZA_EPS_SEQUENCIAL:-1}"
POR_ARQUIVO="${PRIORIZA_EPS_POR_ARQUIVO:-1}"
PRIMEIROS_PACK="${PRIORIZA_EPS_PRIMEIROS_PACK:-2}"
ATTEMPTS="${PRIORIZA_EPS_TENTATIVAS:-20}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*"; }

# ---------- event ----------
EVENT_JSON="${WEBHOOK_BUS_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "sem WEBHOOK_BUS_EVENT — nada a fazer"
  exit 2
fi
SID=$(printf '%s' "$EVENT_JSON" | jq -r '.series_id // empty' 2>/dev/null)
TITLE=$(printf '%s' "$EVENT_JSON" | jq -r '.title // "?"' 2>/dev/null)
EP_EPS=$(printf '%s' "$EVENT_JSON" | jq -r '.episodes // "?"' 2>/dev/null)
TMP_EPS=$(printf '%s' "$EVENT_JSON" | jq -r '.season // 0' 2>/dev/null)
DOWNLOAD_ID=$(printf '%s' "$EVENT_JSON" | jq -r '.download_id // empty' 2>/dev/null)

[ -n "$SID" ] || { log "sem series_id no event — nada a fazer"; exit 0; }

# ---------- RPC do Transmission (handshake do session-id) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS:-}")
fi

TR_SID=""
tr_call() {  # tr_call '<json com method+arguments>' -> corpo da resposta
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

# ---------- trabalho (sincrono) ----------
tent=0
while [ "$tent" -lt "$ATTEMPTS" ]; do
  queue=$(curl -s -m 20 -H "X-Api-Key: $SONARR_API_KEY" \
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
    log "series=$TITLE grab=S${TMP_EPS}E${EP_EPS} download=${DOWNLOAD_ID:-?} | queue ordenada: ${#itens[@]} torrent(s), ${PRIMEIROS} com prioridade alta, ${packs} pack(s) sequencial (primeiro = S${s0}E${e0})"
    exit 0
  fi
  tent=$((tent + 1))
  sleep 5
done
log "series=$TITLE grab=S${TMP_EPS}E${EP_EPS} | queue do Sonarr vazia apos ${ATTEMPTS} tentativas — nada feito"
exit 0
