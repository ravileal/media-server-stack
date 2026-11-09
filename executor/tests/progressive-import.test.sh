#!/bin/bash
# ============================================================
# progressive-import.test.sh — end-to-end tests of the tick pass, no docker.
#
# Starts ONE python3 fake server (loopback, ephemeral port) that answers three
# origins in the same process:
#   /transmission/rpc   RPC (409 handshake + X-Transmission-Session-Id, torrent-get)
#   /api/v3/...         Sonarr v3 (queue, manualimport, command, episode, episodefile)
#   /events, /activities  hub sink — kept answering on purpose, because the
#                       script must NOT call it anymore: zero POSTs there is the
#                       proof of the declarative contract
# and runs the real script against it, one state dir per case.
#
# Contract under test: stdout is ONE JSON array (empty = nothing published),
# one item per imported episode with the media.imported shape; every human log
# is on stderr; the script makes ZERO HTTP control calls to the hub.
#
# Cases:
#   one-file-ready      pack of 2 eps, E01 100 % and E02 half: ONE command with
#                       ONE file, ONE item in the stdout array, no hub call
#   already-in-library  episode already has episodeFileId > 0: empty ManualImport,
#                       no command, empty stdout
#   no-pack             queue with only a single-episode torrent: idle pass,
#                       empty stdout, exit 0
#   sonarr-error        /api/v3/queue answers 500: exit 3, empty stdout, zero
#                       hub calls
#   two-series          two packs of different series: two ManualImports, each
#                       with its own pack seriesId, four items in stdout
#   deadline            IMPORT_PASS_DEADLINE=0 with two packs: one ManualImport
#   event-shape         every stdout item carries source/event/title/series_id/
#                       tvdb_id/path/season/episodes/download_id
#   no-event-env        run with no EVENT_HUB_EVENT at all: exit 0 and the pass
#                       happens (the old exit 2 is gone)
#   file-wait           episodeFileId only appears on the second poll: the joint
#                       wait keeps polling and buffers both events
#   series-filter       event with series_id narrows the queue query
#   leftover            a payload episode that never gets a file is logged, the
#                       rest still lands in the array
#
# Prints ok/FAIL per case and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/progressive-import.sh"
H1=1111111111111111111111111111111111111111
H2=2222222222222222222222222222222222222222
H3=3333333333333333333333333333333333333333

STATE=$(mktemp -d "${TMPDIR:-/tmp}/progressive-import-test.XXXXXX")
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

printf 'one-file-ready\n' > "$STATE/scenario"
printf 'boot\n' > "$STATE/run"
: > "$STATE/requests.jsonl"

# ---------- fake Transmission + Sonarr + hub ----------
python3 - "$STATE" > "$STATE/port" 2> "$STATE/server.log" <<'PY' &
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

STATE = sys.argv[1]
SESSION = "test-session-progressive"

H1 = "1" * 40
H2 = "2" * 40
H3 = "3" * 40

IO_LOCK = threading.Lock()
STATE_LOCK = threading.Lock()
CURRENT = {"nonce": None, "data": None}


def read_state_file(name, default=""):
    try:
        with open(os.path.join(STATE, name)) as fh:
            return fh.read().strip()
    except OSError:
        return default


def ep(eid, season, number, fid=0):
    return {"id": eid, "seasonNumber": season, "episodeNumber": number,
            "episodeFileId": fid}


def rec(download, sid, title, tvdb):
    return {"downloadId": download, "seriesId": sid,
            "series": {"id": sid, "title": title, "tvdbId": tvdb},
            "episode": {"id": 0}}


def cand(path, sid, title, tvdb, eid, download):
    return {"path": path,
            "series": {"id": sid, "title": title, "tvdbId": tvdb},
            "episodes": [{"id": eid}],
            "quality": {"quality": {"id": 1, "name": "HDTV-1080p"}},
            "languages": [{"id": 1, "name": "English"}],
            "releaseGroup": "GRP",
            "rejections": [],
            "downloadId": download}


def torrent(files, done):
    return {"id": 7, "hashString": "", "name": "pack",
            "files": [{"name": name, "length": 1000} for name in files],
            "fileStats": [{"bytesCompleted": value} for value in done]}


