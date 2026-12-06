#!/bin/bash
# ============================================================
# deploy.sh — hub-executor command (topic pipeline.deployable)
#
# Updates ONE service of this stack from its already-published image. The
# activity `pipeline-poll` publishes `pipeline.deployable` on an interval; the hub runs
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
#   DEPLOY_STACK_DIR (required) stack directory ON THE HOST — compose resolves relative
#                   binds in the files against it, so it must be the host path even though
#                   this container cannot see that directory
#   DEPLOY_DIR      (default /stack) stack directory INSIDE the container (compose files)
#   DEPLOY_FILES    (default "$DEPLOY_DIR/docker-compose.yml") compose files INSIDE the
#                   container, `:`-separated, in the same order the setup passes to compose;
#                   entries under DEPLOY_DIR are rewritten to DEPLOY_STACK_DIR before use
#   DEPLOY_REGISTRY      registry host for `docker login` (required with credentials)
#   DEPLOY_REGISTRY_USER registry user; log in only when user AND token are both set
#   DEPLOY_REGISTRY_TOKEN registry token, piped to `docker login --password-stdin`
#   INGRESS_TRACKER_ALIAS (optional) alias that must exist on the ingress network; set on
#                   secondary stacks whose proxy resolves the service by container alias
#   INGRESS_NETWORK (default ingress) network that alias lives on
#   DEPLOY_PRUNE_OLD_IMAGES (default 1) after a successful deploy, remove old images of
#                   the service image repository beyond the retention count; 0 disables
#   DEPLOY_KEEP_PREVIOUS_IMAGES (default 1) previous images of that repository to keep
#                   (in addition to the running one) for manual rollback
#
# Why two directories: the executor container reads the compose files and the .env from
# /stack (read-only mount), but compose still has to resolve the relative binds inside
# those files (`./anime-data`, ...) against the HOST path the daemon will see. Pointing
# --project-directory at /stack turned `./anime-data` into a host path under /stack and
# mounted an empty directory, so the service crash-looped on SQLITE_CANTOPEN. Hence
# --project-directory "$DEPLOY_STACK_DIR" and `--env-file "$HOST_DIR/.env"` explicitly, so the
# vars come from that file and never from whatever cwd the container starts in.
#
# `--env-file "$HOST_DIR/.env"` REQUIRES a setup-produced .env in the stack dir: compose
# interpolates HUB_PROXY/PROXY_* from it, and a missing file makes compose fail (it does not
# silently ignore it). The deploy command assumes setup already ran against this stack directory.
#
# The host path itself must also EXIST inside this container: compose reads client-side
# files relative to the project directory, and the headless flavor does
# `include: file: docker-compose.jellyfin.yml`, which compose opens as
# $DEPLOY_STACK_DIR/docker-compose.jellyfin.yml before talking to the daemon. The host
# tree is not mounted here, but the same stack IS at $DEPLOY_DIR, so when the two paths
# differ the script links the host path to the container path (mkdir -p its parent, then
# `ln -s "$DEPLOY_DIR" "$DEPLOY_STACK_DIR"` if absent). Compose then resolves includes and
# relative binds on the host path while still reading every file through that link.
#
# The `-f` entries are rewritten from $DEPLOY_DIR/... to $DEPLOY_STACK_DIR/... so compose reads
# the same files setup reads and client-side include resolution uses host paths. The config hash
# still differs between setup and the executor (their interpolation environments are not
# identical), so the first deploy after a setup may recreate the service once; later deploys are
# stable (same image id => `deploy: unchanged`). The symlink makes the rewritten paths readable
# inside this container.
#
# Registry login is ephemeral by design: the executor container is disposable, so the
# credentials are used once for this pull and die with the container. The token comes
# from the environment and is written to `docker login`'s stdin, never to argv or disk.
#
# Ingress alias: on secondary stacks the production proxy reaches the service through the
# shared `ingress` network by container alias (`<stack>-tracker:8481`, for example). A
# recreated container starts with only its compose networks and loses that extra
# attachment, so the proxy cannot resolve the alias and answers 502. Setup reattaches the
# alias after its own `up`; this script does the same after its `up -d --no-deps`, only
# when INGRESS_TRACKER_ALIAS is set, and idempotently: if the alias is already present it
# does nothing, otherwise it forces a fresh attach (disconnect, then
# `network connect --alias ... <network> <container>`). A failed connect is fatal.
#
# Flow:
#   1. `docker login` when DEPLOY_REGISTRY_USER and DEPLOY_REGISTRY_TOKEN are both set
#      (token on stdin, ephemeral container);
#   then, all through the same compose invocation:
#   2. current container of the service (`ps -q`) and its image id;
#   3. `pull "$DEPLOY_SERVICE"`;
#   4. `up -d --no-deps "$DEPLOY_SERVICE"`;
#   5. new container and its image id;
#   6. reattach the ingress alias when INGRESS_TRACKER_ALIAS is set;
#   7. compare the two image ids;
#   8. prune old images of the service repository beyond the retention count
#      (success path only — the health-failure rollback exits before this).
#
# Output: log lines go to stderr; stdout ends with exactly one state line:
#   deploy: unchanged            (the service still runs the same image)
#   deploy: recreated <id12>     (the service now runs a new image)
#
# Exit codes:
#   0  success (updated or already current)
#   64 invalid invocation: DEPLOY_PROJECT, DEPLOY_SERVICE or DEPLOY_STACK_DIR missing;
#      nothing touched
#   1  docker/compose failure (login, pull, up, inspect or ingress connect) — the hub retries
# ============================================================
set -euo pipefail

