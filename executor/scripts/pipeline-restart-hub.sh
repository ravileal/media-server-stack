#!/bin/bash
# ============================================================
# pipeline-restart-hub.sh — hub-executor command (pipeline stage)
#
# Self-deploy of the hub. Production path delegates to hub-deploy.sh with the
# declared order gate -> snapshot -> apply, so the swap goes through the idle +
# drift gate, a DB snapshot with sha256 sidecar, the detached sibling recreate,
# the /ready + identity (+ version) after-gate and rollback 12/13. The target
# release ref must be immutable (digest or exact version tag); a mutable
# `:local`/`:latest` tag is refused before anything is touched.
#
# PIPELINE_RESTART_LEGACY=1 keeps the old detached recreate path for local/test
# contexts only; it still rejects mutable release refs, polls /ready and checks
# the version reported by /ready and /health when HUB_EXPECT_VERSION is set.
#
# Env (never hardcoded):
#   STACK_DIR        (default /opt/stacks/anime2) stack directory on the host
#   DEPLOY_PROJECT   (default anime2) compose project name
#   DEPLOY_FILES     (default the anime2 -f chain, :-separated)
#   HUB_HEALTH_URL   (default http://anime2-hub:8095/health)
#   HUB_READY_URL    (default derived from HUB_HEALTH_URL: .../ready)
#   HUB_EXPECT_VERSION expected hub version reported by /ready + /health
#   EXPECT_IMAGE     (required in self-deploy) immutable image ref/digest
#   HUB_CONTAINER_NAME (default anime2-hub) container to compare EXPECT_IMAGE on
#   PIPELINE_DOCKER  (default docker) docker CLI/stand-in
#   PIPELINE_CURL    (default curl) curl CLI/stand-in
#   HUB_DEPLOY_SCRIPT (default $SCRIPT_DIR/hub-deploy.sh)
#   HUB_DEPLOY_INSTANCE (default anime2) hub-deploy instance for self-deploy
#   PIPELINE_RESTART_LEGACY (default 0; 1 = local/test detached path only)
#   RESTART_INITIAL_DELAY (default 8) legacy only
#   RESTART_HEALTH_TRIES / RESTART_POLL_DELAY legacy only
#
# Exit codes:
#   0  hub healthy after deploy
#   64 invalid/rejected release ref or missing required input (nothing touched)
#   other hub-deploy phase codes propagated in self-deploy (1/10/11/12/13)
#   1  legacy: could not schedule recreate or health never came back
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "restart-hub: $*" >&2; }

# Single owner of the PROGRESS format; stdout stays reserved for the artifact.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "restart-hub: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
if [ ! -f "$SCRIPT_DIR/lib/ref-guard.sh" ]; then
  echo "restart-hub: missing helper $SCRIPT_DIR/lib/ref-guard.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"
. "$SCRIPT_DIR/lib/ref-guard.sh"

# Four phase markers total in source (1..4), shared by the production
# self-deploy path and the legacy local/test path.
phase1() {
  progress 1 4 "validando release"
}
phase2() {
  progress 2 4 "preparando deploy"
}
phase3() {
  progress 3 4 "aplicando"
}
phase4() {
  progress 4 4 "confirmando"
}

DOCKER="${PIPELINE_DOCKER:-docker}"
CURL="${PIPELINE_CURL:-curl}"
STACK_DIR="${STACK_DIR:-/opt/stacks/anime2}"
PROJECT="${DEPLOY_PROJECT:-anime2}"
FILES="${DEPLOY_FILES:-docker-compose.yml:docker-compose.headless.yml:docker-compose.hub.yml:docker-compose.anime.yml:docker-compose.ffmpeg.yml:docker-compose.translator.yml:docker-compose.player.yml:docker-compose.nginx-conf.yml}"
HEALTH_URL="${HUB_HEALTH_URL:-http://anime2-hub:8095/health}"
READY_URL="${HUB_READY_URL:-${HEALTH_URL%/health}/ready}"
EXPECT_VERSION="${HUB_EXPECT_VERSION:-${PIPELINE_RELEASE_VERSION:-}}"
INITIAL_DELAY="${RESTART_INITIAL_DELAY:-8}"
HEALTH_TRIES="${RESTART_HEALTH_TRIES:-60}"
POLL_DELAY="${RESTART_POLL_DELAY:-2}"
HUB_DEPLOY_SCRIPT="${HUB_DEPLOY_SCRIPT:-$SCRIPT_DIR/hub-deploy.sh}"
HUB_DEPLOY_INSTANCE="${HUB_DEPLOY_INSTANCE:-anime2}"
LEGACY="${PIPELINE_RESTART_LEGACY:-0}"

phase1
if [ -n "${EXPECT_IMAGE:-}" ] && ! ref_guard_is_release_ref "$EXPECT_IMAGE"; then
  log "release-ref-refused: EXPECT_IMAGE='$EXPECT_IMAGE' is not immutable (digest or exact version tag; :local/:latest rejected); nothing touched"
  exit 64
fi

