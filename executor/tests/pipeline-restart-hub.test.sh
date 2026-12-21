#!/bin/bash
# Contract of pipeline-restart-hub.sh:
#   - production self-deploy delegates to hub-deploy.sh gate -> snapshot -> apply
#     with the immutable release ref/version propagated, and refuses :local /
#     :latest / mutable aliases before touching anything;
#   - hub-deploy exit codes propagate (10/11/12/13/1/64);
#   - PIPELINE_RESTART_LEGACY=1 keeps the detached recreate path for local/test
#     only, polling /ready and checking /ready + /health version and identity.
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
if [ -e "$state/fail-run" ] && [ "${1:-}" = "run" ]; then
  echo "fake docker: run failed" >&2
  exit 1
fi
case "${1:-}" in
  image) cat "$state/expected-id" 2>/dev/null || printf 'sha256:expected\n' ;;
  inspect) cat "$state/container-image" 2>/dev/null || printf 'sha256:expected\n' ;;
esac
exit 0
EOF
cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/curl-argv.log"
url="${!#}"
if [ -f "$state/curl-fail-count" ]; then
  n="$(cat "$state/curl-fail-count")"
  if [ "$n" -gt 0 ]; then
    printf '%s\n' "$((n - 1))" >"$state/curl-fail-count"
    exit 7
  fi
fi
if [ -e "$state/curl-always-fail" ]; then exit 7; fi
case "$url" in
  */ready)
    [ -f "$state/ready-body" ] && cat "$state/ready-body" || printf '{"ready":true,"version":"1.2.3"}\n'
    ;;
  */health)
    [ -f "$state/health-body" ] && cat "$state/health-body" || printf '{"ok":true,"version":"1.2.3"}\n'
    ;;
  *) printf '{}\n' ;;
esac
exit 0
EOF
cat >"$STATE/hub-deploy-stub.sh" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
phase="${1:-}"; inst="${2:-}"
{
  printf 'call phase=%s inst=%s prec=%s image=%s version=%s stack=%s project=%s files=%s container=%s url=%s\n' \
    "$phase" "$inst" "${HUB_DEPLOY_PRECONDITIONED:-0}" "${HUB_DEPLOY_EXPECT_IMAGE:-}" \
    "${HUB_DEPLOY_EXPECT_VERSION:-}" "${HUB_DEPLOY_ANIME2_STACK_DIR:-}" \
    "${HUB_DEPLOY_ANIME2_PROJECT:-}" "${HUB_DEPLOY_ANIME2_COMPOSE_FILES:-}" \
    "${HUB_DEPLOY_ANIME2_CONTAINER:-}" "${HUB_DEPLOY_ANIME2_URL:-}"
} >>"$state/hub-deploy-calls.log"
case "$phase" in
  gate)
    if [ -e "$state/fail-gate" ]; then exit 10; fi
    ;;
  snapshot)
    if [ -e "$state/fail-snapshot" ]; then exit 1; fi
    ;;
  apply)
    if [ -e "$state/fail-apply" ]; then exit "${FAIL_APPLY_RC:-12}"; fi
    ;;
esac
exit 0
EOF
chmod +x "$STATE/bin/docker" "$STATE/bin/curl" "$STATE/hub-deploy-stub.sh"

