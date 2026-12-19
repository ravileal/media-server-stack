#!/bin/bash
# ============================================================
# pipeline-package-prune.test.sh — contract of scripts/pipeline-package-prune.sh.
#
# Real local bare git repo as fake gh-pages remote (no network/push), fake
# distro index tools. Proves:
#   - old versions are removed from all 4 formats and prerelease dirs;
#   - only the latest published stable version remains (auto-discovered),
#     or explicit version + keep_previous keeps the immediate predecessor;
#   - indices are regenerated and SHA256SUMS verifies on the remote tree;
#   - a removed version referenced in use blocks the prune before any change;
#   - missing/empty/whitespace-only reference sources fail closed (no push);
#   - output lists removed versions/paths, backup/published commits;
#   - token never in argv/stdout/stderr; missing env exits 64.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-package-prune.sh"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-package-prune-test.XXXXXX")
REAL_GPG=$(command -v gpg)
REAL_OPENSSL=$(command -v openssl)
REAL_GPGCONF=$(command -v gpgconf)
REAL_SHA256SUM=$(command -v sha256sum)
GEN_GNUPGHOME="$STATE/gen-gnupg"
cleanup() {
  if [ -n "${GEN_GNUPGHOME:-}" ] && [ -d "$GEN_GNUPGHOME" ]; then
    "$REAL_GPGCONF" --homedir "$GEN_GNUPGHOME" --kill all >/dev/null 2>&1 || true
  fi
  rm -rf "$STATE"
}
trap cleanup EXIT

mkdir -p "$STATE/bin" "$STATE/tmp" "$STATE/seed" "$GEN_GNUPGHOME"
chmod 700 "$GEN_GNUPGHOME"
BARE="$STATE/remote.git"
SEED="$STATE/seed"
TOKEN="s3cr3t-package-prune-token"
URL_BASE="https://raw.githubusercontent.com/ravileal/nervature/gh-pages"
RAW_ROOT="https://raw.githubusercontent.com/ravileal/nervature"
export FAKE_STATE="$STATE"
export FAKE_BARE="$BARE"
export FAKE_RAW_ROOT="$RAW_ROOT"

# Ephemeral signing keys (never read production secrets)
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
  printf 'FAIL - could not generate ephemeral GPG key for prune test\n'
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
EXPECTED_GPG_PUB_REL="keys/nervature-${EXPECTED_KEYID}.asc"
EXPECTED_APK_PUB_REL="keys/nervature-apk-${EXPECTED_APK_ID}.rsa.pub"
SECRET_VARS=(PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
  PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE)
: >"$STATE/secret-leak.log"

cat >"$STATE/bin/gpg-wrap" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'tool=gpg'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/sign-tool-argv.log"
if [ "${FAKE_GPG_FAIL_CLEARSIGN:-0}" = "1" ]; then
  for arg in "$@"; do
    if [ "$arg" = "--clearsign" ]; then
      printf 'fake gpg: clearsign forced failure\n' >&2
      exit 1
    fi
  done
fi
exec /usr/bin/gpg "$@"
EOF
cat >"$STATE/bin/openssl-wrap" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'tool=openssl'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/sign-tool-argv.log"
if [ "${FAKE_OPENSSL_FAIL_SIGN:-0}" = "1" ]; then
  saw_dgst=0; saw_sign=0
  for arg in "$@"; do
    if [ "$arg" = "dgst" ]; then saw_dgst=1; fi
    if [ "$arg" = "-sign" ]; then saw_sign=1; fi
  done
  if [ "$saw_dgst" = "1" ] && [ "$saw_sign" = "1" ]; then
    printf 'fake openssl: dgst sign forced failure\n' >&2
    exit 1
  fi
fi
exec /usr/bin/openssl "$@"
EOF

cat >"$STATE/bin/dpkg-scanpackages" <<'EOF'
#!/bin/bash
pool=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--multiversion" ]; then pool="$arg"; fi
  prev="$arg"
done
[ -n "$pool" ] || exit 1
shopt -s nullglob
files=("$pool"/*.deb)
for f in $(printf '%s\n' "${files[@]}" | LC_ALL=C sort); do
  base=$(basename "$f")
  ver=$(printf '%s' "$base" | sed -n 's/^nervature_\(.*\)_amd64\.deb$/\1/p')
  printf 'Package: nervature\nVersion: %s\nFilename: %s\n' "$ver" "$f"
done
EOF

cat >"$STATE/bin/createrepo_c" <<'EOF'
#!/bin/bash
base="${1:?}"
mkdir -p "$base/repodata"
{
  printf '<repomd>\n'
  shopt -s nullglob
  for f in "$base"/packages/*.rpm; do
    basef=$(basename "$f")
    ver=$(printf '%s' "$basef" | sed -n 's/^nervature-\(.*\)-1\.x86_64\.rpm$/\1/p')
    printf '  <package version="%s">%s</package>\n' "$ver" "$basef"
  done
  printf '</repomd>\n'
} >"$base/repodata/repomd.xml"
EOF

cat >"$STATE/bin/apk" <<'EOF'
#!/bin/bash
if [ "${1:-}" != "index" ]; then exit 1; fi
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; fi
  prev="$arg"
done
[ -n "$out" ] || exit 1
mkdir -p "$(dirname "$out")"
{
  for f in "$@"; do
    case "$f" in
      *.apk)
        base=$(basename "$f")
        pkgver=$(printf '%s' "$base" | sed -n 's/^nervature-\(.*\)\.apk$/\1/p')
        ver=$(printf '%s' "$pkgver" | sed 's/-r[0-9][0-9]*$//; s/_/-/g')
        printf 'P:nervature\nV:%s\nF:%s\n' "$ver" "$base"
        ;;
    esac
  done
} >"$out"
EOF

cat >"$STATE/bin/repo-add" <<'EOF'
#!/bin/bash
db="${1:?}"
shift
{
  for f in "$@"; do
    case "$f" in
      *.pkg.tar.zst)
        base=$(basename "$f")
        ver=$(printf '%s' "$base" | sed -n 's/^nervature-\(.*\)-1-x86_64\.pkg\.tar\.zst$/\1/p')
        printf 'nervature-%s %s\n' "$ver" "$base"
        ;;
    esac
  done
} >"$db"
cp "$db" "nervature.files.tar.gz"
EOF

cat >"$STATE/bin/git-wrap" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/git-argv.log"
exec /usr/bin/git "$@"
EOF

cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
out=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift; out="$1" ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
printf '%s\n' "$url" >>"$state/curl-urls.log"
case "$url" in
  "$FAKE_RAW_ROOT"/*)
    rest="${url#"$FAKE_RAW_ROOT"/}"
    commit="${rest%%/*}"
    path="${rest#*/}"
    if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
      printf 'fake curl: URL not pinned to pushed commit: %s\n' "$url" >&2
      exit 22
    fi
    ;;
  *)
    printf 'fake curl: unexpected URL %s\n' "$url" >&2
    exit 22
    ;;
