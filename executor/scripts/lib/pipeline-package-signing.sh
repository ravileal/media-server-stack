#!/bin/bash
# ============================================================
# pipeline-package-signing.sh — single owner of package/repository signing
# for the nervature distro package pipeline (build, publish and prune).
#
# Sourced, never executed. Materializes the four signing secrets from env into
# a private workdir (files 0600, GNUPGHOME 0700), exports nfpm signing env,
# signs and verifies APT/RPM/APK/pacman metadata (and pacman package
# sidecars), publishes the active public keys and verifies a signed tree.
#
# Env (consumed by pkg_sign_init; never logged or passed in argv):
#   PIPELINE_PACKAGE_GPG_KEY_B64    base64 single line armored private GPG key
#   PIPELINE_PACKAGE_GPG_PASSPHRASE GPG key passphrase
#   PIPELINE_PACKAGE_APK_KEY_B64    base64 single line encrypted PEM RSA key
#   PIPELINE_PACKAGE_APK_PASSPHRASE APK RSA key passphrase
#
# Tool overrides:
#   PIPELINE_GPG (default gpg), PIPELINE_OPENSSL (default openssl),
#   PIPELINE_AR (default ar), PIPELINE_TAR (default tar),
#   PIPELINE_GZIP (default gzip), PIPELINE_PYTHON3 (default python3)
#   PIPELINE_SHA256SUM (default sha256sum)
#
# pkg_sign_init returns 64 when any secret env is absent/whitespace, 1 on
# invalid key/base64/passphrase or I/O failure, 0 on success.
# ============================================================

_PKG_SIGN_GPG_BIN="${PIPELINE_GPG:-gpg}"
_PKG_SIGN_OPENSSL_BIN="${PIPELINE_OPENSSL:-openssl}"
_PKG_SIGN_AR_BIN="${PIPELINE_AR:-ar}"
_PKG_SIGN_TAR_BIN="${PIPELINE_TAR:-tar}"
_PKG_SIGN_GZIP_BIN="${PIPELINE_GZIP:-gzip}"
_PKG_SIGN_PYTHON3_BIN="${PIPELINE_PYTHON3:-python3}"
_PKG_SIGN_SHA256SUM_BIN="${PIPELINE_SHA256SUM:-sha256sum}"

pkg_sign_log() {
  echo "${PKG_LOG_NAME:-package-sign}: signing: $*" >&2
}

_pkg_sign_require_init() {
  if [ -z "${PKG_SIGN_WORKDIR:-}" ] || [ -z "${PKG_SIGN_GPG_FPR:-}" ] || \
     [ -z "${PKG_SIGN_GPG_KEYID:-}" ] || [ -z "${PKG_SIGN_APK_ID:-}" ] || \
     [ -z "${_PKG_SIGN_GPG_DIR:-}" ] || [ ! -d "${_PKG_SIGN_GPG_DIR:-}" ] || \
     [ -z "${PKG_SIGN_GPG_KEY_FILE:-}" ] || [ ! -f "${PKG_SIGN_GPG_KEY_FILE:-}" ] || \
     [ -z "${PKG_SIGN_APK_KEY_FILE:-}" ] || [ ! -f "${PKG_SIGN_APK_KEY_FILE:-}" ] || \
     [ -z "${PKG_SIGN_APK_KEY_NAME:-}" ]; then
    pkg_sign_log "signing library is not initialized (pkg_sign_init required)"
    return 1
  fi
  return 0
}

pkg_sign_cleanup() {
  local wd="${PKG_SIGN_WORKDIR:-}"
  if [ -n "$wd" ] && [ -d "$wd" ]; then
    if [ -n "${_PKG_SIGN_GPG_DIR:-}" ] && [ -d "${_PKG_SIGN_GPG_DIR:-}" ]; then
      if command -v gpgconf >/dev/null 2>&1; then
        gpgconf --homedir "$_PKG_SIGN_GPG_DIR" --kill all >/dev/null 2>&1 || true
      fi
      rm -rf -- "$_PKG_SIGN_GPG_DIR" 2>/dev/null || true
    fi
    rm -rf -- \
      "${PKG_SIGN_PUBLIC_DIR:-$wd/public}" \
      "${PKG_SIGN_GPG_KEY_FILE:-$wd/gpg-private.asc}" \
      "${PKG_SIGN_APK_KEY_FILE:-$wd/apk-private.rsa}" \
      "${_PKG_SIGN_GPG_PASS_FILE:-$wd/gpg-passphrase}" \
      "${_PKG_SIGN_APK_PASS_FILE:-$wd/apk-passphrase}" 2>/dev/null || true
    find "$wd" -mindepth 1 -maxdepth 1 -name '*.pkg-sign*' \
      -exec rm -rf -- {} + 2>/dev/null || true
    # Only removes the directory when empty (caller may own extra files).
    rmdir -- "$wd" 2>/dev/null || true
  fi
  unset PKG_SIGN_WORKDIR PKG_SIGN_GPG_FPR PKG_SIGN_GPG_KEYID PKG_SIGN_APK_ID \
    PKG_SIGN_GPG_KEY_FILE PKG_SIGN_APK_KEY_FILE \
    PKG_SIGN_GPG_PUBLIC_FILE PKG_SIGN_APK_PUBLIC_FILE PKG_SIGN_PUBLIC_DIR \
    PKG_SIGN_GPG_PUBLIC_REL PKG_SIGN_APK_PUBLIC_REL PKG_SIGN_APK_KEY_NAME \
    NFPM_SIGN_KEY_FILE NFPM_APK_KEY_FILE NFPM_PASSPHRASE NFPM_APK_PASSPHRASE \
    _PKG_SIGN_GPG_DIR _PKG_SIGN_GPG_PASS_FILE _PKG_SIGN_APK_PASS_FILE
  if [ "${_PKG_SIGN_PREV_GNUPGHOME_SAVED:-0}" = "1" ]; then
    export GNUPGHOME="${_PKG_SIGN_PREV_GNUPGHOME:-}"
  else
    unset GNUPGHOME 2>/dev/null || true
  fi
  unset _PKG_SIGN_PREV_GNUPGHOME _PKG_SIGN_PREV_GNUPGHOME_SAVED _PKG_SIGN_ENV_SAVED
  return 0
}

