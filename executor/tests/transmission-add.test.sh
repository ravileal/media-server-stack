#!/bin/bash
# ============================================================
# transmission-add.test.sh — end-to-end tests for the narrowing contract
#
# The repo has no test framework: each case writes a state directory, runs the
# real script with a stubbed curl (tests/fake-transmission/curl), and asserts on
# the script's output, its exit code and the RPC calls it made.
#
# What is pinned here (the bug that shipped a whole season pack):
#   1. the X-Transmission-Session-Id is fetched ONCE and reused for the run;
#   2. narrow_to_episodes=true either applies the selection or fails loudly
#      with the torrent left PAUSED and exit != 0 — never "success, whole pack";
#   3. the already-added path still applies the selection (hub retry);
#   4. extras never match an episode, the S01E01 name of a real pack does;
#   5. narrow_to_episodes=false keeps the old add-and-start contract;
#   6. the selection is the published active set applied as replace — never a
#      union with the wanted set the client already carries (S71, f708547e);
#   7. NARROW_DRY_RUN=1 sends no state-changing RPC at all.
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/transmission-add.sh"
FAKE_CURL="$HERE/fake-transmission/curl"
STATE=$(mktemp -d "${TMPDIR:-/tmp}/transmission-add-test.XXXXXX")
trap 'rm -rf "$STATE"' EXIT

FAILS=0
CASES=0
OUT=""
RC=0
META_TIMEOUT=5
DRY_RUN_MODE=0
ANIME_DIR_ENV=""
IN_PLACE_MODE=0

pass() { CASES=$((CASES + 1)); printf 'ok - %s\n' "$1"; }
fail() { CASES=$((CASES + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

# Real file names of the pack that shipped whole:
# 0,1 = Extras (never an episode), 2..14 = S01E01..S01E13.
NAMES=$(jq -nc '[
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/Extras/[Vanilla] Bloom Into You (2018) - Creditless ED (BD 1080p HEVC FLAC) [01722B09].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/Extras/[Vanilla] Bloom Into You (2018) - Creditless OP (BD 1080p HEVC FLAC) [7D645D4B].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E01 - (BD 1080p HEVC FLAC) [Dual-Audio] [E767FFBE].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E02 - (BD 1080p HEVC FLAC) [Dual-Audio] [3ECF1EBB].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E03 - (BD 1080p HEVC FLAC) [Dual-Audio] [2AE0D056].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E04 - (BD 1080p HEVC FLAC) [Dual-Audio] [F53BBCE7].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E05 - (BD 1080p HEVC FLAC) [Dual-Audio] [F653F69F].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E06 - (BD 1080p HEVC FLAC) [Dual-Audio] [92557FFD].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E07 - (BD 1080p HEVC FLAC) [Dual-Audio] [D00788C1].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E08 - (BD 1080p HEVC FLAC) [Dual-Audio] [BA1DFC25].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E09 - (BD 1080p HEVC FLAC) [Dual-Audio] [E457BDAB].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E10 - (BD 1080p HEVC FLAC) [Dual-Audio] [563E722B].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E11 - (BD 1080p HEVC FLAC) [Dual-Audio] [3908FA5A].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E12 - (BD 1080p HEVC FLAC) [Dual-Audio] [B03583B3].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E13 - (BD 1080p HEVC FLAC) [Dual-Audio] [45416AD0].mkv"
]')
ALL_WANTED='[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14]'

# fixture <wanted-indices-json> [names-json]
fixture() {
  local wanted="${1:-$ALL_WANTED}" names="${2:-$NAMES}"
  jq -nc --argjson names "$names" --argjson wanted "$wanted" '
    {id:98,
     name:"Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]",
     metadataPercentComplete:1,
     status:0,
     files: ($names | map({name: .})),
     fileStats: ($names | to_entries
                 | map(.key as $k
                       | {wanted: ($wanted | index($k) != null),
                          priority: 0,
                          bytesCompleted: 0}))}'
}

# reset_state <absent_gets> <metadata_after> [torrent-json]
#   absent_gets 1 = the torrent is NOT in the client yet (dedupe says no,
#   torrent-get finds it on the next call, after the add) — the add path.
reset_state() {
  local absent="${1:-0}" after="${2:-0}" torrent="${3:-$(fixture)}"
  rm -rf "$STATE"; mkdir -p "$STATE"
  printf 'TESTSID-abc' > "$STATE/session_id"
  printf '%s' "$absent" > "$STATE/absent_gets"
  printf '%s' "$after" > "$STATE/metadata_after"
  printf '%s' "$torrent" > "$STATE/torrent.json"
  echo 0 > "$STATE/get_count"
  : > "$STATE/calls.log"; : > "$STATE/bodies.log"
}

run() {  # run <event-json>
  OUT=$(EVENT_HUB_EVENT="$1" \
        FAKE_STATE="$STATE" \
        TRANSMISSION_ADD_CURL="$FAKE_CURL" \
        TRANSMISSION_URL="http://transmission.test/transmission/rpc" \
        TRANSMISSION_ADD_METADATA_TIMEOUT="$META_TIMEOUT" \
        NARROW_DRY_RUN="$DRY_RUN_MODE" \
        ANIME_DOWNLOAD_DIR="$ANIME_DIR_ENV" \
        ANIME_INPLACE="$IN_PLACE_MODE" \
        bash "$SCRIPT" 2>&1)
  RC=$?
}

calls() { awk -F'\t' -v m="$1" '$1 == m' "$STATE/calls.log" | wc -l; }
handshakes() { awk -F'\t' '$2 == "409"' "$STATE/calls.log" | wc -l; }
set_body() { awk -F'\t' '$1 == "torrent-set" { print $2 }' "$STATE/bodies.log" | head -1; }
label_body() { awk -F'\t' '$1 == "torrent-set" && $2 ~ /"labels"/ { print $2 }' "$STATE/bodies.log" | head -1; }
add_body() { awk -F'\t' '$1 == "torrent-add" { print $2 }' "$STATE/bodies.log" | head -1; }

expect() {  # expect <group> <desc> <cond> | expect <desc> <cond> ; cond 0 = ok
  local desc cond
  if [ "$#" -eq 3 ]; then desc="$1: $2"; cond="$3"; else desc="$1"; cond="$2"; fi
  if [ "$cond" -eq 0 ]; then pass "$desc"; else fail "$desc"; fi
}

contains() {  # contains <desc> <needle>
  case "$OUT" in *"$3"*) pass "$2" ;; *) fail "$2 (missing: $3)"; printf '%s\n' "$OUT" | sed 's/^/    | /' ;; esac
}
not_contains() {  # not_contains <desc> <needle>
  case "$OUT" in *"$2"*) fail "$2 (unexpected: $2)" ;; *) pass "$2" ;; esac
}

