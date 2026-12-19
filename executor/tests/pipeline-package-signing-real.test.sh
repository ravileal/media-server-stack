#!/bin/bash
# ============================================================
# pipeline-package-signing-real.test.sh — real tools/containers proof for
# signed distro repositories (manual/opt-in; requires Docker daemon).
#
# Builds ephemeral GPG/RSA keys, creates real deb/rpm/apk/pacman packages with
# nfpm, signs the repository indices with the shared signing library, serves
# the signed tree over local HTTP and installs from it in clean containers
# (debian:trixie-slim, fedora:41, alpine:3.20, archlinux) through
# pkg_smoke_signed_repo. Negative cases prove unsigned index, tampered
# signature, swapped package and missing active key are refused.
#
# Runs inside the disposable hub-executor verification image (with Docker
# socket mounted and scripts available as ../scripts). It prints a final
# `CHECKS=N FAILS=M` line and exits non-zero on any failure.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS="$HERE/../scripts"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
summary() {
  printf '\nCHECKS=%d FAILS=%d\n' "$CHECKS" "$FAILS"
  [ "$FAILS" -eq 0 ]
}

if [ ! -f "$SCRIPTS/lib/pipeline-package-lib.sh" ] || \
   [ ! -f "$SCRIPTS/lib/pipeline-package-signing.sh" ]; then
  printf 'FAIL - scripts/lib helpers not found next to tests (%s)\n' "$SCRIPTS"
  exit 1
fi
. "$SCRIPTS/lib/pipeline-package-lib.sh"
. "$SCRIPTS/lib/pipeline-package-signing.sh"

PKG_LOG_NAME="package-signing-real"
VERSION="1.14.0"
NFPM_BIN="${PIPELINE_NFPM:-nfpm}"
DOCKER_BIN="${PIPELINE_PACKAGE_DOCKER:-docker}"
TMP_ROOT="${TMPDIR:-/tmp}"
WORK=""
HTTP_CID=""
GEN_GNUPGHOME=""
WRONG_GNUPG=""

cleanup() {
  local rc=$?
  if [ -n "${HTTP_CID:-}" ]; then
    "$DOCKER_BIN" rm -f "$HTTP_CID" >/dev/null 2>&1 || true
  fi
  if [ -n "${WRONG_GNUPG:-}" ] && [ -d "$WRONG_GNUPG" ]; then
    gpgconf --homedir "$WRONG_GNUPG" --kill all >/dev/null 2>&1 || true
  fi
  if [ -n "${GEN_GNUPGHOME:-}" ] && [ -d "$GEN_GNUPGHOME" ]; then
    gpgconf --homedir "$GEN_GNUPGHOME" --kill all >/dev/null 2>&1 || true
  fi
  pkg_sign_cleanup >/dev/null 2>&1 || true
  rm -rf -- "${WORK:-}"
  return "$rc"
}
trap cleanup EXIT

# ---------- tools and Docker daemon ----------
for tool in "$NFPM_BIN" gpg openssl dpkg-scanpackages createrepo_c apk repo-add \
            bsdtar python3 curl tar gzip "$DOCKER_BIN"; do
  if command -v "$tool" >/dev/null 2>&1; then
    ok "tool available: $tool"
  else
    fail "missing tool: $tool"
  fi
done
if [ "$FAILS" -eq 0 ]; then
  if "$DOCKER_BIN" info >/dev/null 2>&1; then
    ok "Docker daemon reachable"
  else
    fail "Docker daemon not reachable"
  fi
fi
if [ "$FAILS" -gt 0 ]; then
  summary
  exit 1
fi

WORK=$(mktemp -d "$TMP_ROOT/pipeline-package-signing-real.XXXXXX") || {
  printf 'FAIL - could not create workdir under %s\n' "$TMP_ROOT"
  exit 1
}
chmod 700 "$WORK"
WWW="$WORK/www"
TREE="$WWW/good"
NFPM_OUT="$WORK/nfpm"
STUB_DIR="$WORK/stub"
mkdir -p "$WWW" "$NFPM_OUT" "$STUB_DIR"

