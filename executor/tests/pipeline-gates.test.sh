#!/bin/bash
# ============================================================
# pipeline-gates.test.sh — contract of scripts/pipeline-gates.sh.
#
# Runs the real script against a fake `docker` CLI: the clone `run` and the
# gates `run` are told apart by their inner command, and fail-* files force
# each side to fail. No daemon, no network, no node.
#
# Contract under test:
#   stdout  exactly the input source artifact, one object, only on success
#   stderr  human logs; gate output is redirected here by the script
#   exit    0 gates passed, 64 missing artifact, 1 bad artifact/clone/gates
#
# Cases:
#   ok            clone then gates, artifact echoed unchanged, order recorded
#   no-artifact   64, docker never invoked
#   wrong-kind    image artifact: 1, empty stdout, docker never invoked
#   clone-fail    1, gates never run, empty stdout
#   gates-fail    1, empty stdout
#   token-by-name GITHUB_TOKEN reaches argv only as named GIT_CONFIG_* env
#                 entries (extraheader, never in URL/argv); GIT_TERMINAL_PROMPT=0
#   gates-tools   gate container apt baseline includes python3-pytest, python3-pysubs2, git, ffmpeg
#   gates-identity gate run exports fixed GIT_AUTHOR_*/GIT_COMMITTER_* identity
#   layout-*      gate shell script installs per repo layout: liveplay
#                 (packages/player-ui only), root package.json (pnpm), neither,
#                 and propagates scripts/gate.sh exit code
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-gates.sh"

RUN_ID="evt-gates-1"
URL="https://github.com/ravileal/anime-tracker.git"
SHA=$(printf 'a%.0s' {1..40})
TOKEN="s3cr3t-gates-token"
ART_SRC=$(jq -nc --arg run_id "$RUN_ID" --arg url "$URL" --arg sha "$SHA" \
  '{kind:"source", ref:$url, commit:$sha, run_id:$run_id, pipeline:"anime-tracker"}')
ART_IMG=$(jq -nc --arg run_id "$RUN_ID" \
  '{kind:"image", ref:"img:1", digest:"sha256:x", status:"found", run_id:$run_id, pipeline:"anime-tracker"}')

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || {
  printf 'FAIL - %s missing or not executable\n' "$SCRIPT"
  exit 1
}

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-gates-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT
mkdir -p "$STATE/bin"
export FAKE_STATE="$STATE"

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
joined=" $* "
case "$joined" in
  *" git clone "*)
    echo clone >>"$state/calls.log"
    if [ -e "$state/fail-clone" ]; then
      echo "fake docker: clone failed" >&2
      exit 1
    fi
    ;;
  *"scripts/gate.sh"*)
    echo gates >>"$state/calls.log"
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "-c" ]; then
        printf '%s' "$arg" >"$state/gate-script"
      fi
      prev="$arg"
    done
    echo "fake gate output"
    if [ -e "$state/fail-gates" ]; then
      echo "fake docker: gates failed" >&2
      exit 1
    fi
    ;;
  *)
    echo "fake docker: unexpected run: $*" >&2
    exit 1
    ;;
esac
exit 0
EOF
chmod +x "$STATE/bin/docker"

OUT="$STATE/out"
ERR="$STATE/err"
RC=0

run_gates() { # run_gates <VAR=value>|fail-clone|fail-gates ...
  : >"$OUT"
  : >"$ERR"
  : >"$STATE/docker-argv.log"
  : >"$STATE/calls.log"
  rm -f "$STATE/fail-clone" "$STATE/fail-gates"
  set +e
  (
    unset EVENT_HUB_ARTIFACT GITHUB_TOKEN PIPELINE_DOCKER \
      PIPELINE_GATES_IMAGE PIPELINE_GATES_GIT_IMAGE PIPELINE_GATES_VOLUME
    for assignment in "$@"; do
      case "$assignment" in
        fail-clone) touch "$STATE/fail-clone" ;;
        fail-gates) touch "$STATE/fail-gates" ;;
        *) export "$assignment" ;;
      esac
    done
    export PATH="$STATE/bin:$PATH"
    export PIPELINE_DOCKER="$STATE/bin/docker"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}

expect_rc() {
  if [ "$RC" = "$2" ]; then ok "$1: exit $2"; else fail "$1: exit $RC (wanted $2)"; fi
}

# ---------- ok: clone, then gates, artifact echoed unchanged ----------
run_gates EVENT_HUB_ARTIFACT="$ART_SRC"
expect_rc "ok" 0
if [ "$(cat "$OUT")" = "$ART_SRC" ]; then
  ok "ok: source artifact echoed unchanged"
else
  fail "ok: stdout is not the input artifact: $(cat "$OUT")"
