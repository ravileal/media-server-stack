#!/bin/bash
# ============================================================
# pipeline-build.test.sh — contract of scripts/pipeline-build.sh.
#
# Runs the real script against a fake `docker` and a fake `git`, with no
# network or real build. The stand-ins record argv so the test can prove the
# build context/dockerfile/tag come from BUILD_CONTEXT/BUILD_DOCKERFILE/
# BUILD_TAG and that image artifacts pass through untouched.
#
# Contract under test:
#   stdout  exactly ONE JSON object with the image artifact:
#           {"kind":"image","ref":<tag>,"digest":<id>,"status":"found",
#            "pipeline":<name>,"run_id":<id>}
#   stderr  human logs only
#   exit    0 success/pass-through, 64 missing artifact/run id, 1 failure
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-build.sh"

RUN_ID="evt-build-1"
PIPELINE="anime-tracker"
TAG="anime-tracker-api:local"
CONTEXT_DIR="/tmp/pipeline-build-ctx"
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
      case "$*" in
        *RepoDigests*) printf '%s\n' "$(cat "$state/remote-digest")" ;;
        *) printf '%s\n' "$(cat "$state/image-id")" ;;
      esac
      exit 0
    fi
    echo "fake docker: unsupported image subcommand" >&2
    exit 1
    ;;
  tag)
    exit 0
    ;;
  login)
    cat >/dev/null 2>&1 || true
    if [ -e "$state/fail-login" ]; then
      echo "fake docker: login failed" >&2
      exit 1
    fi
    exit 0
    ;;
  push)
    if [ -e "$state/fail-push" ]; then
      echo "fake docker: push failed" >&2
      exit 1
    fi
    echo "fake docker: pushed" >&2
    exit 0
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
# clone <url> <dest>
if [ "${1:-}" = "clone" ]; then
  dest="${!#}"
  mkdir -p "$dest"
  exit 0
fi
# checkout
if [ "${1:-}" = "-C" ]; then
  if [ -e "$state/fail-checkout" ]; then
    exit 1
  fi
  exit 0
fi
exit 0
EOF
chmod +x "$STATE/bin/git"

printf '%s\n' "$IMAGE_ID" >"$STATE/image-id"
REMOTE_DIGEST="ghcr.io/ravileal/anideck-api:local@sha256:$(printf 'e%.0s' {1..64})"
printf '%s\n' "$REMOTE_DIGEST" >"$STATE/remote-digest"
: >"$STATE/docker-argv.log"
: >"$STATE/git-argv.log"

OUT="$STATE/out"
ERR="$STATE/err"

run_build() { # run_build [VAR=value ...]
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/git-argv.log"
  rm -f "$STATE/fail-build" "$STATE/fail-inspect" "$STATE/fail-checkout" "$STATE/fail-push" "$STATE/fail-login"
  for assignment in "$@"; do
    case "$assignment" in
      fail-build) touch "$STATE/fail-build"; continue ;;
      fail-inspect) touch "$STATE/fail-inspect"; continue ;;
      fail-checkout) touch "$STATE/fail-checkout"; continue ;;
      fail-push) touch "$STATE/fail-push"; continue ;;
      fail-login) touch "$STATE/fail-login"; continue ;;
    esac
  done
  RC=0
  (
    unset EVENT_HUB_ARTIFACT BUILD_CONTEXT BUILD_DOCKERFILE BUILD_TAG \
      PIPELINE_NAME PIPELINE_DOCKER PIPELINE_GIT PIPELINE_BUILD_TMP \
      PIPELINE_PUBLISH PIPELINE_PUBLISH_TAG PIPELINE_PUBLISH_TOKEN \
      PIPELINE_PUBLISH_USER GHCR_TOKEN
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_GIT="$STATE/bin/git"
    for assignment in "$@"; do
      case "$assignment" in
        fail-build|fail-inspect|fail-checkout|fail-push|fail-login) continue ;;
      esac
      export "$assignment"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR" || RC=$?
}

# ---------- 1. missing artifact ----------
run_build
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2)"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty" || ok "$1: stdout empty"; }
expect_rc "missing-artifact" 64
expect_empty_stdout "missing-artifact"