def scenario(name):
    if name == "already-in-library":
        return {
            "queue_status": 200,
            "records": [rec(H1, 11, "Show A", 111), rec(H1, 11, "Show A", 111)],
            "torrents": {H1: torrent(["Show.S01E01.mkv"], [1000])},
            "candidates": {H1: [cand("/downloads/Show.S01E01.mkv", 11, "Show A", 111, 101, H1)]},
            "episodes": {11: [ep(101, 1, 1, 7001)]},
        }
    if name == "no-pack":
        return {
            "queue_status": 200,
            "records": [rec(H3, 13, "Show D", 133)],
            "torrents": {H3: torrent(["Show.S01E04.mkv"], [1000])},
            "candidates": {H3: [cand("/downloads/Show.S01E04.mkv", 13, "Show D", 133, 104, H3)]},
            "episodes": {13: [ep(104, 1, 4, 0)]},
        }
    if name == "sonarr-error":
        return {"queue_status": 500, "records": [], "torrents": {},
                "candidates": {}, "episodes": {}}
    if name in ("two-series", "deadline"):
        return {
            "queue_status": 200,
            "records": [rec(H1, 21, "Show B", 211), rec(H1, 21, "Show B", 211),
                        rec(H2, 22, "Show C", 222), rec(H2, 22, "Show C", 222)],
            "torrents": {
                H1: torrent(["Show.B.S01E01.mkv", "Show.B.S01E02.mkv"], [1000, 1000]),
                H2: torrent(["Show.C.S01E01.mkv", "Show.C.S01E02.mkv"], [1000, 1000]),
            },
            "candidates": {
                H1: [cand("/downloads/Show.B.S01E01.mkv", 21, "Show B", 211, 201, H1),
                     cand("/downloads/Show.B.S01E02.mkv", 21, "Show B", 211, 202, H1)],
                H2: [cand("/downloads/Show.C.S01E01.mkv", 22, "Show C", 222, 301, H2),
                     cand("/downloads/Show.C.S01E02.mkv", 22, "Show C", 222, 302, H2)],
            },
            "episodes": {21: [ep(201, 1, 1), ep(202, 1, 2)],
                         22: [ep(301, 1, 1), ep(302, 1, 2)]},
        }
    if name == "late-file":
        return {
            "queue_status": 200,
            "records": [rec(H1, 11, "Show A", 111), rec(H1, 11, "Show A", 111)],
            "torrents": {H1: torrent(["Show.S01E01.mkv", "Show.S01E02.mkv"], [1000, 1000])},
            "candidates": {H1: [cand("/downloads/Show.S01E01.mkv", 11, "Show A", 111, 101, H1),
                                cand("/downloads/Show.S01E02.mkv", 11, "Show A", 111, 102, H1)]},
            "episodes": {11: [ep(101, 1, 1), ep(102, 1, 2)]},
            "late": {"sid": 11, "ids": [101, 102], "after": 2},
        }
    if name == "leftover":
        data = scenario("one-file-ready")
        data["torrents"] = {H1: torrent(["Show.S01E01.mkv", "Show.S01E02.mkv"], [1000, 1000])}
        data["assign_only"] = [101]
        return data
    return {
        "queue_status": 200,
        "records": [rec(H1, 11, "Show A", 111), rec(H1, 11, "Show A", 111)],
        "torrents": {H1: torrent(["Show.S01E01.mkv", "Show.S01E02.mkv"], [1000, 500])},
        "candidates": {H1: [cand("/downloads/Show.S01E01.mkv", 11, "Show A", 111, 101, H1),
                            cand("/downloads/Show.S01E02.mkv", 11, "Show A", 111, 102, H1)]},
        "episodes": {11: [ep(101, 1, 1), ep(102, 1, 2)]},
    }


def snapshot():
    nonce = read_state_file("run")
    with STATE_LOCK:
        if CURRENT["data"] is None or CURRENT["nonce"] != nonce:
            data = scenario(read_state_file("scenario", "one-file-ready"))
            CURRENT["data"] = {
                "s": data,
                "episodes": {sid: [dict(e) for e in eps]
                             for sid, eps in data.get("episodes", {}).items()},
                "files": {},
                "polls": {},
            }
            CURRENT["nonce"] = nonce
        return CURRENT["data"]


def title_for(cur, sid):
    for row in cur["s"].get("records", []):
        if row.get("seriesId") == sid:
            return row["series"].get("title") or ""
    return ""


