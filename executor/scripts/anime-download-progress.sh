#!/bin/bash
# ============================================================
# anime-download-progress.sh — command do hub-executor (topic download.progress.tick)
#
# O Transmission nao tem callback de progresso: o gancho nativo (`script-torrent-done`) so'
# fala no fim. Este command e' o adaptador do relogio: a atividade `download-progress-tick`
# publica um tick a cada minuto, este script pergunta o retrato do cliente e DEVOLVE o dado
# pelo caminho normal de producer (/events/<topico>), para o fan-out ser o mesmo de qualquer
# event — delivery com retry para quem declarou webhook e mensagem ao vivo no stream.
#
# GATE ("so' roda se alguem escuta"): a amostragem inteira e' condicional ao topico de saida
# `download.progress` ter consumidor AGORA — um subscriber `active` declarado no hub OU uma
# conexao aberta no stream (SSE). Sem consumidor o script sai 0 sem perguntar nada ao
# Transmission e sem publicar: nenhum event, nenhuma delivery, nenhuma linha no banco.
# Ou seja: a atividade fica agendada para sempre, mas o custo real (RPC + escrita) so'
# existe no periodo em que ha' alguem consumindo.
#
# Input: EVENT_HUB_EVENT (o tick, `{"reason":"schedule"}` — o conteudo nao e' usado),
#        EVENT_HUB_EVENT_ID (vira a idempotency key do event publicado),
#        HUB_URL, TRANSMISSION_URL / TRANSMISSION_USER / TRANSMISSION_PASS.
# Output: o retrato em JSON no stdout (o subscriber declara output_kind=stream +
#         output_topic, entao ele tambem vira mensagem no canal ao vivo) e o MESMO JSON
#         postado em POST /events/download.progress (entrega duravel).
#
# So' publica enquanto ha' trabalho em andamento (torrent incompleto em status
# 1..4 = check-wait/checking/download-wait/downloading). Terminado ou parado o ultimo
# torrent em andamento, o script nao publica nada — o fim quem anuncia e' o
# `download.completed` do gancho do Transmission, nao uma barra em 100%.
#
# Exit codes (o hub retenta com != 0):
#   0  gate fechado, nada em andamento, ou retrato publicado
#   1  falha de RPC / hub inalcancavel / publish recusado (retry do tick e' inofensivo:
#      a idempotency key e' o id do tick, entao o mesmo slot nao duplica event)
#   2  configuracao invalida (sem HUB_URL)
#
# Time budget: cada curl e' capado em ANIME_DOWNLOAD_CURL_TIMEOUT (10 s), o script inteiro
# sob `timeout 25` e o subscriber declara timeout_ms 30000. Nao suba o timeout do
# subscriber sem subir este cap.
# ============================================================
set -euo pipefail

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do container) —
# sem isto, curl/jq somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | anime-download-progress | $*" >&2; }

# ---------- hard cap around the whole script ----------
# A guard var impede que o re-exec entre em loop: so' o processo de fora embrulha.
if [ -z "${ANIME_DOWNLOAD_PROGRESS_UNDER_TIMEOUT:-}" ]; then
  export ANIME_DOWNLOAD_PROGRESS_UNDER_TIMEOUT=1
  if command -v timeout >/dev/null 2>&1; then
    rc=0
    timeout --signal=TERM 25 bash "$0" "$@" || rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      log "hard cap of 25s reached — giving up so the hub can retry"
      exit 1
    fi
    exit "$rc"
  fi
fi

HUB_URL="${HUB_URL:-http://hub:8095}"
HUB_URL="${HUB_URL%/}"
OUTPUT_TOPIC="${ANIME_DOWNLOAD_PROGRESS_TOPIC:-download.progress}"
TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"
CURL_TIMEOUT="${ANIME_DOWNLOAD_CURL_TIMEOUT:-10}"
# Label que o transmission-add.sh poe no torrent do anime; o diretorio entra como segundo
# criterio para o caso de um torrent antigo (sem label) que a fila do tracker ainda mostra.
LABEL="${ANIME_DOWNLOAD_LABEL:-anime-tracker}"
ANIME_DIR_PATH="${ANIME_DOWNLOAD_DIR:-/downloads/anime}"
EVENT_ID="${EVENT_HUB_EVENT_ID:-}"

