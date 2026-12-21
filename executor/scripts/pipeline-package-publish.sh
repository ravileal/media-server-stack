#!/bin/bash
# ============================================================
# pipeline-package-publish.sh — hub-executor command (nervature distro packages)
#
# Builds the `apt/`, `rpm/`, `apk/`, `pacman/` layout + `index.html` from the
# package artifacts produced by pipeline-package-build.sh, enforces SHA256 over
# the 4 artifacts and every index, validates the local tree, records the
# previous `gh-pages` commit as backup, commits normally (never force_orphan),
# pushes over HTTPS with GITHUB_TOKEN only through git's host-scoped
# GIT_CONFIG_* env channel, smokes the pushed tree through the repo URL and
# rolls back (force-with-lease) to the old commit on any post-push failure.
#
# Channel rules:
#   prerelease -> only versioned files/metadata; stable subtree untouched.
#   stable     -> phase 1 publishes artifacts (smoke by URL), phase 2 promotes
#                 the stable indices + index.html after smoke is green.
#
# Env (never hardcoded):
#   EVENT_HUB_EVENT_ID / EVENT_HUB_RUN_ID  (required) run id
#   PIPELINE_PACKAGE_DIR         (required) dir with packages.json + 4 artifacts
#   GITHUB_TOKEN                 (required) push token; env/header only
#   PIPELINE_PACKAGE_GPG_KEY_B64 / PIPELINE_PACKAGE_GPG_PASSPHRASE (required)
#   PIPELINE_PACKAGE_APK_KEY_B64 / PIPELINE_PACKAGE_APK_PASSPHRASE (required)
#                                signing secrets; materialized only in a 0700
#                                temp workdir (0600 files) and never logged
#   PIPELINE_PACKAGE_PAGES_URL   (default https://github.com/ravileal/nervature.git)
#   PIPELINE_PACKAGE_PAGES_BRANCH(default gh-pages)
#   PIPELINE_PACKAGE_URL_BASE    (default https://raw.githubusercontent.com/ravileal/nervature/gh-pages)
#                                post-push smokes derive the same raw path pinned to the pushed commit
#   PIPELINE_RELEASE_VERSION     (optional) must match packages.json when set
#   PIPELINE_RELEASE_CHANNEL     (optional) must match packages.json when set
#   PIPELINE_NAME                (default nervature-packages-release)
#   PIPELINE_GIT                 (default git)
#   PIPELINE_PACKAGE_TMP         (default PIPELINE_SOURCE_TMP or TMPDIR or /tmp)
#   PIPELINE_PACKAGE_DOCKER      (default docker) container smoke
#   PIPELINE_CURL                (default curl) post-push URL smoke
#   PIPELINE_DPKG_SCANPACKAGES / PIPELINE_CREATEREPO / PIPELINE_APK /
#   PIPELINE_REPO_ADD / PIPELINE_GZIP / PIPELINE_SHA256SUM  (tool overrides)
#
# Output (stdout, exactly one object): published packages artifact JSON
# (kind=packages, published=true, backup_commit, published_commit, promoted,
# stable_updated, artifacts with relative paths, indices, smoke). Human logs
# only on stderr. Exit 0 success, 64 missing env, 1 failure (with rollback when
# the remote was already touched).
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "package-publish: $*" >&2; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "package-publish: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"
if [ ! -f "$SCRIPT_DIR/lib/pipeline-package-lib.sh" ]; then
  echo "package-publish: missing package helper $SCRIPT_DIR/lib/pipeline-package-lib.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/pipeline-package-lib.sh"
if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "pipeline-package-publish: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
if [ ! -f "$SCRIPT_DIR/lib/pipeline-package-signing.sh" ]; then
  echo "pipeline-package-publish: missing package signing helper $SCRIPT_DIR/lib/pipeline-package-signing.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/pipeline-package-signing.sh"
release_load_inputs

PKG_LOG_NAME="package-publish"

progress 1 8 "validando ambiente e artefatos"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PKG_DIR="${PIPELINE_PACKAGE_DIR:-}"
TOKEN="${GITHUB_TOKEN:-}"
URL="${PIPELINE_PACKAGE_PAGES_URL:-https://github.com/ravileal/nervature.git}"
BRANCH="${PIPELINE_PACKAGE_PAGES_BRANCH:-gh-pages}"
URL_BASE="${PIPELINE_PACKAGE_URL_BASE:-https://raw.githubusercontent.com/ravileal/nervature/gh-pages}"
PIPELINE="${PIPELINE_NAME:-nervature-packages-release}"
TMP_ROOT="${PIPELINE_PACKAGE_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"