esac
if [ -n "${FAKE_CURL_FAIL_PATH:-}" ] && [[ "$path" == *"$FAKE_CURL_FAIL_PATH"* ]]; then
  printf 'fake curl: forced failure for %s\n' "$path" >&2
  exit 22
fi
if [ -z "$out" ]; then
  printf 'fake curl: missing -o\n' >&2
  exit 2
fi
if ! /usr/bin/git --git-dir="$FAKE_BARE" show "refs/heads/gh-pages:$path" >"$out" 2>/dev/null; then
  printf 'fake curl: 404 for %s\n' "$path" >&2
  exit 22
fi
if [ -n "${FAKE_CURL_CORRUPT_PATH:-}" ] && [[ "$path" == *"$FAKE_CURL_CORRUPT_PATH"* ]]; then
  printf 'corrupted\n' >>"$out"
fi
exit 0
EOF

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
call=$(grep -c '^argv' "$state/docker-argv.log" || true)
bundle="$state/docker-bundle-$call.tar"
cat >"$bundle"
members=$(tar -tf "$bundle" 2>/dev/null || true)
if [ -n "$members" ]; then
  printf 'stdin_ok=1\n' >>"$state/docker-stdin.log"
else
  printf 'stdin_ok=0\n' >>"$state/docker-stdin.log"
fi
printf '%s\n' "$members" >>"$state/docker-members.log"
mode="repo"
if printf '%s\n' "$members" | grep -Eq '^pkg/'; then
  mode="artifact"
fi
printf '%s\n' "$mode" >>"$state/docker-mode.log"
if printf '%s\n' "$members" | grep -Eq '^keys/nervature-[^/]+\.asc$' && \
   printf '%s\n' "$members" | grep -Eq '^keys/nervature-apk-[^/]+\.rsa\.pub$'; then
  printf 'keys_dir_ok=1\n' >>"$state/docker-keys.log"
else
  printf 'keys_dir_ok=0\n' >>"$state/docker-keys.log"
fi
if [ "${FAKE_DOCKER_FAIL:-0}" = "1" ]; then
  printf 'fake docker: smoke failed\n' >&2
  exit 1
fi
exit 0
EOF
chmod +x "$STATE/bin/"*

write_pacman_sig() { # write_pacman_sig <file>
  local file="$1"
  "$REAL_GPG" --batch --yes --no-tty --homedir "$GEN_GNUPGHOME" \
    --pinentry-mode loopback --passphrase-file "$STATE/gpg-pass" \
    --local-user "$FPR" --detach-sign --no-armor --output "${file}.sig" "$file" \
    >/dev/null 2>&1
}

write_artifact() { # write_artifact <root> <format> <version>
  local root="$1" fmt="$2" ver="$3"
  case "$fmt" in
    deb) mkdir -p "$root/apt/pool/main"; printf 'deb %s\n' "$ver" >"$root/apt/pool/main/nervature_${ver}_amd64.deb" ;;
    rpm) mkdir -p "$root/rpm/packages"; printf 'rpm %s\n' "$ver" >"$root/rpm/packages/nervature-${ver}-1.x86_64.rpm" ;;
    apk) mkdir -p "$root/apk/x86_64"; printf 'apk %s\n' "$ver" >"$root/apk/x86_64/nervature-${ver}-r1.apk" ;;
    pacman)
      mkdir -p "$root/pacman"
      printf 'pacman %s\n' "$ver" >"$root/pacman/nervature-${ver}-1-x86_64.pkg.tar.zst"
      write_pacman_sig "$root/pacman/nervature-${ver}-1-x86_64.pkg.tar.zst" || return 1
      ;;
  esac
}

write_prerelease() { # write_prerelease <root> <version>
  local root="$1" ver="$2" pkgver
  pkgver="${ver//-/_}"
  mkdir -p "$root/apt/prerelease/$ver/pool/main" \
    "$root/apt/prerelease/$ver/dists/$ver/main/binary-amd64" \
    "$root/rpm/prerelease/$ver/packages" "$root/rpm/prerelease/$ver/repodata" \
    "$root/apk/prerelease/$ver/x86_64" "$root/pacman/prerelease/$ver"
  printf 'pre deb %s\n' "$ver" >"$root/apt/prerelease/$ver/pool/main/nervature_${ver}_amd64.deb"
  printf 'Packages %s\n' "$ver" >"$root/apt/prerelease/$ver/dists/$ver/main/binary-amd64/Packages"
  printf 'Archive: %s\n' "$ver" >"$root/apt/prerelease/$ver/dists/$ver/Release"
  printf 'pre rpm %s\n' "$ver" >"$root/rpm/prerelease/$ver/packages/nervature-${ver}-1.x86_64.rpm"
  printf '<repomd>%s</repomd>\n' "$ver" >"$root/rpm/prerelease/$ver/repodata/repomd.xml"
  printf 'pre apk %s\n' "$ver" >"$root/apk/prerelease/$ver/x86_64/nervature-${pkgver}-r1.apk"
  printf 'APKINDEX %s\n' "$ver" >"$root/apk/prerelease/$ver/x86_64/APKINDEX.tar.gz"
  printf 'pre pacman %s\n' "$ver" >"$root/pacman/prerelease/$ver/nervature-${ver}-1-x86_64.pkg.tar.zst"
  write_pacman_sig "$root/pacman/prerelease/$ver/nervature-${ver}-1-x86_64.pkg.tar.zst" || return 1
  printf 'db %s\n' "$ver" >"$root/pacman/prerelease/$ver/nervature.db.tar.gz"
}

