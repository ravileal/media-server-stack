#!/bin/bash
# ============================================================
# torrent-health.test.sh — end-to-end tests of the probe, no docker.
#
# Starts a fake Transmission RPC (python3, loopback, ephemeral port) and runs the
# real script against it. The fake enforces the session-id handshake (409 +
# X-Transmission-Session-Id) and answers torrent-get per the current `mode`:
#   no-peers        downloading, 3.2 %, 0 peers, idle 515 s, tracker says 3 seeds
#   healthy         downloading, 43.8 %, 2 peers, 1 MiB/s, eta 42 s
#   one-peer        downloading, 1 peer, 2 KiB/s (singular wording)
#   complete        seeding, 100 %
#   stopped         stopped, incomplete, 0 peers
#   idle            2 peers, 0 B/s, no activity for 800 s
#   young           0 peers but added 50 s ago (below the min age)
#   never-active    activityDate 0 (never active): idle is measured from addedDate
#   unknown-tracker 0 peers, tracker has never answered (seeds/leechers -1)
#   pair            two torrents: HASH healthy, OTHER 0 peers (batch, in one RPC)
#   upper           the torrent's hashString comes back UPPER case
#   absent          torrent-get returns no torrent (unknown hash)
#   http-500        every call answers HTTP 500
#   refused         torrent-get answers result "invalid ids" (HTTP 200)
#   no-torrents     torrent-get answers success without arguments.torrents
#
# Covers: the six verdicts per torrent, the rule order (complete before stopped),
# both thresholds (TORRENT_HEALTH_MIN_AGE / TORRENT_HEALTH_IDLE_SECONDS), the
# tracker -1 passthrough, exit codes 0/1/2, hash normalisation, ONE and only one
# RPC for N hashes, the requested fields/ids, one entry per requested hash in
# order (absent hash -> missing), duplicate collapsing, stdout purity and Basic
# auth. Prints ok/FAIL per case and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/torrent-health.sh"
HASH=0123456789abcdef0123456789abcdef01234567
UPPER=0123456789ABCDEF0123456789ABCDEF01234567
OTHER=89abcdef0123456789abcdef0123456789abcdef
THIRD=fedcba9876543210fedcba9876543210fedcba98

STATE=$(mktemp -d "${TMPDIR:-/tmp}/torrent-health-test.XXXXXX")
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

printf 'no-peers\n' > "$STATE/mode"

# ---------- fake Transmission RPC ----------
python3 - "$STATE" > "$STATE/port" 2> "$STATE/server.log" <<'PY' &
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = sys.argv[1]
SESSION = "test-session-health"
HASH = "0123456789abcdef0123456789abcdef01234567"
OTHER = "89abcdef0123456789abcdef0123456789abcdef"


def mode():
    try:
        with open(os.path.join(STATE, "mode")) as fh:
            return fh.read().strip()
    except OSError:
        return "no-peers"


def tracker(seeds, leechers, succeeded=True, announced=True, announce_ago=300,
            result="Success"):
    now = int(time.time())
    return {
        "announce": "http://tracker.example:6969/announce",
        "host": "tracker.example",
        "id": 1,
        "announceState": 1,
        "hasAnnounced": announced,
        "hasScraped": True,
        "lastAnnounceSucceeded": succeeded,
        "lastAnnounceResult": result,
        "lastAnnounceTime": (now - announce_ago) if announced else 0,
        "lastAnnounceTimedOut": False,
        "seederCount": seeds,
        "leecherCount": leechers,
    }


def torrent(**overrides):
    now = int(time.time())
    entry = {
        "id": 7,
        "name": "Show S01 1080p",
        "hashString": HASH,
        "status": 4,
        "percentDone": 0.032,
        "rateDownload": 0,
        "rateUpload": 0,
        "eta": -1,
        "addedDate": now - 600,
        "activityDate": now - 515,
        "peersConnected": 0,
        "peersSendingToUs": 0,
        "peersGettingFromUs": 0,
        "trackers": [],
        "trackerStats": [tracker(3, 12)],
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads/anime",
        "labels": ["anime-tracker"],
    }
    entry.update(overrides)
    return entry


