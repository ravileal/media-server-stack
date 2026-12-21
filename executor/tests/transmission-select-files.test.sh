#!/bin/bash
# ============================================================
# transmission-select-files.test.sh — end-to-end tests of the command, no docker.
#
# Starts a fake Transmission RPC (python3, loopback, ephemeral port) and runs the
# real script against it. The fake enforces the session-id handshake (409 +
# X-Transmission-Session-Id), records every accepted request, and answers
# torrent-get with a 6-file pack whose wanted set comes from `wanted.json`.
#
# Covers (S71): the `episodes` shape carries the hash ACTIVE SET published by
# the api and is applied as replace — never a union with the wanted set the
# client already carries; the `files` shape stays a replace; no match is an
# honest log line with no torrent-set. Prints ok/FAIL per case, exits 1 on
# any failure.
#
# Spec 25 (delayed metadata): the fake answers the first
# `metadata_delay_gets` accepted torrent-get calls with the torrent PRESENT
# but carrying no file list (`files: []`), then the full pack — the delay is
# a scripted response count, never a wall-clock sleep in the fake. The
# script's poll interval is overridden to 0.1 s (test-only env) so a ceiling
# of 1 s / 5 s in the cases below stays fast and deterministic.
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/transmission-select-files.sh"
HASH=0123456789abcdef0123456789abcdef01234567

STATE=$(mktemp -d "${TMPDIR:-/tmp}/transmission-select-files-test.XXXXXX")
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

printf '[4]\n' > "$STATE/wanted.json"

# ---------- fake Transmission RPC ----------
python3 - "$STATE" > "$STATE/port" 2> "$STATE/server.log" <<'PY' &
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = sys.argv[1]
SESSION = "test-session-1"
HASH = "0123456789abcdef0123456789abcdef01234567"
PACK = "[BD_Subs] Yagate Kimi ni Naru (S01)"
NAME = "[BD_Subs] Yagate Kimi ni Naru (S01) [1080p]"


def wanted():
    try:
        with open(os.path.join(STATE, "wanted.json")) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return []


def pack_files():
    return [
        {"name": PACK + "/[BD_Subs] Yagate Kimi ni Naru - %02d [1080p].mkv" % n, "length": 100}
        for n in range(1, 7)
    ]


def torrent(with_files=True):
    files = pack_files() if with_files else []
    current = wanted()
    stats = [
        {"wanted": index in current, "priority": 0, "bytesCompleted": 100}
        for index in range(len(files))
    ]
    return {
        "id": 7,
        "name": NAME,
        "hashString": HASH,
        "metadataPercentComplete": 1 if with_files else 0,
        "downloadDir": "/downloads/anime/yagate",
        "files": files,
        "fileStats": stats,
    }


def delay_gets():
    try:
        with open(os.path.join(STATE, "metadata_delay_gets")) as fh:
            return int(fh.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def absent_mode():
    try:
        with open(os.path.join(STATE, "absent")) as fh:
            return fh.read().strip() == "1"
    except OSError:
        return False


def next_get():
    path = os.path.join(STATE, "get_count")
    try:
        with open(path) as fh:
            n = int(fh.read().strip() or 0)
    except (OSError, ValueError):
        n = 0
    n += 1
    with open(path, "w") as fh:
        fh.write(str(n))
    return n


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, code, payload=None, extra=None):
        body = b"" if payload is None else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length)
        if self.headers.get("X-Transmission-Session-Id") != SESSION:
            self.reply(409, None, {"X-Transmission-Session-Id": SESSION})
            return
        try:
            request = json.loads(raw or b"{}")
        except ValueError:
            self.reply(400, {"error": "bad json"})
            return
        with open(os.path.join(STATE, "requests.jsonl"), "a") as fh:
            fh.write(json.dumps({
                "method": request.get("method"),
                "arguments": request.get("arguments") or {},
            }) + "\n")
        method = request.get("method")
        if method == "torrent-get":
            n = next_get()
            if absent_mode():
                torrents = []
            elif n <= delay_gets():
                # Present but no metadata yet: torrent exists, no file list.
                torrents = [torrent(with_files=False)]
            else:
                torrents = [torrent()]
            self.reply(200, {"result": "success", "arguments": {"torrents": torrents}})
        elif method in ("torrent-set", "torrent-start", "torrent-stop"):
            self.reply(200, {"result": "success", "arguments": {}})
        else:
            self.reply(200, {"result": "success", "arguments": {}})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
