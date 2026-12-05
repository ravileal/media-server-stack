#!/bin/bash
# ============================================================
# deploy.sh — hub-executor command (topic deploy.poll)
#
# Updates ONE service of this stack from its already-published image. The
# activity `deploy-poll` publishes `deploy.poll` on an interval; the hub runs
# this command in the disposable executor container, which for subscribers
# that declare `docker: true` gets:
#   - the Docker socket, read-write (so compose can act on the host daemon);
#   - the stack directory, read-only at /stack (the script only reads the
#     compose files and the .env, never writes to the stack).
#
# The compose file LIST comes from the setup, never from this script: the setup builds the same
# `-f` chain the stack itself runs with (base, flavor, anime, hub, proxy, ...) and passes it as
# DEPLOY_FILES. A service declared only in an override (for example docker-compose.anime.yml)
# does not exist in docker-compose.yml, so `ps -q` against the base file alone would come back
# empty and the update would act on the wrong service. Order matters: compose applies the files
# left to right and the LAST override wins, so the list must stay in the setup's order.
#
# Why one service, named, with --no-deps: this is a per-service update, not a
# stack-wide `up`. `up -d` without `--no-deps` would recreate every dependency
# of the service, and without a named service it would touch every container
# of the project. `-p "$DEPLOY_PROJECT"` pins the compose project, so a wrong
# directory can never act on another stack.
#
# Env (never hardcoded):
#   DEPLOY_PROJECT  (required) compose project name (`docker compose -p`)
#   DEPLOY_SERVICE  (required) service to pull and recreate
#   DEPLOY_DIR      (default /stack) stack directory INSIDE the container
#   DEPLOY_FILES    (default "$DEPLOY_DIR/docker-compose.yml") compose files INSIDE the
#                   container, `:`-separated, in the same order the setup passes to compose
#   DEPLOY_REGISTRY      registry host for `docker login` (required with credentials)
#   DEPLOY_REGISTRY_USER registry user; log in only when user AND token are both set
#   DEPLOY_REGISTRY_TOKEN registry token, piped to `docker login --password-stdin`
#
# Registry login is ephemeral by design: the executor container is disposable, so the
# credentials are used once for this pull and die with the container. The token comes
# from the environment and is written to `docker login`'s stdin, never to argv or disk.
#
# Flow (all through the same compose invocation):
#   docker compose -p "$DEPLOY_PROJECT" --project-directory "$DEPLOY_DIR" \
#     -f <entry> [-f <entry> ...] ...
#   1. current container of the service (`ps -q`) and its image id;
#   2. `pull "$DEPLOY_SERVICE"`;
#   3. `up -d --no-deps "$DEPLOY_SERVICE"`;
#   4. new container and its image id;
#   5. compare the two image ids.
#
# Output: log lines go to stderr; stdout ends with exactly one state line:
#   deploy: unchanged            (the service still runs the same image)
#   deploy: recreated <id12>     (the service now runs a new image)
#
# Exit codes:
#   0  success (updated or already current)
#   64 invalid invocation: DEPLOY_PROJECT or DEPLOY_SERVICE missing; nothing touched
#   1  docker/compose failure (pull, up or inspect) — the hub retries
# ============================================================
set -euo pipefail

PROJECT="${DEPLOY_PROJECT:-}"
SERVICE="${DEPLOY_SERVICE:-}"
DIR="${DEPLOY_DIR:-/stack}"

missing=""
if [ -z "$PROJECT" ]; then
  missing="DEPLOY_PROJECT"
fi
if [ -z "$SERVICE" ]; then
  if [ -n "$missing" ]; then
    missing="$missing, DEPLOY_SERVICE"
  else
    missing="DEPLOY_SERVICE"
  fi
fi
if [ -n "$missing" ]; then
  echo "deploy: missing $missing (nothing touched)" >&2
  exit 64
fi

# Every compose call goes through here: one project, one directory, every file the setup used.
# The `-f` order is preserved: compose applies them left to right and the last override wins.
FILES="${DEPLOY_FILES:-$DIR/docker-compose.yml}"
compose_files=()
IFS=':' read -r -a _files <<< "$FILES"
for _f in "${_files[@]}"; do
  if [ -n "$_f" ]; then
    compose_files+=(-f "$_f")
  fi
done
compose() {
  docker compose -p "$PROJECT" --project-directory "$DIR" "${compose_files[@]}" "$@"
}

image_id_of() { # image_id_of <container-id>
  docker inspect --format '{{.Image}}' "$1"
}

short_id() { # short_id <image-id> — strip the sha256: prefix, keep the 12 hex chars
  local id="${1#sha256:}"
  printf '%s' "${id:0:12}"
}

echo "deploy: project=$PROJECT service=$SERVICE dir=$DIR" >&2

before_container="$(compose ps -q "$SERVICE")"
before_image=""
if [ -n "$before_container" ]; then
  before_image="$(image_id_of "$before_container")"
  echo "deploy: current container $before_container image $(short_id "$before_image")" >&2
else
  echo "deploy: service has no current container" >&2
fi

# Log in only when both credential halves exist. The token goes to stdin, so it never
# shows up in `ps`, argv logs or the host's shell history; the container discards it.
if [ -n "${DEPLOY_REGISTRY_USER:-}" ] && [ -n "${DEPLOY_REGISTRY_TOKEN:-}" ]; then
  printf '%s' "$DEPLOY_REGISTRY_TOKEN" \
    | docker login "${DEPLOY_REGISTRY:?DEPLOY_REGISTRY required with credentials}" \
        --username "$DEPLOY_REGISTRY_USER" --password-stdin >&2
fi

compose pull "$SERVICE"
compose up -d --no-deps "$SERVICE"

after_container="$(compose ps -q "$SERVICE")"
if [ -z "$after_container" ]; then
  echo "deploy: service $SERVICE has no container after up -d" >&2
  exit 1
fi
after_image="$(image_id_of "$after_container")"

if [ -n "$before_image" ] && [ "$before_image" = "$after_image" ]; then
  echo "deploy: unchanged"
else
  echo "deploy: recreated $(short_id "$after_image")"
fi
