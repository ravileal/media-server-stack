#!/bin/bash
# ============================================================
# pipeline-capture-multi.test.sh — contract of scripts/pipeline-capture-multi.sh.
#
# Runs the real command against two stand-in collectors: each stub records its
# argv and can be told to fail or emit a malformed artifact. The test proves
# preference, fallback, rejection and secret hygiene without a registry or a
# Docker daemon.
#
# Contract under test:
#   stdout  exactly ONE JSON object, the same artifact shape as the collectors
#   stderr  human logs with source=<local|registry> and reason=<preference|fallback>
#   exit    0 chosen artifact, 1 no valid source, 64 invalid env
#
# Cases:
#   both-ok-local     default picks local (reason=preference)
#   both-ok-registry  CAPTURE_PREFER=registry picks registry
#   fallback-local    preferred registry fails -> local (reason=fallback)
#   fallback-registry preferred local fails -> registry (reason=fallback)
#   no-source         both fail -> 1, empty stdout, "no valid image"
#   malformed         preferred emits junk -> other source (reason=fallback)
#   double-object     preferred emits two objects -> rejected, fallback
#   bad-prefer        CAPTURE_PREFER=wat -> 64, no collector invoked
#   no-run-id         EVENT_HUB_EVENT_ID unset -> 64
#   secret-argv       token absent from argv/stdout/stderr
#   json-shape        chosen artifact has kind/status/ref/run_id contract
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-capture-multi.sh"

RUN_ID="evt-multi-1"
TOKEN="s3cr3t-multi-token"
IMG_REG="ghcr.io/ravileal/anime-tracker-api:latest"
IMG_LOCAL="anime-tracker-api:local"
DIGEST_REG="sha256:$(printf 'a%.0s' {1..64})"
DIGEST_LOCAL="sha256:$(printf 'b%.0s' {1..64})"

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

if [ ! -f "$SCRIPT" ]; then
  printf 'FAIL - %s missing\n' "$SCRIPT"
  exit 1
fi

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-capture-multi-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

OUT="$STATE/out"
ERR="$STATE/err"
ARGV="$STATE/argv.log"
ALL="$STATE/all-output.log"
RC=0

# Two artifacts with the exact collector shape; the stubs just cat their file.
jq -nc --arg run_id "$RUN_ID" --arg image "$IMG_REG" --arg digest "$DIGEST_REG" \
  '{run_id: $run_id, pipeline: "anime-tracker", stage: "capture", image: $image,
    registry: "ghcr.io", digest: $digest, status: "found", kind: "image", ref: $image}' \
  >"$STATE/registry-artifact.json"
jq -nc --arg run_id "$RUN_ID" --arg image "$IMG_LOCAL" --arg digest "$DIGEST_LOCAL" \
  '{run_id: $run_id, pipeline: "anime-tracker", stage: "capture", image: $image,
    registry: "local", digest: $digest, status: "found", kind: "image", ref: $image}' \
  >"$STATE/local-artifact.json"

make_stub() { # make_stub <path> <source> <artifact-file> <rc-var> <mode-var>
  local path="$1" source="$2" artifact="$3" rc_var="$4" mode_var="$5"
  cat >"$path" <<EOF
#!/bin/bash
{
  printf 'argv'
  printf ' %s' "\$@"
  printf '\n'
} >>"\$ARGV_FILE"
rc="\${$rc_var:-0}"
if [ "\$rc" != "0" ]; then
  printf '%s-stub: forced failure\n' '$source' >&2
  exit "\$rc"
fi
if [ "\${$mode_var:-}" = "malformed" ]; then
  printf 'not-json\n'
  exit 0
fi
if [ "\${$mode_var:-}" = "double" ]; then
  cat '$artifact'
  cat '$artifact'
  exit 0
fi
cat '$artifact'
EOF
  chmod +x "$path"
}
make_stub "$STATE/registry-stub" registry "$STATE/registry-artifact.json" REGISTRY_RC REGISTRY_MODE
make_stub "$STATE/local-stub" local "$STATE/local-artifact.json" LOCAL_RC LOCAL_MODE

