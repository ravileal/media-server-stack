#!/bin/bash
# ============================================================
# pipeline-package-lib.sh — shared helpers for the nervature distro package
# pipeline commands (pipeline-package-build/publish/prune.sh).
#
# Sourced, never executed. Single owner of:
#   - release version/channel validation;
#   - canonical package paths for stable and prerelease trees;
#   - repository index generation (APT/RPM/APK/pacman);
#   - SHA256SUMS generation/verification;
#   - git auth injected only through host-scoped GIT_CONFIG_* env variables;
#   - local install smoke in clean containers (docker stand-in injectable).
#
# Tools (all overridable for tests / other hosts; defaults are the real CLIs):
#   PIPELINE_GIT                (default git)
#   PIPELINE_PACKAGE_DOCKER     (default docker)
#   PIPELINE_DPKG_SCANPACKAGES  (default dpkg-scanpackages)
#   PIPELINE_CREATEREPO         (default createrepo_c)
#   PIPELINE_APK                (default apk)
#   PIPELINE_REPO_ADD           (default repo-add)
#   PIPELINE_GZIP               (default gzip)
#   PIPELINE_CURL               (default curl)
#   PIPELINE_SHA256SUM          (default sha256sum)
# ============================================================

pkg_log() {
  echo "${PKG_LOG_NAME:-package}: $*" >&2
}

GIT_BIN="${PIPELINE_GIT:-git}"
DOCKER_BIN="${PIPELINE_PACKAGE_DOCKER:-docker}"
DPKG_SCANPACKAGES_BIN="${PIPELINE_DPKG_SCANPACKAGES:-dpkg-scanpackages}"
CREATEREPO_BIN="${PIPELINE_CREATEREPO:-createrepo_c}"
APK_BIN="${PIPELINE_APK:-apk}"
REPO_ADD_BIN="${PIPELINE_REPO_ADD:-repo-add}"
GZIP_BIN="${PIPELINE_GZIP:-gzip}"
CURL_BIN="${PIPELINE_CURL:-curl}"
SHA256SUM_BIN="${PIPELINE_SHA256SUM:-sha256sum}"

pkg_is_semver() { # pkg_is_semver <version>
  [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$ ]]
}

pkg_is_channel() { # pkg_is_channel <stable|prerelease>
  case "${1:-}" in
    stable|prerelease) return 0 ;;
    *) return 1 ;;
  esac
}

# Channel and version must agree: stable is X.Y.Z, prerelease carries a semver
# pre-release suffix. A mismatch is rejected, never silently coerced.
pkg_validate_version_channel() { # pkg_validate_version_channel <version> <channel>
  local version="${1:-}" channel="${2:-}"
  pkg_is_semver "$version" || return 1
  pkg_is_channel "$channel" || return 1
  case "$channel" in
    stable) [[ "$version" != *-* ]] || return 1 ;;
    prerelease) [[ "$version" == *-* ]] || return 1 ;;
  esac
  return 0
}

pkg_is_commit_sha() { # pkg_is_commit_sha <sha>
  [[ "${1:-}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]
}

pkg_sha256_file() { # pkg_sha256_file <file>
  "$SHA256SUM_BIN" "$1" | awk '{print $1}'
}

# Canonical object path for one format inside the published tree.
# Stable: standard layout used by the prior workflow. Prerelease: isolated
# versioned subtree per format, so stable indices/files stay byte-identical.
pkg_artifact_relpath() { # pkg_artifact_relpath <format> <version> <channel> <name>
  local format="$1" version="$2" channel="$3" name="$4"
  case "$channel" in
    stable)
      case "$format" in
        deb) printf 'apt/pool/main/%s\n' "$name" ;;
        rpm) printf 'rpm/packages/%s\n' "$name" ;;
        apk) printf 'apk/%s\n' "$name" ;;
        pacman) printf 'pacman/%s\n' "$name" ;;
        *) return 1 ;;
      esac
      ;;
    prerelease)
      case "$format" in
        deb) printf 'apt/prerelease/%s/pool/main/%s\n' "$version" "$name" ;;
        rpm) printf 'rpm/prerelease/%s/packages/%s\n' "$version" "$name" ;;
        apk) printf 'apk/prerelease/%s/%s\n' "$version" "$name" ;;
        pacman) printf 'pacman/prerelease/%s/%s\n' "$version" "$name" ;;
        *) return 1 ;;
      esac
      ;;
    *) return 1 ;;
  esac
}