# ---------- seed fake gh-pages remote with three stable + one prerelease ----------
git init --bare -q "$BARE"
git init -q -b gh-pages "$SEED"
git -C "$SEED" config user.name "test"
git -C "$SEED" config user.email "test@example.invalid"
printf 'stable index page\n' >"$SEED/index.html"
for v in 1.14.0 1.14.1 1.14.2; do
  for fmt in deb rpm apk pacman; do write_artifact "$SEED" "$fmt" "$v"; done
done
write_prerelease "$SEED" "1.15.0-beta.1"
printf 'legacy flat apk 1.14.2\n' >"$SEED/apk/nervature_1.14.2_x86_64.apk"
mkdir -p "$SEED/apt/dists/stable/main/binary-amd64" "$SEED/rpm/repodata"
printf 'old Packages all versions\n' >"$SEED/apt/dists/stable/main/binary-amd64/Packages"
gzip -n -k -f "$SEED/apt/dists/stable/main/binary-amd64/Packages"
printf 'Archive: stable\n' >"$SEED/apt/dists/stable/main/binary-amd64/Release"
printf 'Origin: nervature\nSuite: stable\n' >"$SEED/apt/dists/stable/Release"
printf '<repomd>old</repomd>\n' >"$SEED/rpm/repodata/repomd.xml"
printf 'old APKINDEX\n' >"$SEED/apk/APKINDEX.tar.gz"
printf 'old pacman db\n' >"$SEED/pacman/nervature.db.tar.gz"
printf 'old pacman files\n' >"$SEED/pacman/nervature.files.tar.gz"
git -C "$SEED" add index.html apt rpm apk pacman
git -C "$SEED" -c commit.gpgsign=false commit -q -m "seed packages 1.14.0 1.14.1 1.14.2 + prerelease"
git -C "$SEED" remote add origin "$BARE"
git -C "$SEED" push -q origin gh-pages:gh-pages
OLD_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)

reset_remote() {
  git --git-dir="$BARE" update-ref refs/heads/gh-pages "$OLD_HEAD"
}
checkout_remote() {
  local dir="$1"
  rm -rf "$dir"; mkdir -p "$dir"
  git --git-dir="$BARE" archive refs/heads/gh-pages | tar -x -C "$dir"
}

OUT="$STATE/out"
ERR="$STATE/err"
RC=0
check_log_secret_leaks() {
  local f value marker
  for f in "$STATE/all-output.log" "$STATE/git-argv.log" \
           "$STATE/curl-urls.log" "$STATE/docker-argv.log" "$STATE/docker-mode.log" \
           "$STATE/docker-keys.log" "$STATE/sign-tool-argv.log"; do
    [ -f "$f" ] || continue
    for value in "$GPG_PASS" "$APK_PASS" "$GPG_B64" "$APK_B64"; do
      if grep -Fq -- "$value" "$f" 2>/dev/null; then
        printf 'secret value leaked in %s\n' "$(basename -- "$f")" >>"$STATE/secret-leak.log"
      fi
    done
    for marker in 'BEGIN PGP PRIVATE KEY BLOCK' 'BEGIN RSA PRIVATE KEY'; do
      if grep -Fq -- "$marker" "$f" 2>/dev/null; then
        printf 'private key material leaked in %s\n' "$(basename -- "$f")" >>"$STATE/secret-leak.log"
      fi
    done
  done
}
run_prune() { # run_prune <VAR=value>...
  : >"$STATE/git-argv.log"
  : >"$STATE/curl-urls.log"; : >"$STATE/docker-argv.log"
  : >"$STATE/docker-mode.log"; : >"$STATE/docker-keys.log"
  : >"$STATE/docker-stdin.log"; : >"$STATE/docker-members.log"
  : >"$STATE/sign-tool-argv.log"
  : >"$STATE/all-output.log"
  set +e
  (
    unset EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID GITHUB_TOKEN \
      PIPELINE_PACKAGE_PAGES_URL PIPELINE_PACKAGE_PAGES_BRANCH \
      PIPELINE_PACKAGE_URL_BASE PIPELINE_PACKAGE_CURL \
      PIPELINE_RELEASE_VERSION PIPELINE_RELEASE_COMMIT \
      PIPELINE_PACKAGE_KEEP_PREVIOUS PIPELINE_PACKAGE_REFERENCES_FILE \
      PIPELINE_PACKAGE_REFERENCE_FILES PIPELINE_PACKAGE_REFERENCES_CMD \
      PIPELINE_NAME PIPELINE_GIT PIPELINE_PACKAGE_TMP PIPELINE_SOURCE_TMP \
      PIPELINE_DPKG_SCANPACKAGES PIPELINE_CREATEREPO PIPELINE_APK \
      PIPELINE_REPO_ADD PIPELINE_GZIP PIPELINE_SHA256SUM \
      PIPELINE_GPG PIPELINE_OPENSSL PIPELINE_AR PIPELINE_TAR PIPELINE_PYTHON3 \
      PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
      PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE \
      NFPM_SIGN_KEY_FILE NFPM_APK_KEY_FILE NFPM_PASSPHRASE NFPM_APK_PASSPHRASE \
      PKG_SIGN_WORKDIR PKG_SIGN_GPG_KEY_FILE PKG_SIGN_APK_KEY_FILE GNUPGHOME \
      FAKE_CURL_FAIL_PATH FAKE_CURL_CORRUPT_PATH FAKE_DOCKER_FAIL \
      FAKE_GPG_FAIL_CLEARSIGN FAKE_OPENSSL_FAIL_SIGN \
      GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_TERMINAL_PROMPT
    export PIPELINE_GIT="$STATE/bin/git-wrap"
    export PIPELINE_PACKAGE_TMP="$STATE/tmp"
    export PIPELINE_PACKAGE_PAGES_URL="$BARE"
    export PIPELINE_PACKAGE_URL_BASE="$URL_BASE"
    export PIPELINE_PACKAGE_CURL="$STATE/bin/curl"
    export PIPELINE_PACKAGE_DOCKER="$STATE/bin/docker"
    export PIPELINE_DPKG_SCANPACKAGES="$STATE/bin/dpkg-scanpackages"
    export PIPELINE_CREATEREPO="$STATE/bin/createrepo_c"
    export PIPELINE_APK="$STATE/bin/apk"
    export PIPELINE_REPO_ADD="$STATE/bin/repo-add"
    export PIPELINE_GPG="$STATE/bin/gpg-wrap"
    export PIPELINE_OPENSSL="$STATE/bin/openssl-wrap"
    export PIPELINE_PACKAGE_GPG_KEY_B64="$GPG_B64"
    export PIPELINE_PACKAGE_GPG_PASSPHRASE="$GPG_PASS"
    export PIPELINE_PACKAGE_APK_KEY_B64="$APK_B64"
    export PIPELINE_PACKAGE_APK_PASSPHRASE="$APK_PASS"
    for assignment in "$@"; do export "$assignment"; done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$STATE/all-output.log"
  check_log_secret_leaks
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2)"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(head -c 200 "$OUT")" || ok "$1: stdout empty"; }
expect_json() {
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1; then ok "$desc"; else fail "$desc: $(cat "$OUT")"; fi
}
expect_no_token() {
  if grep -Fq -- "$TOKEN" "$STATE/all-output.log" "$STATE/git-argv.log" \
    "$STATE/curl-urls.log" "$STATE/docker-argv.log" "$STATE/sign-tool-argv.log"; then
    fail "$1: token leaked into argv/output"
  else
    ok "$1: token absent from argv/stdout/stderr"
  fi
}
expect_no_temp_left() { # expect_no_temp_left <desc>
  if [ -z "$(find "$STATE/tmp" -mindepth 1 -maxdepth 1 -name 'pipeline-package-*' -print -quit 2>/dev/null)" ]; then
    ok "$1: no leftover temp/secret dirs"
  else
    fail "$1: leftover temp/secret dirs"
  fi
}
expect_no_push() {
  if grep -Fq ' push ' "$STATE/git-argv.log"; then
    fail "$1: push was invoked: $(cat "$STATE/git-argv.log")"
  else
    ok "$1: no push invoked"
  fi
}

