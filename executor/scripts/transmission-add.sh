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
#        info_hash, title, series_id, season, episodes, narrow_to_episodes
#        (docs/contracts.md: "download.queued").
# APIs por env (nunca fixas no codigo):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth)
# Output: stdout/stderr (o hub guarda em attempts.output). Sem log em file.
#   Os log lines vao para stderr de proposito: o corpo do RPC e lido por
#   command substitution, e um log em stdout entraria no JSON.
#
# Exit codes (o hub retenta com != 0):
#   0  torrent added, or already present (no duplicate), narrowing applied or
#      safely skipped (metadata timeout / no matching file)
#   2  invalid event (no event JSON, no magnet and no torrent_url)
#   1  RPC failure (unreachable, HTTP != 200, Transmission refused the add)
#
# Idempotent by design: `torrent-get` by hash first; when the torrent is
# already there it logs `already-added` and exits 0. Transmission itself also
# answers `duplicate torrent` for a second add of the same hash, which is
# treated the same way (the disk never gets two copies).
#
# Narrowing (narrow_to_episodes: true): add paused, wait for the metadata,
# select only the files that name the event's episodes, then start. The
# selection is a UNION with what is already wanted (a second grab of the same
# pack adds the new episode), except that Transmission's default "all files
# wanted" after an add is not a selection and is replaced by the matching set.
#
# Time budget: every curl is capped at TRANSMISSION_ADD_CURL_TIMEOUT (20 s),
# metadata waits up to TRANSMISSION_ADD_METADATA_TIMEOUT (40 s) and the whole
# script re-execs under `timeout 100`, well inside the subscriber's timeout_ms
# (120 s) in scripts/events.json. Do not raise the subscriber timeout without
# raising this cap.
# ============================================================
set -euo pipefail

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, curl/jq/awk somem e o command "passa" fazendo nada.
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
METADATA_TIMEOUT="${TRANSMISSION_ADD_METADATA_TIMEOUT:-40}"
case "$METADATA_TIMEOUT" in
  ''|*[!0-9]*) METADATA_TIMEOUT=40 ;;
