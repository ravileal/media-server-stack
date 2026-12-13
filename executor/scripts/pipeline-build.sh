#!/bin/bash
set -euo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
log() { echo "build: $*" >&2; }

# Single owner of the PROGRESS format; stdout stays reserved for the artifact.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "build: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"

progress 1 5 "validando artefato"
ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-anime-tracker}"
DOCKER="${PIPELINE_DOCKER:-docker}"
GIT="${PIPELINE_GIT:-git}"
BUILD_CONTEXT="${BUILD_CONTEXT:-.}"
BUILD_DOCKERFILE="${BUILD_DOCKERFILE:-apps/api/Dockerfile}"
BUILD_TAG="${BUILD_TAG:-anime-tracker-api:local}"
TMP_ROOT="${PIPELINE_BUILD_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"
if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (nothing to build)"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid EVENT_HUB_ARTIFACT (not JSON)"
  exit 1
fi
kind=$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')
ar_run=$(printf '%s' "$ARTIFACT" | jq -r '.run_id // empty')
ar_pipe=$(printf '%s' "$ARTIFACT" | jq -r '.pipeline // empty')
[ -n "$ar_run" ] && RUN_ID="$ar_run"
[ -n "$ar_pipe" ] && PIPELINE="$ar_pipe"
if [ -z "$RUN_ID" ]; then
  log "missing run id (EVENT_HUB_EVENT_ID/EVENT_HUB_RUN_ID or artifact.run_id)"
  exit 64
fi
if [ "$kind" = "image" ]; then
  ref=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
  digest=$(printf '%s' "$ARTIFACT" | jq -r '.digest // empty')
  status=$(printf '%s' "$ARTIFACT" | jq -r '.status // "found"')
  [ -z "$status" ] && status="found"
  jq -nc --arg ref "$ref" --arg digest "$digest" --arg status "$status" --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID" '{kind:"image", ref:$ref, digest:$digest, status:$status, pipeline:$pipeline, run_id:$run_id}'
  exit 0
fi
if [ "$kind" != "source" ]; then
  log "unsupported artifact kind: ${kind:-<empty>}"
  exit 1
fi
progress 2 5 "preparando fonte"
url=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
commit=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
src_path=$(printf '%s' "$ARTIFACT" | jq -r '.path // empty')
cleanup_dirs=()
cleanup() {
  for d in "${cleanup_dirs[@]:-}"; do
    if [ -n "$d" ]; then
      rm -rf "$d"
    fi
  done
}
trap cleanup EXIT
if [ -n "$src_path" ] && [ -d "$src_path" ]; then
  src_root="$src_path"