def body_for(current):
    now = int(time.time())
    if current == "absent":
        return {"result": "success", "arguments": {"torrents": []}}
    if current == "pair":
        return {"result": "success", "arguments": {"torrents": [
            torrent(
                percentDone=0.4379,
                rateDownload=1048576,
                eta=42,
                addedDate=now - 3600,
                activityDate=now - 2,
                peersConnected=2,
                peersSendingToUs=1,
                trackerStats=[tracker(5, 7)],
            ),
            torrent(
                hashString=OTHER,
                name="Show S01E02 1080p",
                percentDone=0.01,
                addedDate=now - 900,
                activityDate=now - 800,
                peersConnected=0,
                trackerStats=[tracker(0, 0)],
            ),
        ]}}
    if current == "upper":
        return {"result": "success", "arguments": {"torrents": [torrent(
            hashString=HASH.upper(),
        )]}}
    if current == "healthy":
        return {"result": "success", "arguments": {"torrents": [torrent(
            percentDone=0.4379,
            rateDownload=1048576,
            rateUpload=0,
            eta=42,
            addedDate=now - 3600,
            activityDate=now - 2,
            peersConnected=2,
            peersSendingToUs=1,
            trackerStats=[tracker(5, 7)],
        )]}}
    if current == "one-peer":
        return {"result": "success", "arguments": {"torrents": [torrent(
            percentDone=0.5,
            rateDownload=2048,
            addedDate=now - 600,
            activityDate=now - 1,
            peersConnected=1,
            peersSendingToUs=1,
            trackerStats=[tracker(1, 2)],
        )]}}
    if current == "complete":
        return {"result": "success", "arguments": {"torrents": [torrent(
            status=6,
            percentDone=1.0,
            peersConnected=4,
            peersSendingToUs=0,
            trackerStats=[tracker(9, 2)],
        )]}}
    if current == "stopped":
        return {"result": "success", "arguments": {"torrents": [torrent(
            status=0,
            percentDone=0.5,
            peersConnected=0,
            trackerStats=[],
        )]}}
    if current == "idle":
        return {"result": "success", "arguments": {"torrents": [torrent(
            percentDone=0.5,
            rateDownload=0,
            addedDate=now - 900,
            activityDate=now - 800,
            peersConnected=2,
            peersSendingToUs=0,
            trackerStats=[tracker(2, 3)],
        )]}}
    if current == "young":
        return {"result": "success", "arguments": {"torrents": [torrent(
            status=3,
            percentDone=0.1,
            rateDownload=0,
            addedDate=now - 50,
            activityDate=now - 50,
            peersConnected=0,
            trackerStats=[tracker(0, 0)],
        )]}}
    if current == "never-active":
        return {"result": "success", "arguments": {"torrents": [torrent(
            percentDone=0.02,
            rateDownload=0,
            addedDate=now - 300,
            activityDate=0,
            peersConnected=0,
            trackerStats=[tracker(-1, -1, succeeded=False, announced=False,
                                   announce_ago=0, result="")],
        )]}}
    if current == "unknown-tracker":
        return {"result": "success", "arguments": {"torrents": [torrent(
            percentDone=0.01,
            addedDate=now - 500,
            activityDate=now - 400,
            peersConnected=0,
            trackerStats=[tracker(-1, -1, succeeded=False, announced=False,
                                   announce_ago=0, result="")],
        )]}}
    if current == "no-torrents":
        return {"result": "success", "arguments": {}}
    if current == "refused":
        return {"result": "invalid ids"}
    return {"result": "success", "arguments": {"torrents": [torrent()]}}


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
        self.reply(200, body_for(current))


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
ERR=""
RC=0

fail() {
  TOTAL=$((TOTAL + 1))
  printf 'FAIL - %s\n' "$1"
  printf '       rc=%s stdout:\n' "$RC"
  printf '%s\n' "$OUT" | sed 's/^/       | /'
  printf '       stderr:\n'
  printf '%s\n' "$ERR" | sed 's/^/       | /'
  FAILS=$((FAILS + 1))
}

pass() { TOTAL=$((TOTAL + 1)); printf 'ok - %s\n' "$1"; }

