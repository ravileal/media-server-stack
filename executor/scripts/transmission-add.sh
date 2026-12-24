#!/bin/bash
# ============================================================
# transmission-add.sh — hub-executor command (topic download.queued)
#
# Adds ONE torrent to Transmission, exactly once. The AniDeck publishes
# download.queued when a release is grabbed; this command is the other end of
# that contract: it takes the magnet (or the .torrent URL) from the event and
# hands it to the download client.
#
# Input: EVENT_HUB_EVENT (JSON) with download_id, magnet or torrent_url,
#        info_hash, title, series_id, season, episodes, narrow_to_episodes, an
#        optional `active_episodes` (S71: the hash full active set, used as the
#        selection target when present) and an optional `dir` (destination
#        inside the client; in-place mode sends the final series folder)
#        (docs/contracts.md: "download.queued").
# APIs by env (never hardcoded):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (empty = no auth)
#   ANIME_API_URL     (AniDeck base URL, e.g. http://api:8481; empty =
#                      gate off, i.e. the prod stack, where this command is
#                      not wired to an api)
#   ANIME_API_CURL_TIMEOUT (default 5, seconds; cap on each queue read)
# Output: stdout/stderr (the hub stores them in attempts.output). No log file.
#   Log lines go to stderr on purpose: the RPC body is read by command
#   substitution, and a log line on stdout would end up inside the JSON.
#
# Exit codes (the hub retries on != 0):
#   0  torrent added (or already present) and the narrowing was applied — or no
#      narrowing was requested — OR the queue row is no longer wanted: a
#      `cancelled` row at the pre-add read adds nothing, and one that turns
#      `cancelled` between the read and the add has the torrent removed again.
#      Both of those exit paths end the delivery with 0 on purpose.
#   1  RPC failure (unreachable, HTTP != 200, Transmission refused the add/set)
#   2  invalid event (no event JSON, no magnet and no torrent_url)
#   3  narrowing NOT applied: metadata unavailable, no file names the episode,
#      or the set was refused. The torrent is LEFT PAUSED so the full pack is
#      not pulled, and the hub retries the delivery.
#
# Cancelled rows: when ANIME_API_URL is set, the command reads
# `GET /api/v1/queue/<download_id>` before it touches the client
# (`queue_gate pre-add`) and again right after a fresh add
# (`queue_gate post-add`). `cancelled` is terminal: the api already removed
# the torrent and its payload, so adding it back is wrong, and exiting
# non-zero is what makes the hub retry the delivery — the very retry that
# resurrected the torrent for ~10 minutes (T31.2-A). The cancelled path exits
# 0 and logs `skipped: queue row <id> is cancelled — not adding (<when>)`.
# Every other state, including `failed` (POST /retry republishes it on
# purpose), lets the run continue untouched. An unreachable api, a timeout,
# a 404/5xx or a body without a usable `.state` is fail-open: the command
# logs `queue-gate: api unavailable …` and adds as before, because an api
# that is down must never keep a real download from starting. Empty
# ANIME_API_URL turns the gate off AND keeps it silent: no queue-gate line,
# no HTTP call — exactly the pre-gate behaviour. That is the prod stack,
# where this command is not wired to an api and a line per delivery would be
# permanent noise in the hub's attempts output.
#
# Idempotent by design: `torrent-get` by hash first; when the torrent is
# already there it logs `already-added`, STILL applies the narrowing on
# that path (a retry must not skip it) and stamps ANIME_DOWNLOAD_LABEL on it
# (an adopted torrent — manual add, row from an older deploy — has no label,
# and the progress sampler needs it to tell anime from the rest of the queue).
# Transmission itself also answers `duplicate torrent` for a second add of the
# same hash, treated the same way (the disk never gets two copies).
#
# Narrowing (narrow_to_episodes: true): add paused, obtain the file list from
# the client, select only the files that name the selection target, then start.
# The target is the published ACTIVE SET (`active_episodes` when the event
# carries it, else `episodes` — S71) and the selection REPLACES the wanted set:
# never a union with whatever the client already wants, which is how an
# already-imported episode's file used to stay wanted forever (f708547e).
#
# Why the torrent is started before the selection: Transmission does NOT
# announce or exchange metadata for a stopped torrent, so a magnet added
# `paused: true` never receives its file list — the old fallback then started
# the torrent with all files wanted and shipped the whole pack. Measured in a
# throwaway client (same magnet, same tracker): paused for 36 s = 0 peers /
# 0 files; the very same torrent started = metadata in 6 s. So the torrent is
# started only to get the file list, the selection lands within one poll of it,
# and any failure stops it again (paused = the pack cannot move).
# NARROW_DRY_RUN=1 makes the whole run read-only (no add/set/start/stop) for
# live diagnosis against a real client.
#
# Time budget: every curl is capped at TRANSMISSION_ADD_CURL_TIMEOUT (20 s),
# metadata waits up to TRANSMISSION_ADD_METADATA_TIMEOUT (40 s) and the whole
# script re-execs under `timeout 100`, well inside the subscriber's timeout_ms
# (120 s) in scripts/events.json. Do not raise the subscriber timeout without
# raising this cap. The two queue reads add at most 2 × ANIME_API_CURL_TIMEOUT
# (10 s by default) to that budget. The EXIT trap stops a torrent that was
# started for the metadata but never got a selection, so a kill mid-wait
# cannot leak a full pack download.
# ============================================================
set -euo pipefail