EVENT_EP1='{"download_id":"t-1","info_hash":"4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","title":"Bloom Into You","magnet":"magnet:?xt=urn:btih:4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","season":1,"episodes":[1],"narrow_to_episodes":true}'
EVENT_EP2='{"download_id":"t-2","info_hash":"4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","title":"Bloom Into You","magnet":"magnet:?xt=urn:btih:4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","season":1,"episodes":[2],"narrow_to_episodes":true}'
# S71: the api publishes the hash active set; the selection is exactly that set.
EVENT_EP2_ACTIVE='{"download_id":"t-2","info_hash":"4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","title":"Bloom Into You","magnet":"magnet:?xt=urn:btih:4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","season":1,"episodes":[2],"active_episodes":[1,2],"narrow_to_episodes":true}'
EVENT_EP1_ACTIVE1='{"download_id":"t-1b","info_hash":"4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","title":"Bloom Into You","magnet":"magnet:?xt=urn:btih:4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","season":1,"episodes":[1],"active_episodes":[1],"narrow_to_episodes":true}'
EVENT_FULL='{"download_id":"t-3","info_hash":"4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","title":"Bloom Into You","magnet":"magnet:?xt=urn:btih:4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","season":1,"episodes":[1],"narrow_to_episodes":false}'
EVENT_DIR='{"download_id":"t-4","info_hash":"4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","title":"Bloom Into You","magnet":"magnet:?xt=urn:btih:4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c","season":1,"episodes":[1],"narrow_to_episodes":false,"dir":"/animes/Bleach"}'

# ---------------------------------------------------------------- case 1
# Add path: metadata is there at once, only S01E01 must be wanted.
META_TIMEOUT=5; DRY_RUN_MODE=0
reset_state 1 0 "$(fixture)"
run "$EVENT_EP1"
expect "add path exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
contains "add path" "logs the selection" "selected: 1 of 15 files (episodes 1)"
expect "add path" "adds paused (narrow)" "$([ "$(add_body | jq -r '.arguments.paused')" = "true" ] && echo 0 || echo 1)"
expect "add path" "torrent-set wants only index 2 (S01E01)" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[2]" ] && echo 0 || echo 1)"
expect "add path" "extras (0,1) are unwanted" \
  "$([ "$(set_body | jq -c '.arguments["files-unwanted"] | map(select(. == 0 or . == 1))')" = "[0,1]" ] && echo 0 || echo 1)"
