#!/bin/bash
# Contract of pipeline-sync-stack.sh with fake git/docker and a stub restart:
# clone -> sync files -> render -> rebuild executor image -> restart script.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-sync-stack.sh"
RUN_ID="evt-sync-1"
URL="https://github.com/ravileal/media-server-stack.git"
SHA=$(printf 'a%.0s' {1..40})
ART_SRC=$(jq -nc --arg run_id "$RUN_ID" --arg url "$URL" --arg sha "$SHA" \
  '{kind:"source", ref:$url, commit:$sha, run_id:$run_id, pipeline:"media-stack"}')
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-sync-stack-test.XXXXXX")
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin"
export FAKE_STATE="$STATE"

cat >"$STATE/bin/git" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/git-argv.log"
if [ "${1:-}" = "clone" ]; then
  if [ -e "$state/fail-clone" ]; then
    echo "fake git: clone failed" >&2
    exit 1
  fi
  dest="${!#}"
  mkdir -p "$dest/executor/scripts/lib" "$dest/scripts"
  printf 'synced-script\n' >"$dest/executor/scripts/newcmd.sh"
  printf 'package-script\n' >"$dest/executor/scripts/pipeline-package-build.sh"
  printf 'package-lib\n' >"$dest/executor/scripts/lib/pipeline-package-lib.sh"
  printf 'executor-dockerfile\n' >"$dest/executor/Dockerfile"
  printf 'runner-py\n' >"$dest/executor/runner.py"
  printf 'compose-hub\n' >"$dest/docker-compose.hub.yml"
  printf '{"topics":{}}\n' >"$dest/scripts/events.json"
  cat >"$dest/scripts/events-render.py" <<'PY'
import sys
print("args:" + " ".join(sys.argv[1:]))
with open(sys.argv[2], "w") as f:
    f.write('{"rendered":true}\n')
PY
  exit 0
fi
if [ "${1:-}" = "-C" ]; then
  exit 0
fi
exit 0
EOF
cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
if [ "${1:-}" = "build" ]; then
  echo build >>"$state/calls.log"
  exit 0
fi
exit 0
EOF
cat >"$STATE/restart-stub.sh" <<'EOF'
#!/bin/bash
if [ -z "${EXPECT_IMAGE:-}" ]; then
  echo "restart-stub: missing EXPECT_IMAGE" >&2
  exit 64
fi
echo "restart-called STACK_DIR=${STACK_DIR:-} EXPECT_IMAGE=${EXPECT_IMAGE:-} HUB_EXPECT_VERSION=${HUB_EXPECT_VERSION:-}" >>"$FAKE_STATE/calls.log"
exit 0
EOF
chmod +x "$STATE/bin/git" "$STATE/bin/docker" "$STATE/restart-stub.sh"

STACK="$STATE/stack"
OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_sync() {
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/git-argv.log"; : >"$STATE/calls.log"
  rm -f "$STATE/fail-clone"
  rm -rf "$STACK"
  mkdir -p "$STACK/executor/scripts"
  if [ -f "$STATE/stack-env-override" ]; then
    cp "$STATE/stack-env-override" "$STACK/.env"
  elif [ "${SKIP_DEFAULT_STACK_ENV:-0}" != "1" ]; then
    printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\n' >"$STACK/.env"
  fi
  set +e
  (
    unset EVENT_HUB_ARTIFACT PIPELINE_DOCKER PIPELINE_GIT GITHUB_TOKEN \
      STACK_DIR PIPELINE_RESTART_SCRIPT PIPELINE_SYNC_TMP PIPELINE_EXECUTOR_IMAGE \
      EXPECT_IMAGE HUB_DEPLOY_EXPECT_IMAGE HUB_EXPECT_VERSION
    for a in "$@"; do
      case "$a" in
        fail-clone) touch "$STATE/fail-clone" ;;
        *) export "$a" ;;
      esac
    done
    export PATH="$STATE/bin:$PATH"
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_GIT="$STATE/bin/git"
    export PIPELINE_RESTART_SCRIPT="$STATE/restart-stub.sh"
    export STACK_DIR="$STACK"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}

run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "ok: exit 0"; else fail "ok: exit $RC ($(cat "$ERR"))"; fi
if grep -Fxq "synced-script" "$STACK/executor/scripts/newcmd.sh" 2>/dev/null; then
  ok "ok: executor scripts synced"
else
  fail "ok: scripts not synced"
fi
if grep -Fxq '{"rendered":true}' "$STACK/events.json" 2>/dev/null; then
  ok "ok: events.json rendered into the stack"
else
  fail "ok: rendered events missing"
fi
if grep -Fxq "package-script" "$STACK/executor/scripts/pipeline-package-build.sh" 2>/dev/null; then
  ok "ok: package script synced"
else
  fail "ok: package script missing"
fi
if grep -Fxq "package-lib" "$STACK/executor/scripts/lib/pipeline-package-lib.sh" 2>/dev/null; then
  ok "ok: package lib synced"
else
  fail "ok: package lib missing"
fi
if grep -Fxq "executor-dockerfile" "$STACK/executor/Dockerfile" 2>/dev/null; then
  ok "ok: executor Dockerfile synced"
