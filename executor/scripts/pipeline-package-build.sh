#!/bin/bash
# ============================================================
# pipeline-package-build.sh — hub-executor command (nervature distro packages)
#
# Checks out a pinned release of nervature into a temporary directory, applies
# the release version to the temporary Cargo.toml/Cargo.lock (the source tree is
# never modified), builds the three static musl release binaries with `cargo
# build --release --locked --target x86_64-unknown-linux-musl` and copies them
# into target/release/ for the tarball and the four distro packages through nfpm
# (VERSION=<version>), then runs a local install smoke for each format in a
# clean container (including Alpine musl).
#
# Env (never hardcoded):
#   EVENT_HUB_EVENT_ID / EVENT_HUB_RUN_ID  (required) run id
#   PIPELINE_RELEASE_VERSION     (required) exact semver, without leading v
#   PIPELINE_RELEASE_CHANNEL     (required) stable | prerelease
#   PIPELINE_PACKAGE_DIR         (required) output dir owned by the pipeline
#                                (receives packages, tarball, sums, packages.json)
#   PIPELINE_RELEASE_REF         (default v<version>) tag/ref to checkout
#   PIPELINE_RELEASE_COMMIT      (optional) pinned commit expected at checkout
#   PIPELINE_PACKAGE_REPO_URL    (default https://github.com/ravileal/nervature.git)
#   GITHUB_TOKEN                 (optional) clone token; injected only via
#                                host-scoped GIT_CONFIG_* env, never argv/log
#   PIPELINE_PACKAGE_GPG_KEY_B64 / PIPELINE_PACKAGE_GPG_PASSPHRASE (required)
#   PIPELINE_PACKAGE_APK_KEY_B64 / PIPELINE_PACKAGE_APK_PASSPHRASE (required)
#                                signing secrets; materialized only in a 0700
#                                temp workdir (0600 files) and never logged
#   PIPELINE_NAME                (default nervature-packages-release)
#   PIPELINE_GIT                 (default git)
#   PIPELINE_CARGO               (default cargo)
#   PIPELINE_NFPM                (default nfpm)
#   PIPELINE_PACKAGE_DOCKER      (default docker) local install smoke runtime
#   PIPELINE_PACKAGE_TMP         (default PIPELINE_SOURCE_TMP or TMPDIR or /tmp)
#
# Output (stdout, exactly one object):
#   {"kind":"packages","status":"built","version":...,"channel":...,
#    "commit":...,"ref":...,"pipeline":...,"run_id":...,
#    "published":false,"tags":[],"local_image_id":"","remote_digest":"",
#    "artifacts":[{"format":"deb","name":...,"sha256":...}, ...],
#    "tarball":{...},"checksums":{...},"smoke":{"passed":true,...}}
#
# Exit codes: 0 success, 64 missing env, 1 invalid input or build/smoke failure.
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "package-build: $*" >&2; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "package-build: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"
if [ ! -f "$SCRIPT_DIR/lib/pipeline-package-lib.sh" ]; then
  echo "package-build: missing package helper $SCRIPT_DIR/lib/pipeline-package-lib.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/pipeline-package-lib.sh"
if [ ! -f "$SCRIPT_DIR/lib/release-inputs.sh" ]; then
  echo "pipeline-package-build: missing release input helper $SCRIPT_DIR/lib/release-inputs.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/release-inputs.sh"
if [ ! -f "$SCRIPT_DIR/lib/pipeline-package-signing.sh" ]; then
  echo "pipeline-package-build: missing package signing helper $SCRIPT_DIR/lib/pipeline-package-signing.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/pipeline-package-signing.sh"
release_load_inputs

PKG_LOG_NAME="package-build"

progress 1 6 "validando ambiente"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
VERSION="${PIPELINE_RELEASE_VERSION:-}"
CHANNEL="${PIPELINE_RELEASE_CHANNEL:-}"
OUT_DIR="${PIPELINE_PACKAGE_DIR:-}"
URL="${PIPELINE_PACKAGE_REPO_URL:-https://github.com/ravileal/nervature.git}"
REF="${PIPELINE_RELEASE_REF:-}"
if [ -z "$REF" ] && [ -n "$VERSION" ]; then
  REF="v$VERSION"