run_multi() {
  : >"$OUT"
  : >"$ERR"
  set +e
  (
    unset EVENT_HUB_EVENT_ID CAPTURE_PREFER DEPLOY_REGISTRY_TOKEN \
      REGISTRY_RC REGISTRY_MODE LOCAL_RC LOCAL_MODE \
      PIPELINE_CAPTURE_REGISTRY_CMD PIPELINE_CAPTURE_LOCAL_CMD
    for assignment in "$@"; do
      export "$assignment"
    done
    export ARGV_FILE="$ARGV"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$ALL"
}

STUB_ENV=(
  "PIPELINE_CAPTURE_REGISTRY_CMD=$STATE/registry-stub"
  "PIPELINE_CAPTURE_LOCAL_CMD=$STATE/local-stub"
)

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
expect_one_line() {
  if [ "$(wc -l <"$OUT")" = "1" ]; then
    ok "$1: exactly one stdout line"
  else
    fail "$1: stdout has $(wc -l <"$OUT") lines"
  fi
}
expect_stderr_contains() {
  if grep -Fq -- "$2" "$ERR"; then
    ok "$1: stderr has '$2'"
  else
    fail "$1: stderr missing '$2'"
  fi
}
expect_stdout_not_contains() {
  if grep -Fq -- "$2" "$OUT"; then
    fail "$1: stdout contains forbidden '$2'"
  else
    ok "$1: stdout free of '$2'"
  fi
}
expect_no_collector_called() {
  if [ -s "$ARGV" ]; then
    fail "$1: a collector was invoked: $(cat "$ARGV")"
  else
    ok "$1: no collector invoked"
  fi
}
check_json() { # check_json <desc> <json> <jq-filter> [jq args...]
  local desc="$1" json="$2" filter="$3"
  shift 3
  if printf '%s' "$json" | jq -e "$@" "$filter" >/dev/null 2>&1; then
    ok "$desc"
  else
    fail "$desc"
  fi
}

: >"$ALL"

# ---------- 1. both collectors ok, default preference is local ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" "${STUB_ENV[@]}"
expect_rc "both-ok-local" 0
expect_one_line "both-ok-local"
check_json "both-ok-local: local artifact chosen" "$(cat "$OUT")" \
  '.image == $img and .digest == $digest' --arg img "$IMG_LOCAL" --arg digest "$DIGEST_LOCAL"
expect_stderr_contains "both-ok-local" "source=local"
expect_stderr_contains "both-ok-local" "reason=preference"
expect_stdout_not_contains "both-ok-local" "$IMG_REG"

# ---------- 2. both ok, registry explicitly preferred ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" CAPTURE_PREFER=registry "${STUB_ENV[@]}"
expect_rc "both-ok-registry" 0
check_json "both-ok-registry: registry artifact chosen" "$(cat "$OUT")" \
  '.image == $img and .digest == $digest' --arg img "$IMG_REG" --arg digest "$DIGEST_REG"
expect_stderr_contains "both-ok-registry" "source=registry"
expect_stderr_contains "both-ok-registry" "reason=preference"
expect_stdout_not_contains "both-ok-registry" "$IMG_LOCAL"

# ---------- 3. preferred registry fails -> local fallback ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" CAPTURE_PREFER=registry REGISTRY_RC=1 "${STUB_ENV[@]}"
expect_rc "fallback-local" 0
check_json "fallback-local: local artifact chosen" "$(cat "$OUT")" \
  '.image == $img' --arg img "$IMG_LOCAL"
expect_stderr_contains "fallback-local" "source=local"
expect_stderr_contains "fallback-local" "reason=fallback"
expect_stdout_not_contains "fallback-local" "$IMG_REG"

# ---------- 4. preferred local fails -> registry fallback ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" LOCAL_RC=1 "${STUB_ENV[@]}"
expect_rc "fallback-registry" 0
check_json "fallback-registry: registry artifact chosen" "$(cat "$OUT")" \
  '.image == $img' --arg img "$IMG_REG"
expect_stderr_contains "fallback-registry" "source=registry"
expect_stderr_contains "fallback-registry" "reason=fallback"
expect_stdout_not_contains "fallback-registry" "$IMG_LOCAL"

# ---------- 5. both collectors fail -> nothing published ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" LOCAL_RC=1 REGISTRY_RC=1 "${STUB_ENV[@]}"
expect_rc "no-source" 1
expect_empty_stdout "no-source"
expect_stderr_contains "no-source" "no valid image"

# ---------- 6. preferred artifact malformed -> other source wins ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" LOCAL_MODE=malformed "${STUB_ENV[@]}"
expect_rc "malformed" 0
check_json "malformed: registry artifact chosen" "$(cat "$OUT")" \
  '.image == $img' --arg img "$IMG_REG"
expect_stderr_contains "malformed" "source=registry"
expect_stderr_contains "malformed" "reason=fallback"
expect_stdout_not_contains "malformed" "$IMG_LOCAL"

# ---------- 6b. preferred emits two JSON objects -> rejected, registry fallback ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" LOCAL_MODE=double "${STUB_ENV[@]}"
expect_rc "double-object" 0
expect_one_line "double-object"
check_json "double-object: registry artifact chosen" "$(cat "$OUT")" \
  '.image == $img' --arg img "$IMG_REG"
expect_stderr_contains "double-object" "source=registry"
expect_stderr_contains "double-object" "reason=fallback"
expect_stdout_not_contains "double-object" "$IMG_LOCAL"

# ---------- 7. invalid preference -> 64, collectors never invoked ----------
: >"$ARGV"
rm -f "$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" CAPTURE_PREFER=wat "${STUB_ENV[@]}"
expect_rc "bad-prefer" 64
expect_empty_stdout "bad-prefer"
expect_no_collector_called "bad-prefer"

# ---------- 8. missing run id -> 64, no artifact ----------
: >"$ARGV"
run_multi "${STUB_ENV[@]}"
expect_rc "no-run-id" 64
expect_empty_stdout "no-run-id"
expect_no_collector_called "no-run-id"

# ---------- 9. secret never reaches argv/stdout/stderr ----------
: >"$ARGV"
run_multi EVENT_HUB_EVENT_ID="$RUN_ID" DEPLOY_REGISTRY_TOKEN="$TOKEN" "${STUB_ENV[@]}"
expect_rc "secret-argv" 0
if grep -Fq -- "$TOKEN" "$ALL" || grep -Fq -- "$TOKEN" "$ARGV"; then
  fail "secret-argv: token leaked into argv/stdout/stderr"
else
  ok "secret-argv: token only in subprocess environment"
fi

# ---------- 10. chosen artifact keeps the collector contract ----------
check_json "json-shape: kind/status/ref/run_id" "$(cat "$OUT")" \
  '.kind == "image" and .status == "found" and .ref == .image and .run_id == $run_id' \
  --arg run_id "$RUN_ID"
check_json "json-shape: all collector fields present" "$(cat "$OUT")" \
  '(keys | sort) == ["digest","image","kind","pipeline","ref","registry","run_id","stage","status"]'

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
