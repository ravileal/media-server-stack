#!/bin/bash
# ============================================================
# transmission-remove.test.sh — end-to-end tests of the command, no docker.
#
# Starts a fake Transmission RPC (python3, loopback, ephemeral port) and runs the
# real script against it. The fake enforces the session-id handshake (409 +
# X-Transmission-Session-Id), records every accepted request and answers per the
# current `mode` file:
#   present          torrent-get returns a 4-file pack, every file wanted;
#                    torrent-remove and torrent-set succeed
#   absent           torrent-get returns no torrent
#   single-file      torrent-get returns a torrent carrying one file
#   no-files         torrent-get returns a torrent with no file list at all
#   no-file-stats    the same pack without `fileStats` (no way to tell wanted from unwanted)
#   already-unwanted the pack with the matched file already `wanted: false` in `fileStats`
#   duplicate        the pack with the same basename in two directories
#   set-fail         torrent-set answers result "invalid files"
#   remove-fail      torrent-remove answers result "torrent not found" (HTTP 200)
#   http-500         every call answers HTTP 500
#
# Covers: exit codes 0/1/2, the skip paths (no info_hash, null, malformed), hash
# normalisation, `torrent_action` = keep|remove|absent|unknown, the keep match by
# `torrent_path` (exact) and by basename (legacy fallback), `delete-local-data` per action, idempotence (already-absent,
# already-unwanted) and the Basic auth header. Prints ok/FAIL per case and exits 1
# when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/transmission-remove.sh"
HASH=0123456789abcdef0123456789abcdef01234567
UPPER=0123456789ABCDEF0123456789ABCDEF01234567
DELETE_PATH="/animes/Yagate Kimi ni Naru (2018)/Season 1/[BD_Subs] Yagate Kimi ni Naru - 02 [1080p].mkv"
# The directory the fake torrent carries its files under — mirrors PACK in the server below.
PACK_DIR="[BD_Subs] Yagate Kimi ni Naru (S01)"

STATE=$(mktemp -d "${TMPDIR:-/tmp}/transmission-remove-test.XXXXXX")
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

printf 'present\n' > "$STATE/mode"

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


def mode():
    try:
        with open(os.path.join(STATE, "mode")) as fh:
            return fh.read().strip()
    except OSError:
        return "present"


def pack_files():
    return [
        {"name": PACK + "/[BD_Subs] Yagate Kimi ni Naru - 01 [1080p].mkv", "length": 100},
        {"name": PACK + "/[BD_Subs] Yagate Kimi ni Naru - 02 [1080p].mkv", "length": 100},
        {"name": PACK + "/[BD_Subs] Yagate Kimi ni Naru - 03 [1080p].mkv", "length": 100},
        {"name": PACK + "/Creditless OP.mkv", "length": 100},
    ]


def torrent(files, wanted=None):
    # Real shape (measured on Transmission 4): `files` has no `wanted`; `fileStats` is the
    # index-aligned list that carries it. The newest client is what the command must read.
    stats = [
        {"wanted": True if wanted is None else wanted.get(index, True), "priority": 0,
         "bytesCompleted": 100}
        for index in range(len(files))
    ]
    return {
        "id": 7,
        "name": NAME,
        "hashString": HASH,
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
        current = mode()
        if current == "http-500":
            self.reply(500, {"error": "boom"})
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
                "authorization": self.headers.get("Authorization") or "",
            }) + "\n")
        method = request.get("method")
        if method == "torrent-get":
            if current == "absent":
                torrents = []
            elif current == "single-file":
                torrents = [torrent([{"name": PACK + "/[BD_Subs] Yagate Kimi ni Naru - 02 [1080p].mkv",
                                      "length": 100}])]
            elif current == "no-files":
                entry = torrent([])
                del entry["files"]
                torrents = [entry]
            elif current == "no-file-stats":
                entry = torrent(pack_files())
                del entry["fileStats"]
                torrents = [entry]
            elif current == "already-unwanted":
                torrents = [torrent(pack_files(), {1: False})]
            elif current == "duplicate":
                files = pack_files()
                files[3]["name"] = PACK + "/Extras/[BD_Subs] Yagate Kimi ni Naru - 02 [1080p].mkv"
                torrents = [torrent(files)]
            else:
                torrents = [torrent(pack_files())]
            self.reply(200, {"result": "success", "arguments": {"torrents": torrents}})
        elif method == "torrent-remove":
            if current == "remove-fail":
                self.reply(200, {"result": "torrent not found"})
            else:
                self.reply(200, {"result": "success"})
        elif method == "torrent-set":
            if current == "set-fail":
                self.reply(200, {"result": "invalid files"})
            else:
                self.reply(200, {"result": "success"})
        else:
            self.reply(200, {"result": "method not recognised"})
        return


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
PY
SERVER_PID=$!