run() {  # run <mode> <event-json> [user pass] [extra env assignments...]
  local current="$1" event="$2" user="${3:-}" pass="${4:-}"
  shift 4 2>/dev/null || shift $#
  printf '%s\n' "$current" > "$STATE/mode"
  : > "$STATE/requests.jsonl"
  set +e
  OUT=$(EVENT_HUB_EVENT="$event" \
        TRANSMISSION_URL="$URL" \
        TORRENT_HEALTH_CURL_TIMEOUT=5 \
        TRANSMISSION_USER="$user" \
        TRANSMISSION_PASS="$pass" \
        env "$@" \
        bash "$SCRIPT" 2>"$STATE/stderr")
  RC=$?
  set -e
  ERR=$(cat "$STATE/stderr")
}

expect_rc() {  # expect_rc <expected> <description>
  if [ "$RC" -eq "$1" ]; then pass "$2"; else fail "$2 (expected rc=$1, got rc=$RC)"; fi
}

expect_json() {  # expect_json <jq-expression over the document> <description>
  if printf '%s' "$OUT" | jq -e "$1" >/dev/null 2>&1; then
    pass "$2"
  else
    fail "$2 (jq did not match '$1')"
  fi
}

expect_entry() {  # expect_entry <jq-expression over torrents[0]> <description>
  expect_json ".torrents[0] | ($1)" "$2"
}

expect_log() {  # expect_log <substring> <description>
  if printf '%s' "$ERR" | grep -Fq -- "$1"; then
    pass "$2"
  else
    fail "$2 (stderr lacks '$1')"
  fi
}

rpc_calls() {
  if [ -s "$STATE/requests.jsonl" ]; then wc -l < "$STATE/requests.jsonl" | tr -d ' '; else echo 0; fi
}

expect_calls() {  # expect_calls <expected> <description>
  local actual
  actual=$(rpc_calls)
  if [ "$actual" -eq "$1" ]; then pass "$2"; else fail "$2 (expected $1 RPC calls, got $actual)"; fi
}

expect_stdout_json() {  # one JSON object, nothing else
  if printf '%s' "$OUT" | jq -e 'type == "object"' >/dev/null 2>&1 \
     && [ "$(printf '%s\n' "$OUT" | grep -c '^')" -eq 1 ]; then
    pass "$1"
  else
    fail "$1 (stdout is not one JSON object)"
  fi
}

# ---------- 1. incomplete + 0 peers past the min age -> no_peers ----------
run no-peers "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "0 peers past the min age -> exit 0"
expect_stdout_json "stdout is exactly one JSON object (logs go to stderr)"
expect_json '.event == "torrent.health.batch" and .count == 1' "the envelope names the batch and its size"
expect_json '.checked_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")' "the envelope carries one check timestamp"
expect_json '.torrents | length == 1' "one entry for the one requested hash"
expect_entry ".info_hash == \"$HASH\"" "the entry echoes its hash"
expect_entry '.found == true and .name == "Show S01 1080p"' "found and name come from the client"
expect_entry '.status == 4 and .status_name == "downloading"' "status is translated to downloading"
expect_entry '.percent == 3.2' "percentDone becomes 3.2 % with one decimal"
expect_entry '.rate_download == 0 and .eta_seconds == null' "zero rate and eta -1 becomes null"
expect_entry '.peers_connected == 0 and .peers_sending == 0' "peer counters are read"
expect_entry '.age_seconds >= 600 and .age_seconds <= 620' "age comes from addedDate"
expect_entry '.idle_seconds >= 515 and .idle_seconds <= 535' "idle seconds come from activityDate"
expect_entry '.trackers | length == 1' "one tracker is reported"
expect_entry '.trackers[0].host == "tracker.example" and .trackers[0].announce == "success"' "tracker host and announce outcome"
expect_entry '.trackers[0].seeds == 3 and .trackers[0].leechers == 12' "tracker seeds/leechers are read"
expect_entry '.trackers[0].last_announce_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")' "last announce is ISO-8601 UTC"
expect_entry '.verdict == "no_peers"' "verdict is no_peers"
expect_entry '.reason | contains("0 peers connected") and contains("incomplete") and contains("tracker announced 3 seeds")' "reason states peers, incompleteness and the tracker's seeds"
expect_entry '.error == 0 and .error_string == ""' "client error fields default to 0/empty"
expect_calls 1 "the probe sends exactly one RPC"
FIRST=$(head -1 "$STATE/requests.jsonl")
if [ "$(printf '%s' "$FIRST" | jq -r '.method')" = "torrent-get" ] \
   && [ "$(printf '%s' "$FIRST" | jq -r '.arguments.ids[0]')" = "$HASH" ]; then
  pass "the one RPC is torrent-get with the normalised hash"
