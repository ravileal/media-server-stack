#!/bin/bash
# Contract of pipeline-restart-hub.sh with a fake docker + stub curl:
# scheduling spawns the detached recreator, then health is awaited.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-restart-hub.sh"
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-restart-hub-test.XXXXXX")
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin"
export FAKE_STATE="$STATE"

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
if [ -e "$state/fail-run" ]; then
  echo "fake docker: run failed" >&2
  exit 1
fi
case " $* " in
  *" image inspect "*) cat "$state/expected-id" 2>/dev/null || printf 'sha256:expected\n' ;;
  *" inspect "*) cat "$state/container-image" 2>/dev/null || printf 'sha256:expected\n' ;;
esac
exit 0
EOF
cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
if [ -e "$state/curl-always-fail" ]; then
  exit 7
fi
n=$(cat "$state/curl-count" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s' "$n" >"$state/curl-count"
# Fail the first two polls (recreate window), then answer healthy.
[ "$n" -gt 2 ]
EOF
chmod +x "$STATE/bin/docker" "$STATE/bin/curl"

OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_restart() {
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"
  rm -f "$STATE/fail-run" "$STATE/curl-always-fail" "$STATE/curl-count"
  set +e
  (
    unset PIPELINE_DOCKER PIPELINE_CURL STACK_DIR DEPLOY_PROJECT DEPLOY_FILES HUB_HEALTH_URL \
      RESTART_INITIAL_DELAY RESTART_HEALTH_TRIES RESTART_POLL_DELAY
    for a in "$@"; do
      case "$a" in
        fail-run) touch "$STATE/fail-run" ;;
        curl-fail) touch "$STATE/curl-always-fail" ;;
        *) export "$a" ;;
      esac
    done
    export PATH="$STATE/bin:$PATH"
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_CURL="$STATE/bin/curl"
    export RESTART_INITIAL_DELAY="${RESTART_INITIAL_DELAY:-0}"
    export RESTART_HEALTH_TRIES="${RESTART_HEALTH_TRIES:-10}"
    export RESTART_POLL_DELAY=0
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}

run_restart STACK_DIR="$STATE/stack"
if [ "$RC" = 0 ]; then ok "healthy: exit 0"; else fail "healthy: exit $RC"; fi
if grep -Fq -- "force-recreate hub" "$STATE/docker-argv.log"; then
  ok "healthy: detached recreator scheduled"
else
  fail "healthy: recreator not scheduled"
fi
if grep -Fq "sleep 3" "$STATE/docker-argv.log"; then
  ok "healthy: recreator waits before touching the hub"
else
  fail "healthy: recreator missing stagger"
fi

run_restart STACK_DIR="$STATE/stack" curl-fail
if [ "$RC" = 1 ]; then ok "health-timeout: exit 1"; else fail "health-timeout: exit $RC"; fi

printf 'sha256:expected\n' >"$STATE/expected-id"
printf 'sha256:expected\n' >"$STATE/container-image"
run_restart STACK_DIR="$STATE/stack" EXPECT_IMAGE="event-hub:local"
if [ "$RC" = 0 ]; then ok "expect-match: exit 0"; else fail "expect-match: exit $RC"; fi

printf 'sha256:other\n' >"$STATE/container-image"
run_restart STACK_DIR="$STATE/stack" EXPECT_IMAGE="event-hub:local" RESTART_HEALTH_TRIES=3
if [ "$RC" = 1 ]; then ok "expect-mismatch: exit 1 (old hub not accepted)"; else fail "expect-mismatch: exit $RC"; fi

run_restart STACK_DIR="$STATE/stack" fail-run
if [ "$RC" = 1 ]; then ok "schedule-fail: exit 1"; else fail "schedule-fail: exit $RC"; fi

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