fi
EXPECTED_COMMIT="${PIPELINE_RELEASE_COMMIT:-}"
PIPELINE="${PIPELINE_NAME:-nervature-packages-release}"
CARGO_BIN="${PIPELINE_CARGO:-cargo}"
NFPM_BIN="${PIPELINE_NFPM:-nfpm}"
TMP_ROOT="${PIPELINE_PACKAGE_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"

missing=""
[ -n "$RUN_ID" ] || missing="EVENT_HUB_EVENT_ID/EVENT_HUB_RUN_ID"
[ -n "$VERSION" ] || missing="${missing:+$missing, }PIPELINE_RELEASE_VERSION"
[ -n "$CHANNEL" ] || missing="${missing:+$missing, }PIPELINE_RELEASE_CHANNEL"
[ -n "$OUT_DIR" ] || missing="${missing:+$missing, }PIPELINE_PACKAGE_DIR"
if [ -n "$missing" ]; then
  log "missing $missing (nothing built)"
  exit 64
fi

if ! pkg_validate_version_channel "$VERSION" "$CHANNEL"; then
  log "invalid release version/channel: version=$VERSION channel=$CHANNEL"
  exit 1
fi
if [ -z "$REF" ] || [[ "$REF" == *[[:space:]]* ]]; then
  log "invalid PIPELINE_RELEASE_REF='$REF'"
  exit 1
fi
if [ -n "$EXPECTED_COMMIT" ] && ! pkg_is_commit_sha "$EXPECTED_COMMIT"; then
  log "invalid PIPELINE_RELEASE_COMMIT='$EXPECTED_COMMIT'"
  exit 1
fi
if [ -e "$OUT_DIR" ] && [ ! -d "$OUT_DIR" ]; then
  log "PIPELINE_PACKAGE_DIR exists and is not a directory: $OUT_DIR"
  exit 1
fi

WORK_SECRETS=""
CHECKOUT=""
WORK_OUT=""
cleanup() {
  local rc=$?
  pkg_sign_cleanup >/dev/null 2>&1 || true
  if [ -n "${WORK_SECRETS:-}" ]; then rm -rf -- "$WORK_SECRETS"; fi
  if [ -n "${CHECKOUT:-}" ]; then rm -rf -- "$CHECKOUT"; fi
  if [ -n "${WORK_OUT:-}" ]; then rm -rf -- "$WORK_OUT"; fi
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

CHECKOUT=$(mktemp -d "$TMP_ROOT/pipeline-package-build.XXXXXX") || {
  log "could not create temp checkout under $TMP_ROOT"
  exit 1
}
WORK_OUT=$(mktemp -d "$TMP_ROOT/pipeline-package-out.XXXXXX") || {
  log "could not create temp output under $TMP_ROOT"
  exit 1
}

progress 2 6 "clonando release"
pkg_setup_git_auth "$URL" "${GITHUB_TOKEN:-}" || {
  log "could not configure git auth"
  exit 1
}
if ! "$GIT_BIN" clone --branch "$REF" --depth 1 "$URL" "$CHECKOUT" >&2; then
  log "git clone failed for $URL ref $REF"
  exit 1
fi
if ! commit=$("$GIT_BIN" -C "$CHECKOUT" rev-parse HEAD 2>/dev/null); then
  log "git rev-parse HEAD failed in checkout"
  exit 1
fi
commit=$(printf '%s' "$commit" | tr -d '[:space:]')
if ! pkg_is_commit_sha "$commit"; then
  log "invalid checked-out commit: $commit"
  exit 1
fi
if [ -n "$EXPECTED_COMMIT" ] && [ "$commit" != "$EXPECTED_COMMIT" ]; then
  log "release commit mismatch: expected $EXPECTED_COMMIT got $commit"
  exit 1
fi
log "checked out ref=$REF commit=$commit"

progress 3 6 "aplicando versao da release"
if [ ! -f "$CHECKOUT/Cargo.toml" ]; then
  log "checkout has no Cargo.toml"
  exit 1
fi
if [ ! -f "$CHECKOUT/Cargo.lock" ]; then
  log "checkout has no Cargo.lock (required by --locked)"
  exit 1
fi
version_lines=$(grep -c '^version = ' "$CHECKOUT/Cargo.toml" || true)
if [ "$version_lines" != "1" ]; then
  log "expected exactly 1 '^version = ' line in Cargo.toml, found $version_lines"
  exit 1
fi
sed -i "s/^version = \".*\"/version = \"$VERSION\"/" "$CHECKOUT/Cargo.toml" || {
  log "failed to apply version to temporary Cargo.toml"
  exit 1
}
lock_tmp="$CHECKOUT/Cargo.lock.tmp"
awk -v ver="$VERSION" '
  /^name = "nervature"$/ {
    print
    if (getline > 0) {
      if ($0 ~ /^version = "/) {
        print "version = \"" ver "\""
        next
      }
      print
    }
    next
  }
  { print }
' "$CHECKOUT/Cargo.lock" >"$lock_tmp" || {
  log "failed to rewrite temporary Cargo.lock"
  rm -f "$lock_tmp"
  exit 1
}
mv "$lock_tmp" "$CHECKOUT/Cargo.lock" || {
  log "failed to replace temporary Cargo.lock"
  exit 1
}
if ! awk -v ver="$VERSION" '
  /^name = "nervature"$/ { seen=1; next }
  seen && /^version = "/ { ok = ($0 == "version = \"" ver "\""); exit }
  END { exit !(ok) }
