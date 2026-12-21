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
#   PIPELINE_RELEASE_REF   (optional) release input ref; wins over SOURCE_REF
#   PIPELINE_RELEASE_COMMIT (optional) release commit pin; clone/ref must match
#   SOURCE_REF             (default main) branch/tag/ref to resolve
#   SOURCE_CHECKOUT        (default 0) when 1, clone into a temp dir
#   GITHUB_TOKEN           (optional) token for a private repository. It is
#                          injected into git via GIT_CONFIG_* environment
#                          variables under a key scoped to this URL's
#                          scheme://host/ prefix, never argv, stdout or stderr,
#                          and never applicable to a different host. A public
#                          URL needs no token.
#   EVENT_HUB_EVENT_ID     run id alias used by the M1/M2c image connectors
#   EVENT_HUB_RUN_ID       run id of the pipeline run; either name is enough
#   PIPELINE_NAME          (default anime-tracker) pipeline field of the output
#   PIPELINE_GIT           (default git) git CLI/stand-in
#   PIPELINE_SOURCE_TMP    (default ${TMPDIR:-/tmp}) parent of the temp checkout
#
# Flow:
#   1. validate env -> exit 64 (missing URL or run id), no git call;
#   2. `git ls-remote <url> refs/heads/<ref> refs/tags/<ref> refs/tags/<ref>^{}`
#      with EXACT refname matching (no loose suffix pattern); annotated tags
#      use the peeled `^{}` commit. A missing/malformed commit -> exit 1;
#   3. when SOURCE_CHECKOUT=1: `git clone --depth 1 --branch <ref> <url> <tmp>`
#      followed by `git -C <tmp> rev-parse HEAD`; the checked-out HEAD wins over
#      the ls-remote SHA because the ref may move between the two calls. A
#      failed clone/rev-parse removes the temp dir and exits 1, no artifact;
#   4. print ONE JSON object on stdout; every human log line goes to stderr.
#
# Output (stdout, exactly one object):
#   {"kind":"source","ref":<url>,"commit":<sha>,"path":<dir|"">,
#    "status":"found","pipeline":<name>,"run_id":<id>}
#
# Exit codes:
#   0  commit resolved (and checkout, if requested) and the artifact printed
#   64 missing REPO_URL/SOURCE_URL or missing run id; nothing is published
#   1  unresolvable ref, malformed commit, git failure, failed checkout or a
#      failed HEAD resolution; nothing is published
# ============================================================
set -euo pipefail

# The runner may hand a reduced PATH to a command; without this, git/jq can
# silently vanish and the connector "succeed" doing nothing.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "source-github: $*" >&2; }

# Single owner of the PROGRESS format; stdout stays reserved for the artifact.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "source-github: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"

progress 1 5 "validando ambiente"
if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "source-github: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
release_load_inputs
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-anime-tracker}"
URL="${REPO_URL:-${SOURCE_URL:-}}"
# Release pipelines pin the checkout to PIPELINE_RELEASE_REF/COMMIT (inputs
# arrive as EVENT_HUB_INPUT_PIPELINE_RELEASE_*; helper maps them). Direct/manual
# runs keep SOURCE_REF / EVENT_HUB_EVENT.ref fallbacks.
REF="${PIPELINE_RELEASE_REF:-${SOURCE_REF:-}}"
if [ -z "$REF" ] && [ -n "${EVENT_HUB_EVENT:-}" ]; then
  REF=$(printf '%s' "$EVENT_HUB_EVENT" | jq -r '.ref // empty' 2>/dev/null || true)
