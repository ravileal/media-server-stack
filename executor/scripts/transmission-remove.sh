#!/bin/bash
# ============================================================
# transmission-remove.sh — hub-executor command (topic file.removed)
#
# When the user deletes an episode file in the AniDeck, the api unlinks the
# file and publishes `file.removed` carrying the `info_hash` of the torrent that
# produced it plus `torrent_action`, which says how much of that torrent is still
# in the library:
#
#   keep   — other episodes of the same torrent still have library files, so the
#            torrent MUST stay in Transmission. Only the deleted file leaves the
#            torrent's wanted set (`torrent-set` with `files-unwanted: [index]`),
#            so the client neither re-downloads it nor reports missing data. The
#            event `path` is the library path while the torrent names its files
#            relative to its downloadDir, so the file is matched by basename
#            (`basename(path)` against the basename of each `files[].name`).
#            No match — or a torrent that carries a single file — is a log line
#            and exit 0: this mode never removes the torrent.
#   remove — no library file of that torrent remains: `torrent-remove` with
#            `delete-local-data: true`, so the payload directory goes too. The
#            api only sends this when the last episode of the pack is gone.
#            An explicit boolean `torrent_delete_data` in the event overrides
#            that default: `false` only drops the torrent entry (no pack file
#            is touched — the api already unlinked the deleted episode), `true`
#            deletes the payload. Absent (or null) keeps the behaviour above.
#            With ANIME_INPLACE=1 the payload IS the library file (the torrent
#            downloaded straight into the series folder), so the remove keeps
#            the data (`delete-local-data: false`) and only drops the torrent,
#            even when `torrent_delete_data` is `true`.
#            ANIME_INPLACE defaults to 0 (the old contract) and is set by setup.sh.
#
# Field absent (events queued before the change) means `remove`, which is exactly
# the behaviour before this contract existed.
#
# Input: EVENT_HUB_EVENT (JSON) with `info_hash` (lower-case 40 hex, `null` when
#        the event came from Sonarr's EpisodeFileDelete — that payload has no hash),
#        `torrent_action` (`keep`|`remove`), the optional boolean
#        `torrent_delete_data` (remove mode only) and, for `keep`, `path` (library path).
# APIs by env (never hardcoded):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (empty = no auth)
# Output: stdout/stderr (the hub stores it in attempts.output). No log file.
#   Log lines go to stderr on purpose: the RPC body is read by command
#   substitution, and a log line on stdout would end up inside the JSON.
#
# Exit codes (the hub retries on != 0):
#   0  torrent removed, file unselected, already absent/unwanted, or no usable
#      info_hash in the event
#   2  invalid event (no event JSON, not valid JSON)
#   1  RPC failure (unreachable, HTTP != 200, Transmission refused the remove/set)
#
# Idempotent: `torrent-get` runs before any change. Zero torrents logs
# `already-absent` and exits 0; a file that is already unwanted logs
# `already-unwanted` and exits 0, so a redelivery of the same event is harmless.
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
TORRENT_FIELDS_REMOVE='["id","name","hashString","downloadDir"]'
# `files` is only pulled in keep mode: it is the list the basename match needs, and
# a pack's list is the biggest part of a torrent-get payload.
# `fileStats` is where Transmission reports `wanted`/`priority` (the `files` entries carry
# only name/length/bytesCompleted), so the keep path needs both lists, index-aligned.
TORRENT_FIELDS_KEEP='["id","name","hashString","downloadDir","files","fileStats"]'
# In-place (ANIME_INPLACE=1): the torrent's payload is the final library file, so
# removing the torrent must not delete it. Default 0 keeps the old behaviour.
# DELETE_LOCAL_DATA is the env-derived default; IN_PLACE_ACTIVE is kept apart so
# the remove path can tell an in-place `false` apart from an explicit
# `torrent_delete_data: false` when logging.
DELETE_LOCAL_DATA=true
IN_PLACE_ACTIVE=false
case "$(printf '%s' "${ANIME_INPLACE:-0}" | tr 'A-Z' 'a-z')" in
  1|true|yes) DELETE_LOCAL_DATA=false; IN_PLACE_ACTIVE=true ;;
esac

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

# ---------- which action? ----------
# Absent (or JSON null) means `remove`: that is what every event queued before the
# field existed asked for, and it keeps old deliveries behaving as they did.
ACTION=$(printf '%s' "$EVENT_JSON" | jq -r '.torrent_action // empty' 2>/dev/null || true)
case "$ACTION" in
  ''|remove) ACTION=remove ;;
  keep) ;;
  *)
    # An unknown value is a producer bug, not a reason to delete data or to retry
    # forever: leave the torrent alone and exit 0 with the reason in the log.
    log "skip: unknown torrent_action \"$ACTION\" (expected keep|remove) — leaving $INFO_HASH untouched (event=${EVENT_HUB_EVENT_ID:-?})"
    exit 0
    ;;
