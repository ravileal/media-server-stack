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
#   PIPELINE_PYTHON3            (default python3; APK .PKGINFO parsing)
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
PYTHON3_BIN="${PIPELINE_PYTHON3:-python3}"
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

# Derive the commit-pinned raw URL base from PIPELINE_PACKAGE_URL_BASE
# (raw.githubusercontent.com/<owner>/<repo>/<branch> -> .../<commit>) so
# post-push smokes bypass mutable branch/CDN caches.
pkg_raw_base_at_commit() { # pkg_raw_base_at_commit <url_base> <commit>
  local url_base="${1:-}" commit="${2:-}"
  if ! pkg_is_commit_sha "$commit"; then
    pkg_log "pkg_raw_base_at_commit: invalid commit '$commit'"
    return 1
  fi
  case "$url_base" in
    http://raw.githubusercontent.com/*|https://raw.githubusercontent.com/*) ;;
    *)
      pkg_log "pkg_raw_base_at_commit: invalid URL base (want raw.githubusercontent.com/<owner>/<repo>/<branch>): '$url_base'"
      return 1
      ;;
  esac
  case "$url_base" in
    *[[:space:]]*|*\?*|*\#*)
      pkg_log "pkg_raw_base_at_commit: invalid URL base characters"
      return 1
      ;;
  esac
  while [ "${url_base%/}" != "$url_base" ]; do
    url_base="${url_base%/}"
  done
  local scheme="${url_base%%://*}"
  local rest="${url_base#*://raw.githubusercontent.com/}"
  local owner="${rest%%/*}"
  rest="${rest#*/}"
  local repo="${rest%%/*}"
  local branch="${rest#*/}"
  if [[ ! "$owner" =~ ^[A-Za-z0-9._-]+$ ]] || \
     [[ ! "$repo" =~ ^[A-Za-z0-9._-]+$ ]] || \
     [ -z "$branch" ] || [[ "$branch" == /* ]]; then
    pkg_log "pkg_raw_base_at_commit: invalid URL base path (want <owner>/<repo>/<branch>): '$1'"
    return 1
  fi
  printf '%s://raw.githubusercontent.com/%s/%s/%s\n' "$scheme" "$owner" "$repo" "$commit"
}

pkg_sha256_file() { # pkg_sha256_file <file>
  "$SHA256SUM_BIN" "$1" | awk '{print $1}'
}

# Canonical Alpine repository package filename: <pkgname>-<pkgver>.apk derived
# from the APK's .PKGINFO member (nfpm emits name_pkgver_arch.apk, but apk
# clients fetch name-pkgver.apk from a repository). Fails closed (no stdout)
# when the gzip/tar stream has no valid .PKGINFO with pkgname/pkgver.
pkg_apk_canonical_name() { # pkg_apk_canonical_name <apk_file>
  local apk="${1:-}"
  if [ -z "$apk" ] || [ ! -f "$apk" ]; then
    pkg_log "pkg_apk_canonical_name: missing apk file"
    return 1
  fi
  local canonical=""
  if ! canonical=$("$PYTHON3_BIN" - "$apk" 2>/dev/null <<'PY'
import io, re, sys, tarfile, zlib
path = sys.argv[1]
try:
    data = open(path, "rb").read()
except Exception:
    sys.exit(1)
pos = 0
pkginfo = None
while pos < len(data):
    dec = zlib.decompressobj(31)
    try:
        chunk = dec.decompress(data[pos:]) + dec.flush()
    except Exception:
        sys.exit(1)
    consumed = len(data[pos:]) - len(dec.unused_data)
    if consumed <= 0:
        sys.exit(1)
    pos += consumed
    try:
        tf = tarfile.open(fileobj=io.BytesIO(chunk), mode="r:")
    except Exception:
        continue
    try:
        for member in tf.getmembers():
            if member.isfile() and member.name in (".PKGINFO", "./.PKGINFO"):
                fh = tf.extractfile(member)
                if fh is not None:
                    pkginfo = fh.read().decode("utf-8")
                    break
    except Exception:
        sys.exit(1)
    if pkginfo is not None:
        break
if pkginfo is None:
    sys.exit(1)
fields = {}
for line in pkginfo.splitlines():
    line = line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    key, value = line.split("=", 1)
    fields[key.strip()] = value.strip()
pkgname = fields.get("pkgname", "")
pkgver = fields.get("pkgver", "")
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", pkgname):
    sys.exit(1)
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+:-]*", pkgver):
    sys.exit(1)
sys.stdout.write("%s-%s.apk\n" % (pkgname, pkgver))
PY
  ); then
    pkg_log "pkg_apk_canonical_name: missing or invalid .PKGINFO in $(basename -- "$apk")"
    return 1
  fi
  if [ -z "$canonical" ]; then
    pkg_log "pkg_apk_canonical_name: could not derive canonical name for $(basename -- "$apk")"
    return 1
  fi
  printf '%s\n' "$canonical"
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
        apk) printf 'apk/x86_64/%s\n' "$name" ;;
        pacman) printf 'pacman/%s\n' "$name" ;;
        *) return 1 ;;
      esac
      ;;
    prerelease)
      case "$format" in
        deb) printf 'apt/prerelease/%s/pool/main/%s\n' "$version" "$name" ;;
        rpm) printf 'rpm/prerelease/%s/packages/%s\n' "$version" "$name" ;;
        apk) printf 'apk/prerelease/%s/x86_64/%s\n' "$version" "$name" ;;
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
    printf '%s/apk/x86_64\n' "$tree"
  else
    printf '%s/apk/prerelease/%s/x86_64\n' "$tree" "$version"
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
apt/dists/stable/main/binary-amd64/InRelease
apt/dists/stable/main/binary-amd64/Release.gpg
apt/dists/stable/Release
apt/dists/stable/InRelease
apt/dists/stable/Release.gpg
rpm/repodata/repomd.xml
rpm/repodata/repomd.xml.asc
apk/x86_64/APKINDEX.tar.gz
pacman/nervature.db
pacman/nervature.db.sig
pacman/nervature.db.tar.gz
pacman/nervature.db.tar.gz.sig
pacman/nervature.files
pacman/nervature.files.sig
pacman/nervature.files.tar.gz
pacman/nervature.files.tar.gz.sig
EOF
  else
    cat <<EOF
apt/prerelease/$version/dists/$version/main/binary-amd64/Packages
apt/prerelease/$version/dists/$version/main/binary-amd64/Packages.gz
apt/prerelease/$version/dists/$version/main/binary-amd64/Release
apt/prerelease/$version/dists/$version/main/binary-amd64/InRelease
apt/prerelease/$version/dists/$version/main/binary-amd64/Release.gpg
apt/prerelease/$version/dists/$version/Release
apt/prerelease/$version/dists/$version/InRelease
apt/prerelease/$version/dists/$version/Release.gpg
rpm/prerelease/$version/repodata/repomd.xml
rpm/prerelease/$version/repodata/repomd.xml.asc
apk/prerelease/$version/x86_64/APKINDEX.tar.gz
pacman/prerelease/$version/nervature.db
pacman/prerelease/$version/nervature.db.sig
pacman/prerelease/$version/nervature.db.tar.gz
pacman/prerelease/$version/nervature.db.tar.gz.sig
pacman/prerelease/$version/nervature.files
pacman/prerelease/$version/nervature.files.sig
pacman/prerelease/$version/nervature.files.tar.gz
pacman/prerelease/$version/nervature.files.tar.gz.sig
EOF
  fi
}

pkg_primary_index_paths() { # pkg_primary_index_paths <version> <channel>
  local version="$1" channel="$2"
  if [ "$channel" = "stable" ]; then
    cat <<'EOF'
apt/dists/stable/Release
rpm/repodata/repomd.xml
apk/x86_64/APKINDEX.tar.gz
pacman/nervature.db.tar.gz
EOF
  else
    cat <<EOF
apt/prerelease/$version/dists/$version/Release
rpm/prerelease/$version/repodata/repomd.xml
apk/prerelease/$version/x86_64/APKINDEX.tar.gz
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
  local -a apk_args=(index)
  if [ -n "${PKG_SIGN_PUBLIC_DIR:-}" ]; then
    apk_args+=(--keys-dir "$PKG_SIGN_PUBLIC_DIR")
  fi
  apk_args+=(-o "$base/APKINDEX.tar.gz")
  if ! "$APK_BIN" "${apk_args[@]}" "${packages[@]}" >/dev/null 2>&1; then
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
  local link_name target tmp
  for link_name in nervature.db nervature.files; do
    target="$base/$link_name.tar.gz"
    tmp="$base/.$link_name.pkg-copy.$$"
    if [ ! -f "$target" ]; then
      rm -f -- "$tmp"
      pkg_log "repo-add did not create $target"
      return 1
    fi
    rm -f -- "$tmp"
    if ! cp -- "$target" "$tmp"; then
      rm -f -- "$tmp"
      pkg_log "could not copy $target to regular $base/$link_name"
      return 1
    fi
    if ! mv -f -- "$tmp" "$base/$link_name"; then
      rm -f -- "$tmp"
      pkg_log "could not install regular $base/$link_name"
      return 1
    fi
  done
}

pkg_write_index_html() { # pkg_write_index_html <tree> <gpg_pub_rel> <gpg_fpr> <apk_pub_rel>
  local tree="$1" gpg_pub_rel="${2:-}" gpg_fpr="${3:-}" apk_pub_rel="${4:-}"
  if [ -z "$gpg_pub_rel" ] || [ -z "$gpg_fpr" ] || [ -z "$apk_pub_rel" ]; then
    pkg_log "pkg_write_index_html requires gpg_pub_rel, gpg_fpr and apk_pub_rel"
    return 1
  fi
  local apk_key_name="${apk_pub_rel##*/}"
  local base_url="https://ravileal.github.io/nervature"
  cat >"$tree/index.html" <<EOF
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
  <p>Prebuilt <code>.deb</code>, <code>.rpm</code>, <code>.apk</code> and <code>.pkg.tar.zst</code> packages published by the nervature release pipeline. Every repository index and package is signed; clients verify the published public keys below.</p>
  <p>GPG key fingerprint: <code>${gpg_fpr}</code> (<a href="${base_url}/${gpg_pub_rel}">${gpg_pub_rel}</a>)<br>
     APK RSA key: <code>${apk_key_name}</code> (<a href="${base_url}/${apk_pub_rel}">${apk_pub_rel}</a>)</p>

  <h2>APT (Debian/Ubuntu)</h2>
  <pre><code>sudo install -d /etc/apt/keyrings
sudo curl -fsSL ${base_url}/${gpg_pub_rel} -o /etc/apt/keyrings/nervature.asc
echo "deb [signed-by=/etc/apt/keyrings/nervature.asc] ${base_url}/apt stable main" | sudo tee /etc/apt/sources.list.d/nervature.list
sudo apt-get update &amp;&amp; sudo apt-get install nervature</code></pre>

  <h2>RPM (Fedora/RHEL/openSUSE)</h2>
  <pre><code>sudo tee /etc/yum.repos.d/nervature.repo &lt;&lt;'REPO'
[nervature]
name=nervature
baseurl=${base_url}/rpm
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=${base_url}/${gpg_pub_rel}
REPO

sudo dnf install nervature</code></pre>

  <h2>APK (Alpine)</h2>
  <pre><code>sudo mkdir -p /etc/apk/keys
sudo curl -fsSL ${base_url}/${apk_pub_rel} -o /etc/apk/keys/${apk_key_name}
echo "${base_url}/apk" | sudo tee -a /etc/apk/repositories
sudo apk update &amp;&amp; sudo apk add nervature</code></pre>

  <h2>pacman (Arch Linux)</h2>
  <pre><code>curl -fsSL ${base_url}/${gpg_pub_rel} -o /tmp/nervature-release-signing.asc
sudo pacman-key --add /tmp/nervature-release-signing.asc
sudo pacman-key --lsign-key ${gpg_fpr}
sudo tee -a /etc/pacman.conf &lt;&lt;'PACMAN_EOF'
[nervature]
SigLevel = Required DatabaseOptional
Server = ${base_url}/pacman
PACMAN_EOF

sudo pacman -Sy nervature</code></pre>

  <h2>Run as a user service (systemd)</h2>
  <p>The distro packages ship a systemd <em>user</em> unit (<code>/usr/lib/systemd/user/nervature.service</code>, port 8097, database under <code>~/.local/state/nervature/</code>). Enable it once, then drive the hub with plain <code>nrv</code>:</p>
  <pre><code>systemctl --user enable --now nervature
nrv pipeline run ...</code></pre>
  <p>Source and releases: <a href="https://github.com/ravileal/nervature">github.com/ravileal/nervature</a></p>
</body>
</html>
EOF
}

