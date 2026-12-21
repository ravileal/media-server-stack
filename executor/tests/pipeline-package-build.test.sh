#!/bin/bash
# ============================================================
# pipeline-package-build.test.sh — contract of scripts/pipeline-package-build.sh.
#
# Runs the real script with fake git/cargo/nfpm/docker stand-ins and a temporary
# output dir (no network, no real build, no real container). Proves the release
# version is applied only in the temp checkout, cargo runs --release --locked,
# the 4 distro packages + tarball/SHA256 sums are emitted, local install smoke
# runs for all 4 formats, failures leave no artifact on stdout, and the token
# never reaches argv/stdout/stderr.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-package-build.sh"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-package-build-test.XXXXXX")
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

mkdir -p "$STATE/bin" "$STATE/source/packaging" "$STATE/tmp" "$GEN_GNUPGHOME"
chmod 700 "$GEN_GNUPGHOME"
export FAKE_STATE="$STATE"
export FAKE_SOURCE="$STATE/source"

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
  printf 'FAIL - could not generate ephemeral GPG key for build test\n'
  exit 1
fi
"$REAL_GPG" --batch --no-tty --homedir "$GEN_GNUPGHOME" \
  --pinentry-mode loopback --passphrase-file "$STATE/gpg-pass" \
  --export-secret-keys --armor "$FPR" >"$STATE/gpg-private.asc" 2>/dev/null
"$REAL_GPGCONF" --homedir "$GEN_GNUPGHOME" --kill all >/dev/null 2>&1 || true
"$REAL_OPENSSL" genrsa -traditional -aes256 -passout "file:$STATE/apk-pass" \
  -out "$STATE/apk-private.rsa" 2048 >/dev/null 2>&1
chmod 600 "$STATE/gpg-private.asc" "$STATE/apk-private.rsa"
GPG_B64=$(base64 <"$STATE/gpg-private.asc" | tr -d '\n')
APK_B64=$(base64 <"$STATE/apk-private.rsa" | tr -d '\n')
GPG_PASS_SHA=$(printf '%s' "$GPG_PASS" | "$REAL_SHA256SUM" | awk '{print $1}')
APK_PASS_SHA=$(printf '%s' "$APK_PASS" | "$REAL_SHA256SUM" | awk '{print $1}')
SECRET_VARS=(PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
  PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE)
SECRET_VALS=("$GPG_B64" "$GPG_PASS" "$APK_B64" "$APK_PASS")
SIGN_ENVS=(PIPELINE_PACKAGE_GPG_KEY_B64="$GPG_B64" \
  PIPELINE_PACKAGE_GPG_PASSPHRASE="$GPG_PASS" \
  PIPELINE_PACKAGE_APK_KEY_B64="$APK_B64" \
  PIPELINE_PACKAGE_APK_PASSPHRASE="$APK_PASS")
: >"$STATE/secret-leak.log"

SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
printf '%s\n' "$SHA" >"$STATE/head-sha"
printf '[package]\nname = "nervature"\nversion = "1.1.0"\nedition = "2021"\n' >"$STATE/source/Cargo.toml"
printf '[[package]]\nname = "nervature"\nversion = "1.1.0"\n' >"$STATE/source/Cargo.lock"
printf 'name: nervature\nversion: ${VERSION}\n' >"$STATE/source/packaging/nfpm.yaml"
TOKEN="s3cr3t-package-build-token"

cat >"$STATE/bin/git" <<'EOF'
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
for v in NFPM_SIGN_KEY_FILE NFPM_APK_KEY_FILE NFPM_PASSPHRASE NFPM_APK_PASSPHRASE; do
  if [ -n "${!v:-}" ]; then printf 'git:%s set\n' "$v" >>"$state/other-nfpm-env.log"; fi
done
dir=""
cmd="${1:-}"
if [ "$cmd" = "-C" ]; then
  dir="$2"
  shift 2
  cmd="${1:-}"
fi
case "$cmd" in
  clone)
    if [ -e "$state/fail-clone" ]; then
      printf 'fake git: clone failed\n' >&2
      exit 1
    fi
    dest="${!#}"
    mkdir -p "$dest"
    cp -a "${FAKE_SOURCE:?}/." "$dest/"
    ;;
  rev-parse)
    cat "$state/head-sha"
    ;;
  *)
    printf 'fake git: unexpected command: %s\n' "$*" >&2
    exit 2
    ;;
esac
EOF

cat >"$STATE/bin/cargo" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/cargo-argv.log"
pwd >>"$state/cargo-cwd.log"
for v in NFPM_SIGN_KEY_FILE NFPM_APK_KEY_FILE NFPM_PASSPHRASE NFPM_APK_PASSPHRASE; do
  if [ -n "${!v:-}" ]; then printf 'cargo:%s set\n' "$v" >>"$state/other-nfpm-env.log"; fi
done
if [ -f Cargo.toml ]; then cp Cargo.toml "$state/cargo-toml-seen"; fi
if [ -f Cargo.lock ]; then cp Cargo.lock "$state/cargo-lock-seen"; fi
if [ -e "$state/fail-cargo" ]; then
  printf 'fake cargo: build failed\n' >&2
  exit 1