# Wait for the server to publish its port (max 10 s).
for _ in $(seq 1 100); do
  [ -s "$STATE/port" ] && break
  sleep 0.1
done
if [ ! -s "$STATE/port" ]; then
  echo "FAIL - fake RPC did not start:"
  cat "$STATE/server.log" >&2
  exit 1
fi
URL="http://127.0.0.1:$(tr -d '[:space:]' < "$STATE/port")/transmission/rpc"

FAILS=0
TOTAL=0
OUT=""
RC=0

fail() {
  TOTAL=$((TOTAL + 1))
  printf 'FAIL - %s\n' "$1"
  printf '       rc=%s output:\n' "$RC"
  printf '%s\n' "$OUT" | sed 's/^/       | /'
  FAILS=$((FAILS + 1))
}

pass() { TOTAL=$((TOTAL + 1)); printf 'ok - %s\n' "$1"; }

run() {  # run <mode> <event-json> [user pass]
  printf '%s\n' "$1" > "$STATE/mode"
  : > "$STATE/requests.jsonl"
  set +e
  OUT=$(EVENT_HUB_EVENT="$2" \
        EVENT_HUB_EVENT_ID=42 \
        TRANSMISSION_URL="$URL" \
        TRANSMISSION_REMOVE_CURL_TIMEOUT=5 \
        TRANSMISSION_USER="${3:-}" \
        TRANSMISSION_PASS="${4:-}" \
        ANIME_INPLACE="${IN_PLACE_MODE:-0}" \
        bash "$SCRIPT" 2>&1)
  RC=$?
  set -e
}

expect_rc() {  # expect_rc <expected> <description>
  if [ "$RC" -eq "$1" ]; then pass "$2"; else fail "$2 (expected rc=$1, got rc=$RC)"; fi
}

expect_log() {  # expect_log <substring> <description>
  if printf '%s' "$OUT" | grep -Fq -- "$1"; then
    pass "$2"
  else
    fail "$2 (log lacks '$1')"
  fi
}

rpc_calls() {  # number of RPC requests the fake accepted
  if [ -s "$STATE/requests.jsonl" ]; then wc -l < "$STATE/requests.jsonl" | tr -d ' '; else echo 0; fi
}

expect_calls() {  # expect_calls <expected> <description>
  local actual
  actual=$(rpc_calls)
  if [ "$actual" -eq "$1" ]; then pass "$2"; else fail "$2 (expected $1 RPC calls, got $actual)"; fi
}

calls_of() {  # calls_of <method> -> accepted requests of that method
  if [ -s "$STATE/requests.jsonl" ]; then
    jq -r --arg m "$1" 'select(.method == $m) | .method' "$STATE/requests.jsonl" | wc -l | tr -d ' '
  else
    echo 0
  fi
}

expect_method_calls() {  # expect_method_calls <method> <expected> <description>
  local actual
  actual=$(calls_of "$1")
  if [ "$actual" -eq "$2" ]; then pass "$3"; else fail "$3 (expected $2 '$1', got $actual)"; fi
}

# ---------- 1. keep: unselect the deleted file, leave the torrent alone ----------
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"season\":1,\"episodes\":[2],\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep with a matching file -> exit 0"
expect_log "kept: \"[BD_Subs] Yagate Kimi ni Naru (S01) [1080p]\" ($HASH) unselected index 1 of 4" "log names the torrent, the index and the file count"
expect_method_calls torrent-get 1 "keep does one torrent-get"
expect_method_calls torrent-set 1 "keep sends exactly one torrent-set"
expect_method_calls torrent-remove 0 "keep never sends torrent-remove"
SET=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$SET" | jq -c '.arguments["files-unwanted"]')" = "[1]" ] \
   && [ "$(printf '%s' "$SET" | jq -r '.arguments.ids[0]')" = "$HASH" ]; then
  pass "torrent-set unselects exactly index 1 for the event hash"
else
  fail "torrent-set payload wrong: $SET"
fi
FIELDS=$(head -1 "$STATE/requests.jsonl" | jq -c '.arguments.fields')
if printf '%s' "$FIELDS" | grep -Fq '"files"'; then
  pass "keep asks torrent-get for the file list"
else
  fail "keep torrent-get did not request 'files' (fields=$FIELDS)"
fi
expect_log "handshake: got session id on 409" "keep also does the 409 handshake"

