#!/bin/bash
# ============================================================
# pipeline-source-github.test.sh — contract of scripts/pipeline-source-github.sh.
#
# Runs the real script against a fake `git` CLI (no network, no real checkout).
# The stand-in records every argv line, the credential-related environment it
# received, the SHA it placed in a clone and the SHA rev-parse reads back. That
# lets the test prove the published commit is the tree actually checked out,
# that annotated tags are peeled, and that the token stays in git's scoped
# config channel: never argv, stdout or stderr.
#
# Contract under test:
#   stdout  exactly ONE JSON object with the source artifact:
#           {"kind":"source","ref":<url>,"commit":<sha>,"path":<dir|"">,
#            "status":"found","pipeline":<name>,"run_id":<id>}
#   stderr  human logs only
#   exit    0 resolved, 64 missing env (url / run id), 1 failed/absent/malformed
#           commit or a failed checkout / rev-parse
#
# Cases:
#   success         ls-remote resolves the commit, default ref main, path empty,
#                   no loose suffix pattern and no rev-parse without checkout
#   source-url      SOURCE_URL is accepted when REPO_URL is unset
#   precedence      REPO_URL wins over SOURCE_URL
#   custom-ref      SOURCE_REF and PIPELINE_NAME are honoured
#   run-alias       EVENT_HUB_RUN_ID supplies run_id
#   checkout        SOURCE_CHECKOUT=1 clones into a temp dir inside $STATE; the
#                   path is emitted, rev-parse reads its HEAD and the commit
#                   equals that HEAD
#   ref-advance     the ref moves between ls-remote and clone: the artifact
#                   must publish the NEW checked-out tip, not the old SHA
#   annotated-tag   refs/tags/<ref>^{} peels the tag object; artifact and HEAD
#                   both carry the peeled commit
#   clone-fail      failed clone: 1, no artifact, temp dir removed, no rev-parse
#   revparse-fail   failed rev-parse: 1, no artifact, temp dir removed
#   no-ref          fake git cannot resolve the ref: 1, empty stdout
#   empty-remote    ls-remote succeeds with no lines: 1, empty stdout
#   bad-commit      malformed sha: 1, empty stdout
#   no-url          REPO_URL/SOURCE_URL missing: 64, no git call
#   no-run-id       run id missing: 64, no git call
#   token-config    GITHUB_TOKEN reaches git via a HOST-SCOPED GIT_CONFIG_* env
#                   key only, never argv/stdout/stderr
#   token-scope     the config key follows the repository host, not a hardcode
#   public-read     without a token no credential config is injected
#   read-only       no mutating git verb is ever invoked
#   token-absent    aggregate check across every run and every argv line
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-source-github.sh"

URL="https://github.com/ravileal/anime-tracker.git"
OTHER="https://github.com/ravileal/other-repo.git"
GITLAB="https://gitlab.example.com/ravileal/repo.git"
RUN_ID="evt-source-1"
TOKEN="s3cr3t-github-token"
SHA="abcdef1234567890abcdef1234567890abcdef12"
SHA2="0123456789abcdef0123456789abcdef01234567"
OLD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
NEW_SHA="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
TAG_OBJ="cccccccccccccccccccccccccccccccccccccccc"
TAG_COMMIT="dddddddddddddddddddddddddddddddddddddddd"

FAILS=0
CHECKS=0
ok() {
  CHECKS=$((CHECKS + 1))
  printf 'ok - %s\n' "$1"
}
fail() {
  CHECKS=$((CHECKS + 1))
  FAILS=$((FAILS + 1))
  printf 'FAIL - %s\n' "$1"
}

[ -x "$SCRIPT" ] || {
  printf 'FAIL - %s missing or not executable\n' "$SCRIPT"
  exit 1
}

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-source-github-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# REMOTES holds what ls-remote advertises, keyed by "<kind>/<ref>" so a branch
# and a tag with the same name stay distinct. HEADS holds what the clone checks
# out, keyed by the bare ref. A sha of "empty" suppresses output; "fail" makes
# ls-remote exit non-zero.
REMOTES="$STATE/remotes.tsv"
HEADS="$STATE/heads.tsv"
ARGV="$STATE/git-argv.log"
ALL_ARGV="$STATE/all-git-argv.log"
GITENV="$STATE/git-env.log"
CLONED_HEAD="$STATE/cloned-head.txt"
CLONE_FAIL="$STATE/clone.fail"
REVPARSE_FAIL="$STATE/revparse.fail"
: >"$REMOTES"
: >"$HEADS"
: >"$ARGV"
: >"$ALL_ARGV"
: >"$GITENV"
: >"$CLONED_HEAD"
: >"$STATE/all-output.log"

