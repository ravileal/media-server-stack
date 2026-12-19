#!/bin/bash
# ============================================================
# pipeline-package-prune.sh — hub-executor command (nervature distro packages, F2.4)
#
# Runs only after a green release/smoke/promote. Rebuilds the gh-pages tree
# keeping only the most recently published version across apt/rpm/apk/pacman,
# removes old package files and prerelease metadata dirs, regenerates the four
# repository indices and SHA256SUMS, records the removed list, proves that no
# removed version is referenced in use, and commits/pushes normally.
#
# Env (never hardcoded):
#   EVENT_HUB_EVENT_ID / EVENT_HUB_RUN_ID  (required) run id
#   GITHUB_TOKEN                 (required) push token; env/header only
#   PIPELINE_PACKAGE_PAGES_URL   (default https://github.com/ravileal/nervature.git)
#   PIPELINE_PACKAGE_PAGES_BRANCH(default gh-pages)
#   PIPELINE_PACKAGE_URL_BASE    (default https://raw.githubusercontent.com/ravileal/nervature/gh-pages)
#                                post-push smoke derives the same raw path pinned to the pushed/current commit
#   PIPELINE_PACKAGE_CURL        (default curl) post-push key/smoke fetch
#   PIPELINE_PACKAGE_GPG_KEY_B64 / PIPELINE_PACKAGE_GPG_PASSPHRASE (required)
#   PIPELINE_PACKAGE_APK_KEY_B64 / PIPELINE_PACKAGE_APK_PASSPHRASE (required)
#                                signing secrets; materialized only in a 0700
#                                temp workdir (0600 files) and never logged
#   PIPELINE_RELEASE_VERSION     (optional) version to keep; default = latest
#                                published version found in the tree
#   PIPELINE_PACKAGE_KEEP_PREVIOUS (default 0; 1 keeps immediate previous too,
#                                only on explicit operator decision)
#   PIPELINE_PACKAGE_REFERENCES_FILE   reference source: file listing/containing
#                                versions in use (blocks prune if a removed one hits)
#   PIPELINE_PACKAGE_REFERENCE_FILES   colon-separated extra reference files
#   PIPELINE_PACKAGE_REFERENCES_CMD    executable printing used versions/references
#                                on stdout
#   At least one source with non-empty content is REQUIRED (fail closed, like
#   pipeline-prune-images.sh); no source or empty/whitespace-only references
#   refuses the prune before touching the remote.
#   PIPELINE_NAME                (default nervature-packages-release)
#   PIPELINE_GIT                 (default git)
#   PIPELINE_PACKAGE_TMP         (default PIPELINE_SOURCE_TMP or TMPDIR or /tmp)
#   PIPELINE_DPKG_SCANPACKAGES / PIPELINE_CREATEREPO / PIPELINE_APK /
#   PIPELINE_REPO_ADD / PIPELINE_GZIP / PIPELINE_SHA256SUM  (tool overrides)
#
# Output (stdout, exactly one object): prune result JSON with removed list,
# removed_versions, kept_versions, references_checked, backup/published commits.
# Exit 0 success, 64 missing env, 1 blocked/failure (remote untouched on block).
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "package-prune: $*" >&2; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "package-prune: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"
if [ ! -f "$SCRIPT_DIR/lib/pipeline-package-lib.sh" ]; then
  echo "package-prune: missing package helper $SCRIPT_DIR/lib/pipeline-package-lib.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/pipeline-package-lib.sh"
if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "pipeline-package-prune: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
if [ ! -f "$SCRIPT_DIR/lib/pipeline-package-signing.sh" ]; then
  echo "pipeline-package-prune: missing package signing helper $SCRIPT_DIR/lib/pipeline-package-signing.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/pipeline-package-signing.sh"
release_load_inputs

PKG_LOG_NAME="package-prune"

