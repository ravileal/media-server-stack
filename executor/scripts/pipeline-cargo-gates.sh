#!/bin/bash
# ============================================================
# pipeline-cargo-gates.sh — hub-executor command (event-hub pipeline)
#
# Runs `cargo test` against the source artifact handed over by the checkout
# stage, before any image is built or deployed. The tree is materialized in
# the same shared Docker volume pipeline-gates.sh uses, then tested in a
# rust container.
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT          (required) source artifact {"kind":"source",...}
#   GITHUB_TOKEN                (optional) clone credential (by name only)
#   PIPELINE_CARGO_IMAGE        (default rust:1-slim) test runtime image
#   PIPELINE_GATES_GIT_IMAGE    (default alpine/git:latest) clone image
#   PIPELINE_GATES_VOLUME       (default event-hub-gates-work) shared volume
#   PIPELINE_DOCKER             (default docker)
#
# Output (stdout, exactly one object): the input source artifact unchanged.
#
# Exit codes:
#   0  cargo test passed, artifact echoed
#   64 missing EVENT_HUB_ARTIFACT
#   1  malformed artifact, wrong kind, clone/checkout/test failure
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "cargo-gates: $*" >&2; }

ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
DOCKER="${PIPELINE_DOCKER:-docker}"
GIT_IMAGE="${PIPELINE_GATES_GIT_IMAGE:-alpine/git:latest}"
RUST_IMAGE="${PIPELINE_CARGO_IMAGE:-rust:1-slim}"
VOLUME="${PIPELINE_GATES_VOLUME:-event-hub-gates-work}"
TOKEN="${GITHUB_TOKEN:-}"

if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (nothing to test)"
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

if [ -n "$TOKEN" ]; then
  export GIT_TOKEN="$TOKEN"
  clone_env=(-e GIT_TOKEN)
else
  clone_env=()
fi
clone_script='u=$1; if [ -n "${GIT_TOKEN:-}" ]; then u=$(printf "%s" "$u" | sed "s#^https://#https://x-access-token:${GIT_TOKEN}@#"); fi; rm -rf /work/src; git clone "$u" /work/src; if [ -n "$2" ]; then git -C /work/src checkout "$2"; fi'
if ! "$DOCKER" run --rm --entrypoint sh -v "$VOLUME:/work" "${clone_env[@]}" "$GIT_IMAGE" -c "$clone_script" _ "$url" "$commit" >/dev/null; then
  log "clone failed for $url"
  exit 1
fi

if ! "$DOCKER" run --rm -v "$VOLUME:/work" -w /work/src "$RUST_IMAGE" sh -c 'cargo test -- --test-threads=1' >&2; then
  log "cargo test failed"
  exit 1
fi

printf '%s\n' "$ARTIFACT"