# ---------- 2. keep: no file matches the basename -> touch nothing ----------
run present "{\"event\":\"EpisodeFileDelete\",\"path\":\"/animes/yagate/S01E01.mkv\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep without a matching file -> exit 0"
expect_log "keep: no file matched (basename) \"S01E01.mkv\" in" "log says which basename did not match"
expect_calls 1 "no matching file: only the torrent-get runs"

# ---------- 3. keep: torrent already gone -> exit 0 ----------
run absent "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep on an already-absent torrent -> exit 0"
expect_log "already-absent: $HASH" "log says already-absent in keep mode"
expect_method_calls torrent-set 0 "keep on an absent torrent sends no torrent-set"

# ---------- 4. keep: single-file torrent is never removed ----------
run single-file "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep on a single-file torrent -> exit 0"
expect_log "carries 1 file(s) — no other episode to preserve" "log explains the single-file case"
expect_calls 1 "single-file torrent: no RPC that changes the client"

# ---------- 4b. keep: torrent-get without a file list -> leave the torrent ----------
run no-files "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep without a file list -> exit 0"
expect_log "keep: torrent-get returned no file list" "log says the file list was missing"
expect_calls 1 "no file list: no RPC that changes the client"

# ---------- 4c. keep: no fileStats -> treated as wanted and the set is sent ----------
run no-file-stats "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep without fileStats -> exit 0"
expect_log "kept: " "log says the file was unselected"
expect_method_calls torrent-set 1 "no fileStats: the set is still sent"
expect_method_calls torrent-remove 0 "no fileStats: the torrent is never removed"

# ---------- 5. keep: file already unwanted -> idempotent, no RPC ----------
run already-unwanted "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep on an already-unwanted file -> exit 0"
expect_log "already-unwanted: (basename) \"[BD_Subs] Yagate Kimi ni Naru - 02 [1080p].mkv\"" "log says already-unwanted"
expect_calls 1 "already-unwanted: only the torrent-get runs"

# ---------- 6. keep: no path in the event -> touch nothing ----------
run present "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep without a path -> exit 0"
expect_log "keep: no path in the event" "log says the path is missing"
expect_calls 1 "no path: only the torrent-get runs"

# ---------- 7. keep: torrent-set refused -> retryable ----------
run set-fail "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 1 "refused torrent-set -> exit 1 (hub retries)"
expect_log "torrent-set answered result=invalid files" "log carries the refusal"
expect_method_calls torrent-remove 0 "a refused set still never removes the torrent"

# ---------- 8. keep: the same basename in two directories is fully unselected ----------
run duplicate "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep with a duplicated basename -> exit 0"
DUP=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$DUP" | jq -c '.arguments["files-unwanted"]')" = "[1,3]" ]; then
  pass "every file sharing the basename is unselected ([1,3])"
else
  fail "duplicated basename payload wrong: $DUP"
fi

# ---------- 8b. keep: the library path was renamed, torrent_path is the exact key ----------
# Measured in the sandbox: the importer writes `<Series> - S01E02 - <Title>.mkv` while the torrent
# carries `[BD_Subs] Yagate Kimi ni Naru - 02 [1080p].mkv`, so a basename match finds nothing.
run present "{\"event\":\"EpisodeFileDelete\",\"path\":\"/animes/Yagate Kimi ni Naru (2018)/Season 1/Yagate Kimi ni Naru - S01E02 - Something.mkv\",\"torrent_path\":\"$PACK_DIR/[BD_Subs] Yagate Kimi ni Naru - 02 [1080p].mkv\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep with a renamed library file -> exit 0"
expect_log "kept: " "log says the file was unselected"
expect_log "match=torrent_path" "log says which key matched"
SET=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$SET" | jq -c '.arguments["files-unwanted"]')" = "[1]" ]; then
  pass "torrent_path: exactly the named file is unselected"
else
  fail "torrent_path: expected files-unwanted [1], got $SET"
fi
expect_method_calls torrent-remove 0 "torrent_path: the torrent is never removed"

# ---------- 8c. keep: a torrent_path the client does not carry touches nothing ----------
run present "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"torrent_path\":\"$PACK_DIR/nope.mkv\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\"}"
expect_rc 0 "keep with an unknown torrent_path -> exit 0"
expect_log "keep: no file matched (torrent_path)" "log names the torrent_path key"
expect_calls 1 "unknown torrent_path: only the torrent-get runs"

# ---------- 9. remove: explicit action deletes the payload ----------
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"remove\"}"
expect_rc 0 "explicit remove -> exit 0"
expect_log "removed: \"[BD_Subs] Yagate Kimi ni Naru (S01) [1080p]\" ($HASH)" "log names the removed torrent and hash"
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.method')" = "torrent-remove" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "true" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments.ids[0]')" = "$HASH" ]; then
  pass "remove sends the hash and delete-local-data=true"
