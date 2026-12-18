#!/bin/bash
# ============================================================
# pipeline-publish-image.sh — hub-executor command (publish stage)
#
# Publishes a LOCAL image artifact produced by pipeline-build.sh to GHCR (or
# another OCI registry) only for an explicit release input. Common builds never
# reach this stage. Policy:
#   - explicit release: PIPELINE_RELEASE_VERSION (exact semver),
#     PIPELINE_RELEASE_CHANNEL (stable|prerelease), PIPELINE_RELEASE_COMMIT
#     (must match the built artifact commit);
#   - immutable tags only: v<version> plus optional stable immutable aliases
#     from PIPELINE_RELEASE_TAGS (never latest, :local or mutable X.Y);
#   - prerelease publishes ONLY the exact tag v<version>;
#   - login through `docker login --password-stdin`; token is read from
#     PIPELINE_PUBLISH_TOKEN or GHCR_TOKEN and never enters argv/URL/log;
#   - every pushed tag is confirmed through the registry manifest HEAD (via
#     pipeline-capture.sh); all tags must resolve to the same remote digest;
#     a push/registry failure exits non-zero with EMPTY stdout (no partial
#     artifact).
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT          (required) local image artifact from build
#                               (kind=image, published=false, local_image_id,
#                               ref, version/commit, commit pin)
#   PIPELINE_IMAGE_REPO         (required) registry/owner/pkg (no tag)
#   PIPELINE_RELEASE_VERSION    (required; also EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION)
#                               X.Y.Z or X.Y.Z-beta.N
#   PIPELINE_RELEASE_CHANNEL    (required; also EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL)
#                               stable|prerelease
#   PIPELINE_RELEASE_COMMIT     (optional; also EVENT_HUB_INPUT_PIPELINE_RELEASE_COMMIT)
#                               commit pin; must match artifact
#   PIPELINE_RELEASE_TAGS       (optional) stable immutable alias tags
#   PIPELINE_PUBLISH_TOKEN / GHCR_TOKEN (required) registry token
#   PIPELINE_PUBLISH_USER       (optional, default owner segment)
#   EVENT_HUB_EVENT_ID/RUN_ID, PIPELINE_NAME, PIPELINE_DOCKER (default docker),
#   PIPELINE_REGISTRY_URL / PIPELINE_CURL (passed to pipeline-capture.sh)
#
# Output (stdout, exactly one object):
#   {"kind":"image","stage":"publish","ref":"<repo>@<digest>",
#    "local_image_id":<local id>,"remote_digest":<digest>,"digest":<digest>,
#    "version":<v>,"commit":<sha>,"channel":<ch>,
#    "tags":{"vX.Y.Z":"sha256:...",...},"published":true,
#    "status":"found","pipeline":<name>,"run_id":<id>}
#
# Exit codes:
#   0  all tags pushed and confirmed on the same remote digest
#   64 missing/invalid release, repo, token or local artifact contract
#   1  local image missing, docker login/tag/push failure, registry digest
#      confirmation failure or digest divergence
# ============================================================
set -euo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/lib/image-publish.sh" ]; then
  echo "publish-image: missing helper $SCRIPT_DIR/lib/image-publish.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/image-publish.sh"
if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "publish-image: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
release_load_inputs

log() { printf 'publish-image: %s\n' "$*" >&2; }

ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-release}"
DOCKER="${PIPELINE_DOCKER:-docker}"
REPO="${PIPELINE_IMAGE_REPO:-}"
VERSION="${PIPELINE_RELEASE_VERSION:-}"
CHANNEL="${PIPELINE_RELEASE_CHANNEL:-}"
RELEASE_COMMIT="${PIPELINE_RELEASE_COMMIT:-}"
EXTRA_TAGS="${PIPELINE_RELEASE_TAGS:-}"
TOKEN="${PIPELINE_PUBLISH_TOKEN:-${GHCR_TOKEN:-}}"

if [ -z "$VERSION" ]; then
  log "missing release input: PIPELINE_RELEASE_VERSION is required (common builds stay local)"
  exit 64
fi
if [ -z "$CHANNEL" ]; then
  log "missing release input: PIPELINE_RELEASE_CHANNEL (stable|prerelease) is required"
  exit 64
fi
ip_validate_release "$CHANNEL" "$VERSION" publish-image || exit 64

if [ -z "$REPO" ]; then
  log "missing PIPELINE_IMAGE_REPO (registry/owner/package)"
  exit 64
fi
if ! ip_parse_repo "$REPO"; then
  log "invalid PIPELINE_IMAGE_REPO '$REPO' (want registry/owner/package; :local/:latest/tags refused)"
  exit 64
fi
ip_release_tags "$CHANNEL" "$VERSION" "$EXTRA_TAGS" publish-image || exit 64

if [ -z "$TOKEN" ]; then
  log "missing registry token (PIPELINE_PUBLISH_TOKEN/GHCR_TOKEN); publish refused"
  exit 64
fi
if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (local image artifact required)"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid EVENT_HUB_ARTIFACT (not JSON)"
  exit 1
fi
kind=$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')
if [ "$kind" != "image" ]; then
  log "unsupported artifact kind '${kind:-<empty>}' (want local image artifact)"
  exit 1
