#!/bin/bash
# ============================================================
# pipeline-capture.test.sh — contract of scripts/pipeline-capture.sh, no docker.
#
# Starts ONE python3 fake registry (loopback, ephemeral port) from
# fake-registry/server.py and runs the real script against it. The curl
# stand-in records every argv line before calling the real curl, so the test
# can prove the token never reaches the command line.
#
# Contract under test:
#   stdout  exactly ONE JSON object
#           {"run_id","pipeline","stage","image","registry","digest","status"}
#   stderr  human logs only
#   exit    0 found, 64 invalid env (no image / no run id / local tag), 1
#           auth or registry failure
#
# Cases:
#   success            digest parsed, run_id from EVENT_HUB_EVENT_ID, registry
#                      and image echoed back, DEFAULT pipeline name
#   custom-name        PIPELINE_NAME and DEPLOY_REGISTRY are honoured
#   no-image           PIPELINE_IMAGE empty: 64, empty stdout
#   no-run-id          EVENT_HUB_EVENT_ID empty: 64, empty stdout
#   local-tag          image without "/": 64, empty stdout
#   bad-credential     token rejected by the token endpoint: 1, empty stdout,
#                      non-empty stderr, no manifest request after the 401
#   registry-fail      manifest 401 even with good credentials: 1, empty stdout
#   token-absent       the token is in no curl argv, no stdout and no stderr
#   request-shape      token GET has Basic auth + pull scope; manifest HEAD has
#                      Bearer auth, the exact manifest path and Accept for BOTH
#                      the OCI index and the docker manifest list/v2 manifests
#
# Prints ok/FAIL per assertion and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-capture.sh"
SERVER="$HERE/fake-registry/server.py"
REAL_CURL=$(command -v curl)

IMAGE="ghcr.io/ravileal/anime-tracker-api:latest"
REPO="ravileal/anime-tracker-api"
TAG="latest"
REGISTRY="ghcr.io"
DIGEST="sha256:$(printf '1%.0s' {1..64})"
TOKEN="s3cr3t-registry-token"
USER="ravileal"
RUN_ID="evt-0001"
BEARER="test-bearer"

FAILS=0
CHECKS=0
ok() {
  CHECKS=$((CHECKS + 1))
  printf 'ok - %s\n' "$1"
}
fail() {
  CHECKS=$((CHECKS + 1))
  FAILS=$((FAILS + 1))
  printf 'FAIL - %s\n' "$1"
}

[ -x "$SCRIPT" ] || {
  printf 'FAIL - %s missing or not executable\n' "$SCRIPT"
  exit 1
}

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-capture-test.XXXXXX")
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

# Pick a free loopback port, then start the fake registry on it.
PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
write_config() { # write_config <user> <token> [fail]
  printf '{"user":"%s","token":"%s","bearer":"%s","digest":"%s","fail":%s}\n' \
    "$1" "$2" "$BEARER" "$DIGEST" "${3:-0}" >"$STATE/config.json"
}
write_config "$USER" "$TOKEN"
: >"$STATE/requests.jsonl"
python3 "$SERVER" "$PORT" "$STATE" >"$STATE/server.out" 2>"$STATE/server.err" &
SERVER_PID=$!

