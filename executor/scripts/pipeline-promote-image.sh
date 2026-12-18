#!/bin/bash
# ============================================================
# pipeline-promote-image.sh — hub-executor command (promote stage)
#
# Separate, auditable promotion of the mutable `latest` tag. It runs ONLY
# after a green smoke of the published digest and NEVER for prerelease:
#   - published artifact must be channel=stable with exact X.Y.Z version;
#   - smoke evidence (kind=smoke) must have passed:true and the SAME digest,
#     version and commit as the published artifact;
#   - `latest` is moved to repo@<remote_digest> through pull/tag/push and then
#     confirmed via registry manifest HEAD (pipeline-capture.sh); immutable
#     tags are not touched;
#   - prerelease or missing/red/mismatched smoke is refused by name;
#   - failure leaves EMPTY stdout (no promotion artifact).
#
# Inputs:
#   EVENT_HUB_ARTIFACT          published image artifact, or the smoke artifact
#                               (when PIPELINE_PUBLISH_ARTIFACT is set)
#   PIPELINE_SMOKE_ARTIFACT     smoke evidence JSON (kind=smoke)
#   PIPELINE_PUBLISH_ARTIFACT   optional published artifact when
#                               EVENT_HUB_ARTIFACT is the smoke artifact
#   PIPELINE_IMAGE_REPO         optional registry/owner/pkg (defaults to the
#                               repo part of artifact.ref)
#   PIPELINE_PROMOTE_PRERELEASE_POLICY  (optional) `skip` lets a pipeline run
#                               prerelease through this stage as an explicit
#                               passed:true/result:skipped artifact carrying the
#                               published+smoke artifacts (never moves latest);
#                               absent keeps the direct contract: prerelease is
#                               refused with exit 64
#   PIPELINE_REQUIRE_COMPAT     (default 0) when 1, the smoke artifact must carry
#                               a green compat evidence object (F1.6 hub x
#                               manifest matrix). A failed matrix, including
#                               latest x develop red, always blocks promotion
#                               even when the flag is unset.
#   PIPELINE_PUBLISH_TOKEN / GHCR_TOKEN (required) registry token
#   PIPELINE_PUBLISH_USER       optional, defaults to owner
#   PIPELINE_DOCKER (default docker), PIPELINE_NAME, EVENT_HUB_EVENT_ID/RUN_ID,
#   PIPELINE_REGISTRY_URL / PIPELINE_CURL (passed to pipeline-capture.sh)
#
# Output (stdout, exactly one object):
#   {"kind":"promote","stage":"promote","passed":true,"result":"promoted",
#    "channel":"stable","tag":"latest","digest":<remote digest>,
#    "remote_digest":<remote digest>,"image":"<repo>:latest",
#    "version":...,"commit":...,"local_image_id":...,
#    "previous_latest":<digest|"">,"tags":{"latest":<digest>}, ...}
#
# Exit codes: 0 promoted+confirmed; 64 invalid input/refused contract;
# 1 login/pull/push/confirmation failure.
# ============================================================
set -euo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/lib/image-publish.sh" ]; then
  echo "promote-image: missing helper $SCRIPT_DIR/lib/image-publish.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/image-publish.sh"
if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "promote-image: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
release_load_inputs

log() { printf 'promote-image: %s\n' "$*" >&2; }

EVENT_ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-release}"
DOCKER="${PIPELINE_DOCKER:-docker}"
TOKEN="${PIPELINE_PUBLISH_TOKEN:-${GHCR_TOKEN:-}}"

