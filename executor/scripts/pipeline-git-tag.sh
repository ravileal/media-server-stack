#!/bin/bash
# ============================================================
# pipeline-git-tag.sh — hub-executor command (release git tag stage)
#
# Ensures the version tag v<PIPELINE_RELEASE_VERSION> exists on the pinned
# release commit, and (stable channel only) moves the floating `latest` tag to
# that same commit. Runs after promote/publish so tags reflect a
# promoted/published release. No checkout dependency; uses a temp git repo.
#
# Env (never hardcoded):
#   REPO_URL                 (required) HTTPS git URL of the source repo
#   PIPELINE_RELEASE_VERSION (required) version (tag becomes v<version>)
#   PIPELINE_RELEASE_CHANNEL (required) stable|prerelease
#   PIPELINE_RELEASE_COMMIT  (required) pinned full hex commit (40/64)
#   PIPELINE_RELEASE_REF     (optional) ref name (informational)
#   GITHUB_TOKEN             (required) token for authenticated push
#   PIPELINE_GIT             (default git) git CLI
#   PIPELINE_NAME            (default release) pipeline field in output
#   EVENT_HUB_EVENT_ID       run id alias
#   EVENT_HUB_RUN_ID         run id alias
#
# Behavior:
#   prerelease: ensure v<version> -> commit (create if missing; same-commit
#               existing = noop; different-commit existing = named conflict).
#               NEVER touches `latest`.
#   stable:     ensure v<version> -> commit (same conflict rule) AND create/move
#               `latest` -> commit (force update allowed for `latest` only).
#   If v<version> already points at commit and (stable) latest already points
#   at commit => result noop, exit 0.
#
# Auth: GITHUB_TOKEN injected via host-scoped GIT_CONFIG_* http extraheader
# (Basic x-access-token), never argv/stdout/stderr. Non-HTTPS URL rejected.
#
# Output (stdout, exactly one object):
#   {"kind":"git-tag","stage":"tag","passed":true,
#    "result":"tagged"|"moved"|"noop","channel":...,"version":...,
#    "commit":...,"version_tag":...,"latest_tag":...|null,
#    "pipeline":...,"run_id":...}
#
# Exit codes:
#   0  success (tagged/moved/noop)
#   64 invalid/missing input (nothing pushed)
#   1  runtime/push/conflict failure (nothing conflicting rewritten)
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "git-tag: $*" >&2; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)

if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "git-tag: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"

progress 1 6 "validando ambiente"

if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "git-tag: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
release_load_inputs

RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-release}"
GIT="${PIPELINE_GIT:-git}"
URL="${REPO_URL:-}"
VERSION="${PIPELINE_RELEASE_VERSION:-}"
CHANNEL="${PIPELINE_RELEASE_CHANNEL:-}"
COMMIT="${PIPELINE_RELEASE_COMMIT:-}"
REF="${PIPELINE_RELEASE_REF:-}"
TOKEN="${GITHUB_TOKEN:-}"

# --- input validation (exit 64, no git side effects) ---
missing=""
for pair in REPO_URL="$URL" PIPELINE_RELEASE_VERSION="$VERSION" PIPELINE_RELEASE_CHANNEL="$CHANNEL" PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN"; do
  name="${pair%%=*}"
  val="${pair#*=}"
  if [ -z "$val" ]; then
    if [ -n "$missing" ]; then missing="$missing, $name"; else missing="$name"; fi
  fi
done
if [ -n "$missing" ]; then
  log "missing required input: $missing"
  exit 64
fi

case "$CHANNEL" in
  stable|prerelease) ;;
  *)
    log "invalid PIPELINE_RELEASE_CHANNEL=$CHANNEL (want stable|prerelease)"
    exit 64
    ;;
esac