up=0
for _ in $(seq 1 100); do
  code=$("$REAL_CURL" -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/token" || true)
  if [ "$code" = "401" ]; then
    up=1
    break
  fi
  sleep 0.05
done
[ "$up" = "1" ] || {
  printf 'FAIL - fake registry did not answer on 127.0.0.1:%s\n' "$PORT"
  cat "$STATE/server.err" >&2 || true
  exit 1
}

# curl stand-in: record the argv of every call, then exec the real curl. stdin
# (the --config - credentials) is inherited untouched.
cat >"$STATE/curl" <<EOF
#!/bin/bash
{
  printf 'argv'
  printf ' %s' "\$@"
  printf '\n'
} >>"$STATE/curl-argv.log"
exec "$REAL_CURL" "\$@"
EOF
chmod +x "$STATE/curl"

OUT="$STATE/out"
ERR="$STATE/err"
RC=0
run_capture() { # run_capture <VAR=value>...
  : >"$OUT"
  : >"$ERR"
  set +e
  (
    # A clean slate per case: no variable leaks from the caller or a prior run.
    # (Not `env`: some hosts put a PATH-fixing wrapper named env first in PATH.)
    unset PIPELINE_IMAGE PIPELINE_NAME DEPLOY_REGISTRY DEPLOY_REGISTRY_USER \
      DEPLOY_REGISTRY_TOKEN PIPELINE_REGISTRY_URL PIPELINE_CURL EVENT_HUB_EVENT_ID
    for assignment in "$@"; do
      export "$assignment"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$STATE/all-output.log"
}

check_json() { # check_json <desc> <json> <jq filter> [jq args...]
  local desc="$1" json="$2" filter="$3"
  shift 3
  if printf '%s' "$json" | jq -e "$@" "$filter" >/dev/null 2>&1; then
    ok "$desc"
  else
    fail "$desc"
  fi
}
expect_rc() { # expect_rc <desc> <wanted>
  if [ "$RC" = "$2" ]; then
    ok "$1: exit $2"
  else
    fail "$1: exit $RC (wanted $2)"
  fi
}
expect_empty_stdout() {
  if [ -s "$OUT" ]; then
    fail "$1: stdout not empty: $(cat "$OUT")"
  else
    ok "$1: stdout empty"
  fi
}
expect_stderr() {
  if [ -s "$ERR" ]; then
    ok "$1: stderr explains"
  else
    fail "$1: stderr empty"
  fi
}

# ---------- 1. success ----------
: >"$STATE/curl-argv.log"
: >"$STATE/all-output.log"
: >"$STATE/requests.jsonl"
run_capture \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  PIPELINE_IMAGE="$IMAGE" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "success" 0
if [ -s "$STATE/curl-argv.log" ]; then
  ok "success: curl stand-in recorded the argv"
else
  fail "success: curl stand-in recorded no argv (token-absent would be vacuous)"
fi
success_json=$(cat "$OUT")
if [ "$(wc -l <"$OUT")" = "1" ]; then
  ok "success: exactly one stdout line"
else
  fail "success: stdout has $(wc -l <"$OUT") lines"
fi
check_json "success: one JSON object with the exact capture contract" "$success_json" \
  '. as $o
   | (keys | sort) == ["digest","image","pipeline","registry","run_id","stage","status"]
     and $o.run_id == $run_id and $o.pipeline == "anime-tracker"
     and $o.stage == "capture" and $o.image == $image
     and $o.registry == $registry and $o.digest == $digest
     and $o.status == "found"' \
  --arg run_id "$RUN_ID" --arg image "$IMAGE" \
  --arg registry "$REGISTRY" --arg digest "$DIGEST"

# ---------- 2. custom pipeline name + explicit registry ----------
run_capture \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  PIPELINE_IMAGE="$IMAGE" \
  PIPELINE_NAME="my-pipeline" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "custom-name" 0
check_json "custom-name: PIPELINE_NAME and DEPLOY_REGISTRY are honoured" "$(cat "$OUT")" \
  '.pipeline == $name and .registry == $registry' \
  --arg name "my-pipeline" --arg registry "$REGISTRY"

# ---------- 3. missing image ----------
run_capture \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "no-image" 64
expect_empty_stdout "no-image"

# ---------- 4. missing run id ----------
run_capture \
  PIPELINE_IMAGE="$IMAGE" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "no-run-id" 64
expect_empty_stdout "no-run-id"

# ---------- 5. local tag, no "/" ----------
run_capture \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  PIPELINE_IMAGE="anime-tracker-api:latest" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "local-tag" 64
expect_empty_stdout "local-tag"

# ---------- 6. wrong credential ----------
: >"$STATE/requests.jsonl"
run_capture \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  PIPELINE_IMAGE="$IMAGE" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="wrong-token" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "bad-credential" 1
expect_empty_stdout "bad-credential"
expect_stderr "bad-credential"
check_json "bad-credential: token endpoint answered 401" \
  "$(jq -c 'select(.method == "GET" and (.path | startswith("/token")))' "$STATE/requests.jsonl" | tail -n1)" \
  '.status == 401'
if jq -e 'select(.method == "HEAD")' "$STATE/requests.jsonl" >/dev/null 2>&1; then
  fail "bad-credential: no manifest request after the failed token"
else
  ok "bad-credential: no manifest request after the failed token"
fi

# ---------- 7. manifest 401 with good credentials ----------
write_config "$USER" "$TOKEN" 1
run_capture \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  PIPELINE_IMAGE="$IMAGE" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "registry-fail" 1
expect_empty_stdout "registry-fail"
expect_stderr "registry-fail"
write_config "$USER" "$TOKEN"

# ---------- 8. the token is in no argv, stdout or stderr of ANY run ----------
if grep -Fq -- "$TOKEN" "$STATE/curl-argv.log" "$STATE/all-output.log"; then
  fail "token-absent: the token leaked into argv/stdout/stderr"
else
  ok "token-absent: not in any curl argv, stdout or stderr"
fi

# ---------- 9. request shape ----------
: >"$STATE/requests.jsonl"
run_capture \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  PIPELINE_IMAGE="$IMAGE" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT" \
  PIPELINE_CURL="$STATE/curl"
expect_rc "request-shape" 0
token_req=$(jq -c 'select(.method == "GET" and (.path | startswith("/token")))' "$STATE/requests.jsonl" | tail -n1)
manifest_req=$(jq -c 'select(.method == "HEAD")' "$STATE/requests.jsonl" | tail -n1)
check_json "request-shape: token GET carries Basic auth" "$token_req" \
  '.headers.authorization | startswith("Basic ")'
check_json "request-shape: token scope is repository:<repo>:pull" "$token_req" \
  '.path | contains("scope=repository:'"$REPO"':pull")'
check_json "request-shape: manifest HEAD targets /v2/<repo>/manifests/<tag>" "$manifest_req" \
  '.path == $path' --arg path "/v2/$REPO/manifests/$TAG"
check_json "request-shape: manifest HEAD carries Bearer auth" "$manifest_req" \
  '.headers.authorization == $want' --arg want "Bearer $BEARER"
check_json "request-shape: manifest HEAD accepts index AND manifest list/v2" "$manifest_req" \
  '.headers.accept | contains("application/vnd.oci.image.index.v1+json")
     and contains("application/vnd.docker.distribution.manifest.list.v2+json")
     and contains("application/vnd.docker.distribution.manifest.v2+json")'

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
