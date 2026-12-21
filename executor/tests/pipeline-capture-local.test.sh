#!/bin/bash
# ============================================================
# pipeline-capture-local.test.sh — contract of scripts/pipeline-capture-local.sh.
#
# Runs the real script against a fake `docker` CLI (no daemon, no socket). The
# stand-in records every argv line so the test can prove the connector only
# inspects images (never pull/login) and never puts a credential on argv.
#
# Contract under test:
#   stdout  exactly ONE JSON object with the canonical image artifact:
#           {"run_id","pipeline","stage":"capture","image","registry",
#            "kind":"image","ref":<chosen image>,"digest","status":"found",
#            "local_image_id":<digest>,"version":"","commit":"","source_ref":"",
#            "channel":"","tags":[],"remote_digest":"","published":false}
#   stderr  human logs only
#   exit    0 found, 64 missing EVENT_HUB_EVENT_ID, 1 no image / bad digest /
#           docker failure
#
# Cases:
#   deploy-image        DEPLOY_IMAGE wins, registry derived from the ref
#   custom-name         PIPELINE_NAME honoured, local tag -> registry "local"
#   candidates          most recently created local tag of LOCAL_IMAGE_CANDIDATES
#                       wins; missing candidates are skipped, not fatal
#   single-image        LOCAL_IMAGE is used when the list is unset
#   precedence          DEPLOY_IMAGE outranks LOCAL_IMAGE_CANDIDATES
#   no-candidates       no image configured: 1, empty stdout, clear stderr
#   no-such-image       none of the candidates exists: 1, empty stdout
#   deploy-missing      DEPLOY_IMAGE absent from the daemon: 1, empty stdout
#   no-run-id           64, empty stdout
#   bad-digest          malformed inspect id: 1, empty stdout
#   docker-fail         docker CLI failure: 1, empty stdout
#   token-absent        credentials never reach argv, stdout or stderr
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-capture-local.sh"

RUN_ID="evt-local-1"
TOKEN="s3cr3t-local-token"
USER="ravileal"
IMG_REG="ghcr.io/ravileal/anime-tracker-api:latest"
IMG_OLD="anime-tracker-api:old"
IMG_NEW="anime-tracker-api:local"
IMG_MISSING="anime-tracker-api:missing"
DIGEST_OLD="sha256:$(printf 'a%.0s' {1..64})"
DIGEST_NEW="sha256:$(printf 'b%.0s' {1..64})"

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

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-capture-local-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# The fake daemon: one TSV line per image (ref, id, RFC3339 creation time).
# Every docker invocation is recorded before it is answered.
IMAGES="$STATE/images.tsv"
ARGV="$STATE/docker-argv.log"
: >"$IMAGES"
: >"$ARGV"
write_image() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$IMAGES"; }

cat >"$STATE/docker" <<'EOF'
#!/bin/bash
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$ARGV_FILE"
if [ "$1 $2" != "image inspect" ]; then
  printf 'fake docker: unexpected command: %s\n' "$*" >&2
  exit 2
fi
ref=""
fmt=""
for ((i = 1; i <= $#; i++)); do
  if [ "${!i}" = "--format" ]; then
    j=$((i + 1))
    fmt="${!j}"
  fi
done
ref="${!#}"
line=$(awk -F '\t' -v r="$ref" '$1 == r { print; exit }' "$IMAGES_FILE")
if [ -z "$line" ]; then
  printf 'Error: No such image: %s\n' "$ref" >&2
  exit 1
fi
id=$(printf '%s' "$line" | cut -f2)
created=$(printf '%s' "$line" | cut -f3)
case "$fmt" in
  '{{.Id}} {{.Created}}') printf '%s %s\n' "$id" "$created" ;;
  '{{.Id}}') printf '%s\n' "$id" ;;
  '{{.Created}}') printf '%s\n' "$created" ;;
  *)
    printf 'fake docker: unsupported format: %s\n' "$fmt" >&2
    exit 2
    ;;