' "$CHECKOUT/Cargo.lock"; then
  log "temporary Cargo.lock does not carry nervature version $VERSION"
  exit 1
fi
if ! grep -Fq "version = \"$VERSION\"" "$CHECKOUT/Cargo.toml"; then
  log "temporary Cargo.toml does not carry version $VERSION"
  exit 1
fi

progress 4 6 "buildando binarios"
if ! (cd "$CHECKOUT" && "$CARGO_BIN" build --release --locked --target x86_64-unknown-linux-musl) >&2; then
  log "cargo build --release --locked --target x86_64-unknown-linux-musl failed"
  exit 1
fi
MUSL_TARGET_DIR="$CHECKOUT/target/x86_64-unknown-linux-musl/release"
for binname in nervature nrv nerv_mcp; do
  if [ ! -f "$MUSL_TARGET_DIR/$binname" ]; then
    log "missing built binary target/x86_64-unknown-linux-musl/release/$binname"
    exit 1
  fi
done
mkdir -p "$CHECKOUT/target/release" || {
  log "could not create target/release dir for static binaries"
  exit 1
}
cp "$MUSL_TARGET_DIR/nervature" "$MUSL_TARGET_DIR/nrv" "$MUSL_TARGET_DIR/nerv_mcp" "$CHECKOUT/target/release/" || {
  log "failed to copy static musl binaries to target/release"
  exit 1
}

progress 5 6 "gerando tarball e pacotes"
STAGE_DIR="$WORK_OUT/nerv-linux-x86_64"
mkdir -p "$STAGE_DIR" || {
  log "could not create tarball staging dir"
  exit 1
}
cp "$CHECKOUT/target/release/nervature" "$CHECKOUT/target/release/nrv" "$CHECKOUT/target/release/nerv_mcp" "$STAGE_DIR/" || {
  log "failed to stage binaries"
  exit 1
}
tar -czf "$WORK_OUT/nerv-linux-x86_64.tar.gz" -C "$STAGE_DIR" nervature nrv nerv_mcp || {
  log "failed to create nerv-linux-x86_64.tar.gz"
  exit 1
}
if ! (cd "$WORK_OUT" && "$SHA256SUM_BIN" nerv-linux-x86_64.tar.gz >SHA256SUMS-linux-x86_64.txt); then
  log "failed to create SHA256SUMS-linux-x86_64.txt"
  exit 1
fi

