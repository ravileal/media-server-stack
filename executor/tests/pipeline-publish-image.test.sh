#!/bin/bash
# ============================================================
# pipeline-publish-image.test.sh — contract of scripts/pipeline-publish-image.sh
#
# Real script + fake docker + fake OCI registry (tests/fake-registry/server.py)
# on loopback. Covers positive multi-tag/digest and prerelease exact-only,
# named rejects (no release, bad channel/version, :local, mutable/latest tags,
# missing token, invalid/missing local image, commit mismatch), partial push /
# registry divergence / registry failure leaving EMPTY stdout, and token
# hygiene (never in docker argv, stdout, stderr or logs).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-publish-image.sh"
SERVER="$HERE/fake-registry/server.py"
REAL_CURL=$(command -v curl)

USER="ravileal"
TOKEN="s3cr3t-ghcr-publish-token"
BEARER="test-bearer"
COMMIT=$(printf 'a%.0s' {1..40})
LOCAL_ID="sha256:$(printf 'c%.0s' {1..64})"
DIGEST="sha256:$(printf '1%.0s' {1..64})"
OTHER_DIGEST="sha256:$(printf '2%.0s' {1..64})"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-publish-test.XXXXXX")
export FAKE_STATE="$STATE"
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
REPO="127.0.0.1:$PORT/ravileal/anideck-api"

write_config() { # <digests_json> [fail]
  jq -nc --arg user "$USER" --arg token "$TOKEN" --arg bearer "$BEARER" \
    --arg digest "$DIGEST" --argjson digests "$1" --argjson fail "${2:-0}" \
    '{user:$user, token:$token, bearer:$bearer, digest:$digest,
      digests:$digests, fail:$fail, allow_anonymous:0}' >"$STATE/config.json"
}
write_config "{\"v1.2.3\":\"$DIGEST\",\"latest\":\"$OTHER_DIGEST\"}"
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
  image)
    if [ "${2:-}" = "inspect" ]; then
      if [ -e "$state/fail-inspect" ]; then
        echo "fake docker: inspect failed" >&2
        exit 1
      fi
      cat "$state/local-id"
      exit 0
    fi
    echo "fake docker: unsupported image command $*" >&2
    exit 1
    ;;
  login)
    cat >"$state/login-stdin" || true
    if [ -e "$state/fail-login" ]; then
      echo "fake docker: login failed" >&2
      exit 1
    fi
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
    if [ -e "$state/fail-push" ]; then
      echo "fake docker: push failed" >&2
      exit 1
    fi
    if [ -f "$state/fail-push-ref" ] && printf '%s\n' "${1:-}" | grep -Fq -- "$(cat "$state/fail-push-ref")"; then
      echo "fake docker: push failed for ${1:-}" >&2
      exit 1
    fi
    exit 0
    ;;
  *)
    echo "fake docker: unsupported command $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$STATE/bin/docker"

printf '%s\n' "$LOCAL_ID" >"$STATE/local-id"

make_local_artifact() { # [local_id] [version] [commit] [published]
  jq -nc \
    --arg ref "anideck-api:local" \
    --arg local_id "${1:-$LOCAL_ID}" \
    --arg version "${2:-1.2.3}" \
    --arg commit "${3-$COMMIT}" \
    --argjson published "${4:-false}" \
    '{kind:"image", stage:"build", ref:$ref, digest:$local_id,
      local_image_id:$local_id, version:$version, commit:$commit,
      source_ref:"https://github.com/ravileal/anideck.git", channel:"",
      tags:[], remote_digest:"", published:$published, status:"found",
      pipeline:"release", run_id:"evt-pub-1"}'
}
LOCAL_ART=$(make_local_artifact)