esac
# Diretorio e label que marcam o torrent do anime. Sao os MESMOS nomes lidos pelo sampler
# `anime-download-progress` (que filtra a fila por eles): quem muda o destino do download muda
# aqui e o retrato acompanha, sem os dois scripts divergirem.
DOWNLOAD_DIR="${ANIME_DOWNLOAD_DIR:-/downloads/anime}"
LABEL="${ANIME_DOWNLOAD_LABEL:-anime-tracker}"
TORRENT_FIELDS='["id","name","metadataPercentComplete","files","fileStats"]'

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
SEASON=$(jval '.season')
EPISODES_JSON=$(printf '%s' "$EVENT_JSON" | jq -c '
  (.episodes // [])
  | if type == "array"
    then map(select(type == "number" and . == floor and . >= 0))
    else []
    end
' 2>/dev/null || echo '[]')
EPISODES_LABEL=$(printf '%s' "$EPISODES_JSON" | jq -r 'join(",")')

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

# ---------- narrowing helpers ----------
# Polls torrent-get until the metadata (at least one file) is visible.
# stdout = response JSON; 0 = metadata, 1 = timeout, 2 = RPC failure.
fetch_metadata() {
  local deadline=$((SECONDS + METADATA_TIMEOUT)) resp count nfiles
  while :; do
    resp=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":$TORRENT_FIELDS}}") || return 2
    count=$(printf '%s' "$resp" | jq -r '.arguments.torrents | length' 2>/dev/null || echo 0)
    if [ "${count:-0}" -gt 0 ]; then
      nfiles=$(printf '%s' "$resp" | jq -r '.arguments.torrents[0].files | length' 2>/dev/null || echo 0)
      if [ "${nfiles:-0}" -gt 0 ]; then
        printf '%s' "$resp"
        return 0
      fi
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

SELECT_TOTAL=0
SELECT_COUNT=0

# Computes the union selection and applies torrent-set.
# 0 = applied, 3 = no file names the episodes, 1 = RPC failure.
build_selection() {  # build_selection <torrent-get-json>
  local torrent_json="$1" names new current wanted unwanted all body resp result
  SELECT_TOTAL=$(printf '%s' "$torrent_json" | jq -r '.arguments.torrents[0].files | length')
  [ "${SELECT_TOTAL:-0}" -gt 0 ] || return 3

  current=$(printf '%s' "$torrent_json" | jq -c \
    '[.arguments.torrents[0].fileStats // [] | to_entries[] | select(.value.wanted == true) | .key]')
  # Transmission starts every torrent with all files wanted. That default is
  # not a user selection and must not defeat the narrowing; a proper subset is
  # a real selection and is unioned with the new episodes (T19.3).
  if [ "$(printf '%s' "$current" | jq -r 'length')" -ge "$SELECT_TOTAL" ]; then
    current='[]'
  fi

  names=$(printf '%s' "$torrent_json" | jq -c '[.arguments.torrents[0].files[]?.name]')
  new=$(episode_file_indices "$names" "$EPISODES_JSON" "$SEASON")
  SELECT_COUNT=$(printf '%s' "$new" | jq -r 'length')
  if [ "${SELECT_COUNT:-0}" -eq 0 ]; then
    return 3
  fi

  wanted=$(jq -nc --argjson current "$current" --argjson new "$new" \
    '$current + $new | unique | sort')
  unwanted=$(jq -nc --argjson wanted "$wanted" --argjson total "$SELECT_TOTAL" \
    '[range(0; $total)] - $wanted')
  all=$(jq -nc --argjson total "$SELECT_TOTAL" '[range(0; $total)]')
  SELECT_COUNT=$(printf '%s' "$wanted" | jq -r 'length')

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

start_torrent() {
  local resp result
  resp=$(rpc "{\"method\":\"torrent-start\",\"arguments\":{\"ids\":[\"$INFO_HASH\"]}}") || return 1
  result=$(printf '%s' "$resp" | jq -r '.result // empty' 2>/dev/null || true)
  if [ "$result" != "success" ]; then
    log "rpc failed: torrent-start answered result=$result"
    return 1
  fi
  return 0
}

# Waits for metadata, applies the selection (or falls back to the whole torrent)
# and releases the torrent. `mode` only changes the fallback log wording.
apply_narrow() {  # apply_narrow <add|existing>
  local mode="$1" resp="" rc=0 sel_rc=0
  resp=$(fetch_metadata) || rc=$?
  if [ "$rc" -eq 2 ]; then
    return 1
  fi
  if [ "$rc" -eq 1 ]; then
    log "metadata-timeout: $INFO_HASH — adding the whole torrent (download_id=${DOWNLOAD_ID:-?})"
    start_torrent || return 1
    return 0
  fi

  build_selection "$resp" || sel_rc=$?
  if [ "$sel_rc" -eq 0 ]; then
    log "selected: $SELECT_COUNT of $SELECT_TOTAL files (episodes $EPISODES_LABEL)"
    start_torrent || return 1
    return 0
  fi
  if [ "$sel_rc" -eq 3 ]; then
    if [ "$mode" = "existing" ]; then
      log "no-file: none of $SELECT_TOTAL files names episode(s) $EPISODES_LABEL — leaving the whole torrent as it is"
    else
      log "no-file: none of $SELECT_TOTAL files names episode(s) $EPISODES_LABEL — adding the whole torrent"
    fi
    start_torrent || return 1
    return 0
  fi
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
    if [ "$NARROW" = "true" ]; then
      apply_narrow existing || exit 1
    fi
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
  log "already-added: \"$dup_name\" ($dup_hash) was already in Transmission — no duplicate (download_id=${DOWNLOAD_ID:-?})"
  if [ "$NARROW" = "true" ]; then
    apply_narrow existing || exit 1
  fi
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

if [ "$NARROW" = "true" ]; then
  apply_narrow add || exit 1
fi
exit 0
