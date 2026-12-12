#!/bin/bash
# ============================================================
# pipeline-verify-stack.sh — hub-executor command (pipeline stage)
#
# Verifies the health of the stack at the end of the setup-apply pipeline:
# every expected container must be running and every health/ingress URL must
# answer. Each check prints one clear line (healthy, or FAIL with the reason);
# all checks always run, so a dead service never hides the state of the rest.
#
# Env (never hardcoded; defaults are the anime2 stack):
#   STACK_DIR        (default /opt/stacks/anime2) stack directory on the host
#   DEPLOY_PROJECT   (default anime2) compose project / container prefix
#   PIPELINE_DOCKER  (default docker) docker CLI/stand-in
#   PIPELINE_CURL    (default curl) curl CLI/stand-in
#   VERIFY_CONTAINERS (default "<project>-hub <project>-anideck
#                      <project>-player <project>-translator <project>-nginx
#                      <project>-transmission <project>-anime-db";
#                      empty disables the container checks)
#   VERIFY_HUB_HEALTH_URL      (default http://<project>-hub:8095/health)
#   VERIFY_ANIDECK_HEALTH_URL  (default http://<project>-anideck:8481/health)
#   VERIFY_PLAYER_HEALTH_URL   (default http://<project>-player:8080/api/health)
#   VERIFY_INGRESS_URL         (default http://127.0.0.1:$VERIFY_INGRESS_PORT/)
#   VERIFY_INGRESS_ALT_URL     (default http://127.0.0.1:$VERIFY_INGRESS_ALT_PORT/)
#   VERIFY_INGRESS_PORT        (default 8090) published nginx port (anime2)
#   VERIFY_INGRESS_ALT_PORT    (default 32562) published nginx alt port (anime2)
#   VERIFY_TIMEOUT   (default 5) per-attempt curl --max-time, seconds
#   VERIFY_TRIES     (default 3) attempts per URL check
#   VERIFY_DELAY     (default 2) seconds between URL attempts
#   An empty URL variable disables that HTTP check.
#
# Exit codes:
#   0   every configured check healthy
#   1   at least one check failed (each failure is named on its own line)
#   64  nothing configured to verify
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "verify-stack: $*" >&2; }

DOCKER="${PIPELINE_DOCKER:-docker}"
CURL="${PIPELINE_CURL:-curl}"
STACK_DIR="${STACK_DIR:-/opt/stacks/anime2}"
PROJECT="${DEPLOY_PROJECT:-anime2}"
TIMEOUT="${VERIFY_TIMEOUT:-5}"
TRIES="${VERIFY_TRIES:-3}"
DELAY="${VERIFY_DELAY:-2}"

# ${VAR-default} (not :-) on purpose: an explicitly empty value disables the check.
CONTAINERS="${VERIFY_CONTAINERS-$PROJECT-hub $PROJECT-anideck $PROJECT-player $PROJECT-translator $PROJECT-nginx $PROJECT-transmission $PROJECT-anime-db}"
HUB_URL="${VERIFY_HUB_HEALTH_URL-http://$PROJECT-hub:8095/health}"
ANIDECK_URL="${VERIFY_ANIDECK_HEALTH_URL-http://$PROJECT-anideck:8481/health}"
PLAYER_URL="${VERIFY_PLAYER_HEALTH_URL-http://$PROJECT-player:8080/api/health}"
INGRESS_URL="${VERIFY_INGRESS_URL-http://127.0.0.1:${VERIFY_INGRESS_PORT:-8090}/}"
INGRESS_ALT_URL="${VERIFY_INGRESS_ALT_URL-http://127.0.0.1:${VERIFY_INGRESS_ALT_PORT:-32562}/}"

CHECKS=0
FAILURES=0

service_of() { # <container> -> service name without the project prefix
  case "$1" in
    "$PROJECT"-*) printf '%s\n' "${1#"$PROJECT"-}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

check_container() { # <container>
  local container="$1" svc running
  svc=$(service_of "$container")
  CHECKS=$((CHECKS + 1))
  if ! running=$("$DOCKER" inspect --format '{{.State.Running}}' "$container" 2>/dev/null); then
    log "$svc: FAIL (container $container not found or docker unavailable)"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [ "$running" = "true" ]; then
    log "$svc: healthy (container $container running, stack $STACK_DIR)"
  else
    log "$svc: FAIL (container $container not running: ${running:-empty})"
    FAILURES=$((FAILURES + 1))
  fi
}

check_url() { # <name> <url>
  local name="$1" url="$2" attempt=1
  [ -n "$url" ] || return 0
  CHECKS=$((CHECKS + 1))
  while [ "$attempt" -le "$TRIES" ]; do
    if "$CURL" -fsS --max-time "$TIMEOUT" "$url" >/dev/null 2>&1; then
      log "$name: healthy ($url)"
      return 0
    fi
    if [ "$attempt" -lt "$TRIES" ] && [ "$DELAY" != "0" ]; then
      sleep "$DELAY"
    fi
    attempt=$((attempt + 1))
  done
  log "$name: FAIL (no healthy answer from $url after $TRIES attempt(s), timeout ${TIMEOUT}s)"
  FAILURES=$((FAILURES + 1))
}

for _container in $CONTAINERS; do
  check_container "$_container"
done

check_url hub "$HUB_URL"
check_url anideck "$ANIDECK_URL"
check_url player "$PLAYER_URL"
check_url ingress "$INGRESS_URL"
check_url ingress-alt "$INGRESS_ALT_URL"

if [ "$CHECKS" -eq 0 ]; then
  log "nothing to verify (no containers and no URLs configured)"
  exit 64
fi
if [ "$FAILURES" -gt 0 ]; then
  log "FAILED ($FAILURES of $CHECKS checks failed, stack $STACK_DIR)"
  exit 1
fi
log "OK (all $CHECKS checks healthy, stack $STACK_DIR)"
exit 0
