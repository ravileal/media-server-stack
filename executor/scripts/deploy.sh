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
# Artifact override (common/release deploy):
#   When DEPLOY_USE_ARTIFACT=1, EVENT_HUB_ARTIFACT must be a canonical image
#   artifact (a promote/smoke artifact carrying .image_artifact is unwrapped).
#   The target env is mapped explicitly by service:
#     anideck -> ANIME_IMAGE
#     hub     -> HUB_IMAGE
#     player  -> PLAYER_IMAGE + PLAYER_VERSION
#   DEPLOY_ARTIFACT_ENV overrides the mapping with an explicit image env var
#   name (full ref). Published artifacts must carry a valid remote_digest and
#   an immutable ref (digest or exact version tag whose tags entry matches).
#   The deployed ref is pinned to repo@sha256:<remote_digest> (or repo:tag for
#   player, where the compose file splits repo and version). Unpublished
#   common artifacts (published:false) are accepted only with the explicit
#   DEPLOY_USE_ARTIFACT=1 opt-in (or DEPLOY_ARTIFACT_ALLOW_LOCAL=1): a local
#   capture/build carries local_image_id and is identified by image id; a
#   remote capture carries remote_digest and is pinned to repo@remote_digest
#   and identified by RepoDigests. After pull/up the running container's image
#   is verified against the artifact: health alone never proves identity.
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
#   DEPLOY_USE_ARTIFACT (default 0) apply EVENT_HUB_ARTIFACT to the mapped service env
#   EVENT_HUB_ARTIFACT  image artifact JSON (kind=image, published/remote_digest or
#                       local_image_id)
#   DEPLOY_ARTIFACT_ENV (optional) explicit image env var (e.g. HUB_IMAGE) overriding
#                       the per-service map
#   DEPLOY_ARTIFACT_ALLOW_LOCAL (default 0) extra opt-in for unpublished local
#                       artifacts; DEPLOY_USE_ARTIFACT=1 is the normal opt-in
#   DEPLOY_HEALTH_URL   (optional) blue/green health gate URL
#   DEPLOY_HEALTH_REQUIRE (optional) JSON payload assertions `path=value`, comma/semicolon
#                       separated (e.g. `status=ok,db=ok,hub=ok`); HTTP 200 alone never
#                       passes when a requirement is configured
#   DEPLOY_HEALTH_EXPECT_VERSION (optional) require JSON `.version` equal to this value
#                       (one leading `v` is normalized on both sides: v0.6.18 == 0.6.18)
#   DEPLOY_HEALTH_VERSION_FROM_ARTIFACT (default 0; 1 derives the expected version from the artifact.version)
#   DEPLOY_HEALTH_RETRIES / DEPLOY_HEALTH_DELAY
#   DEPLOY_PRUNE_OLD_IMAGES (default 1) after a successful deploy, remove old images of
#                   the deployed service's repository beyond the retention count; 0 disables
#   DEPLOY_KEEP_PREVIOUS_IMAGES (default 1) previous images of that repository to keep
#                   (in addition to the running one) for manual rollback
#
# Output: log lines go to stderr; stdout ends with exactly one state line on success:
#   deploy: unchanged            (the service still runs the same image)
#   deploy: recreated <id12>     (the service now runs a new image)
#
# Exit codes (named):
#   0  success (updated or already current)
#   64 invalid invocation/artifact/config: nothing touched
#   1  docker/compose failure (login, pull, up, inspect or ingress connect)
#   20 artifact identity mismatch after up (rolled back when a previous ref exists)
#   21 health gate failed after up (rolled back when a previous ref exists)
#   22 rollback failed (restore/identity/health of the previous image failed)
# ============================================================
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/lib/ref-guard.sh" ]; then
  echo "deploy: missing helper $SCRIPT_DIR/lib/ref-guard.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/ref-guard.sh"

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

