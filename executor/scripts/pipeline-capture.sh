#!/bin/bash
# ============================================================
# pipeline-capture.sh — hub-executor command (topic pipeline.requested)
#
# Resolves the digest of the published image WITHOUT the Docker socket: the
# activity `pipeline-poll` publishes `pipeline.requested`, and this command
# asks the registry for the manifest of the tag the deploy will pull. The
# output object becomes the `pipeline.deployable` event that `deploy` consumes.
#
# The command only resolves the artifact (and validates the credential when one
# is configured); it does not decide whether anything changed. `deploy.sh`
# compares the container image id before and after, so an unchanged tag is
# detected there.
#
# Env (never hardcoded):
#   PIPELINE_IMAGE         (required) image ref, registry/owner/repo[:tag]
#   EVENT_HUB_EVENT_ID     (required) id of the pipeline.requested event = run_id
#   PIPELINE_NAME          (default anime-tracker) pipeline field of the output
#   DEPLOY_REGISTRY        (default: first path segment of PIPELINE_IMAGE)
#   DEPLOY_REGISTRY_USER   (optional) registry user for Basic auth; set it
#   DEPLOY_REGISTRY_TOKEN  (optional) together with the token. Both set ->
#                          Basic auth; neither -> anonymous token request; only
#                          one of the two -> exit 1. The token is only ever
#                          written to the curl config on STDIN, never to argv,
#                          stdout or stderr
#   PIPELINE_REGISTRY_URL  (default https://<registry>) base URL; tests point
#                          this at a fake registry
#   PIPELINE_CURL          (default curl) curl binary/stand-in
#
# Flow:
#   1. GET  <base>/token?service=<registry>&scope=repository:<repo>:pull with
#      Basic auth when credentials are set, anonymously when they are not, via
#      `curl --config -` (any credential stays on stdin);
#   2. HEAD <base>/v2/<repo>/manifests/<tag> with Bearer auth and Accept for
#      BOTH the OCI index and the docker manifest list/v2 manifests, also via
#      `curl --config -`; the digest comes from the `Docker-Content-Digest`
#      response header (case-insensitive);
#   3. print ONE JSON object on stdout; every human log line goes to stderr.
#
# Output (stdout, exactly one object) — the canonical image artifact. The old
# fields are kept for the M1/M2a consumers; the pipeline contract fields are
# always present and mark the artifact as an unpublished capture (`published:false`):
#   {"run_id","pipeline","stage":"capture","image","registry","digest","status":"found",
#    "kind":"image","ref":<image>,"local_image_id":"","version":"","commit":"",
#    "source_ref":"","channel":"","tags":[],"remote_digest":<digest>,"published":false}
# The remote digest is pinned in `remote_digest` so a common/remote deploy can
# resolve `<repo>@<digest>` without trusting the mutable capture tag.
#
# Exit codes:
#   0  digest resolved and the event printed
#   64 invalid env: no PIPELINE_IMAGE or no EVENT_HUB_EVENT_ID, or an image
#      without a registry/owner part (a bare local tag is not deployable);
#      nothing is published and no request is made
#   1  auth/network/parse failure (token endpoint refused, manifest request,
#      half-configured credentials, missing or malformed digest); nothing is
#      published
# ============================================================
set -euo pipefail

# The runner may hand a reduced PATH to a command; without this, curl/jq can
# silently vanish and the capture "succeed" doing nothing.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "capture: $*" >&2; }

RUN_ID="${EVENT_HUB_EVENT_ID:-}"
IMAGE="${PIPELINE_IMAGE:-}"
PIPELINE="${PIPELINE_NAME:-anime-tracker}"
REGISTRY_USER="${DEPLOY_REGISTRY_USER:-}"
REGISTRY_TOKEN="${DEPLOY_REGISTRY_TOKEN:-}"

missing=""
if [ -z "$IMAGE" ]; then
  missing="PIPELINE_IMAGE"
fi
if [ -z "$RUN_ID" ]; then
  if [ -n "$missing" ]; then
    missing="$missing, EVENT_HUB_EVENT_ID"
  else
    missing="EVENT_HUB_EVENT_ID"
  fi
fi
if [ -n "$missing" ]; then
  log "missing $missing (nothing published)"
  exit 64
fi

