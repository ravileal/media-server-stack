#!/bin/bash
# ============================================================
# pipeline-restart-hub.sh — hub-executor command (pipeline stage)
#
# Recreates the hub container of the anime2 stack from a pipeline stage and
# waits for the (new) hub to answer health. The recreate itself runs in a
# detached sibling container: restarting the hub kills the worker running
# this very pipeline, so the actual `docker compose up` must outlive both the
# stage container and the old hub process. The sibling sleeps briefly, then
# recreates; this stage then polls health until the new hub answers.
#
# Env (never hardcoded):
#   STACK_DIR        (default /opt/stacks/anime2) stack directory on the host
#   DEPLOY_PROJECT   (default anime2) compose project name
#   DEPLOY_FILES     (default the anime2 -f chain, :-separated)
#   HUB_HEALTH_URL   (default http://anime2-hub:8095/health)
#   PIPELINE_DOCKER  (default docker) docker CLI/stand-in
#   RESTART_INITIAL_DELAY (default 8) seconds to wait into the recreate window
#                       before polling health (tests set it to 0)
#   EXPECT_IMAGE     (optional) image ref the hub container must be running;
#                       health alone is not enough (the old hub answers too)
#   HUB_CONTAINER_NAME (default anime2-hub) container to compare EXPECT_IMAGE on
#
# Exit codes:
#   0  hub healthy after the scheduled recreate
#   1  could not schedule the recreate, or health never came back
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
. "$SCRIPT_DIR/pipeline-progress.sh"

progress 1 4 "agendando restart"
DOCKER="${PIPELINE_DOCKER:-docker}"
STACK_DIR="${STACK_DIR:-/opt/stacks/anime2}"
PROJECT="${DEPLOY_PROJECT:-anime2}"
FILES="${DEPLOY_FILES:-docker-compose.yml:docker-compose.headless.yml:docker-compose.hub.yml:docker-compose.anime.yml:docker-compose.ffmpeg.yml:docker-compose.translator.yml:docker-compose.player.yml:docker-compose.nginx-conf.yml}"
HEALTH_URL="${HUB_HEALTH_URL:-http://anime2-hub:8095/health}"
CURL="${PIPELINE_CURL:-curl}"
INITIAL_DELAY="${RESTART_INITIAL_DELAY:-8}"
HEALTH_TRIES="${RESTART_HEALTH_TRIES:-60}"
POLL_DELAY="${RESTART_POLL_DELAY:-2}"

file_args=""
IFS=':' read -r -a _files <<< "$FILES"
for _f in "${_files[@]}"; do
  [ -n "$_f" ] || continue
  file_args="$file_args -f $_f"
done

if ! "$DOCKER" run -d --rm --entrypoint sh \
      -v /var/run/docker.sock:/var/run/docker.sock \
      -v "$STACK_DIR:$STACK_DIR" -w "$STACK_DIR" \
      docker:27-cli -c "sleep 3; docker compose -p $PROJECT --project-directory $STACK_DIR --env-file $STACK_DIR/.env$file_args up -d --no-deps --force-recreate hub" >/dev/null; then
  log "could not schedule the hub recreate"
  exit 1
fi
log "hub recreate scheduled (project $PROJECT, stack $STACK_DIR)"

EXPECTED_ID=""
if [ -n "${EXPECT_IMAGE:-}" ]; then
  EXPECTED_ID=$("$DOCKER" image inspect --format '{{.Id}}' "$EXPECT_IMAGE" 2>/dev/null || true)
  log "expecting container ${HUB_CONTAINER_NAME:-anime2-hub} on image ${EXPECT_IMAGE} (${EXPECTED_ID:-unresolved})"
fi

progress 2 4 "aguardando estabilização"
sleep "$INITIAL_DELAY"
progress 3 4 "verificando saúde"
for _ in $(seq 1 "$HEALTH_TRIES"); do
  if "$CURL" -fsS --max-time 3 "$HEALTH_URL" >/dev/null 2>&1; then
    if [ -n "$EXPECTED_ID" ]; then
      actual=$("$DOCKER" inspect --format '{{.Image}}' "${HUB_CONTAINER_NAME:-anime2-hub}" 2>/dev/null || true)
      if [ "$actual" != "$EXPECTED_ID" ]; then
        sleep "$POLL_DELAY"
        continue
      fi
    fi
    progress 4 4 "confirmando imagem"
    log "hub healthy at $HEALTH_URL"
    exit 0
  fi
  sleep "$POLL_DELAY"
done
log "hub did not become healthy at $HEALTH_URL"
exit 1