else
  fail "wrong RPC: $FIRST"
fi
FIELDS=$(printf '%s' "$FIRST" | jq -c '.arguments.fields')
for field in id name hashString status percentDone rateDownload rateUpload eta addedDate activityDate peersConnected peersSendingToUs peersGettingFromUs trackers trackerStats error errorString downloadDir labels; do
  if printf '%s' "$FIELDS" | grep -Fq "\"$field\""; then
    pass "torrent-get asks for $field"
  else
    fail "torrent-get does not ask for $field (fields=$FIELDS)"
  fi
done
if printf '%s' "$FIRST" | grep -Fq 'recently-active'; then
  fail "the probe must never use recently-active"
else
  pass "the probe never uses recently-active"
fi
expect_log "handshake: got session id on 409" "the 409 session-id handshake is done"

# ---------- 1b. two hashes, one container, one RPC, one entry each in order ----------
run pair "{\"info_hashes\":[\"$HASH\",\"$OTHER\"]}"
expect_rc 0 "two hashes -> exit 0"
expect_calls 1 "two hashes cost ONE RPC, not two"
IDS=$(head -1 "$STATE/requests.jsonl" | jq -c '.arguments.ids')
if [ "$IDS" = "[\"$HASH\",\"$OTHER\"]" ]; then
  pass "torrent-get asks for both ids in the requested order"
else
  fail "torrent-get asked for $IDS"
fi
expect_json '.count == 2 and (.torrents | length) == 2' "two entries for two hashes"
expect_entry '.info_hash == '"\"$HASH\""' and .verdict == "healthy"' "the first entry is judged on its own torrent"
expect_json ".torrents[1] | (.info_hash == \"$OTHER\") and (.verdict == \"no_peers\") and (.peers_connected == 0)" "the second entry is judged separately"

# ---------- 1c. upper-case hashString from the client matches the lower-case request ----------
run upper "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "upper-case hashString -> exit 0"
expect_entry '.found == true and .verdict == "no_peers"' "the client's UPPER hashString matches the lower-case request"
expect_json '.count == 1' "matching by hash keeps one entry"

# ---------- 1d. duplicates and upper-case input collapse to one id ----------
run no-peers "{\"info_hashes\":[\"$UPPER\",\"$HASH\"]}"
expect_rc 0 "upper-case + duplicate input -> exit 0"
IDS=$(head -1 "$STATE/requests.jsonl" | jq -c '.arguments.ids')
if [ "$IDS" = "[\"$HASH\"]" ]; then
  pass "duplicates collapse to one lower-case id"
else
  fail "duplicates were not collapsed: $IDS"
fi
expect_json '.count == 1' "one entry for the collapsed hash"

# ---------- 1e. a hash the client does not have -> missing in its slot ----------
run pair "{\"info_hashes\":[\"$HASH\",\"$THIRD\"]}"
expect_rc 0 "one absent hash -> exit 0"
expect_json '.count == 2' "the absent hash still gets an entry"
expect_json ".torrents[1] | (.info_hash == \"$THIRD\") and (.found == false) and (.verdict == \"missing\")" "the absent hash is missing in its own slot"
expect_entry '.found == true and .verdict == "healthy"' "the present hash is still judged"

# ---------- 2. peers + rate -> healthy ----------
run healthy "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "2 peers + rate -> exit 0"
expect_entry '.verdict == "healthy" and .status_name == "downloading"' "verdict is healthy"
expect_entry '.percent == 43.8 and .peers_connected == 2 and .peers_sending == 1' "percent and peers are reported"
expect_entry '.eta_seconds == 42' "a positive eta is passed through"
expect_entry '.reason | contains("2 peers connected") and contains("downloading at 1 MiB/s")' "reason states peers and human rate"
expect_calls 1 "healthy also does a single RPC"