# The hub may hand over a reduced PATH (the runner inherits the container
# env) — without this, curl/jq/awk vanish and the command "succeeds" doing
# nothing.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | transmission-add | $*" >&2; }

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/episode-files.sh
. "$SCRIPT_DIR/lib/episode-files.sh"

# ---------- hard cap around the whole script ----------
# The guard var keeps the re-exec from looping: only the outer process wraps.
if [ -z "${TRANSMISSION_ADD_UNDER_TIMEOUT:-}" ]; then
  export TRANSMISSION_ADD_UNDER_TIMEOUT=1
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

TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"
CURL_TIMEOUT="${TRANSMISSION_ADD_CURL_TIMEOUT:-20}"
# No default: an empty ANIME_API_URL means "this stack has no api wired to this
# command" and turns the cancelled-row gate off completely (prod).
API_URL="${ANIME_API_URL:-}"
API_TIMEOUT="${ANIME_API_CURL_TIMEOUT:-5}"
case "$API_TIMEOUT" in
  ''|*[!0-9]*) API_TIMEOUT=5 ;;
esac
# curl binary: overridable so tests can stub the RPC without touching PATH.
CURL_BIN="${TRANSMISSION_ADD_CURL:-curl}"
METADATA_TIMEOUT="${TRANSMISSION_ADD_METADATA_TIMEOUT:-40}"
case "$METADATA_TIMEOUT" in
  ''|*[!0-9]*) METADATA_TIMEOUT=40 ;;
esac
# Label that marks the anime torrent. Same name read by the sampler
# `anime-download-progress`, which filters the queue by label or downloadDir.
LABEL="${ANIME_DOWNLOAD_LABEL:-anideck}"
# In-place (ANIME_INPLACE=1): the torrent lands in its final library folder, so
# the payload IS the library file. A removal must then keep the data instead of
# taking the library with it. Default 0 keeps the old contract byte for byte.
IN_PLACE=false
case "$(printf '%s' "${ANIME_INPLACE:-0}" | tr 'A-Z' 'a-z')" in
  1|true|yes) IN_PLACE=true ;;
esac
TORRENT_FIELDS='["id","name","metadataPercentComplete","files","fileStats","status"]'

# Read-only mode for live diagnosis: no torrent-add/set/start/stop leaves this
# process. It never downloads anything, so it is safe against a real client.
DRY_RUN=false
case "$(printf '%s' "${NARROW_DRY_RUN:-}" | tr 'A-Z' 'a-z')" in
  1|true|yes) DRY_RUN=true ;;