pkg_apt_base() { # pkg_apt_base <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  if [ "$channel" = "stable" ]; then
    printf '%s/apt\n' "$tree"
  else
    printf '%s/apt/prerelease/%s\n' "$tree" "$version"
  fi
}

pkg_rpm_base() { # pkg_rpm_base <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  if [ "$channel" = "stable" ]; then
    printf '%s/rpm\n' "$tree"
  else
    printf '%s/rpm/prerelease/%s\n' "$tree" "$version"
  fi
}

pkg_apk_base() { # pkg_apk_base <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  if [ "$channel" = "stable" ]; then
    printf '%s/apk\n' "$tree"
  else
    printf '%s/apk/prerelease/%s\n' "$tree" "$version"
  fi
}

pkg_pacman_base() { # pkg_pacman_base <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  if [ "$channel" = "stable" ]; then
    printf '%s/pacman\n' "$tree"
  else
    printf '%s/pacman/prerelease/%s\n' "$tree" "$version"
  fi
}

# Emit the relative paths (inside <tree>) of the metadata indices required for
# one channel/version.
pkg_required_index_paths() { # pkg_required_index_paths <version> <channel>
  local version="$1" channel="$2"
  if [ "$channel" = "stable" ]; then
    cat <<'EOF'
apt/dists/stable/main/binary-amd64/Packages
apt/dists/stable/main/binary-amd64/Packages.gz
apt/dists/stable/main/binary-amd64/Release
apt/dists/stable/Release
rpm/repodata/repomd.xml
apk/APKINDEX.tar.gz
pacman/nervature.db.tar.gz
EOF
  else
    cat <<EOF
apt/prerelease/$version/dists/$version/main/binary-amd64/Packages
apt/prerelease/$version/dists/$version/main/binary-amd64/Packages.gz
apt/prerelease/$version/dists/$version/main/binary-amd64/Release
apt/prerelease/$version/dists/$version/Release
rpm/prerelease/$version/repodata/repomd.xml
apk/prerelease/$version/APKINDEX.tar.gz
pacman/prerelease/$version/nervature.db.tar.gz
EOF
  fi
}

pkg_primary_index_paths() { # pkg_primary_index_paths <version> <channel>
  local version="$1" channel="$2"
  if [ "$channel" = "stable" ]; then
    cat <<'EOF'
apt/dists/stable/Release
rpm/repodata/repomd.xml
apk/APKINDEX.tar.gz
pacman/nervature.db.tar.gz
EOF
  else
    cat <<EOF
apt/prerelease/$version/dists/$version/Release
rpm/prerelease/$version/repodata/repomd.xml
apk/prerelease/$version/APKINDEX.tar.gz
pacman/prerelease/$version/nervature.db.tar.gz
EOF
  fi
}