# Validate health expectation syntax up front so a misconfigured gate refuses
# before any pull/up.
health_require_reasons=0
if [ -n "${DEPLOY_HEALTH_REQUIRE:-}" ]; then
  if [ -z "${DEPLOY_HEALTH_URL:-}" ]; then
    echo "deploy: DEPLOY_HEALTH_REQUIRE requires DEPLOY_HEALTH_URL (nothing touched)" >&2
    exit 64
  fi
  IFS=',; ' read -r -a _health_reqs <<< "${DEPLOY_HEALTH_REQUIRE}"
  for _req in "${_health_reqs[@]}"; do
    case "$_req" in
      *=*) ;;
      *)
        echo "deploy: invalid DEPLOY_HEALTH_REQUIRE entry '$_req' (want path=value; nothing touched)" >&2
        exit 64
        ;;
    esac
    _key="${_req%%=*}"
    if ! [[ "$_key" =~ ^[A-Za-z0-9_.-]+$ ]]; then
      echo "deploy: invalid DEPLOY_HEALTH_REQUIRE path '$_key' (nothing touched)" >&2
      exit 64
    fi
  done
fi
if [ -n "${DEPLOY_HEALTH_EXPECT_VERSION:-}" ] && [ -z "${DEPLOY_HEALTH_URL:-}" ]; then
  echo "deploy: DEPLOY_HEALTH_EXPECT_VERSION requires DEPLOY_HEALTH_URL (nothing touched)" >&2
  exit 64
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

container_ref_of() { # container_ref_of <container-id>
  docker inspect --format '{{.Config.Image}}' "$1" 2>/dev/null || true
}

image_repo_digests() { # image_repo_digests <image-id> — one entry per line
  docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$1" 2>/dev/null || true
}

short_id() { # short_id <image-id> — strip the sha256: prefix, keep the 12 hex chars
  local id="${1#sha256:}"
  printf '%s' "${id:0:12}"
}

repo_of_ref() { # repo_of_ref <ref> — repository part of an image ref (tag/digest stripped)
  ref_guard_repo_of "${1:-}"
}

# ---------- artifact validation and env mapping (before any mutation) ------
artifact_active=0
artifact_ref=""
artifact_repo=""
artifact_expected_digest=""
artifact_expected_digest_entry=""
artifact_expected_local_id=""
artifact_local=0
artifact_target="image-var"   # image-var | player
artifact_image_var=""
artifact_service_repo=""

service_mapping() { # sets artifact_target/artifact_image_var or rejects unknown
  if [ -n "${DEPLOY_ARTIFACT_ENV:-}" ]; then
    if ! [[ "$DEPLOY_ARTIFACT_ENV" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      echo "deploy: invalid DEPLOY_ARTIFACT_ENV='$DEPLOY_ARTIFACT_ENV' (nothing touched)" >&2
      exit 64
    fi
    artifact_target="image-var"
    artifact_image_var="$DEPLOY_ARTIFACT_ENV"
    return 0
  fi
  case "$SERVICE" in
    anideck) artifact_target="image-var"; artifact_image_var="ANIME_IMAGE" ;;
    hub) artifact_target="image-var"; artifact_image_var="HUB_IMAGE" ;;
    player) artifact_target="player" ;;
    *)
      echo "deploy: no artifact env mapping for service '$SERVICE' (set DEPLOY_ARTIFACT_ENV explicitly; nothing touched)" >&2
      exit 64
      ;;
  esac
}

# Pick an immutable tag from artifact.tags matching remote_digest; prefers v<version>.
artifact_pick_tag() { # artifact_pick_tag <tags-json> <version> <remote-digest>
  local tags="$1" version="$2" digest="$3" key
  if [ -n "$version" ]; then
    for key in "v$version" "$version"; do
      if printf '%s' "$tags" | jq -e --arg k "$key" --arg d "$digest" \
        'type == "object" and (.[$k] // "") == $d' >/dev/null 2>&1; then
        printf '%s\n' "$key"
        return 0
      fi
    done
  fi
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    if ref_guard_immutable_tag "$key" && printf '%s' "$tags" | jq -e --arg k "$key" --arg d "$digest" \
      '.[$k] == $d' >/dev/null 2>&1; then
      printf '%s\n' "$key"
      return 0
    fi
  done < <(printf '%s' "$tags" | jq -r 'if type == "object" then (keys[]?) else empty end' 2>/dev/null)
  return 1
}