OUT="$STATE/out"; ERR="$STATE/err"; RC=0
fresh_state() {
  rm -f "$STATE/fail-run" "$STATE/fail-gate" "$STATE/fail-snapshot" "$STATE/fail-apply" \
    "$STATE/curl-always-fail" "$STATE/curl-fail-count" "$STATE/ready-body" "$STATE/health-body" \
    "$STATE/curl-argv.log" "$STATE/docker-argv.log" "$STATE/hub-deploy-calls.log"
  printf 'sha256:expected\n' >"$STATE/expected-id"
  printf 'sha256:expected\n' >"$STATE/container-image"
}
run_restart() {
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/curl-argv.log"
  : >"$STATE/hub-deploy-calls.log"
  set +e
  (
    unset PIPELINE_DOCKER PIPELINE_CURL STACK_DIR DEPLOY_PROJECT DEPLOY_FILES \
      HUB_HEALTH_URL HUB_READY_URL HUB_EXPECT_VERSION EXPECT_IMAGE HUB_CONTAINER_NAME \
      RESTART_INITIAL_DELAY RESTART_HEALTH_TRIES RESTART_POLL_DELAY \
      HUB_DEPLOY_SCRIPT HUB_DEPLOY_INSTANCE PIPELINE_RESTART_LEGACY \
      HUB_DEPLOY_EXPECT_IMAGE HUB_DEPLOY_EXPECT_VERSION HUB_DEPLOY_PRECONDITIONED \
      HUB_DEPLOY_ANIME2_STACK_DIR HUB_DEPLOY_ANIME2_PROJECT HUB_DEPLOY_ANIME2_COMPOSE_FILES \
      HUB_DEPLOY_ANIME2_CONTAINER HUB_DEPLOY_ANIME2_URL
    export PATH="$STATE/bin:$PATH"
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_CURL="$STATE/bin/curl"
    export HUB_DEPLOY_SCRIPT="$STATE/hub-deploy-stub.sh"
    for a in "$@"; do export "$a"; done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}

expect_rc() { if [ "$RC" = "$2" ]; then ok "$1: exit $2"; else fail "$1: exit $RC (wanted $2: $(tr '\n' '|' <"$ERR"))"; fi; }
expect_contains() { if grep -Fq -- "$2" "$1"; then ok "$3"; else fail "$3 (missing '$2' in $1)"; fi; }
expect_not_contains() { if grep -Fq -- "$2" "$1"; then fail "$3 (unexpected '$2')"; else ok "$3"; fi; }

# ---------- production self-deploy: gate -> snapshot -> apply ----------
fresh_state
DIGEST="sha256:$(printf 'a%.0s' {1..64})"
run_restart \
  EXPECT_IMAGE="ghcr.io/ravileal/nervature@$DIGEST" \
  HUB_EXPECT_VERSION="2.0.0" \
  STACK_DIR="$STATE/stack" DEPLOY_PROJECT="anime2" \
  DEPLOY_FILES="docker-compose.yml:docker-compose.hub.yml" \
  HUB_CONTAINER_NAME="anime2-hub" \
  HUB_HEALTH_URL="http://hub.example:8095/health"
expect_rc "prod-ok" 0
if [ -s "$OUT" ]; then fail "prod-ok: stdout not empty"; else ok "prod-ok: stdout reserved/empty"; fi
if [ "$(awk '{print $2}' "$STATE/hub-deploy-calls.log" | tr '\n' ' ')" = "phase=gate phase=snapshot phase=apply " ]; then
  ok "prod-ok: calls hub-deploy gate -> snapshot -> apply in order"
else
  fail "prod-ok: calls were $(tr '\n' '|' <"$STATE/hub-deploy-calls.log")"
fi
if grep -Fq "call phase=gate inst=anime2 prec=0 image=ghcr.io/ravileal/nervature@$DIGEST version=2.0.0 stack=$STATE/stack project=anime2 files=docker-compose.yml:docker-compose.hub.yml container=anime2-hub url=http://hub.example:8095" "$STATE/hub-deploy-calls.log"; then
  ok "prod-ok: coords/env propagated to hub-deploy"
else
  fail "prod-ok: unexpected stub call: $(tr '\n' '|' <"$STATE/hub-deploy-calls.log")"
fi
if grep -Fq "call phase=apply inst=anime2 prec=1 " "$STATE/hub-deploy-calls.log"; then
  ok "prod-ok: apply marked preconditioned (no duplicate snapshot)"
else
  fail "prod-ok: apply not preconditioned"
fi
if [ -s "$STATE/docker-argv.log" ]; then fail "prod-ok: legacy docker path ran"; else ok "prod-ok: legacy detached recreate not used"; fi
if [ "$(grep -c '^PROGRESS [1-4]/4 ' "$ERR")" = "4" ]; then ok "prod-ok: 4 progress markers"; else fail "prod-ok: progress markers $(grep -c '^PROGRESS ' "$ERR")"; fi
expect_contains "$ERR" "self-deploy ok via hub-deploy" "prod-ok: success log"

# digest ref accepted without version expectation
fresh_state
run_restart EXPECT_IMAGE="ghcr.io/ravileal/nervature@$DIGEST" STACK_DIR="$STATE/stack"
expect_rc "prod-digest-no-version" 0
if [ "$(grep -c 'call phase=' "$STATE/hub-deploy-calls.log")" = "3" ]; then ok "prod-digest-no-version: 3 phases"; else fail "prod-digest-no-version: phase count"; fi

# ---------- production refusals before touching anything ----------
fresh_state
run_restart EXPECT_IMAGE="event-hub:local" STACK_DIR="$STATE/stack"
expect_rc "prod-local-refused" 64
expect_contains "$ERR" "release-ref-refused" "prod-local-refused: named refusal"
expect_contains "$ERR" ":local" "prod-local-refused: names :local"
if [ -s "$STATE/hub-deploy-calls.log" ]; then fail "prod-local-refused: hub-deploy called"; else ok "prod-local-refused: hub-deploy untouched"; fi
if [ -s "$STATE/docker-argv.log" ]; then fail "prod-local-refused: docker called"; else ok "prod-local-refused: docker untouched"; fi

fresh_state
run_restart EXPECT_IMAGE="event-hub:latest" STACK_DIR="$STATE/stack"
expect_rc "prod-latest-refused" 64
if [ -s "$STATE/hub-deploy-calls.log" ]; then fail "prod-latest-refused: hub-deploy called"; else ok "prod-latest-refused: hub-deploy untouched"; fi

fresh_state
run_restart EXPECT_IMAGE="event-hub:v1.2" STACK_DIR="$STATE/stack"
expect_rc "prod-alias-refused" 64
if [ -s "$STATE/hub-deploy-calls.log" ]; then fail "prod-alias-refused: hub-deploy called"; else ok "prod-alias-refused: hub-deploy untouched"; fi

fresh_state
run_restart STACK_DIR="$STATE/stack"
expect_rc "prod-missing-ref" 64
expect_contains "$ERR" "EXPECT_IMAGE" "prod-missing-ref: names EXPECT_IMAGE"
if [ -s "$STATE/hub-deploy-calls.log" ]; then fail "prod-missing-ref: hub-deploy called"; else ok "prod-missing-ref: hub-deploy untouched"; fi

# ---------- failure codes propagate; later phases never run ----------
fresh_state
touch "$STATE/fail-gate"
run_restart EXPECT_IMAGE="event-hub:v1.2.3" STACK_DIR="$STATE/stack"
expect_rc "prod-gate-defer" 10
if [ "$(grep -c 'call phase=' "$STATE/hub-deploy-calls.log")" = "1" ] && grep -Fq "phase=gate" "$STATE/hub-deploy-calls.log"; then
  ok "prod-gate-defer: snapshot/apply not called"
else
  fail "prod-gate-defer: calls $(tr '\n' '|' <"$STATE/hub-deploy-calls.log")"
fi

fresh_state
touch "$STATE/fail-snapshot"
run_restart EXPECT_IMAGE="event-hub:v1.2.3" STACK_DIR="$STATE/stack"
expect_rc "prod-snapshot-fail" 1
if grep -Fq "phase=apply" "$STATE/hub-deploy-calls.log"; then fail "prod-snapshot-fail: apply ran"; else ok "prod-snapshot-fail: apply never ran"; fi

fresh_state
touch "$STATE/fail-apply"
run_restart EXPECT_IMAGE="event-hub:v1.2.3" STACK_DIR="$STATE/stack"
expect_rc "prod-apply-rollback12" 12
expect_contains "$ERR" "hub-deploy apply failed (exit 12)" "prod-apply-rollback12: reports rollback code"

fresh_state
touch "$STATE/fail-apply"
run_restart EXPECT_IMAGE="event-hub:v1.2.3" STACK_DIR="$STATE/stack" FAIL_APPLY_RC=13
expect_rc "prod-apply-rollback-failed13" 13

# ---------- legacy local/test path ----------
fresh_state
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:v1.2.3" HUB_EXPECT_VERSION="1.2.3"
expect_rc "legacy-healthy" 0
expect_contains "$STATE/docker-argv.log" "force-recreate hub" "legacy-healthy: detached recreator scheduled"
expect_contains "$STATE/docker-argv.log" "sleep 3" "legacy-healthy: recreator staggers before touching hub"
expect_contains "$STATE/curl-argv.log" "/ready" "legacy-healthy: /ready polled"
expect_contains "$STATE/curl-argv.log" "/health" "legacy-healthy: /health version polled"
expect_contains "$ERR" "hub healthy at" "legacy-healthy: healthy logged"
if [ -s "$STATE/hub-deploy-calls.log" ]; then fail "legacy-healthy: hub-deploy called in legacy"; else ok "legacy-healthy: hub-deploy not used"; fi

fresh_state
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:v1.2.3" HUB_EXPECT_VERSION="1.2.3" \
  RESTART_HEALTH_TRIES=2 RESTART_POLL_DELAY=0
expect_rc "legacy-ok2" 0

fresh_state
printf '{"ready":true,"version":"1.2.2"}\n' >"$STATE/ready-body"
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:v1.2.3" HUB_EXPECT_VERSION="1.2.3" \
  RESTART_HEALTH_TRIES=2 RESTART_POLL_DELAY=0
expect_rc "legacy-ready-version-mismatch" 1
expect_contains "$ERR" "ready version mismatch" "legacy-ready-version-mismatch: named reason"

fresh_state
printf '{"ready":true,"version":"1.2.3"}\n' >"$STATE/ready-body"
printf '{"ok":true,"version":"1.2.2"}\n' >"$STATE/health-body"
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:v1.2.3" HUB_EXPECT_VERSION="1.2.3" \
  RESTART_HEALTH_TRIES=2 RESTART_POLL_DELAY=0
expect_rc "legacy-health-version-mismatch" 1
expect_contains "$ERR" "health version mismatch" "legacy-health-version-mismatch: named reason"

fresh_state
printf 'sha256:other\n' >"$STATE/container-image"
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:v1.2.3" HUB_EXPECT_VERSION="1.2.3" \
  RESTART_HEALTH_TRIES=2 RESTART_POLL_DELAY=0
expect_rc "legacy-image-mismatch" 1
expect_contains "$ERR" "container image mismatch" "legacy-image-mismatch: named reason"

fresh_state
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:local"
expect_rc "legacy-local-refused" 64
expect_contains "$ERR" "release-ref-refused" "legacy-local-refused: named refusal"
if [ -s "$STATE/docker-argv.log" ]; then fail "legacy-local-refused: docker called"; else ok "legacy-local-refused: docker untouched"; fi

fresh_state
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack"
expect_rc "legacy-no-expect-ok" 0

fresh_state
touch "$STATE/fail-run"
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:v1.2.3"
expect_rc "legacy-schedule-fail" 1

fresh_state
touch "$STATE/curl-always-fail"
run_restart PIPELINE_RESTART_LEGACY=1 STACK_DIR="$STATE/stack" \
  EXPECT_IMAGE="event-hub:v1.2.3" RESTART_HEALTH_TRIES=2 RESTART_POLL_DELAY=0
expect_rc "legacy-health-timeout" 1

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
