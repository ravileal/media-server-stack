#!/bin/bash
# ============================================================
# pipeline-capture-local.sh — hub-executor command (M2c local image connector)
#
# Resolves an image that is ALREADY on the local Docker daemon: it never pulls
# and never logs in, so no credential is ever handled by this command. The
# stdout object is the same image artifact produced by pipeline-capture.sh and
# consumed by the pipeline engine/deploy step.
#
# Env (never hardcoded):
#   EVENT_HUB_EVENT_ID        (required) id of the pipeline.requested event = run_id
#   DEPLOY_IMAGE              (optional) exact local ref to use; takes priority
#                             over the candidate list
#   LOCAL_IMAGE_CANDIDATES    (optional) comma/space/newline-separated ref list;
#                             the most recently created image present locally wins
#   LOCAL_IMAGE               (optional) single ref, used when the list is empty
#   PIPELINE_NAME             (default anime-tracker) pipeline field of the output
#   PIPELINE_DOCKER           (default docker) docker CLI/stand-in
#
# Flow:
#   1. build the candidate list (DEPLOY_IMAGE alone, or the list, or LOCAL_IMAGE);
#   2. `docker image inspect --format '{{.Id}} {{.Created}}' <ref>` each candidate,
#      skipping absent/failed ones; the digest is the inspect image id;
#   3. print ONE JSON object on stdout; every human log line goes to stderr.
#
# Output (stdout, exactly one object):
#   {"run_id","pipeline","stage":"capture","image","registry","digest","status":"found",
#    "kind":"image","ref":<chosen image>,"local_image_id":<local image id>,
#    "version":"","commit":"","source_ref":"","channel":"","tags":[],
#    "remote_digest":"","published":false}
#   `registry` is the first ref segment when the ref has one, else "local".
#   The local image id is carried in both `digest` (legacy) and `local_image_id`
#   (canonical) so deploy.sh can verify the running image by id.
#
# Exit codes:
#   0  image found and the artifact printed
#   64 missing EVENT_HUB_EVENT_ID; nothing is published
#   1  no image configured or none present locally, malformed image id, or a
#      docker CLI failure with no usable candidate; nothing is published
# ============================================================
set -euo pipefail

# The runner may hand a reduced PATH to a command; without this, docker/jq/date
# can silently vanish and the connector "succeed" doing nothing.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "capture-local: $*" >&2; }

RUN_ID="${EVENT_HUB_EVENT_ID:-}"
PIPELINE="${PIPELINE_NAME:-anime-tracker}"
DOCKER="${PIPELINE_DOCKER:-docker}"

if [ -z "$RUN_ID" ]; then
  log "missing EVENT_HUB_EVENT_ID (nothing published)"
  exit 64
fi

DEPLOY_IMAGE="${DEPLOY_IMAGE:-}"
CANDIDATES="${LOCAL_IMAGE_CANDIDATES:-}"
if [ -z "$CANDIDATES" ]; then
  CANDIDATES="${LOCAL_IMAGE:-}"
fi
if [ -n "$DEPLOY_IMAGE" ]; then
  CANDIDATES="$DEPLOY_IMAGE"
fi
if [ -z "$CANDIDATES" ]; then
  log "no image configured (set DEPLOY_IMAGE, LOCAL_IMAGE or LOCAL_IMAGE_CANDIDATES); nothing published"
  exit 1
fi

BEST_REF=""
BEST_DIGEST=""
BEST_TS=-1
FOUND=0

# Comma, space, tab and newline are all accepted separators. The loop runs in
# the current shell so the selected image survives the iteration.
while IFS= read -r candidate; do
  [ -n "$candidate" ] || continue
  if ! info=$("$DOCKER" image inspect --format '{{.Id}} {{.Created}}' "$candidate" 2>/dev/null); then
    log "image not present locally: $candidate"
    continue
  fi
  id="${info%% *}"
  created="${info#* }"
  if [[ ! "$id" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    log "invalid image id from docker for $candidate: $id"
    exit 1
  fi
  ts=$(date -d "$created" +%s 2>/dev/null || printf '0')
  if [ "$FOUND" = 0 ] || [ "$ts" -gt "$BEST_TS" ]; then
    BEST_REF="$candidate"
    BEST_DIGEST="$id"
    BEST_TS="$ts"
    FOUND=1
  fi
done < <(printf '%s\n' "$CANDIDATES" | tr ', \t' '\n\n\n' | sed '/^$/d')

if [ "$FOUND" = 0 ]; then
  log "no local image among candidates: $CANDIDATES"
  exit 1
fi

if [[ "$BEST_REF" == */* ]]; then
  REGISTRY="${BEST_REF%%/*}"
else
  REGISTRY="local"
fi

log "image=$BEST_REF digest=$BEST_DIGEST"

jq -nc \
  --arg run_id "$RUN_ID" \
  --arg pipeline "$PIPELINE" \
  --arg stage capture \
  --arg image "$BEST_REF" \
  --arg registry "$REGISTRY" \
  --arg digest "$BEST_DIGEST" \
  --arg status found \
  '{run_id: $run_id, pipeline: $pipeline, stage: $stage, image: $image,
    registry: $registry, digest: $digest, status: $status,
    kind: "image", ref: $image, local_image_id: $digest, version: "",
    commit: "", source_ref: "", channel: "", tags: [],
    remote_digest: "", published: false}'
