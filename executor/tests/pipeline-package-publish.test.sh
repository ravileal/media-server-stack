#!/bin/bash
# ============================================================
# pipeline-package-publish.test.sh — contract of scripts/pipeline-package-publish.sh.
#
# Uses a real local bare git repo as the fake gh-pages remote (no network, no
# GitHub push), plus fake package index tools/curl/docker. Proves:
#   - reduced SHA256 / missing index fail before any push;
#   - prerelease only adds versioned paths and leaves stable files untouched;
#   - stable publishes artifacts, smokes by URL, then promotes stable indices;
#   - post-push smoke failure force-pushes back to the previous commit (old
#     tree restored) for both artifact smoke and index promotion smoke;
#   - token stays out of argv/stdout/stderr and git auth uses GIT_CONFIG env;
#   - missing env exits 64.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-package-publish.sh"
LIB="$HERE/../scripts/lib/pipeline-package-lib.sh"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-package-publish-test.XXXXXX")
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
TOKEN="s3cr3t-package-publish-token"
COMMIT="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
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
  printf 'FAIL - could not generate ephemeral GPG key for publish test\n'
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

# ---------- fake tools ----------
cat >"$STATE/bin/dpkg-scanpackages" <<'EOF'
#!/bin/bash
# --multiversion <pool> /dev/null; cwd is the apt base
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
  printf 'Package: nervature\nVersion: %s\nFilename: %s\nSHA256: %s\n\n' \
    "$ver" "$f" "$(sha256sum "$f" | awk '{print $1}')"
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
# apk index --allow-untrusted -o <out> <apk...>
if [ "${1:-}" != "index" ]; then exit 1; fi
if [ "${FAKE_APK_NO_INDEX:-0}" = "1" ]; then exit 1; fi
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
# repo-add nervature.db.tar.gz *.pkg.tar.zst (cwd = pacman base)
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
/usr/bin/git --git-dir="$FAKE_BARE" rev-parse refs/heads/gh-pages >>"$state/observed-heads.log" 2>/dev/null || true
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
if [ "${FAKE_DOCKER_FAIL_REPO:-0}" = "1" ] && [ "$mode" = "repo" ]; then
  printf 'fake docker: repo smoke failed\n' >&2
  exit 1
fi
exit 0
EOF

cat >"$STATE/bin/git-wrap" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/git-argv.log"
{
  printf 'GIT_CONFIG_COUNT=%s\n' "${GIT_CONFIG_COUNT:-}"
  printf 'GIT_CONFIG_KEY_0=%s\n' "${GIT_CONFIG_KEY_0:-}"
  printf 'GIT_CONFIG_VALUE_0=%s\n' "${GIT_CONFIG_VALUE_0:-}"
  printf 'GIT_TERMINAL_PROMPT=%s\n' "${GIT_TERMINAL_PROMPT:-}"
} >>"$state/git-env.log"
exec /usr/bin/git "$@"
EOF
chmod +x "$STATE/bin/"*

# ---------- seed fake gh-pages remote ----------
git init --bare -q "$BARE"
git init -q -b gh-pages "$SEED"
git -C "$SEED" config user.name "test"
git -C "$SEED" config user.email "test@example.invalid"
mkdir -p "$SEED/apt/pool/main" "$SEED/apt/dists/stable/main/binary-amd64" \
  "$SEED/rpm/packages" "$SEED/rpm/repodata" "$SEED/apk" "$SEED/pacman"
printf 'old index page\n' >"$SEED/index.html"
printf 'old deb 1.14.2\n' >"$SEED/apt/pool/main/nervature_1.14.2_amd64.deb"
printf 'old rpm 1.14.2\n' >"$SEED/rpm/packages/nervature-1.14.2-1.x86_64.rpm"
printf 'old flat apk 1.14.2\n' >"$SEED/apk/nervature_1.14.2_x86_64.apk"
printf 'old pacman 1.14.2\n' >"$SEED/pacman/nervature-1.14.2-1-x86_64.pkg.tar.zst"
printf 'Package: nervature\nVersion: 1.14.2\n' >"$SEED/apt/dists/stable/main/binary-amd64/Packages"
gzip -n -k -f "$SEED/apt/dists/stable/main/binary-amd64/Packages"
printf 'Archive: stable\n' >"$SEED/apt/dists/stable/main/binary-amd64/Release"
printf 'Origin: nervature\nSuite: stable\n' >"$SEED/apt/dists/stable/Release"
printf '<repomd>old rpm 1.14.2</repomd>\n' >"$SEED/rpm/repodata/repomd.xml"
printf 'P:nervature\nV:1.14.2\n' >"$SEED/apk/APKINDEX.tar.gz"
printf 'nervature-1.14.2-old\n' >"$SEED/pacman/nervature.db.tar.gz"
git -C "$SEED" add index.html apt rpm apk pacman
git -C "$SEED" -c commit.gpgsign=false commit -q -m "seed old stable 1.13.0"
git -C "$SEED" remote add origin "$BARE"
git -C "$SEED" push -q origin gh-pages:gh-pages
OLD_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
seed_head=$OLD_HEAD
log() { :; }

# ---------- package fixture ----------
make_packages() { # make_packages <dir> <version> <channel>
  local dir="$1" version="$2" channel="$3"
  rm -rf "$dir"
  mkdir -p "$dir"
  local deb="nervature_${version}_amd64.deb"
  local rpm="nervature-${version}-1.x86_64.rpm"
  local apk="nervature-${version//-/_}.apk"
  local pacman="nervature-${version}-1-x86_64.pkg.tar.zst"
  local pacman_sig="${pacman}.sig"
  printf 'deb %s %s\n' "$version" "$channel" >"$dir/$deb"
  printf 'rpm %s %s\n' "$version" "$channel" >"$dir/$rpm"
  printf 'apk %s %s\n' "$version" "$channel" >"$dir/$apk"
  printf 'pacman %s %s\n' "$version" "$channel" >"$dir/$pacman"
  printf 'pacman signature %s %s\n' "$version" "$channel" >"$dir/$pacman_sig"
  jq -nc \
    --arg version "$version" --arg channel "$channel" --arg commit "$COMMIT" \
    --arg deb_name "$deb" --arg deb_sha "$(sha256sum "$dir/$deb" | awk '{print $1}')" \
    --arg rpm_name "$rpm" --arg rpm_sha "$(sha256sum "$dir/$rpm" | awk '{print $1}')" \
    --arg apk_name "$apk" --arg apk_sha "$(sha256sum "$dir/$apk" | awk '{print $1}')" \
    --arg pacman_name "$pacman" --arg pacman_sha "$(sha256sum "$dir/$pacman" | awk '{print $1}')" \
    --arg pacman_sig_name "$pacman_sig" --arg pacman_sig_sha "$(sha256sum "$dir/$pacman_sig" | awk '{print $1}')" \
    '{
      kind: "packages", status: "built", version: $version, channel: $channel,
      commit: $commit, ref: ("v" + $version), pipeline: "nervature-packages-release",
      run_id: "run-fixture", published: false, tags: [], local_image_id: "",
      remote_digest: "",
      artifacts: [
        {format: "deb", name: $deb_name, sha256: $deb_sha},
        {format: "rpm", name: $rpm_name, sha256: $rpm_sha},
        {format: "apk", name: $apk_name, sha256: $apk_sha},
        {format: "pacman", name: $pacman_name, sha256: $pacman_sha,
         signature: {name: $pacman_sig_name, sha256: $pacman_sig_sha}}
      ],
      tarball: {name: "nerv-linux-x86_64.tar.gz", sha256: ""},
      checksums: {name: "SHA256SUMS-linux-x86_64.txt", sha256: ""},
      smoke: {passed: true, mode: "local"}
    }' >"$dir/packages.json"
}

reset_remote() {
  git --git-dir="$BARE" update-ref refs/heads/gh-pages "$1"
}