if [ -z "$HUB_URL" ]; then
  log "invalid config: HUB_URL is empty"
  exit 2
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/anime-download-progress.XXXXXX")
trap 'rm -rf "$WORK_DIR"' EXIT

hub_get() {  # hub_get <path> -> body on stdout; 0 = HTTP 200
  local path="$1" code
  code=$(curl -sS --max-time "$CURL_TIMEOUT" -o "$WORK_DIR/out" -w '%{http_code}' \
              "$HUB_URL$path" 2>"$WORK_DIR/err") || {
    log "hub unreachable: $HUB_URL$path ($(tr -d '\n' < "$WORK_DIR/err"))"
    return 1
  }
  if [ "$code" != "200" ]; then
    log "hub answered HTTP $code on $path"
    return 1
  fi
  cat "$WORK_DIR/out"
}

# ---------- gate: alguem escuta o topico de saida? ----------
# Duas metades independentes:
#   subscriber  -> declaracao ativa no hub (o consumidor que recebe delivery, ex.: a api
#                  do anime-tracker por webhook);
#   presence    -> conexao SSE viva agora (presenca e' contada em memoria, nao na tabela:
#                  `subscribers` guarda declaracao, nao conexao).
# Qualquer uma abre o gate. Nenhuma das duas = ninguem para receber o retrato.
gate_open() {
  local topics presence subs listeners

  if ! topics=$(hub_get /topics); then
    return 2
  fi
  subs=$(printf '%s' "$topics" | jq -r --arg t "$OUTPUT_TOPIC" '
    [ .[] | select(.name == $t) | .subscribers[]? | select(.active == true or .active == 1) ]
    | length' 2>/dev/null || echo 0)

  if ! presence=$(hub_get /stream/stats); then
    return 2
  fi
  listeners=$(printf '%s' "$presence" | jq -r --arg t "$OUTPUT_TOPIC" '
    ((.topics[$t] // 0) + (.wildcard // 0))' 2>/dev/null || echo 0)

  log "gate: subscribers=${subs:-0} stream_listeners=${listeners:-0} topic=$OUTPUT_TOPIC"
  if [ "${subs:-0}" -gt 0 ] || [ "${listeners:-0}" -gt 0 ]; then
    return 0
  fi
  return 1
}

# ---------- Transmission RPC (handshake 409) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ] && [ -n "${TRANSMISSION_PASS:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS}")
fi

TR_SID=""
rpc() {  # rpc '<json with method+arguments>' -> response body on stdout
  local body="$1" attempt code
  for attempt in 1 2; do
    code=$(curl -sS --max-time "$CURL_TIMEOUT" \
               -o "$WORK_DIR/body" -D "$WORK_DIR/headers" -w '%{http_code}' \
               ${TR_AUTH[@]+"${TR_AUTH[@]}"} \
               -H "X-Transmission-Session-Id: $TR_SID" \
               -H 'Content-Type: application/json' \
               --data "$body" "$TRANSMISSION_URL" 2>"$WORK_DIR/err") || {
      log "rpc failed: cannot reach $TRANSMISSION_URL ($(tr -d '\n' < "$WORK_DIR/err"))"
      return 1
    }
    if [ "$code" = "409" ]; then
      # Debian ships mawk, which has no IGNORECASE: compare the lowercased field.
      TR_SID=$(awk 'tolower($1) == "x-transmission-session-id:" { print $2; exit }' "$WORK_DIR/headers" \
               | tr -d '\r')
      if [ -z "$TR_SID" ]; then
        log "rpc failed: HTTP 409 without an X-Transmission-Session-Id header"
        return 1
      fi
      log "handshake: got session id on 409, retrying (attempt $((attempt + 1)))"
      continue
    fi
    if [ "$code" != "200" ]; then
      log "rpc failed: HTTP $code from $TRANSMISSION_URL"
      head -c 400 "$WORK_DIR/body" >&2 || true
      echo >&2
      return 1
    fi
    cat "$WORK_DIR/body"
    return 0
  done
  log "rpc failed: still HTTP 409 after the session-id retry"
  return 1
}

# `hashString` e' o mesmo id que a fila do tracker guarda em `info_hash` (chave do join);
# `percentDone`/`rateDownload`/`eta` sao os campos que nenhum outro cliente do stack pede.
TORRENT_FIELDS='["id","hashString","name","labels","downloadDir","percentDone","rateDownload","rateUpload","eta","status","leftUntilDone","totalSize","downloadedEver","uploadRatio","error","errorString"]'

# ---------- main ----------
gate_rc=0
gate_open || gate_rc=$?
case "$gate_rc" in
  0) ;;
  1) log "gate closed: no subscriber and no stream listener on $OUTPUT_TOPIC — nothing sampled"
     exit 0 ;;
  *) exit 1 ;;
esac

if ! RESP=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"fields\":$TORRENT_FIELDS}}"); then
  exit 1