set_remote() { # set_remote <ref> <sha> [kind=heads]
  local key="${3:-heads}/$1"
  awk -F '\t' -v k="$key" '$1 != k' "$REMOTES" >"$REMOTES.tmp"
  mv "$REMOTES.tmp" "$REMOTES"
  printf '%s\t%s\n' "$key" "$2" >>"$REMOTES"
}
set_head() { # set_head <ref> <sha>
  awk -F '\t' -v r="$1" '$1 != r' "$HEADS" >"$HEADS.tmp"
  mv "$HEADS.tmp" "$HEADS"
  printf '%s\t%s\n' "$1" "$2" >>"$HEADS"
}
reset_main() {
  set_remote main "$SHA"
  set_head main "$SHA"
  rm -f "$CLONE_FAIL" "$REVPARSE_FAIL"
}
reset_main

cat >"$STATE/git" <<'EOF'
#!/bin/bash
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$ARGV_FILE"
{
  printf ' %s\n' "$*"
} >>"$ALL_ARGV_FILE"
{
  printf 'GIT_CONFIG_COUNT=%s\n' "${GIT_CONFIG_COUNT:-}"
  printf 'GIT_CONFIG_KEY_0=%s\n' "${GIT_CONFIG_KEY_0:-}"
  printf 'GIT_CONFIG_VALUE_0=%s\n' "${GIT_CONFIG_VALUE_0:-}"
} >>"$GITENV_FILE"

dir=""
cmd="${1:-}"
if [ "$cmd" = "-C" ]; then
  dir="$2"
  shift 2
  cmd="${1:-}"
fi