# ---------- 1. missing env ----------
run_prune
expect_rc "missing-env" 64
expect_empty_stdout "missing-env"
if [ ! -s "$STATE/git-argv.log" ]; then ok "missing-env: no git call"; else fail "missing-env: git called"; fi

for skip in 0 1 2 3; do
  run_prune EVENT_HUB_EVENT_ID=evt-prune GITHUB_TOKEN="$TOKEN" "${SECRET_VARS[$skip]}="
  expect_rc "missing-secret ${SECRET_VARS[$skip]}" 64
  expect_empty_stdout "missing-secret ${SECRET_VARS[$skip]}"
  if [ ! -s "$STATE/git-argv.log" ]; then
    ok "missing-secret ${SECRET_VARS[$skip]}: no git call"
  else
    fail "missing-secret ${SECRET_VARS[$skip]}: git called"
  fi
  expect_no_temp_left "missing-secret ${SECRET_VARS[$skip]}"
done

# ---------- 1b. empty reference sources fail closed (no push) ----------
reset_remote
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.14.2 \
  GITHUB_TOKEN="$TOKEN"
expect_rc "no-reference-source" 1
expect_empty_stdout "no-reference-source"
expect_no_push "no-reference-source"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "no-reference-source: remote unchanged" || fail "no-reference-source: remote moved"
if grep -Fq "no reference source configured with references" "$ERR"; then
  ok "no-reference-source: stderr names fail-closed reason"
else
  fail "no-reference-source: stderr missing reason: $(cat "$ERR")"
fi

reset_remote
: >"$STATE/refs-empty.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.14.2 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-empty.txt"
expect_rc "empty-reference-file" 1
expect_empty_stdout "empty-reference-file"
expect_no_push "empty-reference-file"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "empty-reference-file: remote unchanged" || fail "empty-reference-file: remote moved"
if grep -Fq "reference sources are empty/whitespace-only" "$ERR"; then
  ok "empty-reference-file: stderr names empty references"
else
  fail "empty-reference-file: stderr missing reason: $(cat "$ERR")"
fi

reset_remote
cat >"$STATE/bin/refs-empty-cmd" <<'EOF'
#!/bin/bash
printf '   \n\t\n'
EOF
chmod +x "$STATE/bin/refs-empty-cmd"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.14.2 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_CMD="$STATE/bin/refs-empty-cmd"
expect_rc "whitespace-reference-cmd" 1
expect_empty_stdout "whitespace-reference-cmd"
expect_no_push "whitespace-reference-cmd"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "whitespace-reference-cmd: remote unchanged" || fail "whitespace-reference-cmd: remote moved"

# ---------- 2. referenced removed version blocks prune ----------
reset_remote
printf 'PLAYER_VERSION=v1.14.1\nOTHER=1.14.2\n' >"$STATE/refs-block.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.14.2 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-block.txt"
expect_rc "reference-block" 1
expect_empty_stdout "reference-block"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "reference-block: remote commit unchanged"
else
  fail "reference-block: remote moved"
fi
expect_no_push "reference-block"
if grep -Fq "1.14.1 is referenced in use" "$ERR" && grep -Fq "blocked" "$ERR"; then
  ok "reference-block: stderr names blocked version"
else
  fail "reference-block: stderr missing block reason: $(cat "$ERR")"
fi
checkout_remote "$STATE/blocked-tree"
if [ -f "$STATE/blocked-tree/apt/pool/main/nervature_1.14.1_amd64.deb" ] && \
   [ -f "$STATE/blocked-tree/rpm/packages/nervature-1.14.1-1.x86_64.rpm" ] && \
   [ -f "$STATE/blocked-tree/apk/x86_64/nervature-1.14.1-r1.apk" ] && \
   [ -f "$STATE/blocked-tree/pacman/nervature-1.14.1-1-x86_64.pkg.tar.zst" ]; then
  ok "reference-block: old version artifacts still present (nothing removed)"
