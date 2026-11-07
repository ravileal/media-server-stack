#!/bin/bash
# ============================================================
# torrent-health.sh — command do hub-executor (probe SINCRONO, sem topico)
#
# Responde, em UM documento JSON no stdout, POR QUE um torrent esta parado:
# quantos peers estao conectados de fato, se o tracker ainda anuncia seeds, ha'
# quanto tempo o torrent esta ocioso e um veredito grosseiro. O anime-tracker
# publica download.progress com a porcentagem, mas nao o motivo; este command e'
# o motivo. Ele nao publica nada, nao agenda nada e nao cria topico: o hub roda
# num container descartavel (POST /run) e devolve o JSON para quem perguntou.
#
# Input: EVENT_HUB_EVENT (JSON):
#   { "info_hash": "0123...40 hex...", "download_id": "uuid" }
# `download_id` e' informativo (ecoado quando presente, nunca confiado);
# `info_hash` e' obrigatorio e normalizado por lib/info-hash.sh.
#
# APIs por env (nunca fixas no codigo):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth)
#
# Output: exatamente UM objeto JSON no stdout, nada mais. Os log lines vao para
# stderr de proposito: o stdout e' a resposta lida verbatim pelo hub/tracker.
#
# Exit codes (o hub reporta exit_code e ok = exit_code == 0):
#   0  um veredito foi produzido — INCLUSIVE "missing". O veredito fala do
#      torrent; o exit code fala da sonda.
#   1  falha de RPC (inalcancavel, HTTP != 200, torrent-get recusado/resposta
#      ilegivel) — o hub pode retentar.
#   2  input invalido (sem EVENT_HUB_EVENT, JSON quebrado, sem info_hash usavel).
#
# Read-only e idempotente: UM unico RPC (torrent-get), nunca recently-active,
# nunca um segundo call, e nada e' adicionado/iniciado/parado/removido.
#
# Time budget: cada curl e' capado em TORRENT_HEALTH_CURL_TIMEOUT (10 s) e o
# script inteiro re-executa sob `timeout 20`, dentro do timeout_ms de 30 s do
# caller. Nao suba o timeout do caller sem subir este cap.
# ============================================================
set -euo pipefail

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | torrent-health | $*" >&2; }

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/info-hash.sh
. "$SCRIPT_DIR/lib/info-hash.sh"

# ---------- hard cap around the whole script ----------
# A guard var impede que o re-exec entre em loop: so' o processo de fora embrulha.
if [ -z "${TORRENT_HEALTH_UNDER_TIMEOUT:-}" ]; then
  export TORRENT_HEALTH_UNDER_TIMEOUT=1
  if command -v timeout >/dev/null 2>&1; then
    rc=0
    timeout --signal=TERM 20 bash "$0" "$@" || rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      log "hard cap of 20s reached — no verdict, giving up so the hub can retry"
      exit 1
    fi
    exit "$rc"
  fi
fi

TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"
CURL_TIMEOUT="${TORRENT_HEALTH_CURL_TIMEOUT:-10}"
MIN_AGE="${TORRENT_HEALTH_MIN_AGE:-120}"
IDLE_SECONDS="${TORRENT_HEALTH_IDLE_SECONDS:-600}"
case "$CURL_TIMEOUT" in ''|*[!0-9]*) CURL_TIMEOUT=10 ;; esac
case "$MIN_AGE" in ''|*[!0-9]*) MIN_AGE=120 ;; esac
case "$IDLE_SECONDS" in ''|*[!0-9]*) IDLE_SECONDS=600 ;; esac

# ---------- event ----------
EVENT_JSON="${EVENT_HUB_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "invalid event: EVENT_HUB_EVENT is empty — nothing to probe"
  exit 2
fi
if ! printf '%s' "$EVENT_JSON" | jq -e . >/dev/null 2>&1; then
  log "invalid event: EVENT_HUB_EVENT is not valid JSON — nothing to probe"
  exit 2
fi

jval() { printf '%s' "$EVENT_JSON" | jq -r "$1 // empty" 2>/dev/null; }