esac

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
# Optional per-event destination. In in-place mode the tracker sends the final
# series folder (e.g. /animes/Bleach), so the torrent downloads straight into the
# library and nothing has to move on completion.
EVENT_DIR=$(jval '.dir')
TITLE=$(jval '.title')
[ -n "$TITLE" ] || TITLE=$(jval '.series_title')
SEASON=$(jval '.season')
SEASON_AGNOSTIC=$(jval '.season_agnostic')
EPISODES_JSON=$(printf '%s' "$EVENT_JSON" | jq -c '
  (.episodes // [])
  | if type == "array"
    then map(select(type == "number" and . == floor and . >= 0))
    else []
    end
' 2>/dev/null || echo '[]')
EPISODES_LABEL=$(printf '%s' "$EPISODES_JSON" | jq -r 'join(",")')

# S71: the api publishes the hash active set on every grab/retry; when it is
# present it is the selection target (applied as replace in build_selection).
# Older publishers without the field fall back to the row's own episodes.
ACTIVE_EPISODES_JSON=$(printf '%s' "$EVENT_JSON" | jq -c '
  (.active_episodes // [])
  | if type == "array"
    then map(select(type == "number" and . == floor and . >= 0))
    else []
    end
' 2>/dev/null || echo '[]')
if [ "$(printf '%s' "$ACTIVE_EPISODES_JSON" | jq -r 'length')" -gt 0 ]; then
  EPISODES_JSON="$ACTIVE_EPISODES_JSON"
  EPISODES_LABEL=$(printf '%s' "$EPISODES_JSON" | jq -r 'join(",")')
fi

# Destination, in priority order: the event's own `dir` (the tracker decides the
# series folder), then ANIME_DOWNLOAD_DIR, then the anime flow default. The source
# travels to the log lines so a delivery says where the folder came from.
if [ -n "$EVENT_DIR" ]; then
  DOWNLOAD_DIR="$EVENT_DIR"
  DIR_SOURCE="event"
elif [ -n "${ANIME_DOWNLOAD_DIR:-}" ]; then
  DOWNLOAD_DIR="$ANIME_DOWNLOAD_DIR"
  DIR_SOURCE="env"
else
  DOWNLOAD_DIR="/downloads/anime"
  DIR_SOURCE="default"
fi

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

# Narrowing needs an info_hash to identify the torrent and at least one episode
# to look for; without either, the honest answer is the whole torrent.
NARROW=false
if [ "$(jval '.narrow_to_episodes')" = "true" ]; then
  if [ -z "$INFO_HASH" ]; then
    log "narrow-skipped: no info_hash — adding the whole torrent (download_id=${DOWNLOAD_ID:-?})"
  elif [ "$(printf '%s' "$EPISODES_JSON" | jq -r 'length')" -eq 0 ]; then
    log "narrow-skipped: no episodes — adding the whole torrent (download_id=${DOWNLOAD_ID:-?})"
  else
    NARROW=true
  fi
fi

# ---------- RPC (session-id handshake, cached for the whole run) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ] && [ -n "${TRANSMISSION_PASS:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS}")
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/transmission-add.XXXXXX")
SID_FILE="$WORK_DIR/session-id"
META_FILE="$WORK_DIR/metadata.json"

# Narrowing bookkeeping read by the EXIT trap. With command substitution the
# RPC helpers run in a subshell, so anything that must survive the call is
# written to a file or set in a function that is NOT called via `$(...)`.
NARROW_STATE=idle      # idle | applied | failed | not-requested
TORRENT_PRESENT=false
STARTED_FOR_METADATA=false
TORRENT_NAME=""
SELECT_TOTAL=0
SELECT_COUNT=0

rpc() {  # rpc '<json with method+arguments>' -> response body on stdout
  local body="$1" attempt code sid new_sid
  for attempt in 1 2; do
    # The session id lives in a file: `rpc` is called via command substitution
    # (resp=$(rpc ...)), so a shell variable assigned here would die with the
    # subshell and every single call would redo the 409 handshake — which is
    # what flooded attempts.output and ate the metadata budget.
    sid=$(cat "$SID_FILE" 2>/dev/null || true)
    code=$("$CURL_BIN" -sS --max-time "$CURL_TIMEOUT" \
               -o "$WORK_DIR/body" -D "$WORK_DIR/headers" -w '%{http_code}' \
               ${TR_AUTH[@]+"${TR_AUTH[@]}"} \
               -H "X-Transmission-Session-Id: $sid" \
               -H 'Content-Type: application/json' \
               --data "$body" "$TRANSMISSION_URL" 2>"$WORK_DIR/err") || {
      log "rpc failed: cannot reach $TRANSMISSION_URL ($(tr -d '\n' < "$WORK_DIR/err"))"
      return 1
    }
    if [ "$code" = "409" ]; then
      # Debian ships mawk, which has no IGNORECASE: compare the lowercased field.
      # awk exits on the first hit, so nothing downstream sees SIGPIPE.
      new_sid=$(awk 'tolower($1) == "x-transmission-session-id:" { print $2; exit }' "$WORK_DIR/headers" \
               | tr -d '\r')
      if [ -z "$new_sid" ]; then
        log "rpc failed: HTTP 409 without an X-Transmission-Session-Id header"
        return 1
      fi
      printf '%s' "$new_sid" > "$SID_FILE"
      log "handshake: session id refreshed on 409 — cached for the rest of the run"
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

# ---------- narrowing helpers ----------
# Waits for the file list and writes the torrent-get response to $META_FILE.
# 0 = metadata, 1 = timeout, 2 = RPC failure. Sets TORRENT_NAME when known.
#
# A stopped torrent does not announce, so it never receives the metadata of a
# magnet: the torrent is started here (once) and stopped again by the failure
# paths. It is the only way to know the file list before the first byte.
ensure_metadata() {
  local deadline resp count nfiles
  deadline=$((SECONDS + METADATA_TIMEOUT))
  while :; do
    resp=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":$TORRENT_FIELDS}}") || return 2
    count=$(printf '%s' "$resp" | jq -r '.arguments.torrents | length' 2>/dev/null || echo 0)
    if [ "${count:-0}" -gt 0 ]; then
      TORRENT_NAME=$(printf '%s' "$resp" | jq -r '.arguments.torrents[0].name // empty' 2>/dev/null || true)
      nfiles=$(printf '%s' "$resp" | jq -r '.arguments.torrents[0].files | length' 2>/dev/null || echo 0)
      if [ "${nfiles:-0}" -gt 0 ]; then
        printf '%s' "$resp" > "$META_FILE"
        return 0
      fi
    fi
    if [ "$STARTED_FOR_METADATA" = false ]; then
      # In dry-run nothing is started, so an unknown file list is final.
      [ "$DRY_RUN" = true ] && return 1
      torrent_start "metadata" || return 2
      STARTED_FOR_METADATA=true
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 1
  done
}

torrent_start() {  # torrent_start <why>
  local why="${1:-start}" resp result
  if [ "$DRY_RUN" = true ]; then
    log "dry-run: would torrent-start $INFO_HASH ($why)"
    return 0
  fi
  resp=$(rpc "{\"method\":\"torrent-start\",\"arguments\":{\"ids\":[\"$INFO_HASH\"]}}") || return 1
  result=$(printf '%s' "$resp" | jq -r '.result // empty' 2>/dev/null || true)
  if [ "$result" != "success" ]; then
    log "rpc failed: torrent-start answered result=$result"
    return 1
  fi
  log "started: $INFO_HASH ($why)"
  return 0
}

torrent_stop() {  # best effort; "leave it paused" must not fail the exit code
  local resp result
  if [ "$DRY_RUN" = true ]; then
    log "dry-run: would torrent-stop $INFO_HASH and leave it paused"
    return 0
  fi
  resp=$(rpc "{\"method\":\"torrent-stop\",\"arguments\":{\"ids\":[\"$INFO_HASH\"]}}") || return 1
  result=$(printf '%s' "$resp" | jq -r '.result // empty' 2>/dev/null || true)
  [ "$result" = "success" ]
}

# ---------- label de um torrent que ja' estava no cliente (best effort) ----------
# O sampler identifica o anime pelo label/diretorio ESCRITOS no momento do add. Um torrent que
# ja' estava no cliente (add manual, linha de um deploy anterior, retry de outro stack) nao tem
# o label, entao sumia do retrato de progresso mesmo baixando — o sintoma "Sem confirmacao do
# cliente de download" com percentual nulo. Aplicar o label no caminho `already-added` faz a
# invariante valer para o que o command ENCONTRA, nao so' para o que ele cria; sem isso o unico
# conserto seria um add manual no cliente.
# Best effort: um cliente que recusa `labels` (Transmission < 3) nao pode derrubar a entrega, e
# o filtro do sampler ainda casa por diretorio e pelo hash da fila do tracker.
label_torrent() {
  local resp labels
  [ -n "$INFO_HASH" ] || return 0
  if [ "$DRY_RUN" = true ]; then
    log "dry-run: would torrent-set label=$LABEL on $INFO_HASH"
    return 0
  fi
  resp=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":[\"labels\"]}}") || {
    log "label: WARN torrent-get labels failed for $INFO_HASH — sampler keeps matching by dir/hash"
    return 0
  }
  labels=$(printf '%s' "$resp" | jq -c --arg label "$LABEL" '
    (.arguments.torrents[0].labels // []) as $l
    | if ($l | index($label)) then empty else ($l + [$label]) end' 2>/dev/null) || labels=""
  if [ -z "$labels" ]; then
    log "labelled: $INFO_HASH already carries $LABEL"
    return 0
  fi
  if resp=$(rpc "$(jq -nc --arg h "$INFO_HASH" --argjson l "$labels" \
      '{method:"torrent-set",arguments:{ids:[$h],labels:$l}}')"); then
    log "labelled: $INFO_HASH labels=$labels (was missing $LABEL)"
  else
    log "label: WARN torrent-set labels failed for $INFO_HASH — sampler keeps matching by dir/hash"
  fi
  return 0
}

# The trap path: a kill (TERM of `timeout`), an RPC error or an unexpected
# `set -e` exit must not leave a torrent running with the whole pack wanted.
guard_stop() {
  # Only the "we never got to a decision" state needs the guard: the failure
  # paths of apply_narrow already stopped the torrent and logged it.
  [ "$NARROW" = "true" ] || return 0
  [ "$NARROW_STATE" = "idle" ] || return 0
  [ "$TORRENT_PRESENT" = "true" ] || return 0
  [ "$DRY_RUN" = "true" ] && return 0
  CURL_TIMEOUT=5 torrent_stop
  log "guard: $INFO_HASH left paused — narrowing never completed"
}
trap 'guard_stop || true; rm -rf "$WORK_DIR"' EXIT

# Computes the selection (the published active set, S71) and applies torrent-set
# as REPLACE: exactly the files naming the target episodes, whatever the client
# wanted before. 0 = applied (or, in dry-run, would be), 3 = no file names the
# episodes, 1 = RPC failure.
build_selection() {  # build_selection <torrent-get-json>
  local torrent_json="$1" names new wanted unwanted all body resp result
  SELECT_TOTAL=$(printf '%s' "$torrent_json" | jq -r '.arguments.torrents[0].files | length')
  [ "${SELECT_TOTAL:-0}" -gt 0 ] || return 3

  names=$(printf '%s' "$torrent_json" | jq -c '[.arguments.torrents[0].files[]?.name]')
  new=$(episode_file_indices "$names" "$EPISODES_JSON" "$SEASON" "$SEASON_AGNOSTIC")
  SELECT_COUNT=$(printf '%s' "$new" | jq -r 'length')
  if [ "${SELECT_COUNT:-0}" -eq 0 ]; then
    return 3
  fi

  wanted=$(printf '%s' "$new" | jq -c 'unique | sort')
  unwanted=$(jq -nc --argjson wanted "$wanted" --argjson total "$SELECT_TOTAL" \
    '[range(0; $total)] - $wanted')
  all=$(jq -nc --argjson total "$SELECT_TOTAL" '[range(0; $total)]')
  SELECT_COUNT=$(printf '%s' "$wanted" | jq -r 'length')

  if [ "$DRY_RUN" = true ]; then
    log "dry-run: would set files-wanted=$wanted files-unwanted=$unwanted"
    return 0
  fi

  body=$(jq -nc --arg hash "$INFO_HASH" \
    --argjson wanted "$wanted" --argjson unwanted "$unwanted" --argjson all "$all" \
    '{"method":"torrent-set","arguments":{
        ids: [$hash],
        "files-wanted": $wanted,
        "files-unwanted": $unwanted,
        "priority-normal": $all
      }}')
  resp=$(rpc "$body") || return 1
  result=$(printf '%s' "$resp" | jq -r '.result // empty' 2>/dev/null || true)
  if [ "$result" != "success" ]; then
    log "rpc failed: torrent-set answered result=$result"
    printf '%s' "$resp" | head -c 400 >&2 || true
    echo >&2
    return 1
  fi
  return 0
}

log_file_list_why_nothing_matched() {  # uses $META_FILE
  local shown
  jq -r '.arguments.torrents[0].files[:20][] | "  - \(.name)"' "$META_FILE" >&2 2>/dev/null || true
  shown=20
  if [ "$SELECT_TOTAL" -gt "$shown" ]; then
    log "  … $((SELECT_TOTAL - shown)) more files not shown"
  fi
}

# Waits for the metadata, applies the selection and releases the torrent.
# 0 = selection applied and torrent running; 1 = RPC failure; 3 = narrowing
# could not be applied (torrent left paused).
apply_narrow() {
  local rc=0 sel_rc=0

  ensure_metadata || rc=$?
  if [ "$rc" -eq 2 ]; then
    log "narrow-failed: rpc-error — could not read the file list of $INFO_HASH (download_id=${DOWNLOAD_ID:-?})"
    NARROW_STATE=failed
    torrent_stop || true
    return 1
  fi
  if [ "$rc" -eq 1 ]; then
    log "narrow-failed: metadata-unavailable — \"${TORRENT_NAME:-$INFO_HASH}\" ($INFO_HASH) still has no file list after ${METADATA_TIMEOUT}s (download_id=${DOWNLOAD_ID:-?}); leaving it PAUSED so the pack is not pulled"
    NARROW_STATE=failed
    if torrent_stop; then
      log "left-paused: $INFO_HASH — the hub will retry this delivery"
    else
      log "left-paused-failed: could not stop $INFO_HASH — it may still pull the whole pack"
    fi
    return 3
  fi

  build_selection "$(cat "$META_FILE")" || sel_rc=$?
  if [ "$sel_rc" -eq 1 ]; then
    log "narrow-failed: rpc-error — torrent-set was refused for $INFO_HASH; leaving it PAUSED"
    NARROW_STATE=failed
    torrent_stop || true
    return 1
  fi
  if [ "$sel_rc" -eq 3 ]; then
    log "narrow-failed: no-file — none of $SELECT_TOTAL files of \"${TORRENT_NAME:-$INFO_HASH}\" names episode(s) $EPISODES_LABEL (download_id=${DOWNLOAD_ID:-?}); leaving it PAUSED so the pack is not pulled"
    log "narrow-failed: file list seen ($SELECT_TOTAL files):"
    log_file_list_why_nothing_matched
    NARROW_STATE=failed
    if torrent_stop; then
      log "left-paused: $INFO_HASH — the hub will retry this delivery"
    else
      log "left-paused-failed: could not stop $INFO_HASH — it may still pull the whole pack"
    fi
    return 3
  fi

  log "selected: $SELECT_COUNT of $SELECT_TOTAL files (episodes $EPISODES_LABEL) name=\"${TORRENT_NAME:-?}\""
  NARROW_STATE=applied
  torrent_start "narrowing applied" || return 1
  return 0
}

# ---------- cancelled-row gate ----------
# The api owns the queue row, this command owns the delivery. A cancelled row
# is terminal, so the delivery must end 0 — a non-zero exit is what makes the
# hub retry and resurrect the torrent. Reads the row and, when it is
# `cancelled`, removes the torrent (idempotent: Transmission answers success
# for a hash it does not hold) and exits 0. Anything unexpected is fail-open.
queue_gate() {  # queue_gate <pre-add|post-add>
  local when="$1" code state reason resp delete_data
  if [ -z "$API_URL" ]; then
    # Gate off (prod): silent, so it adds no noise to every delivery.
    return 0
  fi
  if [ -z "$DOWNLOAD_ID" ]; then
    log "queue-gate: skipped (no download_id in the event) ($when)"
    return 0
  fi
  if ! code=$("$CURL_BIN" -sS --max-time "$API_TIMEOUT" \
        -o "$WORK_DIR/queue-gate.json" -w '%{http_code}' \
        "${API_URL%/}/api/v1/queue/${DOWNLOAD_ID}" \
        2>"$WORK_DIR/queue-gate.err"); then
    reason=$(tr -d '\n' < "$WORK_DIR/queue-gate.err" 2>/dev/null || true)
    log "queue-gate: api unavailable (${reason:-request failed}) — adding as before"
    return 0
  fi
  if [ "$code" != "200" ]; then
    log "queue-gate: api unavailable (HTTP $code) — adding as before"
    return 0
  fi
  state=$(jq -r '.state // empty' "$WORK_DIR/queue-gate.json" 2>/dev/null || true)
  if [ -z "$state" ]; then
    log "queue-gate: api unavailable (no state in the response) — adding as before"
    return 0
  fi
  [ "$state" = "cancelled" ] || return 0

  if [ "$DRY_RUN" = true ]; then
    log "dry-run: would torrent-remove ${INFO_HASH:-?} (delete-local-data=$([ "$IN_PLACE" = true ] && echo false || echo true))"
  elif [ -n "$INFO_HASH" ]; then
    delete_data=true
    if [ "$IN_PLACE" = true ]; then
      delete_data=false
      log "in-place: keeping data — torrent-remove $INFO_HASH does not touch the library file (queue-gate)"
    fi
    if ! resp=$(rpc "$(jq -nc --arg hash "$INFO_HASH" --argjson del "$delete_data" \
      '{method:"torrent-remove",arguments:{ids:[$hash],"delete-local-data":$del}}')"); then
      # The api already removed it; failing to repeat that must not fail the
      # delivery (the hub would retry and re-add).
      log "queue-gate: torrent-remove failed for $INFO_HASH — the row is still cancelled, continuing"
    fi
  else
    log "queue-gate: no info_hash in the event — nothing to remove (download_id=$DOWNLOAD_ID)"
  fi
  # Keep the EXIT trap from stopping a torrent that was just removed.
  NARROW_STATE=cancelled
  log "skipped: queue row $DOWNLOAD_ID is cancelled — not adding ($when)"
  exit 0
}

# ---------- already there? ----------
# Ask the api before the client: a cancelled row must not even get a
# torrent-get, a session handshake or an add.
queue_gate pre-add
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
    TORRENT_PRESENT=true
    TORRENT_NAME="$name"
    log "already-added: \"$name\" ($INFO_HASH) is in Transmission — no duplicate (download_id=${DOWNLOAD_ID:-?})"
    if [ "$NARROW" = "true" ]; then
      apply_narrow || exit $?
    else
      NARROW_STATE=not-requested
    fi
    label_torrent
    exit 0
  fi
else
  log "no info_hash in the event and none in the magnet — relying on Transmission's duplicate check"
fi

# ---------- add ----------
add_paused=false
[ "$NARROW" = "true" ] && add_paused=true

add_args=$(jq -nc --arg src "$SOURCE" --arg dir "$DOWNLOAD_DIR" --arg label "$LABEL" \
  --argjson paused "$add_paused" \
  '{filename: $src, "download-dir": $dir, paused: $paused, labels: [$label]}')

add_once() {  # add_once <arguments-json> -> response body
  local args="$1"
  rpc "{\"method\":\"torrent-add\",\"arguments\":$args}"
}

if [ "$DRY_RUN" = true ]; then
  log "dry-run: would torrent-add (paused=$add_paused) dir=$DOWNLOAD_DIR ($DIR_SOURCE) download_id=${DOWNLOAD_ID:-?} title=${TITLE:-?}"
  log "dry-run: no RPC was sent that changes the client"
  exit 0
fi

if ! added=$(add_once "$add_args"); then
  exit 1
fi
add_result=$(printf '%s' "$added" | jq -r '.result // empty')

if [ "$add_result" != "success" ]; then
  # Transmission < 3 rejects unknown arguments ("labels") with a non-success
  # result — drop the label and retry once so the download still starts.
  log "torrent-add rejected labels (result=$add_result) — retrying without labels"
  add_args=$(jq -nc --arg src "$SOURCE" --arg dir "$DOWNLOAD_DIR" \
    --argjson paused "$add_paused" \
    '{filename: $src, "download-dir": $dir, paused: $paused}')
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
  TORRENT_PRESENT=true
  TORRENT_NAME="$dup_name"
  log "already-added: \"$dup_name\" ($dup_hash) was already in Transmission — no duplicate (download_id=${DOWNLOAD_ID:-?})"
  if [ "$NARROW" = "true" ]; then
    apply_narrow || exit $?
  else
    NARROW_STATE=not-requested
  fi
  label_torrent
  exit 0
fi
if [ -z "$added_hash" ]; then
  log "rpc failed: torrent-add answered success without torrent-added in the payload"
  printf '%s' "$added" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi

# The torrent exists from here on: the EXIT trap must be able to stop it.
TORRENT_PRESENT=true
added_name=$(printf '%s' "$added" | jq -r '.arguments["torrent-added"].name // "?"')
log "added: \"$added_name\" ($added_hash) dir=$DOWNLOAD_DIR ($DIR_SOURCE) download_id=${DOWNLOAD_ID:-?} title=${TITLE:-?}"

# Re-read before narrowing: the user may have cancelled between the pre-add
# read and the add. The add lands, this read sees `cancelled`, the torrent is
# removed again and the delivery exits 0 instead of selecting files nobody
# wants.
queue_gate post-add

if [ "$NARROW" = "true" ]; then
  apply_narrow || exit $?
else
  NARROW_STATE=not-requested
fi
exit 0