progress 1 6 "validando ambiente"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
TOKEN="${GITHUB_TOKEN:-}"
URL="${PIPELINE_PACKAGE_PAGES_URL:-https://github.com/ravileal/nervature.git}"
BRANCH="${PIPELINE_PACKAGE_PAGES_BRANCH:-gh-pages}"
URL_BASE="${PIPELINE_PACKAGE_URL_BASE:-https://raw.githubusercontent.com/ravileal/nervature/gh-pages}"
CURL_BIN="${PIPELINE_PACKAGE_CURL:-curl}"
PIPELINE="${PIPELINE_NAME:-nervature-packages-release}"
KEEP_VERSION="${PIPELINE_RELEASE_VERSION:-}"
KEEP_PREVIOUS="${PIPELINE_PACKAGE_KEEP_PREVIOUS:-0}"
TMP_ROOT="${PIPELINE_PACKAGE_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"

missing=""
[ -n "$RUN_ID" ] || missing="EVENT_HUB_EVENT_ID/EVENT_HUB_RUN_ID"
[ -n "$TOKEN" ] || missing="${missing:+$missing, }GITHUB_TOKEN"
if [ -n "$missing" ]; then
  log "missing $missing (nothing pruned)"
  exit 64
fi
if [ -n "$KEEP_VERSION" ] && ! pkg_is_semver "$KEEP_VERSION"; then
  log "invalid PIPELINE_RELEASE_VERSION: $KEEP_VERSION"
  exit 1
fi
case "$KEEP_PREVIOUS" in
  0|1) ;;
  *)
    log "invalid PIPELINE_PACKAGE_KEEP_PREVIOUS: $KEEP_PREVIOUS (want 0 or 1)"
    exit 1
    ;;
esac
if [ -z "$BRANCH" ] || [[ "$BRANCH" == *[[:space:]]* ]]; then
  log "invalid pages branch: '$BRANCH'"
  exit 1
fi
if [ -z "$URL_BASE" ] || [[ "$URL_BASE" == *[[:space:]]* ]]; then
  log "invalid pages URL base"
  exit 1
fi

WORK=""
WORK_SECRETS=""
CHECKOUT=""
cleanup() {
  local rc=$?
  pkg_sign_cleanup >/dev/null 2>&1 || true
  if [ -n "${WORK_SECRETS:-}" ]; then rm -rf -- "$WORK_SECRETS"; fi
  if [ -n "${WORK:-}" ]; then rm -rf -- "$WORK"; fi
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

WORK=$(mktemp -d "$TMP_ROOT/pipeline-package-prune.XXXXXX") || {
  log "could not create temp work dir under $TMP_ROOT"
  exit 1
}
CHECKOUT="$WORK/checkout"
REMOVED_TSV="$WORK/removed.tsv"
REFS_CONTENT="$WORK/references.txt"
REFS_LIST="$WORK/references.list"
KEYS_DL="$WORK/keys"
: >"$REMOVED_TSV"
: >"$REFS_CONTENT"
: >"$REFS_LIST"

progress 2 6 "clonando gh-pages"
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
if ! pkg_raw_base_at_commit "$URL_BASE" "$OLD_COMMIT" >/dev/null; then
  log "invalid pages URL base"
  exit 1
fi
log "recorded backup commit $OLD_COMMIT for $BRANCH"

apk_version_from_base() { # apk_version_from_base <canonical-apk-basename>
  local base="$1" pkgver ver
  case "$base" in
    nervature-*.apk) ;;
    *) return 1 ;;
  esac
  pkgver="${base#nervature-}"
  pkgver="${pkgver%.apk}"
  ver="${pkgver%-r[0-9]*}"
  printf '%s\n' "${ver//_/-}"
}

