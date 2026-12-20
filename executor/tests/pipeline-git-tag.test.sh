#!/bin/bash
# ============================================================
# pipeline-git-tag.test.sh — contract of scripts/pipeline-git-tag.sh
#
# Real script + fake git (no network). The fake git records argv, auth env,
# and push/tag operations so the test proves: correct tags are created/moved,
# latest is never force-moved on prerelease, version-tag conflicts are refused,
# noop is idempotent, and the token stays in host-scoped GIT_CONFIG_* env only
# (never argv/stdout/stderr).
#
# Cases:
#   latest-tags      stable channel: creates vVERSION and moves latest => passed true,
#                    result tagged/moved, correct tags pushed (latest forced)
#   prerelease       prerelease: creates only vVERSION, latest untouched/null
#   noop             vVERSION and latest already point at commit => noop, no push
#   conflict         vVERSION exists at OTHER commit => exit !=0, named error,
#                    no push, latest not moved
#   invalid-input    missing version/commit/bad commit/bad channel => exit 64
#   missing-token    missing GITHUB_TOKEN => exit 64
#   token-hygiene    token never appears in argv/stdout/stderr; auth via
#                    host-scoped GIT_CONFIG_* only
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-git-tag.sh"

URL="https://github.com/ravileal/anideck.git"
RUN_ID="evt-tag-1"
TOKEN="s3cr3t-tag-token"
COMMIT="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
OTHER="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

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

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-git-tag-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# Remote tags registry: lines "tag=<name> sha=<sha>" (sha empty = absent).
REMOTE_TAGS="$STATE/remote-tags.txt"
ARGV="$STATE/git-argv.log"
ALL_ARGV="$STATE/all-git-argv.log"
GITENV="$STATE/git-env.log"
PUSH_LOG="$STATE/push.log"
TAG_LOG="$STATE/tag.log"
FETCH_LOG="$STATE/fetch.log"
: >"$REMOTE_TAGS"
: >"$ALL_ARGV"

set_remote_tag() { # set_remote_tag <name> <sha>
  local name="$1" sha="$2"
  awk -v n="$name" '$1 != "tag="n' "$REMOTE_TAGS" >"$REMOTE_TAGS.tmp" || true
  mv "$REMOTE_TAGS.tmp" "$REMOTE_TAGS"
  printf 'tag=%s sha=%s\n' "$name" "$sha" >>"$REMOTE_TAGS"
}
clear_remote_tags() { : >"$REMOTE_TAGS"; }
reset_state() {
  : >"$ARGV"
  : >"$GITENV"
  : >"$PUSH_LOG"
  : >"$TAG_LOG"
  : >"$FETCH_LOG"
  rm -f "$STATE/fail-push" "$STATE/fail-fetch" "$STATE/fail-ls-remote" "$STATE/fetched-commit"
}

get_remote_tag() { # get_remote_tag <name>
  awk -v n="$1" '$1 == "tag="n { sub(/^sha=/,"",$2); print $2; exit }' "$REMOTE_TAGS"
}

cat >"$STATE/git" <<'GIT'
#!/bin/bash
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$ARGV_FILE"
{
  printf ' %s\n' "$*"
} >>"$ALL_ARGV_FILE"
# record auth env for every invocation
{
  printf 'GIT_CONFIG_COUNT=%s\n' "${GIT_CONFIG_COUNT:-}"
  printf 'GIT_CONFIG_KEY_0=%s\n' "${GIT_CONFIG_KEY_0:-}"
  printf 'GIT_CONFIG_VALUE_0=%s\n' "${GIT_CONFIG_VALUE_0:-}"
  printf 'GIT_TERMINAL_PROMPT=%s\n' "${GIT_TERMINAL_PROMPT:-}"
} >>"$GITENV_FILE"

dir=""
args=("$@")
cmd_index=0
# handle -C <dir>
if [ "${1:-}" = "-C" ]; then
  dir="$2"
  shift 2
fi
cmd="${1:-}"