# Write the stable/prerelease APT repository (Packages + gz + per-arch and top
# level Release with MD5/SHA256 checksums), matching the old workflow layout.
pkg_gen_apt_repo() { # pkg_gen_apt_repo <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  local base dist pool_rel dists_rel
  base=$(pkg_apt_base "$tree" "$version" "$channel") || return 1
  if [ "$channel" = "stable" ]; then
    dist="stable"
  else
    dist="$version"
  fi
  pool_rel="pool/main"
  dists_rel="dists/$dist"
  local arch_rel="$dists_rel/main/binary-amd64"
  mkdir -p "$base/$pool_rel" "$base/$arch_rel" || return 1
  local shopt_was=0
  shopt -q nullglob && shopt_was=1
  shopt -s nullglob
  local packages=("$base/$pool_rel"/*.deb)
  [ "$shopt_was" -eq 1 ] || shopt -u nullglob
  if [ "${#packages[@]}" -eq 0 ]; then
    # Nothing left in this repo: drop its metadata instead of publishing an
    # empty/broken index (prune may remove every stable package).
    rm -rf "$base/dists"
    return 0
  fi
  if ! (cd "$base" && "$DPKG_SCANPACKAGES_BIN" --multiversion "$pool_rel" /dev/null >"$arch_rel/Packages"); then
    pkg_log "dpkg-scanpackages failed for $base/$pool_rel"
    return 1
  fi
  if ! "$GZIP_BIN" -n -k -f "$base/$arch_rel/Packages"; then
    pkg_log "gzip failed for $base/$arch_rel/Packages"
    return 1
  fi
  cat >"$base/$arch_rel/Release" <<EOF
Archive: $dist
Component: main
Origin: nervature
Label: nervature
Architecture: amd64
EOF
  local pkg_file="$base/$arch_rel/Packages"
  local pkg_gz="$base/$arch_rel/Packages.gz"
  local md5_pkg md5_gz sha_pkg sha_gz size_pkg size_gz
  md5_pkg=$(md5sum "$pkg_file" | awk '{print $1}') || return 1
  md5_gz=$(md5sum "$pkg_gz" | awk '{print $1}') || return 1
  sha_pkg=$("$SHA256SUM_BIN" "$pkg_file" | awk '{print $1}') || return 1
  sha_gz=$("$SHA256SUM_BIN" "$pkg_gz" | awk '{print $1}') || return 1
  size_pkg=$(stat -c%s "$pkg_file") || return 1
  size_gz=$(stat -c%s "$pkg_gz") || return 1
  {
    echo "Origin: nervature"
    echo "Label: nervature"
    echo "Suite: $dist"
    echo "Codename: $dist"
    echo "Architectures: amd64"
    echo "Components: main"
    echo "Date: $(LC_ALL=C date -Ru)"
    echo "Description: nervature package repository"
    echo "MD5Sum:"
    printf ' %s %8d %s\n' "$md5_pkg" "$size_pkg" "main/binary-amd64/Packages"
    printf ' %s %8d %s\n' "$md5_gz" "$size_gz" "main/binary-amd64/Packages.gz"
    echo "SHA256:"
    printf ' %s %8d %s\n' "$sha_pkg" "$size_pkg" "main/binary-amd64/Packages"
    printf ' %s %8d %s\n' "$sha_gz" "$size_gz" "main/binary-amd64/Packages.gz"
  } >"$base/$dists_rel/Release"
}

pkg_gen_rpm_repo() { # pkg_gen_rpm_repo <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  local base
  base=$(pkg_rpm_base "$tree" "$version" "$channel") || return 1
  mkdir -p "$base/packages" || return 1
  rm -rf "$base/repodata"
  local shopt_was=0
  shopt -q nullglob && shopt_was=1
  shopt -s nullglob
  local packages=("$base/packages"/*.rpm)
  [ "$shopt_was" -eq 1 ] || shopt -u nullglob
  [ "${#packages[@]}" -gt 0 ] || return 0
  if ! "$CREATEREPO_BIN" "$base" >/dev/null 2>&1; then
    pkg_log "createrepo_c failed for $base"
    return 1
  fi
  [ -f "$base/repodata/repomd.xml" ] || {
    pkg_log "createrepo_c did not create $base/repodata/repomd.xml"
    return 1
  }
}

pkg_gen_apk_repo() { # pkg_gen_apk_repo <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  local base
  base=$(pkg_apk_base "$tree" "$version" "$channel") || return 1
  mkdir -p "$base" || return 1
  rm -f "$base/APKINDEX.tar.gz"
  local shopt_was=0
  shopt -q nullglob && shopt_was=1
  shopt -s nullglob
  local packages=("$base"/*.apk)
  [ "$shopt_was" -eq 1 ] || shopt -u nullglob
  [ "${#packages[@]}" -gt 0 ] || return 0
  if ! "$APK_BIN" index --allow-untrusted -o "$base/APKINDEX.tar.gz" "${packages[@]}" >/dev/null 2>&1; then
    pkg_log "apk index failed for $base"
    return 1
  fi
  [ -f "$base/APKINDEX.tar.gz" ] || {
    pkg_log "apk index did not create $base/APKINDEX.tar.gz"
    return 1
  }
}

pkg_gen_pacman_repo() { # pkg_gen_pacman_repo <tree> <version> <channel>
  local tree="$1" version="$2" channel="$3"
  local base
  base=$(pkg_pacman_base "$tree" "$version" "$channel") || return 1
  mkdir -p "$base" || return 1
  rm -f "$base"/nervature.db* "$base"/nervature.files*
  local shopt_was=0
  shopt -q nullglob && shopt_was=1
  shopt -s nullglob
  local packages=("$base"/*.pkg.tar.zst)
  [ "$shopt_was" -eq 1 ] || shopt -u nullglob
  [ "${#packages[@]}" -gt 0 ] || return 0
  if ! (cd "$base" && "$REPO_ADD_BIN" nervature.db.tar.gz ./*.pkg.tar.zst >/dev/null 2>&1); then
    pkg_log "repo-add failed for $base"
    return 1
  fi
  [ -f "$base/nervature.db.tar.gz" ] || {
    pkg_log "repo-add did not create $base/nervature.db.tar.gz"
    return 1
  }
}

pkg_write_index_html() { # pkg_write_index_html <tree>
  local tree="$1"
  cat >"$tree/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>nervature packages</title>
  <style>
    body { font-family: system-ui, sans-serif; max-width: 860px; margin: 2rem auto; padding: 0 1rem; line-height: 1.5; }
    pre { background: #f5f5f5; padding: 1rem; overflow-x: auto; }
    code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  </style>
</head>
<body>
  <h1>nervature package repository</h1>
  <p>Prebuilt <code>.deb</code>, <code>.rpm</code>, <code>.apk</code> and <code>.pkg.tar.zst</code> packages published by the nervature release pipeline.</p>
  <p><strong>Note:</strong> packages are currently unsigned. Use the trusted options below until signing is added.</p>

  <h2>APT (Debian/Ubuntu)</h2>
  <pre><code>echo "deb [trusted=yes] https://ravileal.github.io/nervature/apt stable main" | sudo tee /etc/apt/sources.list.d/nervature.list
sudo apt-get update && sudo apt-get install nervature</code></pre>

  <h2>RPM (Fedora/RHEL/openSUSE)</h2>
  <pre><code>sudo tee /etc/yum.repos.d/nervature.repo &lt;&lt;'REPO'
[nervature]
name=nervature
baseurl=https://ravileal.github.io/nervature/rpm
enabled=1
gpgcheck=0
repo_gpgcheck=0
REPO

sudo dnf install nervature</code></pre>

  <h2>APK (Alpine)</h2>
  <pre><code>echo "https://ravileal.github.io/nervature/apk" | sudo tee -a /etc/apk/repositories
sudo apk update --allow-untrusted
sudo apk add --allow-untrusted nervature</code></pre>
  <p><strong>Note:</strong> APK repo/index is currently unsigned.</p>

  <h2>pacman (Arch Linux)</h2>
  <pre><code>sudo tee -a /etc/pacman.conf &lt;&lt;'EOF'
[nervature]
SigLevel = Never
Server = https://ravileal.github.io/nervature/pacman
EOF

sudo pacman -Sy nervature</code></pre>
  <p><strong>Note:</strong> pacman repo is currently unsigned (<code>SigLevel = Never</code>).</p>

  <h2>Run as a user service (systemd)</h2>
  <p>The distro packages ship a systemd <em>user</em> unit (<code>/usr/lib/systemd/user/nervature.service</code>, port 8097, database under <code>~/.local/state/nervature/</code>). Enable it once, then drive the hub with plain <code>nrv</code>:</p>
  <pre><code>systemctl --user enable --now nervature
nrv pipeline run ...</code></pre>
  <p>Source and releases: <a href="https://github.com/ravileal/nervature">github.com/ravileal/nervature</a></p>
</body>
</html>
HTML
}

# Files covered by SHA256SUMS: every package artifact plus every generated
# index file (and index.html when present). Sorted, relative to <tree>.
pkg_manifest_files() { # pkg_manifest_files <tree>
  local tree="$1"
  (
    cd "$tree" || exit 1
    {
      find apt rpm apk pacman -type f \( -name '*.deb' -o -name '*.rpm' -o -name '*.apk' -o -name '*.pkg.tar.zst' \) 2>/dev/null || true
      find apt -type f -path 'apt/dists/*' 2>/dev/null || true
      find apt -type f -path 'apt/prerelease/*/dists/*' 2>/dev/null || true
      find rpm -type f -path 'rpm/repodata/*' 2>/dev/null || true
      find rpm -type f -path 'rpm/prerelease/*/repodata/*' 2>/dev/null || true
      find apk -type f -name 'APKINDEX.tar.gz' 2>/dev/null || true
      find pacman -type f \( -name '*.db.tar.gz' -o -name '*.files.tar.gz' \) 2>/dev/null || true
      [ -f index.html ] && printf 'index.html\n'
    } | LC_ALL=C sort -u
  )
}

pkg_write_sha256sums() { # pkg_write_sha256sums <tree>
  local tree="$1"
  local files
  files=$(pkg_manifest_files "$tree") || return 1
  if [ -z "$files" ]; then
    pkg_log "no files to checksum in $tree"
    return 1
  fi
  local tmp="$tree/.SHA256SUMS.tmp"
  : >"$tmp" || return 1
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -f "$tree/$rel" ] || {
      pkg_log "checksum input missing: $rel"
      rm -f "$tmp"
      return 1
    }
    (cd "$tree" && "$SHA256SUM_BIN" "$rel") >>"$tmp" || {
      rm -f "$tmp"
      return 1
    }
  done <<<"$files"
  mv "$tmp" "$tree/SHA256SUMS" || return 1
  [ -s "$tree/SHA256SUMS" ]
}

pkg_verify_sha256sums() { # pkg_verify_sha256sums <tree>
  local tree="$1"
  if [ ! -s "$tree/SHA256SUMS" ]; then
    pkg_log "missing or empty SHA256SUMS in $tree"
    return 1
  fi
  if ! (cd "$tree" && "$SHA256SUM_BIN" -c SHA256SUMS >/dev/null 2>&1); then
    pkg_log "SHA256SUMS verification failed in $tree"
    return 1
  fi
  return 0
}

pkg_manifest_lists() { # pkg_manifest_lists <tree> <relpath>
  local tree="$1" rel="$2"
  awk -v rel="$rel" '
    length($1) == 64 && $1 ~ /^[0-9a-f]+$/ && $2 == rel { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$tree/SHA256SUMS"
}

pkg_validate_tree() { # pkg_validate_tree <tree> <version> <channel> <artifact relpath...>
  local tree="$1" version="$2" channel="$3"
  shift 3
  if [ ! -s "$tree/SHA256SUMS" ]; then
    pkg_log "missing or empty SHA256SUMS in $tree"
    return 1
  fi
  if [ ! -f "$tree/index.html" ]; then
    pkg_log "missing index.html in tree"
    return 1
  fi
  local rel
  for rel in "$@"; do
    if [ ! -f "$tree/$rel" ]; then
      pkg_log "missing artifact in tree: $rel"
      return 1
    fi
    if ! pkg_manifest_lists "$tree" "$rel"; then
      pkg_log "artifact missing from SHA256SUMS: $rel"
      return 1
    fi
  done
  local idx
  while IFS= read -r idx; do
    [ -n "$idx" ] || continue
    if [ ! -f "$tree/$idx" ]; then
      pkg_log "missing index in tree: $idx"
      return 1
    fi
    if ! pkg_manifest_lists "$tree" "$idx"; then
      pkg_log "index missing from SHA256SUMS: $idx"
      return 1
    fi
  done <<<"$(pkg_required_index_paths "$version" "$channel")"
  pkg_verify_sha256sums "$tree" || return 1
  return 0
}

# Inject the GitHub token only through host-scoped git config env variables
# (never argv, URL, stdout or stderr). Non-HTTP URLs need no HTTP credential.
pkg_setup_git_auth() { # pkg_setup_git_auth <url> [token]
  local url="$1" token="${2:-${GITHUB_TOKEN:-}}"
  export GIT_TERMINAL_PROMPT=0
  [ -n "$token" ] || return 0
  local scheme="" authority=""
  case "$url" in
    *://*)
      scheme="${url%%://*}"
      authority="${url#*://}"
      authority="${authority%%/*}"
      authority="${authority##*@}"
      ;;
  esac
  if [ -z "$scheme" ] || [ -z "$authority" ]; then
    return 0
  fi
  local basic
  basic=$(printf 'x-access-token:%s' "$token" | base64 | tr -d '\n') || return 1
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0="http.$scheme://$authority/.extraheader"
  export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $basic"
  return 0
}

# Install one package in a clean container and verify the installed binaries.
# The artifact directory is mounted read-only at /pkg; stdout/stderr of the
# container is sent to stderr so the stage stdout stays reserved for JSON.
pkg_smoke_install_one() { # pkg_smoke_install_one <dir> <format> <filename> <version> [keys_dir]
  local dir="$1" format="$2" file="$3" version="$4" keys_dir="${5:-}"
  local image script
  if [ -n "$keys_dir" ]; then
    if [ ! -d "$keys_dir" ]; then
      pkg_log "smoke keys_dir not found: $keys_dir"
      return 1
    fi
    if ! compgen -G "$keys_dir/nervature-*.asc" >/dev/null || \
       ! compgen -G "$keys_dir/nervature-apk-*.rsa.pub" >/dev/null; then
      pkg_log "smoke keys_dir lacks nervature GPG/APK public keys"
      return 1
    fi
  fi
  case "$format" in
    deb)
      image="${PIPELINE_PACKAGE_SMOKE_DEB_IMAGE:-debian:trixie-slim}"
      if [ -n "$keys_dir" ]; then
        script='set -eu; export DEBIAN_FRONTEND=noninteractive; apt-get update >/dev/null; apt-get install -y --no-install-recommends "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      else
        script='set -eu; export DEBIAN_FRONTEND=noninteractive; apt-get update >/dev/null; apt-get install -y --no-install-recommends "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      fi
      ;;
    rpm)
      image="${PIPELINE_PACKAGE_SMOKE_RPM_IMAGE:-fedora:41}"
      if [ -n "$keys_dir" ]; then
        script='set -eu; for k in /keys/nervature-*.asc; do rpm --import "$k"; done; out=$(rpm --checksig "/pkg/$1" 2>&1); printf "%s\n" "$out" | grep -Fq "digests signatures OK"; if printf "%s\n" "$out" | grep -Fq "NOT OK"; then exit 1; fi; dnf install -y "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      else
        script='set -eu; dnf install -y "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      fi
      ;;
    apk)
      image="${PIPELINE_PACKAGE_SMOKE_APK_IMAGE:-alpine:3.20}"
      if [ -n "$keys_dir" ]; then
        script='set -eu; if ! apk verify --keys-dir /keys "/pkg/$1" >/tmp/apk-verify.out 2>&1; then cat /tmp/apk-verify.out >&2; exit 1; fi; if grep -Fq UNTRUSTED /tmp/apk-verify.out; then cat /tmp/apk-verify.out >&2; exit 1; fi; mkdir -p /etc/apk/keys; cp /keys/nervature-apk-*.rsa.pub /etc/apk/keys/; apk add --no-cache "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      else
        script='set -eu; apk add --no-cache --allow-untrusted "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      fi
      ;;
    pacman)
      image="${PIPELINE_PACKAGE_SMOKE_PACMAN_IMAGE:-archlinux}"
      if [ -n "$keys_dir" ]; then
        script='set -eu; export GNUPGHOME=/tmp/gnupg; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"; for k in /keys/nervature-*.asc; do gpg --batch --quiet --import "$k"; done; gpg --batch --verify "/pkg/$1.sig" "/pkg/$1"; pacman -Sy --noconfirm >/dev/null; pacman -U --noconfirm "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      else
        script='set -eu; pacman -Sy --noconfirm >/dev/null; pacman -U --noconfirm "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      fi
      ;;
    *)
      pkg_log "unsupported smoke format: $format"
      return 1
      ;;
  esac
  local -a mounts=(-v "$dir:/pkg:ro")
  if [ -n "$keys_dir" ]; then
    mounts+=(-v "$keys_dir:/keys:ro")
  fi
  if ! "$DOCKER_BIN" run --rm "${mounts[@]}" "$image" sh -c "$script" sh "$file" "$version" >&2; then
    pkg_log "smoke failed for format $format ($file)"
    return 1
  fi
  return 0
}