OUT="$STATE/out"
ERR="$STATE/err"
ALL_OUTPUT="$STATE/all-output.log"
RC=0
run_publish() { # VAR=value... | fail-* tokens
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/tags.log"; : >"$STATE/push.log"; : >"$STATE/login-stdin"
  rm -f "$STATE/fail-inspect" "$STATE/fail-login" "$STATE/fail-push" "$STATE/fail-push-ref"
  for a in "$@"; do
    case "$a" in
      fail-inspect) touch "$STATE/fail-inspect" ;;
      fail-login) touch "$STATE/fail-login" ;;
      fail-push) touch "$STATE/fail-push" ;;
      fail-push-ref=*) printf '%s\n' "${a#fail-push-ref=}" >"$STATE/fail-push-ref" ;;
    esac
  done
  set +e
  (
    unset EVENT_HUB_ARTIFACT PIPELINE_IMAGE_REPO PIPELINE_RELEASE_VERSION \
      PIPELINE_RELEASE_CHANNEL PIPELINE_RELEASE_COMMIT PIPELINE_RELEASE_TAGS \
      PIPELINE_PUBLISH_TOKEN PIPELINE_PUBLISH_USER GHCR_TOKEN PIPELINE_DOCKER \
      PIPELINE_REGISTRY_URL PIPELINE_CURL EVENT_HUB_EVENT_ID PIPELINE_NAME
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT"
    export PIPELINE_REGISTRY_URL="http://127.0.0.1:$PORT"
    export PIPELINE_NAME="release-test"
    export EVENT_HUB_EVENT_ID="evt-pub-1"
    for a in "$@"; do
      case "$a" in
        fail-inspect|fail-login|fail-push|fail-push-ref=*) continue ;;
      esac
      export "$a"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$ALL_OUTPUT"
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$ERR")"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(cat "$OUT")" || ok "$1: stdout empty"; }
expect_stderr_names() { # desc pattern
  if grep -Eqi -- "$2" "$ERR"; then ok "$1: stderr names $2"; else fail "$1: stderr missing '$2': $(cat "$ERR")"; fi
}
no_docker_call() { # desc
  if [ -s "$STATE/docker-argv.log" ]; then fail "$1: docker invoked: $(cat "$STATE/docker-argv.log")"; else ok "$1: docker never invoked"; fi
}
check_json() { # desc filter [jq args...]
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1; then ok "$desc"; else fail "$desc (stdout: $(cat "$OUT"))"; fi
}

# ---------- 1. stable multi-tag success + digest confirmation ----------
write_config "{\"v1.2.3\":\"$DIGEST\",\"release-1.2.3\":\"$DIGEST\",\"latest\":\"$OTHER_DIGEST\"}"
: >"$STATE/requests.jsonl"; : >"$ALL_OUTPUT"
run_publish EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" PIPELINE_RELEASE_TAGS="release-1.2.3" \
  GHCR_TOKEN="$TOKEN"
expect_rc "stable-multi" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "stable-multi: one stdout line"; else fail "stable-multi: stdout lines $(wc -l <"$OUT")"; fi
check_json "stable-multi: published artifact with multi-tag map and remote digest" \
  '.kind=="image" and .stage=="publish" and .published==true
   and .ref==($repo + "@" + $digest) and .remote_digest==$digest and .digest==$digest
   and .local_image_id==$local and .version=="1.2.3" and .commit==$commit
   and .channel=="stable"
   and (.tags | keys | sort) == ["release-1.2.3","v1.2.3"]
   and .tags["v1.2.3"]==$digest and .tags["release-1.2.3"]==$digest' \
  --arg repo "$REPO" --arg digest "$DIGEST" --arg local "$LOCAL_ID" --arg commit "$COMMIT"
if [ "$(cat "$STATE/login-stdin")" = "$TOKEN" ]; then ok "stable-multi: token sent to login via stdin"; else fail "stable-multi: login stdin mismatch"; fi
if grep -Fq -- "login 127.0.0.1:$PORT -u ravileal --password-stdin" "$STATE/docker-argv.log"; then
  ok "stable-multi: docker login uses --password-stdin"
else
  fail "stable-multi: login argv unexpected: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "$REPO:v1.2.3" "$STATE/push.log" && grep -Fq -- "$REPO:release-1.2.3" "$STATE/push.log"; then
  ok "stable-multi: both immutable tags pushed"
else
  fail "stable-multi: missing pushes: $(cat "$STATE/push.log")"
fi
if grep -Fq -- "latest" "$STATE/push.log" || grep -Fq -- "latest" "$STATE/tags.log"; then
  fail "stable-multi: latest was pushed/tagged by publish"
else
  ok "stable-multi: latest untouched by publish"
fi
if grep -Fq -- "$LOCAL_ID -> $REPO:v1.2.3" "$STATE/tags.log" && grep -Fq -- "$LOCAL_ID -> $REPO:release-1.2.3" "$STATE/tags.log"; then
  ok "stable-multi: tags point at the local image id"
