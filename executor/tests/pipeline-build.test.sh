#!/bin/bash
# ============================================================
# pipeline-build.test.sh — contract of scripts/pipeline-build.sh.
#
# Common build stage = LOCAL ONLY. Runs the real script against a fake
# `docker` and fake `git`, no network/daemon. Proves the artifact is canonical
# (local_image_id/ref/version/commit/source_ref, tags:[], published:false),
# that build args/labels are controlled and secret-like names rejected, and
# that the stage never logs in, tags for publication or pushes — a stray
# PIPELINE_PUBLISH fails by name instead.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-build.sh"

RUN_ID="evt-build-1"
PIPELINE="anime-tracker"
TAG="anime-tracker-api:local"
DOCKERFILE="apps/api/Dockerfile"
IMAGE_ID="sha256:$(printf 'c%.0s' {1..64})"
SRC_PATH="/tmp/pipeline-build-src"
URL="https://github.com/ravileal/anime-tracker.git"
SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-build-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

mkdir -p "$STATE/bin"
export FAKE_STATE="$STATE"

# fake docker
cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
case "${1:-}" in
  build)
    if [ -e "$state/fail-build" ]; then
      echo "fake docker: build failed" >&2
      exit 1
    fi
    echo "fake docker: build ok" >&2
    exit 0
    ;;
  image)
    if [ "${2:-}" = "inspect" ]; then
      if [ -e "$state/fail-inspect" ]; then
        echo "fake docker: inspect failed" >&2
        exit 1
      fi
      printf '%s\n' "$(cat "$state/image-id")"
      exit 0
    fi
    echo "fake docker: unsupported image subcommand" >&2
    exit 1
    ;;
  *)
    echo "fake docker: unsupported command $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$STATE/bin/docker"

# fake git
cat >"$STATE/bin/git" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/git-argv.log"
if [ "${1:-}" = "clone" ]; then
  dest="${!#}"
  mkdir -p "$dest"
  exit 0
fi
if [ "${1:-}" = "-C" ]; then
  if [ "${3:-}" = "rev-parse" ]; then
    cat "$state/git-head" 2>/dev/null || true
    exit 0
  fi
  if [ -e "$state/fail-checkout" ]; then
    exit 1
  fi
  exit 0
fi
exit 0
EOF
chmod +x "$STATE/bin/git"

printf '%s\n' "$IMAGE_ID" >"$STATE/image-id"
printf '%s\n' "$SHA" >"$STATE/git-head"
: >"$STATE/docker-argv.log"
: >"$STATE/git-argv.log"

OUT="$STATE/out"
ERR="$STATE/err"

run_build() { # run_build [VAR=value ...]
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/git-argv.log"
  rm -f "$STATE/fail-build" "$STATE/fail-inspect" "$STATE/fail-checkout"
  for assignment in "$@"; do
    case "$assignment" in
      fail-build) touch "$STATE/fail-build"; continue ;;
      fail-inspect) touch "$STATE/fail-inspect"; continue ;;
      fail-checkout) touch "$STATE/fail-checkout"; continue ;;
    esac
  done
  RC=0
  (
    unset EVENT_HUB_ARTIFACT BUILD_CONTEXT BUILD_DOCKERFILE BUILD_TAG \
      PIPELINE_NAME PIPELINE_DOCKER PIPELINE_GIT PIPELINE_BUILD_TMP \
      BUILD_ARGS BUILD_LABELS BUILD_VERSION PIPELINE_RELEASE_VERSION \
      PIPELINE_RELEASE_COMMIT PIPELINE_PUBLISH PIPELINE_PUBLISH_TAG \
      PIPELINE_PUBLISH_TOKEN PIPELINE_PUBLISH_USER GHCR_TOKEN \
      EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_GIT="$STATE/bin/git"
    for assignment in "$@"; do
      case "$assignment" in
        fail-build|fail-inspect|fail-checkout) continue ;;
      esac
      export "$assignment"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR" || RC=$?
}

expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2)"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(cat "$OUT")" || ok "$1: stdout empty"; }
check_json() { # desc filter [jq args...]
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1; then ok "$desc"; else fail "$desc (stdout: $(cat "$OUT"))"; fi
}

# ---------- 1. missing artifact ----------
run_build
expect_rc "missing-artifact" 64
expect_empty_stdout "missing-artifact"

# ---------- 2. pass-through image: same canonical contract as source path ----------
ART_IMG='{"kind":"image","ref":"ghcr.io/x/y:latest","digest":"sha256:'"$(printf 'd%.0s' {1..64})"'","status":"found","pipeline":"'"$PIPELINE"'","run_id":"'"$RUN_ID"'"}'
run_build EVENT_HUB_ARTIFACT="$ART_IMG"
expect_rc "pass-through" 0
check_json "pass-through: canonical image keys present (no partial object)" \
  '.kind=="image" and .ref=="ghcr.io/x/y:latest"
   and .digest==$digest and .local_image_id=="" and .version=="" and .commit==""
   and .source_ref=="" and .channel=="" and (.tags|type)=="array" and (.tags|length)==0
   and .remote_digest=="" and .published==false and .status=="found"
   and .pipeline==$pipeline and .run_id==$run_id
   and ((keys | sort) == ["channel","commit","digest","kind","local_image_id","pipeline","published","ref","remote_digest","run_id","source_ref","status","tags","version"])' \
  --arg digest "sha256:$(printf 'd%.0s' {1..64})" --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID"