missing=""
[ -n "$RUN_ID" ] || missing="EVENT_HUB_EVENT_ID/EVENT_HUB_RUN_ID"
[ -n "$PKG_DIR" ] || missing="${missing:+$missing, }PIPELINE_PACKAGE_DIR"
[ -n "$TOKEN" ] || missing="${missing:+$missing, }GITHUB_TOKEN"
if [ -n "$missing" ]; then
  log "missing $missing (nothing published)"
  exit 64
fi
case "$URL_BASE" in
  ''|*[[:space:]]*)
    log "invalid pages URL/branch"
    exit 1
    ;;
esac
case "$BRANCH" in
  ''|*[[:space:]]*)
    log "invalid pages URL/branch"
    exit 1
    ;;
esac

WORK_SECRETS=""
CHECKOUT=""
STAGE=""
FETCH_DIR=""
cleanup() {
  local rc=$?
  pkg_sign_cleanup >/dev/null 2>&1 || true
  if [ -n "${WORK_SECRETS:-}" ]; then rm -rf -- "$WORK_SECRETS"; fi
  if [ -n "${CHECKOUT:-}" ]; then rm -rf -- "$CHECKOUT"; fi
  if [ -n "${STAGE:-}" ]; then rm -rf -- "$STAGE"; fi
  if [ -n "${FETCH_DIR:-}" ]; then rm -rf -- "$FETCH_DIR"; fi
  return "$rc"
}
trap cleanup EXIT

WORK_SECRETS=$(mktemp -d "$TMP_ROOT/pipeline-package-secrets.XXXXXX") || {
  log "could not create temp secrets dir under $TMP_ROOT"
  exit 1
}
chmod 700 "$WORK_SECRETS" || {
  rm -rf -- "$WORK_SECRETS"
  log "could not secure temp secrets dir"
  exit 1
}
pkg_sign_init "$WORK_SECRETS"

MANIFEST_FILE="$PKG_DIR/packages.json"
if [ ! -d "$PKG_DIR" ] || [ ! -f "$MANIFEST_FILE" ]; then
  log "missing package manifest: $MANIFEST_FILE"
  exit 1
fi
if ! jq -e . "$MANIFEST_FILE" >/dev/null 2>&1; then
  log "invalid package manifest JSON: $MANIFEST_FILE"
  exit 1
fi
if [ "$(jq -r '.kind // empty' "$MANIFEST_FILE")" != "packages" ]; then
  log "package manifest kind is not packages"
  exit 1
fi
VERSION=$(jq -r '.version // empty' "$MANIFEST_FILE")
CHANNEL=$(jq -r '.channel // empty' "$MANIFEST_FILE")
COMMIT=$(jq -r '.commit // empty' "$MANIFEST_FILE")
if ! pkg_validate_version_channel "$VERSION" "$CHANNEL"; then
  log "invalid release version/channel in manifest: version=$VERSION channel=$CHANNEL"
  exit 1
fi
if ! pkg_is_commit_sha "$COMMIT"; then
  log "invalid release commit in manifest: $COMMIT"
  exit 1
fi
if ! pkg_raw_base_at_commit "$URL_BASE" "$COMMIT" >/dev/null; then
  log "invalid pages URL base"
  exit 1
fi
if [ -n "${PIPELINE_RELEASE_VERSION:-}" ] && [ "$PIPELINE_RELEASE_VERSION" != "$VERSION" ]; then
  log "PIPELINE_RELEASE_VERSION mismatch: env=$PIPELINE_RELEASE_VERSION manifest=$VERSION"
  exit 1
fi
if [ -n "${PIPELINE_RELEASE_CHANNEL:-}" ] && [ "$PIPELINE_RELEASE_CHANNEL" != "$CHANNEL" ]; then
  log "PIPELINE_RELEASE_CHANNEL mismatch: env=$PIPELINE_RELEASE_CHANNEL manifest=$CHANNEL"
  exit 1
fi