fi
if [ "$(cat "$STATE/calls.log")" = "$(printf 'clone\ngates')" ]; then
  ok "ok: clone ran before gates"
else
  fail "ok: unexpected call order: $(cat "$STATE/calls.log")"
fi
if grep -Fq -- "--entrypoint sh" "$STATE/docker-argv.log"; then
  ok "ok: clone uses --entrypoint sh (alpine/git entrypoint is git itself)"
else
  fail "ok: clone missing --entrypoint sh"
fi
if grep -Fq "fake gate output" "$ERR"; then
  ok "ok: gate output kept off stdout"
else
  fail "ok: gate output missing from stderr"
fi

# ---------- no artifact: 64, docker never invoked ----------
run_gates
expect_rc "no-artifact" 64
if [ -s "$OUT" ]; then fail "no-artifact: stdout not empty"; else ok "no-artifact: stdout empty"; fi
if [ -s "$STATE/docker-argv.log" ]; then fail "no-artifact: docker invoked"; else ok "no-artifact: docker never invoked"; fi

# ---------- wrong kind: 1, docker never invoked ----------
run_gates EVENT_HUB_ARTIFACT="$ART_IMG"
expect_rc "wrong-kind" 1
if [ -s "$STATE/docker-argv.log" ]; then fail "wrong-kind: docker invoked"; else ok "wrong-kind: docker never invoked"; fi

# ---------- clone fails: gates never run ----------
run_gates EVENT_HUB_ARTIFACT="$ART_SRC" fail-clone
expect_rc "clone-fail" 1
if [ -s "$OUT" ]; then fail "clone-fail: stdout not empty"; else ok "clone-fail: stdout empty"; fi
if grep -Fxq gates "$STATE/calls.log"; then fail "clone-fail: gates ran after failed clone"; else ok "clone-fail: gates never ran"; fi

# ---------- gates fail: 1, empty stdout ----------
run_gates EVENT_HUB_ARTIFACT="$ART_SRC" fail-gates
expect_rc "gates-fail" 1
if [ -s "$OUT" ]; then fail "gates-fail: stdout not empty"; else ok "gates-fail: stdout empty"; fi

# ---------- token hygiene: GIT_CONFIG_* env names, no token in URL/argv ----------
run_gates EVENT_HUB_ARTIFACT="$ART_SRC" GITHUB_TOKEN="$TOKEN"
expect_rc "token-by-name" 0
if grep -Fq -- "$TOKEN" "$STATE/docker-argv.log"; then
  fail "token-by-name: token value leaked into docker argv"
else
  ok "token-by-name: token value absent from argv"
fi
if grep -Fq -- "-e GIT_CONFIG_KEY_0" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e GIT_CONFIG_VALUE_0" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e GIT_TERMINAL_PROMPT" "$STATE/docker-argv.log"; then
  ok "token-by-name: GIT_CONFIG_* and GIT_TERMINAL_PROMPT passed as named env entries"
else
  fail "token-by-name: named env entries missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Eq 'x-access-token|GIT_TOKEN|https://[^" ]*@' "$STATE/docker-argv.log"; then
  fail "token-by-name: credential injected into clone URL/argv"
else
  ok "token-by-name: URL stays credential-free (no x-access-token in argv)"
fi
if grep -Fq -- "http.https://github.com/.extraheader" "$STATE/docker-argv.log"; then
  fail "token-by-name: extraheader key value leaked into argv"
else
  ok "token-by-name: config key value not on argv (only env name)"
fi

# ---------- gates container tools + git identity envs ----------
run_gates EVENT_HUB_ARTIFACT="$ART_SRC"
expect_rc "gates-tools" 0
if grep -Fq -- "apt-get install -y -qq sqlite3 python3 python3-pytest python3-pysubs2 jq curl git ffmpeg" "$STATE/gate-script"; then
  ok "gates-tools: apt baseline includes sqlite3 python3 python3-pytest python3-pysubs2 jq curl git ffmpeg"
else
  fail "gates-tools: apt baseline missing required packages: $(cat "$STATE/gate-script")"
fi
if grep -Fq -- "-e GIT_AUTHOR_NAME=Pipeline Gate" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e GIT_AUTHOR_EMAIL=pipeline-gate@localhost" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e GIT_COMMITTER_NAME=Pipeline Gate" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e GIT_COMMITTER_EMAIL=pipeline-gate@localhost" "$STATE/docker-argv.log"; then
  ok "gates-identity: fixed git identity exported to gate container"
else
  fail "gates-identity: git identity env entries missing: $(cat "$STATE/docker-argv.log")"
fi