if [ "${DEPLOY_USE_ARTIFACT:-0}" = "1" ] || { [ -n "${DEPLOY_ARTIFACT_ENV:-}" ] && [ -n "${EVENT_HUB_ARTIFACT:-}" ]; }; then
  artifact_active=1
  if [ -z "${EVENT_HUB_ARTIFACT:-}" ]; then
    echo "deploy: artifact-missing: DEPLOY_USE_ARTIFACT=1 requires EVENT_HUB_ARTIFACT (nothing touched)" >&2
    exit 64
  fi
  if ! printf '%s' "$EVENT_HUB_ARTIFACT" | jq -e . >/dev/null 2>&1; then
    echo "deploy: artifact-invalid: EVENT_HUB_ARTIFACT is not JSON (nothing touched)" >&2
    exit 64
  fi
  art_kind="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.kind // empty')"
  case "$art_kind" in
    promote|smoke)
      # Release stages carry the previous artifact data under image_artifact.
      art_carried="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -c '.image_artifact // empty' 2>/dev/null || true)"
      if [ -n "$art_carried" ] && printf '%s' "$art_carried" | jq -e '.kind == "image"' >/dev/null 2>&1; then
        EVENT_HUB_ARTIFACT="$art_carried"
        art_kind="image"
      fi
      ;;
  esac
  if [ "$art_kind" != "image" ]; then
    echo "deploy: artifact-invalid: unsupported artifact kind '${art_kind:-<empty>}' (want image; nothing touched)" >&2
    exit 64
  fi
  art_published="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r 'if (.published|type) == "boolean" then .published else "invalid" end')"
  if [ "$art_published" != "true" ] && [ "$art_published" != "false" ]; then
    echo "deploy: artifact-invalid: .published must be boolean (nothing touched)" >&2
    exit 64
  fi
  art_ref="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.ref // empty')"
  if [ -z "$art_ref" ] || [[ "$art_ref" == *[[:space:][:cntrl:]]* ]]; then
    echo "deploy: artifact-invalid: missing/malformed ref (nothing touched)" >&2
    exit 64
  fi
  art_version="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.version // empty')"
  art_tags="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -c '.tags // {}')"
  if [ "${DEPLOY_HEALTH_VERSION_FROM_ARTIFACT:-0}" = "1" ] && [ -n "$art_version" ] \
     && [ -n "${DEPLOY_HEALTH_URL:-}" ] && [ -z "${DEPLOY_HEALTH_EXPECT_VERSION:-}" ]; then
    DEPLOY_HEALTH_EXPECT_VERSION="$art_version"
    export DEPLOY_HEALTH_EXPECT_VERSION
  fi
  service_mapping

  if [ "$art_published" = "true" ]; then
    art_remote="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.remote_digest // empty')"
    if ! ref_guard_valid_digest "$art_remote"; then
      echo "deploy: artifact-invalid: published artifact missing/invalid remote_digest (nothing touched)" >&2
      exit 64
    fi
    if ! ref_guard_is_release_ref "$art_ref"; then
      echo "deploy: artifact-ref-not-immutable: '$art_ref' is not a digest or exact version tag (nothing touched)" >&2
      exit 64
    fi
    case "$art_ref" in
      *@sha256:*)
        art_ref_digest="${art_ref##*@}"
        if [ "$art_ref_digest" != "$art_remote" ]; then
          echo "deploy: artifact-digest-mismatch: ref digest $art_ref_digest != remote_digest $art_remote (nothing touched)" >&2
          exit 64
        fi
        artifact_repo="$(ref_guard_split_digest_ref "$art_ref")" || {
          echo "deploy: artifact-invalid: malformed digest ref '$art_ref' (nothing touched)" >&2
          exit 64
        }
        ;;
      *)
        art_tag="$(ref_guard_tag_of "$art_ref")" || {
          echo "deploy: artifact-invalid: cannot read tag from '$art_ref' (nothing touched)" >&2
          exit 64
        }
        if ! printf '%s' "$art_tags" | jq -e --arg t "$art_tag" --arg d "$art_remote" \
          'type == "object" and (.[$t] // "") == $d' >/dev/null 2>&1; then
          echo "deploy: artifact-invalid: tag $art_tag does not map to remote_digest $art_remote (nothing touched)" >&2
          exit 64
        fi
        artifact_repo="$(ref_guard_repo_of "$art_ref")"
        ;;
    esac
    artifact_expected_digest="$art_remote"
    artifact_expected_digest_entry="$artifact_repo@$art_remote"
    artifact_service_repo="$artifact_repo"
    if [ "$artifact_target" = "player" ]; then
      player_tag="$(artifact_pick_tag "$art_tags" "$art_version" "$art_remote")" || {
        if tag_try="$(ref_guard_tag_of "$art_ref" 2>/dev/null)" && ref_guard_immutable_tag "$tag_try"; then
          player_tag="$tag_try"
        else
          echo "deploy: artifact-invalid: player needs an immutable tag in artifact.tags matching remote_digest (nothing touched)" >&2
          exit 64
        fi
      }
      artifact_ref="$artifact_repo:$player_tag"
      export PLAYER_IMAGE="$artifact_repo"
      export PLAYER_VERSION="$player_tag"
      artifact_image_var=""
      echo "deploy: artifact image $artifact_ref (PLAYER_IMAGE=$artifact_repo PLAYER_VERSION=$player_tag digest=$art_remote)" >&2
    else
      artifact_ref="$artifact_repo@$art_remote"
      export "$artifact_image_var=$artifact_ref"
      echo "deploy: artifact image $artifact_ref ($artifact_image_var=$artifact_ref digest=$art_remote)" >&2
    fi
  else
    if [ "${DEPLOY_USE_ARTIFACT:-0}" != "1" ] && [ "${DEPLOY_ARTIFACT_ALLOW_LOCAL:-0}" != "1" ]; then
      echo "deploy: artifact-local-refused: unpublished common artifact requires explicit DEPLOY_USE_ARTIFACT=1 opt-in (nothing touched)" >&2
      exit 64
    fi
    if ! [[ "$art_ref" =~ ^[A-Za-z0-9._/:@-]+$ ]]; then
      echo "deploy: artifact-invalid: malformed local ref '$art_ref' (nothing touched)" >&2
      exit 64
    fi
    art_local="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.local_image_id // empty')"
    art_remote="$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.remote_digest // empty')"
    if ref_guard_valid_digest "$art_local"; then
      artifact_expected_local_id="$art_local"
      artifact_local=1
      artifact_service_repo="$(ref_guard_repo_of "$art_ref")"
      if [ "$artifact_target" = "player" ]; then
        local_tag="$(ref_guard_tag_of "$art_ref" 2>/dev/null || true)"
        if [ -z "$local_tag" ]; then
          echo "deploy: artifact-invalid: player local artifact ref needs repo:tag (nothing touched)" >&2
          exit 64
        fi
        artifact_ref="$art_ref"
        export PLAYER_IMAGE="$(ref_guard_repo_of "$art_ref")"
        export PLAYER_VERSION="$local_tag"
        artifact_image_var=""
        echo "deploy: artifact image $artifact_ref (PLAYER_IMAGE=$PLAYER_IMAGE PLAYER_VERSION=$local_tag local_id=$art_local)" >&2
      else
        artifact_ref="$art_ref"
        export "$artifact_image_var=$artifact_ref"
        echo "deploy: artifact image $artifact_ref ($artifact_image_var=$artifact_ref local_id=$art_local)" >&2
      fi
    elif ref_guard_valid_digest "$art_remote"; then
      # Common remote capture: pin the resolved registry digest, never the tag.
      artifact_repo="$(ref_guard_repo_of "$art_ref")"
      if [ -z "$artifact_repo" ] || [[ "$artifact_repo" == "sha256" ]]; then
        echo "deploy: artifact-invalid: cannot derive repository from '$art_ref' (nothing touched)" >&2
        exit 64
      fi
      artifact_expected_digest="$art_remote"
      artifact_expected_digest_entry="$artifact_repo@$art_remote"
      artifact_service_repo="$artifact_repo"
      if [ "$artifact_target" = "player" ]; then
        remote_tag="$(ref_guard_tag_of "$art_ref" 2>/dev/null || true)"
        if [ -z "$remote_tag" ] || ! ref_guard_immutable_tag "$remote_tag"; then
          echo "deploy: artifact-invalid: player remote capture needs an immutable version tag (nothing touched)" >&2
          exit 64
        fi
        artifact_ref="$artifact_repo:$remote_tag"
        export PLAYER_IMAGE="$artifact_repo"
        export PLAYER_VERSION="$remote_tag"
        artifact_image_var=""
        echo "deploy: artifact image $artifact_ref (PLAYER_IMAGE=$artifact_repo PLAYER_VERSION=$remote_tag digest=$art_remote)" >&2
      else
        artifact_ref="$artifact_repo@$art_remote"
        export "$artifact_image_var=$artifact_ref"
        echo "deploy: artifact image $artifact_ref ($artifact_image_var=$artifact_ref digest=$art_remote)" >&2
      fi
    else
      echo "deploy: artifact-invalid: local/common artifact missing valid local_image_id or remote_digest (nothing touched)" >&2
      exit 64
    fi
  fi