else
  fail "stable-multi: tags log: $(cat "$STATE/tags.log")"
fi
for tag in v1.2.3 release-1.2.3; do
  if jq -e --arg path "/v2/ravileal/anideck-api/manifests/$tag" 'select(.method=="HEAD" and .path==$path)' "$STATE/requests.jsonl" >/dev/null 2>&1; then
    ok "stable-multi: registry confirmed $tag"
  else
    fail "stable-multi: no HEAD confirmation for $tag"
  fi
done

# ---------- 2. prerelease: exact tag only, never latest ----------
write_config "{\"v1.3.0-beta.2\":\"$DIGEST\",\"latest\":\"$OTHER_DIGEST\"}"
: >"$STATE/requests.jsonl"
PRE_ART=$(make_local_artifact "$LOCAL_ID" "1.3.0-beta.2" "$COMMIT")
run_publish EVENT_HUB_ARTIFACT="$PRE_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.3.0-beta.2" PIPELINE_RELEASE_CHANNEL="prerelease" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GHCR_TOKEN="$TOKEN"
expect_rc "prerelease" 0
check_json "prerelease: exact tag map only, channel prerelease" \
  '.channel=="prerelease" and .published==true and (.tags | keys)==["v1.3.0-beta.2"]' 
if grep -Fq -- "latest" "$STATE/push.log" || grep -Fq -- "latest" "$STATE/tags.log" || grep -Fq -- "latest" "$STATE/docker-argv.log"; then
  fail "prerelease: latest touched"
else
  ok "prerelease: latest never moved/pushed"
fi
if grep -Fq -- "$REPO:v1.3.0-beta.2" "$STATE/push.log"; then ok "prerelease: exact tag pushed"; else fail "prerelease: push missing"; fi

# ---------- 3. rejects before any docker call ----------
reject_case() { # desc expected_rc pattern env assignments...
  local desc="$1" want_rc="$2" pattern="$3"; shift 3
  run_publish "$@"
  expect_rc "$desc" "$want_rc"
  expect_empty_stdout "$desc"
  expect_stderr_names "$desc" "$pattern"
  no_docker_call "$desc"
}

reject_case "no-release" 64 "PIPELINE_RELEASE_VERSION" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "no-channel" 64 "PIPELINE_RELEASE_CHANNEL" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" GHCR_TOKEN="$TOKEN"
reject_case "bad-channel" 64 "invalid channel" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="beta" GHCR_TOKEN="$TOKEN"
reject_case "bad-stable-version" 64 "invalid stable version" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2" PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "leading-v-version" 64 "leading v" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="v1.2.3" PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "stable-with-prerelease-version" 64 "invalid stable version" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3-beta.1" PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "prerelease-with-stable-version" 64 "invalid prerelease version" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="prerelease" GHCR_TOKEN="$TOKEN"
reject_case "repo-local" 64 "invalid PIPELINE_IMAGE_REPO" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="ghcr.io/ravileal/anideck-api:local" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "repo-latest" 64 "invalid PIPELINE_IMAGE_REPO" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="ghcr.io/ravileal/anideck-api:latest" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "extra-latest" 64 "refusing mutable tag 'latest'" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_TAGS="latest" GHCR_TOKEN="$TOKEN"
reject_case "extra-mutable-xy" 64 "mutable partial-version" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_TAGS="v1.2" GHCR_TOKEN="$TOKEN"
reject_case "prerelease-extra-tag" 64 "only the exact tag" \
  EVENT_HUB_ARTIFACT="$(make_local_artifact "$LOCAL_ID" "1.3.0-beta.2" "$COMMIT")" \
  PIPELINE_IMAGE_REPO="$REPO" PIPELINE_RELEASE_VERSION="1.3.0-beta.2" \
  PIPELINE_RELEASE_CHANNEL="prerelease" PIPELINE_RELEASE_TAGS="v1.3.0-beta.2-alias" \
  GHCR_TOKEN="$TOKEN"
reject_case "no-token" 64 "missing registry token" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable"
reject_case "missing-commit" 64 "missing commit pin" \
  EVENT_HUB_ARTIFACT="$(make_local_artifact "$LOCAL_ID" "1.2.3" "")" \
  PIPELINE_IMAGE_REPO="$REPO" PIPELINE_RELEASE_VERSION="1.2.3" \
  PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "commit-mismatch" 64 "does not match artifact commit" \
  EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" GHCR_TOKEN="$TOKEN"