# Files covered by SHA256SUMS: every package artifact plus every generated
# index file (and index.html when present). Sorted, relative to <tree>.
pkg_manifest_files() { # pkg_manifest_files <tree>
  local tree="$1"
  (
    cd "$tree" || exit 1
    {
      local dir
      for dir in apt rpm apk pacman keys; do
        if [ -d "$dir" ]; then
          find "$dir" -type f 2>/dev/null || true
        fi
      done
      if [ -f index.html ]; then
        printf 'index.html\n'
      fi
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
  if [ -z "$(find "$tree/keys" -maxdepth 1 -type f -name 'nervature-*.asc' -print -quit 2>/dev/null)" ] || \
     [ -z "$(find "$tree/keys" -maxdepth 1 -type f -name 'nervature-apk-*.rsa.pub' -print -quit 2>/dev/null)" ]; then
    pkg_log "missing public signing keys in tree"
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
  local mf
  while IFS= read -r mf; do
    [ -n "$mf" ] || continue
    if ! pkg_manifest_lists "$tree" "$mf"; then
      pkg_log "published file missing from SHA256SUMS: $mf"
      return 1
    fi
  done <<<"$(pkg_manifest_files "$tree")"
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
# The package and public keys are staged in a temp dir inside the executor,
# packed as a tar (pkg/ + keys/) and streamed on docker's stdin, where the
# container extracts it to /pkg and /keys. No host-visible bind path is needed
# because the executor and daemon may live in different containers. Container
# stdout/stderr goes to stderr so the stage stdout stays reserved for JSON.
pkg_smoke_install_one() { # pkg_smoke_install_one <dir> <format> <filename> <version> <keys_dir>
  local dir="${1:-}" format="${2:-}" file="${3:-}" version="${4:-}" keys_dir="${5:-}"
  local image script
  if [ -z "$keys_dir" ]; then
    pkg_log "smoke requires keys_dir (5th argument)"
    return 1
  fi
  if [ ! -d "$keys_dir" ]; then
    pkg_log "smoke keys_dir not found: $keys_dir"
    return 1
  fi
  if ! compgen -G "$keys_dir/nervature-*.asc" >/dev/null || \
     ! compgen -G "$keys_dir/nervature-apk-*.rsa.pub" >/dev/null; then
    pkg_log "smoke keys_dir lacks nervature GPG/APK public keys"
    return 1
  fi
  local gpg_name=""
  if [ "$format" = "pacman" ]; then
    local candidate
    if [ -n "${PKG_SIGN_GPG_PUBLIC_REL:-}" ]; then
      candidate="${PKG_SIGN_GPG_PUBLIC_REL##*/}"
      if [ -z "$candidate" ] || [ ! -f "$keys_dir/$candidate" ]; then
        pkg_log "smoke active GPG public key missing in keys_dir"
        return 1
      fi
      gpg_name="$candidate"
    else
      local gpg_key
      gpg_key=$(compgen -G "$keys_dir/nervature-*.asc" | LC_ALL=C sort | sed -n '1p') || true
      if [ -z "$gpg_key" ]; then
        pkg_log "smoke keys_dir lacks nervature GPG public key"
        return 1
      fi
      gpg_name=$(basename -- "$gpg_key")
    fi
  fi
  case "$format" in
    deb)
      image="${PIPELINE_PACKAGE_SMOKE_DEB_IMAGE:-debian:trixie-slim}"
      script='set -eu; export DEBIAN_FRONTEND=noninteractive; apt-get update >/dev/null; apt-get install -y --no-install-recommends "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      ;;
    rpm)
      image="${PIPELINE_PACKAGE_SMOKE_RPM_IMAGE:-fedora:41}"
      script='set -eu; for k in /keys/nervature-*.asc; do rpm --import "$k"; done; out=$(rpm --checksig "/pkg/$1" 2>&1); printf "%s\n" "$out" | grep -Fq "digests signatures OK"; if printf "%s\n" "$out" | grep -Fq "NOT OK"; then exit 1; fi; dnf install -y "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      ;;
    apk)
      image="${PIPELINE_PACKAGE_SMOKE_APK_IMAGE:-alpine:3.20}"
      script='set -eu; if ! apk verify --keys-dir /keys "/pkg/$1" >/tmp/apk-verify.out 2>&1; then cat /tmp/apk-verify.out >&2; exit 1; fi; if grep -Fq UNTRUSTED /tmp/apk-verify.out; then cat /tmp/apk-verify.out >&2; exit 1; fi; mkdir -p /etc/apk/keys; cp /keys/nervature-apk-*.rsa.pub /etc/apk/keys/; apk add --no-cache "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      ;;
    pacman)
      image="${PIPELINE_PACKAGE_SMOKE_PACMAN_IMAGE:-archlinux}"
      script='set -eu; verify_home=/tmp/gnupg-verify; mkdir -p "$verify_home"; chmod 700 "$verify_home"; gpg --homedir "$verify_home" --batch --quiet --import "/keys/$3"; gpg --homedir "$verify_home" --batch --verify "/pkg/$1.sig" "/pkg/$1"; pacman-key --init >/dev/null 2>&1 || true; pacman-key --add "/keys/$3" >/dev/null 2>&1; fpr=$(gpg --homedir "$verify_home" --batch --show-keys --with-colons "/keys/$3" | awk -F: '\''$1=="fpr"{print $10; exit}'\''); test -n "$fpr"; pacman-key --lsign-key "$fpr" >/dev/null 2>&1; pacman -Sy --noconfirm >/dev/null; pacman -U --noconfirm "/pkg/$1" >/dev/null; nrv --version | grep -F "$2" >/dev/null; nervature --help >/dev/null 2>&1'
      ;;
    *)
      pkg_log "unsupported smoke format: $format"
      return 1
      ;;
  esac
  local tmp_root stage run_script
  tmp_root="${PIPELINE_PACKAGE_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"
  stage=$(mktemp -d "$tmp_root/pipeline-package-smoke.XXXXXX") || {
    pkg_log "smoke could not create staging dir for format $format"
    return 1
  }
  if ! mkdir -p "$stage/pkg" "$stage/keys" || \
     [ ! -f "$dir/$file" ] || ! cp "$dir/$file" "$stage/pkg/$file" || \
     ! cp -a "$keys_dir"/. "$stage/keys/"; then
    rm -rf "$stage"
    pkg_log "smoke failed to stage package/keys for format $format ($file)"
    return 1
  fi
  if [ "$format" = "pacman" ]; then
    if [ ! -f "$dir/$file.sig" ] || ! cp "$dir/$file.sig" "$stage/pkg/$file.sig"; then
      rm -rf "$stage"
      pkg_log "smoke failed to stage pacman signature for $file"
      return 1
    fi
  fi
  if ! tar -cf "$stage/bundle.tar" -C "$stage" pkg keys; then
    rm -rf "$stage"
    pkg_log "smoke failed to bundle package/keys for format $format"
    return 1
  fi
  run_script="set -eu; tar -xf - -C /; ${script#set -eu; }"
  if ! "$DOCKER_BIN" run --rm -i "$image" sh -c "$run_script" \
       sh "$file" "$version" "$gpg_name" <"$stage/bundle.tar" >&2; then
    rm -rf "$stage"
    pkg_log "smoke failed for format $format ($file)"
    return 1
  fi
  rm -rf "$stage"
  return 0
}