FORMATS=(deb rpm apk pacman)
declare -A ART_NAME=() ART_SHA=() ART_REL=() ART_SIG_NAME=() ART_SIG_SHA=()
if [ "$(jq '.artifacts | length' "$MANIFEST_FILE")" != "4" ]; then
  log "manifest must list exactly 4 package artifacts"
  exit 1
fi
for fmt in "${FORMATS[@]}"; do
  count=$(jq -r --arg f "$fmt" '[.artifacts[] | select(.format == $f)] | length' "$MANIFEST_FILE")
  if [ "$count" != "1" ]; then
    log "manifest must list exactly one $fmt artifact (found $count)"
    exit 1
  fi
  name=$(jq -r --arg f "$fmt" '.artifacts[] | select(.format == $f) | .name // empty' "$MANIFEST_FILE")
  sha=$(jq -r --arg f "$fmt" '.artifacts[] | select(.format == $f) | .sha256 // empty' "$MANIFEST_FILE")
  if [ -z "$name" ] || [[ "$name" == */* ]] || [[ ! "$name" =~ ^[A-Za-z0-9._+-]+$ ]]; then
    log "invalid artifact name for $fmt: '$name'"
    exit 1
  fi
  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
    log "invalid SHA256 in manifest for $fmt"
    exit 1
  fi
  if [ ! -f "$PKG_DIR/$name" ]; then
    log "missing package artifact for $fmt: $name"
    exit 1
  fi
  actual_sha=$(pkg_sha256_file "$PKG_DIR/$name") || exit 1
  if [ "$actual_sha" != "$sha" ]; then
    log "SHA256 mismatch for $fmt artifact $name (manifest=$sha actual=$actual_sha)"
    exit 1
  fi
  if [ "$fmt" = "pacman" ]; then
    sig_name=$(jq -r --arg f "$fmt" '.artifacts[] | select(.format == $f) | .signature.name // empty' "$MANIFEST_FILE")
    sig_sha=$(jq -r --arg f "$fmt" '.artifacts[] | select(.format == $f) | .signature.sha256 // empty' "$MANIFEST_FILE")
    if [ -z "$sig_name" ]; then
      log "manifest missing pacman signature"
      exit 1
    fi
    if [ "$sig_name" != "${name}.sig" ] || [[ "$sig_name" == */* ]] || \
       [[ ! "$sig_name" =~ ^[A-Za-z0-9._+-]+$ ]]; then
      log "invalid pacman signature name in manifest: '$sig_name'"
      exit 1
    fi
    if [[ ! "$sig_sha" =~ ^[0-9a-f]{64}$ ]]; then
      log "invalid SHA256 in manifest for pacman signature"
      exit 1
    fi
    if [ ! -f "$PKG_DIR/$sig_name" ]; then
      log "missing pacman signature file: $sig_name"
      exit 1
    fi
    sig_actual=$(pkg_sha256_file "$PKG_DIR/$sig_name") || exit 1
    if [ "$sig_actual" != "$sig_sha" ]; then
      log "SHA256 mismatch for pacman signature $sig_name (manifest=$sig_sha actual=$sig_actual)"
      exit 1
    fi
    ART_SIG_NAME["$fmt"]="$sig_name"
    ART_SIG_SHA["$fmt"]="$sig_sha"
  fi
  ART_NAME["$fmt"]="$name"
  ART_SHA["$fmt"]="$sha"
  ART_REL["$fmt"]=$(pkg_artifact_relpath "$fmt" "$VERSION" "$CHANNEL" "$name") || {
    log "could not derive published path for $fmt"
    exit 1
  }
done

CHECKOUT=$(mktemp -d "$TMP_ROOT/pipeline-package-publish.XXXXXX") || {
  log "could not create temp checkout under $TMP_ROOT"
  exit 1
}
STAGE=$(mktemp -d "$TMP_ROOT/pipeline-package-stage.XXXXXX") || {
  log "could not create temp stage under $TMP_ROOT"
  exit 1
}
FETCH_DIR=$(mktemp -d "$TMP_ROOT/pipeline-package-fetch.XXXXXX") || {
  log "could not create temp fetch dir under $TMP_ROOT"
  exit 1
}