fi

# Resolve rollback/export mapping even without artifact (used by health rollback).
if [ -n "${DEPLOY_ARTIFACT_ENV:-}" ]; then
  rollback_target="image-var"; rollback_image_var="$DEPLOY_ARTIFACT_ENV"
elif [ "${artifact_active:-0}" = "1" ]; then
  rollback_target="$artifact_target"; rollback_image_var="${artifact_image_var:-}"
else
  case "$SERVICE" in
    hub) rollback_target="image-var"; rollback_image_var="HUB_IMAGE" ;;
    player) rollback_target="player"; rollback_image_var="" ;;
    *) rollback_target="image-var"; rollback_image_var="ANIME_IMAGE" ;;
  esac
fi

export_image_ref() { # export_image_ref <ref> — target env for compose pull/up
  local ref="$1"
  if [ "$rollback_target" = "player" ]; then
    local tag
    tag="$(ref_guard_tag_of "$ref" 2>/dev/null || true)"
    if [ -z "$tag" ]; then
      return 1
    fi
    export PLAYER_IMAGE="$(ref_guard_repo_of "$ref")"
    export PLAYER_VERSION="$tag"
    return 0
  fi
  export "$rollback_image_var=$ref"
  return 0
}

# Remove old images of the deployed service repository after a successful deploy.
# Scope is deliberate: only this repository (never a global `prune -a`, which would
# take other stacks' images), always keeping the running image plus
# DEPLOY_KEEP_PREVIOUS_IMAGES predecessors for manual rollback, and never forcing
# a removal — an image still referenced by a container is refused by the daemon
# and simply kept. Called only after identity+health are green.
prune_old_images() { # prune_old_images <repo>
  local repo="${1:-}"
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

echo "deploy: project=$PROJECT service=$SERVICE dir=$DIR host=$HOST_DIR" >&2

before_container="$(compose ps -q "$SERVICE")"
before_image=""
before_ref=""
before_digest_entry=""
if [ -n "$before_container" ]; then
  before_image="$(image_id_of "$before_container")"
  before_ref="$(container_ref_of "$before_container")"
  case "$before_ref" in
    *@sha256:*) before_digest_entry="$before_ref" ;;
    *)
      if [ -n "$before_image" ]; then
        before_digest_entry="$(image_repo_digests "$before_image" | head -1)"
      fi
      ;;
  esac
  echo "deploy: current container $before_container image $(short_id "$before_image") ref=${before_ref:-unknown}" >&2