else
  fail "remove payload wrong: $LAST"
fi
expect_method_calls torrent-set 0 "remove sends no torrent-set"

# ---------- 9b. in-place remove keeps the payload (it IS the library file) ----------
IN_PLACE_MODE=1
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"remove\"}"
expect_rc 0 "in-place remove -> exit 0"
expect_log "in-place: keeping data" "in-place logs that the data stays"
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.method')" = "torrent-remove" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "false" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments.ids[0]')" = "$HASH" ]; then
  pass "in-place remove sends delete-local-data=false"
else
  fail "in-place remove payload wrong: $LAST"
fi
IN_PLACE_MODE=0

# ---------- 9c. R1: remove + torrent_delete_data:false drops only the entry ----------
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"remove\",\"torrent_delete_data\":false}"
expect_rc 0 "R1 remove + torrent_delete_data=false -> exit 0"
expect_log "removed: \"[BD_Subs] Yagate Kimi ni Naru (S01) [1080p]\" ($HASH)" "R1 log names the removed torrent"
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.method')" = "torrent-remove" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "false" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments.ids[0]')" = "$HASH" ]; then
  pass "R1 sends exactly delete-local-data=false for the event hash"
else
  fail "R1 payload wrong (expected delete-local-data=false): $LAST"
fi
expect_method_calls torrent-remove 1 "R1 sends exactly one torrent-remove"
expect_method_calls torrent-set 0 "R1 sends no torrent-set"

# ---------- 9d. R2: remove + torrent_delete_data:true deletes the payload ----------
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"remove\",\"torrent_delete_data\":true}"
expect_rc 0 "R2 remove + torrent_delete_data=true -> exit 0"
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.method')" = "torrent-remove" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "true" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments.ids[0]')" = "$HASH" ]; then
  pass "R2 sends exactly delete-local-data=true for the event hash"
else
  fail "R2 payload wrong (expected delete-local-data=true): $LAST"
fi
expect_method_calls torrent-set 0 "R2 sends no torrent-set"

# ---------- 9e. R3: field absent (or null) keeps the current behaviour, incl. in-place ----------
IN_PLACE_MODE=1
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"remove\"}"
expect_rc 0 "R3 absent field + in-place remove -> exit 0"
expect_log "in-place: keeping data" "R3 absent field + in-place logs that the data stays"
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.method')" = "torrent-remove" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "false" ]; then
  pass "R3 absent field + in-place sends delete-local-data=false"
else
  fail "R3 absent field + in-place payload wrong: $LAST"
fi
IN_PLACE_MODE=0
run present "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\",\"torrent_action\":\"remove\",\"torrent_delete_data\":null}"
expect_rc 0 "R3 null field remove -> exit 0"
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "true" ]; then
  pass "R3 null field is treated as absent (delete-local-data=true outside in-place)"
else
  fail "R3 null field payload wrong (expected true): $LAST"
fi

# ---------- 9f. in-place exception wins over an explicit true ----------
IN_PLACE_MODE=1
run present "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\",\"torrent_action\":\"remove\",\"torrent_delete_data\":true}"
expect_rc 0 "in-place + torrent_delete_data=true -> exit 0"
expect_log "in-place: keeping data" "in-place + true logs that the data stays"
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "false" ]; then
  pass "in-place overrides explicit true (delete-local-data=false)"
else
  fail "in-place + true payload wrong (expected false): $LAST"
fi
IN_PLACE_MODE=0

# ---------- 9g. R4: keep ignores the field — deselects only, never removes ----------
run present "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"keep\",\"torrent_delete_data\":true}"
expect_rc 0 "R4 keep + torrent_delete_data=true -> exit 0"
expect_log "kept: " "R4 keep still only unselects the file"
expect_method_calls torrent-set 1 "R4 keep sends exactly one torrent-set"
expect_method_calls torrent-remove 0 "R4 keep never sends torrent-remove"

# ---------- 10. field absent = remove (old queued events) ----------
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"season\":1,\"episodes\":[3],\"path\":\"/animes/x.mkv\",\"info_hash\":\"$HASH\"}"
expect_rc 0 "absent torrent_action -> exit 0"
expect_log "removed: \"[BD_Subs] Yagate Kimi ni Naru (S01) [1080p]\" ($HASH)" "absent action removes like before"
expect_method_calls torrent-remove 1 "absent action sends exactly one torrent-remove"
LEGACY=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LEGACY" | jq -r '.arguments["delete-local-data"]')" = "true" ]; then
  pass "absent action also sends delete-local-data=true"