stable_versions_in_tree() {
  (
    cd "$CHECKOUT" || exit 1
    {
      if [ -d apt/pool/main ]; then find apt/pool/main -maxdepth 1 -type f -name 'nervature_*.deb' -printf '%f\n' | sed -n 's/^nervature_\(.*\)_amd64\.deb$/\1/p'; fi
      if [ -d rpm/packages ]; then find rpm/packages -maxdepth 1 -type f -name 'nervature-*.rpm' -printf '%f\n' | sed -n 's/^nervature-\(.*\)-1\.x86_64\.rpm$/\1/p'; fi
      if [ -d apk/x86_64 ]; then
        while IFS= read -r base; do
          [ -n "$base" ] || continue
          apk_version_from_base "$base" || true
        done < <(find apk/x86_64 -maxdepth 1 -type f -name 'nervature-*.apk' -printf '%f\n' | LC_ALL=C sort)
      fi
      if [ -d pacman ]; then find pacman -maxdepth 1 -type f -name 'nervature-*.pkg.tar.zst' -printf '%f\n' | sed -n 's/^nervature-\(.*\)-1-x86_64\.pkg\.tar\.zst$/\1/p'; fi
    } | while IFS= read -r ver; do
      [ -n "$ver" ] || continue
      pkg_is_semver "$ver" && printf '%s\n' "$ver"
    done
  ) | LC_ALL=C sort -u -V
}

prerelease_versions_in_tree() {
  (
    cd "$CHECKOUT" || exit 1
    for base in apt/prerelease rpm/prerelease apk/prerelease pacman/prerelease; do
      [ -d "$base" ] || continue
      find "$base" -mindepth 1 -maxdepth 1 -type d -printf '%f\n'
    done
  ) | while IFS= read -r ver; do
    [ -n "$ver" ] || continue
    pkg_is_semver "$ver" && printf '%s\n' "$ver"
  done | LC_ALL=C sort -u -V
}

STABLE_VERSIONS=$(stable_versions_in_tree || true)
PRERELEASE_VERSIONS=$(prerelease_versions_in_tree || true)
ALL_VERSIONS=$(printf '%s\n%s\n' "$STABLE_VERSIONS" "$PRERELEASE_VERSIONS" | sed '/^$/d' | LC_ALL=C sort -u -V)
if [ -z "$ALL_VERSIONS" ]; then
  log "no published nervature packages found in $BRANCH"
  exit 1
fi
if [ -n "$KEEP_VERSION" ]; then
  if ! printf '%s\n' "$ALL_VERSIONS" | grep -Fxq "$KEEP_VERSION"; then
    log "target version $KEEP_VERSION is not published in $BRANCH"
    exit 1
  fi
else
  # Default: most recent published stable version; fall back to prereleases
  # only when no stable version exists.
  if [ -n "$STABLE_VERSIONS" ]; then
    KEEP_VERSION=$(printf '%s\n' "$STABLE_VERSIONS" | tail -n1)
  else
    KEEP_VERSION=$(printf '%s\n' "$PRERELEASE_VERSIONS" | tail -n1)
  fi
fi
case "$KEEP_VERSION" in
  *-*) KEEP_CHANNEL="prerelease" ;;
  *) KEEP_CHANNEL="stable" ;;
esac
log "target keep version=$KEEP_VERSION channel=$KEEP_CHANNEL"

KEEP_VERSIONS=("$KEEP_VERSION")
if [ "$KEEP_PREVIOUS" = "1" ]; then
  prev_pool="$STABLE_VERSIONS"
  [ "$KEEP_CHANNEL" = "prerelease" ] && prev_pool="$PRERELEASE_VERSIONS"
  prev=$(printf '%s\n' "$prev_pool" | awk -v k="$KEEP_VERSION" 'p && $0 == k { print p; exit } { p = $0 }')
  if [ -n "$prev" ] && [ "$prev" != "$KEEP_VERSION" ]; then
    KEEP_VERSIONS+=("$prev")
  fi
fi

is_kept() { # is_kept <version>
  local v="$1" k
  for k in "${KEEP_VERSIONS[@]}"; do
    [ "$k" = "$v" ] && return 0
  done
  return 1
}

TO_REMOVE=()
while IFS= read -r ver; do
  [ -n "$ver" ] || continue
  is_kept "$ver" || TO_REMOVE+=("$ver")