case "$cmd" in
  ls-remote)
    if [ -n "${FLIP_FILE:-}" ] && [ -f "$FLIP_FILE" ]; then
      _n=$(cat "$FLIP_FILE")
      _cfile="$FLIP_FILE.count"
      _c=$(cat "$_cfile" 2>/dev/null || echo 0)
      _c=$((_c + 1))
      printf '%s' "$_c" >"$_cfile"
      if [ "$_c" -le "$_n" ]; then
        for pattern in "${@:3}"; do
          case "$pattern" in
            refs/heads/*) printf '%s\t%s\n' "$(printf 'b%.0s' $(seq 1 40))" "$pattern" ;;
          esac
        done
        exit 0
      fi
    fi
    for pattern in "${@:3}"; do
      case "$pattern" in
        refs/heads/*) key="heads/${pattern#refs/heads/}" ;;
        refs/tags/*) key="tags/${pattern#refs/tags/}" ;;
        *) continue ;;
      esac
      line=$(awk -F '\t' -v k="$key" '$1 == k { print; exit }' "$REMOTES_FILE")
      [ -z "$line" ] && continue
      sha=$(printf '%s' "$line" | cut -f2)
      case "$sha" in
        fail)
          printf 'fake git: remote refused the request\n' >&2
          exit 1
          ;;
        empty)
          continue
          ;;
      esac
      printf '%s\t%s\n' "$sha" "$pattern"
    done
    ;;
  clone)
    dest="${!#}"
    if [ -e "$CLONE_FAIL_FILE" ]; then
      printf 'fake git: clone rejected\n' >&2
      exit 1
    fi
    branch=""
    previous=""
    for arg in "$@"; do
      if [ "$previous" = "--branch" ]; then branch="$arg"; fi
      previous="$arg"
    done
    head=$(awk -F '\t' -v r="$branch" '$1 == r { print $2; exit }' "$HEADS_FILE")
    if [ -z "$head" ]; then
      head=$(awk -F '\t' -v r="heads/$branch" '$1 == r { print $2; exit }' "$REMOTES_FILE")
    fi
    mkdir -p "$dest/.git"
    printf '%s\n' "$head" >"$dest/.git/HEAD-SHA"
    printf '%s\n' "$head" >"$CLONED_HEAD_FILE"
    printf 'fake checkout\n' >"$dest/README.md"
    ;;
  rev-parse)
    if [ -e "$REVPARSE_FAIL_FILE" ]; then
      printf 'fake git: cannot resolve HEAD\n' >&2
      exit 1
    fi
    if [ -z "$dir" ] || [ ! -f "$dir/.git/HEAD-SHA" ]; then
      printf 'fake git: no HEAD in %s\n' "$dir" >&2
      exit 1
    fi
    cat "$dir/.git/HEAD-SHA"
    ;;
  *)
    printf 'fake git: unexpected command: %s\n' "$*" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$STATE/git"

OUT="$STATE/out"
ERR="$STATE/err"
RC=0
run_source() { # run_source <VAR=value>...
  : >"$OUT"
  : >"$ERR"
  set +e
  (
    unset REPO_URL SOURCE_URL SOURCE_REF SOURCE_CHECKOUT GITHUB_TOKEN \
      PIPELINE_NAME PIPELINE_GIT PIPELINE_SOURCE_TMP \
      EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID EVENT_HUB_EVENT \
      GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_TERMINAL_PROMPT
    for assignment in "$@"; do
      export "$assignment"
    done
    export ARGV_FILE="$ARGV" ALL_ARGV_FILE="$ALL_ARGV" GITENV_FILE="$GITENV"
    export REMOTES_FILE="$REMOTES" HEADS_FILE="$HEADS"
    export CLONED_HEAD_FILE="$CLONED_HEAD"
    export CLONE_FAIL_FILE="$CLONE_FAIL" REVPARSE_FAIL_FILE="$REVPARSE_FAIL"
    export FLIP_FILE="${FLIP_FILE:-}"
    export PIPELINE_SOURCE_TMP="$STATE"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$STATE/all-output.log"
}

check_json() { # check_json <desc> <json> <jq filter> [jq args...]
  local desc="$1" json="$2" filter="$3"
  shift 3
  if printf '%s' "$json" | jq -e "$@" "$filter" >/dev/null 2>&1; then
    ok "$desc"
  else
    fail "$desc"
  fi
}
expect_rc() {
  if [ "$RC" = "$2" ]; then
    ok "$1: exit $2"
  else
    fail "$1: exit $RC (wanted $2)"
  fi
}
expect_empty_stdout() {
  if [ -s "$OUT" ]; then
    fail "$1: stdout not empty: $(cat "$OUT")"
  else
    ok "$1: stdout empty"
  fi
}
expect_stderr() {
  if [ -s "$ERR" ]; then
    ok "$1: stderr explains"
  else
    fail "$1: stderr empty"
  fi
}
expect_one_line() {
  if [ "$(wc -l <"$OUT")" = "1" ]; then
    ok "$1: exactly one stdout line"
  else
    fail "$1: stdout has $(wc -l <"$OUT") lines"
  fi
}
expect_argv() { # expect_argv <desc> <literal>
  if grep -Fq -- "$2" "$ARGV"; then
    ok "$1"
  else
    fail "$1"
  fi
}
expect_no_argv() { # expect_no_argv <desc> <literal>
  if grep -Fq -- "$2" "$ARGV"; then
    fail "$1"
  else
    ok "$1"
  fi
}
expect_no_git_call() {
  if [ -s "$ARGV" ]; then
    fail "$1: git was called: $(cat "$ARGV")"
  else
    ok "$1: git was not called"
  fi
}
expect_no_checkout_dirs() {
  left=$(find "$STATE" -maxdepth 1 -type d -name 'pipeline-source-github.*' 2>/dev/null || true)
  if [ -n "$left" ]; then
    fail "$1: leftover checkout dirs: $left"
  else
    ok "$1: no leftover checkout dir"
  fi
}
expect_head_matches_artifact() { # <desc> <expected sha>
  if [ "$(cat "$CLONED_HEAD")" = "$2" ]; then
    ok "$1: fake clone held the expected HEAD"
  else
    fail "$1: fake clone held $(cat "$CLONED_HEAD"), wanted $2"
  fi
  check_json "$1: artifact commit equals checked-out HEAD" "$(cat "$OUT")" \
    '.commit == $sha' --arg sha "$2"
}

GITENV_BASE="PIPELINE_GIT=$STATE/git"

# ---------- 1. success: exact artifact contract, default ref main ----------
: >"$ARGV"; : >"$GITENV"; reset_main
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  "$GITENV_BASE"
expect_rc "success" 0
expect_one_line "success"
check_json "success: exact source artifact contract" "$(cat "$OUT")" \
  '. as $o
   | (keys | sort) == ["commit","kind","path","pipeline","ref","run_id","status"]
     and $o.kind == "source" and $o.ref == $url and $o.commit == $sha
     and $o.path == "" and $o.status == "found"
     and $o.pipeline == "anime-tracker" and $o.run_id == $run_id' \
  --arg url "$URL" --arg sha "$SHA" --arg run_id "$RUN_ID"
expect_argv "success: ls-remote was called" "ls-remote"
expect_argv "success: the repository URL was passed" "$URL"
expect_argv "success: default branch main was queried" "refs/heads/main"
expect_argv "success: peeled tag pattern was queried" 'refs/tags/main^{}'
expect_no_argv "success: no clone without SOURCE_CHECKOUT" " clone "
expect_no_argv "success: no rev-parse without checkout" "rev-parse"
last=$(tail -1 "$ARGV" | awk '{print $NF}')
if [ "$last" = 'refs/tags/main^{}' ]; then
  ok "success: no loose suffix pattern follows the exact patterns"
else
  fail "success: loose suffix pattern still present (last argv=$last)"
fi
if [ -s "$ARGV" ]; then
  ok "success: git stand-in recorded the argv"
else
  fail "success: git stand-in recorded no argv (token-absent would be vacuous)"
fi

# ---------- 2. SOURCE_URL alias ----------
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  SOURCE_URL="$URL" \
  "$GITENV_BASE"
expect_rc "source-url" 0
check_json "source-url: SOURCE_URL is the artifact ref" "$(cat "$OUT")" \
  '.ref == $url and .commit == $sha' --arg url "$URL" --arg sha "$SHA"

# ---------- 3. REPO_URL outranks SOURCE_URL ----------
set_remote other "$SHA2"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_URL="$OTHER" \
  "$GITENV_BASE"
expect_rc "precedence" 0
check_json "precedence: REPO_URL wins" "$(cat "$OUT")" \
  '.ref == $url and .commit == $sha' --arg url "$URL" --arg sha "$SHA"
expect_no_argv "precedence: SOURCE_URL was not queried" "$OTHER"

# ---------- 4. custom ref and pipeline name ----------
set_remote release "$SHA2"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_REF="release" \
  PIPELINE_NAME="my-pipeline" \
  "$GITENV_BASE"
expect_rc "custom-ref" 0
check_json "custom-ref: ref and pipeline are honoured" "$(cat "$OUT")" \
  '.pipeline == "my-pipeline" and .commit == $sha' --arg sha "$SHA2"
expect_argv "custom-ref: the custom branch was queried" "refs/heads/release"

# ---------- 4b. input ref: EVENT_HUB_EVENT .ref wins over the main default ----------
: >"$ARGV"
set_remote inputref "$SHA2"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  EVENT_HUB_EVENT='{"mode":"gated","ref":"inputref"}' \
  "$GITENV_BASE"
expect_rc "input-ref" 0
check_json "input-ref: input ref was resolved" "$(cat "$OUT")" \
  '.commit == $sha' --arg sha "$SHA2"
expect_argv "input-ref: the input branch was queried" "refs/heads/inputref"
expect_no_argv "input-ref: main was not queried" "refs/heads/main"

# ---------- 4c. expected commit: waits for the ref to converge ----------
set_remote develop "$SHA"
printf '2' >"$STATE/lsremote-flip"
rm -f "$STATE/lsremote-flip.count"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  EVENT_HUB_EVENT="{\"mode\":\"gated\",\"ref\":\"develop\",\"commit\":\"$SHA\"}" \
  FLIP_FILE="$STATE/lsremote-flip" \
  "$GITENV_BASE"
expect_rc "expected-commit" 0
check_json "expected-commit: converged commit published" "$(cat "$OUT")" \
  '.commit == $sha' --arg sha "$SHA"
if [ "$(grep -c 'ls-remote' "$ARGV")" -ge 3 ]; then
  ok "expected-commit: ls-remote retried until convergence"
else
  fail "expected-commit: ls-remote was not retried ($(grep -c 'ls-remote' "$ARGV") calls)"
fi

# ---------- 5. EVENT_HUB_RUN_ID is accepted as run_id ----------
run_source \
  EVENT_HUB_RUN_ID="$RUN_ID" \
  REPO_URL="$URL" \
  "$GITENV_BASE"
expect_rc "run-alias" 0
check_json "run-alias: EVENT_HUB_RUN_ID supplies run_id" "$(cat "$OUT")" \
  '.run_id == $run_id' --arg run_id "$RUN_ID"

# ---------- 6. checkout: commit must be the checked-out HEAD ----------
: >"$ARGV"; : >"$CLONED_HEAD"; reset_main
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_CHECKOUT=1 \
  "$GITENV_BASE"
expect_rc "checkout" 0
expect_one_line "checkout"
checkout_path=$(jq -r '.path' "$OUT")
if [[ "$checkout_path" == "$STATE/"* ]] && [ -d "$checkout_path" ]; then
  ok "checkout: path is a temp directory inside the state dir"
else
  fail "checkout: path is not a temp directory inside the state dir: $checkout_path"
fi
check_json "checkout: path and commit in the artifact" "$(cat "$OUT")" \
  '.path == $path and .path != "" and .commit == $sha and .kind == "source"' \
  --arg path "$checkout_path" --arg sha "$SHA"
if [ -f "$checkout_path/README.md" ]; then
  ok "checkout: the fake clone populated the directory"
else
  fail "checkout: the fake clone did not populate the directory"
fi
expect_argv "checkout: clone was called" " clone "
expect_argv "checkout: clone targeted the requested ref" "--branch main"
expect_argv "checkout: rev-parse read the checkout HEAD" " -C $checkout_path rev-parse HEAD"
expect_head_matches_artifact "checkout" "$SHA"
rm -rf "$checkout_path"

# ---------- 6a. ref advances between ls-remote and clone ----------
set_remote main "$OLD_SHA"
set_head main "$NEW_SHA"
: >"$ARGV"; : >"$CLONED_HEAD"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_CHECKOUT=1 \
  "$GITENV_BASE"
expect_rc "ref-advance" 0
expect_head_matches_artifact "ref-advance" "$NEW_SHA"
check_json "ref-advance: stale ls-remote sha is not published" "$(cat "$OUT")" \
  '.commit != $old' --arg old "$OLD_SHA"
expect_argv "ref-advance: rev-parse was called after clone" "rev-parse HEAD"
advanced_path=$(jq -r '.path' "$OUT")
rm -rf "$advanced_path"
reset_main

# ---------- 6b. annotated tag is peeled ----------
set_remote v1 "$TAG_OBJ" tags
set_remote 'v1^{}' "$TAG_COMMIT" tags
set_head v1 "$TAG_COMMIT"
: >"$ARGV"; : >"$CLONED_HEAD"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_REF="v1" \
  SOURCE_CHECKOUT=1 \
  "$GITENV_BASE"
expect_rc "annotated-tag" 0
expect_argv "annotated-tag: peeled pattern was queried" 'refs/tags/v1^{}'
expect_head_matches_artifact "annotated-tag" "$TAG_COMMIT"
check_json "annotated-tag: tag object sha was not published" "$(cat "$OUT")" \
  '.commit != $obj' --arg obj "$TAG_OBJ"
tagged_path=$(jq -r '.path' "$OUT")
rm -rf "$tagged_path"
reset_main

# ---------- 7. failed clone ----------
: >"$ARGV"; : >"$CLONED_HEAD"; : >"$CLONE_FAIL"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_CHECKOUT=1 \
  "$GITENV_BASE"
expect_rc "clone-fail" 1
expect_empty_stdout "clone-fail"
expect_stderr "clone-fail"
expect_no_checkout_dirs "clone-fail"
expect_no_argv "clone-fail: no rev-parse after failed clone" "rev-parse"
rm -f "$CLONE_FAIL"

# ---------- 7a. failed rev-parse ----------
: >"$ARGV"; : >"$CLONED_HEAD"; : >"$REVPARSE_FAIL"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_CHECKOUT=1 \
  "$GITENV_BASE"
expect_rc "revparse-fail" 1
expect_empty_stdout "revparse-fail"
expect_stderr "revparse-fail"
expect_no_checkout_dirs "revparse-fail"
rm -f "$REVPARSE_FAIL"

# ---------- 8. ref cannot be resolved ----------
: >"$ARGV"
set_remote fail fail
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_REF="fail" \
  "$GITENV_BASE"
expect_rc "no-ref" 1
expect_empty_stdout "no-ref"
expect_stderr "no-ref"
expect_no_argv "no-ref: no clone after failed resolution" " clone "
if grep -Fq -- "fail" "$ERR"; then
  ok "no-ref: stderr names the unresolvable ref"
else
  fail "no-ref: stderr does not name the unresolvable ref"
fi

# ---------- 9. ls-remote succeeds with no lines ----------
set_remote empty empty
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_REF="empty" \
  "$GITENV_BASE"
expect_rc "empty-remote" 1
expect_empty_stdout "empty-remote"
expect_stderr "empty-remote"

# ---------- 10. malformed commit sha ----------
set_remote badsha deadbeef
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  SOURCE_REF="badsha" \
  "$GITENV_BASE"
expect_rc "bad-commit" 1
expect_empty_stdout "bad-commit"
expect_stderr "bad-commit"

# ---------- 11. no URL ----------
: >"$ARGV"
run_source EVENT_HUB_EVENT_ID="$RUN_ID" "$GITENV_BASE"
expect_rc "no-url" 64
expect_empty_stdout "no-url"
expect_no_git_call "no-url"

# ---------- 12. no run id ----------
: >"$ARGV"
run_source REPO_URL="$URL" "$GITENV_BASE"
expect_rc "no-run-id" 64
expect_empty_stdout "no-run-id"
expect_no_git_call "no-run-id"

# ---------- 13. token travels only through host-scoped git config env ----------
: >"$ARGV"; : >"$GITENV"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  GITHUB_TOKEN="$TOKEN" \
  "$GITENV_BASE"
expect_rc "token-config" 0
_BASIC=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
if grep -Fq -- "GIT_CONFIG_VALUE_0=AUTHORIZATION: Basic $_BASIC" "$GITENV"; then
  ok "token-config: fake git received Basic x-access-token via GIT_CONFIG_* env"
else
  fail "token-config: fake git did not receive the Basic credential via GIT_CONFIG_* env"
fi
if grep -Fq -- 'GIT_CONFIG_COUNT=1' "$GITENV"; then
  ok "token-config: a credential config entry was injected"
else
  fail "token-config: no credential config entry was injected"
fi
if grep -Fq -- 'GIT_CONFIG_KEY_0=http.https://github.com/.extraheader' "$GITENV"; then
  ok "token-config: extraheader key is scoped to https://github.com/"
else
  fail "token-config: extraheader key is not scoped to https://github.com/"
fi
if grep -Fq -- 'GIT_CONFIG_KEY_0=http.extraheader' "$GITENV"; then
  fail "token-config: global http.extraheader would leak the token to other hosts"
else
  ok "token-config: no global http.extraheader"
fi
if grep -Fq -- "$TOKEN" "$ARGV"; then
  fail "token-config: token leaked into git argv"
else
  ok "token-config: token absent from git argv"
fi
if grep -Fq -- "$TOKEN" "$OUT"; then
  fail "token-config: token leaked into stdout"
else
  ok "token-config: token absent from stdout"
fi
if grep -Fq -- "$TOKEN" "$ERR"; then
  fail "token-config: token leaked into stderr"
else
  ok "token-config: token absent from stderr"
fi

# ---------- 14. the scope follows the repository host ----------
: >"$GITENV"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$GITLAB" \
  GITHUB_TOKEN="$TOKEN" \
  "$GITENV_BASE"
expect_rc "token-scope" 0
if grep -Fq -- 'GIT_CONFIG_KEY_0=http.https://gitlab.example.com/.extraheader' "$GITENV"; then
  ok "token-scope: key follows the URL host"
else
  fail "token-scope: key does not follow the URL host"
fi
if grep -Fq -- 'github.com' "$GITENV"; then
  fail "token-scope: previous host leaked into the key"
else
  ok "token-scope: no previous host in the key"
fi

# ---------- 15. no token -> no credential config ----------
: >"$GITENV"
run_source \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  REPO_URL="$URL" \
  "$GITENV_BASE"
expect_rc "public-read" 0
if grep -Fq -- 'GIT_CONFIG_COUNT=1' "$GITENV"; then
  fail "public-read: a credential config was injected without a token"
else
  ok "public-read: no credential config without a token"
fi

# ---------- 16. read-only git usage ----------
if grep -Eqi ' (push|fetch|config|commit|credential) ' "$ALL_ARGV"; then
  fail "read-only: a mutating git verb was invoked"
else
  ok "read-only: only read-only git verbs were invoked"
fi

# ---------- 17. aggregate leak check across all runs ----------
if grep -Fq -- "$TOKEN" "$STATE/all-output.log" "$ALL_ARGV"; then
  fail "token-absent: token leaked into argv/stdout/stderr of some run"
else
  ok "token-absent: not in any git argv, stdout or stderr"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