fi
published=$(printf '%s' "$ARTIFACT" | jq -r '.published // false')
if [ "$published" = "true" ]; then
  log "artifact is already published; refusing to publish it again"
  exit 1
fi
LOCAL_IMAGE_ID=$(printf '%s' "$ARTIFACT" | jq -r '.local_image_id // empty')
if ! ip_is_sha256 "$LOCAL_IMAGE_ID"; then
  log "invalid or missing artifact local_image_id"
  exit 1
fi
LOCAL_REF=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
ARTIFACT_VERSION=$(printf '%s' "$ARTIFACT" | jq -r '.version // empty')
ARTIFACT_COMMIT=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
ARTIFACT_CHANNEL=$(printf '%s' "$ARTIFACT" | jq -r '.channel // empty')
if [ -n "$ARTIFACT_VERSION" ] && [ "$ARTIFACT_VERSION" != "$VERSION" ]; then
  log "release version '$VERSION' does not match artifact version '$ARTIFACT_VERSION'"
  exit 64
fi
if [ -n "$ARTIFACT_CHANNEL" ] && [ "$ARTIFACT_CHANNEL" != "$CHANNEL" ]; then
  log "release channel '$CHANNEL' does not match artifact channel '$ARTIFACT_CHANNEL'"
  exit 64
fi
if [ -n "$RELEASE_COMMIT" ] && [ -n "$ARTIFACT_COMMIT" ] && [ "$RELEASE_COMMIT" != "$ARTIFACT_COMMIT" ]; then
  log "release commit '$RELEASE_COMMIT' does not match artifact commit '$ARTIFACT_COMMIT'"
  exit 64
fi
COMMIT="${RELEASE_COMMIT:-$ARTIFACT_COMMIT}"
if [ -z "$COMMIT" ]; then
  log "missing commit pin (PIPELINE_RELEASE_COMMIT or artifact.commit required)"
  exit 64
fi

# The local image must exist and still be the exact built digest.
inspect_target="${LOCAL_REF:-$LOCAL_IMAGE_ID}"
actual_id=$("$DOCKER" image inspect --format '{{.Id}}' "$inspect_target" 2>/dev/null || true)
actual_id=$(printf '%s' "$actual_id" | tr -d '[:space:]')
if [ -z "$actual_id" ]; then
  log "local image missing: $inspect_target (nothing pushed)"
  exit 1
fi
if [ "$actual_id" != "$LOCAL_IMAGE_ID" ]; then
  log "local image digest mismatch for $inspect_target (artifact $LOCAL_IMAGE_ID, daemon $actual_id)"
  exit 1
fi

USER_NAME="${PIPELINE_PUBLISH_USER:-$IP_OWNER}"
ip_docker_login "$DOCKER" "$IP_REGISTRY" "$USER_NAME" "$TOKEN" publish-image || exit 1

for tag in "${IP_TAGS[@]}"; do
  target="${REPO}:${tag}"
  if ! "$DOCKER" tag "$LOCAL_IMAGE_ID" "$target" >/dev/null 2>&1; then
    log "docker tag failed for $target (nothing emitted)"
    exit 1
  fi
  if ! "$DOCKER" push "$target" >/dev/null 2>&1; then
    log "docker push failed for $target (publish partial refused; nothing emitted)"
    exit 1
  fi
done

REMOTE_DIGEST=""
for tag in "${IP_TAGS[@]}"; do
  target="${REPO}:${tag}"
  if ! tag_digest=$(ip_resolve_digest "$SCRIPT_DIR" "$target" "$USER_NAME" "$TOKEN" publish-image "$RUN_ID" "$PIPELINE"); then
    log "registry confirmation failed for $target (publish partial refused; nothing emitted)"
    exit 1
  fi
  if [ -z "$REMOTE_DIGEST" ]; then
    REMOTE_DIGEST="$tag_digest"
  elif [ "$tag_digest" != "$REMOTE_DIGEST" ]; then
    log "registry digest divergence for $target ($tag_digest != $REMOTE_DIGEST; publish refused)"
    exit 1
  fi
done

TAGS_JSON="{}"
for tag in "${IP_TAGS[@]}"; do
  TAGS_JSON=$(printf '%s' "$TAGS_JSON" | jq -c --arg tag "$tag" --arg digest "$REMOTE_DIGEST" '. + {($tag): $digest}')
done
log "published $REPO@$REMOTE_DIGEST tags=${IP_TAGS[*]} channel=$CHANNEL version=$VERSION"
jq -nc \
  --arg ref "$REPO@$REMOTE_DIGEST" \
  --arg local_image_id "$LOCAL_IMAGE_ID" \
  --arg remote_digest "$REMOTE_DIGEST" \
  --arg version "$VERSION" \
  --arg commit "$COMMIT" \
  --arg channel "$CHANNEL" \
  --argjson tags "$TAGS_JSON" \
  --arg pipeline "$PIPELINE" \
  --arg run_id "${RUN_ID:-release}" \
  '{kind:"image", stage:"publish", ref:$ref, local_image_id:$local_image_id,
    remote_digest:$remote_digest, digest:$remote_digest, version:$version,
    commit:$commit, channel:$channel, tags:$tags, published:true,
    status:"found", pipeline:$pipeline, run_id:$run_id}'
