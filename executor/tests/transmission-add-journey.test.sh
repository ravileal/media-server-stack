#!/bin/bash
# ============================================================
# transmission-add-journey.test.sh — spec 23 (JT1-JT5)
#
# Journey test of the pack narrowing through the REAL transmission-add.sh
# and the fake-transmission curl harness, with a pack-shaped file list:
# 64 files under a folder named "… - 01 ~ 64 […]". The folder name carries
# " - 01", which is exactly what the pre-fix matcher (full-path matching,
# lib at f60967c) read as episode 1 for EVERY file — the production leak
# `selected: 167 of 167 files`.
#
#   J1  episodes:[1] -> add paused, files-wanted exactly [0], start AFTER set
#   J2  episodes:[2] -> files-wanted exactly [1]
#   J3  narrow_to_episodes absent -> no torrent-set, add unpaused (full pack)
#
# Before (fixture): 64 files, all wanted (Transmission default).
# During: RPC sequence recorded by the fake (calls.log, ok-filtered).
# After: exit code, log lines and the exact files-wanted set — with negative
# assertions (no all-files wanted, no start before the set) at every point.
#
# RED against the pre-fix lib (JT1): build a temp copy of the script tree
# with the old lib and point the test at it, e.g.
#   RED=$(mktemp -d); mkdir -p "$RED/scripts/lib"
#   cp executor/scripts/transmission-add.sh "$RED/scripts/"
#   git show f60967c:executor/scripts/lib/episode-files.sh > "$RED/scripts/lib/episode-files.sh"
#   TRANSMISSION_ADD_SCRIPT="$RED/scripts/transmission-add.sh" \
#     bash executor/tests/transmission-add-journey.test.sh   # FAILs: selects 64
# Deterministic: synchronous fake, metadata present at once, no sleep/network.
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="${TRANSMISSION_ADD_SCRIPT:-$HERE/../scripts/transmission-add.sh}"
FAKE_CURL="$HERE/fake-transmission/curl"
STATE=$(mktemp -d "${TMPDIR:-/tmp}/transmission-add-journey.XXXXXX")
trap 'rm -rf "$STATE"' EXIT

FAILS=0
CASES=0
OUT=""
RC=0

pass() { CASES=$((CASES + 1)); printf 'ok - %s\n' "$1"; }
fail() { CASES=$((CASES + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
expect() { # expect <desc> <cond 0=ok>
  if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1"; fi
}
contains() { # contains <desc> <needle>
  case "$OUT" in *"$2"*) pass "$1" ;; *) fail "$1 (missing: $2)"; printf '%s\n' "$OUT" | sed 's/^/    | /' ;; esac
}
not_contains() { # not_contains <desc> <needle>
  case "$OUT" in *"$2"*) fail "$1 (unexpected: $2)" ;; *) pass "$1" ;; esac
}