if [ "$LEGACY" != "1" ]; then
  if [ -z "${EXPECT_IMAGE:-}" ]; then
    log "EXPECT_IMAGE (immutable ref or digest) is required for self-deploy; nothing touched"
    exit 64
  fi
  if [ ! -f "$HUB_DEPLOY_SCRIPT" ]; then
    log "missing hub-deploy script: $HUB_DEPLOY_SCRIPT"
    exit 1
  fi
  # Map the pipeline's hub coordinates onto the hub-deploy instance.
  export HUB_DEPLOY_ANIME2_STACK_DIR="${HUB_DEPLOY_ANIME2_STACK_DIR:-$STACK_DIR}"
  export HUB_DEPLOY_ANIME2_PROJECT="${HUB_DEPLOY_ANIME2_PROJECT:-$PROJECT}"
  export HUB_DEPLOY_ANIME2_COMPOSE_FILES="${HUB_DEPLOY_ANIME2_COMPOSE_FILES:-$FILES}"
  export HUB_DEPLOY_ANIME2_CONTAINER="${HUB_DEPLOY_ANIME2_CONTAINER:-${HUB_CONTAINER_NAME:-anime2-hub}}"
  export HUB_DEPLOY_ANIME2_URL="${HUB_DEPLOY_ANIME2_URL:-${READY_URL%/ready}}"
  export HUB_DEPLOY_EXPECT_IMAGE="$EXPECT_IMAGE"
  if [ -n "$EXPECT_VERSION" ]; then
    export HUB_DEPLOY_EXPECT_VERSION="$EXPECT_VERSION"
  fi

  phase2
  rc=0
  bash "$HUB_DEPLOY_SCRIPT" gate "$HUB_DEPLOY_INSTANCE" || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "hub-deploy gate refused (exit $rc); nothing touched"
    exit "$rc"
  fi

  phase3
  rc=0
  bash "$HUB_DEPLOY_SCRIPT" snapshot "$HUB_DEPLOY_INSTANCE" || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "hub-deploy snapshot failed (exit $rc); nothing swapped"
    exit "$rc"
  fi

  phase4
  rc=0
  HUB_DEPLOY_PRECONDITIONED=1 bash "$HUB_DEPLOY_SCRIPT" apply "$HUB_DEPLOY_INSTANCE" || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "hub-deploy apply failed (exit $rc)"
    exit "$rc"
  fi
  log "self-deploy ok via hub-deploy gate -> snapshot -> apply (instance $HUB_DEPLOY_INSTANCE, image $EXPECT_IMAGE)"
  exit 0
fi

# ------------------------- legacy local/test path ---------------------------
file_args=""
IFS=':' read -r -a _files <<< "$FILES"
for _f in "${_files[@]}"; do
  [ -n "$_f" ] || continue
  file_args="$file_args -f $_f"
done

phase2
if ! "$DOCKER" run -d --rm --entrypoint sh \
      -v /var/run/docker.sock:/var/run/docker.sock \
      -v "$STACK_DIR:$STACK_DIR" -w "$STACK_DIR" \
      docker:27-cli -c "sleep 3; docker compose -p $PROJECT --project-directory $STACK_DIR --env-file $STACK_DIR/.env$file_args up -d --no-deps --force-recreate hub" >/dev/null; then
  log "could not schedule the hub recreate"
  exit 1
fi
log "hub recreate scheduled (project $PROJECT, stack $STACK_DIR; legacy local/test path)"

EXPECTED_ID=""
if [ -n "${EXPECT_IMAGE:-}" ]; then
  EXPECTED_ID=$("$DOCKER" image inspect --format '{{.Id}}' "$EXPECT_IMAGE" 2>/dev/null || true)
  log "expecting container ${HUB_CONTAINER_NAME:-anime2-hub} on image ${EXPECT_IMAGE} (${EXPECTED_ID:-unresolved})"
fi

phase3
sleep "$INITIAL_DELAY"
phase4
last_reason=""
for _ in $(seq 1 "$HEALTH_TRIES"); do
  ready_ok=0
  reason=""
  ready_body=""
  if ready_body="$("$CURL" -fsS --max-time 3 "$READY_URL" 2>/dev/null)"; then
    ready_ok=1
    if [ -n "$EXPECT_VERSION" ]; then
      if ! printf '%s' "$ready_body" | jq -e --arg v "$EXPECT_VERSION" \
        '(.ready == true) and (((.version // "") | tostring) == $v)' >/dev/null 2>&1; then
        ready_ok=0
        reason="ready version mismatch (expected $EXPECT_VERSION)"
      else
        health_body="$("$CURL" -fsS --max-time 3 "$HEALTH_URL" 2>/dev/null || true)"
        if ! printf '%s' "$health_body" | jq -e --arg v "$EXPECT_VERSION" \
          '(.ok == true) and (((.version // "") | tostring) == $v)' >/dev/null 2>&1; then
          ready_ok=0
          reason="health version mismatch (expected $EXPECT_VERSION)"
        fi
      fi
    fi
  else
    reason="ready not reachable"
  fi
  if [ "$ready_ok" -eq 1 ] && [ -n "$EXPECTED_ID" ]; then
    actual=$("$DOCKER" inspect --format '{{.Image}}' "${HUB_CONTAINER_NAME:-anime2-hub}" 2>/dev/null || true)
    if [ "$actual" != "$EXPECTED_ID" ]; then
      ready_ok=0
      reason="container image mismatch (got ${actual:-<missing>}, expected $EXPECTED_ID)"
    fi
  fi
  if [ "$ready_ok" -eq 1 ]; then
    log "hub healthy at $READY_URL${EXPECT_VERSION:+ version=$EXPECT_VERSION}"
    exit 0
  fi
  if [ -n "$reason" ] && [ "$reason" != "$last_reason" ]; then
    log "waiting: $reason"
    last_reason="$reason"
  fi
  sleep "$POLL_DELAY"
done
log "hub did not become healthy at $READY_URL"
exit 1