NFPM_OUT="$WORK_OUT/nfpm"
mkdir -p "$NFPM_OUT" || {
  log "could not create nfpm output dir"
  exit 1
}
for pkgfmt in deb rpm apk archlinux; do
  if ! (
    cd "$CHECKOUT" || exit 1
    pkg_sign_export_nfpm_env || exit 1
    VERSION="$VERSION" "$NFPM_BIN" package -f packaging/nfpm.yaml -p "$pkgfmt" -t "$NFPM_OUT"
  ) >&2; then
    log "nfpm package $pkgfmt failed"
    exit 1
  fi
done

find_one() { # find_one <glob> <label>
  local pattern="$1" label="$2"
  local matches=() f
  while IFS= read -r f; do
    matches+=("$f")
  done < <(find "$NFPM_OUT" -maxdepth 1 -type f -name "$pattern" | LC_ALL=C sort)
  if [ "${#matches[@]}" -ne 1 ]; then
    log "expected exactly one $label package, found ${#matches[@]}"
    return 1
  fi
  printf '%s\n' "${matches[0]}"
}

deb_file=$(find_one '*.deb' deb) || exit 1
rpm_file=$(find_one '*.rpm' rpm) || exit 1
apk_file=$(find_one '*.apk' apk) || exit 1
pacman_file=$(find_one '*.pkg.tar.zst' pacman) || exit 1
if ! apk_canonical_name=$(pkg_apk_canonical_name "$apk_file"); then
  log "apk package has missing/invalid .PKGINFO; cannot derive canonical repository name"
  exit 1
fi
apk_canonical_path="$NFPM_OUT/$apk_canonical_name"
if [ "$apk_canonical_path" != "$apk_file" ]; then
  rm -f -- "$apk_canonical_path"
  if ! mv -f -- "$apk_file" "$apk_canonical_path"; then
    log "failed to rename apk package to canonical name $apk_canonical_name"
    exit 1
  fi
fi
apk_file="$apk_canonical_path"
for f in "$deb_file" "$rpm_file" "$pacman_file"; do
  base=$(basename "$f")
  case "$base" in
    *"$VERSION"*) ;;
    *)
      log "generated package name lacks release version $VERSION: $base"
      exit 1
      ;;
  esac
done
apk_base_name=$(basename "$apk_file")
case "$apk_base_name" in
  "nervature-${VERSION//-/_}"*.apk) ;;
  *)
    log "generated apk canonical name lacks release version $VERSION: $apk_base_name"
    exit 1
    ;;
esac
deb_name=$(basename "$deb_file")
rpm_name=$(basename "$rpm_file")
apk_name="$apk_canonical_name"
pacman_name=$(basename "$pacman_file")
pacman_sig_name="${pacman_name}.sig"

if ! pkg_sign_verify_deb "$deb_file"; then
  log "deb package signature verification failed for $deb_name"
  exit 1
fi
if ! pkg_sign_pacman_package "$pacman_file"; then
  log "pacman package signing failed for $pacman_name"
  exit 1
fi
if ! pkg_sign_verify_detached "$pacman_file" "$pacman_file.sig"; then
  log "pacman package signature verification failed for $pacman_name"
  exit 1
fi

progress 6 6 "smoke local e publicacao do artefato"
pkg_smoke_install_one "$NFPM_OUT" deb "$deb_name" "$VERSION" "$PKG_SIGN_PUBLIC_DIR" || {
  log "local install smoke failed for deb"
  exit 1
}
pkg_smoke_install_one "$NFPM_OUT" rpm "$rpm_name" "$VERSION" "$PKG_SIGN_PUBLIC_DIR" || {
  log "local install smoke failed for rpm"
  exit 1
}
pkg_smoke_install_one "$NFPM_OUT" apk "$apk_name" "$VERSION" "$PKG_SIGN_PUBLIC_DIR" || {
  log "local install smoke failed for apk"
  exit 1
}
pkg_smoke_install_one "$NFPM_OUT" pacman "$pacman_name" "$VERSION" "$PKG_SIGN_PUBLIC_DIR" || {
  log "local install smoke failed for pacman"
  exit 1
}

