#!/bin/bash
# ============================================================
# pipeline-source-github.sh — hub-executor command (M2c GitHub source connector)
#
# Resolves a Git ref to a commit and prints the M2c `source` artifact on stdout.
# With SOURCE_CHECKOUT=1 it also clones the repository into a temporary
# directory; that directory is ephemeral (container/tmp) and is reported in the
# artifact so a later build step can use it. Nothing is written to a host stack
# directory, and no Docker socket is touched.
#
# Env (never hardcoded):
#   REPO_URL               (required) git URL; SOURCE_URL is an accepted alias
#   SOURCE_URL             (optional) alias used when REPO_URL is unset
#   SOURCE_REF             (default main) branch/tag/ref to resolve
#   SOURCE_CHECKOUT        (default 0) when 1, clone into a temp dir
#   GITHUB_TOKEN           (optional) token for a private repository. It is
#                          injected into git via GIT_CONFIG_* environment
#                          variables (git's config channel), never argv,
#                          stdout or stderr. A public URL needs no token.
#   EVENT_HUB_EVENT_ID     run id alias used by the M1/M2c image connectors
#   EVENT_HUB_RUN_ID       run id of the pipeline run; either name is enough
#   PIPELINE_NAME          (default anime-tracker) pipeline field of the output
#   PIPELINE_GIT           (default git) git CLI/stand-in
#   PIPELINE_SOURCE_TMP    (default ${TMPDIR:-/tmp}) parent of the temp checkout
#
# Flow:
#   1. validate env -> exit 64 (missing URL or run id), no git call;
#   2. `git ls-remote <url> refs/heads/<ref> refs/tags/<ref> <ref>` -> commit;
#      a missing/malformed commit -> exit 1, no artifact;
#   3. when SOURCE_CHECKOUT=1: `git clone --depth 1 --branch <ref> <url> <tmp>`;
#      a failed clone removes the temp dir and exits 1, no artifact;
#   4. print ONE JSON object on stdout; every human log line goes to stderr.
#
# Output (stdout, exactly one object):
#   {"kind":"source","ref":<url>,"commit":<sha>,"path":<dir|"">,
#    "status":"found","pipeline":<name>,"run_id":<id>}
#
# Exit codes:
#   0  commit resolved (and checkout, if requested) and the artifact printed
#   64 missing REPO_URL/SOURCE_URL or missing run id; nothing is published
#   1  unresolvable ref, malformed commit, git failure or failed checkout;
#      nothing is published
# ============================================================
set -euo pipefail

# The runner may hand a reduced PATH to a command; without this, git/jq can
# silently vanish and the connector "succeed" doing nothing.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "source-github: $*" >&2; }

RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-anime-tracker}"
URL="${REPO_URL:-${SOURCE_URL:-}}"
REF="${SOURCE_REF:-main}"
CHECKOUT="${SOURCE_CHECKOUT:-0}"
GIT="${PIPELINE_GIT:-git}"
TOKEN="${GITHUB_TOKEN:-}"
TMP_ROOT="${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}"

missing=""
if [ -z "$URL" ]; then
  missing="REPO_URL/SOURCE_URL"
fi
if [ -z "$RUN_ID" ]; then
  if [ -n "$missing" ]; then
    missing="$missing, EVENT_HUB_EVENT_ID/EVENT_HUB_RUN_ID"
  else
    missing="EVENT_HUB_EVENT_ID/EVENT_HUB_RUN_ID"
  fi
fi
if [ -n "$missing" ]; then
  log "missing $missing (nothing published)"
  exit 64
fi

if [ -z "$REF" ] || [[ "$REF" == *[[:space:]]* ]]; then
  log "invalid SOURCE_REF=$REF (must be a non-empty single ref); nothing published"
  exit 1
fi

# Credential channel: git reads GIT_CONFIG_COUNT/KEY_n/VALUE_n as config, so the
# token stays in the environment and never reaches argv, stdout or stderr.
# GIT_TERMINAL_PROMPT=0 prevents an interactive hang if the token is rejected.
export GIT_TERMINAL_PROMPT=0
if [ -n "$TOKEN" ]; then
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0="http.extraheader"
  export GIT_CONFIG_VALUE_0="AUTHORIZATION: bearer $TOKEN"
fi

HEAD_PATTERN="refs/heads/$REF"
TAG_PATTERN="refs/tags/$REF"

# Patterns are passed as separate argv entries; the token is never one of them.
if ! remote_lines=$("$GIT" ls-remote "$URL" "$HEAD_PATTERN" "$TAG_PATTERN" "$REF" 2>/dev/null); then
  log "git ls-remote failed for $URL ref $REF (nothing published)"
  exit 1
fi

HEAD_SHA=""
TAG_SHA=""
FIRST_SHA=""
while IFS=$'\t' read -r sha refname _rest; do
  [ -n "$sha" ] || continue
  [ -n "$FIRST_SHA" ] || FIRST_SHA="$sha"
  case "$refname" in
    "$HEAD_PATTERN") HEAD_SHA="$sha" ;;
    "$TAG_PATTERN") TAG_SHA="$sha" ;;
  esac
done <<<"$remote_lines"
COMMIT="${HEAD_SHA:-${TAG_SHA:-$FIRST_SHA}}"

if [[ ! "$COMMIT" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
  log "no usable commit for $URL ref $REF (nothing published)"
  exit 1
fi

CHECKOUT_PATH=""
if [ "$CHECKOUT" = "1" ]; then
  if ! CHECKOUT_PATH=$(mktemp -d "$TMP_ROOT/pipeline-source-github.XXXXXX"); then
    log "could not create a temporary checkout directory under $TMP_ROOT (nothing published)"
    exit 1
  fi
  if ! "$GIT" clone --depth 1 --branch "$REF" "$URL" "$CHECKOUT_PATH" >/dev/null 2>&1; then
    rm -rf "$CHECKOUT_PATH"
    log "git clone failed for $URL ref $REF (nothing published)"
    exit 1
  fi
fi

log "ref=$URL commit=$COMMIT checkout=${CHECKOUT_PATH:-none}"

jq -nc \
  --arg run_id "$RUN_ID" \
  --arg pipeline "$PIPELINE" \
  --arg ref "$URL" \
  --arg commit "$COMMIT" \
  --arg path "$CHECKOUT_PATH" \
  '{kind: "source", ref: $ref, commit: $commit, path: $path,
    status: "found", pipeline: $pipeline, run_id: $run_id}'
