#!/bin/bash
# ============================================================
# pipeline-package-signing.test.sh — contract of
# executor/scripts/lib/pipeline-package-signing.sh.
#
# Generates ephemeral GPG and RSA APK keys in a temp dir (never reads
# ~/.config/nervature-release-secrets), encodes them in the four
# PIPELINE_PACKAGE_* env vars and exercises init/cleanup, nfpm env export,
# APT/RPM/APK/pacman signing and verification, tree verification and public
# key publication with real gpg/openssl/ar/tar/gzip/python3 (wrapped to log
# argv so no secret can leak through argv/stdout/stderr).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$HERE/../scripts/lib/pipeline-package-signing.sh"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

if [ ! -f "$LIB" ]; then
  printf 'FAIL - %s missing\n' "$LIB"
  exit 1
fi

BASH_BIN=$(command -v bash)
REAL_GPG=$(command -v gpg)
REAL_OPENSSL=$(command -v openssl)
REAL_AR=$(command -v ar)
REAL_TAR=$(command -v tar)
REAL_GZIP=$(command -v gzip)
REAL_PYTHON3=$(command -v python3)
REAL_SHA256SUM=$(command -v sha256sum)
REAL_GPGCONF=$(command -v gpgconf)
TIMEOUT_BIN=$(command -v timeout)

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-package-signing-test.XXXXXX")
chmod 700 "$STATE"
export TEST_STATE="$STATE"

cleanup_state() {
  if [ -n "${GEN_GNUPGHOME:-}" ] && [ -d "$GEN_GNUPGHOME" ]; then
    "$REAL_GPGCONF" --homedir "$GEN_GNUPGHOME" --kill all >/dev/null 2>&1 || true
  fi
  if [ -n "${LIB_GNUPG_DIR:-}" ] && [ -d "$LIB_GNUPG_DIR" ]; then
    "$REAL_GPGCONF" --homedir "$LIB_GNUPG_DIR" --kill all >/dev/null 2>&1 || true
  fi
  rm -rf -- "$STATE"
}
trap cleanup_state EXIT

# ---------- ephemeral keys (independent of production secrets) ----------
GEN_GNUPGHOME="$STATE/gen-gnupg"
mkdir -p "$GEN_GNUPGHOME"
chmod 700 "$GEN_GNUPGHOME"
GPG_PASS=$("$REAL_OPENSSL" rand -hex 16)
APK_PASS=$("$REAL_OPENSSL" rand -hex 16)
(umask 077; printf '%s' "$GPG_PASS" >"$STATE/gpg-pass")
(umask 077; printf '%s' "$APK_PASS" >"$STATE/apk-pass")

"$REAL_GPG" --batch --no-tty --homedir "$GEN_GNUPGHOME" \
  --pinentry-mode loopback --passphrase-file "$STATE/gpg-pass" \
  --quick-generate-key 'Test Release Signing <test@example.invalid>' rsa2048 sign 0 >/dev/null 2>&1