done <<<"$ALL_VERSIONS"

progress 3 6 "verificando referencias em uso"
add_reference_source() { # add_reference_source <label> <file>
  local label="$1" file="$2"
  if [ ! -r "$file" ]; then
    log "reference source unreadable: $file"
    return 1
  fi
  cat "$file" >>"$REFS_CONTENT" || return 1
  printf '%s\n' "$label" >>"$REFS_LIST"
  return 0
}
REFS_TMP="$WORK/ref-entry.txt"
if [ -n "${PIPELINE_PACKAGE_REFERENCES_FILE:-}" ]; then
  add_reference_source "$PIPELINE_PACKAGE_REFERENCES_FILE" "$PIPELINE_PACKAGE_REFERENCES_FILE" || exit 1
fi
if [ -n "${PIPELINE_PACKAGE_REFERENCE_FILES:-}" ]; then
  IFS=':' read -r -a _extra_refs <<<"$PIPELINE_PACKAGE_REFERENCE_FILES"
  for _ref_file in "${_extra_refs[@]}"; do
    [ -n "$_ref_file" ] || continue
    add_reference_source "$_ref_file" "$_ref_file" || exit 1
  done
fi
if [ -n "${PIPELINE_PACKAGE_REFERENCES_CMD:-}" ]; then
  if ! "$PIPELINE_PACKAGE_REFERENCES_CMD" >"$REFS_TMP" 2>/dev/null; then
    log "reference command failed: $PIPELINE_PACKAGE_REFERENCES_CMD"
    exit 1
  fi
  cat "$REFS_TMP" >>"$REFS_CONTENT" || exit 1
  printf '%s\n' "cmd:$PIPELINE_PACKAGE_REFERENCES_CMD" >>"$REFS_LIST"
fi

if [ -z "${PIPELINE_PACKAGE_REFERENCES_FILE:-}" ] && [ -z "${PIPELINE_PACKAGE_REFERENCE_FILES:-}" ] \
   && [ -z "${PIPELINE_PACKAGE_REFERENCES_CMD:-}" ]; then
  log "no reference source configured with references (PIPELINE_PACKAGE_REFERENCES_FILE, PIPELINE_PACKAGE_REFERENCE_FILES or PIPELINE_PACKAGE_REFERENCES_CMD); empty is not a proof, refusing prune"
  exit 1
fi
if [ ! -s "$REFS_LIST" ] || ! grep -q '[^[:space:]]' "$REFS_CONTENT"; then
  log "reference sources are empty/whitespace-only; empty is not a proof, refusing prune (nothing changed)"
  exit 1
fi

for ver in "${TO_REMOVE[@]}"; do
  esc=$(printf '%s' "$ver" | sed 's/[][\.^$*+?(){}|\\]/\\&/g')
  pattern="(^|[^0-9A-Za-z._-])v?${esc}([^0-9A-Za-z._-]|$)"
  if grep -Eq -- "$pattern" "$REFS_CONTENT" 2>/dev/null; then
    log "version $ver is referenced in use; prune blocked (nothing changed)"
    exit 1
  fi
done

progress 4 6 "removendo versoes antigas e regerando indices"
record_removed() { # record_removed <format> <version> <relpath>
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$REMOVED_TSV"
}