esac
if [ "$ACTION" = keep ]; then
  TORRENT_FIELDS=$TORRENT_FIELDS_KEEP
else
  TORRENT_FIELDS=$TORRENT_FIELDS_REMOVE
fi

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
  log "already-absent: $INFO_HASH — nothing to remove (action=$ACTION event=${EVENT_HUB_EVENT_ID:-?})"
  exit 0
fi
name=$(printf '%s' "$get_json" | jq -r '.arguments.torrents[0].name // "?"')
dir=$(printf '%s' "$get_json" | jq -r '.arguments.torrents[0].downloadDir // "?"')

# ---------- keep: unselect the deleted file, never the torrent ----------
if [ "$ACTION" = keep ]; then
  DELETE_PATH=$(printf '%s' "$EVENT_JSON" | jq -r '.path // empty' 2>/dev/null || true)
  if [ -z "$DELETE_PATH" ]; then
    log "keep: no path in the event — leaving \"$name\" ($INFO_HASH) untouched (event=${EVENT_HUB_EVENT_ID:-?})"
    exit 0
  fi
  # Trailing slashes are common in library paths; basename ignores them anyway.
  DELETE_BASE=$(basename -- "${DELETE_PATH%/}")
  # A torrent-get that answers without `files` (older Transmission, partial answer)
  # cannot be matched: leaving the torrent alone is the safe direction for keep.
  files_type=$(printf '%s' "$get_json" | jq -r '.arguments.torrents[0].files | type' 2>/dev/null || echo null)
  if [ "$files_type" != "array" ]; then
    log "keep: torrent-get returned no file list for \"$name\" ($INFO_HASH) — leaving it untouched (event=${EVENT_HUB_EVENT_ID:-?})"
    exit 0
  fi
  file_total=$(printf '%s' "$get_json" | jq -r '.arguments.torrents[0].files | length' 2>/dev/null || echo 0)
  case "$file_total" in
    ''|*[!0-9]*) file_total=0 ;;
  esac
  if [ "$file_total" -le 1 ]; then
    # Nothing else shares the torrent: unselecting its only file would leave a
    # torrent with an empty wanted set. `keep` still forbids removing it, so the
    # honest outcome is a log line and no RPC that changes the client.
    log "keep: \"$name\" ($INFO_HASH) carries $file_total file(s) — no other episode to preserve, torrent left in place (event=${EVENT_HUB_EVENT_ID:-?})"
    exit 0
  fi
  # The client names its files relative to downloadDir, and `path` is the *library* copy, which the
  # importer renamed (`<Series> - S01E02 - <Title>.mkv`): basename(path) is usually NOT a name
  # Transmission has. `torrent_path` — the name the api recorded at import — is the exact key, and it
  # is used whenever the event carries it. Without it (a row imported before T25.3) the basename is
  # the only guess left, kept for a release whose file names the importer left alone.
  TORRENT_PATH=$(printf '%s' "$EVENT_JSON" | jq -r '.torrent_path // empty' 2>/dev/null || true)
  if [ -n "$TORRENT_PATH" ]; then
    MATCH_KEY=$TORRENT_PATH
    MATCH_EXACT=1
    MATCH_LABEL=torrent_path
  else
    MATCH_KEY=$DELETE_BASE
    MATCH_EXACT=0
    MATCH_LABEL=basename
  fi
  # One predicate for both queries below, so the index that is checked and the index that is set
  # can never drift apart. A pack can carry the same name twice in different directories (only when
  # matching by basename): every match is taken.
  MATCH_DEF='def hit: if $exact == "1" then .value.name == $key
             else (.value.name | split("/") | last) == $key end;'
  matching=$(printf '%s' "$get_json" | jq -c --arg key "$MATCH_KEY" --arg exact "$MATCH_EXACT" \
    "$MATCH_DEF"'[ .arguments.torrents[0].files | to_entries[] | select(hit) | .key ]')
  match_count=$(printf '%s' "$matching" | jq -r 'length' 2>/dev/null || echo 0)
  case "$match_count" in
    ''|*[!0-9]*) match_count=0 ;;
  esac
  if [ "$match_count" -eq 0 ]; then
    log "keep: no file matched ($MATCH_LABEL) \"$MATCH_KEY\" in \"$name\" ($INFO_HASH) — nothing to unselect (event=${EVENT_HUB_EVENT_ID:-?})"
    exit 0
  fi
  # Already unwanted (a redelivery, or the user unselected it by hand): re-sending
  # the same set would be harmless but pointless, so log the state and stop.
  # `wanted` lives in `fileStats`, not in `files` (measured on Transmission 4): the two lists
  # are index-aligned, so the file index found above is the fileStats index. A client that
  # answers without fileStats is treated as "all wanted" and the set is sent again. `//` is
  # NOT a fallback for a missing key here: it also swallows `false` and would read an unwanted
  # file as wanted, so the membership test is explicit.
  still_wanted=$(printf '%s' "$get_json" | jq -c --arg key "$MATCH_KEY" --arg exact "$MATCH_EXACT" \
    "$MATCH_DEF"'
     (.arguments.torrents[0].fileStats // []) as $stats
     | [ .arguments.torrents[0].files | to_entries[]
         | select(hit)
         | .key as $idx
         | select((($stats[$idx] // {}) | .wanted) != false)
         | $idx ]')
  wanted_count=$(printf '%s' "$still_wanted" | jq -r 'length' 2>/dev/null || echo 0)
  case "$wanted_count" in
    ''|*[!0-9]*) wanted_count=0 ;;
  esac
  if [ "$wanted_count" -eq 0 ]; then
    log "already-unwanted: ($MATCH_LABEL) \"$MATCH_KEY\" in \"$name\" ($INFO_HASH) — nothing to unselect (event=${EVENT_HUB_EVENT_ID:-?})"
    exit 0
  fi
  set_body=$(jq -nc --arg hash "$INFO_HASH" --argjson idx "$matching" \
    '{method:"torrent-set",arguments:{ids:[$hash],"files-unwanted":$idx}}')
  set_json=$(rpc "$set_body") || exit 1
  set_result=$(printf '%s' "$set_json" | jq -r '.result // empty' 2>/dev/null || true)
  if [ "$set_result" != "success" ]; then
    log "rpc failed: torrent-set answered result=$set_result"
    printf '%s' "$set_json" | head -c 400 >&2 || true
    echo >&2
    exit 1
  fi
  log "kept: \"$name\" ($INFO_HASH) unselected index $(printf '%s' "$matching" | jq -r 'join(",")') of $file_total file(s) file=\"$MATCH_KEY\" match=$MATCH_LABEL dir=$dir title=${TITLE:-?} event=${EVENT_HUB_EVENT_ID:-?}"
  exit 0
fi

# ---------- remove ----------
# delete-local-data defaults to true (the env-derived DELETE_LOCAL_DATA above):
# the api sends `remove` when no library file of this torrent is left, so the
# payload directory goes with it (see the header). An explicit boolean
# `torrent_delete_data` decides instead — `false` drops only the torrent entry
# and touches no pack file; `true` deletes the payload. Absent or null (events
# queued before the field existed) keeps the env-derived default. In-place
# mode wins over all of it: the payload is the library file itself, so it is
# flipped to false and dropping the torrent leaves it on disk.
EFFECTIVE_DELETE_LOCAL_DATA=$DELETE_LOCAL_DATA
EXPLICIT_DELETE_DATA=$(printf '%s' "$EVENT_JSON" | jq -r 'if .torrent_delete_data == true then "true" elif .torrent_delete_data == false then "false" else "" end' 2>/dev/null || true)
case "$EXPLICIT_DELETE_DATA" in
  true|false) EFFECTIVE_DELETE_LOCAL_DATA=$EXPLICIT_DELETE_DATA ;;
esac
if [ "$IN_PLACE_ACTIVE" = true ]; then
  EFFECTIVE_DELETE_LOCAL_DATA=false
  log "in-place: keeping data — \"$name\" ($INFO_HASH) stays on disk in dir=$dir (event=${EVENT_HUB_EVENT_ID:-?})"
fi
remove_body=$(jq -nc --arg hash "$INFO_HASH" --argjson del "$EFFECTIVE_DELETE_LOCAL_DATA" \
  '{method:"torrent-remove",arguments:{ids:[$hash],"delete-local-data":$del}}')
remove_json=$(rpc "$remove_body") || exit 1
remove_result=$(printf '%s' "$remove_json" | jq -r '.result // empty' 2>/dev/null || true)
if [ "$remove_result" != "success" ]; then
  log "rpc failed: torrent-remove answered result=$remove_result"
  printf '%s' "$remove_json" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi

log "removed: \"$name\" ($INFO_HASH) dir=$dir title=${TITLE:-?} event=${EVENT_HUB_EVENT_ID:-?}"
exit 0