reject_case "bad-local-id" 1 "local_image_id" \
  EVENT_HUB_ARTIFACT="$(make_local_artifact "sha256:short" "1.2.3" "$COMMIT")" \
  PIPELINE_IMAGE_REPO="$REPO" PIPELINE_RELEASE_VERSION="1.2.3" \
  PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "wrong-kind" 1 "unsupported artifact kind" \
  EVENT_HUB_ARTIFACT='{"kind":"source","ref":"x","run_id":"evt-pub-1"}' \
  PIPELINE_IMAGE_REPO="$REPO" PIPELINE_RELEASE_VERSION="1.2.3" \
  PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"
reject_case "already-published" 1 "already published" \
  EVENT_HUB_ARTIFACT="$(make_local_artifact "$LOCAL_ID" "1.2.3" "$COMMIT" true)" \
  PIPELINE_IMAGE_REPO="$REPO" PIPELINE_RELEASE_VERSION="1.2.3" \
  PIPELINE_RELEASE_CHANNEL="stable" GHCR_TOKEN="$TOKEN"

# ---------- 4. local image missing / digest mismatch ----------
run_publish EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GHCR_TOKEN="$TOKEN" fail-inspect
expect_rc "local-missing" 1; expect_empty_stdout "local-missing"; expect_stderr_names "local-missing" "local image missing"
if [ -s "$STATE/push.log" ]; then fail "local-missing: pushed"; else ok "local-missing: nothing pushed"; fi

printf '%s\n' "sha256:$(printf 'd%.0s' {1..64})" >"$STATE/local-id"
run_publish EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GHCR_TOKEN="$TOKEN"
expect_rc "local-mismatch" 1; expect_empty_stdout "local-mismatch"; expect_stderr_names "local-mismatch" "digest mismatch"
if [ -s "$STATE/push.log" ]; then fail "local-mismatch: pushed"; else ok "local-mismatch: nothing pushed"; fi
printf '%s\n' "$LOCAL_ID" >"$STATE/local-id"

# ---------- 5. login failure / push failure / registry failure ----------
run_publish EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GHCR_TOKEN="$TOKEN" fail-login
expect_rc "login-fail" 1; expect_empty_stdout "login-fail"; expect_stderr_names "login-fail" "docker login"
if [ -s "$STATE/push.log" ]; then fail "login-fail: pushed after failed login"; else ok "login-fail: no push"; fi

write_config "{\"v1.2.3\":\"$DIGEST\",\"release-1.2.3\":\"$DIGEST\"}"
run_publish EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" PIPELINE_RELEASE_TAGS="release-1.2.3" \
  GHCR_TOKEN="$TOKEN" fail-push-ref="$REPO:release-1.2.3"
expect_rc "partial-push" 1; expect_empty_stdout "partial-push"; expect_stderr_names "partial-push" "push failed"

write_config "{\"v1.2.3\":\"$DIGEST\",\"release-1.2.3\":\"$OTHER_DIGEST\"}"
: >"$STATE/requests.jsonl"
run_publish EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" PIPELINE_RELEASE_TAGS="release-1.2.3" \
  GHCR_TOKEN="$TOKEN"
expect_rc "digest-divergence" 1; expect_empty_stdout "digest-divergence"
expect_stderr_names "digest-divergence" "divergence"

write_config "{\"v1.2.3\":\"$DIGEST\"}" 1
run_publish EVENT_HUB_ARTIFACT="$LOCAL_ART" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GHCR_TOKEN="$TOKEN"
expect_rc "registry-fail" 1; expect_empty_stdout "registry-fail"
write_config "{\"v1.2.3\":\"$DIGEST\"}"

# ---------- 6. token never in argv/stdout/stderr/any output ----------
if grep -Fq -- "$TOKEN" "$STATE/docker-argv.log" "$STATE/tags.log" "$STATE/push.log" "$ALL_OUTPUT" "$STATE/requests.jsonl"; then
  fail "token-hygiene: token leaked into argv/log/stdout/stderr"
else
  ok "token-hygiene: token absent from docker argv, logs, stdout and stderr"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