PROJECT="${DEPLOY_PROJECT:-}"
SERVICE="${DEPLOY_SERVICE:-}"
DIR="${DEPLOY_DIR:-/stack}"
HOST_DIR="${DEPLOY_STACK_DIR:-}"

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
if [ -z "$HOST_DIR" ]; then
  if [ -n "$missing" ]; then
    missing="$missing, DEPLOY_STACK_DIR"
  else
    missing="DEPLOY_STACK_DIR"
  fi
fi
if [ -n "$missing" ]; then
  echo "deploy: missing $missing (nothing touched)" >&2
  exit 64
fi

# Compose reads client-side files (include:, extends:, build contexts) relative to
# --project-directory, so the HOST path must exist inside this container. Mounting the host
# tree here is not possible; the same stack is at $DIR, so link the host path to it. Existing
# paths are left alone (a real mount or a prior run made them usable already).
if [ "$HOST_DIR" != "$DIR" ]; then
  mkdir -p "$(dirname "$HOST_DIR")"
  if [ ! -e "$HOST_DIR" ]; then
    ln -s "$DIR" "$HOST_DIR"
    echo "deploy: host project dir $HOST_DIR -> $DIR" >&2
  fi
fi

# Every compose call goes through here: one project, the HOST directory for path
# resolution, the mounted env file, every file the setup used. The `-f` order is
# preserved: compose applies them left to right and the last override wins.
FILES="${DEPLOY_FILES:-$DIR/docker-compose.yml}"
compose_files=()
IFS=':' read -r -a _files <<< "$FILES"
for _f in "${_files[@]}"; do
  if [ -z "$_f" ]; then
    continue
  fi
  # Same file paths as setup => same compose config hash => setup does not see a config
  # change and recreate the container deploy just created.
  case "$_f" in
    "$DIR"/*) _f="$HOST_DIR/${_f#"$DIR"/}" ;;
  esac
  compose_files+=(-f "$_f")
done
compose() {
  docker compose -p "$PROJECT" --project-directory "$HOST_DIR" --env-file "$HOST_DIR/.env" \
    "${compose_files[@]}" "$@"
}

image_id_of() { # image_id_of <container-id>
  docker inspect --format '{{.Image}}' "$1"
}

short_id() { # short_id <image-id> — strip the sha256: prefix, keep the 12 hex chars
  local id="${1#sha256:}"
  printf '%s' "${id:0:12}"
}

repo_of_ref() { # repo_of_ref <ref> — repository part of an image ref (tag/digest stripped)
  local ref="${1%%@*}"
  case "${ref##*/}" in
    *:*)
      ref="${ref%:*}"
      ;;
  esac
  printf '%s' "$ref"
}