# Parse registry/owner/repo:tag. M1 refs are ghcr.io-style, so the first path
# segment is the registry and there is no registry port. A bare local tag has
# no registry to query, so it is invalid rather than silently treated as Hub.
if [[ "$IMAGE" != */* ]]; then
  log "invalid PIPELINE_IMAGE=$IMAGE (need registry/owner/repo[:tag], a local tag is not deployable)"
  exit 64
fi
FIRST="${IMAGE%%/*}"
REST="${IMAGE#*/}"
if [ -z "$FIRST" ] || [ -z "$REST" ]; then
  log "invalid PIPELINE_IMAGE=$IMAGE (empty registry or repository)"
  exit 64
fi
REGISTRY="${DEPLOY_REGISTRY:-$FIRST}"
if [[ "$REST" == *:* ]]; then
  REPO="${REST%:*}"
  TAG="${REST##*:}"
else
  REPO="$REST"
  TAG="latest"
fi
if [ -z "$REPO" ] || [ -z "$TAG" ]; then
  log "invalid PIPELINE_IMAGE=$IMAGE (empty repository or tag)"
  exit 64
fi

# Credentials are optional: a public registry answers the token endpoint
# anonymously. Half a credential is ambiguous, so it is rejected before any
# request instead of silently falling back to anonymous.
if [ -n "$REGISTRY_USER" ] && [ -z "$REGISTRY_TOKEN" ]; then
  log "DEPLOY_REGISTRY_USER is set but DEPLOY_REGISTRY_TOKEN is empty (set both or neither); nothing published"
  exit 1
fi
if [ -z "$REGISTRY_USER" ] && [ -n "$REGISTRY_TOKEN" ]; then
  log "DEPLOY_REGISTRY_TOKEN is set but DEPLOY_REGISTRY_USER is empty (set both or neither); nothing published"
  exit 1
fi

BASE="${PIPELINE_REGISTRY_URL:-https://$REGISTRY}"
BASE="${BASE%/}"
CURL="${PIPELINE_CURL:-curl}"

# curl config strings are quoted: a backslash or double quote in a credential
# must not terminate the value and inject another option.
cfg_escape() { # cfg_escape <value>
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '%s' "$value"
}

TOKEN_URL="$BASE/token?service=$REGISTRY&scope=repository:$REPO:pull"
if [ -n "$REGISTRY_USER" ]; then
  TOKEN_CFG=$(printf 'user = "%s"\nurl = "%s"\nsilent\nshow-error\nfail\n' \
    "$(cfg_escape "$REGISTRY_USER:$REGISTRY_TOKEN")" \
    "$(cfg_escape "$TOKEN_URL")")
else
  # No user line at all: curl sends no Authorization header, which is what a
  # public registry expects from an anonymous pull.
  TOKEN_CFG=$(printf 'url = "%s"\nsilent\nshow-error\nfail\n' \
    "$(cfg_escape "$TOKEN_URL")")
fi

if ! token_json=$(printf '%s' "$TOKEN_CFG" | "$CURL" --config -); then
  if [ -n "$REGISTRY_USER" ]; then
    log "token request failed for $REGISTRY (check DEPLOY_REGISTRY_USER/DEPLOY_REGISTRY_TOKEN)"
  else
    log "token request failed for $REGISTRY (anonymous access refused; set DEPLOY_REGISTRY_USER/DEPLOY_REGISTRY_TOKEN for a private image)"
  fi
  exit 1
fi
if ! TOKEN=$(printf '%s' "$token_json" | jq -r '.token // empty' 2>/dev/null); then
  log "token response from $REGISTRY is not JSON"
  exit 1
fi
if [ -z "$TOKEN" ]; then
  log "token response from $REGISTRY carries no token"
  exit 1
fi

ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"
MANIFEST_URL="$BASE/v2/$REPO/manifests/$TAG"
MANIFEST_CFG=$(printf 'url = "%s"\nheader = "Authorization: Bearer %s"\nheader = "Accept: %s"\nsilent\nshow-error\nfail\nhead\ndump-header = "-"\n' \
  "$(cfg_escape "$MANIFEST_URL")" \
  "$(cfg_escape "$TOKEN")" \
  "$(cfg_escape "$ACCEPT")")

if ! headers=$(printf '%s' "$MANIFEST_CFG" | "$CURL" --config -); then
  log "manifest request failed for $REGISTRY/$REPO:$TAG"
  exit 1
fi

# Header names are case-insensitive; the value is read, never echoed.
DIGEST=$(printf '%s\n' "$headers" \
  | tr -d '\r' \
  | grep -i '^docker-content-digest:' \
  | head -n1 \
  | sed 's/^[^:]*:[[:space:]]*//' \
  | tr -d '[:space:]' || true)
if [[ ! "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  log "no usable Docker-Content-Digest for $REGISTRY/$REPO:$TAG"
  exit 1
fi

log "image=$IMAGE digest=$DIGEST"

jq -nc \
  --arg run_id "$RUN_ID" \
  --arg pipeline "$PIPELINE" \
  --arg stage capture \
  --arg image "$IMAGE" \
  --arg registry "$REGISTRY" \
  --arg digest "$DIGEST" \
  --arg status found \
  '{run_id: $run_id, pipeline: $pipeline, stage: $stage, image: $image,
    registry: $registry, digest: $digest, status: $status,
    kind: "image", ref: $image, local_image_id: "", version: "",
    commit: "", source_ref: "", channel: "", tags: [],
    remote_digest: $digest, published: false}'