snapshot_stable() { # snapshot_stable <ref>
  local ref="$1" p
  git --git-dir="$BARE" ls-tree -r --name-only "$ref" | LC_ALL=C sort | while IFS= read -r p; do
    case "$p" in
      index.html|apt/dists/*|apt/pool/main/*|rpm/repodata/*|rpm/packages/*|apk/*|pacman/*)
        case "$p" in
          */prerelease/*) continue ;;
        esac
        printf '%s  ' "$p"
        git --git-dir="$BARE" show "$ref:$p" | sha256sum | awk '{print $1}'
        ;;
    esac
  done
}

checkout_remote() { # checkout_remote <dir>
  local dir="$1"
  rm -rf "$dir"; mkdir -p "$dir"
  git --git-dir="$BARE" archive refs/heads/gh-pages | tar -x -C "$dir"
}

OUT="$STATE/out"
ERR="$STATE/err"
RC=0
check_log_secret_leaks() {
  local f value marker
  for f in "$STATE/all-output.log" "$STATE/git-argv.log" "$STATE/git-env.log" \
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
run_publish() { # run_publish <VAR=value>...
  : >"$STATE/git-argv.log"; : >"$STATE/git-env.log"
  : >"$STATE/curl-urls.log"; : >"$STATE/docker-argv.log"
  : >"$STATE/docker-mode.log"; : >"$STATE/docker-keys.log"
  : >"$STATE/docker-stdin.log"; : >"$STATE/docker-members.log"
  : >"$STATE/sign-tool-argv.log"
  : >"$STATE/observed-heads.log"; : >"$STATE/all-output.log"
  set +e
  (
    unset EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID PIPELINE_PACKAGE_DIR GITHUB_TOKEN \
      PIPELINE_PACKAGE_PAGES_URL PIPELINE_PACKAGE_PAGES_BRANCH \
      PIPELINE_PACKAGE_URL_BASE PIPELINE_RELEASE_VERSION PIPELINE_RELEASE_CHANNEL \
      PIPELINE_NAME PIPELINE_GIT PIPELINE_PACKAGE_TMP PIPELINE_SOURCE_TMP \
      PIPELINE_PACKAGE_DOCKER PIPELINE_CURL PIPELINE_DPKG_SCANPACKAGES \
      PIPELINE_CREATEREPO PIPELINE_APK PIPELINE_REPO_ADD PIPELINE_GZIP \
      PIPELINE_SHA256SUM PIPELINE_GPG PIPELINE_OPENSSL PIPELINE_AR \
      PIPELINE_TAR PIPELINE_PYTHON3 \
      PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
      PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE \
      NFPM_SIGN_KEY_FILE NFPM_APK_KEY_FILE NFPM_PASSPHRASE NFPM_APK_PASSPHRASE \
      PKG_SIGN_WORKDIR PKG_SIGN_GPG_KEY_FILE PKG_SIGN_APK_KEY_FILE GNUPGHOME \
      FAKE_CURL_FAIL_PATH FAKE_CURL_CORRUPT_PATH FAKE_DOCKER_FAIL \
      FAKE_DOCKER_FAIL_REPO FAKE_GPG_FAIL_CLEARSIGN FAKE_OPENSSL_FAIL_SIGN \
      FAKE_APK_NO_INDEX GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 \
      GIT_CONFIG_VALUE_0 GIT_TERMINAL_PROMPT
    export PIPELINE_GIT="$STATE/bin/git-wrap"
    export PIPELINE_PACKAGE_DOCKER="$STATE/bin/docker"
    export PIPELINE_CURL="$STATE/bin/curl"
    export PIPELINE_DPKG_SCANPACKAGES="$STATE/bin/dpkg-scanpackages"
    export PIPELINE_CREATEREPO="$STATE/bin/createrepo_c"
    export PIPELINE_APK="$STATE/bin/apk"
    export PIPELINE_REPO_ADD="$STATE/bin/repo-add"
    export PIPELINE_GPG="$STATE/bin/gpg-wrap"
    export PIPELINE_OPENSSL="$STATE/bin/openssl-wrap"
    export PIPELINE_PACKAGE_TMP="$STATE/tmp"
    export PIPELINE_PACKAGE_PAGES_URL="$BARE"
    export PIPELINE_PACKAGE_URL_BASE="$URL_BASE"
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
push_count() { grep -c ' push ' "$STATE/git-argv.log" || true; }

# ---------- 0. token helper: host-scoped GIT_CONFIG env only ----------
helper_out=$(bash -c '. "$1"; pkg_setup_git_auth "https://github.com/ravileal/nervature.git" "$2"; printf "%s\n%s\n%s\n" "$GIT_CONFIG_COUNT" "$GIT_CONFIG_KEY_0" "$GIT_CONFIG_VALUE_0"' _ "$LIB" "$TOKEN")
basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
if [ "$(printf '%s\n' "$helper_out" | sed -n '1p')" = "1" ] && \
   [ "$(printf '%s\n' "$helper_out" | sed -n '2p')" = "http.https://github.com/.extraheader" ] && \
   [ "$(printf '%s\n' "$helper_out" | sed -n '3p')" = "AUTHORIZATION: Basic $basic" ]; then
  ok "token-helper: host-scoped GIT_CONFIG extraheader via env"
else
  fail "token-helper: unexpected env: $helper_out"
fi
nonhttp_out=$(bash -c '. "$1"; pkg_setup_git_auth "/tmp/local.git" "$2"; printf "%s|%s" "${GIT_CONFIG_COUNT:-}" "${GIT_CONFIG_KEY_0:-}"' _ "$LIB" "$TOKEN")
if [ "$nonhttp_out" = "|" ]; then ok "token-helper: non-HTTP URL gets no credential config"; else fail "token-helper: unexpected non-http config $nonhttp_out"; fi

# ---------- 0a. raw URL base pinned to commit helper ----------
RAW_OK=$(bash -c '. "$1"; pkg_raw_base_at_commit "https://raw.githubusercontent.com/ravileal/nervature/gh-pages" "$2"' _ "$LIB" "$COMMIT")
if [ "$RAW_OK" = "$RAW_ROOT/$COMMIT" ]; then
  ok "raw-base-helper: rewrites branch URL base to the pushed commit"
else
  fail "raw-base-helper: unexpected rewrite: $RAW_OK"
fi
RAW_TRAIL=$(bash -c '. "$1"; pkg_raw_base_at_commit "https://raw.githubusercontent.com/ravileal/nervature/gh-pages/" "$2"' _ "$LIB" "$COMMIT")
if [ "$RAW_TRAIL" = "$RAW_ROOT/$COMMIT" ]; then
  ok "raw-base-helper: accepts trailing slash on URL_BASE"
else
  fail "raw-base-helper: trailing slash rewrite unexpected: $RAW_TRAIL"
fi
if BAD_URL_OUT=$(bash -c '. "$1"; pkg_raw_base_at_commit "https://example.invalid/ravileal/nervature/gh-pages" "$2"' _ "$LIB" "$COMMIT" 2>&1); then
  fail "raw-base-helper: invalid URL was accepted"
else
  BAD_URL_RC=$?
  if [ "$BAD_URL_RC" != "0" ] && printf '%s' "$BAD_URL_OUT" | grep -Fq "pkg_raw_base_at_commit"; then
    ok "raw-base-helper: invalid URL fails named"
  else
    fail "raw-base-helper: invalid URL error not named: $BAD_URL_OUT"
  fi
fi
if BAD_COMMIT_OUT=$(bash -c '. "$1"; pkg_raw_base_at_commit "https://raw.githubusercontent.com/ravileal/nervature/gh-pages" "not-a-commit"' _ "$LIB" 2>&1); then
  fail "raw-base-helper: invalid commit was accepted"
else
  BAD_COMMIT_RC=$?
  if [ "$BAD_COMMIT_RC" != "0" ] && printf '%s' "$BAD_COMMIT_OUT" | grep -Fq "pkg_raw_base_at_commit"; then
    ok "raw-base-helper: invalid commit fails named"
  else
    fail "raw-base-helper: invalid commit error not named: $BAD_COMMIT_OUT"
  fi
fi

# ---------- 0b. signed repo smoke falls back to first public key without env ----------
mkdir -p "$STATE/fallback-keys"
printf 'fake gpg\n' >"$STATE/fallback-keys/nervature-aaaa.asc"
printf 'fake apk\n' >"$STATE/fallback-keys/nervature-apk-bbbb.rsa.pub"
: >"$STATE/docker-argv.log"
if (
  unset PKG_SIGN_GPG_PUBLIC_REL PKG_SIGN_APK_PUBLIC_REL
  export PIPELINE_PACKAGE_DOCKER="$STATE/bin/docker"
  . "$LIB"
  pkg_smoke_signed_repo deb 1.14.0 stable "$URL_BASE" "$STATE/fallback-keys"
); then
  if grep -Fq "nervature-aaaa.asc" "$STATE/docker-argv.log" && \
     grep -Fq "nervature-apk-bbbb.rsa.pub" "$STATE/docker-argv.log" && \
     grep -Fq "keys/nervature-aaaa.asc" "$STATE/docker-members.log" && \
     grep -Fq "keys/nervature-apk-bbbb.rsa.pub" "$STATE/docker-members.log"; then
    ok "signed-repo-smoke: fallback selects first public keys without active env"
  else
    fail "signed-repo-smoke: fallback keys not passed to docker"
  fi
else
  fail "signed-repo-smoke: fallback call failed"
fi

# ---------- 1. missing env ----------
run_publish PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack"
expect_rc "missing-env" 64
expect_empty_stdout "missing-env"
if [ ! -s "$STATE/git-argv.log" ]; then ok "missing-env: no git/remote call"; else fail "missing-env: git called"; fi

make_packages "$STATE/pkgs-pack" "1.14.0" "stable"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack"
expect_rc "missing-token" 64
expect_empty_stdout "missing-token"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "missing-token: remote unchanged" || fail "missing-token: remote changed"

SECRET_VARS=(PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
  PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE)
for skip in 0 1 2 3; do
  run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack" \
    GITHUB_TOKEN="$TOKEN" "${SECRET_VARS[$skip]}="
  expect_rc "missing-secret ${SECRET_VARS[$skip]}" 64
  expect_empty_stdout "missing-secret ${SECRET_VARS[$skip]}"
  if [ ! -s "$STATE/git-argv.log" ]; then
    ok "missing-secret ${SECRET_VARS[$skip]}: no git/remote call"
  else
    fail "missing-secret ${SECRET_VARS[$skip]}: git called"
  fi
  expect_no_temp_left "missing-secret ${SECRET_VARS[$skip]}"
done
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "missing-secret: remote unchanged" || fail "missing-secret: remote changed"

# ---------- 2. version env mismatch rejected before clone ----------
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack" \
  GITHUB_TOKEN="$TOKEN" PIPELINE_RELEASE_VERSION="9.9.9"
expect_rc "version-env-mismatch" 1
expect_empty_stdout "version-env-mismatch"
if [ ! -s "$STATE/git-argv.log" ]; then ok "version-env-mismatch: no git call"; else fail "version-env-mismatch: git called"; fi

# ---------- 2b. invalid raw URL base rejected before clone ----------
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack" \
  GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_URL_BASE="https://example.invalid/ravileal/nervature/gh-pages"
expect_rc "invalid-url-base" 1
expect_empty_stdout "invalid-url-base"
if [ ! -s "$STATE/git-argv.log" ]; then
  ok "invalid-url-base: rejected before any git/remote call"
else
  fail "invalid-url-base: git called: $(cat "$STATE/git-argv.log")"
fi
if grep -Fq "pkg_raw_base_at_commit" "$ERR" && grep -Fq "invalid pages URL base" "$ERR"; then
  ok "invalid-url-base: stderr names helper/invalid URL base"
else
  fail "invalid-url-base: stderr missing named error: $(cat "$ERR")"
fi

# ---------- 3. corrupted artifact/SHA256 mismatch ----------
make_packages "$STATE/pkgs-badsha" "1.14.0" "stable"
printf 'tampered\n' >>"$STATE/pkgs-badsha/nervature_1.14.0_amd64.deb"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-badsha" GITHUB_TOKEN="$TOKEN"
expect_rc "bad-sha256" 1
expect_empty_stdout "bad-sha256"
if [ ! -s "$STATE/git-argv.log" ] && [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "bad-sha256: rejected before any remote touch"
else
  fail "bad-sha256: remote touched"
fi
if grep -Fq "SHA256 mismatch" "$ERR"; then ok "bad-sha256: stderr names SHA256 mismatch"; else fail "bad-sha256: stderr missing SHA256 mismatch"; fi

# ---------- 3b. manifest pacman signature required and verified ----------
make_packages "$STATE/pkgs-nosigmeta" "1.14.0" "stable"
jq '(.artifacts[] | select(.format=="pacman")) |= del(.signature)' \
  "$STATE/pkgs-nosigmeta/packages.json" >"$STATE/pkgs-nosigmeta/packages.json.tmp"
mv "$STATE/pkgs-nosigmeta/packages.json.tmp" "$STATE/pkgs-nosigmeta/packages.json"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-nosigmeta" GITHUB_TOKEN="$TOKEN"
expect_rc "manifest-missing-pacman-signature" 1
expect_empty_stdout "manifest-missing-pacman-signature"
if [ ! -s "$STATE/git-argv.log" ] && [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "manifest-missing-pacman-signature: rejected before any remote touch"
else
  fail "manifest-missing-pacman-signature: remote touched"
fi
if grep -Fq "pacman signature" "$ERR"; then
  ok "manifest-missing-pacman-signature: stderr names pacman signature"
else
  fail "manifest-missing-pacman-signature: stderr missing pacman signature trace"
fi

make_packages "$STATE/pkgs-badsigsha" "1.14.0" "stable"
jq '(.artifacts[] | select(.format=="pacman") | .signature.sha256) = ("0" * 64)' \
  "$STATE/pkgs-badsigsha/packages.json" >"$STATE/pkgs-badsigsha/packages.json.tmp"
mv "$STATE/pkgs-badsigsha/packages.json.tmp" "$STATE/pkgs-badsigsha/packages.json"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-badsigsha" GITHUB_TOKEN="$TOKEN"
expect_rc "manifest-bad-pacman-sig-sha" 1
expect_empty_stdout "manifest-bad-pacman-sig-sha"
if [ ! -s "$STATE/git-argv.log" ] && [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "manifest-bad-pacman-sig-sha: rejected before any remote touch"
else
  fail "manifest-bad-pacman-sig-sha: remote touched"
fi
if grep -Fq "SHA256 mismatch for pacman signature" "$ERR"; then
  ok "manifest-bad-pacman-sig-sha: stderr names pacman signature SHA mismatch"
else
  fail "manifest-bad-pacman-sig-sha: stderr missing pacman signature SHA trace"
fi

make_packages "$STATE/pkgs-missingsigfile" "1.14.0" "stable"
rm -f "$STATE/pkgs-missingsigfile/nervature-1.14.0-1-x86_64.pkg.tar.zst.sig"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-missingsigfile" GITHUB_TOKEN="$TOKEN"
expect_rc "manifest-missing-pacman-sig-file" 1
expect_empty_stdout "manifest-missing-pacman-sig-file"
if [ ! -s "$STATE/git-argv.log" ] && [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "manifest-missing-pacman-sig-file: rejected before any remote touch"
else
  fail "manifest-missing-pacman-sig-file: remote touched"
fi
if grep -Fq "pacman signature" "$ERR"; then
  ok "manifest-missing-pacman-sig-file: stderr names pacman signature"
else
  fail "manifest-missing-pacman-sig-file: stderr missing pacman signature trace"
fi

# ---------- 4. missing index fails local validation before push ----------
reset_remote "$OLD_HEAD"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack" \
  GITHUB_TOKEN="$TOKEN" FAKE_APK_NO_INDEX=1
expect_rc "missing-index" 1
expect_empty_stdout "missing-index"
if ! grep -Fq ' push ' "$STATE/git-argv.log" && [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "missing-index: no push and remote unchanged"
else
  fail "missing-index: push happened: $(cat "$STATE/git-argv.log")"
fi
if grep -Fq "apk index failed" "$ERR"; then ok "missing-index: stderr names apk index failure"; else fail "missing-index: stderr missing index failure ($(tail -5 "$ERR"))"; fi

# ---------- 4b. signing failure before push leaves remote unchanged ----------
reset_remote "$OLD_HEAD"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack" \
  GITHUB_TOKEN="$TOKEN" FAKE_GPG_FAIL_CLEARSIGN=1
expect_rc "gpg-sign-fail" 1
expect_empty_stdout "gpg-sign-fail"
if ! grep -Fq ' push ' "$STATE/git-argv.log" && [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "gpg-sign-fail: no push and remote unchanged"
else
  fail "gpg-sign-fail: push happened"
fi
if grep -Fq "clearsign" "$ERR" || grep -Fq "signing" "$ERR"; then
  ok "gpg-sign-fail: stderr names signing failure"
else
  fail "gpg-sign-fail: stderr missing signing failure"
fi
expect_no_temp_left "gpg-sign-fail"

reset_remote "$OLD_HEAD"
run_publish EVENT_HUB_EVENT_ID=evt-1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-pack" \
  GITHUB_TOKEN="$TOKEN" FAKE_OPENSSL_FAIL_SIGN=1
expect_rc "apk-sign-fail" 1
expect_empty_stdout "apk-sign-fail"
if ! grep -Fq ' push ' "$STATE/git-argv.log" && [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "apk-sign-fail: no push and remote unchanged"
else
  fail "apk-sign-fail: push happened"
fi
if grep -Fq "RSA/SHA1" "$ERR" || grep -Fq "signing" "$ERR"; then
  ok "apk-sign-fail: stderr names APK signing failure"
else
  fail "apk-sign-fail: stderr missing APK signing failure"
fi
expect_no_temp_left "apk-sign-fail"

# ---------- 5. prerelease does not touch stable ----------
reset_remote "$OLD_HEAD"
make_packages "$STATE/pkgs-pre" "1.14.0-beta.1" "prerelease"
snapshot_stable refs/heads/gh-pages >"$STATE/stable-before.txt"
run_publish EVENT_HUB_EVENT_ID=evt-pre PIPELINE_PACKAGE_DIR="$STATE/pkgs-pre" GITHUB_TOKEN="$TOKEN"
expect_rc "prerelease-publish" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "prerelease-publish: exactly one stdout line"; else fail "prerelease-publish: stdout lines $(wc -l <"$OUT")"; fi
PRE_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
RAW_PRE_BASE="$RAW_ROOT/$PRE_HEAD"
expect_json "prerelease-publish: artifact contract" \
  '.kind=="packages" and .status=="published" and .channel=="prerelease"
   and .version=="1.14.0-beta.1" and .published==true and .promoted==false
   and .stable_updated==false and .backup_commit==$old and .published_commit==$new
   and (.artifacts|length)==4 and .smoke.passed==true and .smoke.post_push==true
   and (.artifacts[] | select(.format=="pacman") | .signature.name) == "nervature-1.14.0-beta.1-1-x86_64.pkg.tar.zst.sig"' \
  --arg old "$OLD_HEAD" --arg new "$PRE_HEAD"
if [ "$PRE_HEAD" != "$OLD_HEAD" ] && \
   [ "$(git --git-dir="$BARE" rev-list --parents -n1 refs/heads/gh-pages | awk '{print $2}')" = "$OLD_HEAD" ]; then
  ok "prerelease-publish: normal commit whose parent is the previous gh-pages commit"
else
  fail "prerelease-publish: commit is not a normal child of old head"
fi
snapshot_stable refs/heads/gh-pages >"$STATE/stable-after.txt"
if diff -u "$STATE/stable-before.txt" "$STATE/stable-after.txt" >/dev/null; then
  ok "prerelease-publish: stable files/indices/index.html byte-identical"
else
  fail "prerelease-publish: stable tree changed: $(diff -u "$STATE/stable-before.txt" "$STATE/stable-after.txt" | head -20)"
fi
checkout_remote "$STATE/pre-tree"
PRE_APT="$STATE/pre-tree/apt/prerelease/1.14.0-beta.1/dists/1.14.0-beta.1"
PRE_RPM="$STATE/pre-tree/rpm/prerelease/1.14.0-beta.1/repodata"
PRE_APK="$STATE/pre-tree/apk/prerelease/1.14.0-beta.1/x86_64"
PRE_PAC="$STATE/pre-tree/pacman/prerelease/1.14.0-beta.1"
if [ -f "$STATE/pre-tree/apt/prerelease/1.14.0-beta.1/pool/main/nervature_1.14.0-beta.1_amd64.deb" ] && \
   [ -f "$STATE/pre-tree/rpm/prerelease/1.14.0-beta.1/packages/nervature-1.14.0-beta.1-1.x86_64.rpm" ] && \
   [ -f "$PRE_APK/nervature-1.14.0_beta.1.apk" ] && \
   [ -f "$STATE/pre-tree/pacman/prerelease/1.14.0-beta.1/nervature-1.14.0-beta.1-1-x86_64.pkg.tar.zst" ] && \
   [ -f "$STATE/pre-tree/pacman/prerelease/1.14.0-beta.1/nervature-1.14.0-beta.1-1-x86_64.pkg.tar.zst.sig" ] && \
   [ -f "$PRE_APT/Release" ] && [ -f "$PRE_APT/InRelease" ] && [ -f "$PRE_APT/Release.gpg" ] && \
   [ -f "$PRE_APT/main/binary-amd64/InRelease" ] && [ -f "$PRE_APT/main/binary-amd64/Release.gpg" ] && \
   [ -f "$PRE_RPM/repomd.xml" ] && [ -f "$PRE_RPM/repomd.xml.asc" ] && \
   [ -f "$PRE_APK/APKINDEX.tar.gz" ] && \
   [ -f "$PRE_PAC/nervature.db.tar.gz" ] && [ -f "$PRE_PAC/nervature.db.tar.gz.sig" ] && \
   [ -f "$PRE_PAC/nervature.files.tar.gz" ] && [ -f "$PRE_PAC/nervature.files.tar.gz.sig" ] && \
   [ -f "$PRE_PAC/nervature.db" ] && [ ! -L "$PRE_PAC/nervature.db" ] && \
   [ -f "$PRE_PAC/nervature.db.sig" ] && [ ! -L "$PRE_PAC/nervature.db.sig" ] && \
   [ -f "$PRE_PAC/nervature.files" ] && [ ! -L "$PRE_PAC/nervature.files" ] && \
   [ -f "$PRE_PAC/nervature.files.sig" ] && [ ! -L "$PRE_PAC/nervature.files.sig" ] && \
   [ -f "$STATE/pre-tree/$EXPECTED_GPG_PUB_REL" ] && [ -f "$STATE/pre-tree/$EXPECTED_APK_PUB_REL" ]; then
  ok "prerelease-publish: versioned artifacts, signed metadata, APK layout and keys published in all 4 formats"
else
  fail "prerelease-publish: versioned/signed files missing"
fi
if [ -z "$(find "$PRE_PAC" -type l -print -quit)" ] && \
   cmp -s "$PRE_PAC/nervature.db.tar.gz" "$PRE_PAC/nervature.db" && \
   cmp -s "$PRE_PAC/nervature.db.tar.gz.sig" "$PRE_PAC/nervature.db.sig" && \
   cmp -s "$PRE_PAC/nervature.files.tar.gz" "$PRE_PAC/nervature.files" && \
   cmp -s "$PRE_PAC/nervature.files.tar.gz.sig" "$PRE_PAC/nervature.files.sig"; then
  ok "prerelease-publish: pacman db/files/sig aliases are regular content-matching copies (no symlinks)"
else
  fail "prerelease-publish: pacman tree still has symlinks or regular copy content mismatch"
fi
if [ -f "$STATE/pre-tree/apk/nervature_1.14.2_x86_64.apk" ] && \
   [ -f "$STATE/pre-tree/apk/APKINDEX.tar.gz" ] && \
   grep -Fq "1.14.2" "$STATE/pre-tree/apk/APKINDEX.tar.gz"; then
  ok "prerelease-publish: legacy flat APK stable files preserved"
else
  fail "prerelease-publish: prerelease touched legacy flat APK stable files"
fi
if grep -Fq -- "-----BEGIN PGP SIGNED MESSAGE-----" "$PRE_APT/InRelease" && \
   grep -Fq -- "-----BEGIN PGP SIGNATURE-----" "$PRE_APT/Release.gpg" && \
   grep -Fq -- "-----BEGIN PGP SIGNATURE-----" "$PRE_RPM/repomd.xml.asc" && \
   [ "$(head -c 2 "$PRE_APK/APKINDEX.tar.gz" | od -An -tx1 | tr -d ' \n')" = "1f8b" ]; then
  ok "prerelease-publish: signed metadata carries real armor/gzip signatures"
else
  fail "prerelease-publish: signed metadata fingerprints unexpected"
fi
if (cd "$STATE/pre-tree" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  ok "prerelease-publish: pushed SHA256SUMS verifies"
else
  fail "prerelease-publish: pushed SHA256SUMS invalid"
fi
if grep -Fq "  $EXPECTED_GPG_PUB_REL" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  $EXPECTED_APK_PUB_REL" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  apt/prerelease/1.14.0-beta.1/dists/1.14.0-beta.1/InRelease" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  rpm/prerelease/1.14.0-beta.1/repodata/repomd.xml.asc" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  apk/prerelease/1.14.0-beta.1/x86_64/APKINDEX.tar.gz" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.db.tar.gz" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.db.tar.gz.sig" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.db" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.db.sig" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.files.tar.gz" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.files.tar.gz.sig" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.files" "$STATE/pre-tree/SHA256SUMS" && \
   grep -Fq "  pacman/prerelease/1.14.0-beta.1/nervature.files.sig" "$STATE/pre-tree/SHA256SUMS"; then
  ok "prerelease-publish: SHA256SUMS covers keys and all signed indices/aliases"
else
  fail "prerelease-publish: SHA256SUMS missing keys/signed indices"
fi
if [ "$(grep -c '^argv' "$STATE/docker-argv.log")" = "4" ] && \
   [ "$(grep -c '^repo$' "$STATE/docker-mode.log")" = "4" ] && \
   [ "$(grep -c ' run --rm -i ' "$STATE/docker-argv.log")" = "4" ] && \
   ! grep -Fq -- ' -v ' "$STATE/docker-argv.log" && \
   [ "$(grep -c '^stdin_ok=1$' "$STATE/docker-stdin.log")" = "4" ] && \
   [ "$(grep -c '^keys_dir_ok=1$' "$STATE/docker-keys.log")" = "4" ] && \
   grep -Fq "$RAW_PRE_BASE/apt/prerelease/1.14.0-beta.1" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_PRE_BASE/rpm/prerelease/1.14.0-beta.1" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_PRE_BASE/apk/prerelease/1.14.0-beta.1" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_PRE_BASE/pacman/prerelease/1.14.0-beta.1" "$STATE/docker-argv.log" && \
   ! grep -Fq "$URL_BASE" "$STATE/docker-argv.log"; then
  ok "prerelease-publish: signed repo smoke installed all 4 formats from commit-pinned prerelease URLs"
else
  fail "prerelease-publish: signed repo smoke calls unexpected"
fi
if grep -Fq 'signed-by=' "$STATE/docker-argv.log" && \
   grep -Fq 'apt-get update >/dev/null; apt-get install -y --no-install-recommends ca-certificates >/dev/null; mkdir -p /etc/apt/keyrings' "$STATE/docker-argv.log" && \
   grep -Fq 'gpgcheck=1' "$STATE/docker-argv.log" && \
   grep -Fq 'repo_gpgcheck=1' "$STATE/docker-argv.log" && \
   grep -Fq 'SigLevel = Required DatabaseOptional' "$STATE/docker-argv.log" && \
   grep -Fq 'pacman-key --lsign-key "$fpr"' "$STATE/docker-argv.log" && \
   ! grep -Fq 'GNUPGHOME' "$STATE/docker-argv.log" && \
   grep -Fq "$(basename -- "$EXPECTED_APK_PUB_REL")" "$STATE/docker-argv.log" && \
   ! grep -Fqi -- 'verify-peer' "$STATE/docker-argv.log" && \
   ! grep -Fq -- '--allow-untrusted' "$STATE/docker-argv.log" && \
   ! grep -Fq 'trusted=yes' "$STATE/docker-argv.log" && \
   ! grep -Fq 'gpgcheck=0' "$STATE/docker-argv.log" && \
   ! grep -Fq 'SigLevel = Never' "$STATE/docker-argv.log"; then
  ok "prerelease-publish: repo smoke installs ca-certificates before HTTPS APT and verifies signatures without trust bypass"
else
  fail "prerelease-publish: repo smoke instructions missing ca-certificates ordering/verification or use bypass"
fi
if grep -Fq "$RAW_PRE_BASE/$EXPECTED_GPG_PUB_REL" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_PRE_BASE/SHA256SUMS" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_PRE_BASE/apt/prerelease/1.14.0-beta.1/dists/1.14.0-beta.1/InRelease" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_PRE_BASE/rpm/prerelease/1.14.0-beta.1/repodata/repomd.xml.asc" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_PRE_BASE/apk/prerelease/1.14.0-beta.1/x86_64/APKINDEX.tar.gz" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_PRE_BASE/pacman/prerelease/1.14.0-beta.1/nervature.db.tar.gz.sig" "$STATE/curl-urls.log" && \
   ! grep -Fq "$URL_BASE" "$STATE/curl-urls.log"; then
  ok "prerelease-publish: post-push smoke fetched keys, SHA256SUMS and signed indices from commit-pinned URLs"
else
  fail "prerelease-publish: post-push smoke URL fetch list unexpected"
fi
expect_no_temp_left "prerelease-publish"
expect_no_token "prerelease-publish"

# ---------- 6. stable publishes artifacts then promotes indices after smoke ----------
# add a legacy key on the remote first to prove keys/ stays append-only
git clone -q --branch gh-pages "$BARE" "$STATE/keyseed"
mkdir -p "$STATE/keyseed/keys"
printf 'legacy old key\n' >"$STATE/keyseed/keys/nervature--legacy.asc"
git -C "$STATE/keyseed" add -- keys/nervature--legacy.asc
git -C "$STATE/keyseed" -c user.name="test" -c user.email="test@example.invalid" \
  -c commit.gpgsign=false commit -q -m "seed legacy key"
git -C "$STATE/keyseed" push -q origin gh-pages:gh-pages
BASE_STABLE=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
make_packages "$STATE/pkgs-stable" "1.14.0" "stable"
run_publish EVENT_HUB_EVENT_ID=evt-stable PIPELINE_PACKAGE_DIR="$STATE/pkgs-stable" GITHUB_TOKEN="$TOKEN"
expect_rc "stable-publish" 0
if ! grep -Fq "missing ']'" "$ERR"; then
  ok "stable-publish: no shell conditional warning on stderr"
else
  fail "stable-publish: stderr still has shell conditional warning: $(grep -F "missing ']'" "$ERR" | head -1)"
fi
STABLE_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
expect_json "stable-publish: artifact contract" \
  '.kind=="packages" and .channel=="stable" and .version=="1.14.0"
   and .published==true and .promoted==true and .stable_updated==true
   and .backup_commit==$old and .published_commit==$new
   and (.artifacts|length)==4 and (.artifacts[0].path|startswith("apt/pool/main/"))
   and (.artifacts[] | select(.format=="pacman") | .signature.name) == "nervature-1.14.0-1-x86_64.pkg.tar.zst.sig"' \
  --arg old "$BASE_STABLE" --arg new "$STABLE_HEAD"
if [ "$(git --git-dir="$BARE" rev-list --count "$BASE_STABLE..$STABLE_HEAD")" = "2" ]; then
  ok "stable-publish: two commits (artifacts, then stable promotion)"
else
  fail "stable-publish: expected 2 commits, got $(git --git-dir="$BARE" rev-list --count "$BASE_STABLE..$STABLE_HEAD")"
fi
PHASE1=$(git --git-dir="$BARE" rev-list --reverse "$BASE_STABLE..$STABLE_HEAD" | sed -n '1p')
RAW_PHASE1_BASE="$RAW_ROOT/$PHASE1"
RAW_STABLE_BASE="$RAW_ROOT/$STABLE_HEAD"
if git --git-dir="$BARE" log --format=%s "$BASE_STABLE..$STABLE_HEAD" | grep -Fq "Promote stable package indices for nervature 1.14.0" && \
   git --git-dir="$BARE" log --format=%s "$BASE_STABLE..$STABLE_HEAD" | grep -Fq "Publish nervature 1.14.0 packages"; then
  ok "stable-publish: promotion is a separate audit commit after artifact smoke"
else
  fail "stable-publish: commit subjects unexpected: $(git --git-dir="$BARE" log --format=%s "$BASE_STABLE..$STABLE_HEAD")"
fi
if git --git-dir="$BARE" cat-file -e "$PHASE1:apt/pool/main/nervature_1.14.0_amd64.deb" 2>/dev/null && \
   git --git-dir="$BARE" cat-file -e "$PHASE1:rpm/packages/nervature-1.14.0-1.x86_64.rpm" 2>/dev/null && \
   git --git-dir="$BARE" cat-file -e "$PHASE1:apk/x86_64/nervature-1.14.0.apk" 2>/dev/null && \
   git --git-dir="$BARE" cat-file -e "$PHASE1:pacman/nervature-1.14.0-1-x86_64.pkg.tar.zst" 2>/dev/null && \
   git --git-dir="$BARE" cat-file -e "$PHASE1:pacman/nervature-1.14.0-1-x86_64.pkg.tar.zst.sig" 2>/dev/null && \
   git --git-dir="$BARE" cat-file -e "$PHASE1:$EXPECTED_GPG_PUB_REL" 2>/dev/null && \
   git --git-dir="$BARE" cat-file -e "$PHASE1:$EXPECTED_APK_PUB_REL" 2>/dev/null; then
  ok "stable-publish: phase 1 commit carries artifacts, pacman .sig and keys"
else
  fail "stable-publish: phase 1 commit missing artifacts/sig/keys"
fi
if ! git --git-dir="$BARE" cat-file -e "$PHASE1:apt/dists/stable/InRelease" 2>/dev/null && \
   ! git --git-dir="$BARE" cat-file -e "$PHASE1:rpm/repodata/repomd.xml.asc" 2>/dev/null && \
   ! git --git-dir="$BARE" cat-file -e "$PHASE1:apk/x86_64/APKINDEX.tar.gz" 2>/dev/null && \
   ! git --git-dir="$BARE" cat-file -e "$PHASE1:pacman/nervature.files.tar.gz.sig" 2>/dev/null; then
  ok "stable-publish: phase 1 does not publish signed indices"
else
  fail "stable-publish: phase 1 unexpectedly published signed indices"
fi
if [ "$(git --git-dir="$BARE" rev-parse "$PHASE1:apt/dists/stable/Release")" = "$(git --git-dir="$BARE" rev-parse "$BASE_STABLE:apt/dists/stable/Release")" ] && \
   [ "$(git --git-dir="$BARE" rev-parse "$PHASE1:apt/dists/stable/main/binary-amd64/Release")" = "$(git --git-dir="$BARE" rev-parse "$BASE_STABLE:apt/dists/stable/main/binary-amd64/Release")" ] && \
   [ "$(git --git-dir="$BARE" rev-parse "$PHASE1:rpm/repodata/repomd.xml")" = "$(git --git-dir="$BARE" rev-parse "$BASE_STABLE:rpm/repodata/repomd.xml")" ] && \
   [ "$(git --git-dir="$BARE" rev-parse "$PHASE1:apk/APKINDEX.tar.gz")" = "$(git --git-dir="$BARE" rev-parse "$BASE_STABLE:apk/APKINDEX.tar.gz")" ]; then
  ok "stable-publish: phase 1 keeps old stable indices byte-identical"
else
  fail "stable-publish: phase 1 changed old stable indices"
fi
rm -rf "$STATE/phase1-tree"; mkdir -p "$STATE/phase1-tree"
git --git-dir="$BARE" archive "$PHASE1" | tar -x -C "$STATE/phase1-tree"
if (cd "$STATE/phase1-tree" && sha256sum -c SHA256SUMS >/dev/null 2>&1) && \
   grep -Fq "  $EXPECTED_GPG_PUB_REL" "$STATE/phase1-tree/SHA256SUMS" && \
   grep -Fq "  $EXPECTED_APK_PUB_REL" "$STATE/phase1-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature-1.14.0-1-x86_64.pkg.tar.zst.sig" "$STATE/phase1-tree/SHA256SUMS"; then
  ok "stable-publish: phase 1 SHA256SUMS verifies and covers keys and pacman .sig"
else
  fail "stable-publish: phase 1 SHA256SUMS invalid"
fi
checkout_remote "$STATE/stable-tree"
if (cd "$STATE/stable-tree" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  ok "stable-publish: pushed SHA256SUMS verifies"
else
  fail "stable-publish: pushed SHA256SUMS invalid"
fi
if [ -f "$STATE/stable-tree/apt/pool/main/nervature_1.14.0_amd64.deb" ] && \
   grep -Fq "1.14.0" "$STATE/stable-tree/apt/dists/stable/main/binary-amd64/Packages" && \
   grep -Fq "1.14.0" "$STATE/stable-tree/rpm/repodata/repomd.xml" && \
   grep -Fq "1.14.0" "$STATE/stable-tree/apk/x86_64/APKINDEX.tar.gz" && \
   grep -Fq "1.14.0" "$STATE/stable-tree/pacman/nervature.db.tar.gz"; then
  ok "stable-publish: artifact stored and all 4 stable indices carry new version"
else
  fail "stable-publish: stable artifact/index content mismatch"
fi
if [ -f "$STATE/stable-tree/apt/dists/stable/InRelease" ] && \
   [ -f "$STATE/stable-tree/apt/dists/stable/Release.gpg" ] && \
   [ -f "$STATE/stable-tree/apt/dists/stable/main/binary-amd64/InRelease" ] && \
   [ -f "$STATE/stable-tree/apt/dists/stable/main/binary-amd64/Release.gpg" ] && \
   [ -f "$STATE/stable-tree/rpm/repodata/repomd.xml.asc" ] && \
   [ -f "$STATE/stable-tree/apk/x86_64/APKINDEX.tar.gz" ] && \
   [ -f "$STATE/stable-tree/pacman/nervature.db.tar.gz.sig" ] && \
   [ -f "$STATE/stable-tree/pacman/nervature.files.tar.gz" ] && \
   [ -f "$STATE/stable-tree/pacman/nervature.files.tar.gz.sig" ] && \
   [ -f "$STATE/stable-tree/pacman/nervature.db" ] && [ ! -L "$STATE/stable-tree/pacman/nervature.db" ] && \
   [ -f "$STATE/stable-tree/pacman/nervature.db.sig" ] && [ ! -L "$STATE/stable-tree/pacman/nervature.db.sig" ] && \
   [ -f "$STATE/stable-tree/pacman/nervature.files" ] && [ ! -L "$STATE/stable-tree/pacman/nervature.files" ] && \
   [ -f "$STATE/stable-tree/pacman/nervature.files.sig" ] && [ ! -L "$STATE/stable-tree/pacman/nervature.files.sig" ] && \
   [ -f "$STATE/stable-tree/$EXPECTED_GPG_PUB_REL" ] && \
   [ -f "$STATE/stable-tree/$EXPECTED_APK_PUB_REL" ]; then
  ok "stable-publish: signed indices, pacman db/files/sig regular copies and keys promoted"
else
  fail "stable-publish: promoted signed metadata missing"
fi
if [ -z "$(find "$STATE/stable-tree/pacman" -type l -print -quit)" ] && \
   [ -z "$(git --git-dir="$BARE" ls-tree -r refs/heads/gh-pages -- pacman | awk '$1 == "120000" { print $4 }')" ] && \
   cmp -s "$STATE/stable-tree/pacman/nervature.db.tar.gz" "$STATE/stable-tree/pacman/nervature.db" && \
   cmp -s "$STATE/stable-tree/pacman/nervature.db.tar.gz.sig" "$STATE/stable-tree/pacman/nervature.db.sig" && \
   cmp -s "$STATE/stable-tree/pacman/nervature.files.tar.gz" "$STATE/stable-tree/pacman/nervature.files" && \
   cmp -s "$STATE/stable-tree/pacman/nervature.files.tar.gz.sig" "$STATE/stable-tree/pacman/nervature.files.sig"; then
  ok "stable-publish: pacman aliases are regular content-matching copies and Git tree has no symlinks"
else
  fail "stable-publish: pacman symlink present, Git symlink mode, or regular copy content mismatch"
fi
if [ -f "$STATE/stable-tree/keys/nervature--legacy.asc" ] && \
   grep -Fq "  keys/nervature--legacy.asc" "$STATE/stable-tree/SHA256SUMS" && \
   [ "$(cat "$STATE/stable-tree/keys/nervature--legacy.asc")" = "legacy old key" ]; then
  ok "stable-publish: keys/ append-only preserves legacy public key"
else
  fail "stable-publish: legacy key not preserved in keys/"
fi
if [ ! -e "$STATE/stable-tree/apk/nervature_1.14.2_x86_64.apk" ] && \
   [ ! -e "$STATE/stable-tree/apk/APKINDEX.tar.gz" ]; then
  ok "stable-publish: legacy flat APK files removed on stable promotion"
else
  fail "stable-publish: legacy flat APK files still present"
fi
if grep -Fq 'signed-by=' "$STATE/stable-tree/index.html" && \
   grep -Fq 'gpgcheck=1' "$STATE/stable-tree/index.html" && \
   grep -Fq 'repo_gpgcheck=1' "$STATE/stable-tree/index.html" && \
   grep -Fq "$EXPECTED_KEYID" "$STATE/stable-tree/index.html" && \
   grep -Fq "nervature-apk-${EXPECTED_APK_ID}.rsa.pub" "$STATE/stable-tree/index.html" && \
   ! grep -Fi -e 'trusted=yes' -e 'gpgcheck=0' -e '--allow-untrusted' -e 'SigLevel = Never' -e 'currently unsigned' "$STATE/stable-tree/index.html" >/dev/null; then
  ok "stable-publish: index.html documents signed install without trust bypass"
else
  fail "stable-publish: index.html missing signed instructions or has trust bypass"
fi
if grep -Fq "  $EXPECTED_GPG_PUB_REL" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  $EXPECTED_APK_PUB_REL" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  apt/dists/stable/InRelease" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  apt/dists/stable/Release.gpg" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  rpm/repodata/repomd.xml.asc" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  apk/x86_64/APKINDEX.tar.gz" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db.sig" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db.tar.gz" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.db.tar.gz.sig" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files.sig" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files.tar.gz" "$STATE/stable-tree/SHA256SUMS" && \
   grep -Fq "  pacman/nervature.files.tar.gz.sig" "$STATE/stable-tree/SHA256SUMS"; then
  ok "stable-publish: SHA256SUMS covers keys and all signed indices/aliases"
else
  fail "stable-publish: SHA256SUMS missing keys/signed indices"
fi
if grep -Fq "$RAW_PHASE1_BASE/apt/pool/main/nervature_1.14.0_amd64.deb" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_PHASE1_BASE/$EXPECTED_GPG_PUB_REL" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_PHASE1_BASE/SHA256SUMS" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_STABLE_BASE/apt/dists/stable/Release" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_STABLE_BASE/rpm/repodata/repomd.xml" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_STABLE_BASE/apt/dists/stable/InRelease" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_STABLE_BASE/rpm/repodata/repomd.xml.asc" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_STABLE_BASE/$EXPECTED_GPG_PUB_REL" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_STABLE_BASE/pacman/nervature-1.14.0-1-x86_64.pkg.tar.zst.sig" "$STATE/curl-urls.log" && \
   grep -Fq "$RAW_STABLE_BASE/index.html" "$STATE/curl-urls.log" && \
   ! grep -Fq "$URL_BASE" "$STATE/curl-urls.log"; then
  ok "stable-publish: post-push smoke fetched artifacts, keys and signed metadata via commit-pinned URLs"
else
  fail "stable-publish: stable smoke URL fetch list unexpected"
fi
if [ "$(grep -c '^argv' "$STATE/docker-argv.log")" = "8" ] && \
   [ "$(grep -c '^artifact$' "$STATE/docker-mode.log")" = "4" ] && \
   [ "$(grep -c '^repo$' "$STATE/docker-mode.log")" = "4" ] && \
   [ "$(grep -c ' run --rm -i ' "$STATE/docker-argv.log")" = "8" ] && \
   ! grep -Fq -- ' -v ' "$STATE/docker-argv.log" && \
   [ "$(grep -c '^stdin_ok=1$' "$STATE/docker-stdin.log")" = "8" ] && \
   [ "$(grep -c '^keys_dir_ok=1$' "$STATE/docker-keys.log")" = "8" ] && \
   grep -Fq 'pkg/nervature-1.14.0-1-x86_64.pkg.tar.zst' "$STATE/docker-members.log" && \
   grep -Fq 'pkg/nervature-1.14.0-1-x86_64.pkg.tar.zst.sig' "$STATE/docker-members.log"; then
  ok "stable-publish: 4 signed artifact smokes then 4 signed repo smokes with public keys"
else
  fail "stable-publish: stable smoke docker calls unexpected"
fi
if grep -Fq 'gpg --homedir "$verify_home" --batch --verify "/pkg/$1.sig" "/pkg/$1"' "$STATE/docker-argv.log" && \
   grep -Fq 'pacman-key --init' "$STATE/docker-argv.log" && \
   grep -Fq 'pacman-key --add "/keys/$3"' "$STATE/docker-argv.log" && \
   grep -Fq 'pacman-key --lsign-key "$fpr"' "$STATE/docker-argv.log" && \
   grep -Fq 'pacman -U --noconfirm "/pkg/$1"' "$STATE/docker-argv.log" && \
   ! grep -Fq 'GNUPGHOME' "$STATE/docker-argv.log"; then
  ok "stable-publish: local artifact pacman smoke verifies .sig in temp homedir and lsigns key in pacman keyring"
else
  fail "stable-publish: local artifact pacman smoke script misses temp-homedir verify/lsign or exports GNUPGHOME"
fi
if grep -Fq "$RAW_STABLE_BASE/apt" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_STABLE_BASE/rpm" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_STABLE_BASE/apk" "$STATE/docker-argv.log" && \
   grep -Fq "$RAW_STABLE_BASE/pacman" "$STATE/docker-argv.log" && \
   grep -Fq 'apt-get update >/dev/null; apt-get install -y --no-install-recommends ca-certificates >/dev/null; mkdir -p /etc/apt/keyrings' "$STATE/docker-argv.log" && \
   ! grep -Fq "$URL_BASE" "$STATE/docker-argv.log" && \
   ! grep -Fqi -- 'verify-peer' "$STATE/docker-argv.log" && \
   ! grep -Fq -- '--allow-untrusted' "$STATE/docker-argv.log" && \
   ! grep -Fq 'trusted=yes' "$STATE/docker-argv.log" && \
   ! grep -Fq 'gpgcheck=0' "$STATE/docker-argv.log" && \
   ! grep -Fq 'SigLevel = Never' "$STATE/docker-argv.log"; then
  ok "stable-publish: repo smoke uses stable commit-pinned URLs, ca-certificates before HTTPS, and no trust bypass"
else
  fail "stable-publish: stable repo smoke URLs/instructions unexpected"
fi
if [ "$(grep -c -- " $(basename -- "$EXPECTED_GPG_PUB_REL") " "$STATE/docker-argv.log")" = "4" ] && \
   ! grep -Fq "nervature--legacy.asc" "$STATE/docker-argv.log"; then
  ok "stable-publish: repo smoke prefers active public key over lexicographic legacy key"
else
  fail "stable-publish: repo smoke picked legacy key instead of active key"
fi
if grep -Fq "push origin HEAD:refs/heads/gh-pages" "$STATE/git-argv.log" && \
   ! grep -Fq -- "--force" "$STATE/git-argv.log" && ! grep -Fq "force_orphan" "$STATE/git-argv.log"; then
  ok "stable-publish: normal fast-forward push (no force)"
else
  fail "stable-publish: push argv unexpected: $(cat "$STATE/git-argv.log")"
fi
expect_no_temp_left "stable-publish"
expect_no_token "stable-publish"

# ---------- 7. rollback when artifact URL smoke fails (phase 1) ----------
reset_remote "$OLD_HEAD"
make_packages "$STATE/pkgs-rb1" "1.14.0" "stable"
run_publish EVENT_HUB_EVENT_ID=evt-rb1 PIPELINE_PACKAGE_DIR="$STATE/pkgs-rb1" \
  GITHUB_TOKEN="$TOKEN" FAKE_CURL_CORRUPT_PATH="nervature_1.14.0_amd64.deb"
expect_rc "rollback-artifact-smoke" 1
expect_empty_stdout "rollback-artifact-smoke"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "rollback-artifact-smoke: remote restored to previous commit"
else
  fail "rollback-artifact-smoke: remote is $(git --git-dir="$BARE" rev-parse refs/heads/gh-pages), wanted $OLD_HEAD"
fi
if grep -Fq "rollback verified" "$ERR"; then ok "rollback-artifact-smoke: stderr confirms rollback"; else fail "rollback-artifact-smoke: rollback not confirmed: $(tail -8 "$ERR")"; fi
if ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "1.14.0"; then
  ok "rollback-artifact-smoke: new 1.14.0 files absent after rollback"
else
  fail "rollback-artifact-smoke: new files still on remote after rollback"
fi
if ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "$EXPECTED_GPG_PUB_REL" && \
   ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "pacman/nervature-1.14.0-1-x86_64.pkg.tar.zst.sig"; then
  ok "rollback-artifact-smoke: phase 1 keys and .sig removed by rollback"
else
  fail "rollback-artifact-smoke: phase 1 keys/.sig still on remote after rollback"
fi
if [ "$(grep -c '^argv' "$STATE/docker-argv.log")" = "0" ]; then
  ok "rollback-artifact-smoke: docker smoke not reached (sha mismatch caught first)"
else
  fail "rollback-artifact-smoke: docker called unexpectedly"
fi
expect_no_temp_left "rollback-artifact-smoke"
expect_no_token "rollback-artifact-smoke"

# ---------- 8. rollback when promotion/index URL smoke fails (phase 2) ----------
reset_remote "$OLD_HEAD"
snapshot_stable refs/heads/gh-pages >"$STATE/old-stable-tree.txt"
make_packages "$STATE/pkgs-rb2" "1.14.0" "stable"
run_publish EVENT_HUB_EVENT_ID=evt-rb2 PIPELINE_PACKAGE_DIR="$STATE/pkgs-rb2" \
  GITHUB_TOKEN="$TOKEN" FAKE_CURL_CORRUPT_PATH="rpm/repodata/repomd.xml"
expect_rc "rollback-index-smoke" 1
expect_empty_stdout "rollback-index-smoke"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "rollback-index-smoke: remote restored to previous commit after promotion failure"
else
  fail "rollback-index-smoke: remote is $(git --git-dir="$BARE" rev-parse refs/heads/gh-pages), wanted $OLD_HEAD"
fi
snapshot_stable refs/heads/gh-pages >"$STATE/old-stable-after.txt"
if diff -u "$STATE/old-stable-tree.txt" "$STATE/old-stable-after.txt" >/dev/null; then
  ok "rollback-index-smoke: old stable tree/indices restored byte-identically"
else
  fail "rollback-index-smoke: old stable tree differs after rollback"
fi
if [ "$(grep -c '^argv' "$STATE/docker-argv.log")" = "4" ]; then
  ok "rollback-index-smoke: artifact smoke ran before promotion; failure came from index smoke"
else
  fail "rollback-index-smoke: expected 4 artifact installs, got $(grep -c '^argv' "$STATE/docker-argv.log")"
fi
if grep -Fq "push origin HEAD:refs/heads/gh-pages" "$STATE/git-argv.log" && \
   grep -Fq -- "--force-with-lease=refs/heads/gh-pages:" "$STATE/git-argv.log"; then
  ok "rollback-index-smoke: rollback used force-with-lease"
else
  fail "rollback-index-smoke: rollback argv missing force-with-lease: $(cat "$STATE/git-argv.log")"
fi
seen_different=0
while IFS= read -r h; do
  [ -n "$h" ] && [ "$h" != "$OLD_HEAD" ] && seen_different=1
done <"$STATE/observed-heads.log"
if [ "$seen_different" = "1" ]; then
  ok "rollback-index-smoke: remote had advanced during smoke then rolled back"
else
  fail "rollback-index-smoke: remote never advanced before rollback"
fi
if grep -Fq "rollback verified" "$ERR"; then ok "rollback-index-smoke: stderr confirms rollback"; else fail "rollback-index-smoke: rollback not confirmed: $(tail -8 "$ERR")"; fi
if ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "$EXPECTED_GPG_PUB_REL" && \
   ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "pacman/nervature-1.14.0-1-x86_64.pkg.tar.zst.sig"; then
  ok "rollback-index-smoke: keys and .sig from both phases removed"
else
  fail "rollback-index-smoke: keys/.sig still on remote after rollback"
fi
expect_no_temp_left "rollback-index-smoke"
expect_no_token "rollback-index-smoke"

# ---------- 8b. rollback when signed repo smoke fails in phase 2 ----------
reset_remote "$OLD_HEAD"
make_packages "$STATE/pkgs-rb4" "1.14.0" "stable"
run_publish EVENT_HUB_EVENT_ID=evt-rb4 PIPELINE_PACKAGE_DIR="$STATE/pkgs-rb4" \
  GITHUB_TOKEN="$TOKEN" FAKE_DOCKER_FAIL_REPO=1
expect_rc "rollback-repo-smoke" 1
expect_empty_stdout "rollback-repo-smoke"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "rollback-repo-smoke: remote restored to previous commit"
else
  fail "rollback-repo-smoke: remote not restored"
fi
if grep -Fq "rollback verified" "$ERR"; then ok "rollback-repo-smoke: stderr confirms rollback"; else fail "rollback-repo-smoke: rollback not confirmed"; fi
if [ "$(grep -c '^artifact$' "$STATE/docker-mode.log")" = "4" ] && \
   [ "$(grep -c '^repo$' "$STATE/docker-mode.log")" = "1" ]; then
  ok "rollback-repo-smoke: phase 1 artifact smoke ran, phase 2 repo smoke failed"
else
  fail "rollback-repo-smoke: docker smoke sequence unexpected"
fi
if grep -Fq -- "--force-with-lease=refs/heads/gh-pages:" "$STATE/git-argv.log" && \
   ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "$EXPECTED_GPG_PUB_REL"; then
  ok "rollback-repo-smoke: force-with-lease removed keys/artifacts of both phases"
else
  fail "rollback-repo-smoke: rollback not verified or keys remained"
fi
expect_no_temp_left "rollback-repo-smoke"
expect_no_token "rollback-repo-smoke"

# ---------- 9. rollback when docker install smoke fails after push ----------
reset_remote "$OLD_HEAD"
make_packages "$STATE/pkgs-rb3" "1.14.0-beta.9" "prerelease"
run_publish EVENT_HUB_EVENT_ID=evt-rb3 PIPELINE_PACKAGE_DIR="$STATE/pkgs-rb3" \
  GITHUB_TOKEN="$TOKEN" FAKE_DOCKER_FAIL=1
expect_rc "rollback-docker-smoke" 1
expect_empty_stdout "rollback-docker-smoke"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "rollback-docker-smoke: remote restored to previous commit"
else
  fail "rollback-docker-smoke: remote not restored"
fi
if grep -Fq "rollback verified" "$ERR"; then ok "rollback-docker-smoke: stderr confirms rollback"; else fail "rollback-docker-smoke: rollback not confirmed"; fi
if ! git --git-dir="$BARE" ls-tree -r --name-only refs/heads/gh-pages | grep -Fq "$EXPECTED_GPG_PUB_REL"; then
  ok "rollback-docker-smoke: prerelease keys removed by rollback"
else
  fail "rollback-docker-smoke: prerelease keys remained after rollback"
fi
expect_no_temp_left "rollback-docker-smoke"
expect_no_token "rollback-docker-smoke"

# ---------- 10. global leak/temp checks ----------
if [ ! -s "$STATE/secret-leak.log" ]; then
  ok "all runs: no secret/base64/private key material in stdout/stderr/argv logs"
else
  fail "all runs: secret or private key material leaked into logs"
fi
expect_no_temp_left "final"

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