# Remove old images of the service image repository after a successful deploy.
# Scope is deliberate: only this repository (never a global `prune -a`, which would
# take other stacks' images), always keeping the running image plus
# DEPLOY_KEEP_PREVIOUS_IMAGES predecessors for manual rollback, and never forcing
# a removal — an image still referenced by a container is refused by the daemon
# and simply kept. Called only on the success path: the health-gate rollback
# exits before this point, so a failed deploy never loses its rollback image.
prune_old_images() {
  local prune="${DEPLOY_PRUNE_OLD_IMAGES:-1}"
  local keep="${DEPLOY_KEEP_PREVIOUS_IMAGES:-1}"
  if [ "$prune" != "1" ]; then
    echo "deploy: old-image prune disabled" >&2
    return 0
  fi
  case "$keep" in
    ''|*[!0-9]*)
      echo "deploy: invalid DEPLOY_KEEP_PREVIOUS_IMAGES=$keep; skipping old-image prune" >&2
      return 0
      ;;
  esac
  local repo
  repo="$(repo_of_ref "${ANIME_IMAGE:-${after_ref:-}}")"
  if [ -z "$repo" ] || [ "$repo" = "sha256" ]; then
    echo "deploy: cannot determine image repository; skipping old-image prune" >&2
    return 0
  fi
  # Newest first, deduplicated by image id (several tags can point at one image).
  local list=""
  list="$(docker images --no-trunc --format '{{.Repository}} {{.ID}} {{.CreatedAt}}' 2>/dev/null \
    | awk -v r="$repo" '$1 == r {print substr($0, index($0, $3)) "\t" $2}' \
    | sort -r \
    | awk -F '\t' '!seen[$2]++ {print $2}' || true)"
  # The immediate predecessor may be untagged (dangling) after the pull moved the
  # tag to the new image, so it may no longer appear under the repository;
  # include it explicitly as the oldest candidate.
  if [ -n "${before_image:-}" ]; then
    case " ${list//$'\n'/ } " in
      *" $before_image "*) ;;
      *) list="${list} ${before_image}" ;;
    esac
  fi
  local kept=0 id
  for id in $list; do
    if [ "$id" = "${after_image:-}" ]; then
      continue
    fi
    if [ "$kept" -lt "$keep" ]; then
      kept=$((kept + 1))
      continue
    fi
    if docker rmi "$id" >/dev/null 2>&1; then
      echo "deploy: pruned old image $(short_id "$id") (repo $repo)" >&2
    else
      echo "deploy: kept old image $(short_id "$id") (removal refused)" >&2
    fi
  done
}

echo "deploy: project=$PROJECT service=$SERVICE dir=$DIR host=$HOST_DIR" >&2

# Optional artifact override (M2c): when the pipeline publishes an image
# artifact and the caller opts in, deploy that exact ref instead of the
# ANIME_IMAGE baked into the stack's .env. The variable is exported so the
# compose invocation (and its pull/up) resolves the service image to it; the
# stack files and .env are never rewritten.
if [ "${DEPLOY_USE_ARTIFACT:-0}" = "1" ] && [ -n "${EVENT_HUB_ARTIFACT:-}" ]; then
  if printf '%s' "$EVENT_HUB_ARTIFACT" | jq -e . >/dev/null 2>&1; then
    artifact_kind=$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.kind // empty')
    if [ "$artifact_kind" = "image" ]; then
      artifact_ref=$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.ref // empty')
      if [ -n "$artifact_ref" ]; then
        export ANIME_IMAGE="$artifact_ref"
        echo "deploy: artifact image $artifact_ref" >&2
      fi
    fi
  fi
fi

