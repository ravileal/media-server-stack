#!/bin/bash
# ============================================================
# pipeline-promote-image.test.sh — contract of scripts/pipeline-promote-image.sh
#
# Real script + fake docker + fake OCI registry on loopback. Covers stable
# promotion of latest only after matching green smoke, confirmation of the
# latest pointer (before/after), prerelease refusal, red/missing/mismatched
# smoke refusal, missing token, pull/push/confirmation failures leaving EMPTY
# stdout, and token hygiene (stdin login only).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-promote-image.sh"
SERVER="$HERE/fake-registry/server.py"
REAL_CURL=$(command -v curl)

REPO="ghcr.io/ravileal/nervature"
USER="ravileal"
TOKEN="s3cr3t-promote-token"
BEARER="test-bearer"
COMMIT=$(printf 'a%.0s' {1..40})
LOCAL_ID="sha256:$(printf 'c%.0s' {1..64})"
DIGEST="sha256:$(printf '1%.0s' {1..64})"
OTHER="sha256:$(printf '2%.0s' {1..64})"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-promote-test.XXXXXX")
export FAKE_STATE="$STATE"
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
write_config() { # <latest_digest>
  jq -nc --arg user "$USER" --arg token "$TOKEN" --arg bearer "$BEARER" \
    --arg latest "$1" \
    '{user:$user, token:$token, bearer:$bearer, digest:$latest,
      digests:{latest:$latest}, fail:0, allow_anonymous:0}' >"$STATE/config.json"
}
write_config "$OTHER"
: >"$STATE/requests.jsonl"
python3 "$SERVER" "$PORT" "$STATE" >"$STATE/server.out" 2>"$STATE/server.err" &
SERVER_PID=$!
up=0
for _ in $(seq 1 100); do
  code=$("$REAL_CURL" -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/token" || true)
  if [ "$code" = "401" ]; then up=1; break; fi
  sleep 0.05
done
[ "$up" = "1" ] || { printf 'FAIL - fake registry did not answer\n'; cat "$STATE/server.err" >&2 || true; exit 1; }

mkdir -p "$STATE/bin"
cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
case "${1:-}" in
  login)
    cat >"$state/login-stdin" || true
    [ -e "$state/fail-login" ] && exit 1
    exit 0
    ;;
  pull)
    [ -e "$state/fail-pull" ] && { echo "fake docker: pull failed" >&2; exit 1; }
    exit 0
    ;;
  tag)
    shift
    printf '%s -> %s\n' "${1:-}" "${2:-}" >>"$state/tags.log"
    exit 0
    ;;
  push)
    shift
    printf '%s\n' "${1:-}" >>"$state/push.log"
    [ -e "$state/fail-push" ] && { echo "fake docker: push failed" >&2; exit 1; }
    # Moving latest: the fake registry pointer becomes the pushed digest.
    case "${1:-}" in
      *:latest)
        tmp="$state/config.json.tmp"
        jq --arg d "$(cat "$state/push-digest")" '.digests.latest = $d' "$state/config.json" >"$tmp" && mv "$tmp" "$state/config.json"
        ;;
    esac
    exit 0
    ;;
  *)
    echo "fake docker: unexpected command $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$STATE/bin/docker"

make_pub() { # version commit digest channel tag
  jq -nc --arg repo "$REPO" --arg version "$1" --arg commit "$2" \
    --arg digest "$3" --arg channel "$4" --arg tag "$5" --arg local "$LOCAL_ID" '
    {kind:"image", stage:"publish", ref:($repo+"@"+$digest),
     local_image_id:$local, remote_digest:$digest, digest:$digest,
     version:$version, commit:$commit, channel:$channel,
     tags:{($tag):$digest}, published:true, status:"found",
     pipeline:"release", run_id:"evt-promote-1"}'
}
make_smoke() { # passed digest version commit channel
  jq -nc --argjson passed "$1" --arg digest "$2" --arg version "$3" \
    --arg commit "$4" --arg channel "$5" '
    {kind:"smoke", stage:"smoke", passed:$passed, digest:$digest,
     version:$version, commit:$commit, channel:$channel,
     checks:[], failures:[], pipeline:"release", run_id:"evt-promote-1"}'
}
PUB=$(make_pub "1.2.3" "$COMMIT" "$DIGEST" stable "v1.2.3")
SMOKE_OK=$(make_smoke true "$DIGEST" "1.2.3" "$COMMIT" stable)