ART_IMG_FULL=$(jq -nc --arg digest "sha256:$(printf 'd%.0s' {1..64})" --arg local "$IMAGE_ID" \
  --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID" \
  '{kind:"image", ref:"ghcr.io/x/y:v1.2.3", digest:$digest, local_image_id:$local,
    version:"1.2.3", commit:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    source_ref:"https://github.com/ravileal/x.git", channel:"stable",
    tags:{"v1.2.3":$digest}, remote_digest:$digest, published:true, status:"found",
    pipeline:$pipeline, run_id:$run_id}')
run_build EVENT_HUB_ARTIFACT="$ART_IMG_FULL"
expect_rc "pass-through-preserve" 0
check_json "pass-through-preserve: canonical fields carried through" \
  '.ref=="ghcr.io/x/y:v1.2.3" and .local_image_id==$local and .version=="1.2.3"
   and .commit=="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" and .channel=="stable"
   and .tags["v1.2.3"]==$digest and .remote_digest==$digest and .published==true
   and .source_ref=="https://github.com/ravileal/x.git"' \
  --arg digest "sha256:$(printf 'd%.0s' {1..64})" --arg local "$IMAGE_ID"

# ---------- 3. source success with path + canonical local artifact ----------
rm -rf "$SRC_PATH"; mkdir -p "$SRC_PATH"
ART_SRC='{"kind":"source","ref":"'"$URL"'","commit":"'"$SHA"'","path":"'"$SRC_PATH"'","status":"found","pipeline":"'"$PIPELINE"'","run_id":"'"$RUN_ID"'"}'
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_COMMIT="$SHA"
expect_rc "success-path" 0
check_json "success-path: canonical local artifact (tags empty, published false, local id)" \
  '.kind=="image" and .ref==$tag and .digest==$id and .local_image_id==$id
   and .version=="1.2.3" and .commit==$sha and .source_ref==$url
   and .channel=="" and (.tags|type)=="array" and (.tags|length)==0
   and .remote_digest=="" and .published==false and .status=="found"
   and .pipeline==$pipeline and .run_id==$run_id' \
  --arg tag "$TAG" --arg id "$IMAGE_ID" --arg sha "$SHA" --arg url "$URL" \
  --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID"
if grep -Fq -- "build -t $TAG" "$STATE/docker-argv.log"; then
  ok "success-path: docker build uses BUILD_TAG"
else
  fail "success-path: build argv missing tag: $(cat "$STATE/docker-argv.log")"
fi

# ---------- 4. build failure ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" fail-build
expect_rc "build-fail" 1
expect_empty_stdout "build-fail"

# ---------- 5. inspect failure ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" fail-inspect
expect_rc "inspect-fail" 1
expect_empty_stdout "inspect-fail"

# ---------- 6. source without path (git clone) ----------
ART_NO_PATH='{"kind":"source","ref":"'"$URL"'","commit":"'"$SHA"'","path":"","status":"found","pipeline":"'"$PIPELINE"'","run_id":"'"$RUN_ID"'"}'
run_build EVENT_HUB_ARTIFACT="$ART_NO_PATH" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG"
expect_rc "clone-success" 0
if grep -Fq -- "clone" "$STATE/git-argv.log"; then
  ok "clone-success: git clone invoked"
else
  fail "clone-success: no git clone"
fi
check_json "clone-success: commit/version recorded (version empty when no release version)" \
  '.commit==$sha and .version=="" and .source_ref==$url' \
  --arg sha "$SHA" --arg url "$URL"

# ---------- 7. checkout failure ----------
run_build EVENT_HUB_ARTIFACT="$ART_NO_PATH" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" fail-checkout
expect_rc "checkout-fail" 1
expect_empty_stdout "checkout-fail"

# ---------- 8. invalid artifact ----------
run_build EVENT_HUB_ARTIFACT="not-json"
expect_rc "invalid-artifact" 1
expect_empty_stdout "invalid-artifact"

# ---------- 9. unsupported kind ----------
run_build EVENT_HUB_ARTIFACT='{"kind":"foo","run_id":"'"$RUN_ID"'"}'
expect_rc "bad-kind" 1
expect_empty_stdout "bad-kind"

# ---------- 10. common build never logs in, tags for publication or pushes ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG"
expect_rc "local-only" 0
if grep -Eq -- "argv (login|push|tag)( |$)" "$STATE/docker-argv.log"; then
  fail "local-only: docker login/push/tag called: $(cat "$STATE/docker-argv.log")"
else
  ok "local-only: no docker login/push/tag in common build"