else
  fail "reference-block: old artifacts disappeared despite block"
fi
expect_no_token "reference-block"

# ---------- 2b. reference command blocks too ----------
reset_remote
cat >"$STATE/bin/refs-cmd" <<'EOF'
#!/bin/bash
printf 'deployed=1.14.0\n'
EOF
chmod +x "$STATE/bin/refs-cmd"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.14.2 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_CMD="$STATE/bin/refs-cmd"
expect_rc "reference-cmd-block" 1
expect_empty_stdout "reference-cmd-block"
expect_no_push "reference-cmd-block"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "reference-cmd-block: remote unchanged" || fail "reference-cmd-block: remote moved"

# ---------- 2c. invalid raw URL base rejected before any change ----------
reset_remote
printf 'KEEP_REF=v1.14.2\n' >"$STATE/refs-badurl.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-badurl.txt" \
  PIPELINE_PACKAGE_URL_BASE="https://example.invalid/ravileal/nervature/gh-pages"
expect_rc "invalid-url-base" 1
expect_empty_stdout "invalid-url-base"
expect_no_push "invalid-url-base"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && \
  ok "invalid-url-base: remote unchanged" || fail "invalid-url-base: remote moved"
if grep -Fq "pkg_raw_base_at_commit" "$ERR" && grep -Fq "invalid pages URL base" "$ERR"; then
  ok "invalid-url-base: stderr names helper/invalid URL base"
else
  fail "invalid-url-base: stderr missing named error: $(cat "$ERR")"
fi

# ---------- 3. auto-discover latest stable, remove old versions/prerelease ----------
reset_remote
printf 'KEEP_REF=v1.14.2\nUNRELATED=1.9.9\n' >"$STATE/refs-ok.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-ok.txt"
expect_rc "prune-auto-latest" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "prune-auto-latest: exactly one stdout line"; else fail "prune-auto-latest: stdout lines $(wc -l <"$OUT")"; fi
NEW_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
RAW_NEW_BASE="$RAW_ROOT/$NEW_HEAD"
if [ "$NEW_HEAD" != "$OLD_HEAD" ] && \
   [ "$(git --git-dir="$BARE" rev-list --parents -n1 refs/heads/gh-pages | awk '{print $2}')" = "$OLD_HEAD" ]; then
  ok "prune-auto-latest: normal commit on top of previous head"
else
  fail "prune-auto-latest: commit not a normal child of old head"
fi
expect_json "prune-auto-latest: result shape and commits" \
  '.kind=="packages" and .status=="pruned" and .action=="prune"
   and .version=="1.14.2" and .channel=="stable" and .published==true
   and .backup_commit==$old and .published_commit==$new
   and .kept_versions==["1.14.2"]
   and (.removed | length) > 0
   and (.references_checked | index($refs)) != null' \
  --arg old "$OLD_HEAD" --arg new "$NEW_HEAD" --arg refs "$STATE/refs-ok.txt"
expect_json "prune-auto-latest: removed versions list" \
  '(.removed_versions | sort) == ["1.14.0","1.14.1","1.15.0-beta.1"]'
expect_json "prune-auto-latest: removed entries name format/version/path" \
  '(.removed | map(select(.format=="deb" and .version=="1.14.1")) | length) == 1
   and (.removed | map(select(.path == "apt/pool/main/nervature_1.14.0_amd64.deb")) | length) == 1
   and (.removed | map(select(.format=="pacman" and .path == "pacman/nervature-1.14.1-1-x86_64.pkg.tar.zst.sig")) | length) == 1
   and (.removed | map(select(.format=="apk" and .path == "apk/nervature_1.14.2_x86_64.apk")) | length) == 1
   and (.removed | map(select(.format=="apk" and .path == "apk/APKINDEX.tar.gz")) | length) == 1'
if ! grep -Fq -- "--force" "$STATE/git-argv.log" && grep -Fq 'push origin HEAD:refs/heads/gh-pages' "$STATE/git-argv.log"; then
  ok "prune-auto-latest: normal fast-forward push (no force)"
else
  fail "prune-auto-latest: push argv unexpected: $(cat "$STATE/git-argv.log")"
fi
checkout_remote "$STATE/pruned-tree"
old_left=$(find "$STATE/pruned-tree" -type f \( -name '*1.14.0*' -o -name '*1.14.1*' -o -name '*1.15.0-beta.1*' \) | wc -l)
if [ "$old_left" = "0" ]; then
  ok "prune-auto-latest: old artifacts and prerelease files removed (zero left)"
else
  fail "prune-auto-latest: old files remain: $(find "$STATE/pruned-tree" -type f \( -name '*1.14.0*' -o -name '*1.14.1*' -o -name '*1.15.0-beta.1*' \))"
fi
if [ -z "$(find "$STATE/pruned-tree" -type d -path '*prerelease*' -print -quit)" ]; then
  ok "prune-auto-latest: old prerelease directories removed"
else
  fail "prune-auto-latest: prerelease directories remain"
fi
PRUNED_TREE="$STATE/pruned-tree"
if [ -f "$PRUNED_TREE/apt/pool/main/nervature_1.14.2_amd64.deb" ] && \
   [ -f "$PRUNED_TREE/rpm/packages/nervature-1.14.2-1.x86_64.rpm" ] && \
   [ -f "$PRUNED_TREE/apk/x86_64/nervature-1.14.2-r1.apk" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature-1.14.2-1-x86_64.pkg.tar.zst" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature-1.14.2-1-x86_64.pkg.tar.zst.sig" ]; then
  ok "prune-auto-latest: latest 1.14.2 files (and pacman .sig) preserved in all 4 formats"
else
  fail "prune-auto-latest: latest files missing"