HASH="0123456789abcdef0123456789abcdef01234567"
FOLDER="Yagate Kimi ni Naru - 01 ~ 64 [1080p HEVC FLAC]"
NAMES=$(jq -nc --arg folder "$FOLDER" '
  [ range(1; 65)
    | "\($folder)/Yagate Kimi ni Naru - \(if . < 10 then "0\(.)" else . end) [\(10000000 + .)].mkv" ]')

# ANTES: the pack fixture the client will report (all files wanted by default).
fixture() {
  jq -nc --argjson names "$NAMES" --arg folder "$FOLDER" '
    {id: 64,
     name: $folder,
     metadataPercentComplete: 1,
     status: 0,
     files: ($names | map({name: .})),
     fileStats: ($names | map({wanted: true, priority: 0, bytesCompleted: 0}))}'
}

reset_state() {
  rm -rf "$STATE"; mkdir -p "$STATE"
  printf 'TESTSID-abc' > "$STATE/session_id"
  printf '1' > "$STATE/absent_gets"      # dedupe says absent: this is the add path
  printf '0' > "$STATE/metadata_after"   # file list known at once (no metadata start)
  fixture > "$STATE/torrent.json"
  echo 0 > "$STATE/get_count"
  : > "$STATE/calls.log"; : > "$STATE/bodies.log"
}

run() { # run <event-json>
  OUT=$(EVENT_HUB_EVENT="$1" \
        FAKE_STATE="$STATE" \
        TRANSMISSION_ADD_CURL="$FAKE_CURL" \
        TRANSMISSION_URL="http://transmission.test/transmission/rpc" \
        TRANSMISSION_ADD_METADATA_TIMEOUT=5 \
        NARROW_DRY_RUN=0 \
        ANIME_API_URL="" \
        ANIME_DOWNLOAD_DIR="" \
        bash "$SCRIPT" 2>&1)
  RC=$?
}

# DURANTE: order on the ok-filtered RPC sequence recorded by the fake.
calls_ok() { awk -F'\t' -v m="$1" '$1 == m && $2 == "ok"' "$STATE/calls.log" | wc -l; }
pos_ok() { # line number (in calls.log) of the first ok <method>; empty if none
  awk -F'\t' -v m="$1" '$1 == m && $2 == "ok" { print NR; exit }' "$STATE/calls.log"
}
set_body() { awk -F'\t' '$1 == "torrent-set" { print $2 }' "$STATE/bodies.log" | head -1; }
add_body() { awk -F'\t' '$1 == "torrent-add" { print $2 }' "$STATE/bodies.log" | head -1; }
order_ok() { # add(paused) -> set -> start, every step present exactly in that order
  local a s t
  a=$(pos_ok torrent-add); s=$(pos_ok torrent-set); t=$(pos_ok torrent-start)
  [ -n "$a" ] && [ -n "$s" ] && [ -n "$t" ] && [ "$a" -lt "$s" ] && [ "$s" -lt "$t" ]
}

EVENT_EP1="{\"download_id\":\"j-1\",\"info_hash\":\"$HASH\",\"title\":\"Yagate Kimi ni Naru\",\"magnet\":\"magnet:?xt=urn:btih:$HASH\",\"season\":1,\"episodes\":[1],\"narrow_to_episodes\":true}"
EVENT_EP2="{\"download_id\":\"j-2\",\"info_hash\":\"$HASH\",\"title\":\"Yagate Kimi ni Naru\",\"magnet\":\"magnet:?xt=urn:btih:$HASH\",\"season\":1,\"episodes\":[2],\"narrow_to_episodes\":true}"
EVENT_NO_NARROW="{\"download_id\":\"j-3\",\"info_hash\":\"$HASH\",\"title\":\"Yagate Kimi ni Naru\",\"magnet\":\"magnet:?xt=urn:btih:$HASH\",\"season\":1,\"episodes\":[1]}"

# ---------------------------------------------------------------- fixture (ANTES)
expect "fixture: pack has 64 files" \
  "$([ "$(printf '%s' "$NAMES" | jq -r 'length')" -eq 64 ] && echo 0 || echo 1)"
expect "fixture: folder name carries the ' - 01 ~ 64' trap for the old matcher" \
  "$([ "$(printf '%s' "$NAMES" | jq -r '.[63] | startswith("Yagate Kimi ni Naru - 01 ~ 64")')" = "true" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- J1: pack ep. 1
reset_state
expect "J1 antes: client reports all 64 files wanted (Transmission default)" \
  "$([ "$(jq -r '[.fileStats[] | select(.wanted)] | length' "$STATE/torrent.json")" -eq 64 ] && echo 0 || echo 1)"
run "$EVENT_EP1"
expect "J1: exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
contains "J1: logs the single-file selection" "selected: 1 of 64 files (episodes 1)"
not_contains "J1: never selects the whole pack" "selected: 64 of 64 files"
expect "J1: added paused (before any selection)" \
  "$([ "$(add_body | jq -r '.arguments.paused')" = "true" ] && echo 0 || echo 1)"
expect "J1: exactly one torrent-add" "$([ "$(calls_ok torrent-add)" -eq 1 ] && echo 0 || echo 1)"
expect "J1: exactly one narrowing torrent-set" "$([ "$(calls_ok torrent-set)" -eq 1 ] && echo 0 || echo 1)"
expect "J1 depois: files-wanted is exactly [0]" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[0]" ] && echo 0 || echo 1)"
expect "J1 depois: files-wanted is NOT all 64 indices" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"] == [range(0;64)]')" = "false" ] && echo 0 || echo 1)"
expect "J1 depois: files-unwanted is the other 63 (1..63, no 0)" \
  "$([ "$(set_body | jq -c '.arguments["files-unwanted"] | (length == 63) and (index(0) == null) and (index(1) == 0) and (index(63) == 62)')" = "true" ] && echo 0 || echo 1)"
expect "J1 durante: order is add-paused -> torrent-set -> torrent-start" \
  "$(order_ok && echo 0 || echo 1)"
expect "J1 durante: no torrent-start before the set (exactly one start, after it)" \
  "$([ "$(calls_ok torrent-start)" -eq 1 ] && [ "$(pos_ok torrent-start)" -gt "$(pos_ok torrent-set)" ] && echo 0 || echo 1)"
expect "J1: torrent is never stopped on the happy path" "$([ "$(calls_ok torrent-stop)" -eq 0 ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- J2: pack ep. 2
reset_state
run "$EVENT_EP2"
expect "J2: exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
contains "J2: logs the single-file selection" "selected: 1 of 64 files (episodes 2)"
not_contains "J2: never selects the whole pack" "selected: 64 of 64 files"
expect "J2: added paused" \
  "$([ "$(add_body | jq -r '.arguments.paused')" = "true" ] && echo 0 || echo 1)"
expect "J2 depois: episodes[2] maps to files-wanted exactly [1]" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[1]" ] && echo 0 || echo 1)"
expect "J2 depois: files-unwanted excludes 1 and includes 0 and 63" \
  "$([ "$(set_body | jq -c '.arguments["files-unwanted"] | (length == 63) and (index(1) == null) and (index(0) == 0) and (index(63) == 62)')" = "true" ] && echo 0 || echo 1)"
expect "J2 durante: order is add-paused -> torrent-set -> torrent-start" \
  "$(order_ok && echo 0 || echo 1)"
expect "J2 durante: no torrent-start before the set (exactly one start, after it)" \
  "$([ "$(calls_ok torrent-start)" -eq 1 ] && [ "$(pos_ok torrent-start)" -gt "$(pos_ok torrent-set)" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- J3: no narrowing
reset_state
run "$EVENT_NO_NARROW"
expect "J3: exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
contains "J3: logs the plain add" "added:"
not_contains "J3: never logs a narrowing selection" "selected:"
expect "J3: added unpaused (starts with the full set, current contract)" \
  "$([ "$(add_body | jq -r '.arguments.paused')" = "false" ] && echo 0 || echo 1)"
expect "J3 depois: no torrent-set at all" "$([ "$(calls_ok torrent-set)" -eq 0 ] && echo 0 || echo 1)"
expect "J3 depois: no torrent-start RPC (the unpaused add is the start)" \
  "$([ "$(calls_ok torrent-start)" -eq 0 ] && echo 0 || echo 1)"
expect "J3: torrent is never stopped" "$([ "$(calls_ok torrent-stop)" -eq 0 ] && echo 0 || echo 1)"

printf '\n%d checks, %d failed\n' "$CASES" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
