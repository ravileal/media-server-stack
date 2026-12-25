#!/bin/bash
# ============================================================
# pipeline-build.sh — hub-executor command (build stage)
#
# Common build stage: ALWAYS local. It never logs in, tags for publication
# or pushes. Release publication lives in the separate publish stage
# (pipeline-publish-image.sh); a stale PIPELINE_PUBLISH in the environment is
# rejected by name instead of triggering a hidden publish.
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT          (required) source artifact or pass-through image
#   EVENT_HUB_EVENT_ID/RUN_ID   run id (or artifact.run_id)
#   BUILD_CONTEXT               (default .) build context inside the source
#   BUILD_DOCKERFILE            (default apps/api/Dockerfile)
#   BUILD_TAG                   (default anime-tracker-api:local)
#   BUILD_ARGS                  (optional) whitespace/newline-separated KEY=VALUE
#                               build args; names/values are validated and
#                               secret-like names are refused; values are never
#                               logged
#   BUILD_LABELS                (optional) whitespace/newline-separated
#                               KEY=VALUE OCI labels (same validation)
#   BUILD_VERSION / PIPELINE_RELEASE_VERSION  (optional) version recorded in the
#                               artifact (empty for a plain local build)
#   PIPELINE_RELEASE_COMMIT     (optional) commit pin recorded in the artifact;
#                               defaults to the source artifact commit
#   PIPELINE_PUBLISH            must not arrive here; any non-empty value fails
#                               the stage with exit 64 (publish is its own stage)
#
# Output (stdout, exactly one object) — local image artifact:
#   {"kind":"image","ref":<tag>,"digest":<local image id>,
#    "local_image_id":<local image id>,"version":<version>,"commit":<commit>,
#    "source_ref":<source ref>,"channel":"","tags":[],"remote_digest":"",
#    "published":false,"status":"found","pipeline":<name>,"run_id":<id>}
#
# Exit codes:
#   0  image built locally (or image artifact passed through)
#   64 missing artifact/run id, unsupported build flags, or PIPELINE_PUBLISH
#   1  malformed artifact, source/build/inspect failure
# ============================================================
set -euo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
log() { echo "build: $*" >&2; }

# Single owner of the PROGRESS format; stdout stays reserved for the artifact.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "build: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"

progress 1 4 "validando artefato"
if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "build: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
release_load_inputs
if [ -n "${PIPELINE_PUBLISH:-}" ]; then
  log "PIPELINE_PUBLISH is not accepted by the build stage; common builds stay local (use pipeline-publish-image.sh)"
  exit 64
fi
ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-anime-tracker}"
DOCKER="${PIPELINE_DOCKER:-docker}"
GIT="${PIPELINE_GIT:-git}"
BUILD_CONTEXT="${BUILD_CONTEXT:-.}"
BUILD_DOCKERFILE="${BUILD_DOCKERFILE:-apps/api/Dockerfile}"
BUILD_TAG="${BUILD_TAG:-anime-tracker-api:local}"
TMP_ROOT="${PIPELINE_BUILD_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"
VERSION="${PIPELINE_RELEASE_VERSION:-${BUILD_VERSION:-}}"
if [ -n "$VERSION" ] && { [[ "$VERSION" == *[[:space:]]* ]] || [[ "$VERSION" == *[[:cntrl:]]* ]]; }; then
  log "invalid BUILD_VERSION/PIPELINE_RELEASE_VERSION (must be a single token)"
  exit 64