pkg_sign_init() { # pkg_sign_init <workdir>
  local workdir="${1:-}"
  if [ -z "$workdir" ]; then
    pkg_sign_log "pkg_sign_init: missing workdir"
    return 1
  fi

  local missing="" var val
  for var in PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
             PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE; do
    val="${!var:-}"
    if [ -z "${val//[[:space:]]/}" ]; then
      missing="${missing:+$missing, }$var"
    fi
  done
  if [ -n "$missing" ]; then
    pkg_sign_log "pkg_sign_init: missing or empty signing secret env: $missing"
    return 64
  fi

  if [ -n "${PKG_SIGN_WORKDIR:-}" ]; then
    pkg_sign_cleanup
  fi

  if [ ! -d "$workdir" ]; then
    if ! mkdir -p -- "$workdir"; then
      pkg_sign_log "pkg_sign_init: could not create workdir: $workdir"
      return 1
    fi
  fi
  if ! workdir=$(cd -- "$workdir" && pwd); then
    pkg_sign_log "pkg_sign_init: invalid workdir: $1"
    return 1
  fi
  if ! chmod 700 -- "$workdir"; then
    pkg_sign_log "pkg_sign_init: could not secure workdir: $workdir"
    return 1
  fi

  if [ "${_PKG_SIGN_ENV_SAVED:-0}" != "1" ]; then
    if [ -n "${GNUPGHOME+x}" ]; then
      _PKG_SIGN_PREV_GNUPGHOME="$GNUPGHOME"
      _PKG_SIGN_PREV_GNUPGHOME_SAVED=1
    else
      _PKG_SIGN_PREV_GNUPGHOME_SAVED=0
    fi
    _PKG_SIGN_ENV_SAVED=1
  fi

  PKG_SIGN_WORKDIR="$workdir"
  PKG_SIGN_GPG_KEY_FILE="$workdir/gpg-private.asc"
  PKG_SIGN_APK_KEY_FILE="$workdir/apk-private.rsa"
  _PKG_SIGN_GPG_PASS_FILE="$workdir/gpg-passphrase"
  _PKG_SIGN_APK_PASS_FILE="$workdir/apk-passphrase"
  _PKG_SIGN_GPG_DIR="$workdir/gnupg"
  PKG_SIGN_PUBLIC_DIR="$workdir/public"

  if ! ( umask 077; printf '%s' "$PIPELINE_PACKAGE_GPG_PASSPHRASE" >"$_PKG_SIGN_GPG_PASS_FILE" ); then
    pkg_sign_log "pkg_sign_init: could not write GPG passphrase file"
    pkg_sign_cleanup
    return 1
  fi
  if ! ( umask 077; printf '%s' "$PIPELINE_PACKAGE_APK_PASSPHRASE" >"$_PKG_SIGN_APK_PASS_FILE" ); then
    pkg_sign_log "pkg_sign_init: could not write APK passphrase file"
    pkg_sign_cleanup
    return 1
  fi
  chmod 600 -- "$_PKG_SIGN_GPG_PASS_FILE" "$_PKG_SIGN_APK_PASS_FILE" 2>/dev/null || true

  if ! ( umask 077; printf '%s' "$PIPELINE_PACKAGE_GPG_KEY_B64" | base64 -d >"$PKG_SIGN_GPG_KEY_FILE" ) 2>/dev/null; then
    pkg_sign_log "pkg_sign_init: invalid base64 in PIPELINE_PACKAGE_GPG_KEY_B64"
    pkg_sign_cleanup
    return 1
  fi
  if ! ( umask 077; printf '%s' "$PIPELINE_PACKAGE_APK_KEY_B64" | base64 -d >"$PKG_SIGN_APK_KEY_FILE" ) 2>/dev/null; then
    pkg_sign_log "pkg_sign_init: invalid base64 in PIPELINE_PACKAGE_APK_KEY_B64"
    pkg_sign_cleanup
    return 1
  fi
  chmod 600 -- "$PKG_SIGN_GPG_KEY_FILE" "$PKG_SIGN_APK_KEY_FILE" 2>/dev/null || true
  if [ ! -s "$PKG_SIGN_GPG_KEY_FILE" ]; then
    pkg_sign_log "pkg_sign_init: empty GPG private key"
    pkg_sign_cleanup
    return 1
  fi
  if [ ! -s "$PKG_SIGN_APK_KEY_FILE" ]; then
    pkg_sign_log "pkg_sign_init: empty APK private key"
    pkg_sign_cleanup
    return 1
  fi

  if ! mkdir -p -- "$_PKG_SIGN_GPG_DIR" "$PKG_SIGN_PUBLIC_DIR"; then
    pkg_sign_log "pkg_sign_init: could not create signing directories"
    pkg_sign_cleanup
    return 1
  fi
  if ! chmod 700 -- "$_PKG_SIGN_GPG_DIR"; then
    pkg_sign_log "pkg_sign_init: could not secure GNUPGHOME"
    pkg_sign_cleanup
    return 1
  fi
  chmod 755 -- "$PKG_SIGN_PUBLIC_DIR" 2>/dev/null || true
  export GNUPGHOME="$_PKG_SIGN_GPG_DIR"

  if ! "$_PKG_SIGN_GPG_BIN" --batch --yes --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --import "$PKG_SIGN_GPG_KEY_FILE" >/dev/null 2>&1; then
    pkg_sign_log "pkg_sign_init: invalid GPG private key (import failed)"
    pkg_sign_cleanup
    return 1
  fi
  local sec_count
  sec_count=$("$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
    --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1=="sec"{n++} END{print n+0}')
  local fpr
  fpr=$("$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
    --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
  if [ "${sec_count:-0}" != "1" ] || [[ ! "$fpr" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    pkg_sign_log "pkg_sign_init: invalid GPG key (expected exactly one secret primary key)"
    pkg_sign_cleanup
    return 1
  fi
  fpr=$(printf '%s' "$fpr" | tr 'a-f' 'A-F')
  local keyid
  keyid=$(printf '%s' "$fpr" | tr 'A-F' 'a-f' | cut -c25-40)
  if [[ ! "$keyid" =~ ^[0-9a-f]{16}$ ]]; then
    pkg_sign_log "pkg_sign_init: could not derive GPG long key id"
    pkg_sign_cleanup
    return 1
  fi

  local probe="$workdir/.pkg-sign-gpg-probe" probe_sig="$workdir/.pkg-sign-gpg-probe.sig"
  printf 'nervature signing probe\n' >"$probe" 2>/dev/null || {
    pkg_sign_log "pkg_sign_init: could not create GPG probe file"
    pkg_sign_cleanup
    return 1
  }
  rm -f -- "$probe_sig"
  if ! printf '%s\n' "$PIPELINE_PACKAGE_GPG_PASSPHRASE" | \
       "$_PKG_SIGN_GPG_BIN" --batch --yes --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
         --pinentry-mode loopback --passphrase-fd 0 --digest-algo SHA256 \
         --local-user "$fpr" --detach-sign --no-armor \
         --output "$probe_sig" "$probe" >/dev/null 2>&1; then
    rm -f -- "$probe" "$probe_sig"
    pkg_sign_log "pkg_sign_init: GPG key sign check failed (invalid key or wrong passphrase)"
    pkg_sign_cleanup
    return 1
  fi
  rm -f -- "$probe" "$probe_sig"

  local apk_pub_tmp="$workdir/.pkg-sign-apk-public.tmp"
  local apk_der="$workdir/.pkg-sign-apk-public.der"
  local gpg_pub_tmp="$workdir/.pkg-sign-gpg-public.tmp"
  rm -f -- "$apk_pub_tmp" "$apk_der" "$gpg_pub_tmp"
  if ! "$_PKG_SIGN_OPENSSL_BIN" pkey -in "$PKG_SIGN_APK_KEY_FILE" \
       -passin "file:$_PKG_SIGN_APK_PASS_FILE" -pubout -out "$apk_pub_tmp" >/dev/null 2>&1; then
    rm -f -- "$apk_pub_tmp" "$apk_der" "$gpg_pub_tmp"
    pkg_sign_log "pkg_sign_init: invalid APK RSA key or wrong passphrase"
    pkg_sign_cleanup
    return 1
  fi
  if [ ! -s "$apk_pub_tmp" ] || \
     ! "$_PKG_SIGN_OPENSSL_BIN" rsa -pubin -in "$apk_pub_tmp" -noout >/dev/null 2>&1; then
    rm -f -- "$apk_pub_tmp" "$apk_der" "$gpg_pub_tmp"
    pkg_sign_log "pkg_sign_init: APK key is not RSA"
    pkg_sign_cleanup
    return 1
  fi
  if ! "$_PKG_SIGN_OPENSSL_BIN" pkey -pubin -in "$apk_pub_tmp" -outform DER -out "$apk_der" >/dev/null 2>&1; then
    rm -f -- "$apk_pub_tmp" "$apk_der" "$gpg_pub_tmp"
    pkg_sign_log "pkg_sign_init: could not derive APK public DER"
    pkg_sign_cleanup
    return 1
  fi
  local apk_sha apk_id
  apk_sha=$("$_PKG_SIGN_SHA256SUM_BIN" "$apk_der" 2>/dev/null | awk '{print $1}')
  rm -f -- "$apk_der"
  if [[ ! "$apk_sha" =~ ^[0-9a-f]{64}$ ]]; then
    rm -f -- "$apk_pub_tmp" "$gpg_pub_tmp"
    pkg_sign_log "pkg_sign_init: could not hash APK public key"
    pkg_sign_cleanup
    return 1
  fi
  apk_id="${apk_sha:0:16}"

  if ! "$_PKG_SIGN_GPG_BIN" --batch --yes --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --armor --export "$fpr" >"$gpg_pub_tmp" 2>/dev/null; then
    rm -f -- "$apk_pub_tmp" "$gpg_pub_tmp"
    pkg_sign_log "pkg_sign_init: could not export GPG public key"
    pkg_sign_cleanup
    return 1
  fi
  if [ ! -s "$gpg_pub_tmp" ]; then
    rm -f -- "$apk_pub_tmp" "$gpg_pub_tmp"
    pkg_sign_log "pkg_sign_init: empty GPG public key export"
    pkg_sign_cleanup
    return 1
  fi

  PKG_SIGN_GPG_FPR="$fpr"
  PKG_SIGN_GPG_KEYID="$keyid"
  PKG_SIGN_APK_ID="$apk_id"
  PKG_SIGN_GPG_PUBLIC_REL="keys/nervature-${keyid}.asc"
  PKG_SIGN_APK_KEY_NAME="nervature-apk-${apk_id}.rsa.pub"
  PKG_SIGN_APK_PUBLIC_REL="keys/${PKG_SIGN_APK_KEY_NAME}"
  PKG_SIGN_GPG_PUBLIC_FILE="$PKG_SIGN_PUBLIC_DIR/nervature-${keyid}.asc"
  PKG_SIGN_APK_PUBLIC_FILE="$PKG_SIGN_PUBLIC_DIR/${PKG_SIGN_APK_KEY_NAME}"

  if ! mv -f -- "$gpg_pub_tmp" "$PKG_SIGN_GPG_PUBLIC_FILE" || \
     ! mv -f -- "$apk_pub_tmp" "$PKG_SIGN_APK_PUBLIC_FILE"; then
    rm -f -- "$gpg_pub_tmp" "$apk_pub_tmp"
    pkg_sign_log "pkg_sign_init: could not install public key files"
    pkg_sign_cleanup
    return 1
  fi
  chmod 644 -- "$PKG_SIGN_GPG_PUBLIC_FILE" "$PKG_SIGN_APK_PUBLIC_FILE" 2>/dev/null || true

  export PKG_SIGN_WORKDIR PKG_SIGN_GPG_FPR PKG_SIGN_GPG_KEYID PKG_SIGN_APK_ID \
    PKG_SIGN_GPG_KEY_FILE PKG_SIGN_APK_KEY_FILE \
    PKG_SIGN_GPG_PUBLIC_FILE PKG_SIGN_APK_PUBLIC_FILE PKG_SIGN_PUBLIC_DIR \
    PKG_SIGN_GPG_PUBLIC_REL PKG_SIGN_APK_PUBLIC_REL PKG_SIGN_APK_KEY_NAME
  export GNUPGHOME="$_PKG_SIGN_GPG_DIR"
  return 0
}

pkg_sign_export_nfpm_env() {
  _pkg_sign_require_init || return 1
  export NFPM_SIGN_KEY_FILE="$PKG_SIGN_GPG_KEY_FILE"
  export NFPM_APK_KEY_FILE="$PKG_SIGN_APK_KEY_FILE"
  export NFPM_PASSPHRASE="$PIPELINE_PACKAGE_GPG_PASSPHRASE"
  export NFPM_APK_PASSPHRASE="$PIPELINE_PACKAGE_APK_PASSPHRASE"
  return 0
}

_pkg_sign_gpg_sign() {
  printf '%s\n' "$PIPELINE_PACKAGE_GPG_PASSPHRASE" | \
    "$_PKG_SIGN_GPG_BIN" --batch --yes --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
      --pinentry-mode loopback --passphrase-fd 0 --digest-algo SHA256 \
      --local-user "$PKG_SIGN_GPG_FPR" "$@" >/dev/null 2>&1
}

pkg_sign_verify_detached() { # pkg_sign_verify_detached <payload> <sig_file>
  _pkg_sign_require_init || return 1
  local payload="${1:-}" sig="${2:-}"
  if [ -z "$payload" ] || [ -z "$sig" ]; then
    pkg_sign_log "pkg_sign_verify_detached: usage <payload> <sig_file>"
    return 1
  fi
  if [ ! -f "$payload" ]; then
    pkg_sign_log "pkg_sign_verify_detached: missing payload: $(basename -- "$payload")"
    return 1
  fi
  if [ ! -s "$sig" ]; then
    pkg_sign_log "pkg_sign_verify_detached: missing or empty signature: $(basename -- "$sig")"
    return 1
  fi
  if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$sig" "$payload" >/dev/null 2>&1; then
    pkg_sign_log "pkg_sign_verify_detached: invalid signature for $(basename -- "$payload")"
    return 1
  fi
  return 0
}

pkg_sign_verify_deb() { # pkg_sign_verify_deb <deb_file>
  local deb="${1:-}"
  if [ -z "$deb" ]; then
    pkg_sign_log "pkg_sign_verify_deb: missing deb path"
    return 1
  fi
  if [ ! -f "$deb" ]; then
    pkg_sign_log "pkg_sign_verify_deb: missing deb: $(basename -- "$deb")"
    return 1
  fi
  local listing
  if ! listing=$("$_PKG_SIGN_AR_BIN" t "$deb" 2>/dev/null); then
    pkg_sign_log "pkg_sign_verify_deb: invalid ar archive: $(basename -- "$deb")"
    return 1
  fi
  if ! printf '%s\n' "$listing" | grep -Fxq '_gpgorigin'; then
    pkg_sign_log "pkg_sign_verify_deb: unsigned deb (missing _gpgorigin): $(basename -- "$deb")"
    return 1
  fi
  return 0
}

pkg_sign_pacman_package() { # pkg_sign_pacman_package <pkg_file>
  _pkg_sign_require_init || return 1
  local pkg="${1:-}"
  if [ -z "$pkg" ]; then
    pkg_sign_log "pkg_sign_pacman_package: missing package path"
    return 1
  fi
  if [ ! -f "$pkg" ]; then
    pkg_sign_log "pkg_sign_pacman_package: missing package: $(basename -- "$pkg")"
    return 1
  fi
  local sig="${pkg}.sig"
  local tmp="$PKG_SIGN_WORKDIR/.pkg-sign-pacman.$$"
  rm -f -- "$sig" "$tmp"
  if ! _pkg_sign_gpg_sign --detach-sign --no-armor --output "$tmp" "$pkg"; then
    rm -f -- "$tmp"
    pkg_sign_log "pkg_sign_pacman_package: failed to sign $(basename -- "$pkg")"
    return 1
  fi
  if [ ! -s "$tmp" ] || \
     ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$tmp" "$pkg" >/dev/null 2>&1; then
    rm -f -- "$tmp"
    pkg_sign_log "pkg_sign_pacman_package: signature verification failed for $(basename -- "$pkg")"
    return 1
  fi
  if ! mv -f -- "$tmp" "$sig"; then
    rm -f -- "$tmp"
    pkg_sign_log "pkg_sign_pacman_package: could not install signature for $(basename -- "$pkg")"
    return 1
  fi
  return 0
}

pkg_sign_apt_release() { # pkg_sign_apt_release <release_file>
  _pkg_sign_require_init || return 1
  local release="${1:-}"
  if [ -z "$release" ]; then
    pkg_sign_log "pkg_sign_apt_release: missing Release path"
    return 1
  fi
  if [ ! -f "$release" ]; then
    pkg_sign_log "pkg_sign_apt_release: missing Release file: $(basename -- "$release")"
    return 1
  fi
  local dir inrelease relsig
  dir=$(dirname -- "$release")
  inrelease="$dir/InRelease"
  relsig="$dir/Release.gpg"
  local tmp_in="$dir/.InRelease.pkg-sign.$$"
  local tmp_sig="$dir/.Release.gpg.pkg-sign.$$"
  rm -f -- "$inrelease" "$relsig" "$tmp_in" "$tmp_sig"
  if ! _pkg_sign_gpg_sign --clearsign --output "$tmp_in" "$release"; then
    rm -f -- "$tmp_in" "$tmp_sig"
    pkg_sign_log "pkg_sign_apt_release: failed to clearsign Release"
    return 1
  fi
  if ! _pkg_sign_gpg_sign --detach-sign --armor --output "$tmp_sig" "$release"; then
    rm -f -- "$tmp_in" "$tmp_sig"
    pkg_sign_log "pkg_sign_apt_release: failed to detach-sign Release"
    return 1
  fi
  if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$tmp_in" >/dev/null 2>&1; then
    rm -f -- "$tmp_in" "$tmp_sig"
    pkg_sign_log "pkg_sign_apt_release: InRelease verification failed"
    return 1
  fi
  if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$tmp_sig" "$release" >/dev/null 2>&1; then
    rm -f -- "$tmp_in" "$tmp_sig"
    pkg_sign_log "pkg_sign_apt_release: Release.gpg verification failed"
    return 1
  fi
  if ! mv -f -- "$tmp_in" "$inrelease" || ! mv -f -- "$tmp_sig" "$relsig"; then
    rm -f -- "$tmp_in" "$tmp_sig" "$inrelease" "$relsig"
    pkg_sign_log "pkg_sign_apt_release: could not install APT signatures"
    return 1
  fi
  return 0
}

pkg_sign_rpm_repomd() { # pkg_sign_rpm_repomd <repomd_xml>
  _pkg_sign_require_init || return 1
  local repomd="${1:-}"
  if [ -z "$repomd" ]; then
    pkg_sign_log "pkg_sign_rpm_repomd: missing repomd path"
    return 1
  fi
  if [ ! -f "$repomd" ]; then
    pkg_sign_log "pkg_sign_rpm_repomd: missing repomd.xml: $(basename -- "$repomd")"
    return 1
  fi
  local out="${repomd}.asc"
  local tmp="${repomd}.pkg-sign.asc.$$"
  rm -f -- "$out" "$tmp"
  if ! _pkg_sign_gpg_sign --detach-sign --armor --output "$tmp" "$repomd"; then
    rm -f -- "$tmp"
    pkg_sign_log "pkg_sign_rpm_repomd: failed to sign repomd.xml"
    return 1
  fi
  if [ ! -s "$tmp" ] || \
     ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$tmp" "$repomd" >/dev/null 2>&1; then
    rm -f -- "$tmp"
    pkg_sign_log "pkg_sign_rpm_repomd: repomd signature verification failed"
    return 1
  fi
  if ! mv -f -- "$tmp" "$out"; then
    rm -f -- "$tmp"
    pkg_sign_log "pkg_sign_rpm_repomd: could not install repomd.xml.asc"
    return 1
  fi
  return 0
}

_pkg_sign_apk_verify_file() { # <signed_index> <public_key_file> <expected_key_name>
  local signed="$1" pub="$2" expected="$3"
  if [ ! -s "$signed" ]; then
    pkg_sign_log "APK index missing or empty: $(basename -- "$signed")"
    return 1
  fi
  if [ ! -s "$pub" ]; then
    pkg_sign_log "APK public key missing or empty"
    return 1
  fi
  local tmpdir
  tmpdir=$(mktemp -d "$PKG_SIGN_WORKDIR/.pkg-sign-apk.XXXXXX") || {
    pkg_sign_log "could not create temp dir for APK signature check"
    return 1
  }
  chmod 700 -- "$tmpdir" 2>/dev/null || true
  local sig="$tmpdir/sig.bin" rem="$tmpdir/index.tar.gz"
  local member=""
  if ! member=$("$_PKG_SIGN_PYTHON3_BIN" - "$signed" "$sig" "$rem" 2>/dev/null <<'PY'
import io, sys, tarfile, zlib
signed, sig_out, rem_out = sys.argv[1:4]
try:
    data = open(signed, "rb").read()
    dec = zlib.decompressobj(31)
    first = dec.decompress(data) + dec.flush()
    remainder = dec.unused_data
    if not first or not remainder:
        raise ValueError("missing signature gzip member or payload")
    tf = tarfile.open(fileobj=io.BytesIO(first), mode="r:")
    members = tf.getmembers()
    if len(members) != 1:
        raise ValueError("unexpected signature tar member count")
    member = members[0]
    if not member.isfile() or not member.name.startswith(".SIGN.RSA."):
        raise ValueError("missing .SIGN.RSA.* signature member")
    if member.uid != 0 or member.gid != 0:
        raise ValueError("signature member owner is not 0")
    fh = tf.extractfile(member)
    if fh is None:
        raise ValueError("signature member has no data")
    sig_data = fh.read()
    if not sig_data:
        raise ValueError("empty signature member")
    with open(sig_out, "wb") as out:
        out.write(sig_data)
    with open(rem_out, "wb") as out:
        out.write(remainder)
    sys.stdout.write(member.name)
except Exception as exc:
    sys.stderr.write("apk signature parse failed: %s\n" % exc)
    sys.exit(1)
PY
  ); then
    rm -rf -- "$tmpdir"
    pkg_sign_log "invalid APK index signature container: $(basename -- "$signed")"
    return 1
  fi
  if [ "$member" != ".SIGN.RSA.${expected}" ]; then
    rm -rf -- "$tmpdir"
    pkg_sign_log "unexpected APK signature key member for $(basename -- "$signed")"
    return 1
  fi
  if ! "$_PKG_SIGN_OPENSSL_BIN" dgst -sha1 -verify "$pub" \
       -signature "$sig" "$rem" >/dev/null 2>&1; then
    rm -rf -- "$tmpdir"
    pkg_sign_log "APK index RSA/SHA1 signature verification failed: $(basename -- "$signed")"
    return 1
  fi
  rm -rf -- "$tmpdir"
  return 0
}

pkg_sign_apk_index() { # pkg_sign_apk_index <apkindex_gz>
  _pkg_sign_require_init || return 1
  local index="${1:-}"
  if [ -z "$index" ]; then
    pkg_sign_log "pkg_sign_apk_index: missing index path"
    return 1
  fi
  if [ ! -f "$index" ] || [ ! -s "$index" ]; then
    pkg_sign_log "pkg_sign_apk_index: missing or empty index: $(basename -- "$index")"
    return 1
  fi
  local tmpdir
  tmpdir=$(mktemp -d "$PKG_SIGN_WORKDIR/.pkg-sign-apkindex.XXXXXX") || {
    pkg_sign_log "pkg_sign_apk_index: could not create temp dir"
    return 1
  }
  chmod 700 -- "$tmpdir" 2>/dev/null || true
  local idir idir_tmp
  idir=$(dirname -- "$index")
  idir_tmp="$idir/.$(basename -- "$index").pkg-sign.$$"
  rm -f -- "$idir_tmp"
  local member=".SIGN.RSA.${PKG_SIGN_APK_KEY_NAME}"
  local sig="$tmpdir/sig.bin"
  local member_dir="$tmpdir/member"
  local rawtar="$tmpdir/sig.tar"
  local cuttar="$tmpdir/sig.cut.tar"
  local siggz="$tmpdir/sig.tar.gz"
  local signedtmp="$tmpdir/index.signed"
  if ! mkdir -p -- "$member_dir" || \
     ! "$_PKG_SIGN_OPENSSL_BIN" dgst -sha1 -sign "$PKG_SIGN_APK_KEY_FILE" \
       -passin "file:$_PKG_SIGN_APK_PASS_FILE" -out "$sig" "$index" >/dev/null 2>&1; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: RSA/SHA1 sign failed for $(basename -- "$index")"
    return 1
  fi
  if [ ! -s "$sig" ]; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: empty RSA/SHA1 signature"
    return 1
  fi
  # verify the signature over the original index before concatenating
  if ! "$_PKG_SIGN_OPENSSL_BIN" dgst -sha1 -verify "$PKG_SIGN_APK_PUBLIC_FILE" \
       -signature "$sig" "$index" >/dev/null 2>&1; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: RSA/SHA1 signature check failed before concatenation"
    return 1
  fi
  if ! cp -- "$sig" "$member_dir/$member"; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: could not stage signature member"
    return 1
  fi
  if ! "$_PKG_SIGN_TAR_BIN" --format=ustar --owner=0 --group=0 --numeric-owner \
       -cf "$rawtar" -C "$member_dir" "$member" >/dev/null 2>&1; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: could not build signature tar"
    return 1
  fi
  local sig_size pad_size cut_size
  sig_size=$(stat -c %s -- "$sig" 2>/dev/null) || sig_size=0
  if [ "$sig_size" -le 0 ]; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: invalid signature size"
    return 1
  fi
  pad_size=$(( ((sig_size + 511) / 512) * 512 ))
  cut_size=$(( 512 + pad_size ))
  if ! head -c "$cut_size" -- "$rawtar" >"$cuttar"; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: could not cut signature tar"
    return 1
  fi
  if [ "$(stat -c %s -- "$cuttar" 2>/dev/null || echo 0)" != "$cut_size" ]; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: signature tar shorter than expected"
    return 1
  fi
  if ! "$_PKG_SIGN_GZIP_BIN" -n -9 -c "$cuttar" >"$siggz" || [ ! -s "$siggz" ]; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: could not gzip signature tar"
    return 1
  fi
  if ! cat -- "$siggz" "$index" >"$signedtmp"; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: could not assemble signed index"
    return 1
  fi
  if ! _pkg_sign_apk_verify_file "$signedtmp" "$PKG_SIGN_APK_PUBLIC_FILE" "$PKG_SIGN_APK_KEY_NAME"; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: signed index verification failed"
    return 1
  fi
  local mode
  mode=$(stat -c '%a' -- "$index" 2>/dev/null || echo 644)
  if ! cp -- "$signedtmp" "$idir_tmp"; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: could not stage signed index"
    return 1
  fi
  chmod "$mode" -- "$idir_tmp" 2>/dev/null || true
  if ! mv -f -- "$idir_tmp" "$index"; then
    rm -rf -- "$tmpdir" "$idir_tmp"
    pkg_sign_log "pkg_sign_apk_index: could not replace index atomically"
    return 1
  fi
  rm -rf -- "$tmpdir"
  return 0
}

_pkg_sign_install_regular_copy() { # <src> <dest>
  local src="${1:-}" dest="${2:-}" tmp
  if [ -z "$src" ] || [ -z "$dest" ] || [ ! -f "$src" ]; then
    return 1
  fi
  tmp="${dest}.pkg-sign-copy.$$"
  rm -f -- "$tmp"
  if ! cp -- "$src" "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! mv -f -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    return 1
  fi
  return 0
}

pkg_sign_pacman_repo_db() { # pkg_sign_pacman_repo_db <repo_dir>
  _pkg_sign_require_init || return 1
  local repo="${1:-}"
  if [ -z "$repo" ]; then
    pkg_sign_log "pkg_sign_pacman_repo_db: missing repo dir"
    return 1
  fi
  if [ ! -d "$repo" ]; then
    pkg_sign_log "pkg_sign_pacman_repo_db: repo dir not found"
    return 1
  fi
  local base file short sig sig_copy tmp
  for base in nervature.db.tar.gz nervature.files.tar.gz; do
    if [ ! -f "$repo/$base" ]; then
      pkg_sign_log "pkg_sign_pacman_repo_db: missing $base"
      return 1
    fi
  done
  for base in nervature.db.tar.gz nervature.files.tar.gz; do
    file="$repo/$base"
    short="$repo/${base%.tar.gz}"
    sig="$file.sig"
    sig_copy="$short.sig"
    tmp="$repo/.${base}.pkg-sign.$$.sig"
    rm -f -- "$sig" "$tmp"
    if ! _pkg_sign_install_regular_copy "$file" "$short"; then
      rm -f -- "$tmp"
      pkg_sign_log "pkg_sign_pacman_repo_db: could not create regular copy $base"
      return 1
    fi
    if ! _pkg_sign_gpg_sign --detach-sign --no-armor --output "$tmp" "$file"; then
      rm -f -- "$tmp"
      pkg_sign_log "pkg_sign_pacman_repo_db: failed to sign $base"
      return 1
    fi
    if [ ! -s "$tmp" ] || \
       ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
         --verify "$tmp" "$file" >/dev/null 2>&1; then
      rm -f -- "$tmp"
      pkg_sign_log "pkg_sign_pacman_repo_db: verification failed for $base"
      return 1
    fi
    if ! mv -f -- "$tmp" "$sig"; then
      rm -f -- "$tmp"
      pkg_sign_log "pkg_sign_pacman_repo_db: could not install $base.sig"
      return 1
    fi
    if ! _pkg_sign_install_regular_copy "$sig" "$sig_copy"; then
      pkg_sign_log "pkg_sign_pacman_repo_db: could not create regular signature copy for $base"
      return 1
    fi
  done
  return 0
}

_pkg_sign_install_public() { # <tree> <relpath> <src>
  local tree="$1" rel="$2" src="$3"
  if [ ! -s "$src" ]; then
    pkg_sign_log "active public key missing or empty"
    return 1
  fi
  local dest="$tree/$rel"
  local tmp="${dest}.pkg-sign.$$"
  rm -f -- "$tmp"
  if ! ( umask 022; cat -- "$src" >"$tmp" ); then
    rm -f -- "$tmp"
    pkg_sign_log "could not stage public key $rel"
    return 1
  fi
  chmod 644 -- "$tmp" 2>/dev/null || true
  if ! mv -f -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    pkg_sign_log "could not install public key $rel"
    return 1
  fi
  return 0
}

pkg_sign_publish_keys() { # pkg_sign_publish_keys <tree>
  _pkg_sign_require_init || return 1
  local tree="${1:-}"
  if [ -z "$tree" ] || [ ! -d "$tree" ]; then
    pkg_sign_log "pkg_sign_publish_keys: tree directory not found"
    return 1
  fi
  local keys_dir="$tree/keys"
  if ! mkdir -p -- "$keys_dir" || ! chmod 755 -- "$keys_dir" 2>/dev/null; then
    pkg_sign_log "pkg_sign_publish_keys: could not prepare keys/ directory"
    return 1
  fi
  _pkg_sign_install_public "$tree" "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_GPG_PUBLIC_FILE" || return 1
  _pkg_sign_install_public "$tree" "$PKG_SIGN_APK_PUBLIC_REL" "$PKG_SIGN_APK_PUBLIC_FILE" || return 1
  return 0
}

_pkg_sign_verify_apt_dir() { # <dir>
  local dir="$1"
  local release="$dir/Release" inrelease="$dir/InRelease" relsig="$dir/Release.gpg"
  if [ ! -s "$release" ]; then
    pkg_sign_log "APT Release missing: $dir"
    return 1
  fi
  if [ ! -s "$inrelease" ]; then
    pkg_sign_log "APT InRelease missing: $dir"
    return 1
  fi
  if [ ! -s "$relsig" ]; then
    pkg_sign_log "APT Release.gpg missing: $dir"
    return 1
  fi
  if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$inrelease" >/dev/null 2>&1; then
    pkg_sign_log "invalid APT InRelease signature: $dir"
    return 1
  fi
  if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$relsig" "$release" >/dev/null 2>&1; then
    pkg_sign_log "invalid APT Release.gpg signature: $dir"
    return 1
  fi
  return 0
}

pkg_sign_verify_tree() { # pkg_sign_verify_tree <tree> <version> <channel>
  _pkg_sign_require_init || return 1
  local tree="${1:-}" version="${2:-}" channel="${3:-}"
  if [ -z "$tree" ] || [ -z "$version" ] || [ -z "$channel" ]; then
    pkg_sign_log "pkg_sign_verify_tree: usage <tree> <version> <channel>"
    return 1
  fi
  if [ ! -d "$tree" ]; then
    pkg_sign_log "pkg_sign_verify_tree: tree directory not found"
    return 1
  fi
  case "$channel" in
    stable|prerelease) ;;
    *) pkg_sign_log "pkg_sign_verify_tree: invalid channel: $channel"; return 1 ;;
  esac

  local tree_gpg_pub="$tree/$PKG_SIGN_GPG_PUBLIC_REL"
  local tree_apk_pub="$tree/$PKG_SIGN_APK_PUBLIC_REL"
  if [ ! -s "$tree_gpg_pub" ]; then
    pkg_sign_log "verify_tree: missing GPG public key in tree: $PKG_SIGN_GPG_PUBLIC_REL"
    return 1
  fi
  if ! cmp -s -- "$tree_gpg_pub" "$PKG_SIGN_GPG_PUBLIC_FILE"; then
    pkg_sign_log "verify_tree: GPG public key in tree does not match active key"
    return 1
  fi
  if [ ! -s "$tree_apk_pub" ]; then
    pkg_sign_log "verify_tree: missing APK public key in tree: $PKG_SIGN_APK_PUBLIC_REL"
    return 1
  fi
  if ! cmp -s -- "$tree_apk_pub" "$PKG_SIGN_APK_PUBLIC_FILE"; then
    pkg_sign_log "verify_tree: APK public key in tree does not match active key"
    return 1
  fi

  local apt_dist rpm_base apk_base pacman_base
  if [ "$channel" = "stable" ]; then
    apt_dist="$tree/apt/dists/stable"
    rpm_base="$tree/rpm"
    apk_base="$tree/apk/x86_64"
    pacman_base="$tree/pacman"
  else
    apt_dist="$tree/apt/prerelease/$version/dists/$version"
    rpm_base="$tree/rpm/prerelease/$version"
    apk_base="$tree/apk/prerelease/$version/x86_64"
    pacman_base="$tree/pacman/prerelease/$version"
  fi

  _pkg_sign_verify_apt_dir "$apt_dist" || return 1
  _pkg_sign_verify_apt_dir "$apt_dist/main/binary-amd64" || return 1

  local repomd="$rpm_base/repodata/repomd.xml"
  if [ ! -s "$repomd" ]; then
    pkg_sign_log "verify_tree: missing RPM repomd.xml"
    return 1
  fi
  if [ ! -s "$repomd.asc" ]; then
    pkg_sign_log "verify_tree: missing RPM repomd.xml.asc"
    return 1
  fi
  if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
       --verify "$repomd.asc" "$repomd" >/dev/null 2>&1; then
    pkg_sign_log "verify_tree: invalid RPM repomd.xml signature"
    return 1
  fi

  local apkindex="$apk_base/APKINDEX.tar.gz"
  if [ ! -s "$apkindex" ]; then
    pkg_sign_log "verify_tree: missing APKINDEX.tar.gz"
    return 1
  fi
  _pkg_sign_apk_verify_file "$apkindex" "$tree_apk_pub" "$PKG_SIGN_APK_KEY_NAME" || return 1

  local base file sig db_copy sig_copy
  for base in nervature.db.tar.gz nervature.files.tar.gz; do
    file="$pacman_base/$base"
    sig="$file.sig"
    db_copy="$pacman_base/${base%.tar.gz}"
    sig_copy="$db_copy.sig"
    if [ ! -s "$file" ]; then
      pkg_sign_log "verify_tree: missing pacman db $base"
      return 1
    fi
    if [ ! -s "$sig" ]; then
      pkg_sign_log "verify_tree: missing pacman db signature $base.sig"
      return 1
    fi
    if [ ! -f "$db_copy" ] || [ -L "$db_copy" ]; then
      pkg_sign_log "verify_tree: missing or non-regular pacman db copy ${base%.tar.gz}"
      return 1
    fi
    if [ ! -f "$sig_copy" ] || [ -L "$sig_copy" ]; then
      pkg_sign_log "verify_tree: missing or non-regular pacman signature copy ${base%.tar.gz}.sig"
      return 1
    fi
    if ! cmp -s -- "$file" "$db_copy"; then
      pkg_sign_log "verify_tree: pacman db copy content mismatch for $base"
      return 1
    fi
    if ! cmp -s -- "$sig" "$sig_copy"; then
      pkg_sign_log "verify_tree: pacman signature copy content mismatch for $base"
      return 1
    fi
    if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
         --verify "$sig" "$file" >/dev/null 2>&1; then
      pkg_sign_log "verify_tree: invalid pacman db signature for $base"
      return 1
    fi
    if ! "$_PKG_SIGN_GPG_BIN" --batch --no-tty --homedir "$_PKG_SIGN_GPG_DIR" \
         --verify "$sig_copy" "$db_copy" >/dev/null 2>&1; then
      pkg_sign_log "verify_tree: invalid pacman db signature copy for $base"
      return 1
    fi
  done

  return 0
}