remove_old_stable_files() { # remove_old_stable_files <format> <dir> <glob> <kind>
  local fmt="$1" dir="$2" pattern="$3" kind="$4"
  [ -d "$CHECKOUT/$dir" ] || return 0
  local base ver rel
  while IFS= read -r base; do
    [ -n "$base" ] || continue
    case "$kind" in
      deb) ver=$(printf '%s' "$base" | sed -n 's/^nervature_\(.*\)_amd64\.deb$/\1/p') ;;
      rpm) ver=$(printf '%s' "$base" | sed -n 's/^nervature-\(.*\)-1\.x86_64\.rpm$/\1/p') ;;
      apk) if ! ver=$(apk_version_from_base "$base"); then continue; fi ;;
      pacman) ver=$(printf '%s' "$base" | sed -n 's/^nervature-\(.*\)-1-x86_64\.pkg\.tar\.zst$/\1/p') ;;
    esac
    pkg_is_semver "$ver" || continue
    if ! is_kept "$ver"; then
      rel="$dir/$base"
      record_removed "$fmt" "$ver" "$rel"
      rm -f "$CHECKOUT/$rel" || return 1
      if [ "$fmt" = "pacman" ] && [ -f "$CHECKOUT/$rel.sig" ]; then
        record_removed pacman "$ver" "$rel.sig"
        rm -f "$CHECKOUT/$rel.sig" || return 1
      fi
    fi
  done < <(find "$CHECKOUT/$dir" -maxdepth 1 -type f -name "$pattern" -printf '%f\n' | LC_ALL=C sort)
  return 0
}

remove_legacy_flat_apk() {
  local base ver rel
  [ -d "$CHECKOUT/apk" ] || return 0
  while IFS= read -r base; do
    [ -n "$base" ] || continue
    ver=$(printf '%s' "$base" | sed -n 's/^nervature_\(.*\)_x86_64\.apk$/\1/p')
    [ -n "$ver" ] || ver="legacy"
    rel="apk/$base"
    record_removed apk "$ver" "$rel"
    rm -f "$CHECKOUT/$rel" || return 1
  done < <(find "$CHECKOUT/apk" -maxdepth 1 -type f -name 'nervature_*.apk' -printf '%f\n' | LC_ALL=C sort)
  if [ -f "$CHECKOUT/apk/APKINDEX.tar.gz" ]; then
    record_removed apk "legacy" "apk/APKINDEX.tar.gz"
    rm -f "$CHECKOUT/apk/APKINDEX.tar.gz" || return 1
  fi
  return 0
}

remove_old_stable_files deb apt/pool/main 'nervature_*.deb' deb || exit 1
remove_old_stable_files rpm rpm/packages 'nervature-*.rpm' rpm || exit 1
remove_old_stable_files apk apk/x86_64 'nervature-*.apk' apk || exit 1
remove_old_stable_files pacman pacman 'nervature-*.pkg.tar.zst' pacman || exit 1
remove_legacy_flat_apk || exit 1

remove_old_prerelease_dirs() { # remove_old_prerelease_dirs
  local fmt base dir ver rel f
  while IFS='|' read -r fmt base; do
    [ -d "$CHECKOUT/$base" ] || continue
    while IFS= read -r ver; do
      [ -n "$ver" ] || continue
      is_kept "$ver" && continue
      rel="$base/$ver"
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        record_removed "$fmt" "$ver" "$f"
      done < <(cd "$CHECKOUT" && find "$rel" -type f | LC_ALL=C sort)
      rm -rf "$CHECKOUT/$rel" || return 1
    done < <(find "$CHECKOUT/$base" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort -V)
    rmdir "$CHECKOUT/$base" 2>/dev/null || true
  done <<'EOF'
deb|apt/prerelease
rpm|rpm/prerelease
apk|apk/prerelease
pacman|pacman/prerelease
EOF
  return 0
}
remove_old_prerelease_dirs || exit 1

if ! pkg_gen_apt_repo "$CHECKOUT" "$KEEP_VERSION" stable; then exit 1; fi
if ! pkg_gen_rpm_repo "$CHECKOUT" "$KEEP_VERSION" stable; then exit 1; fi
if ! pkg_gen_apk_repo "$CHECKOUT" "$KEEP_VERSION" stable; then exit 1; fi
if ! pkg_gen_pacman_repo "$CHECKOUT" "$KEEP_VERSION" stable; then exit 1; fi