else
  fail "ok: executor Dockerfile missing"
fi
if grep -Fxq "runner-py" "$STACK/executor/runner.py" 2>/dev/null; then
  ok "ok: executor runner.py synced"
else
  fail "ok: runner.py missing"
fi
if grep -Fq "build" "$STATE/calls.log"; then ok "ok: executor image rebuilt"; else fail "ok: image build missing"; fi
if grep -Fq -- "argv build -t hub-executor:local " "$STATE/docker-argv.log"; then
  ok "ok: executor rebuilt as hub-executor:local"
else
  fail "ok: build tag not hub-executor:local: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq "trace-95538a3" "$STATE/docker-argv.log"; then
  fail "ok: pinned trace-95538a3 tag was targeted"
else
  ok "ok: pinned trace-95538a3 tag untouched"
fi
if grep -Fq "restart-called" "$STATE/calls.log"; then ok "ok: restart script invoked"; else fail "ok: restart not invoked"; fi
if grep -Fq "EXPECT_IMAGE=ghcr.io/ravileal/nervature:1.1.0 HUB_EXPECT_VERSION=1.1.0" "$STATE/calls.log"; then
  ok "ok: EXPECT_IMAGE derived from stack .env HUB_IMAGE and version derived from exact tag"
else
  fail "ok: restart env missing derived EXPECT_IMAGE/HUB_EXPECT_VERSION: $(cat "$STATE/calls.log")"
fi

run_sync
if [ "$RC" = 64 ]; then ok "no-artifact: exit 64"; else fail "no-artifact: exit $RC"; fi

run_sync EVENT_HUB_ARTIFACT="$ART_SRC" fail-clone
if [ "$RC" = 1 ]; then ok "clone-fail: exit 1"; else fail "clone-fail: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "clone-fail: restart ran"; else ok "clone-fail: restart never ran"; fi

run_sync EVENT_HUB_ARTIFACT="$ART_SRC" PIPELINE_EXECUTOR_IMAGE="hub-executor:trace-95538a3"
if [ "$RC" = 64 ]; then ok "pinned-guard: exit 64"; else fail "pinned-guard: exit $RC"; fi
if grep -Fq "refusing to build pinned executor tag" "$ERR"; then
  ok "pinned-guard: refusal named"
else
  fail "pinned-guard: refusal not named ($(tr '\n' '|' <"$ERR"))"
fi
if [ -s "$STATE/docker-argv.log" ]; then
  fail "pinned-guard: docker was invoked"
else
  ok "pinned-guard: docker untouched"
fi
if [ -s "$STATE/git-argv.log" ]; then
  fail "pinned-guard: git clone touched"
else
  ok "pinned-guard: git untouched"
fi

run_sync EVENT_HUB_ARTIFACT="$ART_SRC" PIPELINE_EXECUTOR_IMAGE="hub-executor:trace-95538a3-copy"
if [ "$RC" = 0 ]; then
  ok "custom-tag: non-pinned name allowed"
else
  fail "custom-tag: exit $RC"
fi

# ---------- production restart env guard (EXPECT_IMAGE ref guard) ----------
rm -f "$STATE/stack-env-override"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:latest\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 64 ]; then ok "mutable HUB_IMAGE: exit 64"; else fail "mutable HUB_IMAGE: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "mutable HUB_IMAGE: restart invoked"; else ok "mutable HUB_IMAGE: restart never called"; fi
if grep -Fq "release-ref-refused" "$ERR"; then ok "mutable HUB_IMAGE: refusal named"; else fail "mutable HUB_IMAGE: stderr missing named refusal"; fi

printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:local\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 64 ]; then ok "local HUB_IMAGE: exit 64"; else fail "local HUB_IMAGE: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "local HUB_IMAGE: restart invoked"; else ok "local HUB_IMAGE: restart never called"; fi

rm -f "$STATE/stack-env-override"
SKIP_DEFAULT_STACK_ENV=1 run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 64 ]; then ok "missing HUB_IMAGE: exit 64"; else fail "missing HUB_IMAGE: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "missing HUB_IMAGE: restart invoked"; else ok "missing HUB_IMAGE: restart never called"; fi
if grep -Fq "EXPECT_IMAGE/HUB_IMAGE ausente" "$ERR"; then ok "missing HUB_IMAGE: refusal named"; else fail "missing HUB_IMAGE: stderr missing named refusal"; fi

rm -f "$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC" EXPECT_IMAGE="ghcr.io/ravileal/nervature:v2.0.0"
if [ "$RC" = 0 ]; then ok "explicit EXPECT_IMAGE: exit 0"; else fail "explicit EXPECT_IMAGE: exit $RC"; fi
if grep -Fq "EXPECT_IMAGE=ghcr.io/ravileal/nervature:v2.0.0 HUB_EXPECT_VERSION=2.0.0" "$STATE/calls.log"; then
  ok "explicit EXPECT_IMAGE wins over stack .env and derives version"
else
  fail "explicit EXPECT_IMAGE env not passed: $(cat "$STATE/calls.log")"
fi

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
