#!/bin/bash
# ============================================================
# pipeline-sync-stack.sh — hub-executor command (media-stack pipeline)
#
# Deploys a media-stack checkout (the gated pipeline's checkout stage hands
# over a source artifact) into the running stack directory: executor scripts,
# the hub compose override and the freshly rendered events.json. Then it
# rebuilds the hub-executor image from the synced scripts and recreates the
# hub via pipeline-restart-hub.sh. This is how changes to the executor
# scripts or the pipeline definitions reach the live hub.
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT   (required) source artifact {"kind":"source",...}
#   STACK_DIR            (default /opt/stacks/anime2)
#   PIPELINE_STACK_RENDER_ARGS (default the anime2 render flags, space-split)
#   PIPELINE_RESTART_SCRIPT    (default /scripts/pipeline-restart-hub.sh)
#   GITHUB_TOKEN         (optional) clone credential (Basic extraheader)
#   PIPELINE_DOCKER      (default docker)
#   PIPELINE_GIT         (default git)
#
# Exit codes:
#   0  synced, executor image rebuilt, hub healthy after recreate
#   64 missing EVENT_HUB_ARTIFACT
#   1  malformed artifact, clone/render/build/restart failure
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "sync-stack: $*" >&2; }

ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
DOCKER="${PIPELINE_DOCKER:-docker}"
GIT="${PIPELINE_GIT:-git}"
STACK_DIR="${STACK_DIR:-/opt/stacks/anime2}"
RESTART_SCRIPT="${PIPELINE_RESTART_SCRIPT:-/scripts/pipeline-restart-hub.sh}"
TMP_ROOT="${PIPELINE_SYNC_TMP:-${TMPDIR:-/tmp}}"

if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (nothing to sync)"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid EVENT_HUB_ARTIFACT (not JSON)"
  exit 1
fi
kind=$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')
if [ "$kind" != "source" ]; then
  log "unsupported artifact kind: ${kind:-<empty>} (want source)"
  exit 1
fi
url=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
commit=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
if [ -z "$url" ]; then
  log "source artifact has no ref URL to clone"
  exit 1
fi

cleanup_dirs=()
cleanup() {
  for d in "${cleanup_dirs[@]:-}"; do
    [ -n "$d" ] && rm -rf "$d"
  done
}
trap cleanup EXIT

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

src_root=$(mktemp -d "$TMP_ROOT/pipeline-sync-stack.XXXXXX")
cleanup_dirs+=("$src_root")
if ! "$GIT" clone "$url" "$src_root/repo" >/dev/null 2>&1; then
  log "git clone failed for $url"
  exit 1
fi
if [ -n "$commit" ]; then
  if ! "$GIT" -C "$src_root/repo" checkout "$commit" >/dev/null 2>&1; then
    log "git checkout failed for $commit"
    exit 1
  fi
fi

mkdir -p "$STACK_DIR/executor/scripts"
cp -a "$src_root/repo/executor/scripts/." "$STACK_DIR/executor/scripts/"
cp "$src_root/repo/docker-compose.hub.yml" "$STACK_DIR/docker-compose.hub.yml"
log "synced executor scripts + hub compose to $STACK_DIR"

render_args="${PIPELINE_STACK_RENDER_ARGS:---stack headless --with translator --with anime-tracker --anime --without sonarr --deploy --pipelines anime-tracker,media-stack,event-hub}"
# shellcheck disable=SC2086
python3 "$src_root/repo/scripts/events-render.py" "$src_root/repo/scripts/events.json" \
  "$STACK_DIR/events.json" $render_args 2>&1 | tail -1 >&2
log "rendered events.json"

if ! "$DOCKER" build -t hub-executor:local "$src_root/repo/executor" >/dev/null 2>&1; then
  log "hub-executor image build failed"
  exit 1
fi
log "hub-executor:local rebuilt"

exec bash "$RESTART_SCRIPT"