DOWNLOAD_ID=$(jval '.download_id')
if ! INFO_HASH=$(normalise_info_hash "$(jval '.info_hash')"); then
  log "invalid event: no usable info_hash (download_id=${DOWNLOAD_ID:-?})"
  exit 2
fi

# ---------- RPC (session-id handshake) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ] && [ -n "${TRANSMISSION_PASS:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS}")
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/torrent-health.XXXXXX")
trap 'rm -rf "$WORK_DIR"' EXIT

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
      # awk exits on the first hit, so nothing downstream sees SIGPIPE.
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

# Os mesmos campos que a fila do tracker precisa para explicar o porque: estado,
# progresso, peers, datas de idade/ociosidade e o que cada tracker respondeu.
TORRENT_FIELDS='["id","name","hashString","status","percentDone","rateDownload","rateUpload","eta","addedDate","activityDate","peersConnected","peersSendingToUs","peersGettingFromUs","trackers","trackerStats","error","errorString","downloadDir","labels"]'

# ---------- the one and only RPC ----------
if ! RESP=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":$TORRENT_FIELDS}}"); then
  exit 1
fi

RESULT=$(printf '%s' "$RESP" | jq -r '.result // empty' 2>/dev/null || true)
if [ "$RESULT" != "success" ]; then
  log "rpc failed: torrent-get answered result=$RESULT"
  printf '%s' "$RESP" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi
if ! printf '%s' "$RESP" | jq -e '.arguments.torrents | type == "array"' >/dev/null 2>&1; then
  log "rpc failed: torrent-get response has no arguments.torrents array"
  exit 1
fi

# ---------- verdict ----------
# Toda a aritmetica e a decisao ficam no jq (legivel e testavel); o bash so'
# entrega o relogio e os limites. Regras, na ordem — a primeira que casa vence:
#   missing   o cliente nao tem o hash
#   complete  percentDone >= 1
#   stopped   stopped/seeding/seed-wait/checking/check-wait
#   no_peers  incompleto, 0 peers, age >= TORRENT_HEALTH_MIN_AGE
#   idle      incompleto, >0 peers, rateDownload == 0, idle >= TORRENT_HEALTH_IDLE_SECONDS
#   healthy   o resto
CHECKED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
NOW=$(date +%s)