progress 2 8 "clonando gh-pages"
pkg_setup_git_auth "$URL" "$TOKEN" || {
  log "could not configure git auth"
  exit 1
}
if ! "$GIT_BIN" clone --branch "$BRANCH" --single-branch "$URL" "$CHECKOUT" >&2; then
  log "git clone failed for $URL branch $BRANCH"
  exit 1
fi
if ! OLD_COMMIT=$("$GIT_BIN" -C "$CHECKOUT" rev-parse HEAD 2>/dev/null); then
  log "could not resolve previous $BRANCH commit"
  exit 1
fi
OLD_COMMIT=$(printf '%s' "$OLD_COMMIT" | tr -d '[:space:]')
if ! pkg_is_commit_sha "$OLD_COMMIT"; then
  log "invalid previous $BRANCH commit: $OLD_COMMIT"
  exit 1
fi
log "recorded backup commit $OLD_COMMIT for $BRANCH"

# Build the full destination tree in STAGE (copy of current gh-pages contents).
(
  cd "$CHECKOUT" && tar --exclude=.git -cf - .
) | (
  cd "$STAGE" && tar -xf -
) || {
  log "failed to copy gh-pages tree into stage"
  exit 1
}
for fmt in "${FORMATS[@]}"; do
  rel="${ART_REL[$fmt]}"
  mkdir -p "$STAGE/$(dirname "$rel")" || exit 1
  cp "$PKG_DIR/${ART_NAME[$fmt]}" "$STAGE/$rel" || {
    log "failed to stage $fmt artifact at $rel"
    exit 1
  }
done
PACMAN_SIG_REL="${ART_REL[pacman]}.sig"
mkdir -p "$STAGE/$(dirname "$PACMAN_SIG_REL")" || exit 1
cp "$PKG_DIR/${ART_SIG_NAME[pacman]}" "$STAGE/$PACMAN_SIG_REL" || {
  log "failed to stage pacman signature at $PACMAN_SIG_REL"
  exit 1
}
if [ "$CHANNEL" = "stable" ]; then
  # Migrate the legacy flat APK tree on the next stable promotion.
  rm -f -- "$STAGE"/apk/nervature_*.apk "$STAGE/apk/APKINDEX.tar.gz"
fi

if ! pkg_gen_apt_repo "$STAGE" "$VERSION" "$CHANNEL"; then exit 1; fi
APT_BASE=$(pkg_apt_base "$STAGE" "$VERSION" "$CHANNEL") || exit 1
APT_DIST="stable"
[ "$CHANNEL" = "prerelease" ] && APT_DIST="$VERSION"
APT_DIST_DIR="$APT_BASE/dists/$APT_DIST"
for release in "$APT_DIST_DIR/Release" "$APT_DIST_DIR/main/binary-amd64/Release"; do
  if [ ! -f "$release" ]; then
    log "missing APT Release for signing: $release"
    exit 1
  fi
  if ! pkg_sign_apt_release "$release"; then
    log "APT Release signing failed: $release"
    exit 1
  fi
done

if ! pkg_gen_rpm_repo "$STAGE" "$VERSION" "$CHANNEL"; then exit 1; fi
RPM_BASE=$(pkg_rpm_base "$STAGE" "$VERSION" "$CHANNEL") || exit 1
if [ ! -f "$RPM_BASE/repodata/repomd.xml" ]; then
  log "missing RPM repomd.xml for signing: $RPM_BASE/repodata/repomd.xml"
  exit 1
fi
if ! pkg_sign_rpm_repomd "$RPM_BASE/repodata/repomd.xml"; then
  log "RPM repomd.xml signing failed"
  exit 1
fi

if ! pkg_gen_apk_repo "$STAGE" "$VERSION" "$CHANNEL"; then exit 1; fi
APK_BASE=$(pkg_apk_base "$STAGE" "$VERSION" "$CHANNEL") || exit 1
if [ ! -f "$APK_BASE/APKINDEX.tar.gz" ]; then
  log "missing APKINDEX.tar.gz for signing: $APK_BASE/APKINDEX.tar.gz"
  exit 1
fi
if ! pkg_sign_apk_index "$APK_BASE/APKINDEX.tar.gz"; then
  log "APKINDEX signing failed"
  exit 1
fi

if ! pkg_gen_pacman_repo "$STAGE" "$VERSION" "$CHANNEL"; then exit 1; fi
PACMAN_BASE=$(pkg_pacman_base "$STAGE" "$VERSION" "$CHANNEL") || exit 1
if ! pkg_sign_pacman_repo_db "$PACMAN_BASE"; then
  log "pacman repository signing failed"
  exit 1