# ---------- ephemeral keys (never production secrets) ----------
GEN_GNUPGHOME="$WORK/gen-gnupg"
mkdir -p "$GEN_GNUPGHOME"
chmod 700 "$GEN_GNUPGHOME"
GPG_PASS=$(openssl rand -hex 16)
APK_PASS=$(openssl rand -hex 16)
(umask 077; printf '%s' "$GPG_PASS" >"$WORK/gpg-pass")
(umask 077; printf '%s' "$APK_PASS" >"$WORK/apk-pass")
if gpg --batch --no-tty --homedir "$GEN_GNUPGHOME" \
     --pinentry-mode loopback --passphrase-file "$WORK/gpg-pass" \
     --quick-generate-key 'Test Release Signing <test@example.invalid>' rsa2048 sign 0 \
     >/dev/null 2>&1; then
  FPR=$(gpg --batch --no-tty --homedir "$GEN_GNUPGHOME" --with-colons \
    --list-secret-keys 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
else
  FPR=""
fi
if [ -n "$FPR" ] && gpg --batch --no-tty --homedir "$GEN_GNUPGHOME" \
     --pinentry-mode loopback --passphrase-file "$WORK/gpg-pass" \
     --export-secret-keys --armor "$FPR" >"$WORK/gpg-private.asc" 2>/dev/null && \
   openssl genrsa -traditional -aes256 -passout "file:$WORK/apk-pass" \
     -out "$WORK/apk-private.rsa" 2048 >/dev/null 2>&1; then
  ok "ephemeral GPG and RSA APK keys generated"
else
  fail "could not generate ephemeral signing keys"
  summary
  exit 1
fi
gpgconf --homedir "$GEN_GNUPGHOME" --kill all >/dev/null 2>&1 || true
chmod 600 "$WORK/gpg-private.asc" "$WORK/apk-private.rsa"
PIPELINE_PACKAGE_GPG_KEY_B64=$(base64 <"$WORK/gpg-private.asc" | tr -d '\n')
PIPELINE_PACKAGE_GPG_PASSPHRASE="$GPG_PASS"
PIPELINE_PACKAGE_APK_KEY_B64=$(base64 <"$WORK/apk-private.rsa" | tr -d '\n')
PIPELINE_PACKAGE_APK_PASSPHRASE="$APK_PASS"
export PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
  PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE

if pkg_sign_init "$WORK/secrets"; then
  ok "pkg_sign_init loaded secrets and exported active keys"
else
  fail "pkg_sign_init failed"
  summary
  exit 1
fi

# ---------- real fixture package via nfpm ----------
cat >"$STUB_DIR/nrv" <<EOF
#!/bin/sh
echo "nrv $VERSION"
EOF
cat >"$STUB_DIR/nervature" <<EOF
#!/bin/sh
echo "nervature $VERSION"
EOF
chmod 755 "$STUB_DIR/nrv" "$STUB_DIR/nervature"
NFPM_CONFIG="$WORK/nfpm.yaml"
cat >"$NFPM_CONFIG" <<EOF
name: nervature
arch: amd64
platform: linux
version: "$VERSION"
release: "1"
section: utils
priority: optional
maintainer: "Test <test@example.invalid>"
description: "nervature signing fixture"
license: "MIT"
contents:
  - src: $STUB_DIR/nrv
    dst: /usr/bin/nrv
    file_info:
      mode: 0755
  - src: $STUB_DIR/nervature
    dst: /usr/bin/nervature
    file_info:
      mode: 0755
deb:
  signature:
    key_file: \${NFPM_SIGN_KEY_FILE}
    type: origin
    method: debsign
rpm:
  signature:
    key_file: \${NFPM_SIGN_KEY_FILE}
apk:
  signature:
    key_file: \${NFPM_APK_KEY_FILE}
    key_name: $PKG_SIGN_APK_KEY_NAME
EOF

for pkgfmt in deb rpm apk archlinux; do
  if ( pkg_sign_export_nfpm_env
       VERSION="$VERSION" "$NFPM_BIN" package -f "$NFPM_CONFIG" -p "$pkgfmt" -t "$NFPM_OUT" ) \
       >"$WORK/nfpm-$pkgfmt.log" 2>&1; then
    ok "nfpm built signed package: $pkgfmt"
  else
    fail "nfpm failed for $pkgfmt: $(tail -n 3 "$WORK/nfpm-$pkgfmt.log" | tr '\n' ' ')"
  fi
done
if [ "$FAILS" -gt 0 ]; then
  summary
  exit 1
fi

find_one() { # find_one <glob> <label>
  local pattern="$1" label="$2" matches=() f
  while IFS= read -r f; do
    matches+=("$f")
  done < <(find "$NFPM_OUT" -maxdepth 1 -type f -name "$pattern" | LC_ALL=C sort)
  if [ "${#matches[@]}" -ne 1 ]; then
    fail "expected exactly one $label package, found ${#matches[@]}"
    return 1
  fi
  printf '%s\n' "${matches[0]}"
}
deb_file=$(find_one '*.deb' deb) || { summary; exit 1; }
rpm_file=$(find_one '*.rpm' rpm) || { summary; exit 1; }
apk_file=$(find_one '*.apk' apk) || { summary; exit 1; }
pacman_file=$(find_one '*.pkg.tar.zst' pacman) || { summary; exit 1; }
ok "nfpm emitted all four package files"
raw_apk_basename=$(basename -- "$apk_file")
if ! apk_canonical_name=$(pkg_apk_canonical_name "$apk_file"); then
  fail "pkg_apk_canonical_name failed on real nfpm apk ($raw_apk_basename)"
  summary
  exit 1
fi
if [ -n "$apk_canonical_name" ] && [ "$apk_canonical_name" != "$raw_apk_basename" ]; then
  ok "pkg_apk_canonical_name derived $apk_canonical_name from nfpm $raw_apk_basename"
else
  fail "pkg_apk_canonical_name did not distinguish canonical name from raw nfpm name"
fi

if pkg_sign_verify_deb "$deb_file"; then
  ok "deb package carries _gpgorigin signature"
else
  fail "deb package missing _gpgorigin signature"
fi
if pkg_sign_pacman_package "$pacman_file" && \
   pkg_sign_verify_detached "$pacman_file" "$pacman_file.sig"; then
  ok "pacman package detached signature created and verifies"
else
  fail "pacman package signing failed"
fi

# ---------- assemble signed repository tree ----------
declare -A REL=()
REL[deb]=$(pkg_artifact_relpath deb "$VERSION" stable "$(basename -- "$deb_file")") || {
  fail "could not derive deb path"; summary; exit 1; }
REL[rpm]=$(pkg_artifact_relpath rpm "$VERSION" stable "$(basename -- "$rpm_file")") || {
  fail "could not derive rpm path"; summary; exit 1; }
# Alpine repositories fetch the canonical <pkgname>-<pkgver>.apk name derived
# from .PKGINFO; the raw nfpm name is kept only for the negative proof.
REL[apk]="apk/x86_64/${apk_canonical_name}"
REL[pacman]=$(pkg_artifact_relpath pacman "$VERSION" stable "$(basename -- "$pacman_file")") || {
  fail "could not derive pacman path"; summary; exit 1; }
for fmt in deb rpm apk pacman; do
  mkdir -p "$TREE/$(dirname -- "${REL[$fmt]}")"
done
cp "$deb_file" "$TREE/${REL[deb]}"
cp "$rpm_file" "$TREE/${REL[rpm]}"
cp "$apk_file" "$TREE/${REL[apk]}"
cp "$pacman_file" "$TREE/${REL[pacman]}"
cp "$pacman_file.sig" "$TREE/${REL[pacman]}.sig"
PACMAN_SIG_REL="${REL[pacman]}.sig"

if pkg_gen_apt_repo "$TREE" "$VERSION" stable && \
   pkg_gen_rpm_repo "$TREE" "$VERSION" stable && \
   pkg_gen_apk_repo "$TREE" "$VERSION" stable && \
   pkg_gen_pacman_repo "$TREE" "$VERSION" stable; then
  ok "repository indices generated with real tools"
else
  fail "repository index generation failed"
  summary
  exit 1
fi
UNSIGNED_APK_INDEX="$WORK/unsigned-APKINDEX.tar.gz"
cp "$TREE/apk/x86_64/APKINDEX.tar.gz" "$UNSIGNED_APK_INDEX"

if pkg_sign_apt_release "$TREE/apt/dists/stable/Release" && \
   pkg_sign_apt_release "$TREE/apt/dists/stable/main/binary-amd64/Release" && \
   pkg_sign_rpm_repomd "$TREE/rpm/repodata/repomd.xml" && \
   pkg_sign_apk_index "$TREE/apk/x86_64/APKINDEX.tar.gz" && \
   pkg_sign_pacman_repo_db "$TREE/pacman" && \
   pkg_sign_publish_keys "$TREE" && \
   pkg_write_index_html "$TREE" "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_GPG_FPR" "$PKG_SIGN_APK_PUBLIC_REL" && \
   pkg_write_sha256sums "$TREE"; then
  ok "APT/RPM/APK/pacman indices and keys signed; index.html/SHA256SUMS written"
else
  fail "repository signing/index assembly failed"
  summary
  exit 1
fi

RELS=("${REL[deb]}" "${REL[rpm]}" "${REL[apk]}" "${REL[pacman]}" "$PACMAN_SIG_REL")
if pkg_validate_tree "$TREE" "$VERSION" stable "${RELS[@]}"; then
  ok "signed tree passes pkg_validate_tree and SHA256SUMS"
else
  fail "signed tree validation failed"
fi
if pkg_sign_verify_tree "$TREE" "$VERSION" stable; then
  ok "signed tree passes pkg_sign_verify_tree"
else
  fail "signed tree signature verification failed"
fi

# ---------- serve tree over local HTTP ----------
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("0.0.0.0",0)); print(s.getsockname()[1]); s.close()')
HTTP_IMAGE="${PACKAGE_SIGNING_TEST_HTTP_IMAGE:-python:3.12-slim}"
HTTP_NAME="gpg7-http-$$-${RANDOM}"
if ! HTTP_CID=$("$DOCKER_BIN" run -d --rm --name "$HTTP_NAME" --entrypoint python3 \
  -v "$WWW:$WWW:ro" "$HTTP_IMAGE" -m http.server "$PORT" --bind 0.0.0.0 \
  --directory "$WWW" 2>"$WORK/http-start.err"); then
  fail "could not start HTTP repository container: $(tail -n 3 "$WORK/http-start.err" | tr '\n' ' ')"
  summary
  exit 1