ARTIFACT="$EVENT_ARTIFACT"
SMOKE_JSON="${PIPELINE_SMOKE_ARTIFACT:-}"
if [ -n "$EVENT_ARTIFACT" ] && printf '%s' "$EVENT_ARTIFACT" | jq -e '.kind == "smoke"' >/dev/null 2>&1; then
  SMOKE_JSON="$EVENT_ARTIFACT"
  ARTIFACT="${PIPELINE_PUBLISH_ARTIFACT:-${PIPELINE_IMAGE_ARTIFACT:-}}"
  if [ -z "$ARTIFACT" ]; then
    ARTIFACT=$(printf '%s' "$EVENT_ARTIFACT" | jq -c '.image_artifact // empty' 2>/dev/null || true)
  fi
fi

if [ -z "$ARTIFACT" ]; then
  log "missing published image artifact (EVENT_HUB_ARTIFACT or PIPELINE_PUBLISH_ARTIFACT)"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid published image artifact (not JSON)"
  exit 1
fi
if [ "$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')" != "image" ]; then
  log "unsupported artifact kind (want published image artifact)"
  exit 1
fi
if [ "$(printf '%s' "$ARTIFACT" | jq -r '.published // false')" != "true" ]; then
  log "promote requires a published image artifact (published:true)"
  exit 64
fi
DIGEST=$(printf '%s' "$ARTIFACT" | jq -r '.remote_digest // empty')
if ! ip_is_sha256 "$DIGEST"; then
  log "invalid or missing artifact remote_digest"
  exit 64
fi
VERSION=$(printf '%s' "$ARTIFACT" | jq -r '.version // empty')
COMMIT=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
CHANNEL=$(printf '%s' "$ARTIFACT" | jq -r '.channel // empty')
LOCAL_IMAGE_ID=$(printf '%s' "$ARTIFACT" | jq -r '.local_image_id // empty')
ARTIFACT_REF=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
if [ -z "$VERSION" ] || [ -z "$COMMIT" ]; then
  log "artifact missing version/commit pin"
  exit 64
fi
PRERELEASE_SKIP=0
case "$CHANNEL" in
  stable) ;;
  prerelease)
    if [ "${PIPELINE_PROMOTE_PRERELEASE_POLICY:-}" = "skip" ]; then
      PRERELEASE_SKIP=1
      if ! ip_validate_release prerelease "$VERSION" promote-image >/dev/null 2>&1; then
        log "promote refused: prerelease artifact has invalid version '$VERSION'"
        exit 64
      fi
      if [ -n "${PIPELINE_RELEASE_CHANNEL:-}" ] && [ "$PIPELINE_RELEASE_CHANNEL" != "prerelease" ]; then
        log "promote refused: PIPELINE_RELEASE_CHANNEL=$PIPELINE_RELEASE_CHANNEL is not prerelease"
        exit 64
      fi
    else
      log "promote refused: channel=prerelease never moves latest"
      exit 64
    fi
    ;;
  *)
    log "promote refused: artifact channel '${CHANNEL:-<empty>}' (only stable may move latest)"
    exit 64
    ;;
esac
if [ "$PRERELEASE_SKIP" != "1" ]; then
  if ! ip_validate_release stable "$VERSION" promote-image >/dev/null 2>&1; then
    log "promote refused: stable artifact has invalid/prerelease version '$VERSION'"
    exit 64
  fi
  if [ -n "${PIPELINE_RELEASE_CHANNEL:-}" ] && [ "$PIPELINE_RELEASE_CHANNEL" != "stable" ]; then
    log "promote refused: PIPELINE_RELEASE_CHANNEL=$PIPELINE_RELEASE_CHANNEL is not stable"
    exit 64
  fi
fi

if [ -z "$SMOKE_JSON" ]; then
  log "missing smoke evidence (PIPELINE_SMOKE_ARTIFACT); promotion requires green smoke"
  exit 64
fi
if ! printf '%s' "$SMOKE_JSON" | jq -e . >/dev/null 2>&1; then
  log "invalid smoke evidence (not JSON)"
  exit 1
fi
if [ "$(printf '%s' "$SMOKE_JSON" | jq -r '.kind // empty')" != "smoke" ]; then
  log "smoke evidence is not kind=smoke"
  exit 64
