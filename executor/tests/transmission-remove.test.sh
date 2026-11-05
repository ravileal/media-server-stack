#!/bin/bash
# ============================================================
# transmission-remove.test.sh — end-to-end tests of the command, no docker.
#
# Starts a fake Transmission RPC (python3, loopback, ephemeral port) and runs the
# real script against it. The fake enforces the session-id handshake (409 +
# X-Transmission-Session-Id), records every accepted request and answers per the
# current `mode` file:
#   present      torrent-get returns the torrent, torrent-remove succeeds
#   absent       torrent-get returns no torrent
#   remove-fail  torrent-remove answers result "torrent not found" (HTTP 200)
#   http-500     every call answers HTTP 500
#
# Covers: exit codes 0/1/2, the skip paths (no info_hash, null, malformed), hash
# normalisation, the delete-local-data flag, idempotence (already-absent) and the
# Basic auth header. Prints ok/FAIL per case and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/transmission-remove.sh"
HASH=0123456789abcdef0123456789abcdef01234567
UPPER=0123456789ABCDEF0123456789ABCDEF01234567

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


def mode():
    try:
        with open(os.path.join(STATE, "mode")) as fh:
            return fh.read().strip()
    except OSError:
        return "present"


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
            torrents = [] if current == "absent" else [{
                "id": 7,
                "name": "[BD_Subs] Yagate Kimi ni Naru (S01) [1080p]",
                "hashString": HASH,
                "downloadDir": "/downloads/anime/yagate",
            }]
            self.reply(200, {"result": "success", "arguments": {"torrents": torrents}})
        elif method == "torrent-remove":
            if current == "remove-fail":
                self.reply(200, {"result": "torrent not found"})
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

# ---------- 1. torrent present: removed, handshake retried, data kept ----------
run present "{\"event\":\"EpisodeFileDelete\",\"title\":\"Yagate Kimi ni Naru\",\"season\":1,\"episodes\":[3],\"path\":\"/animes/x.mkv\",\"info_hash\":\"$HASH\"}"
expect_rc 0 "present torrent -> exit 0"
expect_log "handshake: got session id on 409" "409 handshake retried once"
expect_log "removed: \"[BD_Subs] Yagate Kimi ni Naru (S01) [1080p]\" ($HASH)" "log names the removed torrent and hash"
expect_calls 2 "one accepted torrent-get and one accepted torrent-remove"
# `TR_SID` lives inside the `rpc` function, which command substitution runs in a
# subshell: each of the two calls starts without a session and pays one 409. That
# is the same handshake the sibling commands do; only the 200s reach the fake's log.
HANDSHAKES=$(printf '%s' "$OUT" | grep -cF 'handshake: got session id on 409')
if [ "$HANDSHAKES" -eq 2 ]; then
  pass "both RPC calls completed the session handshake"
else
  fail "expected 2 handshakes, got $HANDSHAKES"
fi
# The remove is the last accepted request: ids = the normalised hash, data kept.
LAST=$(tail -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$LAST" | jq -r '.method')" = "torrent-remove" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments["delete-local-data"]')" = "false" ] \
   && [ "$(printf '%s' "$LAST" | jq -r '.arguments.ids[0]')" = "$HASH" ]; then
  pass "torrent-remove sends the hash and delete-local-data=false"
else
  fail "torrent-remove payload wrong: $LAST"
fi

# ---------- 2. upper-case hash is normalised before the RPC ----------
run present "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$UPPER\"}"
expect_rc 0 "upper-case hash -> exit 0"
GET_IDS=$(head -1 "$STATE/requests.jsonl" | jq -r '.arguments.ids[0]')
if [ "$GET_IDS" = "$HASH" ]; then
  pass "torrent-get asks for the lower-case hash"
else
  fail "torrent-get asked for '$GET_IDS' (expected '$HASH')"
fi

# ---------- 3. already gone: exit 0, no remove call ----------
run absent "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}"
expect_rc 0 "torrent already absent -> exit 0"
expect_log "already-absent: $HASH" "log says already-absent"
if grep -q '"method": "torrent-remove"' "$STATE/requests.jsonl" 2>/dev/null; then
  fail "torrent-remove was called for an absent torrent"
else
  pass "no torrent-remove for an absent torrent"
fi

# ---------- 4. Transmission answers a non-success result -> retryable ----------
run remove-fail "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}"
expect_rc 1 "refused remove -> exit 1 (hub retries)"
expect_log "torrent-remove answered result=torrent not found" "log carries the refusal"

# ---------- 5. HTTP != 200 -> retryable ----------
run http-500 "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}"
expect_rc 1 "HTTP 500 -> exit 1 (hub retries)"
expect_log "rpc failed: HTTP 500" "log says HTTP 500"

# ---------- 6. invalid events -> exit 2, no RPC at all ----------
run present 'not json'
expect_rc 2 "broken JSON -> exit 2"
expect_log "invalid event: EVENT_HUB_EVENT is not valid JSON" "log says the event is invalid"
expect_calls 0 "no RPC for a broken event"

run present ''
expect_rc 2 "empty event -> exit 2"
expect_log "invalid event: EVENT_HUB_EVENT is empty" "log says the event is empty"
expect_calls 0 "no RPC for an empty event"

# ---------- 7. no usable hash -> skip, exit 0, no RPC ----------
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

# ---------- 8. credentials go out as Basic auth ----------
run present "{\"event\":\"EpisodeFileDelete\",\"info_hash\":\"$HASH\"}" "user" "pass"
expect_rc 0 "authenticated run -> exit 0"
AUTH=$(head -1 "$STATE/requests.jsonl" | jq -r '.authorization')
case "$AUTH" in
  "Basic "*) pass "Authorization: Basic header sent" ;;
  *) fail "no Basic auth header (got '$AUTH')" ;;
esac

if [ "$FAILS" -ne 0 ]; then
  printf '%d of %d case(s) failed\n' "$FAILS" "$TOTAL"
  exit 1
fi
printf 'all %d cases ok\n' "$TOTAL"