OUT="$STATE/out"; ERR="$STATE/err"; ALL="$STATE/all-output.log"; RC=0
run_promote() { # VAR=value... | fail-pull fail-push fail-login
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/tags.log"; : >"$STATE/push.log"; : >"$STATE/login-stdin"
  rm -f "$STATE/fail-pull" "$STATE/fail-push" "$STATE/fail-login"
  for a in "$@"; do
    case "$a" in
      fail-pull) touch "$STATE/fail-pull" ;;
      fail-push) touch "$STATE/fail-push" ;;
      fail-login) touch "$STATE/fail-login" ;;
    esac
  done
  set +e
  (
    unset EVENT_HUB_ARTIFACT PIPELINE_PUBLISH_ARTIFACT PIPELINE_IMAGE_ARTIFACT \
      PIPELINE_SMOKE_ARTIFACT PIPELINE_IMAGE_REPO PIPELINE_PUBLISH_TOKEN \
      PIPELINE_PUBLISH_USER GHCR_TOKEN PIPELINE_DOCKER PIPELINE_CURL \
      PIPELINE_REGISTRY_URL EVENT_HUB_EVENT_ID PIPELINE_NAME \
      PIPELINE_RELEASE_CHANNEL
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT"
    export PIPELINE_NAME="release-test"
    export EVENT_HUB_EVENT_ID="evt-promote-1"
    for a in "$@"; do
      case "$a" in fail-pull|fail-push|fail-login) continue ;; esac
      export "$a"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$ALL"
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$ERR")"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(cat "$OUT")" || ok "$1: stdout empty"; }
expect_stderr_names() { grep -Eqi -- "$2" "$ERR" && ok "$1: stderr names $2" || fail "$1: stderr missing '$2': $(cat "$ERR")"; }
no_docker_call() { [ -s "$STATE/docker-argv.log" ] && fail "$1: docker invoked" || ok "$1: docker never invoked"; }
estic() {
  local desc="$1" filter="$2"; shift 2
  jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1 && ok "$desc" || fail "$desc (stdout: $(cat "$OUT"))"
}

# ---------- 1. stable green smoke promotes latest and confirms pointer ----------
write_config "$OTHER"
printf '%s\n' "$DIGEST" >"$STATE/push-digest"
: >"$STATE/requests.jsonl"; : >"$ALL"
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_OK" GHCR_TOKEN="$TOKEN"
expect_rc "stable-ok" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "stable-ok: one stdout line"; else fail "stable-ok: stdout lines $(wc -l <"$OUT")"; fi
estic "stable-ok: promote artifact with latest=digest, prior pointer and result" \
  '.kind=="promote" and .stage=="promote" and .passed==true and .result=="promoted"
   and .channel=="stable" and .tag=="latest" and .digest==$digest
   and .remote_digest==$digest and .image==($repo+":latest")
   and .version=="1.2.3" and .commit==$commit and .local_image_id==$local
   and .previous_latest==$other and .tags.latest==$digest' \
  --arg repo "$REPO" --arg digest "$DIGEST" --arg other "$OTHER" \
  --arg commit "$COMMIT" --arg local "$LOCAL_ID"
if grep -Fq -- "pull $REPO@$DIGEST" "$STATE/docker-argv.log" &&
   grep -Fq -- "tag $REPO@$DIGEST $REPO:latest" "$STATE/docker-argv.log" &&
   grep -Fq -- "push $REPO:latest" "$STATE/docker-argv.log"; then
  ok "stable-ok: pull digest -> tag latest -> push latest"
else
  fail "stable-ok: docker argv: $(cat "$STATE/docker-argv.log")"
fi
if [ "$(cat "$STATE/push.log")" = "$REPO:latest" ]; then ok "stable-ok: only latest pushed (immutable tags untouched)"; else fail "stable-ok: push log: $(cat "$STATE/push.log")"; fi
if [ "$(cat "$STATE/login-stdin")" = "$TOKEN" ]; then ok "stable-ok: token via stdin"; else fail "stable-ok: login stdin mismatch"; fi
if grep -Fq -- "login $REPO" "$STATE/docker-argv.log"; then fail "stable-ok: unexpected login host"; fi
if grep -Fq -- "login ghcr.io -u ravileal --password-stdin" "$STATE/docker-argv.log"; then
  ok "stable-ok: login uses ghcr.io --password-stdin"
else
  fail "stable-ok: login argv unexpected: $(cat "$STATE/docker-argv.log")"
fi
if jq -e '.path=="/v2/ravileal/nervature/manifests/latest"' "$STATE/requests.jsonl" >/dev/null 2>&1; then
  ok "stable-ok: registry HEAD confirmed latest"
else
  fail "stable-ok: no latest manifest confirmation"
fi

# ---------- 2. alternate artifact carrier (smoke as EVENT_HUB_ARTIFACT) ----------
write_config "$OTHER"
printf '%s\n' "$DIGEST" >"$STATE/push-digest"
run_promote EVENT_HUB_ARTIFACT="$SMOKE_OK" PIPELINE_PUBLISH_ARTIFACT="$PUB" GHCR_TOKEN="$TOKEN"
expect_rc "smoke-as-event" 0
estic "smoke-as-event: promotes from separate publish artifact" '.passed==true and .result=="promoted"'