fi

if [ "$CHANNEL" = "stable" ]; then
  if ! pkg_write_index_html "$STAGE" "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_GPG_FPR" "$PKG_SIGN_APK_PUBLIC_REL"; then
    log "failed to write signed index.html"
    exit 1
  fi
elif [ ! -f "$STAGE/index.html" ]; then
  if ! pkg_write_index_html "$STAGE" "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_GPG_FPR" "$PKG_SIGN_APK_PUBLIC_REL"; then
    log "failed to create signed index.html for prerelease"
    exit 1
  fi
fi
if ! pkg_sign_publish_keys "$STAGE"; then
  log "failed to publish active public keys into keys/"
  exit 1
fi
if ! pkg_write_sha256sums "$STAGE"; then
  log "failed to build SHA256SUMS"
  exit 1
fi

progress 3 8 "validando arvore local"
RELS=()
for fmt in "${FORMATS[@]}"; do
  RELS+=("${ART_REL[$fmt]}")
done
RELS+=("$PACMAN_SIG_REL")
if ! pkg_validate_tree "$STAGE" "$VERSION" "$CHANNEL" "${RELS[@]}"; then
  log "local tree validation failed; nothing pushed"
  exit 1
fi
if ! pkg_sign_verify_tree "$STAGE" "$VERSION" "$CHANNEL"; then
  log "local signature verification failed; nothing pushed"
  exit 1
fi

sync_tree() {
  find "$CHECKOUT" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} + || return 1
  (cd "$STAGE" && tar -cf - .) | (cd "$CHECKOUT" && tar -xf -) || return 1
  return 0
}

stage_paths() {
  "$GIT_BIN" -C "$CHECKOUT" add -u || return 1
  local paths=() p
  for p in apt rpm apk pacman keys index.html SHA256SUMS; do
    [ -e "$CHECKOUT/$p" ] && paths+=("$p")
  done
  if [ "${#paths[@]}" -gt 0 ]; then
    "$GIT_BIN" -C "$CHECKOUT" add -- "${paths[@]}" || return 1
  fi
  return 0
}

has_staged_changes() {
  ! "$GIT_BIN" -C "$CHECKOUT" diff --cached --quiet
}

commit_staged() { # commit_staged <message> -> prints commit sha
  local msg="$1"
  "$GIT_BIN" -C "$CHECKOUT" \
    -c user.name="nervature-pipeline" \
    -c user.email="pipeline@nervature.invalid" \
    commit -m "$msg" >&2 || return 1
  "$GIT_BIN" -C "$CHECKOUT" rev-parse HEAD
}

push_head() {
  "$GIT_BIN" -C "$CHECKOUT" push origin "HEAD:refs/heads/$BRANCH" >&2
}

rollback_remote() { # rollback_remote <pushed_commit>
  local pushed="$1"
  log "post-push failure; rolling back $BRANCH to $OLD_COMMIT (was $pushed)"
  if [ -z "$OLD_COMMIT" ]; then
    log "rollback impossible: no previous commit recorded"
    return 1
  fi
  if ! "$GIT_BIN" -C "$CHECKOUT" push \
    --force-with-lease="refs/heads/$BRANCH:$pushed" \
    origin "$OLD_COMMIT:refs/heads/$BRANCH" >&2; then
    log "rollback push failed"
    return 1
  fi
  local remote
  if ! remote=$("$GIT_BIN" -C "$CHECKOUT" ls-remote origin "refs/heads/$BRANCH" 2>/dev/null | awk 'NR==1{print $1}'); then
    log "rollback verification failed: ls-remote failed"
    return 1
  fi
  remote=$(printf '%s' "$remote" | tr -d '[:space:]')
  if [ "$remote" = "$OLD_COMMIT" ]; then
    log "rollback verified: $BRANCH restored to $OLD_COMMIT"
    return 0
  fi
  log "rollback verification failed: remote $BRANCH is $remote (wanted $OLD_COMMIT)"
  return 1
}