fi
if [ ! -e "$PRUNED_TREE/apk/nervature_1.14.2_x86_64.apk" ] && \
   [ ! -e "$PRUNED_TREE/apk/APKINDEX.tar.gz" ] && \
   [ ! -e "$PRUNED_TREE/apk/x86_64/nervature-1.14.0-r1.apk" ] && \
   [ ! -e "$PRUNED_TREE/apk/x86_64/nervature-1.14.1-r1.apk" ]; then
  ok "prune-auto-latest: legacy flat APK removed and only kept 1.14.2 remains in apk/x86_64"
else
  fail "prune-auto-latest: legacy/old APK files remain"
fi
if grep -Fq "1.14.2" "$PRUNED_TREE/apt/dists/stable/main/binary-amd64/Packages" && \
   ! grep -Fq "1.14.1" "$PRUNED_TREE/apt/dists/stable/main/binary-amd64/Packages" && \
   ! grep -Fq "1.14.0" "$PRUNED_TREE/apt/dists/stable/main/binary-amd64/Packages"; then
  ok "prune-auto-latest: APT index regenerated with only kept version"
else
  fail "prune-auto-latest: APT index unexpected: $(cat "$PRUNED_TREE/apt/dists/stable/main/binary-amd64/Packages")"
fi
if grep -Fq "1.14.2" "$PRUNED_TREE/rpm/repodata/repomd.xml" && \
   ! grep -Fq "1.14.1" "$PRUNED_TREE/rpm/repodata/repomd.xml" && \
   grep -Fq "1.14.2" "$PRUNED_TREE/apk/x86_64/APKINDEX.tar.gz" && \
   grep -Fq "1.14.2" "$PRUNED_TREE/pacman/nervature.db.tar.gz"; then
  ok "prune-auto-latest: RPM/APK/pacman indices regenerated with only kept version"
else
  fail "prune-auto-latest: one of rpm/apk/pacman indices lacked kept version"
