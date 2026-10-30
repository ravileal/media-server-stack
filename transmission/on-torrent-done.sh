#!/usr/bin/env bash
# on-torrent-done.sh — producer do fluxo de anime: torrent terminou -> hub /ingest.
#
# O Transmission chama este script no slot `script-torrent-done` (settings.json:
# `script-torrent-done-enabled` + `script-torrent-done-filename`, ligados pelo setup.sh
# com ANIME=1). O payload e' o contrato do producer `transmission` do events.json:
#
#   {"event":"torrent-done","hash":...,"name":...,"dir":...}
#      -> route `torrent-done` -> topico `download.completed`
#
# O app (anime-tracker) consome esse topico, importa os arquivos e publica
# `media.imported`. Nada aqui fala com o Sonarr nem com o app: so' com o hub.
#
# Seguro quando o Transmission chama mais de uma vez (o hub e' at-least-once e o
# proprio Transmission pode reexecutar o hook): o script nao guarda estado, so' faz
# POST; um segundo run publica o mesmo evento de novo e o consumidor deduplica por
# `hash`. Nada e' truncado nem sobrescrito (o log e' append).
#
# uso:
#   HUB_INGEST_URL=http://hub:8095/ingest?origem=transmission /config/on-torrent-done.sh
#
# O Transmission exporta TR_TORRENT_HASH/TR_TORRENT_NAME/TR_TORRENT_DIR antes de chamar.
# exits: 0 = hub aceitou (2xx); != 0 = desistiu depois das tentativas (motivo no log).
set -uo pipefail

CURL_MAX_TIME=10   # --max-time do curl (e timeout do fallback sem curl)
MAX_TRIES=3        # 1 tentativa + 2 retries
RETRY_SLEEP=2      # segundos entre tentativas
LOG_FILE="${ON_TORRENT_DONE_LOG:-}"
if [ -z "$LOG_FILE" ] && [ -w /config ]; then
  LOG_FILE="/config/on-torrent-done.log"
fi

log() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') | $*"
  # /config existe (e e' gravavel) no container do Transmission: log em append. Num
  # ambiente sem esse diretorio (o teste com `docker run bash:5`) a linha vai para o
  # stderr — o log nunca derruba o hook, e nada e' truncado.
  if [ -n "$LOG_FILE" ] && printf '%s\n' "$line" >>"$LOG_FILE" 2>/dev/null; then
    return 0
  fi
  printf '%s\n' "$line" >&2
}

json_escape() { # json_escape <string> -> string escapada para dentro de "..."
  local s="${1-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

post_with_curl() { # post_with_curl <url> <body>
  local url="$1" body="$2" resp code rc
  resp="$(printf '%s' "$body" | curl -sS --max-time "$CURL_MAX_TIME" -w '\n%{http_code}' \
    -H 'Content-Type: application/json' --data-binary @- "$url" 2>&1)"
  rc=$?
  code="${resp##*$'\n'}"
  if [ "$rc" = "0" ]; then
    case "$code" in
      2*) return 0 ;;
    esac
  fi
  log "curl falhou (exit=$rc http=${code:-?}) ${resp%$'\n'*}"
  return 1
}

post_with_tcp() { # post_with_tcp <url> <body> — fallback para image sem curl (bash:5)
  local url="$1" body="$2" rest hostport host port path bytes status_line code
  case "$url" in
    http://*) rest="${url#http://}" ;;
    *)
      log "sem curl e a url nao e' http: $url"
      return 1
      ;;
  esac
  case "$rest" in
    */*) hostport="${rest%%/*}"; path="/${rest#*/}" ;;
    *)   hostport="$rest"; path="/" ;;
  esac
  if [ "$hostport" = "${hostport##*:}" ]; then
    host="$hostport"; port=80
  else
    host="${hostport%%:*}"; port="${hostport##*:}"
  fi
  bytes="$(printf '%s' "$body" | wc -c | tr -d ' ')"
  # o { } e' necessario: `exec 3<>... 2>/dev/null` sem grupo deixaria o fd 2 apontando
  # para /dev/null pelo resto do script (redirecionamento de exec e' permanente).
  if ! { exec 3<>"/dev/tcp/$host/$port"; } 2>/dev/null; then
    log "fallback tcp: nao conectou em $host:$port"
    return 1
  fi
  # HTTP/1.0: sem chunked e o servidor fecha a conexao no fim da resposta.
  printf 'POST %s HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %s\r\n\r\n%s' \
    "$path" "$host" "$bytes" "$body" >&3 2>/dev/null || {
    log "fallback tcp: falhou escrevendo o request"
    exec 3<&- 3>&-
    return 1
  }
  status_line=""
  IFS= read -r -t "$CURL_MAX_TIME" status_line <&3 || true
  code="${status_line#HTTP/* }"
  code="${code%% *}"
  cat <&3 >/dev/null 2>&1 || true
  exec 3<&- 3>&-
  if [ -n "$code" ]; then
    case "$code" in
      2*) return 0 ;;
    esac
  fi
  log "fallback tcp falhou (status=${status_line:-sem resposta})"
  return 1
}

http_post() { # http_post <url> <body>
  if command -v curl >/dev/null 2>&1; then
    post_with_curl "$1" "$2"
  else
    post_with_tcp "$1" "$2"
  fi
}

main() {
  local hash="${TR_TORRENT_HASH:-}"
  local name="${TR_TORRENT_NAME:-}"
  local dir="${TR_TORRENT_DIR:-}"
  local url="${HUB_INGEST_URL:-http://hub:8095/ingest?origem=transmission}"
  local body attempt

  if [ -z "$hash" ]; then
    log "ERRO: TR_TORRENT_HASH vazio — sem hash nao ha' evento (name=${name:-?} dir=${dir:-?})"
    return 1
  fi

  body="$(printf '{"event":"torrent-done","hash":"%s","name":"%s","dir":"%s"}' \
    "$(json_escape "$hash")" "$(json_escape "$name")" "$(json_escape "$dir")")"

  log "torrent-done hash=$hash name=$name dir=$dir -> $url"
  attempt=1
  while :; do
    if http_post "$url" "$body"; then
      log "ok (tentativa $attempt/$MAX_TRIES)"
      return 0
    fi
    if [ "$attempt" -ge "$MAX_TRIES" ]; then
      log "ERRO: desisti depois de $MAX_TRIES tentativas (hash=$hash)"
      return 1
    fi
    sleep "$RETRY_SLEEP"
    attempt=$((attempt + 1))
  done
}

main "$@"