fi
mkdir -p target/x86_64-unknown-linux-musl/release
for bin in nervature nrv nerv_mcp; do
  printf '#!/bin/sh\necho %s musl-fake\n' "$bin" >"target/x86_64-unknown-linux-musl/release/$bin"
  chmod +x "target/x86_64-unknown-linux-musl/release/$bin"
done
if [ -e "$state/fail-cargo-missing-nrv" ]; then
  rm -f target/x86_64-unknown-linux-musl/release/nrv
fi
EOF

cat >"$STATE/bin/nfpm" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/nfpm-argv.log"
{
  printf 'VERSION=%s\n' "${VERSION:-}"
  printf 'NFPM_SIGN_KEY_FILE=%s\n' "${NFPM_SIGN_KEY_FILE:-}"
  printf 'NFPM_APK_KEY_FILE=%s\n' "${NFPM_APK_KEY_FILE:-}"
  printf 'NFPM_SIGN_KEY_FILE_MODE=%s\n' "$([ -n "${NFPM_SIGN_KEY_FILE:-}" ] && [ -f "$NFPM_SIGN_KEY_FILE" ] && stat -c %a "$NFPM_SIGN_KEY_FILE" || echo missing)"
  printf 'NFPM_APK_KEY_FILE_MODE=%s\n' "$([ -n "${NFPM_APK_KEY_FILE:-}" ] && [ -f "$NFPM_APK_KEY_FILE" ] && stat -c %a "$NFPM_APK_KEY_FILE" || echo missing)"
  printf 'NFPM_PASSPHRASE_SHA=%s\n' "$(printf '%s' "${NFPM_PASSPHRASE:-}" | sha256sum | awk '{print $1}')"
  printf 'NFPM_APK_PASSPHRASE_SHA=%s\n' "$(printf '%s' "${NFPM_APK_PASSPHRASE:-}" | sha256sum | awk '{print $1}')"
} >>"$state/nfpm-env.log"
format=""
target=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-p" ]; then format="$arg"; fi
  if [ "$prev" = "-t" ]; then target="$arg"; fi
  prev="$arg"
done
if [ -e "$state/fail-nfpm-$format" ] || [ -e "$state/fail-nfpm" ]; then
  printf 'fake nfpm: failed for %s\n' "$format" >&2
  exit 1
fi
for bin in nervature nrv nerv_mcp; do
  if [ -f "target/release/$bin" ]; then
    printf '%s=%s\n' "$bin" "$(sed -n '2p' "target/release/$bin")" >>"$state/nfpm-binary.log"
  else
    printf '%s=missing\n' "$bin" >>"$state/nfpm-binary.log"
  fi
done
case "$format" in
  deb) name="nervature_${VERSION}_amd64.deb" ;;
  rpm) name="nervature-${VERSION}-1.x86_64.rpm" ;;
  apk) name="nervature_${VERSION//-/_}_x86_64.apk" ;;
  archlinux) name="nervature-${VERSION}-1-x86_64.pkg.tar.zst" ;;
  *) printf 'fake nfpm: unknown format %s\n' "$format" >&2; exit 1 ;;
esac
mkdir -p "$target"
if [ "$format" = "deb" ]; then
  tmpdeb=$(mktemp -d "$state/nfpm-deb.XXXXXX")
  printf '2.0\n' >"$tmpdeb/debian-binary"
  printf 'data\n' >"$tmpdeb/data.tar.gz"
  members=(debian-binary data.tar.gz)
  if [ "${FAKE_UNSIGNED_DEB:-0}" != "1" ]; then
    printf 'origin signature\n' >"$tmpdeb/_gpgorigin"
    members=(debian-binary _gpgorigin data.tar.gz)
  fi
  if ! (cd "$tmpdeb" && ar rcs "$target/$name" "${members[@]}"); then
    rm -rf "$tmpdeb"
    printf 'fake nfpm: ar failed\n' >&2
    exit 1
  fi
  rm -rf "$tmpdeb"
elif [ "$format" = "apk" ]; then
  tmpapk=$(mktemp -d "$state/nfpm-apk.XXXXXX")
  case "${FAKE_APK_PKGINFO:-ok}" in
    missing) ;;
    invalid)
      printf 'pkgname = bad/name\npkgver = \n' >"$tmpapk/.PKGINFO"
      ;;
    nover)
      printf 'pkgname = nervature\n' >"$tmpapk/.PKGINFO"
      ;;
    *)
      printf 'pkgname = nervature\npkgver = %s\narch = x86_64\n' "${VERSION//-/_}" >"$tmpapk/.PKGINFO"
      ;;
  esac
  if [ -f "$tmpapk/.PKGINFO" ]; then
    tar -czf "$target/$name" -C "$tmpapk" .PKGINFO
  else
    printf 'not a valid pkginfo apk\n' >"$tmpapk/data"
    tar -czf "$target/$name" -C "$tmpapk" data
  fi
  rm -rf "$tmpapk"
else
  printf 'fake package format=%s version=%s\n' "$format" "$VERSION" >"$target/$name"
fi
EOF

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
for v in NFPM_SIGN_KEY_FILE NFPM_APK_KEY_FILE NFPM_PASSPHRASE NFPM_APK_PASSPHRASE; do
  if [ -n "${!v:-}" ]; then printf 'docker:%s set\n' "$v" >>"$state/other-nfpm-env.log"; fi