before_container="$(compose ps -q "$SERVICE")"
before_image=""
before_ref=""
if [ -n "$before_container" ]; then
  before_image="$(image_id_of "$before_container")"
  before_ref="$(docker inspect --format '{{.Config.Image}}' "$before_container" 2>/dev/null || true)"
  echo "deploy: current container $before_container image $(short_id "$before_image") ref=${before_ref:-unknown}" >&2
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
after_ref="$(docker inspect --format '{{.Config.Image}}' "$after_container" 2>/dev/null || true)"

# The recreate dropped the extra ingress attachment; restore the alias before reporting
# success, so the proxy's `<alias>:<port>` lookup works the moment this script returns.
if [ -n "${INGRESS_TRACKER_ALIAS:-}" ]; then
  ingress_network="${INGRESS_NETWORK:-ingress}"
  aliases="$(docker inspect -f \
    "{{with index .NetworkSettings.Networks \"$ingress_network\"}}{{json .Aliases}}{{end}}" \
    "$after_container")"
  case "$aliases" in
    *"\"$INGRESS_TRACKER_ALIAS\""*)
      echo "ingress: $after_container already has alias $INGRESS_TRACKER_ALIAS" >&2
      ;;
    *)
      # Expected to fail on a freshly recreated container that is not on ingress; keep
      # its output out of the log. A real connect failure below still aborts.
      docker network disconnect -f "$ingress_network" "$after_container" >/dev/null 2>&1 || true
      docker network connect --alias "$INGRESS_TRACKER_ALIAS" "$ingress_network" "$after_container" >&2
      echo "ingress: $after_container -> $INGRESS_TRACKER_ALIAS" >&2
      ;;
  esac
fi

# Optional blue/green health gate: when DEPLOY_HEALTH_URL is set, wait for the new
# container to answer before declaring success. On failure, roll back to the previous
# image ref (when known) so the service returns to the last working version.
if [ -n "${DEPLOY_HEALTH_URL:-}" ]; then
  health_retries="${DEPLOY_HEALTH_RETRIES:-12}"
  health_delay="${DEPLOY_HEALTH_DELAY:-5}"
  health_ok=0
  for i in $(seq 1 "$health_retries"); do
    if curl -fsS --max-time 5 "$DEPLOY_HEALTH_URL" >/dev/null 2>&1 || wget -q -T 5 -O /dev/null "$DEPLOY_HEALTH_URL" >/dev/null 2>&1; then
      health_ok=1
      echo "deploy: healthcheck ok ($i/$health_retries) $DEPLOY_HEALTH_URL" >&2
      break
    fi
    echo "deploy: healthcheck wait ($i/$health_retries) $DEPLOY_HEALTH_URL" >&2
    sleep "$health_delay"
  done
  if [ "$health_ok" -ne 1 ]; then
    echo "deploy: healthcheck failed $DEPLOY_HEALTH_URL" >&2
    if [ -n "$before_ref" ]; then
      echo "deploy: rolling back to $before_ref" >&2
      export ANIME_IMAGE="$before_ref"
      compose up -d --no-deps "$SERVICE" || true
      rb_container="$(compose ps -q "$SERVICE")"
      if [ -n "$rb_container" ] && [ -n "${INGRESS_TRACKER_ALIAS:-}" ]; then
        ingress_network="${INGRESS_NETWORK:-ingress}"
        docker network disconnect -f "$ingress_network" "$rb_container" >/dev/null 2>&1 || true
        docker network connect --alias "$INGRESS_TRACKER_ALIAS" "$ingress_network" "$rb_container" >&2 || true
      fi
      echo "deploy: rolled back to $before_ref" >&2
    else
      echo "deploy: no previous image ref to roll back to" >&2
    fi
    exit 1
  fi
fi

# Successful deploy (health gate passed when configured; the rollback path
# above exits before this point): drop old images of this repository beyond
# the retention count. The running image and the kept predecessors stay.
prune_old_images

if [ -n "$before_image" ] && [ "$before_image" = "$after_image" ]; then
  echo "deploy: unchanged"
else
  echo "deploy: recreated $(short_id "$after_image")"
fi