fi

# ---------- 11. PIPELINE_PUBLISH arriving at build fails by name ----------
for pub_value in 1 0; do
  run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
    PIPELINE_PUBLISH="$pub_value" PIPELINE_PUBLISH_TAG="ghcr.io/ravileal/anideck-api:local" \
    GHCR_TOKEN="fake-token-for-test"
  expect_rc "publish-rejected-$pub_value" 64
  expect_empty_stdout "publish-rejected-$pub_value"
  if grep -Fq "PIPELINE_PUBLISH" "$ERR"; then
    ok "publish-rejected-$pub_value: stderr names PIPELINE_PUBLISH"
  else
    fail "publish-rejected-$pub_value: stderr missing named failure: $(cat "$ERR")"
  fi
  if [ -s "$STATE/docker-argv.log" ]; then
    fail "publish-rejected-$pub_value: docker invoked before rejecting publish"
  else
    ok "publish-rejected-$pub_value: docker never invoked"
  fi
done

# ---------- 12. controlled build args/labels reach docker build ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  BUILD_ARGS="APP_VERSION=1.2.3 WITH_LOCAL_TRANSLATION=0" \
  BUILD_LABELS="org.opencontainers.image.version=1.2.3 org.opencontainers.image.revision=abc123"
expect_rc "build-args" 0
if grep -Fq -- "--build-arg APP_VERSION=1.2.3" "$STATE/docker-argv.log" &&
   grep -Fq -- "--build-arg WITH_LOCAL_TRANSLATION=0" "$STATE/docker-argv.log"; then
  ok "build-args: --build-arg entries passed"
else
  fail "build-args: missing build args: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "--label org.opencontainers.image.version=1.2.3" "$STATE/docker-argv.log" &&
   grep -Fq -- "--label org.opencontainers.image.revision=abc123" "$STATE/docker-argv.log"; then
  ok "build-args: --label entries passed"
else
  fail "build-args: missing labels: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "1.2.3" "$ERR"; then
  fail "build-args: build arg value leaked into stderr"
else
  ok "build-args: values not logged"
fi

# ---------- 13. secret-like or malformed build args/labels rejected ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  BUILD_ARGS="API_TOKEN=supersecret-value"
expect_rc "secret-arg" 64
expect_empty_stdout "secret-arg"
if grep -Fqi "secret-like" "$ERR" && ! grep -Fq "supersecret-value" "$ERR"; then
  ok "secret-arg: refused by name without echoing the value"
else
  fail "secret-arg: bad diagnostic: $(cat "$ERR")"
fi
if [ -s "$STATE/docker-argv.log" ]; then
  fail "secret-arg: docker invoked with secret-like arg"
else
  ok "secret-arg: docker never invoked"
fi

run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  BUILD_ARGS="BAD-NAME=x"
expect_rc "bad-arg-name" 64
expect_empty_stdout "bad-arg-name"

run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  BUILD_LABELS="org.example.auth=abc"
expect_rc "secret-label" 64
expect_empty_stdout "secret-label"

run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  BUILD_ARGS="NO_EQUALS"
expect_rc "malformed-arg" 64
expect_empty_stdout "malformed-arg"

# ---------- 14. BUILD_TAG {run_id} placeholder ----------
ART_NORUN=$(printf '%s' "$ART_SRC" | jq -c 'del(.run_id)')
run_build EVENT_HUB_ARTIFACT="$ART_NORUN" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" \
  BUILD_TAG="translator:trace-{run_id}" EVENT_HUB_EVENT_ID=42
expect_rc "run-id-placeholder" 0
if grep -Fq -- "build -t translator:trace-42 " "$STATE/docker-argv.log"; then
  ok "run-id-placeholder: docker build uses substituted translator:trace-42"
else
  fail "run-id-placeholder: build argv: $(cat "$STATE/docker-argv.log")"
fi
check_json "run-id-placeholder: artifact ref carries substituted tag" \
  '.ref=="translator:trace-42" and .local_image_id==$id' --arg id "$IMAGE_ID"

run_build EVENT_HUB_ARTIFACT="$ART_NORUN" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" \
  BUILD_TAG="translator:trace-{run_id}" EVENT_HUB_EVENT_ID="bad/run"
expect_rc "run-id-invalid" 64
expect_empty_stdout "run-id-invalid"
if [ -s "$STATE/docker-argv.log" ]; then
  fail "run-id-invalid: docker invoked with invalid run id"
else
  ok "run-id-invalid: docker never invoked"
fi

run_build EVENT_HUB_ARTIFACT="$ART_NORUN" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" \
  BUILD_TAG="$TAG" EVENT_HUB_EVENT_ID=42
expect_rc "run-id-no-placeholder" 0
if grep -Fq -- "build -t $TAG " "$STATE/docker-argv.log"; then
  ok "run-id-no-placeholder: tag without placeholder stays unchanged"
else
  fail "run-id-no-placeholder: build argv: $(cat "$STATE/docker-argv.log")"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