fi
if [ -f "$PRUNED_TREE/apt/dists/stable/InRelease" ] && \
   [ -f "$PRUNED_TREE/apt/dists/stable/Release.gpg" ] && \
   [ -f "$PRUNED_TREE/apt/dists/stable/main/binary-amd64/InRelease" ] && \
   [ -f "$PRUNED_TREE/apt/dists/stable/main/binary-amd64/Release.gpg" ] && \
   [ -f "$PRUNED_TREE/rpm/repodata/repomd.xml.asc" ] && \
   [ -f "$PRUNED_TREE/apk/x86_64/APKINDEX.tar.gz" ] && \
   [ "$(head -c 2 "$PRUNED_TREE/apk/x86_64/APKINDEX.tar.gz" | od -An -tx1 | tr -d ' \n')" = "1f8b" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature.db.tar.gz.sig" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature.files.tar.gz.sig" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature.db" ] && [ ! -L "$PRUNED_TREE/pacman/nervature.db" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature.db.sig" ] && [ ! -L "$PRUNED_TREE/pacman/nervature.db.sig" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature.files" ] && [ ! -L "$PRUNED_TREE/pacman/nervature.files" ] && \
   [ -f "$PRUNED_TREE/pacman/nervature.files.sig" ] && [ ! -L "$PRUNED_TREE/pacman/nervature.files.sig" ]; then
  ok "prune-auto-latest: APT/RPM/APK/pacman indices re-signed"
else
  fail "prune-auto-latest: regenerated indices are not all signed"
fi
if [ -z "$(find "$PRUNED_TREE/pacman" -type l -print -quit)" ] && \
   [ -z "$(git --git-dir="$BARE" ls-tree -r refs/heads/gh-pages -- pacman | awk '$1 == "120000" { print $4 }')" ] && \
   cmp -s "$PRUNED_TREE/pacman/nervature.db.tar.gz" "$PRUNED_TREE/pacman/nervature.db" && \
   cmp -s "$PRUNED_TREE/pacman/nervature.db.tar.gz.sig" "$PRUNED_TREE/pacman/nervature.db.sig" && \
   cmp -s "$PRUNED_TREE/pacman/nervature.files.tar.gz" "$PRUNED_TREE/pacman/nervature.files" && \
   cmp -s "$PRUNED_TREE/pacman/nervature.files.tar.gz.sig" "$PRUNED_TREE/pacman/nervature.files.sig"; then
  ok "prune-auto-latest: pacman db/files/sig aliases are regular content-matching copies (no symlinks)"
else
  fail "prune-auto-latest: pacman symlink present or regular copy content mismatch"
fi
if [ -f "$PRUNED_TREE/$EXPECTED_GPG_PUB_REL" ] && \
   [ -f "$PRUNED_TREE/$EXPECTED_APK_PUB_REL" ] && \
   grep -Fq -- "-----BEGIN PGP PUBLIC KEY BLOCK-----" "$PRUNED_TREE/$EXPECTED_GPG_PUB_REL" && \
   grep -Fq -- "-----BEGIN PUBLIC KEY-----" "$PRUNED_TREE/$EXPECTED_APK_PUB_REL"; then
  ok "prune-auto-latest: active public keys published when keys/ was absent"
else
  fail "prune-auto-latest: active public keys missing"
fi
if (cd "$PRUNED_TREE" && sha256sum -c SHA256SUMS >/dev/null 2>&1) && \
   grep -Fq "  $EXPECTED_GPG_PUB_REL" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  $EXPECTED_APK_PUB_REL" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  apt/dists/stable/InRelease" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  rpm/repodata/repomd.xml.asc" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  apk/x86_64/APKINDEX.tar.gz" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db.sig" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db.tar.gz" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db.tar.gz.sig" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files.sig" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files.tar.gz" "$PRUNED_TREE/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files.tar.gz.sig" "$PRUNED_TREE/SHA256SUMS"; then
  ok "prune-auto-latest: pushed SHA256SUMS verifies and covers keys/signed indices and aliases"
else
  fail "prune-auto-latest: pushed SHA256SUMS invalid: $(cd "$PRUNED_TREE" && sha256sum -c SHA256SUMS 2>&1 | head -5)"
fi
if [ "$(cat "$PRUNED_TREE/index.html")" = "stable index page" ]; then
  ok "prune-auto-latest: index.html untouched"
else
  fail "prune-auto-latest: index.html changed"
fi
if grep -Fq "$RAW_NEW_BASE/$EXPECTED_GPG_PUB_REL" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_NEW_BASE/$EXPECTED_APK_PUB_REL" "$STATE/curl-urls.log" && \
   ! grep -Fq "$URL_BASE" "$STATE/curl-urls.log" && \
   [ "$(grep -c '^argv' "$STATE/docker-argv.log")" = "4" ] && \
   [ "$(grep -c '^repo$' "$STATE/docker-mode.log")" = "4" ] && \
   [ "$(grep -c ' run --rm -i ' "$STATE/docker-argv.log")" = "4" ] && \
   ! grep -Fq -- ' -v ' "$STATE/docker-argv.log" && \
   [ "$(grep -c '^stdin_ok=1$' "$STATE/docker-stdin.log")" = "4" ] && \
   [ "$(grep -c '^keys_dir_ok=1$' "$STATE/docker-keys.log")" = "4" ] && \
   grep -Eq '^keys/nervature-[^/]+\.asc$' "$STATE/docker-members.log" && \
   grep -Eq '^keys/nervature-apk-[^/]+\.rsa\.pub$' "$STATE/docker-members.log" && \
   grep -Fq 'pacman-key --init' "$STATE/docker-argv.log" && \
   grep -Fq 'pacman-key --lsign-key "$fpr"' "$STATE/docker-argv.log" && \
   ! grep -Fq 'GNUPGHOME' "$STATE/docker-argv.log" && \
   grep -Fq 'apt-get update >/dev/null; apt-get install -y --no-install-recommends ca-certificates >/dev/null; mkdir -p /etc/apt/keyrings' "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_NEW_BASE/apt" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_NEW_BASE/rpm" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_NEW_BASE/apk" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_NEW_BASE/pacman" "$STATE/docker-argv.log" && \
   ! grep -Fq "$URL_BASE" "$STATE/docker-argv.log" && \
   ! grep -Fqi -- 'verify-peer' "$STATE/docker-argv.log" && \
   ! grep -Fq -- '--allow-untrusted' "$STATE/docker-argv.log" && \
   ! grep -Fq 'trusted=yes' "$STATE/docker-argv.log" && \
   ! grep -Fq 'gpgcheck=0' "$STATE/docker-argv.log" && \
   ! grep -Fq 'SigLevel = Never' "$STATE/docker-argv.log"; then
  ok "prune-auto-latest: post-push signed repo smoke used commit-pinned URLs, ca-certificates before HTTPS APT, and no trust bypass"
else
  fail "prune-auto-latest: post-push signed repo smoke calls unexpected"
fi
expect_no_temp_left "prune-auto-latest"
expect_no_token "prune-auto-latest"

# ---------- 3b. signing failure before push leaves remote unchanged ----------
reset_remote
printf 'KEEP_REF=v1.14.2\n' >"$STATE/refs-signfail.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-signfail.txt" \
  FAKE_GPG_FAIL_CLEARSIGN=1
expect_rc "prune-sign-fail" 1
expect_empty_stdout "prune-sign-fail"
expect_no_push "prune-sign-fail"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "prune-sign-fail: remote unchanged" || fail "prune-sign-fail: remote moved"
if grep -Fq "clearsign" "$ERR" || grep -Fq "signing" "$ERR"; then
  ok "prune-sign-fail: stderr names signing failure"
else
  fail "prune-sign-fail: stderr missing signing failure"
fi
expect_no_temp_left "prune-sign-fail"

# ---------- 3c. smoke post-push failure rolls back with force-with-lease ----------
reset_remote
printf 'KEEP_REF=v1.14.2\n' >"$STATE/refs-rollback.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-rollback.txt" \
  FAKE_DOCKER_FAIL=1
expect_rc "prune-smoke-rollback" 1
expect_empty_stdout "prune-smoke-rollback"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "prune-smoke-rollback: remote restored to OLD_COMMIT"
else
  fail "prune-smoke-rollback: remote not restored"
fi
if grep -Fq "rollback verified" "$ERR"; then
  ok "prune-smoke-rollback: rollback verified via ls-remote"
else
  fail "prune-smoke-rollback: rollback not confirmed: $(tail -8 "$ERR")"
fi
if grep -Fq -- "--force-with-lease=refs/heads/gh-pages:" "$STATE/git-argv.log"; then
  ok "prune-smoke-rollback: rollback used force-with-lease"
else
  fail "prune-smoke-rollback: force-with-lease missing"
fi
if [ "$(grep -c '^repo$' "$STATE/docker-mode.log")" = "1" ]; then
  ok "prune-smoke-rollback: signed repo smoke ran before rollback"
else
  fail "prune-smoke-rollback: docker smoke sequence unexpected"
fi
if ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "$EXPECTED_GPG_PUB_REL" && \
   ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "apk/x86_64/APKINDEX.tar.gz"; then
  ok "prune-smoke-rollback: new keys/artifacts removed by rollback"
else
  fail "prune-smoke-rollback: new tree left on remote"
fi
expect_no_temp_left "prune-smoke-rollback"

# ---------- 3d. corrupted key fetch fails smoke and rolls back before docker ----------
reset_remote
run_prune EVENT_HUB_EVENT_ID=evt-prune GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-rollback.txt" \
  FAKE_CURL_CORRUPT_PATH="keys/"
expect_rc "prune-key-sha-rollback" 1
expect_empty_stdout "prune-key-sha-rollback"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "prune-key-sha-rollback: remote restored to OLD_COMMIT"
else
  fail "prune-key-sha-rollback: remote not restored"
fi
if grep -Fq "rollback verified" "$ERR" && grep -Fq "SHA256 mismatch" "$ERR"; then
  ok "prune-key-sha-rollback: stderr names key SHA mismatch and rollback"
else
  fail "prune-key-sha-rollback: stderr missing key mismatch/rollback"
fi
if [ ! -s "$STATE/docker-argv.log" ]; then
  ok "prune-key-sha-rollback: docker smoke not reached after key mismatch"
else
  fail "prune-key-sha-rollback: docker called despite bad key"
fi
expect_no_temp_left "prune-key-sha-rollback"

# ---------- 4. explicit keep_previous keeps immediate predecessor and old keys ----------
reset_remote
git clone -q --branch gh-pages "$BARE" "$STATE/keyseed-prune"
mkdir -p "$STATE/keyseed-prune/keys"
printf 'legacy old key\n' >"$STATE/keyseed-prune/keys/nervature-legacy.asc"
git -C "$STATE/keyseed-prune" add -- keys/nervature-legacy.asc
git -C "$STATE/keyseed-prune" -c user.name="test" -c user.email="test@example.invalid" \
  -c commit.gpgsign=false commit -q -m "seed legacy key"
git -C "$STATE/keyseed-prune" push -q origin gh-pages:gh-pages
printf 'KEEP_REF=v1.14.2\n' >"$STATE/refs-prev-ok.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.14.2 \
  PIPELINE_PACKAGE_KEEP_PREVIOUS=1 GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-prev-ok.txt"
expect_rc "prune-keep-previous" 0
NEW_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
expect_json "prune-keep-previous: kept 1.14.2 and 1.14.1" \
  '.version=="1.14.2" and (.kept_versions | sort) == ["1.14.1","1.14.2"]
   and (.removed_versions | sort) == ["1.14.0","1.15.0-beta.1"]'
checkout_remote "$STATE/pruned-prev-tree"
if [ -f "$STATE/pruned-prev-tree/apt/pool/main/nervature_1.14.1_amd64.deb" ] && \
   [ -f "$STATE/pruned-prev-tree/apt/pool/main/nervature_1.14.2_amd64.deb" ] && \
   [ ! -e "$STATE/pruned-prev-tree/apt/pool/main/nervature_1.14.0_amd64.deb" ]; then
  ok "prune-keep-previous: predecessor artifacts kept, 1.14.0 removed"
else
  fail "prune-keep-previous: artifact retention unexpected"
fi
if grep -Fq "1.14.1" "$STATE/pruned-prev-tree/apt/dists/stable/main/binary-amd64/Packages" && \
   grep -Fq "1.14.2" "$STATE/pruned-prev-tree/apt/dists/stable/main/binary-amd64/Packages" && \
   ! grep -Fq "1.14.0" "$STATE/pruned-prev-tree/apt/dists/stable/main/binary-amd64/Packages"; then
  ok "prune-keep-previous: APT index lists both kept versions only"
else
  fail "prune-keep-previous: APT index unexpected"
fi
if [ -f "$STATE/pruned-prev-tree/keys/nervature-legacy.asc" ] && \
   [ "$(cat "$STATE/pruned-prev-tree/keys/nervature-legacy.asc")" = "legacy old key" ] && \
   [ -f "$STATE/pruned-prev-tree/$EXPECTED_GPG_PUB_REL" ] && \
   [ -f "$STATE/pruned-prev-tree/$EXPECTED_APK_PUB_REL" ] && \
   grep -Fq "  keys/nervature-legacy.asc" "$STATE/pruned-prev-tree/SHA256SUMS"; then
  ok "prune-keep-previous: existing keys preserved byte-identically, active keys added"
else
  fail "prune-keep-previous: existing keys not preserved"
fi
if (cd "$STATE/pruned-prev-tree" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  ok "prune-keep-previous: SHA256SUMS verifies"
else
  fail "prune-keep-previous: SHA256SUMS invalid"
fi
expect_no_temp_left "prune-keep-previous"
expect_no_token "prune-keep-previous"

# ---------- 4b. tampered kept pacman package .sig blocks prune before push ----------
reset_remote
git clone -q --branch gh-pages "$BARE" "$STATE/tamper-sig-seed"
TAMPER_SIG_REL="pacman/nervature-1.14.2-1-x86_64.pkg.tar.zst.sig"
printf 'tampered signature bytes\n' >>"$STATE/tamper-sig-seed/$TAMPER_SIG_REL"
git -C "$STATE/tamper-sig-seed" add -- "$TAMPER_SIG_REL"
git -C "$STATE/tamper-sig-seed" -c user.name="test" -c user.email="test@example.invalid" \
  -c commit.gpgsign=false commit -q -m "tamper kept pacman package signature"
git -C "$STATE/tamper-sig-seed" push -q origin gh-pages:gh-pages
TAMPER_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.14.2 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-prev-ok.txt"
expect_rc "prune-kept-pacman-sig-tampered" 1
expect_empty_stdout "prune-kept-pacman-sig-tampered"
expect_no_push "prune-kept-pacman-sig-tampered"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$TAMPER_HEAD" ] && \
  ok "prune-kept-pacman-sig-tampered: remote unchanged" || \
  fail "prune-kept-pacman-sig-tampered: remote moved"
if grep -Fq "kept pacman package signature invalid" "$ERR"; then
  ok "prune-kept-pacman-sig-tampered: stderr names invalid kept package signature"
else
  fail "prune-kept-pacman-sig-tampered: stderr missing signature failure"
fi
expect_no_temp_left "prune-kept-pacman-sig-tampered"

# ---------- 5. nonexistent target version rejected before push ----------
reset_remote
printf 'KEEP_REF=v1.14.2\n' >"$STATE/refs-target-ok.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION="9.9.9" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-target-ok.txt"
expect_rc "unknown-keep-version" 1
expect_empty_stdout "unknown-keep-version"
expect_no_push "unknown-keep-version"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "unknown-keep-version: remote unchanged" || fail "unknown-keep-version: remote moved"

# ---------- 6. temp cleanup and secret leak check ----------
if find "$STATE/tmp" -mindepth 1 -maxdepth 1 -name 'pipeline-package-*' | grep -q .; then
  fail "cleanup: leftover temp dirs"
else
  ok "cleanup: temp dirs removed"
fi
if [ ! -s "$STATE/secret-leak.log" ]; then
  ok "all runs: no secret/base64/private key material in stdout/stderr/argv logs"
else
  fail "all runs: secret or private key material leaked into logs"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