# Install the package from a published signed repository URL in a clean
# container (APT signed-by with ca-certificates installed before the HTTPS
# repo update, RPM gpgcheck+repo_gpgcheck, APK key in /etc/apk/keys, pacman
# SigLevel Required DatabaseOptional + locally signed key). Public keys are
# streamed as a keys/ tar on docker stdin and extracted to /keys inside the
# container (no host bind mount).
pkg_smoke_signed_repo() { # pkg_smoke_signed_repo <format> <version> <channel> <url_base> <keys_dir>
  local format="${1:-}" version="${2:-}" channel="${3:-}" url_base="${4:-}" keys_dir="${5:-}"
  if [ -z "$format" ] || [ -z "$version" ] || [ -z "$channel" ] || [ -z "$url_base" ] || [ -z "$keys_dir" ]; then
    pkg_log "pkg_smoke_signed_repo requires format version channel url_base keys_dir"
    return 1
  fi
  if ! pkg_validate_version_channel "$version" "$channel"; then
    pkg_log "invalid version/channel for signed repo smoke: version=$version channel=$channel"
    return 1
  fi
  if [[ "$url_base" == *[[:space:]]* ]] || [[ "$url_base" == *"'"* ]]; then
    pkg_log "invalid URL base for signed repo smoke"
    return 1
  fi
  if [ ! -d "$keys_dir" ]; then
    pkg_log "signed repo smoke keys_dir not found: $keys_dir"
    return 1
  fi
  local gpg_key apk_key gpg_name="" apk_name="" candidate
  if [ -n "${PKG_SIGN_GPG_PUBLIC_REL:-}" ]; then
    candidate="${PKG_SIGN_GPG_PUBLIC_REL##*/}"
    if [ -z "$candidate" ] || [ ! -f "$keys_dir/$candidate" ]; then
      pkg_log "signed repo smoke active GPG public key missing in keys_dir"
      return 1
    fi
    gpg_name="$candidate"
  else
    gpg_key=$(compgen -G "$keys_dir/nervature-*.asc" | LC_ALL=C sort | sed -n '1p') || true
    if [ -z "$gpg_key" ]; then
      pkg_log "signed repo smoke keys_dir lacks nervature GPG public key"
      return 1
    fi
    gpg_name=$(basename -- "$gpg_key")
  fi
  if [ -n "${PKG_SIGN_APK_PUBLIC_REL:-}" ]; then
    candidate="${PKG_SIGN_APK_PUBLIC_REL##*/}"
    if [ -z "$candidate" ] || [ ! -f "$keys_dir/$candidate" ]; then
      pkg_log "signed repo smoke active APK public key missing in keys_dir"
      return 1
    fi
    apk_name="$candidate"
  else
    apk_key=$(compgen -G "$keys_dir/nervature-apk-*.rsa.pub" | LC_ALL=C sort | sed -n '1p') || true
    if [ -z "$apk_key" ]; then
      pkg_log "signed repo smoke keys_dir lacks nervature APK public key"
      return 1
    fi
    apk_name=$(basename -- "$apk_key")
  fi
  local base="${url_base%/}"
  local apt_repo="$base/apt" apt_dist="stable" rpm_repo="$base/rpm"
  local apk_repo="$base/apk" pacman_repo="$base/pacman"
  if [ "$channel" = "prerelease" ]; then
    apt_repo="$base/apt/prerelease/$version"
    apt_dist="$version"
    rpm_repo="$base/rpm/prerelease/$version"
    apk_repo="$base/apk/prerelease/$version"
    pacman_repo="$base/pacman/prerelease/$version"
  fi
  local image script
  case "$format" in
    deb)
      image="${PIPELINE_PACKAGE_SMOKE_DEB_IMAGE:-debian:trixie-slim}"
      script="set -eu; export DEBIAN_FRONTEND=noninteractive; apt-get update >/dev/null; apt-get install -y --no-install-recommends ca-certificates >/dev/null; mkdir -p /etc/apt/keyrings; cp /keys/\"\$2\" /etc/apt/keyrings/nervature.asc; printf 'deb [signed-by=/etc/apt/keyrings/nervature.asc] %s %s main\\n' '$apt_repo' '$apt_dist' >/etc/apt/sources.list.d/nervature.list; apt-get update >/dev/null; apt-get install -y --no-install-recommends nervature >/dev/null; nrv --version | grep -F \"\$1\" >/dev/null"
      ;;
    rpm)
      image="${PIPELINE_PACKAGE_SMOKE_RPM_IMAGE:-fedora:41}"
      script="set -eu; printf '[nervature]\\nname=nervature\\nbaseurl=%s\\nenabled=1\\ngpgcheck=1\\nrepo_gpgcheck=1\\ngpgkey=file:///keys/%s\\n' '$rpm_repo' \"\$2\" >/etc/yum.repos.d/nervature.repo; dnf install -y nervature >/dev/null; nrv --version | grep -F \"\$1\" >/dev/null"
      ;;
    apk)
      image="${PIPELINE_PACKAGE_SMOKE_APK_IMAGE:-alpine:3.20}"
      script="set -eu; cp /keys/\"\$3\" /etc/apk/keys/; printf '%s\\n' '$apk_repo' >>/etc/apk/repositories; apk update >/dev/null; apk add --no-cache nervature >/dev/null; nrv --version | grep -F \"\$1\" >/dev/null"
      ;;
    pacman)
      image="${PIPELINE_PACKAGE_SMOKE_PACMAN_IMAGE:-archlinux}"
      script="set -eu; pacman-key --init >/dev/null 2>&1 || true; pacman-key --add /keys/\"\$2\" >/dev/null 2>&1; fpr=\$(gpg --show-keys --with-colons /keys/\"\$2\" | awk -F: '\$1==\"fpr\"{print \$10; exit}'); pacman-key --lsign-key \"\$fpr\" >/dev/null 2>&1; printf '[nervature]\\nSigLevel = Required DatabaseOptional\\nServer = %s\\n' '$pacman_repo' >>/etc/pacman.conf; pacman -Sy --noconfirm >/dev/null; pacman -S --noconfirm nervature >/dev/null; nrv --version | grep -F \"\$1\" >/dev/null"
      ;;
    *)
      pkg_log "unsupported signed repo smoke format: $format"
      return 1
      ;;
  esac
  local tmp_root stage run_script
  tmp_root="${PIPELINE_PACKAGE_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"
  stage=$(mktemp -d "$tmp_root/pipeline-package-smoke.XXXXXX") || {
    pkg_log "signed repo smoke could not create staging dir for format $format"
    return 1
  }
  if ! mkdir -p "$stage/keys" || ! cp -a "$keys_dir"/. "$stage/keys/"; then
    rm -rf "$stage"
    pkg_log "signed repo smoke failed to stage keys for format $format"
    return 1
  fi
  if ! tar -cf "$stage/bundle.tar" -C "$stage" keys; then
    rm -rf "$stage"
    pkg_log "signed repo smoke failed to bundle keys for format $format"
    return 1
  fi
  run_script="set -eu; tar -xf - -C /; ${script#set -eu; }"
  if ! "$DOCKER_BIN" run --rm -i "$image" sh -c "$run_script" \
       sh "$version" "$gpg_name" "$apk_name" <"$stage/bundle.tar" >&2; then
    rm -rf "$stage"
    pkg_log "signed repo smoke failed for format $format ($channel $version)"
    return 1
  fi
  rm -rf "$stage"
  return 0
}
