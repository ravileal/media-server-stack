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
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

mkdir -p "$STATE/bin" "$STATE/source/packaging" "$STATE/tmp"
export FAKE_STATE="$STATE"
export FAKE_SOURCE="$STATE/source"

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
if [ -f Cargo.toml ]; then cp Cargo.toml "$state/cargo-toml-seen"; fi
if [ -f Cargo.lock ]; then cp Cargo.lock "$state/cargo-lock-seen"; fi
if [ -e "$state/fail-cargo" ]; then
  printf 'fake cargo: build failed\n' >&2
  exit 1
fi
mkdir -p target/release
for bin in nervature nrv nerv_mcp; do
  printf '#!/bin/sh\necho %s fake\n' "$bin" >"target/release/$bin"
  chmod +x "target/release/$bin"
done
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
case "$format" in
  deb) name="nervature_${VERSION}_amd64.deb" ;;
  rpm) name="nervature-${VERSION}-1.x86_64.rpm" ;;
  apk) name="nervature_${VERSION}_x86_64.apk" ;;
  archlinux) name="nervature-${VERSION}-1-x86_64.pkg.tar.zst" ;;
  *) printf 'fake nfpm: unknown format %s\n' "$format" >&2; exit 1 ;;
esac
mkdir -p "$target"
printf 'fake package format=%s version=%s\n' "$format" "$VERSION" >"$target/$name"
EOF

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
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
run_build() { # run_build <VAR=value>... (special: fail-* markers)
  : >"$STATE/all-output.log"
  : >"$STATE/git-argv.log"; : >"$STATE/git-env.log"
  : >"$STATE/cargo-argv.log"; : >"$STATE/cargo-cwd.log"
  : >"$STATE/nfpm-argv.log"; : >"$STATE/nfpm-env.log"
  : >"$STATE/docker-argv.log"
  rm -f "$STATE"/fail-* "$STATE"/cargo-toml-seen "$STATE"/cargo-lock-seen
  set +e
  (
    unset EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID PIPELINE_RELEASE_VERSION \
      PIPELINE_RELEASE_CHANNEL PIPELINE_PACKAGE_DIR PIPELINE_RELEASE_REF \
      PIPELINE_RELEASE_COMMIT PIPELINE_PACKAGE_REPO_URL GITHUB_TOKEN \
      PIPELINE_NAME PIPELINE_GIT PIPELINE_CARGO PIPELINE_NFPM \
      PIPELINE_PACKAGE_DOCKER PIPELINE_PACKAGE_TMP PIPELINE_SOURCE_TMP \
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

# ---------- 1. missing env ----------
run_build
expect_rc "missing-env" 64
expect_empty_stdout "missing-env"
expect_no_call "missing-env" git-argv.log

run_build EVENT_HUB_EVENT_ID=evt-1 PIPELINE_RELEASE_VERSION=1.14.0 PIPELINE_RELEASE_CHANNEL=stable
expect_rc "missing-package-dir" 64
expect_empty_stdout "missing-package-dir"
expect_no_call "missing-package-dir" git-argv.log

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
  PIPELINE_RELEASE_COMMIT="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
expect_rc "commit-mismatch" 1
expect_empty_stdout "commit-mismatch"
expect_no_call "commit-mismatch" cargo-argv.log
expect_no_call "commit-mismatch" nfpm-argv.log
expect_no_call "commit-mismatch" docker-argv.log

# ---------- 4. clone failure ----------
run_build EVENT_HUB_EVENT_ID=evt-1 PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$STATE/out-clone" fail-clone
expect_rc "clone-fail" 1
expect_empty_stdout "clone-fail"
expect_no_call "clone-fail" cargo-argv.log

# ---------- 5. stable success ----------
OUTDIR="$STATE/packages-stable"
rm -rf "$OUTDIR"
run_build EVENT_HUB_EVENT_ID=evt-build-1 PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR" \
  GITHUB_TOKEN="$TOKEN"
expect_rc "stable-success" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "stable-success: exactly one stdout line"; else fail "stable-success: stdout lines $(wc -l <"$OUT")"; fi
expect_json "stable-success: artifact shape" \
  '.kind=="packages" and .status=="built" and .version=="1.14.0" and .channel=="stable"
   and .commit==$sha and .published==false and (.tags|length)==0
   and (.artifacts|length)==4 and .smoke.passed==true and .smoke.mode=="local"' \
  --arg sha "$SHA"
expect_json "stable-success: all four formats present" \
  '([.artifacts[].format] | sort) == ["apk","deb","pacman","rpm"]'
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
if grep -Fq -- "--release --locked" "$STATE/cargo-argv.log"; then
  ok "stable-success: cargo invoked with --release --locked"
else
  fail "stable-success: cargo argv $(cat "$STATE/cargo-argv.log")"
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

# ---------- 6. custom ref/commit + prerelease alias ----------
OUTDIR_PREREQ="$STATE/packages-prerelease"
run_build EVENT_HUB_RUN_ID=run-prerelease PIPELINE_RELEASE_VERSION="1.15.0-beta.2" \
  PIPELINE_RELEASE_CHANNEL=prerelease PIPELINE_PACKAGE_DIR="$OUTDIR_PREREQ" \
  PIPELINE_RELEASE_REF="release-1.15" PIPELINE_RELEASE_COMMIT="$SHA"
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

# ---------- 6b. release inputs arrive as EVENT_HUB_INPUT_<NAME> ----------
OUTDIR_INPUT="$STATE/packages-input-env"
run_build EVENT_HUB_RUN_ID=run-input-env PIPELINE_PACKAGE_DIR="$OUTDIR_INPUT" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION="1.16.0" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL="stable" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_REF="v1.16.0" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_COMMIT="$SHA"
expect_rc "input-env-success" 0
expect_json "input-env-success: version/channel/ref/commit resolved from EVENT_HUB_INPUT_*" \
  '.version=="1.16.0" and .channel=="stable" and .ref=="v1.16.0" and .commit==$sha and .run_id=="run-input-env"' \
  --arg sha "$SHA"

# ---------- 7. cargo failure ----------
OUTDIR_FAIL="$STATE/packages-fail"
run_build EVENT_HUB_EVENT_ID=evt-fail PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_FAIL" fail-cargo
expect_rc "cargo-fail" 1
expect_empty_stdout "cargo-fail"
if [ ! -e "$OUTDIR_FAIL/packages.json" ]; then ok "cargo-fail: no manifest written"; else fail "cargo-fail: manifest written"; fi
expect_no_call "cargo-fail" nfpm-argv.log
expect_no_call "cargo-fail" docker-argv.log

# ---------- 8. nfpm failure ----------
run_build EVENT_HUB_EVENT_ID=evt-fail PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_FAIL" fail-nfpm-rpm
expect_rc "nfpm-fail" 1
expect_empty_stdout "nfpm-fail"
expect_no_call "nfpm-fail" docker-argv.log
if [ ! -e "$OUTDIR_FAIL/packages.json" ]; then ok "nfpm-fail: no manifest written"; else fail "nfpm-fail: manifest written"; fi

# ---------- 9. local smoke failure ----------
run_build EVENT_HUB_EVENT_ID=evt-fail PIPELINE_RELEASE_VERSION=1.14.0 \
  PIPELINE_RELEASE_CHANNEL=stable PIPELINE_PACKAGE_DIR="$OUTDIR_FAIL" fail-smoke
expect_rc "smoke-fail" 1
expect_empty_stdout "smoke-fail"
if [ ! -e "$OUTDIR_FAIL/packages.json" ]; then ok "smoke-fail: no manifest written"; else fail "smoke-fail: manifest written"; fi
if [ "$(grep -c '^argv' "$STATE/docker-argv.log")" -ge 1 ]; then
  ok "smoke-fail: smoke was attempted and failed the stage"
else
  fail "smoke-fail: smoke was never invoked"
fi
if grep -Fq "smoke" "$ERR"; then ok "smoke-fail: stderr names smoke failure"; else fail "smoke-fail: stderr lacks smoke failure"; fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