fi
[ -z "$REF" ] && REF="main"
RELEASE_COMMIT="${PIPELINE_RELEASE_COMMIT:-}"
if [ -n "$RELEASE_COMMIT" ] && [[ ! "$RELEASE_COMMIT" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
  log "invalid PIPELINE_RELEASE_COMMIT=$RELEASE_COMMIT (want a pinned hex commit)"
  exit 1
fi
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
# The key is scoped to the repository's scheme://host/ prefix (git's URL
# matching), so the header is never sent to a different host.
# GIT_TERMINAL_PROMPT=0 prevents an interactive hang if the token is rejected.
export GIT_TERMINAL_PROMPT=0
if [ -n "$TOKEN" ]; then
  SCOPE=""
  case "$URL" in
    *://*)
      scheme="${URL%%://*}"
      authority="${URL#*://}"
      authority="${authority%%/*}"
      authority="${authority##*@}"
      if [ -n "$scheme" ] && [ -n "$authority" ]; then
        SCOPE="$scheme://$authority/"
      fi
      ;;
  esac
  if [ -n "$SCOPE" ]; then
    # GitHub's git endpoint authenticates with Basic x-access-token:<token>;
    # a Bearer header (REST API style) is rejected by ls-remote/clone.
    _basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="http.$SCOPE.extraheader"
    export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $_basic"
  else
    # SSH-style URLs do not use HTTP credentials; never install a global header.
    log "GITHUB_TOKEN ignored for non-HTTP URL (no credential config injected)"
  fi
fi

HEAD_PATTERN="refs/heads/$REF"
TAG_PATTERN="refs/tags/$REF"
PEELED_PATTERN="refs/tags/$REF^{}"

# Exact patterns only: a loose "$REF" could match an unrelated ref by suffix.
# The token is never one of these argv entries.
resolve_commit() {
  local remote_lines=""
  if ! remote_lines=$("$GIT" ls-remote "$URL" "$HEAD_PATTERN" "$TAG_PATTERN" "$PEELED_PATTERN" 2>/dev/null); then
    return 1
  fi
  HEAD_SHA=""
  TAG_SHA=""
  PEELED_SHA=""
  while IFS=$'\t' read -r sha refname _rest; do
    [ -n "$sha" ] || continue
    case "$refname" in
      "$HEAD_PATTERN") HEAD_SHA="$sha" ;;
      "$TAG_PATTERN") TAG_SHA="$sha" ;;
      "$PEELED_PATTERN") PEELED_SHA="$sha" ;;
    esac
  done <<<"$remote_lines"
  # No fallback to an unmatched line: only exact refnames count. An annotated tag
  # advertises its tag object at refs/tags/<ref> and the commit at ^{}; publish
  # the peeled commit, not the tag object.
  COMMIT="${HEAD_SHA:-${PEELED_SHA:-$TAG_SHA}}"
  [[ "$COMMIT" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]
}
progress 2 5 "resolvendo ref"
if ! resolve_commit; then
  log "git ls-remote failed for $URL ref $REF (nothing published)"
  exit 1
fi

# The pre-push trigger fires before the push lands: when the run input pins an
# expected commit, wait briefly for the remote ref to converge to it instead of
# building the previous HEAD. A release commit pin is validated strictly (it
# must match the resolved ref and the checked-out HEAD), never converged.
progress 3 5 "aguardando commit"
EXPECTED_COMMIT="${RELEASE_COMMIT}"
if [ -n "$RELEASE_COMMIT" ] && [ "$COMMIT" != "$RELEASE_COMMIT" ]; then
  log "release commit pin $RELEASE_COMMIT does not match ref $REF commit $COMMIT"
  exit 1
fi
if [ -z "$EXPECTED_COMMIT" ] && [ -n "${EVENT_HUB_EVENT:-}" ]; then
  EXPECTED_COMMIT=$(printf '%s' "$EVENT_HUB_EVENT" | jq -r '.commit // empty' 2>/dev/null || true)
fi
if [ -z "$RELEASE_COMMIT" ] && [[ "$EXPECTED_COMMIT" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] && [ "$COMMIT" != "$EXPECTED_COMMIT" ]; then
  _attempt=0
  while [ "$COMMIT" != "$EXPECTED_COMMIT" ] && [ "$_attempt" -lt 30 ]; do
    sleep 2
    _attempt=$((_attempt + 1))
    resolve_commit || break
  done
  if [ "$COMMIT" != "$EXPECTED_COMMIT" ]; then
    log "ref $REF did not converge to expected commit $EXPECTED_COMMIT (got $COMMIT)"
    exit 1
  fi
  log "ref $REF converged to expected commit after $_attempt wait(s)"
fi

progress 4 5 "clonando fonte"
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
  # The ref can move between ls-remote and clone. The artifact must describe
  # the tree that actually exists on disk, so the checkout HEAD wins.
  if ! tree_commit=$("$GIT" -C "$CHECKOUT_PATH" rev-parse HEAD 2>/dev/null); then
    rm -rf "$CHECKOUT_PATH"
    log "git rev-parse HEAD failed in checkout for $URL ref $REF (nothing published)"
    exit 1
  fi
  tree_commit=$(printf '%s' "$tree_commit" | tr -d '[:space:]')
  if [[ ! "$tree_commit" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    rm -rf "$CHECKOUT_PATH"
    log "invalid HEAD commit in checkout for $URL ref $REF (nothing published)"
    exit 1
  fi
  if [ -n "$RELEASE_COMMIT" ] && [ "$tree_commit" != "$RELEASE_COMMIT" ]; then
    rm -rf "$CHECKOUT_PATH"
    log "checked-out HEAD $tree_commit does not match release commit pin $RELEASE_COMMIT (nothing published)"
    exit 1
  fi
  COMMIT="$tree_commit"
fi

log "ref=$URL commit=$COMMIT checkout=${CHECKOUT_PATH:-none}"

progress 5 5 "publicando"
jq -nc \
  --arg run_id "$RUN_ID" \
  --arg pipeline "$PIPELINE" \
  --arg ref "$URL" \
  --arg commit "$COMMIT" \
  --arg path "$CHECKOUT_PATH" \
  '{kind: "source", ref: $ref, commit: $commit, path: $path,
    status: "found", pipeline: $pipeline, run_id: $run_id}'