def assign_file(cur, sid, eid):
    title = title_for(cur, sid)
    for entry in cur["episodes"].get(sid, []):
        if entry["id"] == int(eid):
            fid = 500 + int(eid)
            season = entry.get("seasonNumber", 0)
            number = entry.get("episodeNumber", 0)
            slug = f"{title.replace(' ', '.')}.S{season:02d}E{number:02d}.mkv"
            entry["episodeFileId"] = fid
            cur["files"][fid] = f"/animes/{title}/Season {season}/{slug}"
            return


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
        if body:
            self.wfile.write(body)

    def record(self, kind, method, path, query, body):
        with IO_LOCK:
            with open(os.path.join(STATE, "requests.jsonl"), "a") as fh:
                fh.write(json.dumps({"kind": kind, "method": method, "path": path,
                                     "query": query, "body": body}) + "\n")

    def apply_late(self, cur, sid):
        late = cur["s"].get("late")
        if not late or late.get("sid") != sid:
            return
        with STATE_LOCK:
            cur["polls"][sid] = cur["polls"].get(sid, 0) + 1
            if cur["polls"][sid] >= late.get("after", 1):
                for eid in late.get("ids", []):
                    assign_file(cur, sid, eid)

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query)
        self.record("sonarr", "GET", path, parsed.query, None)
        cur = snapshot()

        if path == "/api/v3/queue":
            status = cur["s"].get("queue_status", 200)
            if status != 200:
                self.reply(status, {"message": "boom", "error": "server error"})
                return
            records = cur["s"].get("records", [])
            sid = (query.get("seriesId") or [None])[0]
            if sid is not None:
                records = [r for r in records if str(r.get("seriesId")) == str(sid)]
            self.reply(200, {"page": 1, "pageSize": 250,
                             "totalRecords": len(records), "records": records})
            return

        if path == "/api/v3/manualimport":
            download = (query.get("downloadId") or [""])[0]
            self.reply(200, cur["s"].get("candidates", {}).get(download, []))
            return

        if path == "/api/v3/episode":
            sid = int((query.get("seriesId") or ["0"])[0])
            self.apply_late(cur, sid)
            self.reply(200, [dict(e) for e in cur["episodes"].get(sid, [])])
            return

        if path.startswith("/api/v3/episodefile/"):
            try:
                fid = int(path.rsplit("/", 1)[-1])
            except ValueError:
                self.reply(404, {"message": "not found"})
                return
            if fid in cur["files"]:
                self.reply(200, {"id": fid, "path": cur["files"][fid]})
            else:
                self.reply(404, {"message": "not found"})
            return

        self.reply(404, {"message": "not found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/transmission/rpc":
            if self.headers.get("X-Transmission-Session-Id") != SESSION:
                self.reply(409, None, {"X-Transmission-Session-Id": SESSION})
                return
            try:
                request = json.loads(raw or b"{}")
            except ValueError:
                self.reply(400, {"result": "bad json"})
                return
            cur = snapshot()
            self.record("transmission", "POST", path, parsed.query, request)
            ids = (request.get("arguments") or {}).get("ids") or []
            body = {"result": "success", "arguments": {"torrents": []}}
            if ids:
                entry = cur["s"].get("torrents", {}).get(ids[0])
                if entry:
                    payload = dict(entry)
                    payload["hashString"] = ids[0]
                    body["arguments"]["torrents"] = [payload]
            self.reply(200, body)
            return

        if path == "/api/v3/command":
            try:
                request = json.loads(raw or b"{}")
            except ValueError:
                self.reply(400, {"message": "bad json"})
                return
            cur = snapshot()
            self.record("sonarr", "POST", path, parsed.query, request)
            with STATE_LOCK:
                if not cur["s"].get("late"):
                    allowed = cur["s"].get("assign_only")
                    for item in request.get("files", []) or []:
                        sid = item.get("seriesId")
                        if sid is None:
                            continue
                        for eid in item.get("episodeIds", []) or []:
                            if allowed is None or int(eid) in allowed:
                                assign_file(cur, sid, eid)
            self.reply(201, {"id": 1, "name": "ManualImport"})
            return

        if path.startswith("/events/"):
            try:
                body = json.loads(raw or b"{}")
            except ValueError:
                body = {"raw": raw.decode("utf-8", "replace")}
            self.record("hub", "POST", path, parsed.query, body)
            self.reply(200, {"ok": True})
            return

        if path.startswith("/activities/"):
            try:
                body = json.loads(raw or b"{}") if raw else None
            except ValueError:
                body = {"raw": raw.decode("utf-8", "replace")}
            self.record("hub", "POST", path, parsed.query, body)
            self.reply(200, {"status": "paused", "slug": path.split("/")[-2]})
            return

        self.reply(404, {"message": "not found"})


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
  echo "FAIL - fake server did not start:"
  cat "$STATE/server.log" >&2
  exit 1
fi
BASE="http://127.0.0.1:$(tr -d '[:space:]' < "$STATE/port")"

FAILS=0
TOTAL=0
RC=0
OUT=""
ERR=""
RUN_SEQ=0

pass() { TOTAL=$((TOTAL + 1)); printf 'ok - %s\n' "$1"; }

fail() {
  TOTAL=$((TOTAL + 1))
  FAILS=$((FAILS + 1))
  printf 'FAIL - %s\n' "$1"
  printf '       rc=%s stdout:\n' "$RC"
  printf '%s\n' "$OUT" | sed 's/^/       | /'
  printf '       stderr:\n'
  printf '%s\n' "$ERR" | sed 's/^/       | /'
}

run() {  # run <scenario> [VAR=value ...]   (EVENT_HUB_EVENT only when passed)
  local scenario="$1"
  shift
  RUN_SEQ=$((RUN_SEQ + 1))
  printf '%s\n' "$scenario" > "$STATE/scenario"
  printf 'run-%s\n' "$RUN_SEQ" > "$STATE/run"
  : > "$STATE/requests.jsonl"
  set +e
  OUT=$(env -u EVENT_HUB_EVENT \
        SONARR_URL="$BASE" SONARR_API_KEY=test-key \
        TRANSMISSION_URL="$BASE/transmission/rpc" \
        IMPORT_FILE_WAIT=0 "$@" bash "$SCRIPT" 2>"$STATE/stderr" </dev/null)
  RC=$?
  set -e
  ERR=$(cat "$STATE/stderr")
}

reqs() { if [ -s "$STATE/requests.jsonl" ]; then cat "$STATE/requests.jsonl"; fi; }

expect_rc() { if [ "$RC" -eq "$1" ]; then pass "$2"; else fail "$2 (expected rc=$1, got rc=$RC)"; fi; }

expect_log() {  # every human line is on stderr; stdout is only the JSON array
  if printf '%s\n' "$ERR" | grep -Fq -- "$1"; then
    pass "$2"
  else
    fail "$2 (stderr lacks '$1')"
  fi
}

expect_stdout_array() {  # the whole stdout is ONE JSON array and nothing else
  if printf '%s' "$OUT" | jq -e 'type == "array"' >/dev/null 2>&1; then
    pass "$1"
  else
    fail "$1 (stdout is not a single JSON array)"
  fi
}

out_jq() {  # out_jq <filter over the stdout array> <description>
  if printf '%s' "$OUT" | jq -e "$1" >/dev/null 2>&1; then
    pass "$2"
  else
    fail "$2 (stdout jq did not match '$1')"
  fi
}

out_len() {  # number of items in stdout; empty stdout means zero items
  if [ -n "$OUT" ]; then
    printf '%s' "$OUT" | jq 'if type == "array" then length else -1 end' 2>/dev/null || echo -1
  else
    echo 0
  fi
}

expect_empty_stdout() {  # empty stdout is valid: nothing is published
  if [ -z "$OUT" ]; then
    pass "$1"
  else
    fail "$1 (stdout was not empty)"
  fi
}

expect_hub_silent() {  # zero POSTs to /activities and /events in this run
  local activities events
  activities=$(count_posts /activities/)
  events=$(count_posts /events/)
  if [ "$activities" -eq 0 ] && [ "$events" -eq 0 ]; then
    pass "$1: zero HTTP calls to the hub"
  else
    fail "$1: expected 0 hub POSTs, got activities=$activities events=$events"
  fi
}

expect_jq() {  # expect_jq <filter over the slurped request array> <description>
  if reqs | jq -es "$1" >/dev/null 2>&1; then
    pass "$2"
  else
    fail "$2 (jq did not match '$1')"
  fi
}

count_posts() {  # count_posts <path prefix>
  reqs | jq -s --arg p "$1" \
    '[.[] | select(.method == "POST" and (.path | startswith($p)))] | length'
}

count_gets() {  # count_gets <path>
  reqs | jq -s --arg p "$1" \
    '[.[] | select(.method == "GET" and .path == $p)] | length'
}

expect_count() {  # expect_count <actual> <expected> <description>
  if [ "$1" -eq "$2" ]; then pass "$3"; else fail "$3 (expected $2, got $1)"; fi
}

# ---------- 1. one-file-ready ----------
run one-file-ready EVENT_HUB_EVENT='{"reason":"schedule"}'
expect_rc 0 "one-file-ready: exit 0"
expect_count "$(count_posts /api/v3/command)" 1 "one-file-ready: exactly one ManualImport command"
expect_hub_silent "one-file-ready"
expect_jq 'any(.[]; .path == "/api/v3/command" and (.body.files | length) == 1)' \
  "one-file-ready: the command carries one file (E02 was half done)"
expect_jq 'any(.[]; .path == "/api/v3/command" and .body.files[0].episodeIds == [101])' \
  "one-file-ready: the command imports only E01"
expect_jq 'any(.[]; .path == "/api/v3/command" and (.body.files[0].path | endswith("Show.S01E01.mkv")))' \
  "one-file-ready: the file is the 100 % one"
expect_stdout_array "one-file-ready: stdout is one JSON array"
expect_count "$(out_len)" 1 "one-file-ready: one item for the imported episode"
out_jq '.[0] | .series_id == 11 and .season == 1 and .episodes == 1' \
  "one-file-ready: the item carries series_id/season/episodes"
expect_log "sent import for 1 file(s)/1 episode(s): Show.S01E01.mkv" \
  "one-file-ready: the log says how many files/episodes were sent"
expect_log "series=Show A | Download emitted: Show.A.S01E01.mkv" \
  "one-file-ready: the log names the emitted event"

# ---------- 2. already-in-library ----------
run already-in-library EVENT_HUB_EVENT='{"reason":"schedule"}'
expect_rc 0 "already-in-library: exit 0"
expect_count "$(count_posts /api/v3/command)" 0 "already-in-library: no ManualImport when the file is in the library"
expect_hub_silent "already-in-library"
expect_count "$(out_len)" 0 "already-in-library: no event for an existing file"
expect_empty_stdout "already-in-library: stdout stays empty"
expect_jq 'any(.[]; .path == "/api/v3/manualimport")' \
  "already-in-library: the pass still asks Sonarr for candidates"

# ---------- 3. no-pack ----------
run no-pack EVENT_HUB_EVENT='{"reason":"schedule"}'
expect_rc 0 "no-pack: a single-episode torrent is not a pack -> exit 0"
expect_hub_silent "no-pack"
expect_count "$(count_posts /api/v3/manualimport)" 0 "no-pack: no ManualImport without a pack"
expect_count "$(out_len)" 0 "no-pack: no events on stdout"
expect_empty_stdout "no-pack: the idle pass prints nothing"
expect_log "no pack in flight — idle pass" \
  "no-pack: the log calls it an idle pass"

# ---------- 4. sonarr-error: an API failure never publishes ----------
run sonarr-error EVENT_HUB_EVENT='{"reason":"schedule"}'
expect_rc 3 "sonarr-error: a broken queue exits 3"
expect_hub_silent "sonarr-error"
expect_count "$(count_posts /api/v3/manualimport)" 0 "sonarr-error: no import attempt on a broken queue"
expect_empty_stdout "sonarr-error: stdout stays empty"
expect_log "sonarr queue unavailable: 500" "sonarr-error: the log carries the HTTP status"

# ---------- 5. two-series: each pack keeps its own series id ----------
run two-series EVENT_HUB_EVENT='{"reason":"schedule"}'
expect_rc 0 "two-series: exit 0"
expect_count "$(count_posts /api/v3/command)" 2 "two-series: one command per pack"
expect_hub_silent "two-series"
expect_jq '([.[] | select(.path == "/api/v3/command") | .body.files[].seriesId] | unique) == [21, 22]' \
  "two-series: each command uses its own pack seriesId"
expect_jq '[.[] | select(.path == "/api/v3/manualimport") | .query] | length == 2' \
  "two-series: two candidate lookups"
expect_jq '[.[] | select(.path == "/api/v3/manualimport") | (.query | capture("downloadId=(?<h>[0-9a-f]{40})").h)] | sort == ["'"$H1"'", "'"$H2"'"]' \
  "two-series: each lookup uses its own downloadId"
expect_stdout_array "two-series: stdout is one JSON array"
expect_count "$(out_len)" 4 "two-series: four items (two episodes per pack)"

# ---------- 6. deadline: the pass spends its budget and stops ----------
run deadline EVENT_HUB_EVENT='{"reason":"schedule"}' IMPORT_PASS_DEADLINE=0
expect_rc 0 "deadline: exit 0"
expect_count "$(count_posts /api/v3/command)" 1 "deadline: only one pack is imported"
expect_hub_silent "deadline"
expect_stdout_array "deadline: stdout is one JSON array"
expect_count "$(out_len)" 2 "deadline: the first pack's two episodes land in the array"
expect_log "pass deadline (0s) reached — next tick continues" \
  "deadline: the log says the next tick continues"

# ---------- 7. event-shape ----------
run one-file-ready EVENT_HUB_EVENT='{"reason":"schedule"}'
EXPECTED_KEYS='["download_id","episodes","event","path","season","series_id","source","title","tvdb_id"]'
expect_stdout_array "event-shape: stdout is one JSON array"
expect_count "$(out_len)" 1 "event-shape: one item for the imported episode"
out_jq "(.[0] | keys) == $EXPECTED_KEYS" \
  "event-shape: the item has exactly the contract keys"
out_jq '.[0] | .source == "progressive-import" and .event == "Download"' \
  "event-shape: source and event are right"
out_jq '.[0] | .title == "Show A" and .tvdb_id == 111' \
  "event-shape: title and tvdb_id come from the pack's series"
out_jq '.[0] | .download_id == "'"$H1"'"' \
  "event-shape: download_id is the pack hash"
out_jq '.[0] | (.path | type) == "string" and (.path | length) > 0' \
  "event-shape: path is the library path"

# ---------- 8. no-event-env: the tick has no event ----------
run one-file-ready
expect_rc 0 "no-event-env: running without EVENT_HUB_EVENT exits 0"
expect_count "$(count_gets /api/v3/queue)" 1 "no-event-env: the global pass still reads the queue"
expect_count "$(count_posts /api/v3/command)" 1 "no-event-env: the pass still imports"
expect_hub_silent "no-event-env"
expect_count "$(out_len)" 1 "no-event-env: the event still lands on stdout"

# ---------- 9. file-wait: the joint wait keeps polling ----------
run late-file EVENT_HUB_EVENT='{"reason":"schedule"}' IMPORT_FILE_WAIT=6
expect_rc 0 "file-wait: exit 0"
expect_hub_silent "file-wait"
expect_stdout_array "file-wait: stdout is one JSON array"
expect_count "$(out_len)" 2 "file-wait: both events buffered once the files appear"
if [ "$(count_gets /api/v3/episode)" -ge 2 ]; then
  pass "file-wait: the episode list was polled more than once"
else
  fail "file-wait: expected at least 2 episode polls, got $(count_gets /api/v3/episode)"
fi

# ---------- 10. series-filter: an event narrows the queue ----------
run one-file-ready EVENT_HUB_EVENT='{"series_id":11}'
expect_rc 0 "series-filter: exit 0"
expect_hub_silent "series-filter"
expect_jq 'any(.[]; .path == "/api/v3/queue" and (.query | contains("seriesId=11")))' \
  "series-filter: the queue query carries the event series_id"
expect_count "$(out_len)" 1 "series-filter: the filtered pass still emits the event"

# ---------- 11. leftover: a payload episode that never gets a file ----------
run leftover EVENT_HUB_EVENT='{"reason":"schedule"}'
expect_rc 0 "leftover: exit 0 even with a missing file"
expect_hub_silent "leftover"
expect_stdout_array "leftover: stdout is one JSON array"
expect_count "$(out_len)" 1 "leftover: only the episode with a file lands in the array"
expect_log "ep 102 still has no file after 0s — event not emitted" \
  "leftover: the episode without a file is reported"

if [ "$FAILS" -ne 0 ]; then
  printf '%d/%d casos ok\n' "$((TOTAL - FAILS))" "$TOTAL"
  exit 1
fi
printf '%d/%d casos ok\n' "$TOTAL" "$TOTAL"
