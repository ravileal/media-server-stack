#!/bin/bash
# ============================================================
# transmission-add.sh — command do hub-executor (topic download.queued)
#
# Adds ONE torrent to Transmission, exactly once. The anime-tracker publishes
# download.queued when a release is grabbed; this command is the other end of
# that contract: it takes the magnet (or the .torrent URL) from the event and
# hands it to the download client.
#
# Input: EVENT_HUB_EVENT (JSON) with download_id, magnet or torrent_url,
#        info_hash, title, series_id, season, episodes (docs/contracts.md:
#        "download.queued").
# APIs por env (nunca fixas no codigo):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth)
# Output: stdout/stderr (o hub guarda em attempts.output). Sem log em file.
#   Os log lines vao para stderr de proposito: o corpo do RPC e lido por
#   command substitution, e um log em stdout entraria no JSON.
#
# Exit codes (o hub retenta com != 0):
#   0  torrent added, or already present (no duplicate)
#   2  invalid event (no event JSON, no magnet and no torrent_url)
#   1  RPC failure (unreachable, HTTP != 200, Transmission refused the add)
#
# Idempotent by design: `torrent-get` by hash first; when the torrent is
# already there it logs `already-added` and exits 0. Transmission itself also
# answers `duplicate torrent` for a second add of the same hash, which is
# treated the same way (the disk never gets two copies).
#
# Time budget: every curl is capped at TRANSMISSION_ADD_CURL_TIMEOUT (20 s) and
# the whole script re-execs under `timeout 60`, well inside the subscriber's
# timeout_ms (120 s) in scripts/events.json. Do not raise the subscriber
# timeout without raising this cap.
# ============================================================
set -euo pipefail

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | transmission-add | $*" >&2; }

# ---------- hard cap around the whole script ----------
# The guard var keeps the re-exec from looping: only the outer process wraps.
if [ -z "${TRANSMISSION_ADD_UNDER_TIMEOUT:-}" ]; then
  export TRANSMISSION_ADD_UNDER_TIMEOUT=1
  if command -v timeout >/dev/null 2>&1; then
    rc=0
    timeout --signal=TERM 60 bash "$0" "$@" || rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      log "hard cap of 60s reached — giving up so the hub can retry"
      exit 1
    fi
    exit "$rc"
  fi
fi

TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"
CURL_TIMEOUT="${TRANSMISSION_ADD_CURL_TIMEOUT:-20}"
DOWNLOAD_DIR="${TRANSMISSION_ADD_DOWNLOAD_DIR:-/downloads/anime}"
LABEL="anime-tracker"

# ---------- event ----------
EVENT_JSON="${EVENT_HUB_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "invalid event: EVENT_HUB_EVENT is empty — nothing to add"
  exit 2
fi
if ! printf '%s' "$EVENT_JSON" | jq -e . >/dev/null 2>&1; then
  log "invalid event: EVENT_HUB_EVENT is not valid JSON — nothing to add"
  exit 2
fi

jval() { printf '%s' "$EVENT_JSON" | jq -r "$1 // empty" 2>/dev/null; }

DOWNLOAD_ID=$(jval '.download_id')
MAGNET=$(jval '.magnet')
TORRENT_URL=$(jval '.torrent_url')
INFO_HASH=$(jval '.info_hash')
TITLE=$(jval '.title')
[ -n "$TITLE" ] || TITLE=$(jval '.series_title')

SOURCE=""
if [ -n "$MAGNET" ]; then
  SOURCE="$MAGNET"
elif [ -n "$TORRENT_URL" ]; then
  SOURCE="$TORRENT_URL"
else
  log "invalid event: no magnet and no torrent_url (download_id=${DOWNLOAD_ID:-?}, title=${TITLE:-?})"
  exit 2
fi

# info_hash may be missing from the event; the magnet carries it (xt=urn:btih:).
if [ -z "$INFO_HASH" ]; then
  INFO_HASH=$(printf '%s' "$MAGNET" | sed -n 's/.*[?&]xt=urn:btih:\([A-Za-z0-9]*\).*/\1/p')
fi
INFO_HASH=$(printf '%s' "$INFO_HASH" | tr 'A-Z' 'a-z')

# ---------- RPC (session-id handshake) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ] && [ -n "${TRANSMISSION_PASS:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS}")
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/transmission-add.XXXXXX")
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

# ---------- already there? ----------
if [ -n "$INFO_HASH" ]; then
  existing=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":[\"id\",\"hashString\",\"name\",\"downloadDir\"]}}") || exit 1
  count=$(printf '%s' "$existing" | jq -r '.arguments.torrents | length' 2>/dev/null || echo 0)
  result=$(printf '%s' "$existing" | jq -r '.result // empty' 2>/dev/null || true)
  if [ "$result" != "success" ]; then
    log "rpc failed: torrent-get answered result=$result"
    exit 1
  fi
  if [ "${count:-0}" -gt 0 ]; then
    name=$(printf '%s' "$existing" | jq -r '.arguments.torrents[0].name // "?"')
    log "already-added: \"$name\" ($INFO_HASH) is in Transmission — no duplicate (download_id=${DOWNLOAD_ID:-?})"
    exit 0
  fi
else
  log "no info_hash in the event and none in the magnet — relying on Transmission's duplicate check"
fi

# ---------- add ----------
add_args=$(jq -nc --arg src "$SOURCE" --arg dir "$DOWNLOAD_DIR" --arg label "$LABEL" \
  '{filename: $src, "download-dir": $dir, paused: false, labels: [$label]}')

add_once() {  # add_once <arguments-json> -> response body
  local args="$1"
  rpc "{\"method\":\"torrent-add\",\"arguments\":$args}"
}

if ! added=$(add_once "$add_args"); then
  exit 1
fi
add_result=$(printf '%s' "$added" | jq -r '.result // empty')

if [ "$add_result" != "success" ]; then
  # Transmission < 3 rejects unknown arguments ("labels") with a non-success
  # result — drop the label and retry once so the download still starts.
  log "torrent-add rejected labels (result=$add_result) — retrying without labels"
  add_args=$(jq -nc --arg src "$SOURCE" --arg dir "$DOWNLOAD_DIR" \
    '{filename: $src, "download-dir": $dir, paused: false}')
  if ! added=$(add_once "$add_args"); then
    exit 1
  fi
  add_result=$(printf '%s' "$added" | jq -r '.result // empty')
fi

if [ "$add_result" != "success" ]; then
  log "rpc failed: torrent-add result=$add_result"
  printf '%s' "$added" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi

added_hash=$(printf '%s' "$added" | jq -r '.arguments["torrent-added"].hashString // empty')
dup_hash=$(printf '%s' "$added" | jq -r '.arguments["torrent-duplicate"].hashString // empty')

if [ -n "$dup_hash" ]; then
  dup_name=$(printf '%s' "$added" | jq -r '.arguments["torrent-duplicate"].name // "?"')
  log "already-added: \"$dup_name\" ($dup_hash) was already in Transmission — no duplicate (download_id=${DOWNLOAD_ID:-?})"
  exit 0
fi
if [ -z "$added_hash" ]; then
  log "rpc failed: torrent-add answered success without torrent-added in the payload"
  printf '%s' "$added" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi

added_name=$(printf '%s' "$added" | jq -r '.arguments["torrent-added"].name // "?"')
log "added: \"$added_name\" ($added_hash) dir=$DOWNLOAD_DIR download_id=${DOWNLOAD_ID:-?} title=${TITLE:-?}"
exit 0