else
  if [ -z "$url" ]; then
    log "source artifact has no ref URL to clone"
    exit 1
  fi
  src_root=$(mktemp -d "$TMP_ROOT/pipeline-build.XXXXXX")
  cleanup_dirs+=("$src_root")
  # Same credential channel as pipeline-source-github: scoped Basic extraheader
  # via GIT_CONFIG_* env, so the token never reaches argv/stdout/stderr.
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    case "$url" in
      https://*)
        _auth="${url#https://}"
        _auth="${_auth%%/*}"
        _auth="${_auth##*@}"
        _basic=$(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')
        export GIT_CONFIG_COUNT=1
        export GIT_CONFIG_KEY_0="http.https://$_auth/.extraheader"
        export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $_basic"
        ;;
    esac
  fi
  if ! "$GIT" clone "$url" "$src_root" >/dev/null 2>&1; then
    log "git clone failed for $url"
    exit 1
  fi
  if [ -n "$commit" ]; then
    if ! "$GIT" -C "$src_root" checkout "$commit" >/dev/null 2>&1; then
      log "git checkout failed for $commit"
      exit 1
    fi
  fi
fi
if [[ "$BUILD_CONTEXT" = /* ]]; then
  context_path="$BUILD_CONTEXT"
else
  context_path="$src_root/$BUILD_CONTEXT"
fi
context_path="${context_path%/}"
[ -z "$context_path" ] && context_path="$src_root"
if [[ "$BUILD_DOCKERFILE" = /* ]]; then
  dockerfile_path="$BUILD_DOCKERFILE"
else
  dockerfile_path="$src_root/$BUILD_DOCKERFILE"
fi
if [ ! -d "$context_path" ]; then
  log "build context not found: $context_path"
  exit 1
fi
progress 3 5 "construindo imagem"
log "building $BUILD_TAG from $context_path (dockerfile $dockerfile_path)"
if ! "$DOCKER" build -t "$BUILD_TAG" -f "$dockerfile_path" "$context_path"; then
  log "docker build failed"
  exit 1
fi
if ! image_id=$("$DOCKER" image inspect --format '{{.Id}}' "$BUILD_TAG" 2>/dev/null); then
  log "docker image inspect failed for $BUILD_TAG"
  exit 1
fi
image_id=$(printf '%s' "$image_id" | tr -d '[:space:]')
if [ -z "$image_id" ]; then
  log "empty image id for $BUILD_TAG"
  exit 1
fi
ref="$BUILD_TAG"
digest="$image_id"
# Etapa publish LOCAL (padrao desligado): so com PIPELINE_PUBLISH=1. Sem token
# de registry no ambiente, apenas avisa e mantem o artefato local; com token,
# faz login+push e o artefato aponta para a ref/digest REMOTE. Falha de push
# com token presente derruba o estagio (nunca deploya digest nao publicado).
progress 4 5 "publicando imagem"
if [ "${PIPELINE_PUBLISH:-0}" = "1" ]; then
  publish_tag="${PIPELINE_PUBLISH_TAG:-$BUILD_TAG}"
  publish_token="${PIPELINE_PUBLISH_TOKEN:-${GHCR_TOKEN:-}}"
  publish_host="${publish_tag%%/*}"
  publish_rest="${publish_tag#*/}"
  publish_user="${PIPELINE_PUBLISH_USER:-${publish_rest%%/*}}"
  if [ "$publish_tag" = "$publish_host" ] || ! printf '%s' "$publish_host" | grep -Eq '^[A-Za-z0-9.-]+(:[0-9]+)?$' || ! printf '%s' "$publish_host" | grep -Eq '\.|^localhost(:[0-9]+)?$'; then
    log "PIPELINE_PUBLISH=1 but publish tag has no registry host: $publish_tag (publish skipped, local artifact kept)"
  elif [ -z "$publish_token" ]; then
    log "PIPELINE_PUBLISH=1 but no registry token in env (PIPELINE_PUBLISH_TOKEN/GHCR_TOKEN); publish skipped, local artifact kept"
  else
    if [ "$publish_tag" != "$BUILD_TAG" ]; then
      if ! "$DOCKER" tag "$BUILD_TAG" "$publish_tag"; then
        log "docker tag $BUILD_TAG $publish_tag failed"
        exit 1
      fi
    fi
    if ! printf '%s' "$publish_token" | "$DOCKER" login "$publish_host" -u "$publish_user" --password-stdin >/dev/null 2>&1; then
      log "docker login to $publish_host failed"
      exit 1
    fi
    if ! "$DOCKER" push "$publish_tag" >/dev/null 2>&1; then
      log "docker push $publish_tag failed"
      exit 1
    fi
    remote_digest=$("$DOCKER" image inspect --format '{{index .RepoDigests 0}}' "$publish_tag" 2>/dev/null | sed 's/.*@//' || true)
    [ -n "$remote_digest" ] && digest="$remote_digest"
    ref="$publish_tag"
    log "published $ref digest $digest"
  fi
fi
progress 5 5 "publicando artefato"
jq -nc --arg ref "$ref" --arg digest "$digest" --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID" '{kind:"image", ref:$ref, digest:$digest, status:"found", pipeline:$pipeline, run_id:$run_id}'
