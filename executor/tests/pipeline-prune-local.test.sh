#!/bin/bash
# ============================================================
# pipeline-prune-local.test.sh — contract of scripts/pipeline-prune-local.sh
#
# Fake docker records every argv and can fail per action. Covers defaults
# (builder prune -af + image prune -f --filter until=24h), master switch 0,
# each action disabled, custom until, invalid flags/until (exit 64, empty
# stdout, zero docker calls), best-effort partial failures (warning, other
# action still runs, exit 0, result partial), safety (never -a/system prune/
# rmi, never protected tags), one JSON line on stdout, pipeline/run_id fields.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-prune-local.sh"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-prune-local-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

ARGV_LOG="$STATE/argv.log"
ALL_ARGV="$STATE/all-argv.log"
OUT="$STATE/out"
ERR="$STATE/err"
: >"$ARGV_LOG"
: >"$ALL_ARGV"

cat >"$STATE/docker" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$ARGV_LOG"
printf 'fake docker stdout %s\n' "\$1"
if [ "\${FAKE_DOCKER_FAIL:-}" = "\$1" ]; then
  printf 'fake docker failure on %s\n' "\$1" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$STATE/docker"

RC=0
run_prune() { # VAR=value...
  : >"$OUT"; : >"$ERR"; : >"$ARGV_LOG"
  set +e
  (
    unset PIPELINE_LOCAL_PRUNE PIPELINE_LOCAL_PRUNE_BUILD_CACHE \
      PIPELINE_LOCAL_PRUNE_DANGLING PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL \
      PIPELINE_DOCKER PIPELINE_NAME EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID \
      FAKE_DOCKER_FAIL
    export PIPELINE_DOCKER="$STATE/docker"
    export PIPELINE_NAME="release-test"
    export EVENT_HUB_EVENT_ID="evt-local-prune-1"
    for a in "$@"; do
      export "$a"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$ARGV_LOG" >>"$ALL_ARGV"
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$ERR")"; }
expect_one_line() {
  if [ "$(wc -l <"$OUT")" = "1" ] && jq -e . "$OUT" >/dev/null 2>&1; then
    ok "$1: exactly one JSON line on stdout"
  else
    fail "$1: stdout not one JSON line: $(cat "$OUT")"
  fi
}
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(cat "$OUT")" || ok "$1: stdout empty"; }
expect_stderr_names() { grep -Eqi -- "$2" "$ERR" && ok "$1: stderr names $2" || fail "$1: stderr missing '$2': $(cat "$ERR")"; }
expect_zero_calls() { [ ! -s "$ARGV_LOG" ] && ok "$1: zero docker calls" || fail "$1: docker called: $(tr '\n' ';' <"$ARGV_LOG")"; }
expect_argv() { # desc expected_line...
  local desc="$1"; shift
  local expected actual
  expected=$(printf '%s\n' "$@")
  actual=$(cat "$ARGV_LOG")
  if [ "$actual" = "$expected" ]; then
    ok "$desc: exact docker argv"
  else
    fail "$desc: docker argv mismatch: $(printf '%s' "$actual" | tr '\n' ';')"
  fi
}
jcheck() { # desc filter [jq args...]
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1; then
    ok "$desc"
  else
    fail "$desc (stdout: $(cat "$OUT"))"
  fi
}

# ---------- 1. defaults: both actions, exact argv, one JSON line ----------
run_prune
expect_rc "default" 0
expect_one_line "default"
expect_argv "default" "builder prune -af" "image prune -f --filter until=24h"
jcheck "default: pruned with both actions and contract fields" \
  '.kind=="local_prune" and .stage=="local-prune" and .passed==true
   and .result=="pruned" and .build_cache=="pruned" and .dangling=="pruned"
   and .warnings==[] and .pipeline=="release-test" and .run_id=="evt-local-prune-1"'
if grep -Fq "fake docker stdout" "$OUT"; then
  fail "default: docker stdout leaked into script stdout"
else
  ok "default: docker stdout did not leak into script stdout"
fi
expect_stderr_names "default" "build cache"

# ---------- 2. master switch 0: zero docker calls, disabled JSON ----------
run_prune PIPELINE_LOCAL_PRUNE=0
expect_rc "master-0" 0
expect_one_line "master-0"
expect_zero_calls "master-0"
jcheck "master-0: disabled, both skipped, no warnings" \
  '.kind=="local_prune" and .stage=="local-prune" and .passed==true
   and .result=="disabled" and .build_cache=="skipped" and .dangling=="skipped"
   and .warnings==[] and .pipeline=="release-test" and .run_id=="evt-local-prune-1"'

# ---------- 3. build cache disabled ----------
run_prune PIPELINE_LOCAL_PRUNE_BUILD_CACHE=0
expect_rc "build-cache-0" 0
expect_one_line "build-cache-0"
expect_argv "build-cache-0" "image prune -f --filter until=24h"
jcheck "build-cache-0: only dangling pruned" \
  '.result=="pruned" and .build_cache=="skipped" and .dangling=="pruned" and .warnings==[]'

# ---------- 4. dangling disabled ----------
run_prune PIPELINE_LOCAL_PRUNE_DANGLING=0
expect_rc "dangling-0" 0
expect_one_line "dangling-0"
expect_argv "dangling-0" "builder prune -af"
jcheck "dangling-0: only build cache pruned" \
  '.result=="pruned" and .build_cache=="pruned" and .dangling=="skipped" and .warnings==[]'

# ---------- 5. custom until ----------
run_prune PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL=6h
expect_rc "until-custom" 0
expect_one_line "until-custom"
expect_argv "until-custom" "builder prune -af" "image prune -f --filter until=6h"
jcheck "until-custom: pruned" \
  '.result=="pruned" and .build_cache=="pruned" and .dangling=="pruned"'

# ---------- 6. both disabled with master on: noop, zero calls ----------
run_prune PIPELINE_LOCAL_PRUNE_BUILD_CACHE=0 PIPELINE_LOCAL_PRUNE_DANGLING=0
expect_rc "noop" 0
expect_one_line "noop"
expect_zero_calls "noop"
jcheck "noop: both skipped, no warnings" \
  '.result=="noop" and .build_cache=="skipped" and .dangling=="skipped" and .warnings==[]'

# ---------- 7. invalid flags/until: exit 64, empty stdout, zero calls ----------
for bad_spec in \
  "bad-master|PIPELINE_LOCAL_PRUNE=yes|PIPELINE_LOCAL_PRUNE" \
  "bad-build-cache|PIPELINE_LOCAL_PRUNE_BUILD_CACHE=2|PIPELINE_LOCAL_PRUNE_BUILD_CACHE" \
  "bad-dangling|PIPELINE_LOCAL_PRUNE_DANGLING=true|PIPELINE_LOCAL_PRUNE_DANGLING" \
  "bad-until-days|PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL=1d|PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL" \
  "bad-until-compound|PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL=24h30m|PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL" \
  "bad-until-alpha|PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL=abc|PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL"; do
  IFS='|' read -r cname assignment varname <<<"$bad_spec"
  run_prune "$assignment"
  expect_rc "$cname" 64
  expect_empty_stdout "$cname"
  expect_stderr_names "$cname" "$varname"
  expect_zero_calls "$cname"
done

# ---------- 8. builder failure: warning, dangling still runs, partial, exit 0 ----------
run_prune FAKE_DOCKER_FAIL=builder
expect_rc "builder-fail" 0
expect_one_line "builder-fail"
expect_argv "builder-fail" "builder prune -af" "image prune -f --filter until=24h"
jcheck "builder-fail: partial, build_cache failed, dangling pruned, one warning" \
  '.result=="partial" and .build_cache=="failed" and .dangling=="pruned"
   and (.warnings | length) == 1 and (.warnings[0] | test("build cache"; "i"))'
expect_stderr_names "builder-fail" "warning"

# ---------- 9. image prune failure: warning, partial, exit 0 ----------
run_prune FAKE_DOCKER_FAIL=image
expect_rc "image-fail" 0
expect_one_line "image-fail"
expect_argv "image-fail" "builder prune -af" "image prune -f --filter until=24h"
jcheck "image-fail: partial, dangling failed, build_cache pruned, one warning" \
  '.result=="partial" and .build_cache=="pruned" and .dangling=="failed"
   and (.warnings | length) == 1 and (.warnings[0] | test("dangling|image"; "i"))'
expect_stderr_names "image-fail" "warning"

# ---------- 10. PIPELINE_NAME and run id fallback ----------
run_prune PIPELINE_NAME=custom-release EVENT_HUB_EVENT_ID= EVENT_HUB_RUN_ID=evt-run-2
expect_rc "pipeline-fields" 0
expect_one_line "pipeline-fields"
jcheck "pipeline-fields: custom pipeline and EVENT_HUB_RUN_ID fallback" \
  '.pipeline=="custom-release" and .run_id=="evt-run-2"'

# ---------- 11. safety: never system prune/rmi/image prune -a/protected tags ----------
if grep -Eq '(^| )system prune|(^| )rmi' "$ALL_ARGV"; then
  fail "safety: forbidden command recorded: $(grep -E '(^| )system prune|(^| )rmi' "$ALL_ARGV" | tr '\n' ';')"
else
  ok "safety: no system prune or rmi ever invoked"
fi
if grep -E '^image prune( |$)' "$ALL_ARGV" | grep -Eq '(^| )-a(f|ll)?( |$)'; then
  fail "safety: image prune -a recorded: $(grep -E '^image prune' "$ALL_ARGV" | tr '\n' ';')"
else
  ok "safety: image prune never used -a"
fi
if grep -Eq 'hub-executor:local|hub-executor:trace-95538a3|ffmpeg-tools:local|translator:latest' "$ALL_ARGV"; then
  fail "safety: protected tag passed to docker"
else
  ok "safety: protected tags never passed to docker"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