esac
EOF
cat >"$STATE/docker-broken" <<'EOF'
#!/bin/bash
printf 'fake docker: daemon unavailable\n' >&2
exit 2
EOF
chmod +x "$STATE/docker" "$STATE/docker-broken"

OUT="$STATE/out"
ERR="$STATE/err"
RC=0
run_local() {
  : >"$OUT"
  : >"$ERR"
  set +e
  (
    unset DEPLOY_IMAGE LOCAL_IMAGE LOCAL_IMAGE_CANDIDATES EVENT_HUB_EVENT_ID \
      PIPELINE_NAME PIPELINE_DOCKER DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN
    for assignment in "$@"; do
      export "$assignment"
    done
    export ARGV_FILE="$ARGV" IMAGES_FILE="$IMAGES"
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
expect_inspected() { # expect_inspected <desc> <image>
  if grep -Fq -- " image inspect " "$ARGV" && grep -Fq -- " $2" "$ARGV"; then
    ok "$1"
  else
    fail "$1"
  fi
}
expect_no_mutating_docker() {
  if grep -Eqi ' (pull|login|push|build|run|rm|tag) ' "$ARGV"; then
    fail "no pull/login/push/build in docker argv"
  else
    ok "no pull/login/push/build in docker argv"
  fi
}

DOCKER_ENV="PIPELINE_DOCKER=$STATE/docker"
: >"$STATE/all-output.log"

# ---------- 1. DEPLOY_IMAGE is the artifact ref ----------
: >"$ARGV"
write_image "$IMG_REG" "$DIGEST_OLD" "2026-12-04T10:00:00Z"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  DEPLOY_IMAGE="$IMG_REG" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  "$DOCKER_ENV"
expect_rc "deploy-image" 0
expect_one_line "deploy-image"
check_json "deploy-image: exact image artifact contract" "$(cat "$OUT")" \
  '. as $o
   | (keys | sort) == ["channel","commit","digest","image","kind","local_image_id","pipeline","published","ref","registry","remote_digest","run_id","source_ref","stage","status","tags","version"]
     and $o.run_id == $run_id and $o.pipeline == "anime-tracker"
     and $o.stage == "capture" and $o.image == $ref
     and $o.kind == "image" and $o.ref == $ref
     and $o.registry == "ghcr.io" and $o.digest == $digest
     and $o.status == "found" and $o.published == false
     and $o.local_image_id == $digest and $o.remote_digest == ""
     and $o.tags == []' \
  --arg run_id "$RUN_ID" --arg ref "$IMG_REG" --arg digest "$DIGEST_OLD"
expect_inspected "deploy-image: inspected the requested image" "$IMG_REG"
expect_no_mutating_docker

# ---------- 2. custom pipeline name, local tag ----------
: >"$ARGV"
write_image "$IMG_NEW" "$DIGEST_NEW" "2026-12-05T12:00:00Z"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  DEPLOY_IMAGE="$IMG_NEW" \
  PIPELINE_NAME="my-pipeline" \
  "$DOCKER_ENV"
expect_rc "custom-name" 0
check_json "custom-name: pipeline name and local registry" "$(cat "$OUT")" \
  '.pipeline == "my-pipeline" and .ref == $ref and .registry == "local"' \
  --arg ref "$IMG_NEW"

# ---------- 3. most recent candidate, missing candidate skipped ----------
: >"$ARGV"
write_image "$IMG_OLD" "$DIGEST_OLD" "2026-12-04T10:00:00Z"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  LOCAL_IMAGE_CANDIDATES="$IMG_OLD $IMG_NEW $IMG_MISSING" \
  "$DOCKER_ENV"
expect_rc "candidates" 0
expect_one_line "candidates"
check_json "candidates: newest existing tag wins" "$(cat "$OUT")" \
  '.ref == $ref and .image == $ref and .digest == $digest and .status == "found"' \
  --arg ref "$IMG_NEW" --arg digest "$DIGEST_NEW"
expect_inspected "candidates: older tag was checked" "$IMG_OLD"
expect_inspected "candidates: newest tag was checked" "$IMG_NEW"
expect_inspected "candidates: missing tag was checked" "$IMG_MISSING"
expect_no_mutating_docker

# ---------- 4. single LOCAL_IMAGE ----------
: >"$ARGV"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  LOCAL_IMAGE="$IMG_OLD" \
  "$DOCKER_ENV"
expect_rc "single-image" 0
check_json "single-image: LOCAL_IMAGE is the artifact ref" "$(cat "$OUT")" \
  '.ref == $ref and .digest == $digest' --arg ref "$IMG_OLD" --arg digest "$DIGEST_OLD"

# ---------- 5. DEPLOY_IMAGE outranks the candidate list ----------
: >"$ARGV"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  DEPLOY_IMAGE="$IMG_REG" \
  LOCAL_IMAGE_CANDIDATES="$IMG_NEW" \
  "$DOCKER_ENV"
expect_rc "precedence" 0
check_json "precedence: DEPLOY_IMAGE wins over newer candidates" "$(cat "$OUT")" \
  '.ref == $ref' --arg ref "$IMG_REG"
if grep -Fq -- " $IMG_NEW" "$ARGV"; then
  fail "precedence: candidate list was still inspected"
else
  ok "precedence: candidate list was not inspected"
fi

# ---------- 6. nothing configured ----------
: >"$ARGV"
run_local EVENT_HUB_EVENT_ID="$RUN_ID" "$DOCKER_ENV"
expect_rc "no-candidates" 1
expect_empty_stdout "no-candidates"
expect_stderr "no-candidates"
if [ -s "$ARGV" ]; then
  fail "no-candidates: docker was called"
else
  ok "no-candidates: docker was not called"
fi

# ---------- 7. candidates configured but none present ----------
: >"$ARGV"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  LOCAL_IMAGE_CANDIDATES="$IMG_MISSING" \
  "$DOCKER_ENV"
expect_rc "no-such-image" 1
expect_empty_stdout "no-such-image"
expect_stderr "no-such-image"
if grep -Fq -- "$IMG_MISSING" "$ERR"; then
  ok "no-such-image: stderr names the missing candidate"
else
  fail "no-such-image: stderr does not name the missing candidate"
fi

# ---------- 8. DEPLOY_IMAGE not present locally ----------
: >"$ARGV"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  DEPLOY_IMAGE="$IMG_MISSING" \
  "$DOCKER_ENV"
expect_rc "deploy-missing" 1
expect_empty_stdout "deploy-missing"
expect_stderr "deploy-missing"

# ---------- 9. missing run id ----------
: >"$ARGV"
run_local DEPLOY_IMAGE="$IMG_REG" "$DOCKER_ENV"
expect_rc "no-run-id" 64
expect_empty_stdout "no-run-id"

# ---------- 10. malformed digest ----------
: >"$ARGV"
write_image "$IMG_MISSING" "not-a-sha256" "2026-12-05T13:00:00Z"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  DEPLOY_IMAGE="$IMG_MISSING" \
  "$DOCKER_ENV"
expect_rc "bad-digest" 1
expect_empty_stdout "bad-digest"
expect_stderr "bad-digest"

# ---------- 11. docker CLI failure ----------
: >"$ARGV"
run_local \
  EVENT_HUB_EVENT_ID="$RUN_ID" \
  DEPLOY_IMAGE="$IMG_REG" \
  PIPELINE_DOCKER="$STATE/docker-broken"
expect_rc "docker-fail" 1
expect_empty_stdout "docker-fail"
expect_stderr "docker-fail"

# ---------- 12. credentials never leak ----------
if grep -Fq -- "$TOKEN" "$STATE/all-output.log" || grep -Fq -- "$TOKEN" "$ARGV"; then
  fail "token-absent: credential leaked into argv/stdout/stderr"
else
  ok "token-absent: not in any docker argv, stdout or stderr"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