fetch_verify() { # fetch_verify <url_base> <stage_tree> <relpath>
  local url_base="${1%/}"
  local stage="$2"
  local rel="$3"
  local out="$FETCH_DIR/$rel"
  mkdir -p "$(dirname "$out")" || return 1
  if ! "$CURL_BIN" -fsSL "$url_base/$rel" -o "$out" >&2; then
    log "post-push URL smoke failed to fetch $rel"
    return 1
  fi
  [ -f "$stage/$rel" ] || {
    log "post-push smoke expected local file missing: $rel"
    return 1
  }
  local expected actual
  expected=$(pkg_sha256_file "$stage/$rel") || return 1
  actual=$(pkg_sha256_file "$out") || return 1
  if [ "$expected" != "$actual" ]; then
    log "post-push URL smoke SHA256 mismatch for $rel (expected=$expected actual=$actual)"
    return 1
  fi
  return 0
}

smoke_published_artifacts() { # smoke_published_artifacts <url_base> <stage_tree> <keys_dir>
  local url_base="$1" stage="$2" keys_dir="$3" fmt rel name dir
  for fmt in "${FORMATS[@]}"; do
    rel="${ART_REL[$fmt]}"
    name="${ART_NAME[$fmt]}"
    fetch_verify "$url_base" "$stage" "$rel" || return 1
    if [ "$fmt" = "pacman" ]; then
      fetch_verify "$url_base" "$stage" "${rel}.sig" || return 1
    fi
    dir="$FETCH_DIR/$(dirname "$rel")"
    if ! pkg_smoke_install_one "$dir" "$fmt" "$name" "$VERSION" "$keys_dir"; then
      log "post-push install smoke failed for $fmt"
      return 1
    fi
  done
  return 0
}

smoke_signed_repos() { # smoke_signed_repos <url_base> <keys_dir>
  local url_base="$1" keys_dir="$2" fmt
  for fmt in "${FORMATS[@]}"; do
    if ! pkg_smoke_signed_repo "$fmt" "$VERSION" "$CHANNEL" "$url_base" "$keys_dir"; then
      log "post-push signed repository smoke failed for $fmt"
      return 1
    fi
  done
  return 0
}

smoke_metadata() { # smoke_metadata <url_base> <stage_tree> <rel...>
  local url_base="$1" stage="$2" rel
  shift 2
  for rel in "$@"; do
    fetch_verify "$url_base" "$stage" "$rel" || return 1
  done
  return 0
}

METADATA_RELS=()
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  METADATA_RELS+=("$rel")
done <<<"$(pkg_required_index_paths "$VERSION" "$CHANNEL")"
METADATA_RELS+=("$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_APK_PUBLIC_REL" "$PACMAN_SIG_REL")
if [ "$CHANNEL" = "stable" ]; then
  METADATA_RELS+=("index.html" "SHA256SUMS")
else
  METADATA_RELS+=("SHA256SUMS")
fi

UPDATED_COMMIT=""
PUBLISHED_COMMIT=""

if [ "$CHANNEL" = "prerelease" ]; then
  progress 4 8 "commitando pre-release"
  sync_tree || {
    log "failed to sync staged tree into checkout"
    exit 1
  }
  if ! stage_paths; then
    log "git add failed"
    exit 1
  fi
  if ! has_staged_changes; then
    log "nothing to commit for prerelease $VERSION"
    exit 1
  fi
  if ! PUBLISHED_COMMIT=$(commit_staged "Publish nervature $VERSION prerelease packages"); then
    log "git commit failed"
    exit 1
  fi
  progress 5 8 "empurrando pre-release"
  if ! push_head; then
    log "git push failed; remote was not updated"
    exit 1
  fi
  UPDATED_COMMIT="$PUBLISHED_COMMIT"
  log "pushed prerelease commit $PUBLISHED_COMMIT"

  progress 6 8 "smoke pos-push pela URL"
  if ! RAW_BASE=$(pkg_raw_base_at_commit "$URL_BASE" "$UPDATED_COMMIT"); then
    rollback_remote "$UPDATED_COMMIT" || true
    log "prerelease publication failed after push; rolled back"
    exit 1
  fi
  if ! smoke_metadata "$RAW_BASE" "$STAGE" "${METADATA_RELS[@]}" || \
     ! smoke_signed_repos "$RAW_BASE" "$STAGE/keys"; then
    rollback_remote "$UPDATED_COMMIT" || true
    log "prerelease publication failed after push; rolled back"
    exit 1
  fi