for release in "$CHECKOUT/apt/dists/stable/Release" \
               "$CHECKOUT/apt/dists/stable/main/binary-amd64/Release"; do
  if [ -f "$release" ]; then
    if ! pkg_sign_apt_release "$release"; then
      log "APT Release signing failed: $release"
      exit 1
    fi
  elif [ "$KEEP_CHANNEL" = "stable" ]; then
    log "missing APT Release after prune: $release"
    exit 1
  fi
done
RPM_REPOMD="$CHECKOUT/rpm/repodata/repomd.xml"
if [ -f "$RPM_REPOMD" ]; then
  if ! pkg_sign_rpm_repomd "$RPM_REPOMD"; then
    log "RPM repomd.xml signing failed"
    exit 1
  fi
elif [ "$KEEP_CHANNEL" = "stable" ]; then
  log "missing RPM repomd.xml after prune"
  exit 1
fi
APK_INDEX="$CHECKOUT/apk/x86_64/APKINDEX.tar.gz"
if [ -f "$APK_INDEX" ]; then
  if ! pkg_sign_apk_index "$APK_INDEX"; then
    log "APKINDEX signing failed"
    exit 1
  fi
elif [ "$KEEP_CHANNEL" = "stable" ]; then
  log "missing APKINDEX.tar.gz after prune"
  exit 1
fi
if [ -f "$CHECKOUT/pacman/nervature.db.tar.gz" ] && \
   [ -f "$CHECKOUT/pacman/nervature.files.tar.gz" ]; then
  if ! pkg_sign_pacman_repo_db "$CHECKOUT/pacman"; then
    log "pacman repository signing failed"
    exit 1
  fi
elif [ "$KEEP_CHANNEL" = "stable" ]; then
  log "missing pacman db/files after prune"
  exit 1
fi
if ! pkg_sign_publish_keys "$CHECKOUT"; then
  log "failed to publish active public keys into keys/"
  exit 1
fi

if ! pkg_write_sha256sums "$CHECKOUT"; then
  log "failed to rebuild SHA256SUMS"
  exit 1
fi
if ! pkg_verify_sha256sums "$CHECKOUT"; then
  log "pruned tree SHA256SUMS verification failed"
  exit 1
fi

progress 5 6 "validando arvore podada"
# Kept version must still be present in all four formats and covered by SHA256SUMS.
KEPT_RELS=()
for fmt in deb rpm apk pacman; do
  case "$fmt" in
    deb) matches=$(find "$CHECKOUT/apt" -type f -name "nervature_${KEEP_VERSION}_amd64.deb" 2>/dev/null || true) ;;
    rpm) matches=$(find "$CHECKOUT/rpm" -type f -name "nervature-${KEEP_VERSION}-1.x86_64.rpm" 2>/dev/null || true) ;;
    apk)
      _apk_dir="$CHECKOUT/apk/x86_64"
      [ "$KEEP_CHANNEL" = "prerelease" ] && _apk_dir="$CHECKOUT/apk/prerelease/$KEEP_VERSION/x86_64"
      matches=""
      if [ -d "$_apk_dir" ]; then
        while IFS= read -r _apk_f; do
          [ -n "$_apk_f" ] || continue
          _apk_base=$(basename -- "$_apk_f")
          _apk_ver=$(apk_version_from_base "$_apk_base" || true)
          if [ "$_apk_ver" = "$KEEP_VERSION" ]; then
            matches="${matches}${_apk_f}"$'\n'
          fi
        done < <(find "$_apk_dir" -maxdepth 1 -type f -name 'nervature-*.apk' | LC_ALL=C sort)
      fi
      ;;
    pacman) matches=$(find "$CHECKOUT/pacman" -type f -name "nervature-${KEEP_VERSION}-1-x86_64.pkg.tar.zst" 2>/dev/null || true) ;;
  esac
  if [ -z "$matches" ]; then
    log "kept version $KEEP_VERSION has no $fmt artifact after prune"
    exit 1
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel="${f#"$CHECKOUT"/}"
    KEPT_RELS+=("$rel")
    if ! pkg_manifest_lists "$CHECKOUT" "$rel"; then
      log "kept artifact missing from SHA256SUMS: $rel"
      exit 1
    fi
    if [ "$fmt" = "pacman" ]; then
      if [ ! -s "$CHECKOUT/$rel.sig" ]; then
        log "kept pacman package signature missing: $rel.sig"
        exit 1
      fi
      if ! pkg_sign_verify_detached "$CHECKOUT/$rel" "$CHECKOUT/$rel.sig"; then
        log "kept pacman package signature invalid: $rel.sig"
        exit 1
      fi
      KEPT_RELS+=("$rel.sig")
      if ! pkg_manifest_lists "$CHECKOUT" "$rel.sig"; then
        log "kept pacman package signature missing from SHA256SUMS: $rel.sig"
        exit 1
      fi
    fi
  done <<<"$matches"