# ---------- gate shell script: install behavior per repo layout ----------
# Extract the `sh -c` script the script hands to docker and run it with fake
# apt-get/node/npm/pnpm on PATH, inside throwaway repo trees.
LAYOUT_BIN="$STATE/layout-bin"
mkdir -p "$LAYOUT_BIN"
cat >"$LAYOUT_BIN/apt-get" <<'EOF'
#!/bin/bash
printf 'apt-get %s\n' "$*" >>"${LAYOUT_LOG:?}"
exit 0
EOF
cat >"$LAYOUT_BIN/npm" <<'EOF'
#!/bin/bash
printf 'npm %s\n' "$*" >>"${LAYOUT_LOG:?}"
if [ -e "${LAYOUT_FAIL_NPM:-/nonexistent}" ]; then
  echo "fake npm failed" >&2
  exit 1
fi
exit 0
EOF
cat >"$LAYOUT_BIN/pnpm" <<'EOF'
#!/bin/bash
printf 'pnpm %s\n' "$*" >>"${LAYOUT_LOG:?}"
if [ -e "${LAYOUT_FAIL_PNPM:-/nonexistent}" ]; then
  echo "fake pnpm failed" >&2
  exit 1
fi
exit 0
EOF
cat >"$LAYOUT_BIN/node" <<'EOF'
#!/bin/bash
if [ "$1" = "-p" ]; then
  exit 0
fi
printf 'node %s\n' "$*" >>"${LAYOUT_LOG:?}"
if [ -e "${LAYOUT_FAIL_GATE:-/nonexistent}" ]; then
  echo "fake gate failed" >&2
  exit 7