# ---------- 2. pass-through image ----------
ART_IMG='{"kind":"image","ref":"ghcr.io/x/y:latest","digest":"sha256:'"$(printf 'd%.0s' {1..64})"'","status":"found","pipeline":"'"$PIPELINE"'","run_id":"'"$RUN_ID"'"}'
run_build EVENT_HUB_ARTIFACT="$ART_IMG"
expect_rc "pass-through" 0
if printf '%s' "$(cat "$OUT")" | jq -e '.kind=="image" and .ref=="ghcr.io/x/y:latest"' >/dev/null; then
  ok "pass-through: image artifact emitted"
else
  fail "pass-through: bad stdout $(cat "$OUT")"
fi

# ---------- 3. source success with path ----------
rm -rf "$SRC_PATH"; mkdir -p "$SRC_PATH"
ART_SRC='{"kind":"source","ref":"'"$URL"'","commit":"'"$SHA"'","path":"'"$SRC_PATH"'","status":"found","pipeline":"'"$PIPELINE"'","run_id":"'"$RUN_ID"'"}'
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG"
expect_rc "success-path" 0
if printf '%s' "$(cat "$OUT")" | jq -e --arg tag "$TAG" --arg id "$IMAGE_ID" '.kind=="image" and .ref==$tag and .digest==$id' >/dev/null; then
  ok "success-path: image artifact emitted"
else
  fail "success-path: bad stdout $(cat "$OUT")"
fi
if grep -Fq -- "build -t $TAG" "$STATE/docker-argv.log"; then
  ok "success-path: docker build uses BUILD_TAG"
else
  fail "success-path: build argv missing tag"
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

# ---------- 10. publish off by default ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG"
expect_rc "publish-off" 0
if grep -Fq -- "push " "$STATE/docker-argv.log"; then
  fail "publish-off: docker push nao deveria aparecer"
else
  ok "publish-off: sem push"
fi

# ---------- 11. publish on without token skips with local artifact ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  PIPELINE_PUBLISH=1 PIPELINE_PUBLISH_TAG="ghcr.io/ravileal/anideck-api:local"
expect_rc "publish-no-token" 0
if printf '%s' "$(cat "$OUT")" | jq -e --arg tag "$TAG" --arg id "$IMAGE_ID" '.ref==$tag and .digest==$id' >/dev/null; then
  ok "publish-no-token: artefato local mantido"
else
  fail "publish-no-token: artefato inesperado $(cat "$OUT")"
fi
if grep -Fq -- "push " "$STATE/docker-argv.log"; then
  fail "publish-no-token: push nao deveria aparecer"
else
  ok "publish-no-token: sem push"
fi

# ---------- 12. publish on with token pushes remote tag ----------
PUB_TAG="ghcr.io/ravileal/anideck-api:local"
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  PIPELINE_PUBLISH=1 PIPELINE_PUBLISH_TAG="$PUB_TAG" GHCR_TOKEN="fake-token-for-test"
expect_rc "publish-ok" 0
if grep -Fq -- "login ghcr.io -u ravileal" "$STATE/docker-argv.log" && grep -Fq -- "push $PUB_TAG" "$STATE/docker-argv.log"; then
  ok "publish-ok: login+push do tag publicado"
else
  fail "publish-ok: login/push ausentes: $(cat "$STATE/docker-argv.log")"
fi
if printf '%s' "$(cat "$OUT")" | jq -e --arg ref "$PUB_TAG" '.ref==$ref and (.digest | startswith("sha256:eeee"))' >/dev/null; then
  ok "publish-ok: artefato aponta para digest remoto"
else
  fail "publish-ok: artefato inesperado $(cat "$OUT")"
fi

# ---------- 13. publish push failure fails the stage ----------
run_build EVENT_HUB_ARTIFACT="$ART_SRC" BUILD_CONTEXT=. BUILD_DOCKERFILE="$DOCKERFILE" BUILD_TAG="$TAG" \
  PIPELINE_PUBLISH=1 PIPELINE_PUBLISH_TAG="$PUB_TAG" GHCR_TOKEN="fake-token-for-test" fail-push
expect_rc "publish-fail" 1
expect_empty_stdout "publish-fail"

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1