# ---------- 2b. one peer is singular in the sentence ----------
run one-peer "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "one peer -> exit 0"
expect_entry '.verdict == "healthy" and .peers_connected == 1' "single-peer verdict is healthy"
expect_entry '.reason | startswith("1 peer connected, downloading at 2 KiB/s")' "one peer is not spelled '1 peers'"

# ---------- 3. percent >= 100 -> complete (before stopped) ----------
run complete "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "complete -> exit 0"
expect_entry '.verdict == "complete" and .percent == 100 and .status_name == "seeding"' "100 % wins over the stopped rule"
expect_entry '.reason | contains("complete")' "reason says the download is complete"

# ---------- 4. stopped is not the probe's business ----------
run stopped "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "stopped -> exit 0"
expect_entry '.verdict == "stopped" and .status_name == "stopped"' "verdict is stopped"
expect_entry '.reason | contains("not downloading")' "reason says it is not downloading"

# ---------- 5. peers but no bytes for longer than the idle threshold -> idle ----------
run idle "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "idle -> exit 0"
expect_entry '.verdict == "idle" and .peers_connected == 2 and .rate_download == 0' "verdict is idle"
expect_entry '.idle_seconds >= 800 and .age_seconds >= 900' "idle and age are both reported"
expect_entry '.reason | contains("no data for") and contains("2 peers connected")' "reason states peers and idle time"

# ---------- 6. 0 peers but younger than the min age -> healthy (no verdict yet) ----------
run young "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "young torrent -> exit 0"
expect_entry '.verdict == "healthy" and .peers_connected == 0 and .age_seconds < 120' "min age keeps a fresh torrent out of no_peers"
expect_entry '.reason | contains("waiting for data")' "a healthy torrent without throughput says it is waiting for data"

# ---------- 6b. activityDate 0 = never active -> idle since added ----------
run never-active "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "never-active torrent -> exit 0"
expect_entry '.verdict == "no_peers" and .age_seconds >= 300 and .idle_seconds == .age_seconds' "activityDate 0 falls back to addedDate"
expect_entry '.reason | contains("idle 3")' "reason shows the real idle time, not half a century"

# ---------- 7. tracker never answered keeps seeds/leechers -1 ----------
run unknown-tracker "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 0 "unknown tracker -> exit 0"
expect_entry '.verdict == "no_peers"' "verdict is still no_peers"
expect_entry '.trackers[0].seeds == -1 and .trackers[0].leechers == -1' "-1 is kept as unknown, never clamped to 0"
expect_entry '.trackers[0].announce == "pending" and .trackers[0].last_announce_at == null' "never-announced tracker is pending with no timestamp"
expect_entry '.reason | contains("trackers never answered")' "reason says the tracker never answered"

# ---------- 8. unknown hash -> missing with every field at its default ----------
run absent "{\"info_hashes\":[\"$THIRD\"]}"
expect_rc 0 "missing hash -> exit 0 (the verdict speaks about the torrent)"
expect_json '.count == 1' "a missing torrent is still one entry"
expect_entry '.verdict == "missing" and .found == false and .status_name == "missing"' "verdict is missing"
expect_entry '.name == "" and .status == 0 and .percent == 0 and .rate_download == 0' "missing carries default scalars"
expect_entry '.peers_connected == 0 and .peers_sending == 0 and .trackers == []' "missing carries default peers and trackers"
expect_entry '.age_seconds == 0 and .idle_seconds == 0 and .eta_seconds == null' "missing carries default age/idle/eta"
expect_entry '.error == 0 and .error_string == ""' "missing carries default error fields"
expect_entry '.reason | contains("not found")' "reason says the hash is not in the client"
expect_calls 1 "missing still does a single RPC"

# ---------- 9. thresholds are configurable ----------
run young "{\"info_hashes\":[\"$HASH\"]}" "" "" TORRENT_HEALTH_MIN_AGE=10
expect_rc 0 "lower min age -> exit 0"
expect_entry '.verdict == "no_peers"' "TORRENT_HEALTH_MIN_AGE=10 turns a 50 s torrent into no_peers"