fi
if [ -n "${PIPELINE_RELEASE_COMMIT:-}" ]; then
  if [[ "${PIPELINE_RELEASE_COMMIT}" == *[[:space:]]* ]] || [[ ! "${PIPELINE_RELEASE_COMMIT}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    log "invalid PIPELINE_RELEASE_COMMIT (must be a pinned hex commit)"
    exit 64
  fi
fi
if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (nothing to build)"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid EVENT_HUB_ARTIFACT (not JSON)"
  exit 1
fi
kind=$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')
ar_run=$(printf '%s' "$ARTIFACT" | jq -r '.run_id // empty')
ar_pipe=$(printf '%s' "$ARTIFACT" | jq -r '.pipeline // empty')
source_ref=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
source_commit=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
[ -n "$ar_run" ] && RUN_ID="$ar_run"
[ -n "$ar_pipe" ] && PIPELINE="$ar_pipe"
if [ -z "$RUN_ID" ]; then
  log "missing run id (EVENT_HUB_EVENT_ID/EVENT_HUB_RUN_ID or artifact.run_id)"
  exit 64
fi
if [[ "$BUILD_TAG" == *"{run_id}"* ]]; then
  if ! [[ "$RUN_ID" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    log "invalid run id '$RUN_ID' for BUILD_TAG {run_id} placeholder (allowed: A-Za-z0-9_.-)"
    exit 64
  fi
  BUILD_TAG="${BUILD_TAG//\{run_id\}/$RUN_ID}"
fi
if [ -z "$BUILD_TAG" ] || [[ "$BUILD_TAG" == *[[:space:][:cntrl:]]* ]]; then
  log "invalid BUILD_TAG (must be a non-empty single token)"
  exit 64
fi
if [ -n "${PIPELINE_RELEASE_COMMIT:-}" ] && [ -n "$source_commit" ] && [ "$source_commit" != "$PIPELINE_RELEASE_COMMIT" ]; then
  log "source artifact commit $source_commit does not match release commit ${PIPELINE_RELEASE_COMMIT}"
  exit 64
fi
COMMIT="${PIPELINE_RELEASE_COMMIT:-$source_commit}"
if [ "$kind" = "image" ]; then
  # Pass-through keeps the same canonical artifact keys as the source path so
  # every stage sees one image contract (no partial object).
  jq -nc --argjson art "$ARTIFACT" --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID" '
    {kind:"image",
     ref:($art.ref // ""),
     digest:($art.digest // ""),
     local_image_id:($art.local_image_id // ""),
     version:($art.version // ""),
     commit:($art.commit // ""),
     source_ref:($art.source_ref // ""),
     channel:($art.channel // ""),
     tags:($art.tags // []),
     remote_digest:($art.remote_digest // ""),
     published:($art.published // false),
     status:($art.status // "found"),
     pipeline:$pipeline,
     run_id:$run_id}'
  exit 0
fi
if [ "$kind" != "source" ]; then
  log "unsupported artifact kind: ${kind:-<empty>}"
  exit 1
fi

# Controlled build args/labels: KEY=VALUE, whitespace/newline separated.
# Values are validated and passed as separate argv items, never logged, and
# secret-like keys are refused so credentials cannot leak into image config.
build_flags=()
validate_pairs() { # <kind> <spec> <mode: arg|label>
  local kind="$1"
  local spec="$2"
  local mode="$3"
  local normalized entry key val
  normalized=$(printf '%s' "$spec" | tr '\n\t' '  ')
  local -a entries=()
  if [ -n "$normalized" ]; then
    read -r -a entries <<<"$normalized" || true
  fi
  for entry in "${entries[@]}"; do
    case "$entry" in
      *=*) ;;
      *)
        log "invalid $kind entry (want KEY=VALUE): $entry"
        exit 64
        ;;
    esac
    key="${entry%%=*}"
    val="${entry#*=}"
    if [ -z "$key" ] || [ -z "$val" ]; then
      log "invalid $kind entry (empty key or value)"
      exit 64
    fi
    if [[ "$val" == *[[:cntrl:]]* ]]; then
      log "invalid $kind value for $key (control character)"
      exit 64
    fi
    if [ "$mode" = "arg" ]; then
      if ! [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        log "invalid build arg name '$key'"
        exit 64
      fi
    else
      if ! [[ "$key" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then
        log "invalid label name '$key'"
        exit 64
      fi
    fi
    case "${key,,}" in
      *token*|*secret*|*password*|*passwd*|*credential*|*api_key*|*apikey*|*private_key*|*auth*)
        log "refusing secret-like $kind name '$key' (credentials must not enter the image)"
        exit 64
        ;;
    esac
    if [ "$mode" = "arg" ]; then
      build_flags+=(--build-arg "$entry")
    else
      build_flags+=(--label "$entry")
    fi
  done
}
pair_has_key() { # pair_has_key <spec> <key>
  local spec="$1" key="$2" normalized entry
  normalized=$(printf '%s' "$spec" | tr '\n\t' '  ')
  local -a entries=()
  if [ -n "$normalized" ]; then
    read -r -a entries <<<"$normalized" || true
  fi
  for entry in "${entries[@]}"; do
    [ "${entry%%=*}" = "$key" ] && return 0
  done
  return 1
}

pair_append_default() { # pair_append_default <spec> <key> <value>
  local spec="$1" key="$2" value="$3"
  if pair_has_key "$spec" "$key"; then
    printf '%s' "$spec"
  elif [ -n "$spec" ]; then
    printf '%s %s=%s' "$spec" "$key" "$value"
  else
    printf '%s=%s' "$key" "$value"
  fi
}

EFFECTIVE_ARGS="${BUILD_ARGS:-}"
EFFECTIVE_LABELS="${BUILD_LABELS:-}"
if [ -n "$VERSION" ]; then
  EFFECTIVE_ARGS=$(pair_append_default "$EFFECTIVE_ARGS" APP_VERSION "$VERSION")
  if [ -n "$COMMIT" ]; then
    EFFECTIVE_ARGS=$(pair_append_default "$EFFECTIVE_ARGS" APP_REVISION "$COMMIT")
  fi
  if [ -n "$source_ref" ]; then
    EFFECTIVE_ARGS=$(pair_append_default "$EFFECTIVE_ARGS" APP_SOURCE "$source_ref")
  fi
  EFFECTIVE_LABELS=$(pair_append_default "$EFFECTIVE_LABELS" org.opencontainers.image.version "$VERSION")
  if [ -n "$COMMIT" ]; then
    EFFECTIVE_LABELS=$(pair_append_default "$EFFECTIVE_LABELS" org.opencontainers.image.revision "$COMMIT")
  fi
  if [ -n "$source_ref" ]; then
    EFFECTIVE_LABELS=$(pair_append_default "$EFFECTIVE_LABELS" org.opencontainers.image.source "$source_ref")
  fi
fi
validate_pairs "build arg" "$EFFECTIVE_ARGS" arg
validate_pairs "label" "$EFFECTIVE_LABELS" label

progress 2 4 "preparando fonte"
url="$source_ref"
commit="${source_commit:-${PIPELINE_RELEASE_COMMIT:-}}"
cloned=0
src_path=$(printf '%s' "$ARTIFACT" | jq -r '.path // empty')
cleanup_dirs=()
cleanup() {
  for d in "${cleanup_dirs[@]:-}"; do
    if [ -n "$d" ]; then
      rm -rf "$d"
    fi
  done
}
trap cleanup EXIT
if [ -n "$src_path" ] && [ -d "$src_path" ]; then
  src_root="$src_path"
else
  if [ -z "$url" ]; then
    log "source artifact has no ref URL to clone"
    exit 1
  fi
  src_root=$(mktemp -d "$TMP_ROOT/pipeline-build.XXXXXX")
  cleanup_dirs+=("$src_root")
  cloned=1
  # Same credential channel as pipeline-source-github: scoped Basic extraheader
  # via GIT_CONFIG_* env, so the token never reaches argv/stdout/stderr.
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
  if ! "$GIT" clone "$url" "$src_root" >/dev/null 2>&1; then
    log "git clone failed for $url"
    exit 1
  fi
  if [ -n "$commit" ]; then
    if ! "$GIT" -C "$src_root" checkout "$commit" >/dev/null 2>&1; then
      log "git checkout failed for $commit"
      exit 1
    fi
  fi
fi
# Validate the commit that actually exists in the build tree against the
# artifact/release pin. This closes "ref moved" and "wrong commit built" gaps.
if [ "$cloned" = "1" ] || { [ -n "${PIPELINE_RELEASE_COMMIT:-}" ] && [ -d "$src_root/.git" ]; }; then
  actual_commit=$("$GIT" -C "$src_root" rev-parse HEAD 2>/dev/null || true)
  actual_commit=$(printf '%s' "$actual_commit" | tr -d '[:space:]')
  if [ -z "$actual_commit" ] || [ "$actual_commit" != "$commit" ]; then
    log "checked-out commit '${actual_commit:-<unknown>}' does not match expected commit '${commit:-<empty>}'"
    exit 1
  fi
fi

# Release version must be observable in the built image even when the repo's
# Dockerfile has no version build arg: patch the TEMPORARY source copy (never
# the checkout/repo) for liveplay VERSION and Cargo.toml/Cargo.lock packages.
if [ -n "$VERSION" ]; then
  if [ -f "$src_root/VERSION" ] || [ -f "$src_root/Cargo.toml" ]; then
    patch_root=$(mktemp -d "$TMP_ROOT/pipeline-build-release.XXXXXX")
    cleanup_dirs+=("$patch_root")
    if ! cp -a "$src_root/." "$patch_root/"; then
      log "could not copy source tree for release version patch"
      exit 1
    fi
    src_root="$patch_root"
    if [ -f "$src_root/VERSION" ]; then
      printf '%s\n' "$VERSION" >"$src_root/VERSION"
    fi
    if [ -f "$src_root/Cargo.toml" ]; then
      pkg_name=$(awk -F'"' '/^name = "/{print $2; exit}' "$src_root/Cargo.toml")
      if [ -n "$pkg_name" ] && grep -qE '^version = "' "$src_root/Cargo.toml"; then
        sed -i "0,/^version = \".*\"/s//version = \"$VERSION\"/" "$src_root/Cargo.toml" || {
          log "failed to apply release version to temporary Cargo.toml"
          exit 1
        }
      fi
      if [ -n "$pkg_name" ] && [ -f "$src_root/Cargo.lock" ]; then
        lock_tmp="$src_root/Cargo.lock.tmp"
        awk -v pname="$pkg_name" -v ver="$VERSION" '
          /^name = "/ {
            name_line=$0
            match($0, /"[^"]*"/)
            current=substr($0, RSTART+1, RLENGTH-2)
            print
            if (current == pname) {
              in_pkg=1
            } else {
              in_pkg=0
            }
            next
          }
          in_pkg && /^version = "/ {
            print "version = \"" ver "\""
            in_pkg=0
            next
          }
          { print }
        ' "$src_root/Cargo.lock" >"$lock_tmp" || {
          rm -f "$lock_tmp"
          log "failed to patch temporary Cargo.lock"
          exit 1
        }
        mv "$lock_tmp" "$src_root/Cargo.lock" || exit 1
      fi
    fi
  fi
fi
if [[ "$BUILD_CONTEXT" = /* ]]; then
  context_path="$BUILD_CONTEXT"
else
  context_path="$src_root/$BUILD_CONTEXT"
fi
context_path="${context_path%/}"
[ -z "$context_path" ] && context_path="$src_root"
if [[ "$BUILD_DOCKERFILE" = /* ]]; then
  dockerfile_path="$BUILD_DOCKERFILE"
else
  dockerfile_path="$src_root/$BUILD_DOCKERFILE"
fi
if [ ! -d "$context_path" ]; then
  log "build context not found: $context_path"
  exit 1
fi
progress 3 4 "construindo imagem"
log "building $BUILD_TAG from $context_path (dockerfile $dockerfile_path)"
build_cmd=("$DOCKER" build -t "$BUILD_TAG" -f "$dockerfile_path")
if [ "${#build_flags[@]}" -gt 0 ]; then
  build_cmd+=("${build_flags[@]}")
fi
build_cmd+=("$context_path")
# Keep the artifact on stdout pure: some docker CLIs (legacy builder) write build
# progress to stdout, so send the build output to stderr explicitly.
if ! "${build_cmd[@]}" >&2; then
  log "docker build failed"
  exit 1
fi
if ! image_id=$("$DOCKER" image inspect --format '{{.Id}}' "$BUILD_TAG" 2>/dev/null); then
  log "docker image inspect failed for $BUILD_TAG"
  exit 1
fi
image_id=$(printf '%s' "$image_id" | tr -d '[:space:]')
if [ -z "$image_id" ]; then
  log "empty image id for $BUILD_TAG"
  exit 1
fi
ref="$BUILD_TAG"
digest="$image_id"
progress 4 4 "emitindo artefato"
jq -nc --arg ref "$ref" --arg digest "$digest" --arg local_image_id "$image_id" --arg version "$VERSION" --arg commit "$COMMIT" --arg source_ref "$source_ref" --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID" '{kind:"image", ref:$ref, digest:$digest, local_image_id:$local_image_id, version:$version, commit:$commit, source_ref:$source_ref, channel:"", tags:[], remote_digest:"", published:false, status:"found", pipeline:$pipeline, run_id:$run_id}'