fi
exit 0
EOF
chmod +x "$LAYOUT_BIN"/*

LAYOUT_RC=0
LAYOUT_OUT="$STATE/layout-out"
LAYOUT_ERR="$STATE/layout-err"
run_layout() { # run_layout <case> <fail-gate|fail-npm|-> <setup...>
  local case_name="$1" fail_flag="$2"
  shift 2
  local repo="$STATE/layout/$case_name"
  mkdir -p "$repo/scripts"
  : >"$repo/scripts/gate.sh"
  "$@"
  LAYOUT_LOG="$STATE/layout/$case_name.log"
  : >"$LAYOUT_LOG"
  [ "$fail_flag" != "-" ] && : >"$STATE/layout/$case_name.fail"
  set +e
  (
    cd "$repo" || exit 1
    export PATH="$LAYOUT_BIN:/usr/bin:/bin"
    export LAYOUT_LOG
    [ "$fail_flag" = "fail-gate" ] && export LAYOUT_FAIL_GATE="$STATE/layout/$case_name.fail"
    [ "$fail_flag" = "fail-npm" ] && export LAYOUT_FAIL_NPM="$STATE/layout/$case_name.fail"
    sh -c "$(cat "$STATE/gate-script")"
  ) >"$LAYOUT_OUT" 2>"$LAYOUT_ERR"
  LAYOUT_RC=$?
  set -e
  LAYOUT_REPO="$repo"
}
setup_liveplay() { mkdir -p "$LAYOUT_REPO_DIR/packages/player-ui"; echo '{}' >"$LAYOUT_REPO_DIR/packages/player-ui/package.json"; }
setup_root() { echo '{}' >"$LAYOUT_REPO_DIR/package.json"; }

# liveplay layout: only packages/player-ui/package.json
LAYOUT_REPO_DIR="$STATE/layout/liveplay"
run_layout liveplay - setup_liveplay
if [ "$LAYOUT_RC" = 0 ]; then ok "layout-liveplay: exit 0"; else fail "layout-liveplay: exit $LAYOUT_RC (wanted 0)"; fi
if grep -Fq -- "npm --prefix packages/player-ui install --no-audit --no-fund" "$STATE/layout/liveplay.log"; then
  ok "layout-liveplay: npm installs packages/player-ui"
else
  fail "layout-liveplay: npm install missing: $(cat "$STATE/layout/liveplay.log")"
fi
if grep -Fq -- "pnpm install" "$STATE/layout/liveplay.log"; then
  fail "layout-liveplay: pnpm install ran without root package.json"
else
  ok "layout-liveplay: pnpm install skipped"
fi
if grep -Fq -- "node scripts/gate.sh" "$STATE/layout/liveplay.log"; then
  ok "layout-liveplay: scripts/gate.sh ran"
else
  fail "layout-liveplay: scripts/gate.sh did not run"
fi

# root package.json layout: pnpm install, no packages/player-ui npm
LAYOUT_REPO_DIR="$STATE/layout/root"
run_layout root - setup_root
if [ "$LAYOUT_RC" = 0 ]; then ok "layout-root: exit 0"; else fail "layout-root: exit $LAYOUT_RC (wanted 0)"; fi
if grep -Fq -- "pnpm install --frozen-lockfile --reporter=silent" "$STATE/layout/root.log"; then
  ok "layout-root: pnpm install ran"
else
  fail "layout-root: pnpm install missing: $(cat "$STATE/layout/root.log")"
fi
if grep -Fq -- "npm --prefix packages/player-ui install" "$STATE/layout/root.log"; then
  fail "layout-root: player-ui npm install ran unexpectedly"
else
  ok "layout-root: player-ui npm install skipped"
fi
if grep -Fq -- "node scripts/gate.sh" "$STATE/layout/root.log"; then
  ok "layout-root: scripts/gate.sh ran"
else
  fail "layout-root: scripts/gate.sh did not run"
fi

# neither package.json: no install, gate still runs
LAYOUT_REPO_DIR="$STATE/layout/neither"
run_layout neither - true
if [ "$LAYOUT_RC" = 0 ]; then ok "layout-neither: exit 0"; else fail "layout-neither: exit $LAYOUT_RC (wanted 0)"; fi
if grep -Eq -- "^(npm|pnpm) " "$STATE/layout/neither.log"; then
  fail "layout-neither: an install ran: $(cat "$STATE/layout/neither.log")"
else
  ok "layout-neither: no install ran"
fi
if grep -Fq -- "node scripts/gate.sh" "$STATE/layout/neither.log"; then
  ok "layout-neither: scripts/gate.sh ran"
else
  fail "layout-neither: scripts/gate.sh did not run"
fi

# gate failure exit code propagates in liveplay layout
LAYOUT_REPO_DIR="$STATE/layout/gate-fails"
run_layout gate-fails fail-gate setup_liveplay
if [ "$LAYOUT_RC" = 7 ]; then ok "layout-gate-fails: gate exit 7 propagated"; else fail "layout-gate-fails: exit $LAYOUT_RC (wanted 7)"; fi

# packages/player-ui npm failure: message on stderr, exit 1
LAYOUT_REPO_DIR="$STATE/layout/npm-fails"
run_layout npm-fails fail-npm setup_liveplay
if [ "$LAYOUT_RC" = 1 ]; then ok "layout-npm-fails: exit 1"; else fail "layout-npm-fails: exit $LAYOUT_RC (wanted 1)"; fi
if grep -Fq -- "npm install packages/player-ui failed" "$LAYOUT_ERR"; then
  ok "layout-npm-fails: failure message on stderr"
else
  fail "layout-npm-fails: failure message missing: $(cat "$LAYOUT_ERR")"
fi
if grep -Fq -- "node scripts/gate.sh" "$STATE/layout/npm-fails.log"; then
  fail "layout-npm-fails: gate ran after npm failure"
else
  ok "layout-npm-fails: gate skipped after npm failure"
fi

# translator layout: no scripts/gate.sh, has scripts/gate-translator.sh
TREPO="$STATE/layout/translator"
mkdir -p "$TREPO/scripts"
cat >"$TREPO/scripts/gate-translator.sh" <<'EOF'
#!/bin/bash
printf 'gate-translator %s\n' "$*" >>"${LAYOUT_LOG:?}"
exit "${GATE_TRANSLATOR_RC:-0}"
EOF
chmod +x "$TREPO/scripts/gate-translator.sh"
TLOG="$STATE/layout/translator.log"
run_layout_translator() { # <rc>
  local want_rc="$1"
  : >"$TLOG"
  set +e
  (
    cd "$TREPO" || exit 1
    export PATH="$LAYOUT_BIN:/usr/bin:/bin"
    export LAYOUT_LOG="$TLOG"
    export GATE_TRANSLATOR_RC="$want_rc"
    sh -c "$(cat "$STATE/gate-script")"
  ) >"$STATE/layout/translator-out" 2>"$STATE/layout/translator-err"
  LAYOUT_RC=$?
  set -e
}
run_layout_translator 0
if [ "$LAYOUT_RC" = 0 ]; then ok "layout-translator: exit 0"; else fail "layout-translator: exit $LAYOUT_RC (wanted 0)"; fi
if grep -Fq -- "gate-translator" "$TLOG"; then
  ok "layout-translator: scripts/gate-translator.sh ran"
else
  fail "layout-translator: gate-translator did not run: $(cat "$TLOG")"
fi
if grep -Fq -- "node scripts/gate.sh" "$TLOG"; then
  fail "layout-translator: node scripts/gate.sh ran without scripts/gate.sh"
else
  ok "layout-translator: node scripts/gate.sh skipped when absent"
fi
run_layout_translator 7
if [ "$LAYOUT_RC" = 7 ]; then ok "layout-translator: gate exit 7 propagated"; else fail "layout-translator: exit $LAYOUT_RC (wanted 7)"; fi

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