done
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
if [ -e "$state/fail-smoke" ]; then
  printf 'fake docker: smoke failed\n' >&2
  exit 1
fi
exit 0
EOF
chmod +x "$STATE/bin/git" "$STATE/bin/cargo" "$STATE/bin/nfpm" "$STATE/bin/docker"

OUT="$STATE/out"
ERR="$STATE/err"
RC=0
check_log_secret_leaks() {
  local f value marker
  for f in "$STATE/all-output.log" "$STATE/git-argv.log" "$STATE/git-env.log" \
           "$STATE/cargo-argv.log" "$STATE/cargo-cwd.log" \
           "$STATE/nfpm-argv.log" "$STATE/nfpm-env.log" \
           "$STATE/docker-argv.log" "$STATE/docker-keys.log" \
           "$STATE/other-nfpm-env.log"; do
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
run_build() { # run_build <VAR=value>... (special: fail-* markers)
  : >"$STATE/all-output.log"
  : >"$STATE/git-argv.log"; : >"$STATE/git-env.log"
  : >"$STATE/cargo-argv.log"; : >"$STATE/cargo-cwd.log"
  : >"$STATE/nfpm-argv.log"; : >"$STATE/nfpm-env.log"
  : >"$STATE/nfpm-binary.log"
  : >"$STATE/docker-argv.log"; : >"$STATE/docker-mode.log"
  : >"$STATE/docker-keys.log"; : >"$STATE/docker-stdin.log"
  : >"$STATE/docker-members.log"
  : >"$STATE/other-nfpm-env.log"
  rm -f "$STATE"/fail-* "$STATE"/cargo-toml-seen "$STATE"/cargo-lock-seen
  set +e
  (
    unset EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID PIPELINE_RELEASE_VERSION \
      PIPELINE_RELEASE_CHANNEL PIPELINE_PACKAGE_DIR PIPELINE_RELEASE_REF \
      PIPELINE_RELEASE_COMMIT PIPELINE_PACKAGE_REPO_URL GITHUB_TOKEN \
      PIPELINE_NAME PIPELINE_GIT PIPELINE_CARGO PIPELINE_NFPM \
      PIPELINE_PACKAGE_DOCKER PIPELINE_PACKAGE_TMP PIPELINE_SOURCE_TMP \
      PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
      PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE \
      PIPELINE_GPG PIPELINE_OPENSSL PIPELINE_AR PIPELINE_TAR PIPELINE_GZIP \
      PIPELINE_PYTHON3 PIPELINE_SHA256SUM \
      NFPM_SIGN_KEY_FILE NFPM_APK_KEY_FILE NFPM_PASSPHRASE NFPM_APK_PASSPHRASE \
      GNUPGHOME PKG_SIGN_WORKDIR PKG_SIGN_GPG_KEY_FILE PKG_SIGN_APK_KEY_FILE \
      FAKE_UNSIGNED_DEB FAKE_APK_PKGINFO \
      GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_TERMINAL_PROMPT
    export PIPELINE_GIT="$STATE/bin/git"
    export PIPELINE_CARGO="$STATE/bin/cargo"
    export PIPELINE_NFPM="$STATE/bin/nfpm"
    export PIPELINE_PACKAGE_DOCKER="$STATE/bin/docker"
    export PIPELINE_PACKAGE_TMP="$STATE/tmp"
    for assignment in "$@"; do
      case "$assignment" in
        fail-*) touch "$STATE/$assignment"; continue ;;
      esac
      export "$assignment"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$STATE/all-output.log"
  check_log_secret_leaks
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2)"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty" || ok "$1: stdout empty"; }
expect_no_call() { # expect_no_call <desc> <logfile>
  if [ -s "$STATE/$2" ]; then fail "$1: $2 not empty"; else ok "$1: no call"; fi
}
expect_json() { # expect_json <desc> <jq filter> [args...]
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1; then ok "$desc"; else fail "$desc: $(cat "$OUT")"; fi
}
expect_no_temp_left() { # expect_no_temp_left <desc>
  if [ -z "$(find "$STATE/tmp" -mindepth 1 -maxdepth 1 -name 'pipeline-package-*' -print -quit 2>/dev/null)" ]; then
    ok "$1: no leftover temp/secret dirs"
  else
    fail "$1: leftover temp/secret dirs"
  fi
}
expect_nfpm_signing_env() { # expect_nfpm_signing_env <desc>
  local desc="$1" log="$STATE/nfpm-env.log"
  if [ "$(grep -c '^NFPM_SIGN_KEY_FILE=/.*/gpg-private\.asc$' "$log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c '^NFPM_APK_KEY_FILE=/.*/apk-private\.rsa$' "$log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c '^NFPM_SIGN_KEY_FILE_MODE=600$' "$log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c '^NFPM_APK_KEY_FILE_MODE=600$' "$log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c "^NFPM_PASSPHRASE_SHA=${GPG_PASS_SHA}$" "$log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c "^NFPM_APK_PASSPHRASE_SHA=${APK_PASS_SHA}$" "$log" 2>/dev/null || true)" = "4" ]; then
    ok "$desc: nfpm got key files (600) and passphrases via env only"
  else
    fail "$desc: nfpm signing env missing/unexpected"
  fi
  if [ ! -s "$STATE/other-nfpm-env.log" ]; then
    ok "$desc: NFPM_* absent from git/cargo/docker env"
  else
    fail "$desc: NFPM_* leaked to non-nfpm process env"
  fi
}
expect_pacman_signature() { # expect_pacman_signature <desc> <outdir>
  local desc="$1" outdir="$2"
  local pname psig_name psig_sha jname jsha
  pname=$(jq -r '.artifacts[] | select(.format=="pacman") | .name // empty' "$OUT" 2>/dev/null || true)
  psig_name=$(jq -r '.artifacts[] | select(.format=="pacman") | .signature.name // empty' "$OUT" 2>/dev/null || true)
  psig_sha=$(jq -r '.artifacts[] | select(.format=="pacman") | .signature.sha256 // empty' "$OUT" 2>/dev/null || true)
  if [ -z "$pname" ] || [ "$psig_name" != "$pname.sig" ] || [ -z "$psig_sha" ]; then
    fail "$desc: pacman signature missing from output JSON"
    return
  fi
  if [ -s "$outdir/$psig_name" ] && \
     [ "$(sha256sum "$outdir/$psig_name" | awk '{print $1}')" = "$psig_sha" ]; then
    ok "$desc: pacman .sig present in output dir with matching sha256"
  else
    fail "$desc: pacman .sig missing or sha mismatch in output dir"
  fi
  jname=$(jq -r '.artifacts[] | select(.format=="pacman") | .signature.name // empty' "$outdir/packages.json" 2>/dev/null || true)
  jsha=$(jq -r '.artifacts[] | select(.format=="pacman") | .signature.sha256 // empty' "$outdir/packages.json" 2>/dev/null || true)
  if [ "$jname" = "$psig_name" ] && [ "$jsha" = "$psig_sha" ]; then
    ok "$desc: packages.json carries pacman signature name/sha256"
  else
    fail "$desc: packages.json pacman signature mismatch"
  fi
}
expect_signed_smoke_logs() { # expect_signed_smoke_logs <desc>
  local desc="$1"
  if [ "$(grep -c '^argv' "$STATE/docker-argv.log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c ' run --rm -i ' "$STATE/docker-argv.log" 2>/dev/null || true)" = "4" ] && \
     ! grep -Fq -- ' -v ' "$STATE/docker-argv.log" && \
     ! grep -Fq -e ':/pkg:ro' -e ':/keys:ro' "$STATE/docker-argv.log" && \
     [ "$(grep -c '^stdin_ok=1$' "$STATE/docker-stdin.log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c '^artifact$' "$STATE/docker-mode.log" 2>/dev/null || true)" = "4" ] && \
     [ "$(grep -c '^keys_dir_ok=1$' "$STATE/docker-keys.log" 2>/dev/null || true)" = "4" ] && \
     grep -Eq '^pkg/nervature' "$STATE/docker-members.log" && \
     grep -Eq '^keys/nervature-[^/]+\.asc$' "$STATE/docker-members.log" && \
     grep -Eq '^keys/nervature-apk-[^/]+\.rsa\.pub$' "$STATE/docker-members.log" && \
     grep -Fq 'rpm --checksig' "$STATE/docker-argv.log" && \
     grep -Fq 'apk verify --keys-dir /keys' "$STATE/docker-argv.log" && \
     grep -Fq 'gpg --homedir "$verify_home" --batch --verify "/pkg/$1.sig" "/pkg/$1"' "$STATE/docker-argv.log" && \
     grep -Fq 'pacman-key --init' "$STATE/docker-argv.log" && \
     grep -Fq 'pacman-key --add "/keys/$3"' "$STATE/docker-argv.log" && \
     grep -Fq 'pacman-key --lsign-key "$fpr"' "$STATE/docker-argv.log" && \
     grep -Fq 'pacman -Sy --noconfirm' "$STATE/docker-argv.log" && \
     grep -Fq 'pacman -U --noconfirm "/pkg/$1"' "$STATE/docker-argv.log" && \
     ! grep -Fq 'GNUPGHOME' "$STATE/docker-argv.log"; then
    ok "$desc: 4 signed smokes streamed pkg/keys via stdin tar (no bind mounts)"
  else
    fail "$desc: signed smoke docker calls unexpected"
  fi
  if grep -Fq -e '--allow-untrusted' -e 'trusted=yes' -e 'gpgcheck=0' -e 'SigLevel = Never' "$STATE/docker-argv.log"; then
    fail "$desc: smoke uses forbidden trust-bypass flag"
  else
    ok "$desc: smoke has no trust-bypass flags"
  fi
}

