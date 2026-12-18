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
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

mkdir -p "$STATE/bin" "$STATE/tmp" "$STATE/seed"
BARE="$STATE/remote.git"
SEED="$STATE/seed"
TOKEN="s3cr3t-package-prune-token"
export FAKE_STATE="$STATE"
export FAKE_BARE="$BARE"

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
        ver=$(printf '%s' "$base" | sed -n 's/^nervature_\(.*\)_x86_64\.apk$/\1/p')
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
chmod +x "$STATE/bin/"*

write_artifact() { # write_artifact <root> <format> <version>
  local root="$1" fmt="$2" ver="$3"
  case "$fmt" in
    deb) mkdir -p "$root/apt/pool/main"; printf 'deb %s\n' "$ver" >"$root/apt/pool/main/nervature_${ver}_amd64.deb" ;;
    rpm) mkdir -p "$root/rpm/packages"; printf 'rpm %s\n' "$ver" >"$root/rpm/packages/nervature-${ver}-1.x86_64.rpm" ;;
    apk) mkdir -p "$root/apk"; printf 'apk %s\n' "$ver" >"$root/apk/nervature_${ver}_x86_64.apk" ;;
    pacman) mkdir -p "$root/pacman"; printf 'pacman %s\n' "$ver" >"$root/pacman/nervature-${ver}-1-x86_64.pkg.tar.zst" ;;
  esac
}

write_prerelease() { # write_prerelease <root> <version>
  local root="$1" ver="$2"
  mkdir -p "$root/apt/prerelease/$ver/pool/main" \
    "$root/apt/prerelease/$ver/dists/$ver/main/binary-amd64" \
    "$root/rpm/prerelease/$ver/packages" "$root/rpm/prerelease/$ver/repodata" \
    "$root/apk/prerelease/$ver" "$root/pacman/prerelease/$ver"
  printf 'pre deb %s\n' "$ver" >"$root/apt/prerelease/$ver/pool/main/nervature_${ver}_amd64.deb"
  printf 'Packages %s\n' "$ver" >"$root/apt/prerelease/$ver/dists/$ver/main/binary-amd64/Packages"
  printf 'Archive: %s\n' "$ver" >"$root/apt/prerelease/$ver/dists/$ver/Release"
  printf 'pre rpm %s\n' "$ver" >"$root/rpm/prerelease/$ver/packages/nervature-${ver}-1.x86_64.rpm"
  printf '<repomd>%s</repomd>\n' "$ver" >"$root/rpm/prerelease/$ver/repodata/repomd.xml"
  printf 'pre apk %s\n' "$ver" >"$root/apk/prerelease/$ver/nervature_${ver}_x86_64.apk"
  printf 'APKINDEX %s\n' "$ver" >"$root/apk/prerelease/$ver/APKINDEX.tar.gz"
  printf 'pre pacman %s\n' "$ver" >"$root/pacman/prerelease/$ver/nervature-${ver}-1-x86_64.pkg.tar.zst"
  printf 'db %s\n' "$ver" >"$root/pacman/prerelease/$ver/nervature.db.tar.gz"
}

# ---------- seed fake gh-pages remote with three stable + one prerelease ----------
git init --bare -q "$BARE"
git init -q -b gh-pages "$SEED"
git -C "$SEED" config user.name "test"
git -C "$SEED" config user.email "test@example.invalid"
printf 'stable index page\n' >"$SEED/index.html"
for v in 1.0.0 1.1.0 1.2.0; do
  for fmt in deb rpm apk pacman; do write_artifact "$SEED" "$fmt" "$v"; done