run idle "{\"info_hashes\":[\"$HASH\"]}" "" "" TORRENT_HEALTH_IDLE_SECONDS=1000
expect_rc 0 "higher idle threshold -> exit 0"
expect_entry '.verdict == "healthy"' "TORRENT_HEALTH_IDLE_SECONDS=1000 keeps an 800 s stall healthy"

# ---------- 10. RPC failures are retryable, never a verdict ----------
run http-500 "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 1 "HTTP 500 -> exit 1"
expect_log "rpc failed: HTTP 500" "log says HTTP 500"
if [ -z "$OUT" ]; then pass "an RPC failure prints no JSON on stdout"; else fail "an RPC failure printed '$OUT'"; fi

run refused "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 1 "refused torrent-get -> exit 1"
expect_log "torrent-get answered result=invalid ids" "log carries the refusal"
if [ -z "$OUT" ]; then pass "a refused RPC prints no JSON on stdout"; else fail "a refused RPC printed '$OUT'"; fi

run no-torrents "{\"info_hashes\":[\"$HASH\"]}"
expect_rc 1 "response without arguments.torrents -> exit 1"
expect_log "no arguments.torrents array" "log says the response is unreadable"

# ---------- 11. invalid input -> exit 2, no RPC at all ----------
run no-peers ""
expect_rc 2 "empty EVENT_HUB_EVENT -> exit 2"
expect_log "invalid event: EVENT_HUB_EVENT is empty" "log says the event is empty"
expect_calls 0 "no RPC for an empty event"

run no-peers 'not json'
expect_rc 2 "broken JSON -> exit 2"
expect_log "not valid JSON" "log says the JSON is broken"
expect_calls 0 "no RPC for broken JSON"

run no-peers '{}'
expect_rc 2 "event without info_hashes -> exit 2"
expect_log "no info_hashes array" "log says there is no hash array"
expect_calls 0 "no RPC without a hash array"

run no-peers '{"info_hash":"0123456789abcdef0123456789abcdef01234567"}'
expect_rc 2 "single info_hash (the old contract) -> exit 2"
expect_calls 0 "the old single-hash event is refused, not half-read"

run no-peers '{"info_hashes":null}'
expect_rc 2 "null info_hashes -> exit 2"
expect_calls 0 "no RPC for a null hash array"

run no-peers '{"info_hashes":"abc123"}'
expect_rc 2 "info_hashes that is not an array -> exit 2"
expect_log "is not an array" "log says info_hashes is not an array"
expect_calls 0 "no RPC for a non-array info_hashes"

run no-peers '{"info_hashes":[]}'
expect_rc 2 "empty info_hashes -> exit 2"
expect_log "info_hashes is empty" "log says the hash array is empty"
expect_calls 0 "no RPC for an empty array"

run no-peers '{"info_hashes":["abc123"]}'
expect_rc 2 "malformed hash -> exit 2"
expect_log "unusable info_hash" "log names the unusable hash"
expect_calls 0 "no RPC for a malformed hash"

run no-peers "{\"info_hashes\":[\"$HASH\",42]}"
expect_rc 2 "non-string item in info_hashes -> exit 2"
expect_calls 0 "no RPC when one item is not a hash"

run pair "{\"info_hashes\":[\"$HASH\",\"$OTHER\"]}" "" "" TORRENT_HEALTH_MAX_HASHES=1
expect_rc 2 "above TORRENT_HEALTH_MAX_HASHES -> exit 2"
expect_log "exceed TORRENT_HEALTH_MAX_HASHES=1" "log says the batch is over the cap"
expect_calls 0 "no RPC above the cap"

# ---------- 12. upper-case hash is normalised before the RPC ----------
run no-peers "{\"info_hashes\":[\"$UPPER\"]}"
expect_rc 0 "upper-case hash -> exit 0"
GET_IDS=$(head -1 "$STATE/requests.jsonl" | jq -r '.arguments.ids[0]')
if [ "$GET_IDS" = "$HASH" ]; then
  pass "torrent-get asks for the lower-case hash"
else
  fail "torrent-get asked for '$GET_IDS' (expected '$HASH')"
fi

# ---------- 13. credentials go out as Basic auth ----------
run no-peers "{\"info_hashes\":[\"$HASH\"]}" "user" "pass"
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