else
  echo "deploy: service has no current container" >&2
fi

# Health gate helper: returns 0 healthy; sets HEALTH_REASON on failure.
HEALTH_REASON=""
health_sample() { # health_sample — sets HEALTH_BODY on a fetched response; rc 0/1
  local out
  HEALTH_BODY=""
  if out="$(curl -fsS --max-time 5 "$DEPLOY_HEALTH_URL" 2>/dev/null)"; then
    HEALTH_BODY="$out"
    return 0
  fi
  if out="$(wget -q -T 5 -O - "$DEPLOY_HEALTH_URL" 2>/dev/null)"; then
    HEALTH_BODY="$out"
    return 0
  fi
  return 1
}

health_sample_valid() { # health_sample_valid — validates HEALTH_BODY against requirements
  HEALTH_REASON=""
  local body="$HEALTH_BODY"
  if [ -n "${DEPLOY_HEALTH_REQUIRE:-}" ] || [ -n "${DEPLOY_HEALTH_EXPECT_VERSION:-}" ]; then
    if [ -z "$body" ] || ! printf '%s' "$body" | jq -e . >/dev/null 2>&1; then
      HEALTH_REASON="health-json-invalid"
      return 1
    fi
  fi
  if [ -n "${DEPLOY_HEALTH_REQUIRE:-}" ]; then
    local item key want actual
    IFS=',; ' read -r -a _items <<< "${DEPLOY_HEALTH_REQUIRE}"
    for item in "${_items[@]}"; do
      key="${item%%=*}"
      want="${item#*=}"
      if ! printf '%s' "$body" | jq -e --arg k "$key" --arg w "$want" \
        'getpath($k | split(".")) as $v | ($v | tostring) == $w' >/dev/null 2>&1; then
        actual="$(printf '%s' "$body" | jq -r --arg k "$key" 'getpath($k | split(".")) | tostring' 2>/dev/null || printf '<missing>')"
        HEALTH_REASON="health-require-mismatch $key=$want (got $actual)"
        return 1
      fi
    done
  fi
  if [ -n "${DEPLOY_HEALTH_EXPECT_VERSION:-}" ] && [ "${HEALTH_SKIP_VERSION:-0}" != "1" ]; then
    # The published artifact carries .version without a tag prefix (0.6.18) while
    # the player reports PLAYER_VERSION, the exact compose tag (v0.6.18): strip one
    # leading "v" on both sides so the equivalent forms match, nothing else.
    if ! printf '%s' "$body" | jq -e --arg v "${DEPLOY_HEALTH_EXPECT_VERSION}" \
      'def strip_v: sub("^v"; "");
       ((.version // "") | tostring | strip_v) == ($v | strip_v)' >/dev/null 2>&1; then
      actual="$(printf '%s' "$body" | jq -r '.version // "<missing>"' 2>/dev/null || printf '<missing>')"
      HEALTH_REASON="health-version-mismatch expected=${DEPLOY_HEALTH_EXPECT_VERSION} got=$actual"
      return 1
    fi
  fi
  return 0
}

wait_health() { # wait_health <label> — 0 healthy, 1 failure (HEALTH_REASON set)
  local label="${1:-new}"
  local retries="${DEPLOY_HEALTH_RETRIES:-12}"
  local delay="${DEPLOY_HEALTH_DELAY:-5}"
  local i
  HEALTH_REASON=""
  # Rollback re-verifies health/payload of the PREVIOUS image, whose version
  # is the previous release (not the expected new version): skip version
  # equality on the rollback check only.
  if [ "$label" = "rollback" ]; then
    HEALTH_SKIP_VERSION=1
  else
    HEALTH_SKIP_VERSION=0
  fi
  for i in $(seq 1 "$retries"); do
    if health_sample; then
      if health_sample_valid; then
        echo "deploy: healthcheck ok ($label $i/$retries) $DEPLOY_HEALTH_URL" >&2
        return 0
      fi
      echo "deploy: healthcheck wait ($label $i/$retries) $DEPLOY_HEALTH_URL reason=$HEALTH_REASON" >&2
    else
      echo "deploy: healthcheck wait ($label $i/$retries) $DEPLOY_HEALTH_URL reason=http-failed" >&2
    fi
    sleep "$delay"
  done
  HEALTH_REASON="${HEALTH_REASON:-http-failed}"
  echo "deploy: healthcheck failed ($label) $DEPLOY_HEALTH_URL reason=$HEALTH_REASON" >&2
  return 1
}

reattach_alias() { # reattach_alias <container-id>
  local ctr="$1"
  local ingress_network="${INGRESS_NETWORK:-ingress}"
  local aliases
  aliases="$(docker inspect -f \
    "{{with index .NetworkSettings.Networks \"$ingress_network\"}}{{json .Aliases}}{{end}}" \
    "$ctr")"
  case "$aliases" in
    *"\"$INGRESS_TRACKER_ALIAS\""*)
      echo "ingress: $ctr already has alias $INGRESS_TRACKER_ALIAS" >&2
      ;;
    *)
      docker network disconnect -f "$ingress_network" "$ctr" >/dev/null 2>&1 || true
      docker network connect --alias "$INGRESS_TRACKER_ALIAS" "$ingress_network" "$ctr" >&2
      echo "ingress: $ctr -> $INGRESS_TRACKER_ALIAS" >&2
      ;;
  esac
}

rollback_previous() { # rollback_previous — restore previous ref/digest + re-verify health and identity
  if [ -z "$before_ref" ] && [ -z "$before_image" ]; then
    echo "deploy: no previous image ref to roll back to" >&2
    return 0
  fi
  if [ -z "$before_ref" ]; then
    echo "deploy: rollback-failed: previous ref unknown" >&2
    return 1
  fi
  echo "deploy: rolling back to $before_ref (image $(short_id "$before_image"))" >&2
  if ! export_image_ref "$before_ref"; then
    echo "deploy: rollback-failed: cannot map previous ref '$before_ref' to service env" >&2
    return 1
  fi
  if ! compose up -d --no-deps "$SERVICE" >/dev/null 2>&1; then
    echo "deploy: rollback-failed: compose up of previous ref failed" >&2
    return 1
  fi
  local rb_container rb_image rb_digests
  rb_container="$(compose ps -q "$SERVICE")"
  if [ -z "$rb_container" ]; then
    echo "deploy: rollback-failed: service has no container after rollback up" >&2
    return 1
  fi
  rb_image="$(image_id_of "$rb_container")"
  if [ -n "$before_image" ] && [ "$rb_image" != "$before_image" ]; then
    echo "deploy: rollback-failed: restored image $(short_id "$rb_image") != previous $(short_id "$before_image")" >&2
    return 1
  fi
  if [ -n "$before_digest_entry" ]; then
    rb_digests="$(image_repo_digests "$rb_image")"
    if ! printf '%s\n' "$rb_digests" | grep -Fxq -- "$before_digest_entry"; then
      echo "deploy: rollback-failed: restored image digest does not include $before_digest_entry" >&2
      return 1
    fi
  fi
  if [ -n "${INGRESS_TRACKER_ALIAS:-}" ]; then
    reattach_alias "$rb_container" || true
  fi
  if [ -n "${DEPLOY_HEALTH_URL:-}" ]; then
    if ! wait_health rollback; then
      echo "deploy: rollback-failed: previous version health red ($HEALTH_REASON)" >&2
      return 1
    fi
  fi
  echo "deploy: rolled back to $before_ref (image $(short_id "$rb_image"))" >&2
  return 0
}

# Log in only when both credential halves exist. The token goes to stdin, so it never
# shows up in `ps`, argv logs or the host's shell history; the container discards it.
if [ -n "${DEPLOY_REGISTRY_USER:-}" ] && [ -n "${DEPLOY_REGISTRY_TOKEN:-}" ]; then
  printf '%s' "$DEPLOY_REGISTRY_TOKEN" \
    | docker login "${DEPLOY_REGISTRY:?DEPLOY_REGISTRY required with credentials}" \
        --username "$DEPLOY_REGISTRY_USER" --password-stdin >&2
fi

if [ "$artifact_local" = "1" ]; then
  echo "deploy: local artifact; skipping pull" >&2
else
  compose pull "$SERVICE"
fi
compose up -d --no-deps "$SERVICE"

after_container="$(compose ps -q "$SERVICE")"
if [ -z "$after_container" ]; then
  echo "deploy: service $SERVICE has no container after up -d" >&2
  exit 1
fi
after_image="$(image_id_of "$after_container")"
after_ref="$(container_ref_of "$after_container")"

# The recreate dropped the extra ingress attachment; restore the alias before reporting
# success, so the proxy's `<alias>:<port>` lookup works the moment this script returns.
if [ -n "${INGRESS_TRACKER_ALIAS:-}" ]; then
  reattach_alias "$after_container"
fi

# Optional blue/green health gate with payload/JSON assertions: on failure,
# roll back to the previous ref/digest and re-verify health + identity.
if [ -n "${DEPLOY_HEALTH_URL:-}" ]; then
  if ! wait_health new; then
    echo "deploy: health-failed: $HEALTH_REASON" >&2
    if rollback_previous; then
      exit 21
    fi
    exit 22
  fi
fi

# Confirm the running container/image matches the requested artifact BEFORE
# declaring success (health alone can be 200 on a stale/wrong image).
if [ "$artifact_active" = "1" ]; then
  identity_ok=0
  identity_reason=""
  if [ -n "$artifact_expected_local_id" ]; then
    if [ "$after_image" = "$artifact_expected_local_id" ]; then
      identity_ok=1
    else
      identity_reason="image-id $(short_id "$after_image") != local_image_id $(short_id "$artifact_expected_local_id")"
    fi
  elif [ -n "$artifact_expected_digest_entry" ]; then
    after_digests="$(image_repo_digests "$after_image")"
    if printf '%s\n' "$after_digests" | grep -Fxq -- "$artifact_expected_digest_entry"; then
      identity_ok=1
    else
      identity_reason="RepoDigests of $(short_id "$after_image") missing $artifact_expected_digest_entry"
    fi
  fi
  if [ "$identity_ok" -ne 1 ]; then
    echo "deploy: identity-mismatch: $identity_reason" >&2
    if rollback_previous; then
      exit 20
    fi
    exit 22
  fi
  echo "deploy: artifact identity ok ($artifact_ref)" >&2
fi

# Successful deploy (identity + health green when configured): drop old images
# of this service's repository beyond the retention count. The running image and
# the kept predecessors stay.
prune_repo="$artifact_service_repo"
if [ -z "$prune_repo" ]; then
  prune_repo="$(repo_of_ref "${after_ref:-}")"
fi
if [ -z "$prune_repo" ]; then
  if [ "$rollback_target" = "player" ]; then
    prune_repo="$(repo_of_ref "${PLAYER_IMAGE:-}")"
  else
    prune_repo="$(repo_of_ref "${!rollback_image_var:-}")"
  fi
fi
prune_old_images "$prune_repo"

if [ -n "$before_image" ] && [ "$before_image" = "$after_image" ]; then
  echo "deploy: unchanged"
else
  echo "deploy: recreated $(short_id "$after_image")"
fi