case "$cmd" in
  ls-remote)
    if [ -e "$FAIL_LS_REMOTE" ]; then
      echo "fake git: ls-remote failed" >&2
      exit 1
    fi
    url="$2"
    shift 2
    for pattern in "$@"; do
      case "$pattern" in
        refs/tags/*)
          name="${pattern#refs/tags/}"
          # strip ^{} for lookup
          base="${name%^"{}"}"
          sha=$(awk -v n="$base" '$1 == "tag="n { sub(/^sha=/,"",$2); print $2; exit }' "$REMOTE_TAGS_FILE")
          if [ -n "$sha" ]; then
            # report as lightweight tag ref (sufficient for script's resolution)
            # If asking for peeled ^{}, report peeled as same commit.
            if [ "$name" = "$base^{}" ]; then
              printf '%s\t%s\n' "$sha" "refs/tags/$name"
            elif [ "$name" = "$base" ]; then
              printf '%s\t%s\n' "$sha" "refs/tags/$name"
            fi
          fi
          ;;
      esac
    done
    ;;
  init)
    exit 0
    ;;
  remote)
    # remote add origin <url>
    exit 0
    ;;
  fetch)
    if [ -e "$FAIL_FETCH" ]; then
      echo "fake git: fetch failed" >&2
      exit 1
    fi
    # record fetch
    {
      printf 'fetch'
      printf ' %s' "$@"
      printf '\n'
    } >>"$FETCH_LOG_FILE"
    # last arg is the ref/commit to fetch
    last="${!#}"
    printf '%s\n' "$last" >"$FETCHED_COMMIT_FILE"
    exit 0
    ;;
  cat-file)
    # cat-file -e <object>
    if [ "$2" = "-e" ]; then
      obj="$3"
      obj="${obj%^{commit}}"
      if [ -f "$FETCHED_COMMIT_FILE" ] && grep -Fqx -- "$obj" "$FETCHED_COMMIT_FILE"; then
        exit 0
      fi
      # also accept if any commit was fetched
      if [ -f "$FETCHED_COMMIT_FILE" ] && [ -s "$FETCHED_COMMIT_FILE" ]; then
        exit 0
      fi
      echo "fake git: object not found $obj" >&2
      exit 1
    fi
    exit 0
    ;;
  tag)
    # tag <name> <commit> OR tag -f <name> <commit>
    force=0
    if [ "${2:-}" = "-f" ]; then
      force=1
      name="$3"; commit="$4"
    else
      name="$2"; commit="$3"
    fi
    printf 'tag name=%s commit=%s force=%s\n' "$name" "$commit" "$force" >>"$TAG_LOG_FILE"
    exit 0
    ;;
  push)
    if [ -e "$FAIL_PUSH_FILE" ]; then
      echo "fake git: push failed" >&2
      exit 1
    fi
    {
      printf 'push'
      printf ' %s' "$@"
      printf '\n'
    } >>"$PUSH_LOG_FILE"
    exit 0
    ;;
  *)
    echo "fake git: unexpected command: $cmd $*" >&2
    exit 2
    ;;
esac
GIT
chmod +x "$STATE/git"

OUT="$STATE/out"
ERR="$STATE/err"
ALL_OUT="$STATE/all-output.log"
: >"$ALL_OUT"
RC=0
run_tag() { # run_tag <VAR=value>...
  : >"$OUT"
  : >"$ERR"
  reset_state
  set +e
  (
    unset REPO_URL PIPELINE_RELEASE_VERSION PIPELINE_RELEASE_CHANNEL \
      PIPELINE_RELEASE_COMMIT PIPELINE_RELEASE_REF GITHUB_TOKEN \
      PIPELINE_GIT PIPELINE_NAME EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID \
      GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_TERMINAL_PROMPT
    for assignment in "$@"; do
      export "$assignment"
    done
    export ARGV_FILE="$ARGV" ALL_ARGV_FILE="$ALL_ARGV" GITENV_FILE="$GITENV"
    export PUSH_LOG_FILE="$PUSH_LOG" TAG_LOG_FILE="$TAG_LOG" FETCH_LOG_FILE="$FETCH_LOG"
    export REMOTE_TAGS_FILE="$REMOTE_TAGS"
    export FAIL_PUSH_FILE="$STATE/fail-push"
    export FAIL_FETCH="$STATE/fail-fetch"
    export FAIL_LS_REMOTE="$STATE/fail-ls-remote"
    export FETCHED_COMMIT_FILE="$STATE/fetched-commit"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$ALL_OUT"
}

expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$ERR")"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(cat "$OUT")" || ok "$1: stdout empty"; }
expect_stderr_names() { grep -Eqi -- "$2" "$ERR" && ok "$1: stderr names $2" || fail "$1: stderr missing '$2': $(cat "$ERR")"; }
no_push() { [ -s "$PUSH_LOG" ] && fail "$1: unexpected push: $(cat "$PUSH_LOG")" || ok "$1: no push"; }
stdout_json() { jq -e . "$OUT" >/dev/null 2>&1; }
estic() {
  local desc="$1" filter="$2"; shift 2
  jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1 && ok "$desc" || fail "$desc (stdout: $(cat "$OUT") err: $(cat "$ERR"))"
}

export PATH="$STATE:$PATH"

# ---------- 1. stable channel: cria vVERSION e move latest ----------
clear_remote_tags
set_remote_tag "latest" "$OTHER"
run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" PIPELINE_RELEASE_REF="main" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_GIT="$STATE/git" PIPELINE_NAME="anideck-release" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "latest-tags" 0
if [ "$(wc -l <"$OUT" | tr -d ' ')" = "1" ]; then ok "latest-tags: one stdout line"; else fail "latest-tags: stdout lines $(wc -l <"$OUT")"; fi
estic "latest-tags: passed artifact with latest tags" \
  '.kind=="git-tag" and .stage=="tag" and .passed==true and (.result=="tagged" or .result=="moved")
   and .channel=="stable" and .version=="1.2.3" and .commit==$commit
   and .version_tag=="v1.2.3" and .latest_tag=="latest" and .pipeline=="anideck-release" and .run_id==$run' \
  --arg commit "$COMMIT" --arg run "$RUN_ID"
if grep -Fq -- "push origin refs/tags/v1.2.3:refs/tags/v1.2.3" "$PUSH_LOG"; then
  ok "latest-tags: pushed version tag"
else
  fail "latest-tags: missing version tag push: $(cat "$PUSH_LOG")"
fi
if grep -Fq -- "push --force origin refs/tags/latest:refs/tags/latest" "$PUSH_LOG"; then
  ok "latest-tags: force-pushed latest tag"
else
  fail "latest-tags: missing forced latest push: $(cat "$PUSH_LOG")"
fi
if grep -Fq -- "tag name=v1.2.3 commit=$COMMIT" "$TAG_LOG"; then
  ok "latest-tags: local version tag created at commit"
else
  fail "latest-tags: local version tag missing: $(cat "$TAG_LOG")"
fi
if grep -Fq -- "tag name=latest commit=$COMMIT force=1" "$TAG_LOG"; then
  ok "latest-tags: local latest tag forced at commit"
else
  fail "latest-tags: local latest tag missing: $(cat "$TAG_LOG")"
fi
# version tag must NOT be force-pushed
if grep -Fq -- "push --force origin refs/tags/v1.2.3:refs/tags/v1.2.3" "$PUSH_LOG"; then
  fail "latest-tags: version tag must not be force-pushed"
else
  ok "latest-tags: version tag not force-pushed"
fi

# ---------- 2. prerelease: cria só vVERSION, NÃO toca latest ----------
clear_remote_tags
set_remote_tag "latest" "$OTHER"
run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.3.0-rc.1" PIPELINE_RELEASE_CHANNEL="prerelease" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_GIT="$STATE/git" PIPELINE_NAME="liveplay-release" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "prerelease" 0
estic "prerelease: passed, no stable touch" \
  '.kind=="git-tag" and .passed==true and (.result=="tagged" or .result=="noop")
   and .channel=="prerelease" and .version=="1.3.0-rc.1" and .commit==$commit
   and .version_tag=="v1.3.0-rc.1" and .latest_tag==null' \
  --arg commit "$COMMIT"
if grep -Fq -- "refs/tags/v1.3.0-rc.1" "$PUSH_LOG"; then
  ok "prerelease: pushed version tag"
else
  fail "prerelease: missing version tag push: $(cat "$PUSH_LOG")"
fi
if grep -Fq -- "latest" "$PUSH_LOG"; then
  fail "prerelease: must not touch latest: $(cat "$PUSH_LOG")"
else
  ok "prerelease: latest not pushed"
fi
if grep -Fq -- "latest" "$TAG_LOG"; then
  fail "prerelease: must not tag latest locally: $(cat "$TAG_LOG")"
else
  ok "prerelease: latest not tagged locally"
fi

# ---------- 3. idempotente: tudo já no commit certo => noop ----------
clear_remote_tags
set_remote_tag "v1.2.3" "$COMMIT"
set_remote_tag "latest" "$COMMIT"
run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_GIT="$STATE/git" PIPELINE_NAME="nervature-release" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "noop" 0
estic "noop: result noop" \
  '.passed==true and .result=="noop" and .channel=="stable" and .version_tag=="v1.2.3" and .latest_tag=="latest" and .commit==$commit' \
  --arg commit "$COMMIT"
no_push "noop"

# ---------- 4. conflito: vVERSION existe em OUTRO commit => falha nomeada ----------
clear_remote_tags
set_remote_tag "v1.2.3" "$OTHER"
set_remote_tag "latest" "$OTHER"
run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_GIT="$STATE/git" PIPELINE_NAME="anideck-release" EVENT_HUB_RUN_ID="$RUN_ID"
if [ "$RC" -ne 0 ]; then ok "conflict: exit non-zero ($RC)"; else fail "conflict: exit 0 but should fail"; fi
expect_empty_stdout "conflict"
expect_stderr_names "conflict" "conflict|immutable|already points"
no_push "conflict"
# also confirm latest was not touched (script should fail before moving latest)
if grep -Fq -- "latest" "$TAG_LOG"; then
  fail "conflict: latest must not be touched: $(cat "$TAG_LOG")"
else
  ok "conflict: latest not touched"
fi

# ---------- 5. input inválido => exit 64 ----------
clear_remote_tags

run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN" PIPELINE_GIT="$STATE/git" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "invalid-no-version" 64
expect_empty_stdout "invalid-no-version"
expect_stderr_names "invalid-no-version" "version|missing"

run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="" GITHUB_TOKEN="$TOKEN" PIPELINE_GIT="$STATE/git" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "invalid-no-commit" 64
expect_empty_stdout "invalid-no-commit"
expect_stderr_names "invalid-no-commit" "commit|missing"

run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="not-a-sha" GITHUB_TOKEN="$TOKEN" PIPELINE_GIT="$STATE/git" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "invalid-bad-commit" 64
expect_empty_stdout "invalid-bad-commit"
expect_stderr_names "invalid-bad-commit" "commit|invalid|hex"

run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="banana" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN" PIPELINE_GIT="$STATE/git" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "invalid-bad-channel" 64
expect_empty_stdout "invalid-bad-channel"
expect_stderr_names "invalid-bad-channel" "channel|invalid"

# ---------- 6. token ausente => exit 64 ----------
clear_remote_tags
run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="1.2.3" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="" PIPELINE_GIT="$STATE/git" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "missing-token" 64
expect_empty_stdout "missing-token"
expect_stderr_names "missing-token" "token|GITHUB_TOKEN|missing"

# ---------- 7. token hygiene: never in argv/stdout/stderr; host-scoped config ----------
clear_remote_tags
set_remote_tag "latest" "$OTHER"
run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="9.9.9" PIPELINE_RELEASE_CHANNEL="stable" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_GIT="$STATE/git" PIPELINE_NAME="nervature-release" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "token-hygiene" 0
if grep -Fq -- "$TOKEN" "$ALL_ARGV" "$OUT" "$ERR"; then
  fail "token-hygiene: token leaked in argv/stdout/stderr"
else
  ok "token-hygiene: token absent from argv/stdout/stderr"
fi
if grep -Fq -- "GIT_CONFIG_KEY_0=http.https://github.com/.extraheader" "$GITENV"; then
  ok "token-hygiene: host-scoped GIT_CONFIG key"
else
  fail "token-hygiene: missing host-scoped GIT_CONFIG key: $(cat "$GITENV")"
fi
if grep -Fq -- "GIT_CONFIG_VALUE_0=AUTHORIZATION: Basic " "$GITENV"; then
  ok "token-hygiene: AUTHORIZATION basic header configured"
else
  fail "token-hygiene: missing auth header config: $(cat "$GITENV")"
fi
if grep -Fq -- "GIT_TERMINAL_PROMPT=0" "$GITENV"; then
  ok "token-hygiene: GIT_TERMINAL_PROMPT=0"
else
  fail "token-hygiene: missing GIT_TERMINAL_PROMPT=0"
fi

# ---------- 8. prerelease noop when version already at commit ----------
clear_remote_tags
set_remote_tag "v2.0.0-rc.1" "$COMMIT"
run_tag REPO_URL="$URL" PIPELINE_RELEASE_VERSION="2.0.0-rc.1" PIPELINE_RELEASE_CHANNEL="prerelease" \
  PIPELINE_RELEASE_COMMIT="$COMMIT" GITHUB_TOKEN="$TOKEN" \
  PIPELINE_GIT="$STATE/git" PIPELINE_NAME="nervature-packages-release" EVENT_HUB_RUN_ID="$RUN_ID"
expect_rc "prerelease-noop" 0
estic "prerelease-noop: noop, latest null" '.result=="noop" and .passed==true and .latest_tag==null and .channel=="prerelease"'
no_push "prerelease-noop"

# ---------- summary ----------
printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