fi
HOST_IP=$("$DOCKER_BIN" inspect "$HTTP_CID" \
  --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null || true)
ready=0
for _ in $(seq 1 50); do
  if [ -n "$HOST_IP" ] && "$DOCKER_BIN" exec "$HTTP_CID" python3 -c \
       "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$PORT/good/index.html', timeout=2).read()" \
       >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.2
done
if [ "$ready" = "1" ]; then
  ok "local HTTP repository served by temporary container on port $PORT"
else
  fail "local HTTP repository did not become ready (ip=${HOST_IP:-none})"
  summary
  exit 1
fi
GOOD_URL="http://${HOST_IP}:${PORT}/good"

# ---------- positive installs in clean containers ----------
for fmt in deb rpm apk pacman; do
  if pkg_smoke_signed_repo "$fmt" "$VERSION" stable "$GOOD_URL" "$TREE/keys" \
       >"$WORK/pos-$fmt.out" 2>"$WORK/pos-$fmt.err"; then
    ok "signed repo install accepted in clean container: $fmt"
  else
    fail "signed repo install failed for $fmt: $(tail -n 4 "$WORK/pos-$fmt.err" 2>/dev/null | tr '\n' ' ')"
  fi
done

# ---------- negative cases: clean container must refuse ----------
expect_rejected() { # expect_rejected <desc> <format> <url_base> <keys_dir> <logname>
  local desc="$1" fmt="$2" url="$3" keys="$4" log="$WORK/$5"
  if pkg_smoke_signed_repo "$fmt" "$VERSION" stable "$url" "$keys" \
       >"$log.out" 2>"$log.err"; then
    fail "$desc: install unexpectedly succeeded"
  else
    if [ -s "$log.err" ]; then
      ok "$desc: refused"
    else
      fail "$desc: failed without client output"
    fi
  fi
}