if [[ ! "$COMMIT" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
  log "invalid PIPELINE_RELEASE_COMMIT=$COMMIT (want full hex 40/64)"
  exit 64
fi

# Version must be a safe git tag component (no ref injection / traversal).
if [[ ! "$VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [[ "$VERSION" == *..* ]] || [[ "$VERSION" == *.lock ]] || [[ "$VERSION" == *'@{'* ]]; then
  log "invalid PIPELINE_RELEASE_VERSION=$VERSION (unsafe tag name component)"
  exit 64
fi

VERSION_TAG="v${VERSION}"
LATEST_TAG="latest"

# Reject non-HTTPS URL for authenticated push (token must not leak / wrong transport).
case "$URL" in
  https://*) ;;
  http://*)
    log "REPO_URL must use https for authenticated push (got http)"
    exit 64
    ;;
  *)
    log "REPO_URL must be an https:// URL for authenticated push"
    exit 64
    ;;
esac

# --- auth setup (host-scoped, never argv/log) ---
export GIT_TERMINAL_PROMPT=0
scheme="${URL%%://*}"
authority="${URL#*://}"
authority="${authority%%/*}"
authority="${authority##*@}"
if [ -z "$scheme" ] || [ -z "$authority" ]; then
  log "could not derive https host scope from REPO_URL"
  exit 64
fi
SCOPE="$scheme://$authority/"
_basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="http.$SCOPE.extraheader"
export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $_basic"

TMP=""
cleanup() {
  if [ -n "$TMP" ] && [ -d "$TMP" ]; then
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

emit_result() { # emit_result <result> <latest_tag_value_or_empty>
  local result="$1" latest_value="$2"
  local latest_json
  if [ -n "$latest_value" ]; then
    latest_json=$(jq -nc --arg v "$latest_value" '$v')
  else
    latest_json='null'
  fi
  jq -nc \
    --arg run_id "$RUN_ID" \
    --arg pipeline "$PIPELINE" \
    --arg channel "$CHANNEL" \
    --arg version "$VERSION" \
    --arg commit "$COMMIT" \
    --arg version_tag "$VERSION_TAG" \
    --argjson latest_tag "$latest_json" \
    --arg result "$result" \
    '{kind:"git-tag", stage:"tag", passed:true, result:$result,
      channel:$channel, version:$version, commit:$commit,
      version_tag:$version_tag, latest_tag:$latest_tag,
      pipeline:$pipeline, run_id:$run_id}'
}

resolve_remote_tag() { # resolve_remote_tag <tagname> -> prints sha or empty
  local tag="$1" out sha refname peeled_sha tag_sha
  if ! out=$("$GIT" ls-remote "$URL" "refs/tags/$tag" "refs/tags/$tag^{}" 2>/dev/null); then
    return 2
  fi
  peeled_sha=""
  tag_sha=""
  while IFS=$'\t' read -r sha refname _rest; do
    [ -n "$sha" ] || continue
    case "$refname" in
      "refs/tags/$tag") tag_sha="$sha" ;;
      "refs/tags/$tag^{}") peeled_sha="$sha" ;;
    esac
  done <<<"$out"
  # Peeled commit wins for annotated tags; otherwise the tag object/commit.
  if [ -n "$peeled_sha" ]; then
    printf '%s' "$peeled_sha"
  elif [ -n "$tag_sha" ]; then
    printf '%s' "$tag_sha"
  else
    printf ''
  fi
}

progress 2 6 "resolvendo tags remotas"

VERSION_REMOTE=""
if ! VERSION_REMOTE=$(resolve_remote_tag "$VERSION_TAG"); then
  log "git ls-remote failed while resolving $VERSION_TAG"
  exit 1
fi

LATEST_REMOTE=""
if [ "$CHANNEL" = "stable" ]; then
  if ! LATEST_REMOTE=$(resolve_remote_tag "$LATEST_TAG"); then
    log "git ls-remote failed while resolving $LATEST_TAG"
    exit 1
  fi
fi

# --- decide actions ---
NEED_VERSION=0
NEED_LATEST=0

if [ -n "$VERSION_REMOTE" ]; then
  if [[ ! "$VERSION_REMOTE" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    log "remote $VERSION_TAG resolved to malformed sha"
    exit 1
  fi
  if [ "$VERSION_REMOTE" != "$COMMIT" ]; then
    log "conflict: $VERSION_TAG already points to $VERSION_REMOTE (want $COMMIT); version tag is immutable"
    exit 1
  fi
  log "version tag $VERSION_TAG already points to $COMMIT (noop)"
else
  NEED_VERSION=1
fi

if [ "$CHANNEL" = "stable" ]; then
  if [ -n "$LATEST_REMOTE" ]; then
    if [[ ! "$LATEST_REMOTE" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
      log "remote $LATEST_TAG resolved to malformed sha"
      exit 1
    fi
    if [ "$LATEST_REMOTE" = "$COMMIT" ]; then
      log "latest tag already points to $COMMIT (noop)"
    else
      NEED_LATEST=1
      log "latest tag currently points to $LATEST_REMOTE (will move to $COMMIT)"
    fi
  else
    NEED_LATEST=1
    log "latest tag is missing (will create at $COMMIT)"
  fi
fi

if [ "$NEED_VERSION" -eq 0 ] && [ "$NEED_LATEST" -eq 0 ]; then
  progress 6 6 "publicando"
  if [ "$CHANNEL" = "stable" ]; then
    emit_result "noop" "$LATEST_TAG"
  else
    emit_result "noop" ""
  fi
  exit 0
fi

progress 3 6 "preparando repositorio temporario"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-git-tag.XXXXXX")
"$GIT" -C "$TMP" init -q
"$GIT" -C "$TMP" remote add origin "$URL"

progress 4 6 "buscando commit"
# Fetch the pinned commit object (minimal). If the server rejects raw-SHA fetch,
# fall back to the release ref when provided, then verify the commit is present.
fetched=0
if "$GIT" -C "$TMP" fetch --depth=1 --no-tags origin "$COMMIT" >/dev/null 2>&1; then
  fetched=1
fi
if [ "$fetched" -eq 0 ] && [ -n "$REF" ]; then
  log "direct commit fetch unavailable; trying ref $REF"
  if "$GIT" -C "$TMP" fetch --depth=1 --no-tags origin "$REF" >/dev/null 2>&1; then
    fetched=1
  fi
fi
if [ "$fetched" -eq 0 ]; then
  log "git fetch failed for commit $COMMIT (and no usable ref fallback)"
  exit 1
fi
# Ensure the target commit object exists locally.
if ! "$GIT" -C "$TMP" cat-file -e "${COMMIT}^{commit}" 2>/dev/null; then
  log "commit $COMMIT is not present in fetched history"
  exit 1
fi

progress 5 6 "aplicando tags"
RESULT="noop"
PUSHED_VERSION=0
PUSHED_LATEST=0

if [ "$NEED_VERSION" -eq 1 ]; then
  if ! "$GIT" -C "$TMP" tag "$VERSION_TAG" "$COMMIT" >/dev/null 2>&1; then
    log "failed to create local tag $VERSION_TAG"
    exit 1
  fi
  if ! "$GIT" -C "$TMP" push origin "refs/tags/$VERSION_TAG:refs/tags/$VERSION_TAG" >/dev/null 2>&1; then
    log "failed to push $VERSION_TAG to origin"
    exit 1
  fi
  PUSHED_VERSION=1
  log "pushed version tag $VERSION_TAG -> $COMMIT"
fi

if [ "$NEED_LATEST" -eq 1 ]; then
  # Local tag (force not needed on fresh repo, but be explicit).
  if ! "$GIT" -C "$TMP" tag -f "$LATEST_TAG" "$COMMIT" >/dev/null 2>&1; then
    log "failed to create local tag $LATEST_TAG"
    exit 1
  fi
  # Force push is allowed ONLY for the movable latest tag.
  if ! "$GIT" -C "$TMP" push --force origin "refs/tags/$LATEST_TAG:refs/tags/$LATEST_TAG" >/dev/null 2>&1; then
    log "failed to push $LATEST_TAG to origin"
    exit 1
  fi
  PUSHED_LATEST=1
  log "pushed latest tag $LATEST_TAG -> $COMMIT"
fi

if [ "$PUSHED_VERSION" -eq 1 ] && [ "$PUSHED_LATEST" -eq 1 ]; then
  if [ -n "$LATEST_REMOTE" ]; then
    RESULT="moved"
  else
    RESULT="tagged"
  fi
elif [ "$PUSHED_LATEST" -eq 1 ]; then
  if [ -n "$LATEST_REMOTE" ]; then
    RESULT="moved"
  else
    RESULT="tagged"
  fi
elif [ "$PUSHED_VERSION" -eq 1 ]; then
  RESULT="tagged"
else
  RESULT="noop"
fi

progress 6 6 "publicando"
if [ "$CHANNEL" = "stable" ]; then
  emit_result "$RESULT" "$LATEST_TAG"
else
  emit_result "$RESULT" ""
fi
exit 0