done
if [ "$KEEP_CHANNEL" = "stable" ]; then
  while IFS= read -r idx; do
    [ -n "$idx" ] || continue
    [ -f "$CHECKOUT/$idx" ] || {
      log "missing stable index after prune: $idx"
      exit 1
    }
    pkg_manifest_lists "$CHECKOUT" "$idx" || {
      log "stable index missing from SHA256SUMS: $idx"
      exit 1
    }
  done <<<"$(pkg_required_index_paths "$KEEP_VERSION" stable)"
else
  while IFS= read -r idx; do
    [ -n "$idx" ] || continue
    [ -f "$CHECKOUT/$idx" ] || {
      log "missing prerelease index after prune: $idx"
      exit 1
    }
    pkg_manifest_lists "$CHECKOUT" "$idx" || {
      log "prerelease index missing from SHA256SUMS: $idx"
      exit 1
    }
  done <<<"$(pkg_required_index_paths "$KEEP_VERSION" prerelease)"
fi
while IFS=$'\t' read -r _fmt _ver rel; do
  [ -n "${rel:-}" ] || continue
  if [ -e "$CHECKOUT/$rel" ]; then
    log "removed path still present after prune: $rel"
    exit 1
  fi
done <"$REMOVED_TSV"

if ! pkg_validate_tree "$CHECKOUT" "$KEEP_VERSION" "$KEEP_CHANNEL" "${KEPT_RELS[@]}"; then
  log "pruned tree validation failed; nothing pushed"
  exit 1
fi
if ! pkg_sign_verify_tree "$CHECKOUT" "$KEEP_VERSION" "$KEEP_CHANNEL"; then
  log "pruned tree signature verification failed; nothing pushed"
  exit 1
fi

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

if ! stage_paths; then
  log "git add failed"
  exit 1
fi
NEW_COMMIT="$OLD_COMMIT"
PUSHED=0
if "$GIT_BIN" -C "$CHECKOUT" diff --cached --quiet; then
  log "nothing to prune (tree already clean)"
else
  progress 6 6 "commitando e empurrando arvore limpa"
  if ! "$GIT_BIN" -C "$CHECKOUT" \
    -c user.name="nervature-pipeline" \
    -c user.email="pipeline@nervature.invalid" \
    commit -m "Prune nervature packages keeping $KEEP_VERSION" >&2; then
    log "git commit failed"
    exit 1
  fi
  NEW_COMMIT=$("$GIT_BIN" -C "$CHECKOUT" rev-parse HEAD) || exit 1
  if ! "$GIT_BIN" -C "$CHECKOUT" push origin "HEAD:refs/heads/$BRANCH" >&2; then
    log "git push failed; remote was not updated"
    exit 1
  fi
  remote=$("$GIT_BIN" -C "$CHECKOUT" ls-remote origin "refs/heads/$BRANCH" 2>/dev/null | awk 'NR==1{print $1}' || true)
  remote=$(printf '%s' "$remote" | tr -d '[:space:]')
  if [ "$remote" != "$NEW_COMMIT" ]; then
    log "push verification failed: remote $BRANCH is ${remote:-unknown} (wanted $NEW_COMMIT)"
    exit 1
  fi
  log "pruned and pushed commit $NEW_COMMIT (backup $OLD_COMMIT)"
  PUSHED=1
