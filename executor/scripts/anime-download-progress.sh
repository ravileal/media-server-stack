#!/bin/bash
# ============================================================
# anime-download-progress.sh — command do hub-executor (topic download.progress.tick)
#
# O Transmission nao tem callback de progresso: o gancho nativo (`script-torrent-done`) so'
# fala no fim. Este command e' o adaptador do relogio: a atividade `download-progress-tick`
# publica um tick a cada 15 s, este script pergunta o retrato do cliente e DEVOLVE o dado
# no stdout. Quem publica e' o hub, nos destinos que o subscriber declara em `outputs`: isto
# e' o mesmo fan-out de qualquer event — delivery com retry para quem declarou webhook e
# mensagem ao vivo no stream — sem o script conhecer o caminho HTTP de escrita.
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
#        HUB_URL, TRANSMISSION_URL / TRANSMISSION_USER / TRANSMISSION_PASS,
#        ANIME_API_URL (opcional: a fila do tracker diz quais hashes sao anime em voo; sem ela
#        o filtro cai no label/diretorio, como antes).
# Output: o retrato em JSON no stdout. O subscriber declara dois outputs em `download.progress`
#         — `{"kind":"event"}` (entrega duravel, fan-out normal) e `{"kind":"stream"}` (canal
#         ao vivo) — e o hub publica o mesmo JSON nos dois. O script nao faz POST: escrever no
#         hub e' contrato declarado no events.json, nao codigo espalhado por command.
#
# So' publica enquanto ha' trabalho em andamento (torrent incompleto em status
# 1..4 = check-wait/checking/download-wait/downloading). Terminado ou parado o ultimo
# torrent em andamento, o script nao publica nada — o fim quem anuncia e' o
# `download.completed` do gancho do Transmission, nao uma barra em 100%.
#
# Exit codes (o hub retenta com != 0):
#   0  gate fechado, nada em andamento, ou retrato devolvido no stdout
#   1  falha de RPC / hub inalcancavel no gate (retry do tick e' inofensivo: a idempotency key
#      do output e' (subscriber, event do tick, topico, indice), entao o mesmo slot nao duplica)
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
# Default so' quando a variavel esta AUSENTE (`-`, nao `:-`): vazio e' escolha do operador e
# significa "este criterio nao filtra" — com `:-` um vazio viraria o default em silencio e o
# filtro que o operador desligou continuaria ligado.
LABEL="${ANIME_DOWNLOAD_LABEL-anime-tracker}"
ANIME_DIR_PATH="${ANIME_DOWNLOAD_DIR-/downloads/anime}"
ANIME_DIR_PATH="${ANIME_DIR_PATH%/}"   # /downloads/anime/ e /downloads/anime sao o mesmo diretorio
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

# ---------- hashes em voo na fila do tracker ----------
# Label e diretorio sao escritos no MOMENTO do add: um torrent que ja' estava no cliente
# (add manual, linha de um deploy anterior) nao tem nenhum dos dois e sumiria do retrato
# mesmo baixando. A fila do anime-tracker e' a fonte da verdade de "isto e' um anime" e ja'
# carrega o `source.infoHash` que a pagina usa no join — os hashes dela entram como terceiro
# criterio do filtro. ANIME_API_URL vazio (stack sem api) desliga o criterio e nada muda.
API_URL="${ANIME_API_URL:-}"
QUEUE_HASHES='[]'
if [ -n "$API_URL" ]; then
  if body=$(curl -sS --max-time "$CURL_TIMEOUT" "${API_URL%/}/api/v1/queue" 2>"$WORK_DIR/err"); then
    QUEUE_HASHES=$(printf '%s' "$body" | jq -c '
      [ .[]?
        | select((.phase // "") == "downloading")
        | (.source.infoHash // "" | ascii_downcase)
        | select(length > 0) ] | unique' 2>/dev/null) || QUEUE_HASHES='[]'
  else
    log "queue: api unreachable at ${API_URL%/}/api/v1/queue ($(tr -d '\n' < "$WORK_DIR/err")) — matching by label/dir only"
  fi
  [ -n "$QUEUE_HASHES" ] || QUEUE_HASHES='[]'
  log "queue: $(printf '%s' "$QUEUE_HASHES" | jq -r 'length') anime hash(es) in flight"
fi

if ! RESP=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"fields\":$TORRENT_FIELDS}}"); then
  exit 1
fi

SAMPLED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
# O filtro (label/diretorio + "so' em andamento") mora em lib/anime-filter.jq para poder ser
# testado sem hub nem Transmission (tests/anime-filter.test.sh); os argumentos sao os mesmos.
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TORRENTS=$(printf '%s' "$RESP" | jq -c \
  --arg label "$LABEL" --arg dir "$ANIME_DIR_PATH" --argjson hashes "$QUEUE_HASHES" \
  -f "$SCRIPT_DIR/lib/anime-filter.jq" 2>/dev/null) || {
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

# O stdout e' o unico canal de saida. O subscriber declara
#   outputs = [{kind: event, topic: download.progress}, {kind: stream, topic: download.progress}]
# e o hub publica este MESMO retrato nos dois planos: entrega duravel (fan-out com retry) e
# mensagem no canal ao vivo (SSE). Nenhum POST daqui: a escolha de onde escrever mora no
# events.json, declarada uma vez, em vez de repetida em cada command. A idempotency key e' do
# hub (`cmd:<subscriber>:<event do tick>:<topico>:<indice>`), entao retry/replay nao duplica.
printf '%s\n' "$PAYLOAD"
log "sampled $COUNT torrent(s) for $OUTPUT_TOPIC (tick ${EVENT_ID:-?})"
exit 0