# ---------- 1. missing env ----------
run_build
expect_rc "missing-env" 64
expect_empty_stdout "missing-env"
expect_no_call "missing-env" git-argv.log

run_build EVENT_HUB_EVENT_ID=evt-1 PIPELINE_RELEASE_VERSION=1.14.0 PIPELINE_RELEASE_CHANNEL=stable
expect_rc "missing-package-dir" 64
expect_empty_stdout "missing-package-dir"
expect_no_call "missing-package-dir" git-argv.log

# missing each signing secret -> 64 before any build/sign call
for skip in 0 1 2 3; do
  args=(EVENT_HUB_EVENT_ID=evt-missing PIPELINE_RELEASE_VERSION=1.14.0 \
    PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$STATE/out-missing-secret")
  for i in 0 1 2 3; do
    [ "$i" = "$skip" ] && continue
    args+=("${SECRET_VARS[$i]}=${SECRET_VALS[$i]}")
  done
  run_build "${args[@]}"
  expect_rc "missing-secret ${SECRET_VARS[$skip]}" 64
  expect_empty_stdout "missing-secret ${SECRET_VARS[$skip]}"
  expect_no_call "missing-secret ${SECRET_VARS[$skip]}" git-argv.log
  expect_no_call "missing-secret ${SECRET_VARS[$skip]}" cargo-argv.log
  expect_no_call "missing-secret ${SECRET_VARS[$skip]}" nfpm-argv.log
  expect_no_call "missing-secret ${SECRET_VARS[$skip]}" docker-argv.log
  expect_no_temp_left "missing-secret ${SECRET_VARS[$skip]}"
done

run_build EVENT_HUB_EVENT_ID=evt-missing PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$STATE/out-missing-secret" \
  "PIPELINE_PACKAGE_GPG_KEY_B64=$GPG_B64" \
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=   " \
  "PIPELINE_PACKAGE_APK_KEY_B64=$APK_B64" \
  "PIPELINE_PACKAGE_APK_PASSPHRASE=$APK_PASS"
expect_rc "whitespace-secret" 64
expect_empty_stdout "whitespace-secret"
expect_no_call "whitespace-secret" git-argv.log
expect_no_call "whitespace-secret" cargo-argv.log
expect_no_call "whitespace-secret" nfpm-argv.log
expect_no_call "whitespace-secret" docker-argv.log
expect_no_temp_left "whitespace-secret"

# ---------- 2. invalid version/channel ----------
run_build EVENT_HUB_EVENT_ID=evt-1 PIPELINE_RELEASE_VERSION="1.14.0-beta.1" \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$STATE/out-bad"
expect_rc "channel-mismatch" 1
expect_empty_stdout "channel-mismatch"
expect_no_call "channel-mismatch" git-argv.log

run_build EVENT_HUB_EVENT_ID=evt-1 PIPELINE_RELEASE_VERSION="v1.14.0" \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$STATE/out-bad"
expect_rc "leading-v-version" 1
expect_empty_stdout "leading-v-version"
expect_no_call "leading-v-version" git-argv.log

# ---------- 3. pinned commit mismatch ----------
run_build EVENT_HUB_EVENT_ID=evt-1 PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$STATE/out-mismatch" \
  PIPELINE_RELEASE_COMMIT="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" \
  "${SIGN_ENVS[@]}"
expect_rc "commit-mismatch" 1
expect_empty_stdout "commit-mismatch"
expect_no_call "commit-mismatch" cargo-argv.log
expect_no_call "commit-mismatch" nfpm-argv.log
expect_no_call "commit-mismatch" docker-argv.log

# ---------- 4. clone failure ----------
run_build EVENT_HUB_EVENT_ID=evt-1 PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$STATE/out-clone" \
  "${SIGN_ENVS[@]}" fail-clone
expect_rc "clone-fail" 1
expect_empty_stdout "clone-fail"
expect_no_call "clone-fail" cargo-argv.log

# ---------- 5. stable success ----------
OUTDIR="$STATE/packages-stable"
rm -rf "$OUTDIR"
run_build EVENT_HUB_EVENT_ID=evt-build-1 PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR" \
  GITHUB_TOKEN="$TOKEN" "${SIGN_ENVS[@]}"
expect_rc "stable-success" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "stable-success: exactly one stdout line"; else fail "stable-success: stdout lines $(wc -l <"$OUT")"; fi
expect_json "stable-success: artifact shape" \
  '.kind=="packages" and .status=="built" and .version=="1.14.0" and .channel=="stable"
   and .commit==$sha and .published==false and (.tags|length)==0
   and (.artifacts|length)==4 and .smoke.passed==true and .smoke.mode=="local"' \
  --arg sha "$SHA"
expect_json "stable-success: all four formats present" \
  '([.artifacts[].format] | sort) == ["apk","deb","pacman","rpm"]'
expect_json "stable-success: apk canonical repository name" \
  '(.artifacts[] | select(.format=="apk") | .name) == "nervature-1.14.0.apk"'
if [ -f "$OUTDIR/nervature-1.14.0.apk" ] && \
   [ ! -e "$OUTDIR/nervature_1.14.0_x86_64.apk" ] && \
   jq -e '(.artifacts[] | select(.format=="apk") | .name) == "nervature-1.14.0.apk"' \
     "$OUTDIR/packages.json" >/dev/null 2>&1; then
  ok "stable-success: canonical apk emitted (raw nfpm underscore name absent) in output dir/packages.json"
else
  fail "stable-success: canonical apk name missing or raw nfpm name leaked into output"
fi
if grep -Fq "nervature-1.14.0.apk" "$STATE/docker-argv.log"; then
  ok "stable-success: local apk smoke received canonical package name"
else
  fail "stable-success: local apk smoke did not receive canonical package name"
fi
for fmt in deb rpm apk pacman; do
  name=$(jq -r --arg f "$fmt" '.artifacts[] | select(.format==$f) | .name' "$OUT")
  sha=$(jq -r --arg f "$fmt" '.artifacts[] | select(.format==$f) | .sha256' "$OUT")
  if [ -s "$OUTDIR/$name" ] && [ "$(sha256sum "$OUTDIR/$name" | awk '{print $1}')" = "$sha" ]; then
    ok "stable-success: $fmt artifact sha256 matches output dir"
  else
    fail "stable-success: $fmt artifact missing or sha mismatch ($name)"
  fi
done
if [ -f "$OUTDIR/nerv-linux-x86_64.tar.gz" ] && \
   [ "$(sha256sum "$OUTDIR/nerv-linux-x86_64.tar.gz" | awk '{print $1}')" = "$(jq -r '.tarball.sha256' "$OUT")" ]; then
  ok "stable-success: tarball present with matching sha256"
else
  fail "stable-success: tarball missing/mismatch"
fi
if [ -f "$OUTDIR/SHA256SUMS-linux-x86_64.txt" ] && \
   (cd "$OUTDIR" && sha256sum -c SHA256SUMS-linux-x86_64.txt >/dev/null 2>&1); then
  ok "stable-success: tarball SHA256SUMS verifies"
else
  fail "stable-success: tarball SHA256SUMS invalid"
fi
if tar -tzf "$OUTDIR/nerv-linux-x86_64.tar.gz" | grep -Fxq "nervature" && \
   tar -tzf "$OUTDIR/nerv-linux-x86_64.tar.gz" | grep -Fxq "nrv" && \
   tar -tzf "$OUTDIR/nerv-linux-x86_64.tar.gz" | grep -Fxq "nerv_mcp"; then
  ok "stable-success: tarball contains nervature/nrv/nerv_mcp"
else
  fail "stable-success: tarball contents missing binaries"
fi
if [ -f "$OUTDIR/packages.json" ] && jq -e '.kind=="packages" and .version=="1.14.0"' "$OUTDIR/packages.json" >/dev/null; then
  ok "stable-success: packages.json written"
else
  fail "stable-success: packages.json missing/invalid"
fi
if grep -Fq -- "argv build --release --locked --target x86_64-unknown-linux-musl" "$STATE/cargo-argv.log"; then
  ok "stable-success: cargo invoked with --release --locked --target x86_64-unknown-linux-musl"
else
  fail "stable-success: cargo argv $(cat "$STATE/cargo-argv.log")"
fi
if tar -xOf "$OUTDIR/nerv-linux-x86_64.tar.gz" nervature | grep -Fq 'echo nervature musl-fake' && \
   tar -xOf "$OUTDIR/nerv-linux-x86_64.tar.gz" nrv | grep -Fq 'echo nrv musl-fake' && \
   tar -xOf "$OUTDIR/nerv-linux-x86_64.tar.gz" nerv_mcp | grep -Fq 'echo nerv_mcp musl-fake'; then
  ok "stable-success: tarball carries binaries copied from target/x86_64-unknown-linux-musl/release"
else
  fail "stable-success: tarball binaries are not the static musl target output"
fi
if grep -Fq 'version = "1.14.0"' "$STATE/cargo-toml-seen" && \
   grep -Fq 'version = "1.14.0"' "$STATE/cargo-lock-seen"; then
  ok "stable-success: temp checkout carries release version in Cargo.toml/Cargo.lock"
else
  fail "stable-success: temp checkout version not applied"
fi
if grep -Fq 'version = "1.1.0"' "$STATE/source/Cargo.toml" && \
   grep -Fq 'version = "1.1.0"' "$STATE/source/Cargo.lock"; then
  ok "stable-success: source checkout remains untouched"
else
  fail "stable-success: source checkout was modified"
fi
if [ "$(grep -c '^argv' "$STATE/nfpm-argv.log")" = "4" ] && \
   [ "$(grep -c '^VERSION=1.14.0$' "$STATE/nfpm-env.log")" = "4" ] && \
   grep -Fq -- "-p archlinux" "$STATE/nfpm-argv.log"; then
  ok "stable-success: four nfpm invocations with VERSION=1.14.0"
else
  fail "stable-success: nfpm logs unexpected: $(cat "$STATE/nfpm-argv.log")"
fi
if [ "$(grep -c '^nervature=echo nervature musl-fake$' "$STATE/nfpm-binary.log")" = "4" ] && \
   [ "$(grep -c '^nrv=echo nrv musl-fake$' "$STATE/nfpm-binary.log")" = "4" ] && \
   [ "$(grep -c '^nerv_mcp=echo nerv_mcp musl-fake$' "$STATE/nfpm-binary.log")" = "4" ] && \
   ! grep -Fq '=missing' "$STATE/nfpm-binary.log"; then
  ok "stable-success: nfpm packaged all three binaries copied from the musl target dir"
else
  fail "stable-success: nfpm binary inputs unexpected: $(cat "$STATE/nfpm-binary.log")"
fi
if [ "$(grep -c '^argv' "$STATE/docker-argv.log")" = "4" ] && \
   grep -Fq "debian:trixie-slim" "$STATE/docker-argv.log" && \
   grep -Fq "fedora:41" "$STATE/docker-argv.log" && \
   grep -Fq "alpine:3.20" "$STATE/docker-argv.log" && \
   grep -Fq "archlinux" "$STATE/docker-argv.log"; then
  ok "stable-success: local install smoke ran for 4 formats in clean containers"
else
  fail "stable-success: smoke docker calls unexpected: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "clone --branch v1.14.0 --depth 1" "$STATE/git-argv.log"; then
  ok "stable-success: default ref v1.14.0 checked out"
else
  fail "stable-success: git clone argv $(cat "$STATE/git-argv.log")"
fi
_BASIC=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
if grep -Fq -- "GIT_CONFIG_KEY_0=http.https://github.com/.extraheader" "$STATE/git-env.log" && \
   grep -Fq -- "GIT_CONFIG_VALUE_0=AUTHORIZATION: Basic $_BASIC" "$STATE/git-env.log" && \
   grep -Fq -- "GIT_TERMINAL_PROMPT=0" "$STATE/git-env.log"; then
  ok "stable-success: token injected only via host-scoped GIT_CONFIG env"
else
  fail "stable-success: git auth env unexpected: $(cat "$STATE/git-env.log")"
fi
if grep -Fq -- "$TOKEN" "$STATE/all-output.log" "$STATE/git-argv.log" "$STATE/nfpm-argv.log" "$STATE/docker-argv.log"; then
  fail "stable-success: token leaked into argv/log"
else
  ok "stable-success: token absent from argv/stdout/stderr"
fi
if find "$STATE/tmp" -mindepth 1 -maxdepth 1 -name 'pipeline-package-*' | grep -q .; then
  fail "stable-success: leftover temp work dirs"
else
  ok "stable-success: temp checkouts cleaned up"
fi
expect_nfpm_signing_env "stable-success"
expect_pacman_signature "stable-success" "$OUTDIR"
expect_signed_smoke_logs "stable-success"

# ---------- 6. custom ref/commit + prerelease alias ----------
OUTDIR_PREREQ="$STATE/packages-prerelease"
run_build EVENT_HUB_RUN_ID=run-prerelease PIPELINE_RELEASE_VERSION="1.15.0-beta.2" \
  PIPELINE_RELEASE_CHANNEL=prerelease PIPELINE_PACKAGE_DIR="$OUTDIR_PREREQ" \
  PIPELINE_RELEASE_REF="release-1.15" PIPELINE_RELEASE_COMMIT="$SHA" \
  "${SIGN_ENVS[@]}"
expect_rc "prerelease-success" 0
expect_json "prerelease-success: artifact channel/version/run_id" \
  '.channel=="prerelease" and .version=="1.15.0-beta.2" and .run_id=="run-prerelease" and .ref=="release-1.15"'
if grep -Fq -- "clone --branch release-1.15 --depth 1" "$STATE/git-argv.log"; then
  ok "prerelease-success: custom ref honored"
else
  fail "prerelease-success: custom ref missing from $(cat "$STATE/git-argv.log")"
fi
if [ -f "$OUTDIR_PREREQ/nervature_1.15.0-beta.2_amd64.deb" ]; then
  ok "prerelease-success: prerelease artifact name carries version"
else
  fail "prerelease-success: prerelease deb missing"
fi
if [ -f "$OUTDIR_PREREQ/nervature-1.15.0_beta.2.apk" ] && \
   jq -e '(.artifacts[] | select(.format=="apk") | .name) == "nervature-1.15.0_beta.2.apk"' \
     "$OUTDIR_PREREQ/packages.json" >/dev/null 2>&1; then
  ok "prerelease-success: prerelease apk canonical name uses nfpm pkgver underscores"
else
  fail "prerelease-success: prerelease canonical apk missing/mismatch"
fi
expect_nfpm_signing_env "prerelease-success"
expect_pacman_signature "prerelease-success" "$OUTDIR_PREREQ"
expect_signed_smoke_logs "prerelease-success"

# ---------- 6b. release inputs arrive as EVENT_HUB_INPUT_<NAME> ----------
OUTDIR_INPUT="$STATE/packages-input-env"
run_build EVENT_HUB_RUN_ID=run-input-env PIPELINE_PACKAGE_DIR="$OUTDIR_INPUT" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION="1.16.0" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL="stable" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_REF="v1.16.0" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_COMMIT="$SHA" \
  "${SIGN_ENVS[@]}"
expect_rc "input-env-success" 0
expect_json "input-env-success: version/channel/ref/commit resolved from EVENT_HUB_INPUT_*" \
  '.version=="1.16.0" and .channel=="stable" and .ref=="v1.16.0" and .commit==$sha and .run_id=="run-input-env"' \
  --arg sha "$SHA"

# ---------- 7. cargo failure ----------
OUTDIR_FAIL="$STATE/packages-fail"
run_build EVENT_HUB_EVENT_ID=evt-fail PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_FAIL" \
  "${SIGN_ENVS[@]}" fail-cargo
expect_rc "cargo-fail" 1
expect_empty_stdout "cargo-fail"
if [ ! -e "$OUTDIR_FAIL/packages.json" ]; then ok "cargo-fail: no manifest written"; else fail "cargo-fail: manifest written"; fi
expect_no_call "cargo-fail" nfpm-argv.log
expect_no_call "cargo-fail" docker-argv.log

# ---------- 7b. missing musl binary fails before nfpm/smoke/JSON ----------
OUTDIR_MUSL_MISSING="$STATE/packages-musl-missing"
run_build EVENT_HUB_EVENT_ID=evt-musl-missing PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_MUSL_MISSING" \
  "${SIGN_ENVS[@]}" fail-cargo-missing-nrv
expect_rc "musl-missing-nrv" 1
expect_empty_stdout "musl-missing-nrv"
if grep -Fq "target/x86_64-unknown-linux-musl/release/nrv" "$ERR"; then
  ok "musl-missing-nrv: stderr names missing musl target binary"
else
  fail "musl-missing-nrv: stderr lacks musl target binary name: $ERR"
fi
if [ ! -e "$OUTDIR_MUSL_MISSING/packages.json" ]; then
  ok "musl-missing-nrv: no manifest written"
else
  fail "musl-missing-nrv: manifest written"
fi
expect_no_call "musl-missing-nrv" nfpm-argv.log
expect_no_call "musl-missing-nrv" docker-argv.log
expect_no_temp_left "musl-missing-nrv"

# ---------- 8. nfpm failure ----------
run_build EVENT_HUB_EVENT_ID=evt-fail PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_FAIL" \
  "${SIGN_ENVS[@]}" fail-nfpm-rpm
expect_rc "nfpm-fail" 1
expect_empty_stdout "nfpm-fail"
expect_no_call "nfpm-fail" docker-argv.log
if [ ! -e "$OUTDIR_FAIL/packages.json" ]; then ok "nfpm-fail: no manifest written"; else fail "nfpm-fail: manifest written"; fi

# ---------- 8b. unsigned package artifact fails before smoke/JSON ----------
OUTDIR_UNSIGNED="$STATE/packages-unsigned"
rm -rf "$OUTDIR_UNSIGNED"
run_build EVENT_HUB_EVENT_ID=evt-unsigned PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_UNSIGNED" \
  "${SIGN_ENVS[@]}" FAKE_UNSIGNED_DEB=1
expect_rc "nfpm-unsigned-deb" 1
expect_empty_stdout "nfpm-unsigned-deb"
if grep -Fq '_gpgorigin' "$ERR"; then
  ok "nfpm-unsigned-deb: stderr names missing _gpgorigin signature"
else
  fail "nfpm-unsigned-deb: stderr lacks signature failure"
fi
if [ ! -e "$OUTDIR_UNSIGNED/packages.json" ]; then
  ok "nfpm-unsigned-deb: no manifest written"
else
  fail "nfpm-unsigned-deb: manifest written"
fi
expect_no_call "nfpm-unsigned-deb" docker-argv.log
expect_no_temp_left "nfpm-unsigned-deb"

# ---------- 8c. APK without/invalid .PKGINFO fails before smoke/JSON ----------
for pkgcase in missing invalid nover; do
  OUTDIR_BADAPK="$STATE/packages-apk-$pkgcase"
  rm -rf "$OUTDIR_BADAPK"
  run_build EVENT_HUB_EVENT_ID=evt-apk-bad PIPELINE_RELEASE_VERSION=1.14.0 \
    PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_BADAPK" \
    "${SIGN_ENVS[@]}" "FAKE_APK_PKGINFO=$pkgcase"
  expect_rc "nfpm-apk-$pkgcase" 1
  expect_empty_stdout "nfpm-apk-$pkgcase"
  if grep -Fq "PKGINFO" "$ERR"; then
    ok "nfpm-apk-$pkgcase: stderr names .PKGINFO failure"
  else
    fail "nfpm-apk-$pkgcase: stderr lacks .PKGINFO failure"
  fi
  if [ ! -e "$OUTDIR_BADAPK/packages.json" ]; then
    ok "nfpm-apk-$pkgcase: no manifest written"
  else
    fail "nfpm-apk-$pkgcase: manifest written"
  fi
  expect_no_call "nfpm-apk-$pkgcase" docker-argv.log
  expect_no_temp_left "nfpm-apk-$pkgcase"
done

# ---------- 9. local smoke failure ----------
run_build EVENT_HUB_EVENT_ID=evt-fail PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_FAIL" \
  "${SIGN_ENVS[@]}" fail-smoke
expect_rc "smoke-fail" 1
expect_empty_stdout "smoke-fail"
if [ ! -e "$OUTDIR_FAIL/packages.json" ]; then ok "smoke-fail: no manifest written"; else fail "smoke-fail: manifest written"; fi
if [ "$(grep -c '^argv' "$STATE/docker-argv.log")" -ge 1 ]; then
  ok "smoke-fail: smoke was attempted and failed the stage"
else
  fail "smoke-fail: smoke was never invoked"
fi
if grep -Fq "smoke" "$ERR"; then ok "smoke-fail: stderr names smoke failure"; else fail "smoke-fail: stderr lacks smoke failure"; fi

# ---------- 10. global secret/temp leak checks ----------
if [ ! -s "$STATE/secret-leak.log" ]; then
  ok "all runs: no secret/base64/private key material in stdout/stderr/argv logs"
else
  fail "all runs: secret or private key material leaked into logs"
fi
expect_no_temp_left "final"

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