fi

SAMPLED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
TORRENTS=$(printf '%s' "$RESP" | jq -c \
  --arg label "$LABEL" --arg dir "$ANIME_DIR_PATH" '
  [ .arguments.torrents[]?
    # somente o torrent do anime: label do transmission-add ou o diretorio de download
    | select(
        (($label != "") and ((.labels // []) | index($label) != null))
        or ((.downloadDir // "") | startswith($dir))
      )
    # somente o que esta em andamento: falta de bytes E status 1..4
    # (1 check-wait, 2 checking, 3 download-wait, 4 downloading). Parado/parado-para-seed
    # com falta de bytes nao entra: senao um torrent abandonado publicaria a cada tick.
    | select((.leftUntilDone // 0) > 0)
    | (.status // 0) as $st
    | select([1,2,3,4] | index($st) != null)
    | {
        info_hash: (.hashString // "" | ascii_downcase),
        name: (.name // ""),
        percent: (((.percentDone // 0) * 1000 | round) / 10),
        rate_download: (.rateDownload // 0),
        rate_upload: (.rateUpload // 0),
        eta_seconds: (.eta // -1),
        status: (.status // 0),
        left_bytes: (.leftUntilDone // 0),
        total_bytes: (.totalSize // 0),
        downloaded_bytes: (.downloadedEver // 0),
        download_dir: (.downloadDir // ""),
        error: (.error // 0),
        error_string: (.errorString // "")
      }
  ]' 2>/dev/null) || {
  log "invalid response from $TRANSMISSION_URL: arguments.torrents not parseable"
  exit 1
}

COUNT=$(printf '%s' "$TORRENTS" | jq -r 'length')
if [ "${COUNT:-0}" -eq 0 ]; then
  log "idle: no anime torrent in progress (nothing to publish)"
  exit 0
fi

PAYLOAD=$(jq -c -n --argjson torrents "$TORRENTS" --arg ts "$SAMPLED_AT" --argjson n "$COUNT" \
  '{event: "download.progress", source: "transmission", sampled_at: $ts, count: $n, torrents: $torrents}')

# 1) entrega duravel: o event entra no topico e o hub faz o fan-out normal (webhook com
#    retry, dashboard, rastro). A key e' o id do tick: retry do command nao duplica o event.
code=$(curl -sS --max-time "$CURL_TIMEOUT" \
            -o "$WORK_DIR/publish" -w '%{http_code}' \
            -H 'Content-Type: application/json' \
            -H "X-Idempotency-Key: ${OUTPUT_TOPIC}:${EVENT_ID:-$(date +%s)}" \
            --data "$PAYLOAD" "$HUB_URL/events/$OUTPUT_TOPIC" 2>"$WORK_DIR/err") || {
  log "publish failed: hub unreachable on POST /events/$OUTPUT_TOPIC ($(tr -d '\n' < "$WORK_DIR/err"))"
  exit 1
}
case "$code" in
  200|202) ;;
  *) log "publish rejected: HTTP $code on POST /events/$OUTPUT_TOPIC ($(head -c 300 "$WORK_DIR/publish"))"
     exit 1 ;;
esac

# 2) canal ao vivo: o stdout vira mensagem no stream (output_kind=stream no subscriber).
#    Publicar nos dois planos e' de proposito: quem consome por delivery (a api do tracker)
#    e quem consome por SSE veem o mesmo retrato, e nenhum dos dois depende do outro.
printf '%s\n' "$PAYLOAD"
log "published $COUNT torrent(s) to $OUTPUT_TOPIC (event ${EVENT_ID:-?})"