expect "add path" "started after the selection" "$([ "$(calls torrent-start)" -eq 1 ] && echo 0 || echo 1)"
expect "session id" "handshake happens exactly once for the whole run" \
  "$([ "$(handshakes)" -eq 1 ] && echo 0 || echo 1)"
expect "session id" "every other call reuses the cached id" \
  "$([ "$(awk -F'\t' '$2 == "ok"' "$STATE/calls.log" | wc -l)" -eq "$(($(wc -l < "$STATE/calls.log") - 1))" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- case 2
# Already-added path (hub retry): the torrent is there, all files wanted —
# the selection must still be applied, with no second add.
reset_state 0 0 "$(fixture)"
run "$EVENT_EP1"
contains "already-added" "logs already-added" "already-added:"
contains "already-added" "applies the selection anyway" "selected: 1 of 15 files (episodes 1)"
expect "already-added" "no second torrent-add" "$([ "$(calls torrent-add)" -eq 0 ] && echo 0 || echo 1)"
expect "already-added" "torrent-set wants only S01E01" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[2]" ] && echo 0 || echo 1)"
expect "already-added" "exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
# Invariante do sampler: um torrent adotado (sem label) tem de SAIR deste caminho com o label.
contains "already-added" "stamps the missing label" "labelled:"
expect "already-added" "torrent-set carries the flow label and the hash" \
  "$([ "$(label_body | jq -r '.arguments.ids[0] + "=" + (.arguments.labels | join(","))')" = "4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c=anime-tracker" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- case 3
# Retry after a metadata timeout: the torrent is present, paused, metadata
# missing. The next attempt must start it for the file list and then select.
reset_state 0 1 "$(fixture)"
run "$EVENT_EP1"
expect "retry" "starts the torrent to fetch the metadata" \
  "$([ "$(calls torrent-start)" -ge 1 ] && echo 0 || echo 1)"
contains "retry" "applies the selection once the list arrives" "selected: 1 of 15 files (episodes 1)"
expect "retry" "torrent-set wants only S01E01" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[2]" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- case 4
# Metadata never arrives: fail loudly, leave the torrent paused, exit 3.
META_TIMEOUT=0
reset_state 0 999 "$(fixture)"
run "$EVENT_EP1"
expect "metadata timeout" "exits 3 (non-zero, hub retries)" "$([ "$RC" -eq 3 ] && echo 0 || echo 1)"
contains "metadata timeout" "names the reason" "narrow-failed: metadata-unavailable"
contains "metadata timeout" "says the torrent stays paused" "left-paused:"
expect "metadata timeout" "stops the torrent" "$([ "$(calls torrent-stop)" -ge 1 ] && echo 0 || echo 1)"
expect "metadata timeout" "never applies a selection" "$([ "$(calls torrent-set)" -eq 0 ] && echo 0 || echo 1)"
case "$OUT" in *"selected:"*) fail "metadata timeout: no success line for a pack that was not narrowed" ;; *) pass "metadata timeout: no success line for a pack that was not narrowed" ;; esac

# ---------------------------------------------------------------- case 5
# File list known but nothing names the episode (extras only): fail loudly,
# log the list it saw, leave the torrent paused.
META_TIMEOUT=5
EXTRAS_ONLY=$(printf '%s' "$NAMES" | jq -c '[.[0], .[1]]')
reset_state 0 0 "$(fixture '[0,1]' "$EXTRAS_ONLY")"
run "$EVENT_EP1"
expect "no-file" "exits 3" "$([ "$RC" -eq 3 ] && echo 0 || echo 1)"
contains "no-file" "names the reason" "narrow-failed: no-file"
contains "no-file" "logs the file list it saw" "Creditless OP"
expect "no-file" "stops the torrent (stays paused)" "$([ "$(calls torrent-stop)" -ge 1 ] && echo 0 || echo 1)"
expect "no-file" "never applies a selection" "$([ "$(calls torrent-set)" -eq 0 ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- case 6
# narrow_to_episodes=false keeps the old contract: add unpaused, start, no set.
reset_state 1 0 "$(fixture)"
run "$EVENT_FULL"
expect "no narrowing" "exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
expect "no narrowing" "adds unpaused" "$([ "$(add_body | jq -r '.arguments.paused')" = "false" ] && echo 0 || echo 1)"
expect "no narrowing" "does not touch the file selection" "$([ "$(calls torrent-set)" -eq 0 ] && echo 0 || echo 1)"
contains "no narrowing" "logs the add" "added:"