else
  # Stable phase 1: publish artifacts + pacman .sig + keys; stable indices stay as they were.
  progress 4 8 "commitando artefatos estaveis"
  for fmt in "${FORMATS[@]}"; do
    rel="${ART_REL[$fmt]}"
    mkdir -p "$CHECKOUT/$(dirname "$rel")" || exit 1
    cp "$STAGE/$rel" "$CHECKOUT/$rel" || {
      log "failed to copy artifact $rel into checkout"
      exit 1
    }
  done
  mkdir -p "$CHECKOUT/$(dirname "$PACMAN_SIG_REL")" || exit 1
  cp "$STAGE/$PACMAN_SIG_REL" "$CHECKOUT/$PACMAN_SIG_REL" || {
    log "failed to copy pacman signature $PACMAN_SIG_REL into checkout"
    exit 1
  }
  mkdir -p "$CHECKOUT/keys" || exit 1
  for rel in "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_APK_PUBLIC_REL"; do
    cp "$STAGE/$rel" "$CHECKOUT/$rel" || {
      log "failed to copy public key $rel into checkout"
      exit 1
    }
  done
  if ! pkg_write_sha256sums "$CHECKOUT"; then
    log "failed to write phase-1 SHA256SUMS"
    exit 1
  fi
  if ! pkg_verify_sha256sums "$CHECKOUT"; then
    log "phase-1 SHA256SUMS verification failed"
    exit 1
  fi
  for rel in "${RELS[@]}" "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_APK_PUBLIC_REL"; do
    if ! pkg_manifest_lists "$CHECKOUT" "$rel"; then
      log "phase-1 SHA256SUMS missing $rel"
      exit 1
    fi
  done
  if ! stage_paths; then
    log "git add failed"
    exit 1
  fi
  if ! has_staged_changes; then
    log "nothing to commit for stable $VERSION"
    exit 1
  fi
  if ! PUBLISHED_COMMIT=$(commit_staged "Publish nervature $VERSION packages"); then
    log "git commit failed"
    exit 1
  fi
  progress 5 8 "empurrando artefatos"
  if ! push_head; then
    log "git push failed; remote was not updated"
    exit 1
  fi
  UPDATED_COMMIT="$PUBLISHED_COMMIT"
  log "pushed artifacts commit $PUBLISHED_COMMIT"

  progress 6 8 "smoke pos-push dos artefatos pela URL"
  if ! RAW_BASE=$(pkg_raw_base_at_commit "$URL_BASE" "$UPDATED_COMMIT"); then
    rollback_remote "$UPDATED_COMMIT" || true
    log "stable artifact publication failed after push; rolled back"
    exit 1
  fi
  if ! smoke_published_artifacts "$RAW_BASE" "$CHECKOUT" "$STAGE/keys" || \
     ! smoke_metadata "$RAW_BASE" "$CHECKOUT" \
         "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_APK_PUBLIC_REL" "SHA256SUMS"; then
    rollback_remote "$UPDATED_COMMIT" || true
    log "stable artifact publication failed after push; rolled back"
    exit 1
  fi

  # Stable phase 2: promote stable indices + index.html only after smoke green.
  progress 7 8 "promovendo indices estaveis"
  if ! sync_tree; then
    log "failed to sync staged tree into checkout during promotion"
    rollback_remote "$UPDATED_COMMIT" || true
    exit 1
  fi
  if ! stage_paths; then
    log "git add failed during promotion"
    rollback_remote "$UPDATED_COMMIT" || true
    exit 1
  fi
  if has_staged_changes; then
    if ! PUBLISHED_COMMIT=$(commit_staged "Promote stable package indices for nervature $VERSION"); then
      log "git commit failed during promotion"
      rollback_remote "$UPDATED_COMMIT" || true
      exit 1
    fi
    if ! push_head; then
      log "git push failed during promotion; rolling back"
      rollback_remote "$UPDATED_COMMIT" || true
      exit 1
    fi
    UPDATED_COMMIT="$PUBLISHED_COMMIT"
    log "pushed stable promotion commit $PUBLISHED_COMMIT"
  else
    log "stable indices already match; no promotion commit needed"
  fi
  progress 8 8 "smoke pos-push dos indices"
  if ! RAW_BASE=$(pkg_raw_base_at_commit "$URL_BASE" "$UPDATED_COMMIT"); then
    rollback_remote "$UPDATED_COMMIT" || true
    log "stable index promotion failed after push; rolled back"
    exit 1
  fi
  if ! smoke_metadata "$RAW_BASE" "$STAGE" "${METADATA_RELS[@]}" || \
     ! smoke_signed_repos "$RAW_BASE" "$STAGE/keys"; then
    rollback_remote "$UPDATED_COMMIT" || true
    log "stable index promotion failed after push; rolled back"
    exit 1
  fi