deb_sha=$(pkg_sha256_file "$NFPM_OUT/$deb_name") || exit 1
rpm_sha=$(pkg_sha256_file "$NFPM_OUT/$rpm_name") || exit 1
apk_sha=$(pkg_sha256_file "$NFPM_OUT/$apk_name") || exit 1
pacman_sha=$(pkg_sha256_file "$NFPM_OUT/$pacman_name") || exit 1
pacman_sig_sha=$(pkg_sha256_file "$NFPM_OUT/$pacman_sig_name") || exit 1
tar_sha=$(pkg_sha256_file "$WORK_OUT/nerv-linux-x86_64.tar.gz") || exit 1
sums_sha=$(pkg_sha256_file "$WORK_OUT/SHA256SUMS-linux-x86_64.txt") || exit 1

artifact_json=$(jq -nc \
  --arg version "$VERSION" \
  --arg channel "$CHANNEL" \
  --arg commit "$commit" \
  --arg ref "$REF" \
  --arg pipeline "$PIPELINE" \
  --arg run_id "$RUN_ID" \
  --arg deb_name "$deb_name" --arg deb_sha "$deb_sha" \
  --arg rpm_name "$rpm_name" --arg rpm_sha "$rpm_sha" \
  --arg apk_name "$apk_name" --arg apk_sha "$apk_sha" \
  --arg pacman_name "$pacman_name" --arg pacman_sha "$pacman_sha" \
  --arg pacman_sig_name "$pacman_sig_name" --arg pacman_sig_sha "$pacman_sig_sha" \
  --arg tar_sha "$tar_sha" \
  --arg sums_sha "$sums_sha" \
  '{
    kind: "packages",
    status: "built",
    version: $version,
    channel: $channel,
    commit: $commit,
    ref: $ref,
    pipeline: $pipeline,
    run_id: $run_id,
    published: false,
    tags: [],
    local_image_id: "",
    remote_digest: "",
    artifacts: [
      {format: "deb", name: $deb_name, sha256: $deb_sha},
      {format: "rpm", name: $rpm_name, sha256: $rpm_sha},
      {format: "apk", name: $apk_name, sha256: $apk_sha},
      {format: "pacman", name: $pacman_name, sha256: $pacman_sha,
       signature: {name: $pacman_sig_name, sha256: $pacman_sig_sha}}
    ],
    tarball: {name: "nerv-linux-x86_64.tar.gz", sha256: $tar_sha},
    checksums: {name: "SHA256SUMS-linux-x86_64.txt", sha256: $sums_sha},
    smoke: {passed: true, mode: "local", formats: ["deb", "rpm", "apk", "pacman"]}
  }') || {
  log "failed to build output artifact JSON"
  exit 1
}

mkdir -p "$OUT_DIR" || {
  log "could not create PIPELINE_PACKAGE_DIR $OUT_DIR"
  exit 1
}
# Output dir belongs to this pipeline: clear only known prior outputs.
find "$OUT_DIR" -maxdepth 1 -type f \( \
  -name '*.deb' -o -name '*.rpm' -o -name '*.apk' -o -name '*.pkg.tar.zst' \
  -o -name '*.sig' \
  -o -name 'nerv-linux-x86_64.tar.gz' \
  -o -name 'SHA256SUMS-linux-x86_64.txt' \
  -o -name 'packages.json' -o -name 'packages.json.tmp' \
  \) -delete || {
  log "failed to clean old outputs in $OUT_DIR"
  exit 1
}
cp "$NFPM_OUT/$deb_name" "$NFPM_OUT/$rpm_name" "$NFPM_OUT/$apk_name" "$NFPM_OUT/$pacman_name" \
  "$NFPM_OUT/$pacman_sig_name" \
  "$WORK_OUT/nerv-linux-x86_64.tar.gz" "$WORK_OUT/SHA256SUMS-linux-x86_64.txt" "$OUT_DIR/" || {
  log "failed to copy outputs to $OUT_DIR"
  exit 1
}
printf '%s\n' "$artifact_json" >"$OUT_DIR/packages.json.tmp" || {
  log "failed to stage packages.json"
  exit 1
}
mv "$OUT_DIR/packages.json.tmp" "$OUT_DIR/packages.json" || {
  log "failed to finalize packages.json"
  exit 1
}
log "built packages version=$VERSION channel=$CHANNEL commit=$commit dir=$OUT_DIR"
printf '%s\n' "$artifact_json"