# ---------- 3. prerelease refused ----------
PRE_PUB=$(make_pub "1.3.0-beta.2" "$COMMIT" "$DIGEST" prerelease "v1.3.0-beta.2")
PRE_SMOKE=$(make_smoke true "$DIGEST" "1.3.0-beta.2" "$COMMIT" prerelease)
run_promote EVENT_HUB_ARTIFACT="$PRE_PUB" PIPELINE_SMOKE_ARTIFACT="$PRE_SMOKE" GHCR_TOKEN="$TOKEN"
expect_rc "prerelease-refused" 64
expect_empty_stdout "prerelease-refused"
expect_stderr_names "prerelease-refused" "prerelease never moves latest"
no_docker_call "prerelease-refused"

# ---------- 4. red/missing/mismatched smoke refusal ----------
run_promote EVENT_HUB_ARTIFACT="$PUB" GHCR_TOKEN="$TOKEN"
expect_rc "missing-smoke" 64; expect_empty_stdout "missing-smoke"; expect_stderr_names "missing-smoke" "missing smoke evidence"; no_docker_call "missing-smoke"

SMOKE_RED=$(make_smoke false "$DIGEST" "1.2.3" "$COMMIT" stable)
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_RED" GHCR_TOKEN="$TOKEN"
expect_rc "red-smoke" 1; expect_empty_stdout "red-smoke"; expect_stderr_names "red-smoke" "smoke did not pass"; no_docker_call "red-smoke"

SMOKE_BAD_DIGEST=$(make_smoke true "$OTHER" "1.2.3" "$COMMIT" stable)
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_BAD_DIGEST" GHCR_TOKEN="$TOKEN"
expect_rc "smoke-digest-mismatch" 1; expect_empty_stdout "smoke-digest-mismatch"; expect_stderr_names "smoke-digest-mismatch" "smoke digest"; no_docker_call "smoke-digest-mismatch"

SMOKE_BAD_VERSION=$(make_smoke true "$DIGEST" "9.9.9" "$COMMIT" stable)
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_BAD_VERSION" GHCR_TOKEN="$TOKEN"
expect_rc "smoke-version-mismatch" 1; expect_empty_stdout "smoke-version-mismatch"; expect_stderr_names "smoke-version-mismatch" "smoke version"; no_docker_call "smoke-version-mismatch"

SMOKE_BAD_COMMIT=$(make_smoke true "$DIGEST" "1.2.3" "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" stable)
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_BAD_COMMIT" GHCR_TOKEN="$TOKEN"
expect_rc "smoke-commit-mismatch" 1; expect_empty_stdout "smoke-commit-mismatch"; expect_stderr_names "smoke-commit-mismatch" "smoke commit"; no_docker_call "smoke-commit-mismatch"

# ---------- 5. input rejects ----------
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_OK"
expect_rc "missing-token" 64; expect_empty_stdout "missing-token"; expect_stderr_names "missing-token" "missing registry token"; no_docker_call "missing-token"

PRE_VERSION_PUB=$(make_pub "1.2.3-beta.1" "$COMMIT" "$DIGEST" stable "v1.2.3-beta.1")
run_promote EVENT_HUB_ARTIFACT="$PRE_VERSION_PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_OK" GHCR_TOKEN="$TOKEN"
expect_rc "prerelease-version-stable-channel" 64; expect_empty_stdout "prerelease-version-stable-channel"; no_docker_call "prerelease-version-stable-channel"

UNPUB=$(printf '%s' "$PUB" | jq -c '.published=false')
run_promote EVENT_HUB_ARTIFACT="$UNPUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_OK" GHCR_TOKEN="$TOKEN"
expect_rc "unpublished" 64; expect_empty_stdout "unpublished"; no_docker_call "unpublished"

# ---------- 6. runtime failures leave empty stdout and do not emit artifact ----------
write_config "$OTHER"; printf '%s\n' "$DIGEST" >"$STATE/push-digest"
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_OK" GHCR_TOKEN="$TOKEN" fail-pull
expect_rc "pull-fail" 1; expect_empty_stdout "pull-fail"; expect_stderr_names "pull-fail" "docker pull failed"
if [ -s "$STATE/push.log" ]; then fail "pull-fail: pushed"; else ok "pull-fail: no push"; fi

write_config "$OTHER"; printf '%s\n' "$DIGEST" >"$STATE/push-digest"
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_OK" GHCR_TOKEN="$TOKEN" fail-push
expect_rc "push-fail" 1; expect_empty_stdout "push-fail"; expect_stderr_names "push-fail" "docker push failed"

write_config "$OTHER"; printf '%s\n' "$OTHER" >"$STATE/push-digest"
run_promote EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE_OK" GHCR_TOKEN="$TOKEN"
expect_rc "confirm-mismatch" 1; expect_empty_stdout "confirm-mismatch"; expect_stderr_names "confirm-mismatch" "confirmation failed"

# ---------- 7. token hygiene ----------
if grep -Fq -- "$TOKEN" "$STATE/docker-argv.log" "$STATE/tags.log" "$STATE/push.log" "$ALL" "$STATE/requests.jsonl"; then
  fail "token-hygiene: token leaked into argv/log/stdout/stderr"
else
  ok "token-hygiene: token absent from docker argv, logs, stdout and stderr"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