OUT=$(printf '%s' "$RESP" | jq -c \
  --arg hash "$INFO_HASH" \
  --arg checked_at "$CHECKED_AT" \
  --arg download_id "$DOWNLOAD_ID" \
  --argjson now "$NOW" \
  --argjson min_age "$MIN_AGE" \
  --argjson idle_threshold "$IDLE_SECONDS" '
  def status_name:
    { "0": "stopped",
      "1": "check-wait",
      "2": "checking",
      "3": "download-wait",
      "4": "downloading",
      "5": "seed-wait",
      "6": "seeding"
    }[(. | tostring)] // "unknown";

  def iso_time:
    if (type == "number") and . > 0 then (try todateiso8601 catch null) else null end;

  def announce_host:
    (. // "")
    | sub("^[A-Za-z][A-Za-z0-9+.-]*://"; "")
    | sub("/.*$"; "");

  # "announce" eh o desfecho do ultimo announce: success, failure ou pending
  # (nunca anunciou). O seeds/leechers -1 do Transmission significa "o tracker
  # nunca respondeu" e atravessa intacto — nao vira 0.
  def tracker_entry:
    {
      host: (if (.host // "") != "" then .host else (.announce | announce_host) end),
      announce: (
        if .lastAnnounceSucceeded == true then "success"
        elif (.hasAnnounced == true) then "failure"
        else "pending"
        end
      ),
      seeds: (.seederCount // -1),
      leechers: (.leecherCount // -1),
      last_announce_at: (.lastAnnounceTime | iso_time)
    };

  def rate_text:
    if . >= 1048576 then "\((((. / 1048576) * 10) | round) / 10) MiB/s"
    elif . >= 1024 then "\((((. / 1024) * 10) | round) / 10) KiB/s"
    else "\(.) B/s"
    end;

  def peers_text:
    if . == 1 then "1 peer connected" else "\(.) peers connected" end;

  (.arguments.torrents // []) as $list
  | ($list | length > 0) as $found
  | (if $found then $list[0] else {} end) as $tor
  | (if $found then (($tor.percentDone // 0) * 1000 | round) / 10 else 0 end) as $percent
  | (if $found then ($tor.status // 0) else 0 end) as $status
  | (if $found then (($tor.status // 0) | status_name) else "missing" end) as $status_name
  | (if $found and (($tor.addedDate // 0) > 0)
     then (($now - $tor.addedDate) | if . < 0 then 0 else . end)
     else 0 end) as $age
  # activityDate 0 no Transmission significa "nunca ativo": nesse caso a
  # ociosidade eh medida desde addedDate, senao a UI mostraria meio seculo.
  | (if ($found | not) then 0
     elif (($tor.activityDate // 0) > 0)
     then (($now - $tor.activityDate) | if . < 0 then 0 else . end)
     else $age end) as $idle
  | (if $found then ($tor.rateDownload // 0) else 0 end) as $rate
  | (if $found then ($tor.peersConnected // 0) else 0 end) as $peers
  | (if $found then ($tor.peersSendingToUs // 0) else 0 end) as $sending
  | (if $found then [($tor.trackerStats // [])[] | tracker_entry] else [] end) as $trackers
  | ($trackers | length) as $tracker_count
  | ([$trackers[].seeds | select(. >= 0)] | length) as $answered
  | ([$trackers[].seeds | select(. >= 0)] | add // 0) as $seeds_total
  | (if $tracker_count == 0 then "no tracker configured"
     elif $answered == 0 then "trackers never answered"
     elif $seeds_total == 1 then "tracker announced 1 seed"
     else "tracker announced \($seeds_total) seeds"
     end) as $tracker_phrase
  | (if ($found | not) then "missing"
     elif ($found and (($tor.percentDone // 0) >= 1)) then "complete"
     elif ($status_name | IN("stopped", "seeding", "seed-wait", "checking", "check-wait")) then "stopped"
     elif ($peers == 0 and $age >= $min_age) then "no_peers"
     elif ($peers > 0 and $rate == 0 and $idle >= $idle_threshold) then "idle"
     else "healthy"
     end) as $verdict
  | (if $verdict == "missing" then "hash not found in the download client"
     elif $verdict == "complete" then "download complete at \($percent)%"
     elif $verdict == "stopped" then "status \($status_name), not downloading"
     elif $verdict == "no_peers" then "0 peers connected, incomplete, idle \($idle)s, \($tracker_phrase)"
     elif $verdict == "idle" then "\($peers | peers_text), incomplete, no data for \($idle)s, \($tracker_phrase)"
     elif $rate > 0 then "\($peers | peers_text), downloading at \($rate | rate_text)"
     else "\($peers | peers_text), waiting for data"
     end) as $reason
  | {
      event: "torrent.health",
      info_hash: $hash,
      checked_at: $checked_at,
      found: $found,
      name: (if $found then ($tor.name // "") else "" end),
      status: $status,
      status_name: $status_name,
      percent: $percent,
      rate_download: $rate,
      eta_seconds: (if $found and (($tor.eta // -1) >= 0) then $tor.eta else null end),
      peers_connected: $peers,
      peers_sending: $sending,
      trackers: $trackers,
      age_seconds: $age,
      idle_seconds: $idle,
      error: (if $found then ($tor.error // 0) else 0 end),
      error_string: (if $found then ($tor.errorString // "") else "" end),
      verdict: $verdict,
      reason: $reason
    }
    + (if $download_id != "" then {download_id: $download_id} else {} end)
' 2>"$WORK_DIR/jqerr") || {
  log "failed to build the verdict: $(tr -d '\n' < "$WORK_DIR/jqerr")"
  exit 1
}

printf '%s\n' "$OUT"