# 1. unsigned index (APK index without its RSA signature)
NEG_UNSIGNED="$WWW/neg-unsigned-index"
cp -a "$TREE" "$NEG_UNSIGNED"
cp "$UNSIGNED_APK_INDEX" "$NEG_UNSIGNED/apk/x86_64/APKINDEX.tar.gz"
expect_rejected "negative unsigned APK index" apk \
  "http://${HOST_IP}:${PORT}/neg-unsigned-index" "$TREE/keys" "neg-unsigned"

# 2. tampered index signature (RPM repomd signature flipped)
NEG_TAMPER="$WWW/neg-tampered-rsig"
cp -a "$TREE" "$NEG_TAMPER"
python3 - "$NEG_TAMPER/rpm/repodata/repomd.xml.asc" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
if not b:
    raise SystemExit("empty signature file")
b[len(b) // 2] ^= 0x01
open(p, "wb").write(bytes(b))
PY
expect_rejected "negative tampered RPM signature" rpm \
  "http://${HOST_IP}:${PORT}/neg-tampered-rsig" "$TREE/keys" "neg-tampered"

# 3. swapped package (APT package changed after signed index)
NEG_SWAP="$WWW/neg-swapped-package"
cp -a "$TREE" "$NEG_SWAP"
printf 'tampered package bytes\n' >>"$NEG_SWAP/${REL[deb]}"
expect_rejected "negative swapped APT package" deb \
  "http://${HOST_IP}:${PORT}/neg-swapped-package" "$TREE/keys" "neg-swapped"

# 4. missing active key (wrong GPG public key under the active filename)
WRONG_GNUPG="$WORK/wrong-gnupg"
mkdir -p "$WRONG_GNUPG"
chmod 700 "$WRONG_GNUPG"
WRONG_KEYS="$WORK/wrong-keys"
mkdir -p "$WRONG_KEYS"
(umask 077; openssl rand -hex 12 >"$WORK/wrong-pass")
if gpg --batch --no-tty --homedir "$WRONG_GNUPG" \
     --pinentry-mode loopback --passphrase-file "$WORK/wrong-pass" \
     --quick-generate-key 'Wrong Signing Key <wrong@example.invalid>' rsa2048 sign 0 \
     >/dev/null 2>&1; then
  wrong_fpr=$(gpg --batch --no-tty --homedir "$WRONG_GNUPG" --with-colons \
    --list-secret-keys 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
  if [ -n "$wrong_fpr" ] && gpg --batch --no-tty --homedir "$WRONG_GNUPG" \
       --armor --export "$wrong_fpr" \
       >"$WRONG_KEYS/$(basename -- "$PKG_SIGN_GPG_PUBLIC_REL")" 2>/dev/null; then
    cp "$PKG_SIGN_APK_PUBLIC_FILE" "$WRONG_KEYS/$(basename -- "$PKG_SIGN_APK_PUBLIC_REL")"
    expect_rejected "negative missing active signing key (pacman)" pacman \
      "$GOOD_URL" "$WRONG_KEYS" "neg-missing-key"
  else
    fail "could not export wrong GPG public key for negative test"
  fi
else
  fail "could not generate wrong GPG key for negative test"
fi
gpgconf --homedir "$WRONG_GNUPG" --kill all >/dev/null 2>&1 || true

# 5. raw nfpm APK filename (without canonical name) is not found by apk
NEG_RAW_APK="$WWW/neg-raw-apk-name"
cp -a "$TREE" "$NEG_RAW_APK"
mv "$NEG_RAW_APK/${REL[apk]}" "$NEG_RAW_APK/apk/x86_64/$raw_apk_basename"
expect_rejected "negative raw nfpm APK filename not served (canonical required)" apk \
  "http://${HOST_IP}:${PORT}/neg-raw-apk-name" "$TREE/keys" "neg-raw-apk-name"

summary