PY
SERVER_PID=$!

for _ in $(seq 1 50); do
  [ -s "$STATE/port" ] && break
  sleep 0.1
done
PORT=$(cat "$STATE/port")
URL="http://127.0.0.1:$PORT/transmission/rpc"

TOTAL=0
FAILS=0
OUT=""
RC=0

pass() { TOTAL=$((TOTAL + 1)); printf 'ok - %s\n' "$1"; }
fail() { TOTAL=$((TOTAL + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

run() {  # run <wanted-json> <event-json>; knobs via DELAY_GETS/ABSENT/WAIT_OVERRIDE/POLL_OVERRIDE
  printf '%s\n' "$1" > "$STATE/wanted.json"
  printf '%s\n' "${DELAY_GETS:-0}" > "$STATE/metadata_delay_gets"
  printf '%s\n' "${ABSENT:-0}" > "$STATE/absent"
  printf '0\n' > "$STATE/get_count"
  : > "$STATE/requests.jsonl"
  OUT=$(EVENT_HUB_EVENT="$2" \
        EVENT_HUB_EVENT_ID=42 \
        TRANSMISSION_URL="$URL" \
        TRANSMISSION_SELECT_FILES_CURL_TIMEOUT=5 \
        TRANSMISSION_SELECT_FILES_WAIT="${WAIT_OVERRIDE:-2}" \
        TRANSMISSION_SELECT_FILES_POLL_INTERVAL="${POLL_OVERRIDE:-0.1}" \
        bash "$SCRIPT" 2>&1)
  RC=$?
}

get_count() { cat "$STATE/get_count" 2>/dev/null || echo 0; }

expect_gets() {  # expect_gets <n> <desc>
  if [ "$(get_count)" = "$1" ]; then pass "$2"; else fail "$2 (torrent-gets=$(get_count), expected $1)"; fi
}

expect_gets_gt() {  # expect_gets_gt <n> <desc>
  if [ "$(get_count)" -gt "$1" ] 2>/dev/null; then pass "$2"; else fail "$2 (torrent-gets=$(get_count), expected > $1)"; fi
}

expect_no_log() {
  if printf '%s' "$OUT" | grep -Fq -- "$1"; then
    fail "$2 (unexpected log '$1')"
  else
    pass "$2"
  fi
}

expect_rc() {
  if [ "$RC" -eq "$1" ]; then pass "$2"; else fail "$2 (expected rc=$1, got rc=$RC)"; fi
}

expect_log() {
  if printf '%s' "$OUT" | grep -Fq -- "$1"; then
    pass "$2"
  else
    fail "$2 (log lacks '$1')"
  fi
}

set_body() { jq -r 'select(.method == "torrent-set") | .arguments | @json' "$STATE/requests.jsonl" 2>/dev/null | head -1; }

expect_wanted() {  # expect_wanted <expected-json> <desc>
  local got
  got=$(set_body | jq -c '.["files-wanted"]' 2>/dev/null)
  if [ "$got" = "$1" ]; then pass "$2"; else fail "$2 (files-wanted=$got, expected $1)"; fi
}

expect_no_set() {
  if [ -z "$(set_body)" ]; then pass "$1"; else fail "$1 (unexpected torrent-set: $(set_body))"; fi
}

EV='{"download_id":"d1","info_hash":"'$HASH'","season":1,"episodes":[1]}'
EV12='{"download_id":"d1","info_hash":"'$HASH'","season":1,"episodes":[1,2]}'
EV_FILES='{"download_id":"d1","info_hash":"'$HASH'","files":[3]}'
EV_NONE='{"download_id":"d1","info_hash":"'$HASH'","season":1,"episodes":[9]}'

# 1. S71 evidence shape: active set [1] while the client still wants ep5 (index 4,
#    e.g. an already-imported episode): replace, never union.
run '[4]' "$EV"
expect_rc 0 "active set [1] -> exit 0"
expect_log "selected: 1 of 6 files (episodes 1)" "log reports the single active file"
expect_wanted "[0]" "wanted is exactly episode 1, the imported ep5 file leaves the set"

# 2. Active set [1,2] (two live rows): both files wanted, the stale one out.
run '[4]' "$EV12"
expect_rc 0 "active set [1,2] -> exit 0"
expect_log "selected: 2 of 6 files (episodes 1,2)" "log reports both active files"
expect_wanted "[0,1]" "wanted is exactly the active set"

# 3. Idempotent redelivery: already exactly the active set -> already-selected, no set.
run '[0,1]' "$EV12"
expect_rc 0 "already selected -> exit 0"
expect_log "already-selected" "log names the no-op"
expect_no_set "no torrent-set when the selection already matches"

# 4. files mode stays a replace (manual queue selection, unchanged contract).
run '[4]' "$EV_FILES"
expect_rc 0 "files mode -> exit 0"
expect_wanted "[3]" "files mode replaces with the picked index"

# 5. No file names the requested episode: honest log, no torrent-set, exit 0.
run '[4]' "$EV_NONE"
expect_rc 0 "no match -> exit 0"
expect_log "no-file" "log names the no-match"
expect_no_set "no torrent-set when nothing matches"

# 6. V1 (spec 25): already-added, metadata delayed 2 gets within the budget.
#    Antes: wanted=[4]; durante: 2 torrent-get sem files (nenhum torrent-set,
#    nenhum not-live); depois: exactly the payload set applied. RED pre-fix:
#    the first empty file list exits not-live at once and no set is sent.
DELAY_GETS=2; WAIT_OVERRIDE=5
run '[4]' "$EV"
DELAY_GETS=0; WAIT_OVERRIDE=2
expect_rc 0 "V1 delayed metadata within budget -> exit 0"
expect_log "selected: 1 of 6 files (episodes 1)" "V1 waits for metadata then applies the payload set (replace)"
expect_wanted "[0]" "V1 files-wanted is exactly episode 1 after metadata arrives"
expect_no_log "not-live" "V1 never reports not-live when metadata arrives within the budget"
expect_gets 3 "V1 polls torrent-get until the file list is usable (2 delayed + 1 ready)"

# 7. V2 (spec 25): metadata never arrives within the ceiling.
#    Antes/durante: every get is present-but-no-files; depois: exit 0
#    not-live, zero mutation — never a partial selection.
DELAY_GETS=999999; WAIT_OVERRIDE=1
run '[4]' "$EV"
DELAY_GETS=0; WAIT_OVERRIDE=2
expect_rc 0 "V2 ceiling exhausted -> exit 0"
expect_log "not-live: $HASH — metadata is not available yet" "V2 logs present-but-no-metadata at the ceiling"
expect_no_set "V2 zero mutation: no torrent-set"
expect_gets_gt 1 "V2 kept polling until the ceiling instead of giving up on the first empty file list"
expect_no_log "selected:" "V2 never applies a partial selection"

# 8. V3 (spec 25): immediate metadata -> applied on the first poll, no extra wait.
run '[4]' "$EV"
expect_rc 0 "V3 immediate metadata -> exit 0"
expect_gets 1 "V3 immediate metadata: single torrent-get, no extra poll"
expect_wanted "[0]" "V3 files-wanted is exactly episode 1 (happy path intact)"

# 9. Absent torrent keeps its own not-live wording (distinct from no-metadata)
#    and the existing poll-until-ceiling behaviour.
ABSENT=1; WAIT_OVERRIDE=1
run '[4]' "$EV"
ABSENT=0; WAIT_OVERRIDE=2
expect_rc 0 "absent torrent -> exit 0 at the ceiling"
expect_log "not-live: $HASH — torrent is not in Transmission yet" "absent torrent is distinguished from present-but-no-metadata"
expect_no_set "absent torrent: no torrent-set"
expect_gets_gt 1 "absent torrent polls until the ceiling (existing behaviour preserved)"

printf '\n%d checks, %d failed\n' "$TOTAL" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