fi
if [ "$(printf '%s' "$SMOKE_JSON" | jq -r '.passed // false')" != "true" ]; then
  log "promote blocked: smoke did not pass (smoke.passed != true)"
  exit 1
fi
SMOKE_DIGEST=$(printf '%s' "$SMOKE_JSON" | jq -r '.digest // empty')
SMOKE_VERSION=$(printf '%s' "$SMOKE_JSON" | jq -r '.version // empty')
SMOKE_COMMIT=$(printf '%s' "$SMOKE_JSON" | jq -r '.commit // empty')
SMOKE_CHANNEL=$(printf '%s' "$SMOKE_JSON" | jq -r '.channel // empty')
if [ "$SMOKE_DIGEST" != "$DIGEST" ]; then
  log "promote blocked: smoke digest $SMOKE_DIGEST does not match artifact digest $DIGEST"
  exit 1
fi
if [ "$SMOKE_VERSION" != "$VERSION" ]; then
  log "promote blocked: smoke version '$SMOKE_VERSION' does not match artifact version '$VERSION'"
  exit 1
fi
if [ "$SMOKE_COMMIT" != "$COMMIT" ]; then
  log "promote blocked: smoke commit '$SMOKE_COMMIT' does not match artifact commit '$COMMIT'"
  exit 1
fi
if [ -n "$SMOKE_CHANNEL" ] && [ "$SMOKE_CHANNEL" != "$CHANNEL" ]; then
  log "promote blocked: smoke channel '$SMOKE_CHANNEL' does not match artifact channel '$CHANNEL'"
  exit 1
fi

# F1.6: promotion of latest is blocked when the hub x manifest compatibility
# matrix is red (specifically latest x develop), and a required compat
# evidence must be present on the smoke artifact.
if printf '%s' "$SMOKE_JSON" | jq -e 'has("compat")' >/dev/null 2>&1; then
  compat_passed=$(printf '%s' "$SMOKE_JSON" | jq -r '.compat.passed // false')
  compat_blocked=$(printf '%s' "$SMOKE_JSON" | jq -r '.compat.promotion_blocked // false')
  compat_latest_dev=$(printf '%s' "$SMOKE_JSON" | jq -r '
    if (.compat.matrix | type) == "array" then
      ([.compat.matrix[] | select(.hub == "latest" and .manifest == "develop")] | length) > 0 and
      ([.compat.matrix[] | select(.hub == "latest" and .manifest == "develop" and .passed == true)] | length) > 0
    else false end')
  if [ "$compat_passed" != "true" ] || [ "$compat_blocked" = "true" ] || [ "$compat_latest_dev" != "true" ]; then
    log "promote blocked: compat matrix red (latest x develop failed or compat.passed != true)"
    exit 1
  fi
elif [ "${PIPELINE_REQUIRE_COMPAT:-0}" = "1" ]; then
  log "promote blocked: missing compat evidence (F1.6 hub x manifest matrix required)"
  exit 64
fi

if [ "$PRERELEASE_SKIP" = "1" ]; then
  log "channel=$CHANNEL tag=latest digest=$DIGEST version=$VERSION commit=$COMMIT result=skipped (prerelease never moves latest)"
  jq -nc \
    --arg digest "$DIGEST" \
    --arg image "${ARTIFACT_REF:-}" \
    --arg version "$VERSION" \
    --arg commit "$COMMIT" \
    --arg local_image_id "$LOCAL_IMAGE_ID" \
    --arg pipeline "$PIPELINE" \
    --arg run_id "${RUN_ID:-release}" \
    --argjson image_artifact "$ARTIFACT" \
    --argjson smoke_artifact "$SMOKE_JSON" \
    '{kind:"promote", stage:"promote", passed:true, result:"skipped",
      channel:"prerelease", tag:"", digest:$digest, remote_digest:$digest,
      image:$image, version:$version, commit:$commit,
      local_image_id:$local_image_id, previous_latest:"", tags:{},
      image_artifact:$image_artifact, smoke_artifact:$smoke_artifact,
      pipeline:$pipeline, run_id:$run_id}'
  exit 0