# ---------------------------------------------------------------- case 7
# Second episode of the same pack: the published active set [1,2] replaces the
# current selection — both files wanted because the SET says so, not by union.
reset_state 0 0 "$(fixture '[2]')"
run "$EVENT_EP2_ACTIVE"
contains "active-set" "reports both files" "selected: 2 of 15 files (episodes 1,2)"
expect "active-set" "wants exactly S01E01+S01E02" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[2,3]" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- case 7b
# S71 evidence (f708547e): E09 already imported (its file still wanted in the
# client), re-grab E1 already-added with active set [1] — the selection must be
# exactly E01, never the union with the wanted set the client already carries.
reset_state 0 0 "$(fixture '[10]')"
run "$EVENT_EP1_ACTIVE1"
contains "already-added-active" "logs already-added" "already-added:"
contains "already-added-active" "selects only the active episode" "selected: 1 of 15 files (episodes 1)"
expect "already-added-active" "torrent-set wants only S01E01 (index 2)" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[2]" ] && echo 0 || echo 1)"
expect "already-added-active" "the imported S01E09 (index 10) is unwanted" \
  "$([ "$(set_body | jq -c '.arguments["files-unwanted"] | index(10) != null')" = "true" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- case 7c
# Condition 1 (S71): a legacy event WITHOUT active_episodes still resolves as
# replace over the payload episodes — never a union with the current wanted.
reset_state 0 0 "$(fixture '[10]')"
run "$EVENT_EP1"
contains "legacy-fallback" "logs already-added" "already-added:"
expect "legacy-fallback" "torrent-set wants only S01E01 (index 2), no union with index 10" \
  "$([ "$(set_body | jq -c '.arguments["files-wanted"]')" = "[2]" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------- case 8
# Dry run: computes the plan, changes nothing in the client.
DRY_RUN_MODE=1
reset_state 0 0 "$(fixture)"
run "$EVENT_EP1"
expect "dry-run" "exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
contains "dry-run" "prints the selection it would apply" "dry-run: would set files-wanted=[2]"
expect "dry-run" "sends no torrent-set" "$([ "$(calls torrent-set)" -eq 0 ] && echo 0 || echo 1)"
expect "dry-run" "sends no torrent-start/stop" \
  "$([ "$(( $(calls torrent-start) + $(calls torrent-stop) ))" -eq 0 ] && echo 0 || echo 1)"
DRY_RUN_MODE=0

# ---------------------------------------------------------------- case 9
# The event's own `dir` wins over the env: it is the in-place destination (the
# final series folder) and the log says where it came from.
ANIME_DIR_ENV="/downloads/anime-alt"
reset_state 1 0 "$(fixture)"
run "$EVENT_DIR"
expect "event dir" "adds to the event's dir, not the env one" \
  "$([ "$(add_body | jq -r '.arguments["download-dir"]')" = "/animes/Bleach" ] && echo 0 || echo 1)"
contains "event dir" "logs the dir with its source" "dir=/animes/Bleach (event)"

# ---------------------------------------------------------------- case 10
# No `dir` in the event: ANIME_DOWNLOAD_DIR still decides, as before.
reset_state 1 0 "$(fixture)"
run "$EVENT_FULL"
expect "env dir" "adds to ANIME_DOWNLOAD_DIR" \
  "$([ "$(add_body | jq -r '.arguments["download-dir"]')" = "/downloads/anime-alt" ] && echo 0 || echo 1)"
contains "env dir" "logs the dir with its source" "dir=/downloads/anime-alt (env)"
ANIME_DIR_ENV=""

# ---------------------------------------------------------------- case 11
# In-place dry run: the plan names the same destination and the in-place guard
# does not change an add (only removals are affected).
IN_PLACE_MODE=1
DRY_RUN_MODE=1
reset_state 1 0 "$(fixture)"
run "$EVENT_DIR"
expect "in-place dry-run" "exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
contains "in-place dry-run" "names the event dir" "dir=/animes/Bleach (event)"
IN_PLACE_MODE=0
DRY_RUN_MODE=0

printf '\n%d checks, %d failed\n' "$CASES" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