fi

artifact_json=$(jq -nc \
  --arg version "$VERSION" \
  --arg channel "$CHANNEL" \
  --arg commit "$COMMIT" \
  --arg pipeline "$PIPELINE" \
  --arg run_id "$RUN_ID" \
  --arg backup_commit "$OLD_COMMIT" \
  --arg published_commit "$PUBLISHED_COMMIT" \
  --arg deb_name "${ART_NAME[deb]}" --arg deb_sha "${ART_SHA[deb]}" --arg deb_rel "${ART_REL[deb]}" \
  --arg rpm_name "${ART_NAME[rpm]}" --arg rpm_sha "${ART_SHA[rpm]}" --arg rpm_rel "${ART_REL[rpm]}" \
  --arg apk_name "${ART_NAME[apk]}" --arg apk_sha "${ART_SHA[apk]}" --arg apk_rel "${ART_REL[apk]}" \
  --arg pacman_name "${ART_NAME[pacman]}" --arg pacman_sha "${ART_SHA[pacman]}" --arg pacman_rel "${ART_REL[pacman]}" \
  --arg pacman_sig_name "${ART_SIG_NAME[pacman]}" --arg pacman_sig_sha "${ART_SIG_SHA[pacman]}" --arg pacman_sig_rel "$PACMAN_SIG_REL" \
  --arg gpg_pub_rel "$PKG_SIGN_GPG_PUBLIC_REL" --arg apk_pub_rel "$PKG_SIGN_APK_PUBLIC_REL" --arg gpg_fpr "$PKG_SIGN_GPG_FPR" \
  --arg apt_index "$(pkg_primary_index_paths "$VERSION" "$CHANNEL" | sed -n '1p')" \
  --arg rpm_index "$(pkg_primary_index_paths "$VERSION" "$CHANNEL" | sed -n '2p')" \
  --arg apk_index "$(pkg_primary_index_paths "$VERSION" "$CHANNEL" | sed -n '3p')" \
  --arg pacman_index "$(pkg_primary_index_paths "$VERSION" "$CHANNEL" | sed -n '4p')" \
  --argjson promoted "$([ "$CHANNEL" = "stable" ] && echo true || echo false)" \
  '{
    kind: "packages",
    status: "published",
    version: $version,
    channel: $channel,
    commit: $commit,
    pipeline: $pipeline,
    run_id: $run_id,
    published: true,
    tags: [],
    local_image_id: "",
    remote_digest: "",
    backup_commit: $backup_commit,
    published_commit: $published_commit,
    promoted: $promoted,
    stable_updated: $promoted,
    artifacts: [
      {format: "deb", name: $deb_name, sha256: $deb_sha, path: $deb_rel},
      {format: "rpm", name: $rpm_name, sha256: $rpm_sha, path: $rpm_rel},
      {format: "apk", name: $apk_name, sha256: $apk_sha, path: $apk_rel},
      {format: "pacman", name: $pacman_name, sha256: $pacman_sha, path: $pacman_rel,
       signature: {name: $pacman_sig_name, sha256: $pacman_sig_sha, path: $pacman_sig_rel}}
    ],
    indices: {apt: $apt_index, rpm: $rpm_index, apk: $apk_index, pacman: $pacman_index},
    keys: {gpg: $gpg_pub_rel, apk: $apk_pub_rel, gpg_fingerprint: $gpg_fpr},
    sha256_manifest: "SHA256SUMS",
    smoke: {passed: true, post_push: true, mode: "url"}
  }') || {
  log "failed to build output artifact JSON"
  exit 1
}
log "published version=$VERSION channel=$CHANNEL commit=$PUBLISHED_COMMIT (backup $OLD_COMMIT)"
printf '%s\n' "$artifact_json"