else
  fail "absent action payload wrong: $LEGACY"
fi
expect_method_calls torrent-set 0 "absent action sends no torrent-set"
expect_calls 2 "absent action: one torrent-get and one torrent-remove"
# `TR_SID` lives inside the `rpc` function, which command substitution runs in a
# subshell: each call starts without a session and pays one 409. That is the same
# handshake the sibling commands do; only the 200s reach the fake's log.
HANDSHAKES=$(printf '%s' "$OUT" | grep -cF 'handshake: got session id on 409')
if [ "$HANDSHAKES" -eq 2 ]; then
  pass "both RPC calls completed the session handshake"
else
  fail "expected 2 handshakes, got $HANDSHAKES"
fi

# ---------- 11. unknown torrent_action -> leave the client alone ----------
run present "{\"event\":\"EpisodeFileDelete\",\"path\":\"$DELETE_PATH\",\"info_hash\":\"$HASH\",\"torrent_action\":\"delete\"}"
expect_rc 0 "unknown torrent_action -> exit 0 (no retry loop)"
expect_log "skip: unknown torrent_action \"delete\"" "log names the unknown action"
expect_calls 0 "no RPC for an unknown action"

# ---------- 12. upper-case hash is normalised before the RPC ----------
run present "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$UPPER\"}"
expect_rc 0 "upper-case hash -> exit 0"
GET_IDS=$(head -1 "$STATE/requests.jsonl" | jq -r '.arguments.ids[0]')
if [ "$GET_IDS" = "$HASH" ]; then
  pass "torrent-get asks for the lower-case hash"
else
  fail "torrent-get asked for '$GET_IDS' (expected '$HASH')"
fi

# ---------- 13. already gone: exit 0, no remove call ----------
run absent "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}"
expect_rc 0 "torrent already absent -> exit 0"
expect_log "already-absent: $HASH" "log says already-absent"
if grep -q '"method": "torrent-remove"' "$STATE/requests.jsonl" 2>/dev/null; then
  fail "torrent-remove was called for an absent torrent"
else
  pass "no torrent-remove for an absent torrent"
fi

# ---------- 14. Transmission answers a non-success result -> retryable ----------
run remove-fail "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}"
expect_rc 1 "refused remove -> exit 1 (hub retries)"
expect_log "torrent-remove answered result=torrent not found" "log carries the refusal"

# ---------- 15. HTTP != 200 -> retryable ----------
run http-500 "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}"
expect_rc 1 "HTTP 500 -> exit 1 (hub retries)"
expect_log "rpc failed: HTTP 500" "log says HTTP 500"

# ---------- 16. invalid events -> exit 2, no RPC at all ----------
run present 'not json'
expect_rc 2 "broken JSON -> exit 2"
expect_log "invalid event: EVENT_HUB_EVENT is not valid JSON" "log says the event is invalid"
expect_calls 0 "no RPC for a broken event"

run present ''
expect_rc 2 "empty event -> exit 2"
expect_log "invalid event: EVENT_HUB_EVENT is empty" "log says the event is empty"
expect_calls 0 "no RPC for an empty event"

# ---------- 17. no usable hash -> skip, exit 0, no RPC ----------
run present '{"event":"EpisodeFileDelete","title":"X","path":"/animes/x.mkv"}'
expect_rc 0 "Sonarr payload without info_hash -> exit 0"
expect_log "skip: no usable info_hash" "log says skip: no usable info_hash"
expect_calls 0 "no RPC without a hash"

run present '{"event":"EpisodeFileDelete","info_hash":null}'
expect_rc 0 "info_hash null -> exit 0"
expect_log "skip: no usable info_hash" "null hash is skipped too"
expect_calls 0 "no RPC for a null hash"

run present '{"event":"EpisodeFileDelete","info_hash":"abc123"}'
expect_rc 0 "malformed info_hash -> exit 0"
expect_log "skip: no usable info_hash" "malformed hash is skipped"
expect_calls 0 "no RPC for a malformed hash"

# ---------- 18. credentials go out as Basic auth ----------
run present "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}" "user" "pass"
expect_rc 0 "authenticated run -> exit 0"
AUTH=$(head -1 "$STATE/requests.jsonl" | jq -r '.authorization')
case "$AUTH" in
  "Basic "*) pass "Authorization: Basic *** sent" ;;
  *) fail "no Basic auth header (got '$AUTH')" ;;
esac

if [ "$FAILS" -ne 0 ]; then
  printf '%d of %d case(s) failed\n' "$FAILS" "$TOTAL"
  exit 1
fi
printf 'all %d cases ok\n' "$TOTAL"