done
write_prerelease "$SEED" "1.2.0-beta.1"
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
git -C "$SEED" -c commit.gpgsign=false commit -q -m "seed packages 1.0.0 1.1.0 1.2.0 + prerelease"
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
run_prune() { # run_prune <VAR=value>...
  : >"$STATE/git-argv.log"
  : >"$STATE/all-output.log"
  set +e
  (
    unset EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID GITHUB_TOKEN \
      PIPELINE_PACKAGE_PAGES_URL PIPELINE_PACKAGE_PAGES_BRANCH \
      PIPELINE_RELEASE_VERSION PIPELINE_RELEASE_COMMIT \
      PIPELINE_PACKAGE_KEEP_PREVIOUS PIPELINE_PACKAGE_REFERENCES_FILE \
      PIPELINE_PACKAGE_REFERENCE_FILES PIPELINE_PACKAGE_REFERENCES_CMD \
      PIPELINE_NAME PIPELINE_GIT PIPELINE_PACKAGE_TMP PIPELINE_SOURCE_TMP \
      PIPELINE_DPKG_SCANPACKAGES PIPELINE_CREATEREPO PIPELINE_APK \
      PIPELINE_REPO_ADD PIPELINE_GZIP PIPELINE_SHA256SUM \
      GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_TERMINAL_PROMPT
    export PIPELINE_GIT="$STATE/bin/git-wrap"
    export PIPELINE_PACKAGE_TMP="$STATE/tmp"
    export PIPELINE_PACKAGE_PAGES_URL="$BARE"
    export PIPELINE_DPKG_SCANPACKAGES="$STATE/bin/dpkg-scanpackages"
    export PIPELINE_CREATEREPO="$STATE/bin/createrepo_c"
    export PIPELINE_APK="$STATE/bin/apk"
    export PIPELINE_REPO_ADD="$STATE/bin/repo-add"
    for assignment in "$@"; do export "$assignment"; done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$STATE/all-output.log"
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2)"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(head -c 200 "$OUT")" || ok "$1: stdout empty"; }
expect_json() {
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1; then ok "$desc"; else fail "$desc: $(cat "$OUT")"; fi
}
expect_no_token() {
  if grep -Fq -- "$TOKEN" "$STATE/all-output.log" "$STATE/git-argv.log"; then
    fail "$1: token leaked into argv/output"
  else
    ok "$1: token absent from argv/stdout/stderr"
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

# ---------- 1b. empty reference sources fail closed (no push) ----------
reset_remote
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.2.0 \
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
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.2.0 \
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
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.2.0 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_CMD="$STATE/bin/refs-empty-cmd"
expect_rc "whitespace-reference-cmd" 1
expect_empty_stdout "whitespace-reference-cmd"
expect_no_push "whitespace-reference-cmd"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "whitespace-reference-cmd: remote unchanged" || fail "whitespace-reference-cmd: remote moved"

# ---------- 2. referenced removed version blocks prune ----------
reset_remote
printf 'PLAYER_VERSION=v1.1.0\nOTHER=1.2.0\n' >"$STATE/refs-block.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.2.0 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-block.txt"
expect_rc "reference-block" 1
expect_empty_stdout "reference-block"
if [ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ]; then
  ok "reference-block: remote commit unchanged"
else
  fail "reference-block: remote moved"
fi
expect_no_push "reference-block"
if grep -Fq "1.1.0 is referenced in use" "$ERR" && grep -Fq "blocked" "$ERR"; then
  ok "reference-block: stderr names blocked version"
else
  fail "reference-block: stderr missing block reason: $(cat "$ERR")"
fi
checkout_remote "$STATE/blocked-tree"
if [ -f "$STATE/blocked-tree/apt/pool/main/nervature_1.1.0_amd64.deb" ] && \
   [ -f "$STATE/blocked-tree/rpm/packages/nervature-1.1.0-1.x86_64.rpm" ] && \
   [ -f "$STATE/blocked-tree/apk/nervature_1.1.0_x86_64.apk" ] && \
   [ -f "$STATE/blocked-tree/pacman/nervature-1.1.0-1-x86_64.pkg.tar.zst" ]; then
  ok "reference-block: old version artifacts still present (nothing removed)"
else
  fail "reference-block: old artifacts disappeared despite block"
fi
expect_no_token "reference-block"

# ---------- 2b. reference command blocks too ----------
reset_remote
cat >"$STATE/bin/refs-cmd" <<'EOF'
#!/bin/bash
printf 'deployed=1.0.0\n'
EOF
chmod +x "$STATE/bin/refs-cmd"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.2.0 \
  GITHUB_TOKEN="$TOKEN" PIPELINE_PACKAGE_REFERENCES_CMD="$STATE/bin/refs-cmd"
expect_rc "reference-cmd-block" 1
expect_empty_stdout "reference-cmd-block"
expect_no_push "reference-cmd-block"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "reference-cmd-block: remote unchanged" || fail "reference-cmd-block: remote moved"

# ---------- 3. auto-discover latest stable, remove old versions/prerelease ----------
reset_remote
printf 'KEEP_REF=v1.2.0\nUNRELATED=1.9.9\n' >"$STATE/refs-ok.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-ok.txt"
expect_rc "prune-auto-latest" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "prune-auto-latest: exactly one stdout line"; else fail "prune-auto-latest: stdout lines $(wc -l <"$OUT")"; fi
NEW_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
if [ "$NEW_HEAD" != "$OLD_HEAD" ] && \
   [ "$(git --git-dir="$BARE" rev-list --parents -n1 refs/heads/gh-pages | awk '{print $2}')" = "$OLD_HEAD" ]; then
  ok "prune-auto-latest: normal commit on top of previous head"
else
  fail "prune-auto-latest: commit not a normal child of old head"
fi
expect_json "prune-auto-latest: result shape and commits" \
  '.kind=="packages" and .status=="pruned" and .action=="prune"
   and .version=="1.2.0" and .channel=="stable" and .published==true
   and .backup_commit==$old and .published_commit==$new
   and .kept_versions==["1.2.0"]
   and (.removed | length) > 0
   and (.references_checked | index($refs)) != null' \
  --arg old "$OLD_HEAD" --arg new "$NEW_HEAD" --arg refs "$STATE/refs-ok.txt"
expect_json "prune-auto-latest: removed versions list" \
  '(.removed_versions | sort) == ["1.0.0","1.1.0","1.2.0-beta.1"]'
expect_json "prune-auto-latest: removed entries name format/version/path" \
  '(.removed | map(select(.format=="deb" and .version=="1.1.0")) | length) == 1
   and (.removed | map(select(.path == "apt/pool/main/nervature_1.0.0_amd64.deb")) | length) == 1'
if ! grep -Fq -- "--force" "$STATE/git-argv.log" && grep -Fq 'push origin HEAD:refs/heads/gh-pages' "$STATE/git-argv.log"; then
  ok "prune-auto-latest: normal fast-forward push (no force)"
else
  fail "prune-auto-latest: push argv unexpected: $(cat "$STATE/git-argv.log")"
fi
checkout_remote "$STATE/pruned-tree"
old_left=$(find "$STATE/pruned-tree" -type f \( -name '*1.0.0*' -o -name '*1.1.0*' -o -name '*1.2.0-beta.1*' \) | wc -l)
if [ "$old_left" = "0" ]; then
  ok "prune-auto-latest: old artifacts and prerelease files removed (zero left)"
else
  fail "prune-auto-latest: old files remain: $(find "$STATE/pruned-tree" -type f \( -name '*1.0.0*' -o -name '*1.1.0*' -o -name '*1.2.0-beta.1*' \))"
fi
if [ -z "$(find "$STATE/pruned-tree" -type d -path '*prerelease*' -print -quit)" ]; then
  ok "prune-auto-latest: old prerelease directories removed"
else
  fail "prune-auto-latest: prerelease directories remain"
fi
if [ -f "$STATE/pruned-tree/apt/pool/main/nervature_1.2.0_amd64.deb" ] && \
   [ -f "$STATE/pruned-tree/rpm/packages/nervature-1.2.0-1.x86_64.rpm" ] && \
   [ -f "$STATE/pruned-tree/apk/nervature_1.2.0_x86_64.apk" ] && \
   [ -f "$STATE/pruned-tree/pacman/nervature-1.2.0-1-x86_64.pkg.tar.zst" ]; then
  ok "prune-auto-latest: latest 1.2.0 files preserved in all 4 formats"
else
  fail "prune-auto-latest: latest files missing"
fi
if grep -Fq "1.2.0" "$STATE/pruned-tree/apt/dists/stable/main/binary-amd64/Packages" && \
   ! grep -Fq "1.1.0" "$STATE/pruned-tree/apt/dists/stable/main/binary-amd64/Packages" && \
   ! grep -Fq "1.0.0" "$STATE/pruned-tree/apt/dists/stable/main/binary-amd64/Packages"; then
  ok "prune-auto-latest: APT index regenerated with only kept version"
else
  fail "prune-auto-latest: APT index unexpected: $(cat "$STATE/pruned-tree/apt/dists/stable/main/binary-amd64/Packages")"
fi
if grep -Fq "1.2.0" "$STATE/pruned-tree/rpm/repodata/repomd.xml" && \
   ! grep -Fq "1.1.0" "$STATE/pruned-tree/rpm/repodata/repomd.xml" && \
   grep -Fq "1.2.0" "$STATE/pruned-tree/apk/APKINDEX.tar.gz" && \
   grep -Fq "1.2.0" "$STATE/pruned-tree/pacman/nervature.db.tar.gz"; then
  ok "prune-auto-latest: RPM/APK/pacman indices regenerated with only kept version"
else
  fail "prune-auto-latest: one of rpm/apk/pacman indices lacked kept version"
fi
if (cd "$STATE/pruned-tree" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  ok "prune-auto-latest: pushed SHA256SUMS verifies"
else
  fail "prune-auto-latest: pushed SHA256SUMS invalid: $(cd "$STATE/pruned-tree" && sha256sum -c SHA256SUMS 2>&1 | head -5)"
fi
if [ "$(cat "$STATE/pruned-tree/index.html")" = "stable index page" ]; then
  ok "prune-auto-latest: index.html untouched"
else
  fail "prune-auto-latest: index.html changed"
fi
expect_no_token "prune-auto-latest"

# ---------- 4. explicit keep_previous keeps immediate predecessor ----------
reset_remote
printf 'KEEP_REF=v1.2.0\n' >"$STATE/refs-prev-ok.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION=1.2.0 \
  PIPELINE_PACKAGE_KEEP_PREVIOUS=1 GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-prev-ok.txt"
expect_rc "prune-keep-previous" 0
NEW_HEAD=$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)
expect_json "prune-keep-previous: kept 1.2.0 and 1.1.0" \
  '.version=="1.2.0" and (.kept_versions | sort) == ["1.1.0","1.2.0"]
   and (.removed_versions | sort) == ["1.0.0","1.2.0-beta.1"]' 
checkout_remote "$STATE/pruned-prev-tree"
if [ -f "$STATE/pruned-prev-tree/apt/pool/main/nervature_1.1.0_amd64.deb" ] && \
   [ -f "$STATE/pruned-prev-tree/apt/pool/main/nervature_1.2.0_amd64.deb" ] && \
   [ ! -e "$STATE/pruned-prev-tree/apt/pool/main/nervature_1.0.0_amd64.deb" ]; then
  ok "prune-keep-previous: predecessor artifacts kept, 1.0.0 removed"
else
  fail "prune-keep-previous: artifact retention unexpected"
fi
if grep -Fq "1.1.0" "$STATE/pruned-prev-tree/apt/dists/stable/main/binary-amd64/Packages" && \
   grep -Fq "1.2.0" "$STATE/pruned-prev-tree/apt/dists/stable/main/binary-amd64/Packages" && \
   ! grep -Fq "1.0.0" "$STATE/pruned-prev-tree/apt/dists/stable/main/binary-amd64/Packages"; then
  ok "prune-keep-previous: APT index lists both kept versions only"
else
  fail "prune-keep-previous: APT index unexpected"
fi
if (cd "$STATE/pruned-prev-tree" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  ok "prune-keep-previous: SHA256SUMS verifies"
else
  fail "prune-keep-previous: SHA256SUMS invalid"
fi
expect_no_token "prune-keep-previous"

# ---------- 5. nonexistent target version rejected before push ----------
reset_remote
printf 'KEEP_REF=v1.2.0\n' >"$STATE/refs-target-ok.txt"
run_prune EVENT_HUB_EVENT_ID=evt-prune PIPELINE_RELEASE_VERSION="9.9.9" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_PACKAGE_REFERENCES_FILE="$STATE/refs-target-ok.txt"
expect_rc "unknown-keep-version" 1
expect_empty_stdout "unknown-keep-version"
expect_no_push "unknown-keep-version"
[ "$(git --git-dir="$BARE" rev-parse refs/heads/gh-pages)" = "$OLD_HEAD" ] && ok "unknown-keep-version: remote unchanged" || fail "unknown-keep-version: remote moved"

# ---------- 6. temp cleanup ----------
if find "$STATE/tmp" -mindepth 1 -maxdepth 1 -name 'pipeline-package-*' | grep -q .; then
  fail "cleanup: leftover temp dirs"
else
  ok "cleanup: temp dirs removed"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
