#!/bin/bash
# ============================================================
# pipeline-gates.sh — hub-executor command (gated mode)
#
# Runs the repository gates (the same lane CI runs: lint, typecheck, test,
# contracts — `node scripts/gate.sh`) against the source artifact handed over
# by the checkout stage, BEFORE any image is built or deployed. The gated
# pipeline order is checkout -> gates -> build -> deploy, so a red gate means
# nothing is built and production keeps running the previous image.
#
# Gate container layout support: works with repos that have a root
# package.json (pnpm install) and with the liveplay layout, which has no root
# package.json and keeps Node deps in packages/player-ui (npm --prefix install,
# no pnpm install). The container installs the apt baseline sqlite3 python3
# python3-pytest python3-pysubs2 jq curl git ffmpeg and exports a fixed non-secret git identity
# (GIT_AUTHOR_*/GIT_COMMITTER_*) for tests that create throwaway commits.
#
# The checkout from the previous stage lives in that stage's disposable
# container, so this command re-materializes the tree inside a shared Docker
# volume: clone (git image) -> optional commit checkout -> gates (node image
# with the volume mounted at /work/src). The volume is recreated per run
# (`rm -rf /work/src` inside the clone step).
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT          (required) source artifact JSON from checkout:
#                               {"kind":"source","ref":<url>,"commit":<sha>,...}
#   GITHUB_TOKEN                (optional) clone credential; injected into the
#                               clone container through GIT_CONFIG_* env entries
#                               (scoped http.extraheader, value passed by name
#                               only), never in the URL, argv, stdout or stderr
#   PIPELINE_GATES_IMAGE        (default node:26-slim) gates runtime image
#   PIPELINE_GATES_GIT_IMAGE    (default alpine/git:latest) clone image
#   PIPELINE_GATES_VOLUME       (default event-hub-gates-work) shared volume
#   PIPELINE_DOCKER             (default docker) docker CLI/stand-in
#
# Output (stdout, exactly one object): the input source artifact unchanged, so
# the build stage receives it as EVENT_HUB_ARTIFACT. Gate output goes to stderr.
#
# Exit codes:
#   0  gates passed, artifact echoed
#   64 missing EVENT_HUB_ARTIFACT
#   1  malformed artifact, wrong kind, clone/checkout failure or gate failure
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "gates: $*" >&2; }

ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
DOCKER="${PIPELINE_DOCKER:-docker}"
GIT_IMAGE="${PIPELINE_GATES_GIT_IMAGE:-alpine/git:latest}"
NODE_IMAGE="${PIPELINE_GATES_IMAGE:-node:26-slim}"
VOLUME="${PIPELINE_GATES_VOLUME:-event-hub-gates-work}"
TOKEN="${GITHUB_TOKEN:-}"

if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (nothing to gate)"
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

# Clone (and pin the commit) inside the shared volume. The credential travels
# as git config via GIT_CONFIG_* env names only (scoped http.extraheader, like
# pipeline-source-github/pipeline-build); the URL stays credential-free and the
# token never reaches argv/stdout/stderr.
export GIT_TERMINAL_PROMPT=0
clone_env=(-e GIT_TERMINAL_PROMPT)
if [ -n "$TOKEN" ]; then
  SCOPE=""
  case "$url" in
    *://*)
      scheme="${url%%://*}"
      authority="${url#*://}"
      authority="${authority%%/*}"
      authority="${authority##*@}"
      if [ -n "$scheme" ] && [ -n "$authority" ]; then
        SCOPE="$scheme://$authority/"
      fi
      ;;
  esac
  if [ -n "$SCOPE" ]; then
    _basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="http.$SCOPE.extraheader"
    export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $_basic"
    clone_env+=(-e GIT_CONFIG_COUNT -e GIT_CONFIG_KEY_0 -e GIT_CONFIG_VALUE_0)
  else
    log "GITHUB_TOKEN ignored for non-HTTP URL (no credential config injected)"
  fi
fi
clone_script='u=$1; rm -rf /work/src; git clone "$u" /work/src; if [ -n "$2" ]; then git -C /work/src checkout "$2"; fi'
if ! "$DOCKER" run --rm --entrypoint sh -v "$VOLUME:/work" "${clone_env[@]}" "$GIT_IMAGE" -c "$clone_script" _ "$url" "$commit" >/dev/null; then
  log "clone failed for $url"
  exit 1
fi

# Gates: install per repository layout and run the same script CI runs. All
# output to stderr so stdout stays exactly the artifact object. The gate
# container carries the apt baseline needed by Python/shell/ffmpeg test suites
# (sqlite3, python3, python3-pytest, python3-pysubs2, jq, curl, git, ffmpeg) and a fixed,
# non-secret git identity for tests that create throwaway commits. Node deps:
# a root package.json keeps the pnpm path (packageManager version or 10.33.2);
# repos without a root package.json (liveplay) install only
# packages/player-ui when present and skip pnpm install entirely.
if ! "$DOCKER" run --rm -v "$VOLUME:/work" -w /work/src \
      -e COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
      -e "GIT_AUTHOR_NAME=Pipeline Gate" \
      -e "GIT_AUTHOR_EMAIL=pipeline-gate@localhost" \
      -e "GIT_COMMITTER_NAME=Pipeline Gate" \
      -e "GIT_COMMITTER_EMAIL=pipeline-gate@localhost" "$NODE_IMAGE" \
      sh -c 'apt-get update >/dev/null 2>&1; apt-get install -y -qq sqlite3 python3 python3-pytest python3-pysubs2 jq curl git ffmpeg >/dev/null 2>&1; if [ -f package.json ]; then v=$(node -p "require(\"./package.json\").packageManager||\"\"" 2>/dev/null | sed -n "s/^pnpm@//p"); [ -z "$v" ] && v=10.33.2; npm install -g "pnpm@$v" >/dev/null 2>&1; pnpm install --frozen-lockfile --reporter=silent 2>&1 || { echo "pnpm install failed" >&2; exit 1; }; elif [ -f packages/player-ui/package.json ]; then npm --prefix packages/player-ui install --no-audit --no-fund >/dev/null 2>&1 || { echo "npm install packages/player-ui failed" >&2; exit 1; }; fi; if [ -f scripts/gate.sh ]; then node scripts/gate.sh > /tmp/gate.out 2>&1; elif [ -f scripts/gate-translator.sh ]; then bash scripts/gate-translator.sh > /tmp/gate.out 2>&1; else node scripts/gate.sh > /tmp/gate.out 2>&1; fi; rc=$?; tail -200 /tmp/gate.out; exit $rc' >&2; then
  log "gates failed"
  exit 1
fi

printf '%s\n' "$ARTIFACT"
