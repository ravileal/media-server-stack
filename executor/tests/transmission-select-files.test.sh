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


def torrent():
    files = pack_files()
    current = wanted()
    stats = [
        {"wanted": index in current, "priority": 0, "bytesCompleted": 100}
        for index in range(len(files))
    ]
    return {
        "id": 7,
        "name": NAME,
        "hashString": HASH,
        "metadataPercentComplete": 1,
        "downloadDir": "/downloads/anime/yagate",
        "files": files,
        "fileStats": stats,
    }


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
            self.reply(200, {"result": "success", "arguments": {"torrents": [torrent()]}})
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

run() {  # run <wanted-json> <event-json>
  printf '%s\n' "$1" > "$STATE/wanted.json"
  : > "$STATE/requests.jsonl"
  OUT=$(EVENT_HUB_EVENT="$2" \
        EVENT_HUB_EVENT_ID=42 \
        TRANSMISSION_URL="$URL" \
        TRANSMISSION_SELECT_FILES_CURL_TIMEOUT=5 \
        TRANSMISSION_SELECT_FILES_WAIT=2 \
        bash "$SCRIPT" 2>&1)
  RC=$?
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

printf '\n%d checks, %d failed\n' "$TOTAL" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