FPR=$("$REAL_GPG" --batch --no-tty --homedir "$GEN_GNUPGHOME" \
  --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
if [ -z "$FPR" ]; then
  printf 'FAIL - could not generate ephemeral GPG key\n'
  exit 1
fi
"$REAL_GPG" --batch --no-tty --homedir "$GEN_GNUPGHOME" \
  --pinentry-mode loopback --passphrase-file "$STATE/gpg-pass" \
  --export-secret-keys --armor "$FPR" >"$STATE/gpg-private.asc" 2>/dev/null
"$REAL_GPGCONF" --homedir "$GEN_GNUPGHOME" --kill all >/dev/null 2>&1 || true

"$REAL_OPENSSL" genrsa -traditional -aes256 -passout "file:$STATE/apk-pass" \
  -out "$STATE/apk-private.rsa" 2048 >/dev/null 2>&1
"$REAL_OPENSSL" rsa -in "$STATE/apk-private.rsa" -passin "file:$STATE/apk-pass" \
  -pubout -out "$STATE/apk-public.rsa.pub" >/dev/null 2>&1
chmod 600 "$STATE/gpg-private.asc" "$STATE/apk-private.rsa"

GPG_B64=$(base64 <"$STATE/gpg-private.asc" | tr -d '\n')
APK_B64=$(base64 <"$STATE/apk-private.rsa" | tr -d '\n')
EXPECTED_KEYID=$(printf '%s' "$FPR" | tr 'A-F' 'a-f' | cut -c25-40)
EXPECTED_APK_ID=$("$REAL_OPENSSL" pkey -pubin -in "$STATE/apk-public.rsa.pub" -outform DER 2>/dev/null \
  | "$REAL_SHA256SUM" | awk '{print $1}' | cut -c1-16)

# ---------- argv-logging tool wrappers (overrides of the library) ----------
mkdir -p "$STATE/bin"
make_wrapper() { # make_wrapper <name> <real-binary>
  local name="$1" real="$2"
  cat >"$STATE/bin/$name" <<EOF
#!/bin/bash
set -u
state="\${TEST_STATE:?}"
{
  printf 'tool=$name'
  printf ' %s' "\$@"
  printf '\n'
} >> "\$state/tool-argv.log"
exec "$real" "\$@"
EOF
  chmod +x "$STATE/bin/$name"
}
make_wrapper gpg "$REAL_GPG"
make_wrapper openssl "$REAL_OPENSSL"
make_wrapper ar "$REAL_AR"
make_wrapper tar "$REAL_TAR"
make_wrapper gzip "$REAL_GZIP"
make_wrapper python3 "$REAL_PYTHON3"
export PIPELINE_GPG="$STATE/bin/gpg"
export PIPELINE_OPENSSL="$STATE/bin/openssl"
export PIPELINE_AR="$STATE/bin/ar"
export PIPELINE_TAR="$STATE/bin/tar"
export PIPELINE_GZIP="$STATE/bin/gzip"
export PIPELINE_PYTHON3="$STATE/bin/python3"

# shellcheck source=/dev/null
. "$LIB"

# ---------- harness helpers ----------
LAST_RC=0
LAST_OUT="$STATE/last-out"
LAST_ERR="$STATE/last-err"
: >"$STATE/all-output.log"
: >"$STATE/tool-argv.log"

run_call() {
  : >"$LAST_OUT"
  : >"$LAST_ERR"
  set +e
  "$@" >"$LAST_OUT" 2>"$LAST_ERR"
  LAST_RC=$?
  set -e
  cat "$LAST_OUT" "$LAST_ERR" >>"$STATE/all-output.log"
}
run_init_case() { # run_init_case <workdir> [VAR=VAL...]
  local wd="$1"; shift
  : >"$LAST_OUT"
  : >"$LAST_ERR"
  set +e
  "$TIMEOUT_BIN" 30 "$BASH_BIN" -c '
    lib=$1; wd=$2; shift 2
    unset PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
      PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE
    for assignment in "$@"; do
      export "$assignment"
    done
    . "$lib"
    pkg_sign_init "$wd"
  ' _ "$LIB" "$wd" "$@" >"$LAST_OUT" 2>"$LAST_ERR"
  LAST_RC=$?
  set -e
  cat "$LAST_OUT" "$LAST_ERR" >>"$STATE/all-output.log"
}
expect_rc() { # expect_rc <desc> <wanted>
  if [ "$LAST_RC" = "$2" ]; then ok "$1: exit $2"; else fail "$1: exit $LAST_RC (wanted $2)"; fi
}
expect_nonzero() {
  if [ "$LAST_RC" -ne 0 ]; then ok "$1: rejected (exit $LAST_RC)"; else fail "$1: unexpectedly accepted"; fi
}
expect_stdout_empty() {
  if [ -s "$LAST_OUT" ]; then fail "$1: stdout not empty"; else ok "$1: stdout empty"; fi
}
expect_stderr_empty() {
  if [ -s "$LAST_ERR" ]; then fail "$1: stderr not empty"; else ok "$1: stderr empty"; fi
}
expect_named_failure() { # expect_named_failure <desc>
  if [ "$LAST_RC" = "1" ] && [ -s "$LAST_ERR" ] && grep -Fq 'package-sign' "$LAST_ERR"; then
    ok "$1: exit 1 named failure"
  else
    fail "$1: exit $LAST_RC or unnamed stderr"
  fi
}
expect_file() { # expect_file <desc> <path>
  if [ -s "$2" ]; then ok "$1"; else fail "$1: missing/empty $2"; fi
}
expect_workdir_clean() { # expect_workdir_clean <desc> <workdir>
  if [ ! -e "$2" ] || [ -z "$(find "$2" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    ok "$1: no files left in workdir"
  else
    fail "$1: workdir has leftover files"
  fi
}
expect_not_contains() { # expect_not_contains <desc> <literal> <file>
  if grep -Fq -- "$2" "$3"; then fail "$1"; else ok "$1"; fi
}
tamper_byte() { # tamper_byte <file>
  "$REAL_PYTHON3" -c '
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
if not b:
    raise SystemExit("empty file")
b[len(b) // 2] ^= 0x01
open(p, "wb").write(bytes(b))
' "$1"
}

ENV_NAMES=(PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
  PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE)
ENV_VALUES=("$GPG_B64" "$GPG_PASS" "$APK_B64" "$APK_PASS")

# ---------- 1. env absent / whitespace -> 64, workdir untouched ----------
WD="$STATE/init-missing-all"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD"
expect_rc "init missing all env" 64
expect_workdir_clean "init missing all env" "$WD"

for skip in 0 1 2 3; do
  WD="$STATE/init-missing-$skip"
  mkdir -p "$WD"; chmod 700 "$WD"
  args=()
  for i in 0 1 2 3; do
    [ "$i" = "$skip" ] && continue
    args+=("${ENV_NAMES[$i]}=${ENV_VALUES[$i]}")
  done
  run_init_case "$WD" "${args[@]}"
  expect_rc "init missing ${ENV_NAMES[$skip]}" 64
  expect_workdir_clean "init missing ${ENV_NAMES[$skip]}" "$WD"
done

WD="$STATE/init-whitespace"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$GPG_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=   " \
  "PIPELINE_PACKAGE_APK_KEY_B64=$APK_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$APK_PASS"
expect_rc "init whitespace-only env" 64
expect_workdir_clean "init whitespace-only env" "$WD"

# ---------- 2. invalid base64 / wrong key / wrong passphrase -> 1 named ---
BAD_B64='***not-base64***'
WD="$STATE/init-bad-gpg-b64"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$BAD_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=$GPG_PASS" \
  "PIPELINE_PACKAGE_APK_KEY_B64=$APK_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$APK_PASS"
expect_named_failure "init invalid GPG base64"
expect_workdir_clean "init invalid GPG base64" "$WD"

WD="$STATE/init-bad-apk-b64"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$GPG_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=$GPG_PASS" \
  "PIPELINE_PACKAGE_APK_KEY_B64=$BAD_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$APK_PASS"
expect_named_failure "init invalid APK base64"
expect_workdir_clean "init invalid APK base64" "$WD"

BAD_GPG_KEY_B64=$(printf 'not an openpgp private key\n' | base64 | tr -d '\n')
WD="$STATE/init-bad-gpg-key"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$BAD_GPG_KEY_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=$GPG_PASS" \
  "PIPELINE_PACKAGE_APK_KEY_B64=$APK_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$APK_PASS"
expect_named_failure "init invalid GPG key"
expect_workdir_clean "init invalid GPG key" "$WD"

BAD_APK_KEY_B64=$(printf 'not an rsa private key\n' | base64 | tr -d '\n')
WD="$STATE/init-bad-apk-key"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$GPG_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=$GPG_PASS" \
  "PIPELINE_PACKAGE_APK_KEY_B64=$BAD_APK_KEY_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$APK_PASS"
expect_named_failure "init invalid APK key"
expect_workdir_clean "init invalid APK key" "$WD"

WRONG_PASS="wrong-passphrase-00000000"
WD="$STATE/init-wrong-gpg-pass"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$GPG_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=$WRONG_PASS" \
  "PIPELINE_PACKAGE_APK_KEY_B64=$APK_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$APK_PASS"
expect_named_failure "init wrong GPG passphrase"
expect_workdir_clean "init wrong GPG passphrase" "$WD"

WD="$STATE/init-wrong-apk-pass"
mkdir -p "$WD"; chmod 700 "$WD"
run_init_case "$WD" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$GPG_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=$GPG_PASS" \
  "PIPELINE_PACKAGE_APK_KEY_B64=$APK_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$WRONG_PASS"
expect_named_failure "init wrong APK passphrase"
expect_workdir_clean "init wrong APK passphrase" "$WD"

# ---------- 3. init success: modes, names, exports ------------------------
WORKDIR="$STATE/secrets-workdir"
mkdir -p "$WORKDIR"; chmod 700 "$WORKDIR"
export PIPELINE_PACKAGE_GPG_KEY_B64="$GPG_B64"
export PIPELINE_PACKAGE_GPG_PASSPHRASE="$GPG_PASS"
export PIPELINE_PACKAGE_APK_KEY_B64="$APK_B64"
export PIPELINE_PACKAGE_APK_PASSPHRASE="$APK_PASS"

run_call pkg_sign_init "$WORKDIR"
expect_rc "init success" 0
expect_stdout_empty "init success"
expect_stderr_empty "init success"

if [ "${PKG_SIGN_WORKDIR:-}" = "$(cd "$WORKDIR" && pwd)" ]; then
  ok "init exports PKG_SIGN_WORKDIR"
else
  fail "init PKG_SIGN_WORKDIR unexpected"
fi
if [ "${PKG_SIGN_GPG_FPR:-}" = "$FPR" ]; then
  ok "init exports GPG fingerprint"
else
  fail "init GPG fingerprint mismatch"
fi
if [ "${PKG_SIGN_GPG_KEYID:-}" = "$EXPECTED_KEYID" ] && [[ "${PKG_SIGN_GPG_KEYID:-}" =~ ^[0-9a-f]{16}$ ]]; then
  ok "init exports lowercase 16-hex GPG keyid"
else
  fail "init GPG keyid mismatch"
fi
if [ "${PKG_SIGN_APK_ID:-}" = "$EXPECTED_APK_ID" ] && [[ "${PKG_SIGN_APK_ID:-}" =~ ^[0-9a-f]{16}$ ]]; then
  ok "init exports APK public id (sha256 SPKI DER prefix)"
else
  fail "init APK id mismatch"
fi
if [ "${PKG_SIGN_GPG_PUBLIC_REL:-}" = "keys/nervature-${EXPECTED_KEYID}.asc" ]; then
  ok "init GPG public rel name"
else
  fail "init GPG public rel name mismatch"
fi
if [ "${PKG_SIGN_APK_PUBLIC_REL:-}" = "keys/nervature-apk-${EXPECTED_APK_ID}.rsa.pub" ]; then
  ok "init APK public rel name"
else
  fail "init APK public rel name mismatch"
fi
if [ "${PKG_SIGN_APK_KEY_NAME:-}" = "nervature-apk-${EXPECTED_APK_ID}.rsa.pub" ] && \
   [ "${PKG_SIGN_APK_KEY_NAME:-}" = "$(basename -- "${PKG_SIGN_APK_PUBLIC_REL:-}")" ]; then
  ok "init PKG_SIGN_APK_KEY_NAME equals public rel basename"
else
  fail "init PKG_SIGN_APK_KEY_NAME mismatch"
fi

expect_file "init GPG key file" "${PKG_SIGN_GPG_KEY_FILE:-}"
expect_file "init APK key file" "${PKG_SIGN_APK_KEY_FILE:-}"
expect_file "init GPG public file" "${PKG_SIGN_GPG_PUBLIC_FILE:-}"
expect_file "init APK public file" "${PKG_SIGN_APK_PUBLIC_FILE:-}"
if [ -d "${PKG_SIGN_PUBLIC_DIR:-}" ] && \
   [ -f "${PKG_SIGN_PUBLIC_DIR:-}/$(basename -- "${PKG_SIGN_GPG_PUBLIC_REL:-}")" ] && \
   [ -f "${PKG_SIGN_PUBLIC_DIR:-}/$(basename -- "${PKG_SIGN_APK_PUBLIC_REL:-}")" ]; then
  ok "init public dir holds both active public keys"
else
  fail "init public dir missing active keys"
fi
if [ "$(stat -c %a "${PKG_SIGN_GPG_KEY_FILE:-/nonexistent}")" = "600" ]; then
  ok "init GPG private file mode 600"
else
  fail "init GPG private file mode not 600"
fi
if [ "$(stat -c %a "${PKG_SIGN_APK_KEY_FILE:-/nonexistent}")" = "600" ]; then
  ok "init APK private file mode 600"
else
  fail "init APK private file mode not 600"
fi
if [ "$(stat -c %a "${PKG_SIGN_WORKDIR:-/nonexistent}/gnupg")" = "700" ]; then
  ok "init gnupg dir mode 700"
else
  fail "init gnupg dir mode not 700"
fi
find "$PKG_SIGN_WORKDIR" -maxdepth 1 -type f >"$STATE/workdir-files.list"
secret_files=$(wc -l <"$STATE/workdir-files.list")
secret_modes_ok=1
while IFS= read -r f; do
  [ "$(stat -c %a "$f")" = "600" ] || secret_modes_ok=0
done <"$STATE/workdir-files.list"
if [ "$secret_files" = "4" ] && [ "$secret_modes_ok" = "1" ]; then
  ok "init all 4 workdir secret files mode 600"
else
  fail "init workdir secret files (count=$secret_files modes_ok=$secret_modes_ok)"
fi
if grep -Fq -- '-----BEGIN PGP PUBLIC KEY BLOCK-----' "${PKG_SIGN_GPG_PUBLIC_FILE:-/nonexistent}" && \
   grep -Fq -- '-----BEGIN PUBLIC KEY-----' "${PKG_SIGN_APK_PUBLIC_FILE:-/nonexistent}"; then
  ok "init exports valid public key headers"
else
  fail "init public key files malformed"
fi

run_call pkg_sign_export_nfpm_env
expect_rc "export nfpm env" 0
expect_stdout_empty "export nfpm env"
expect_stderr_empty "export nfpm env"
if [ "${NFPM_SIGN_KEY_FILE:-}" = "${PKG_SIGN_GPG_KEY_FILE:-}" ] && \
   [ "${NFPM_APK_KEY_FILE:-}" = "${PKG_SIGN_APK_KEY_FILE:-}" ] && \
   [ "${NFPM_PASSPHRASE:-}" = "$GPG_PASS" ] && \
   [ "${NFPM_APK_PASSPHRASE:-}" = "$APK_PASS" ]; then
  ok "export nfpm env exports key files and passphrases silently"
else
  fail "export nfpm env values mismatch"
fi

LIB_GNUPG_DIR="$PKG_SIGN_WORKDIR/gnupg"

# ---------- 4. APT Release signing + tamper negatives ---------------------
APT_UNIT="$STATE/apt-unit"
mkdir -p "$APT_UNIT"
printf 'Origin: nervature\nSuite: stable\n' >"$APT_UNIT/Release"
run_call pkg_sign_apt_release "$APT_UNIT/Release"
expect_rc "apt sign" 0
expect_stdout_empty "apt sign"
expect_file "apt InRelease created" "$APT_UNIT/InRelease"
expect_file "apt Release.gpg created" "$APT_UNIT/Release.gpg"
run_call pkg_sign_verify_detached "$APT_UNIT/Release" "$APT_UNIT/Release.gpg"
expect_rc "apt Release.gpg verifies" 0
expect_stdout_empty "apt Release.gpg verifies"
run_call "$REAL_GPG" --batch --no-tty --homedir "$LIB_GNUPG_DIR" --verify "$APT_UNIT/InRelease"
expect_rc "apt InRelease verifies clearsigned" 0

cp -a "$APT_UNIT" "$STATE/apt-tamper-payload"
tamper_byte "$STATE/apt-tamper-payload/Release"
run_call pkg_sign_verify_detached "$STATE/apt-tamper-payload/Release" "$STATE/apt-tamper-payload/Release.gpg"
expect_rc "apt tampered Release rejected" 1

cp -a "$APT_UNIT" "$STATE/apt-tamper-sig"
tamper_byte "$STATE/apt-tamper-sig/Release.gpg"
run_call pkg_sign_verify_detached "$STATE/apt-tamper-sig/Release" "$STATE/apt-tamper-sig/Release.gpg"
expect_rc "apt tampered Release.gpg rejected" 1

cp -a "$APT_UNIT" "$STATE/apt-tamper-inrelease"
tamper_byte "$STATE/apt-tamper-inrelease/InRelease"
run_call "$REAL_GPG" --batch --no-tty --homedir "$LIB_GNUPG_DIR" --verify "$STATE/apt-tamper-inrelease/InRelease"
expect_nonzero "apt tampered InRelease rejected"

run_call pkg_sign_apt_release "$STATE/no-such-Release"
expect_named_failure "apt missing Release"

# ---------- 5. RPM repomd signing + tamper negatives ----------------------
RPM_UNIT="$STATE/rpm-unit/repodata"
mkdir -p "$RPM_UNIT"
printf '<repomd/>\n' >"$RPM_UNIT/repomd.xml"
run_call pkg_sign_rpm_repomd "$RPM_UNIT/repomd.xml"
expect_rc "rpm sign" 0
expect_stdout_empty "rpm sign"
expect_file "rpm repomd.xml.asc created" "$RPM_UNIT/repomd.xml.asc"
run_call pkg_sign_verify_detached "$RPM_UNIT/repomd.xml" "$RPM_UNIT/repomd.xml.asc"
expect_rc "rpm repomd signature verifies" 0

cp -a "$RPM_UNIT" "$STATE/rpm-tamper-payload"
tamper_byte "$STATE/rpm-tamper-payload/repomd.xml"
run_call pkg_sign_verify_detached "$STATE/rpm-tamper-payload/repomd.xml" "$STATE/rpm-tamper-payload/repomd.xml.asc"
expect_rc "rpm tampered repomd.xml rejected" 1

cp -a "$RPM_UNIT" "$STATE/rpm-tamper-sig"
tamper_byte "$STATE/rpm-tamper-sig/repomd.xml.asc"
run_call pkg_sign_verify_detached "$STATE/rpm-tamper-sig/repomd.xml" "$STATE/rpm-tamper-sig/repomd.xml.asc"
expect_rc "rpm tampered repomd.xml.asc rejected" 1

# ---------- 6. pacman package detached signature + tamper negatives -------
PKG_DIR="$STATE/pkg-unit"
mkdir -p "$PKG_DIR"
PKG_FILE="$PKG_DIR/nervature-1.0.0-1-x86_64.pkg.tar.zst"
printf 'fake package payload\n' >"$PKG_FILE"
run_call pkg_sign_pacman_package "$PKG_FILE"
expect_rc "pacman package sign" 0
expect_stdout_empty "pacman package sign"
expect_file "pacman package .sig created" "$PKG_FILE.sig"
if grep -Fq -- '-----BEGIN PGP SIGNATURE-----' "$PKG_FILE.sig"; then
  fail "pacman package .sig is binary detached (not armored)"
else
  ok "pacman package .sig is binary detached (not armored)"
fi
run_call pkg_sign_verify_detached "$PKG_FILE" "$PKG_FILE.sig"
expect_rc "pacman package .sig verifies" 0

cp -a "$PKG_DIR" "$STATE/pkg-tamper-payload"
tamper_byte "$STATE/pkg-tamper-payload/$(basename "$PKG_FILE")"
run_call pkg_sign_verify_detached \
  "$STATE/pkg-tamper-payload/$(basename "$PKG_FILE")" \
  "$STATE/pkg-tamper-payload/$(basename "$PKG_FILE").sig"
expect_rc "pacman tampered package rejected" 1

cp -a "$PKG_DIR" "$STATE/pkg-tamper-sig"
tamper_byte "$STATE/pkg-tamper-sig/$(basename "$PKG_FILE").sig"
run_call pkg_sign_verify_detached \
  "$STATE/pkg-tamper-sig/$(basename "$PKG_FILE")" \
  "$STATE/pkg-tamper-sig/$(basename "$PKG_FILE").sig"
expect_rc "pacman tampered package .sig rejected" 1

# ---------- 7. pacman repo db signing + regular copies + tamper negatives -
PAC_UNIT="$STATE/pacman-repo-unit"
mkdir -p "$PAC_UNIT"
printf 'db payload\n' >"$PAC_UNIT/nervature.db.tar.gz"
printf 'files payload\n' >"$PAC_UNIT/nervature.files.tar.gz"
run_call pkg_sign_pacman_repo_db "$PAC_UNIT"
expect_rc "pacman repo db sign" 0
expect_stdout_empty "pacman repo db sign"
for db in nervature.db.tar.gz nervature.files.tar.gz; do
  expect_file "pacman db .sig created: $db" "$PAC_UNIT/$db.sig"
  link_name="${db%.tar.gz}.sig"
  if [ -f "$PAC_UNIT/$link_name" ] && [ ! -L "$PAC_UNIT/$link_name" ] && \
     cmp -s "$PAC_UNIT/$db.sig" "$PAC_UNIT/$link_name"; then
    ok "pacman db signature regular copy $link_name matches $db.sig"
  else
    fail "pacman db signature regular copy $link_name missing/wrong/symlink"
  fi
  db_alias="${db%.tar.gz}"
  if [ -f "$PAC_UNIT/$db_alias" ] && [ ! -L "$PAC_UNIT/$db_alias" ] && \
     cmp -s "$PAC_UNIT/$db" "$PAC_UNIT/$db_alias"; then
    ok "pacman db regular copy $db_alias matches $db"
  else
    fail "pacman db regular copy $db_alias missing/wrong/symlink"
  fi
  run_call pkg_sign_verify_detached "$PAC_UNIT/$db" "$PAC_UNIT/$db.sig"
  expect_rc "pacman db signature verifies: $db" 0
done
if [ -z "$(find "$PAC_UNIT" -type l -print -quit)" ]; then
  ok "pacman repo unit has no symlinks"
else
  fail "pacman repo unit still has symlinks: $(find "$PAC_UNIT" -type l)"
fi

cp -a "$PAC_UNIT" "$STATE/pacman-tamper-db"
tamper_byte "$STATE/pacman-tamper-db/nervature.db.tar.gz"
run_call pkg_sign_verify_detached \
  "$STATE/pacman-tamper-db/nervature.db.tar.gz" \
  "$STATE/pacman-tamper-db/nervature.db.tar.gz.sig"
expect_rc "pacman tampered db rejected" 1

cp -a "$PAC_UNIT" "$STATE/pacman-tamper-db-sig"
tamper_byte "$STATE/pacman-tamper-db-sig/nervature.files.tar.gz.sig"
run_call pkg_sign_verify_detached \
  "$STATE/pacman-tamper-db-sig/nervature.files.tar.gz" \
  "$STATE/pacman-tamper-db-sig/nervature.files.tar.gz.sig"
expect_rc "pacman tampered db sig rejected" 1

PAC_MISSING="$STATE/pacman-missing"
mkdir -p "$PAC_MISSING"
printf 'db only\n' >"$PAC_MISSING/nervature.db.tar.gz"
run_call pkg_sign_pacman_repo_db "$PAC_MISSING"
expect_named_failure "pacman repo db missing files db"

# ---------- 8. deb _gpgorigin presence -------------------------------------
DEB_UNIT="$STATE/deb-unit"
mkdir -p "$DEB_UNIT/src"
printf '2.0\n' >"$DEB_UNIT/src/debian-binary"
printf 'origin signature\n' >"$DEB_UNIT/src/_gpgorigin"
printf 'data\n' >"$DEB_UNIT/src/data.tar.gz"
( cd "$DEB_UNIT/src" && "$REAL_AR" rcs "$DEB_UNIT/signed.deb" debian-binary _gpgorigin data.tar.gz )
run_call pkg_sign_verify_deb "$DEB_UNIT/signed.deb"
expect_rc "deb with _gpgorigin accepted" 0
expect_stdout_empty "deb with _gpgorigin accepted"

mkdir -p "$DEB_UNIT/unsigned-src"
printf '2.0\n' >"$DEB_UNIT/unsigned-src/debian-binary"
printf 'data\n' >"$DEB_UNIT/unsigned-src/data.tar.gz"
( cd "$DEB_UNIT/unsigned-src" && "$REAL_AR" rcs "$DEB_UNIT/unsigned.deb" debian-binary data.tar.gz )
run_call pkg_sign_verify_deb "$DEB_UNIT/unsigned.deb"
expect_rc "deb without _gpgorigin rejected" 1

run_call pkg_sign_verify_deb "$STATE/does-not-exist.deb"
expect_named_failure "deb missing file"

# ---------- 9. APK index signing (RSA/SHA1 format) + independent verify ----
APK_UNIT="$STATE/apk-unit"
mkdir -p "$APK_UNIT/src"
printf 'C:Q1test\nP:nervature\nV:1.14.0\n' >"$APK_UNIT/src/APKINDEX"
( cd "$APK_UNIT/src" && "$REAL_TAR" --format=ustar --owner=0 --group=0 --numeric-owner \
    -cf - APKINDEX | "$REAL_GZIP" -n -9 >"$APK_UNIT/APKINDEX.tar.gz" )
cp "$APK_UNIT/APKINDEX.tar.gz" "$STATE/apk-original.tar.gz"
APK_ORIGINAL_SIZE=$(stat -c %s "$STATE/apk-original.tar.gz")
run_call pkg_sign_apk_index "$APK_UNIT/APKINDEX.tar.gz"
expect_rc "apk index sign" 0
expect_stdout_empty "apk index sign"

APK_MEMBER=$("$REAL_PYTHON3" - "$APK_UNIT/APKINDEX.tar.gz" "$STATE/apk-extract.sig" "$STATE/apk-extract.idx" <<'PY'
import io, sys, tarfile, zlib
signed, sig_out, rem_out = sys.argv[1:4]
data = open(signed, "rb").read()
d = zlib.decompressobj(31)
first = d.decompress(data) + d.flush()
rem = d.unused_data
if not first or not rem:
    raise SystemExit("missing gzip member or remainder")
tf = tarfile.open(fileobj=io.BytesIO(first), mode="r:")
members = tf.getmembers()
if len(members) != 1:
    raise SystemExit("unexpected member count")
m = members[0]
if not m.isfile() or not m.name.startswith(".SIGN.RSA."):
    raise SystemExit("missing .SIGN.RSA.* member")
if m.uid != 0 or m.gid != 0:
    raise SystemExit("member owner is not 0")
sig = tf.extractfile(m).read()
expected_len = 512 + ((len(sig) + 511) // 512) * 512
if len(first) != expected_len:
    raise SystemExit("signature tar was not cut to 512 + multiple of 512")
open(sig_out, "wb").write(sig)
open(rem_out, "wb").write(rem)
sys.stdout.write(m.name)
PY
)
if [ "$APK_MEMBER" = ".SIGN.RSA.nervature-apk-${EXPECTED_APK_ID}.rsa.pub" ]; then
  ok "apk index signature member name"
else
  fail "apk index signature member name unexpected: $APK_MEMBER"
fi
if cmp -s "$STATE/apk-extract.idx" "$STATE/apk-original.tar.gz"; then
  ok "apk index remainder is original bytes"
else
  fail "apk index remainder changed"
fi
if [ "$(stat -c %s "$STATE/apk-extract.sig")" = "256" ]; then
  ok "apk RSA-2048 signature is 256 bytes"
else
  fail "apk signature size unexpected"
fi
if "$REAL_OPENSSL" dgst -sha1 -verify "${PKG_SIGN_APK_PUBLIC_FILE:-/nonexistent}" \
     -signature "$STATE/apk-extract.sig" "$STATE/apk-original.tar.gz" >/dev/null 2>&1; then
  ok "apk RSA/SHA1 signature verifies independently"
else
  fail "apk RSA/SHA1 signature failed independent verify"
fi
if [ "$(stat -c %s "$APK_UNIT/APKINDEX.tar.gz")" -gt "$APK_ORIGINAL_SIZE" ]; then
  ok "apk signed index is prefix + original"
else
  fail "apk signed index not larger than original"
fi
run_call pkg_sign_apk_index "$STATE/missing-APKINDEX.tar.gz"
expect_named_failure "apk index missing input"

# ---------- 10. publish keys (create + append-only preservation) -----------
FRESH_TREE="$STATE/keys-fresh"
mkdir -p "$FRESH_TREE"
run_call pkg_sign_publish_keys "$FRESH_TREE"
expect_rc "publish keys fresh tree" 0
expect_stdout_empty "publish keys fresh tree"
expect_file "publish keys writes GPG public" "$FRESH_TREE/${PKG_SIGN_GPG_PUBLIC_REL:-missing}"
expect_file "publish keys writes APK public" "$FRESH_TREE/${PKG_SIGN_APK_PUBLIC_REL:-missing}"
if cmp -s "$FRESH_TREE/$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_GPG_PUBLIC_FILE" && \
   cmp -s "$FRESH_TREE/$PKG_SIGN_APK_PUBLIC_REL" "$PKG_SIGN_APK_PUBLIC_FILE"; then
  ok "publish keys content matches active publics"
else
  fail "publish keys content mismatch"
fi

PRESERVE_TREE="$STATE/keys-preserve"
mkdir -p "$PRESERVE_TREE/keys"
printf 'old public key\n' >"$PRESERVE_TREE/keys/nervature-oldkey.asc"
cp "$PRESERVE_TREE/keys/nervature-oldkey.asc" "$STATE/old-key.snapshot"
run_call pkg_sign_publish_keys "$PRESERVE_TREE"
expect_rc "publish keys preserve existing" 0
if cmp -s "$PRESERVE_TREE/keys/nervature-oldkey.asc" "$STATE/old-key.snapshot"; then
  ok "publish keys preserves old key in keys/ (append-only)"
else
  fail "publish keys modified/removed old key"
fi
expect_file "publish keys adds active GPG key next to old" "$PRESERVE_TREE/${PKG_SIGN_GPG_PUBLIC_REL:-missing}"
expect_file "publish keys adds active APK key next to old" "$PRESERVE_TREE/${PKG_SIGN_APK_PUBLIC_REL:-missing}"

# ---------- 11. verify_tree stable + prerelease + negatives ----------------
TREE="$STATE/tree-stable"
mkdir -p "$TREE/apt/dists/stable/main/binary-amd64" \
  "$TREE/rpm/repodata" "$TREE/apk/x86_64" "$TREE/pacman" "$TREE/keys"
printf 'Origin: nervature\nSuite: stable\n' >"$TREE/apt/dists/stable/Release"
printf 'Archive: stable\n' >"$TREE/apt/dists/stable/main/binary-amd64/Release"
printf '<repomd/>\n' >"$TREE/rpm/repodata/repomd.xml"
cp "$STATE/apk-original.tar.gz" "$TREE/apk/x86_64/APKINDEX.tar.gz"
printf 'db content\n' >"$TREE/pacman/nervature.db.tar.gz"
printf 'files content\n' >"$TREE/pacman/nervature.files.tar.gz"
printf 'legacy old key\n' >"$TREE/keys/nervature-old.asc"

run_call pkg_sign_apt_release "$TREE/apt/dists/stable/Release"
expect_rc "stable tree apt top sign" 0
run_call pkg_sign_apt_release "$TREE/apt/dists/stable/main/binary-amd64/Release"
expect_rc "stable tree apt arch sign" 0
run_call pkg_sign_rpm_repomd "$TREE/rpm/repodata/repomd.xml"
expect_rc "stable tree rpm sign" 0
run_call pkg_sign_apk_index "$TREE/apk/x86_64/APKINDEX.tar.gz"
expect_rc "stable tree apk sign" 0
run_call pkg_sign_pacman_repo_db "$TREE/pacman"
expect_rc "stable tree pacman db sign" 0
run_call pkg_sign_publish_keys "$TREE"
expect_rc "stable tree publish keys" 0

run_call pkg_sign_verify_tree "$TREE" 1.14.0 stable
expect_rc "verify tree stable" 0
expect_stdout_empty "verify tree stable"
expect_stderr_empty "verify tree stable"
if [ -z "$(find "$TREE/pacman" -type l -print -quit)" ] && \
   [ -f "$TREE/pacman/nervature.db" ] && [ ! -L "$TREE/pacman/nervature.db" ] && \
   [ -f "$TREE/pacman/nervature.db.sig" ] && [ ! -L "$TREE/pacman/nervature.db.sig" ] && \
   [ -f "$TREE/pacman/nervature.files" ] && [ ! -L "$TREE/pacman/nervature.files" ] && \
   [ -f "$TREE/pacman/nervature.files.sig" ] && [ ! -L "$TREE/pacman/nervature.files.sig" ] && \
   cmp -s "$TREE/pacman/nervature.db.tar.gz" "$TREE/pacman/nervature.db" && \
   cmp -s "$TREE/pacman/nervature.db.tar.gz.sig" "$TREE/pacman/nervature.db.sig" && \
   cmp -s "$TREE/pacman/nervature.files.tar.gz" "$TREE/pacman/nervature.files" && \
   cmp -s "$TREE/pacman/nervature.files.tar.gz.sig" "$TREE/pacman/nervature.files.sig"; then
  ok "stable tree pacman aliases are regular content-matching copies (no symlinks)"
else
  fail "stable tree pacman aliases missing/not regular/content mismatch"
fi
if cmp -s "$TREE/keys/nervature-old.asc" <(printf 'legacy old key\n'); then
  ok "verify_tree does not remove old keys"
else
  fail "verify_tree altered old keys"
fi

# prerelease layout fixture
PRE_TREE="$STATE/tree-prerelease"
PRE_VERSION="1.14.0-beta.1"
mkdir -p "$PRE_TREE/apt/prerelease/$PRE_VERSION/dists/$PRE_VERSION/main/binary-amd64" \
  "$PRE_TREE/rpm/prerelease/$PRE_VERSION/repodata" \
  "$PRE_TREE/apk/prerelease/$PRE_VERSION/x86_64" \
  "$PRE_TREE/pacman/prerelease/$PRE_VERSION"
printf 'Origin: nervature\nSuite: %s\n' "$PRE_VERSION" \
  >"$PRE_TREE/apt/prerelease/$PRE_VERSION/dists/$PRE_VERSION/Release"
printf 'Archive: %s\n' "$PRE_VERSION" \
  >"$PRE_TREE/apt/prerelease/$PRE_VERSION/dists/$PRE_VERSION/main/binary-amd64/Release"
printf '<repomd/>\n' >"$PRE_TREE/rpm/prerelease/$PRE_VERSION/repodata/repomd.xml"
cp "$STATE/apk-original.tar.gz" "$PRE_TREE/apk/prerelease/$PRE_VERSION/x86_64/APKINDEX.tar.gz"
printf 'pre db\n' >"$PRE_TREE/pacman/prerelease/$PRE_VERSION/nervature.db.tar.gz"
printf 'pre files\n' >"$PRE_TREE/pacman/prerelease/$PRE_VERSION/nervature.files.tar.gz"
run_call pkg_sign_apt_release "$PRE_TREE/apt/prerelease/$PRE_VERSION/dists/$PRE_VERSION/Release"
expect_rc "prerelease apt top sign" 0
run_call pkg_sign_apt_release "$PRE_TREE/apt/prerelease/$PRE_VERSION/dists/$PRE_VERSION/main/binary-amd64/Release"
expect_rc "prerelease apt arch sign" 0
run_call pkg_sign_rpm_repomd "$PRE_TREE/rpm/prerelease/$PRE_VERSION/repodata/repomd.xml"
expect_rc "prerelease rpm sign" 0
run_call pkg_sign_apk_index "$PRE_TREE/apk/prerelease/$PRE_VERSION/x86_64/APKINDEX.tar.gz"
expect_rc "prerelease apk sign" 0
run_call pkg_sign_pacman_repo_db "$PRE_TREE/pacman/prerelease/$PRE_VERSION"
expect_rc "prerelease pacman sign" 0
run_call pkg_sign_publish_keys "$PRE_TREE"
expect_rc "prerelease publish keys" 0
run_call pkg_sign_verify_tree "$PRE_TREE" "$PRE_VERSION" prerelease
expect_rc "verify tree prerelease" 0
expect_stdout_empty "verify tree prerelease"
expect_stderr_empty "verify tree prerelease"

verify_fail_case() { # verify_fail_case <desc> <tree>
  run_call pkg_sign_verify_tree "$2" 1.14.0 stable
  if [ "$LAST_RC" = "1" ] && [ -s "$LAST_ERR" ] && grep -Fq 'package-sign' "$LAST_ERR"; then
    ok "$1: rejected named"
  else
    fail "$1: exit $LAST_RC or unnamed stderr"
  fi
}

cp -a "$TREE" "$STATE/neg-apk-index-tampered"
tamper_byte "$STATE/neg-apk-index-tampered/apk/x86_64/APKINDEX.tar.gz"
verify_fail_case "verify tree tampered APK index" "$STATE/neg-apk-index-tampered"

cp -a "$TREE" "$STATE/neg-apk-key-tampered"
tamper_byte "$STATE/neg-apk-key-tampered/${PKG_SIGN_APK_PUBLIC_REL}"
verify_fail_case "verify tree tampered APK public key" "$STATE/neg-apk-key-tampered"

cp -a "$TREE" "$STATE/neg-gpg-key-tampered"
tamper_byte "$STATE/neg-gpg-key-tampered/${PKG_SIGN_GPG_PUBLIC_REL}"
verify_fail_case "verify tree tampered GPG public key" "$STATE/neg-gpg-key-tampered"

cp -a "$TREE" "$STATE/neg-apt-unsigned"
rm -f "$STATE/neg-apt-unsigned/apt/dists/stable/InRelease"
verify_fail_case "verify tree unsigned APT (missing InRelease)" "$STATE/neg-apt-unsigned"

cp -a "$TREE" "$STATE/neg-apt-sig-tampered"
tamper_byte "$STATE/neg-apt-sig-tampered/apt/dists/stable/Release.gpg"
verify_fail_case "verify tree tampered APT Release.gpg" "$STATE/neg-apt-sig-tampered"

cp -a "$TREE" "$STATE/neg-rpm-unsigned"
rm -f "$STATE/neg-rpm-unsigned/rpm/repodata/repomd.xml.asc"
verify_fail_case "verify tree unsigned RPM (missing repomd.xml.asc)" "$STATE/neg-rpm-unsigned"

cp -a "$TREE" "$STATE/neg-rpm-tampered"
tamper_byte "$STATE/neg-rpm-tampered/rpm/repodata/repomd.xml.asc"
verify_fail_case "verify tree tampered RPM repomd signature" "$STATE/neg-rpm-tampered"

cp -a "$TREE" "$STATE/neg-apk-unsigned"
cp "$STATE/apk-original.tar.gz" "$STATE/neg-apk-unsigned/apk/x86_64/APKINDEX.tar.gz"
verify_fail_case "verify tree unsigned APK index" "$STATE/neg-apk-unsigned"

cp -a "$TREE" "$STATE/neg-pacman-db-unsigned"
rm -f "$STATE/neg-pacman-db-unsigned/pacman/nervature.db.tar.gz.sig"
verify_fail_case "verify tree unsigned pacman db" "$STATE/neg-pacman-db-unsigned"

cp -a "$TREE" "$STATE/neg-pacman-link-missing"
rm -f "$STATE/neg-pacman-link-missing/pacman/nervature.files.sig"
verify_fail_case "verify tree missing pacman files.sig copy" "$STATE/neg-pacman-link-missing"

cp -a "$TREE" "$STATE/neg-pacman-symlink"
rm -f "$STATE/neg-pacman-symlink/pacman/nervature.files.sig"
ln -s nervature.files.tar.gz.sig "$STATE/neg-pacman-symlink/pacman/nervature.files.sig"
verify_fail_case "verify tree rejects pacman signature symlink" "$STATE/neg-pacman-symlink"

cp -a "$TREE" "$STATE/neg-pacman-db-copy-mismatch"
printf 'different content\n' >"$STATE/neg-pacman-db-copy-mismatch/pacman/nervature.db"
verify_fail_case "verify tree rejects pacman db copy content mismatch" "$STATE/neg-pacman-db-copy-mismatch"

cp -a "$TREE" "$STATE/neg-pacman-db-tampered"
tamper_byte "$STATE/neg-pacman-db-tampered/pacman/nervature.db.tar.gz.sig"
verify_fail_case "verify tree tampered pacman db signature" "$STATE/neg-pacman-db-tampered"

cp -a "$TREE" "$STATE/neg-keys-missing"
rm -f "$STATE/neg-keys-missing/${PKG_SIGN_GPG_PUBLIC_REL}"
verify_fail_case "verify tree missing active GPG public key" "$STATE/neg-keys-missing"

# ---------- 12. cleanup removes secrets/temp files -------------------------
WORKDIR_SAVED="$PKG_SIGN_WORKDIR"
GPG_KEY_SAVED="$PKG_SIGN_GPG_KEY_FILE"
APK_KEY_SAVED="$PKG_SIGN_APK_KEY_FILE"
PUBDIR_SAVED="$PKG_SIGN_PUBLIC_DIR"
GNUPG_SAVED="$PKG_SIGN_WORKDIR/gnupg"

run_call pkg_sign_cleanup
expect_rc "cleanup" 0
expect_stdout_empty "cleanup"
if [ ! -e "$GPG_KEY_SAVED" ] && [ ! -e "$APK_KEY_SAVED" ] && \
   [ ! -e "$GNUPG_SAVED" ] && [ ! -e "$PUBDIR_SAVED" ]; then
  ok "cleanup removes secret keys, gnupg and public temp dir"
else
  fail "cleanup left secrets/temp files"
fi
expect_workdir_clean "cleanup workdir empty/removed" "$WORKDIR_SAVED"
if [ -z "${PKG_SIGN_WORKDIR:-}" ] && [ -z "${PKG_SIGN_APK_KEY_FILE:-}" ] && \
   [ -z "${NFPM_PASSPHRASE:-}" ] && [ -z "${NFPM_APK_PASSPHRASE:-}" ]; then
  ok "cleanup unsets signing exports"
else
  fail "cleanup left signing exports set"
fi
if [ -z "$(find "$STATE" -name '*.pkg-sign*' -print -quit)" ]; then
  ok "cleanup leaves no library temp files"
else
  fail "library temp files left behind"
fi

# ---------- 13. no secret leak in stdout/stderr/argv -----------------------
LEAK_VALUES=("$GPG_PASS" "$APK_PASS" "$GPG_B64" "$APK_B64" \
  "$BAD_B64" "$BAD_GPG_KEY_B64" "$BAD_APK_KEY_B64" "$WRONG_PASS")
for value in "${LEAK_VALUES[@]}"; do
  if grep -Fq -- "$value" "$STATE/all-output.log" "$STATE/tool-argv.log" 2>/dev/null; then
    fail "secret value leaked into stdout/stderr/argv logs"
  else
    ok "no secret value in stdout/stderr/argv logs"
  fi
done
for marker in 'BEGIN PGP PRIVATE KEY BLOCK' 'BEGIN RSA PRIVATE KEY'; do
  if grep -Fq -- "$marker" "$STATE/all-output.log" "$STATE/tool-argv.log" 2>/dev/null; then
    fail "private key material leaked into logs"
  else
    ok "no private key material in logs"
  fi
done
for tool in gpg openssl ar tar gzip python3; do
  if grep -Fq "tool=$tool " "$STATE/tool-argv.log"; then
    ok "tool override used: $tool"
  else
    fail "tool override not used: $tool"
  fi
done

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
