#!/bin/bash
# ============================================================
# transmission-remove.sh — hub-executor command (topic file.removed)
#
# When the user deletes an episode file in the anime-tracker, the api unlinks the
# file and publishes `file.removed` carrying the `info_hash` of the torrent that
# produced it. This command drops that torrent from Transmission so the next grab
# of the same release downloads again instead of finding a "complete" torrent
# holding the space (and so a pack does not stay seeded after the user deleted it).
#
# Input: EVENT_HUB_EVENT (JSON) with `info_hash` (lower-case 40 hex, `null` when
#        the event came from Sonarr's EpisodeFileDelete — that payload has no hash).
# APIs by env (never hardcoded):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (empty = no auth)
# Output: stdout/stderr (the hub stores it in attempts.output). No log file.
#   Log lines go to stderr on purpose: the RPC body is read by command
#   substitution, and a log line on stdout would end up inside the JSON.
#
# Exit codes (the hub retries on != 0):
#   0  torrent removed, already absent, or no usable info_hash in the event
#   2  invalid event (no event JSON, not valid JSON)
#   1  RPC failure (unreachable, HTTP != 200, Transmission refused the remove)
#
# Idempotent: `torrent-get` runs before the remove; zero torrents logs
# `already-absent` and exits 0, so a redelivery of the same event is harmless.
#
# `delete-local-data: false` is part of the contract, not an oversight: the api
# already unlinked the episode file before publishing (anime-tracker
# docs/contracts.md, DELETE .../file), and in a season pack the other episodes
# share the torrent — asking Transmission to delete the data would wipe them.
#
# Time budget: every curl is capped at TRANSMISSION_REMOVE_CURL_TIMEOUT (20 s) and
# the whole script re-execs under `timeout 100`, well inside the subscriber's
# timeout_ms (120 s) in scripts/events.json. Do not raise the subscriber timeout
# without raising this cap.
# ============================================================
set -euo pipefail

# The hub can hand over a reduced environment (the runner inherits the container's
# env) — without this, curl/jq/awk vanish and the command "passes" doing nothing.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | transmission-remove | $*" >&2; }

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/info-hash.sh
. "$SCRIPT_DIR/lib/info-hash.sh"

# ---------- hard cap around the whole script ----------
# The guard var keeps the re-exec from looping: only the outer process wraps.
if [ -z "${TRANSMISSION_REMOVE_UNDER_TIMEOUT:-}" ]; then
  export TRANSMISSION_REMOVE_UNDER_TIMEOUT=1
  if command -v timeout >/dev/null 2>&1; then
    rc=0
    timeout --signal=TERM 100 bash "$0" "$@" || rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      log "hard cap of 100s reached — giving up so the hub can retry"
      exit 1
    fi
    exit "$rc"
  fi
fi

# A missing tool is an environment failure, not a bad event: fail loudly instead of
# exiting 0 having done nothing (the hub keeps the delivery visible as a failure).
for tool in curl jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    log "rpc failed: '$tool' not found in PATH ($PATH)"
    exit 1
  fi
done

TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"
CURL_TIMEOUT="${TRANSMISSION_REMOVE_CURL_TIMEOUT:-20}"
case "$CURL_TIMEOUT" in
  ''|*[!0-9]*) CURL_TIMEOUT=20 ;;
esac
TORRENT_FIELDS='["id","name","hashString","downloadDir"]'

# ---------- event ----------
EVENT_JSON="${EVENT_HUB_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "invalid event: EVENT_HUB_EVENT is empty — nothing to remove"
  exit 2
fi
if ! printf '%s' "$EVENT_JSON" | jq -e . >/dev/null 2>&1; then
  log "invalid event: EVENT_HUB_EVENT is not valid JSON — nothing to remove"
  exit 2
fi

# `info_hash` is optional by contract (Sonarr's EpisodeFileDelete has none). Absent,
# null or out of format is a skip, not an error: retrying would never fix it.
RAW_HASH=$(printf '%s' "$EVENT_JSON" | jq -r '.info_hash // empty' 2>/dev/null || true)
if ! INFO_HASH=$(normalise_info_hash "$RAW_HASH"); then
  log "skip: no usable info_hash (event=${EVENT_HUB_EVENT_ID:-?}) — nothing to remove"
  exit 0
fi
TITLE=$(printf '%s' "$EVENT_JSON" | jq -r '.title // empty' 2>/dev/null || true)

# ---------- RPC (session-id handshake) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ] && [ -n "${TRANSMISSION_PASS:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS}")
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/transmission-remove.XXXXXX")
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

# ---------- is the torrent still there? ----------
get_json=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":$TORRENT_FIELDS}}") || exit 1
get_result=$(printf '%s' "$get_json" | jq -r '.result // empty' 2>/dev/null || true)
if [ "$get_result" != "success" ]; then
  log "rpc failed: torrent-get answered result=$get_result"
  printf '%s' "$get_json" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi
count=$(printf '%s' "$get_json" | jq -r '.arguments.torrents | length' 2>/dev/null || echo 0)
case "$count" in
  ''|*[!0-9]*) count=0 ;;
esac
if [ "$count" -eq 0 ]; then
  # Payload already gone is the expected state after a first delivery: not an error.
  log "already-absent: $INFO_HASH — nothing to remove (event=${EVENT_HUB_EVENT_ID:-?})"
  exit 0
fi
name=$(printf '%s' "$get_json" | jq -r '.arguments.torrents[0].name // "?"')
dir=$(printf '%s' "$get_json" | jq -r '.arguments.torrents[0].downloadDir // "?"')

# ---------- remove ----------
# delete-local-data=false: the api already unlinked the file, and a pack must keep
# the data of its other episodes (see the header of this script).
remove_json=$(rpc "{\"method\":\"torrent-remove\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"delete-local-data\":false}}") || exit 1
remove_result=$(printf '%s' "$remove_json" | jq -r '.result // empty' 2>/dev/null || true)
if [ "$remove_result" != "success" ]; then
  log "rpc failed: torrent-remove answered result=$remove_result"
  printf '%s' "$remove_json" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi

log "removed: \"$name\" ($INFO_HASH) dir=$dir title=${TITLE:-?} event=${EVENT_HUB_EVENT_ID:-?}"
exit 0
