#!/bin/bash
# ============================================================
# image-publish.sh — shared policy for the image release stages
#
# Single owner of the release-channel decisions used by
# pipeline-publish-image.sh, pipeline-smoke-image.sh,
# pipeline-promote-image.sh and pipeline-prune-images.sh:
#   - semver/channel validation (stable X.Y.Z, prerelease X.Y.Z-pre);
#   - immutable tag derivation (latest is never derived here);
#   - repository parsing (registry/owner/package, no :local/:latest);
#   - docker login through --password-stdin (token never in argv);
#   - registry digest confirmation through pipeline-capture.sh.
#
# Source this file; it writes nothing on its own.
# ============================================================

ip_log() {
  local stage="$1"
  shift
  printf '%s: %s\n' "$stage" "$*" >&2
}

ip_cfg_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '%s' "$value"
}

ip_is_sha256() {
  [[ "${1:-}" =~ ^sha256:[0-9a-f]{64}$ ]]
}

# Parse registry/owner/package. Rejects tags/digests and :local/:latest.
# Sets IP_REGISTRY, IP_OWNER, IP_REPO_PATH, IP_PACKAGE.
ip_parse_repo() {
  local repo="${1:-}"
  IP_REGISTRY=""
  IP_OWNER=""
  IP_REPO_PATH=""
  IP_PACKAGE=""
  if [ -z "$repo" ] || [[ "$repo" != */* ]]; then
    return 1
  fi
  case "$repo" in
    *:local|*:latest|*@*)
      return 1
      ;;
  esac
  local first="${repo%%/*}"
  local rest="${repo#*/}"
  if [ -z "$first" ] || [ -z "$rest" ]; then
    return 1
  fi
  # A tag or digest after the repository path is not part of a repo input.
  if [[ "$rest" == *:* ]]; then
    return 1
  fi
  if ! printf '%s' "$first" | grep -Eq '^[A-Za-z0-9.-]+(:[0-9]+)?$'; then
    return 1
  fi
  if ! printf '%s' "$first" | grep -Eq '\.|^localhost(:[0-9]+)?$'; then
    return 1
  fi
  if [[ "$rest" != */* ]]; then
    return 1
  fi
  local owner="${rest%%/*}"
  local package="${rest#*/}"
  if [ -z "$owner" ] || [ -z "$package" ]; then
    return 1
  fi
  IP_REGISTRY="$first"
  IP_OWNER="$owner"
  IP_REPO_PATH="$rest"
  IP_PACKAGE="$package"
  return 0
}

# Validate channel and exact semver version. Returns 1 with a named log.
ip_validate_release() {
  local channel="${1:-}"
  local version="${2:-}"
  local stage="${3:-publish-image}"
  case "$channel" in
    stable|prerelease) ;;
    *)
      ip_log "$stage" "invalid channel '${channel}' (want stable or prerelease)"
      return 1
      ;;
  esac
  if [ -z "$version" ]; then
    ip_log "$stage" "missing release version (PIPELINE_RELEASE_VERSION required)"
    return 1
  fi
  if [[ "$version" == *[[:space:]]* ]] || [[ "$version" == v* ]]; then
    ip_log "$stage" "invalid release version '$version' (exact semver without leading v)"
    return 1
  fi
  if [ "$channel" = "stable" ]; then
    if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      ip_log "$stage" "invalid stable version '$version' (want X.Y.Z)"
      return 1
    fi
  else
    if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*$ ]]; then
      ip_log "$stage" "invalid prerelease version '$version' (want X.Y.Z-<pre>)"
      return 1
    fi
  fi
  return 0
}

# Derive the immutable tags for a release. latest and mutable tags are
# refused. Stable may add immutable aliases through the extra list;
# prerelease publishes only the exact tag v<version>.
# Sets IP_TAGS array (newline-safe).
ip_release_tags() {
  local channel="${1:-}"
  local version="${2:-}"
  local extra="${3:-}"
  local stage="${4:-publish-image}"
  IP_TAGS=("v$version")
  local normalized
  normalized=$(printf '%s' "$extra" | tr ',\n\t' '   ')
  local -a extras=()
  if [ -n "$normalized" ]; then
    read -r -a extras <<<"$normalized"
  fi
  local tag existing seen
  for tag in "${extras[@]}"; do
    [ -n "$tag" ] || continue
    if [ "$channel" = "prerelease" ]; then
      ip_log "$stage" "prerelease publishes only the exact tag v$version (refusing extra tag '$tag')"
      return 1
    fi
    if ! [[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
      ip_log "$stage" "invalid immutable tag '$tag'"
      return 1
    fi
    case "$tag" in
      latest|local|beta|pre-release|stable|edge|main)
        ip_log "$stage" "refusing mutable tag '$tag' in publish"
        return 1
        ;;
    esac
    if [[ "$tag" =~ ^v?[0-9]+\.[0-9]+$ ]]; then
      ip_log "$stage" "refusing mutable partial-version tag '$tag' in publish"
      return 1
    fi
    seen=0
    for existing in "${IP_TAGS[@]}"; do
      if [ "$existing" = "$tag" ]; then
        seen=1
        break
      fi
    done
    if [ "$seen" = 0 ]; then
      IP_TAGS+=("$tag")
    fi
  done
  return 0
}

# docker login using --password-stdin; the token is never an argv value.
ip_docker_login() {
  local docker="$1"
  local registry="$2"
  local user="$3"
  local token="$4"
  local stage="$5"
  if [ -z "$token" ]; then
    ip_log "$stage" "missing registry token"
    return 1
  fi
  if ! printf '%s' "$token" | "$docker" login "$registry" -u "$user" --password-stdin >/dev/null 2>&1; then
    ip_log "$stage" "docker login to $registry failed"
    return 1
  fi
  return 0
}

# Confirm a tag digest through pipeline-capture.sh (same registry query logic
# as the capture stage). Prints the digest on stdout; logs stay on stderr.
ip_resolve_digest() {
  local script_dir="$1"
  local image="$2"
  local user="$3"
  local token="$4"
  local stage="$5"
  local run_id="$6"
  local pipeline="$7"
  local capture="$script_dir/pipeline-capture.sh"
  if [ ! -f "$capture" ]; then
    ip_log "$stage" "missing capture helper $capture"
    return 1
  fi
  local out
  if ! out=$(EVENT_HUB_EVENT_ID="${run_id:-release}" \
      PIPELINE_IMAGE="$image" \
      PIPELINE_NAME="${pipeline:-release}" \
      DEPLOY_REGISTRY_USER="$user" \
      DEPLOY_REGISTRY_TOKEN="$token" \
      PIPELINE_REGISTRY_URL="${PIPELINE_REGISTRY_URL:-}" \
      PIPELINE_CURL="${PIPELINE_CURL:-curl}" \
      bash "$capture"); then
    ip_log "$stage" "registry digest request failed for $image"
    return 1
  fi
  local digest
  digest=$(printf '%s' "$out" | jq -r '.digest // empty' 2>/dev/null || true)
  if ! ip_is_sha256 "$digest"; then
    ip_log "$stage" "registry returned an invalid digest for $image"
    return 1
  fi
  printf '%s' "$digest"
  return 0
}