fi

if ! RAW_BASE=$(pkg_raw_base_at_commit "$URL_BASE" "$NEW_COMMIT"); then
  if [ "$PUSHED" = "1" ]; then
    rollback_remote "$NEW_COMMIT" || true
    log "prune publication failed after push; rolled back"
  fi
  log "prune post-push smoke could not derive commit-pinned raw URL base"
  exit 1
fi

if [ "$PUSHED" = "1" ]; then
  smoke_failed=0
  if ! mkdir -p "$KEYS_DL"; then
    log "could not create key download dir"
    smoke_failed=1
  fi
  if [ "$smoke_failed" = "0" ]; then
    for rel in "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_APK_PUBLIC_REL"; do
      key_out="$KEYS_DL/$(basename -- "$rel")"
      if ! "$CURL_BIN" -fsSL "${RAW_BASE%/}/$rel" -o "$key_out" >&2; then
        log "post-push smoke failed to fetch public key $rel"
        smoke_failed=1
        break
      fi
      expected_sha=$(pkg_sha256_file "$CHECKOUT/$rel") || { smoke_failed=1; break; }
      actual_sha=$(pkg_sha256_file "$key_out") || { smoke_failed=1; break; }
      if [ "$expected_sha" != "$actual_sha" ]; then
        log "post-push public key SHA256 mismatch for $rel"
        smoke_failed=1
        break
      fi
    done
  fi
  if [ "$smoke_failed" = "0" ]; then
    for fmt in deb rpm apk pacman; do
      if ! pkg_smoke_signed_repo "$fmt" "$KEEP_VERSION" "$KEEP_CHANNEL" "$RAW_BASE" "$KEYS_DL"; then
        log "post-push signed repository smoke failed for $fmt"
        smoke_failed=1
        break
      fi
    done
  fi
  if [ "$smoke_failed" != "0" ]; then
    rollback_remote "$NEW_COMMIT" || true
    log "prune publication failed after push; rolled back"
    exit 1
  fi
fi

removed_json=$(jq -R -s '
  split("\n")
  | map(select(length > 0))
  | map(split("\t") | {format: .[0], version: .[1], path: .[2]})
' "$REMOVED_TSV") || exit 1
removed_versions_json=$(printf '%s\n' "${TO_REMOVE[@]:-}" | sed '/^$/d' | jq -R . | jq -s .) || exit 1
kept_versions_json=$(printf '%s\n' "${KEEP_VERSIONS[@]}" | jq -R . | jq -s .) || exit 1
references_json=$(jq -R -s 'split("\n") | map(select(length > 0))' "$REFS_LIST") || exit 1

artifact_json=$(jq -nc \
  --arg version "$KEEP_VERSION" \
  --arg channel "$KEEP_CHANNEL" \
  --arg commit "${PIPELINE_RELEASE_COMMIT:-}" \
  --arg pipeline "$PIPELINE" \
  --arg run_id "$RUN_ID" \
  --arg backup_commit "$OLD_COMMIT" \
  --arg published_commit "$NEW_COMMIT" \
  --argjson removed "$removed_json" \
  --argjson removed_versions "$removed_versions_json" \
  --argjson kept_versions "$kept_versions_json" \
  --argjson references_checked "$references_json" \
  '{
    kind: "packages",
    status: "pruned",
    action: "prune",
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
    removed: $removed,
    removed_versions: $removed_versions,
    kept_versions: $kept_versions,
    references_checked: $references_checked,
    sha256_manifest: "SHA256SUMS"
  }') || {
  log "failed to build prune result JSON"
  exit 1
}
log "prune complete keep=$KEEP_VERSION removed=${#TO_REMOVE[@]} version(s)"
printf '%s\n' "$artifact_json"