fi

REF_REPO="${ARTIFACT_REF%%@*}"
if [ -n "${PIPELINE_IMAGE_REPO:-}" ]; then
  REPO="$PIPELINE_IMAGE_REPO"
  if [ -n "$REF_REPO" ] && [ "$REF_REPO" != "$PIPELINE_IMAGE_REPO" ]; then
    log "PIPELINE_IMAGE_REPO ($PIPELINE_IMAGE_REPO) does not match artifact ref repo ($REF_REPO)"
    exit 64
  fi
else
  REPO="$REF_REPO"
fi
if ! ip_parse_repo "$REPO"; then
  log "invalid image repo '$REPO' (want registry/owner/package)"
  exit 64
fi
if [ -z "$TOKEN" ]; then
  log "missing registry token (PIPELINE_PUBLISH_TOKEN/GHCR_TOKEN); promotion refused"
  exit 64
fi

USER_NAME="${PIPELINE_PUBLISH_USER:-$IP_OWNER}"
ip_docker_login "$DOCKER" "$IP_REGISTRY" "$USER_NAME" "$TOKEN" promote-image || exit 1

REF="${REPO}@${DIGEST}"
PREVIOUS_LATEST=""
if previous_out=$(ip_resolve_digest "$SCRIPT_DIR" "${REPO}:latest" "$USER_NAME" "$TOKEN" promote-image "$RUN_ID" "$PIPELINE" 2>/dev/null); then
  PREVIOUS_LATEST="$previous_out"
fi

if ! "$DOCKER" pull "$REF" >/dev/null 2>&1; then
  log "docker pull failed for $REF (nothing promoted)"
  exit 1
fi
if ! "$DOCKER" tag "$REF" "${REPO}:latest" >/dev/null 2>&1; then
  log "docker tag failed for ${REPO}:latest (nothing promoted)"
  exit 1
fi
if ! "$DOCKER" push "${REPO}:latest" >/dev/null 2>&1; then
  log "docker push failed for ${REPO}:latest (nothing promoted)"
  exit 1
fi
if ! latest_digest=$(ip_resolve_digest "$SCRIPT_DIR" "${REPO}:latest" "$USER_NAME" "$TOKEN" promote-image "$RUN_ID" "$PIPELINE"); then
  log "confirmation failed: could not resolve ${REPO}:latest after push"
  exit 1
fi
if [ "$latest_digest" != "$DIGEST" ]; then
  log "confirmation failed: ${REPO}:latest resolves to $latest_digest (expected $DIGEST)"
  exit 1
fi

log "channel=$CHANNEL tag=latest digest=$DIGEST version=$VERSION commit=$COMMIT result=promoted"
jq -nc \
  --arg digest "$DIGEST" \
  --arg image "${REPO}:latest" \
  --arg version "$VERSION" \
  --arg commit "$COMMIT" \
  --arg local_image_id "$LOCAL_IMAGE_ID" \
  --arg previous_latest "$PREVIOUS_LATEST" \
  --arg pipeline "$PIPELINE" \
  --arg run_id "${RUN_ID:-release}" \
  --argjson image_artifact "$ARTIFACT" \
  --argjson smoke_artifact "$SMOKE_JSON" \
  '{kind:"promote", stage:"promote", passed:true, result:"promoted",
    channel:"stable", tag:"latest", digest:$digest, remote_digest:$digest,
    image:$image, version:$version, commit:$commit,
    local_image_id:$local_image_id, previous_latest:$previous_latest,
    tags:{latest:$digest}, image_artifact:$image_artifact,
    smoke_artifact:$smoke_artifact, pipeline:$pipeline, run_id:$run_id}'
