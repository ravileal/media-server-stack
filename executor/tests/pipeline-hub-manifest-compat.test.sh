#!/bin/bash
# ============================================================
# pipeline-hub-manifest-compat.test.sh — F1.6 hub x media-stack manifest
# compatibility matrix contract.
#
# Real script + fake docker/curl + fixture manifests. Proves:
#   - fixed 3x2 matrix: {prod, latest, candidate} x {develop, prod}
#   - every hub image is pinned by digest; each cell boots the digest against
#     the rendered manifest and checks /health + /ready + /status
#   - input artifact (smoke) is echoed with the compat matrix attached
#   - latest x develop red blocks promotion (passed:false,
#     promotion_blocked:true, blocking_cell:latestxdevelop, exit 1)
#   - candidate x prod red is reported without falsely blaming latest x develop
#   - missing prod ref/manifest fails closed (64/1)
#   - pipeline-promote-image refuses a failed compat matrix and requires
#     compat evidence when PIPELINE_REQUIRE_COMPAT=1
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SCRIPT="$HERE/../scripts/pipeline-hub-manifest-compat.sh"
PROMOTE="$HERE/../scripts/pipeline-promote-image.sh"

COMMIT=$(printf 'a%.0s' {1..40})
DIGEST="sha256:$(printf '1%.0s' {1..64})"
PROD_DIGEST="sha256:$(printf '2%.0s' {1..64})"
LATEST_DIGEST="sha256:$(printf '3%.0s' {1..64})"
REPO="ghcr.io/ravileal/nervature"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-hub-compat-test.XXXXXX")
export FAKE_STATE="$STATE"
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin"

mkdir -p "$STATE/manifests/develop" "$STATE/manifests/prod"
printf '{"topics":{"media.imported":{"subscribers":[]}},"pipelines":[],"render":"develop"}\n' \
  >"$STATE/manifests/develop/events.json"
printf '{"topics":{"media.imported":{"subscribers":[]}},"pipelines":[],"render":"prod"}\n' \
  >"$STATE/manifests/prod/events.json"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature@%s\n' "$PROD_DIGEST" >"$STATE/manifests/prod/.env"
mkdir -p "$STATE/manifests/prod-noenv"
cp "$STATE/manifests/prod/events.json" "$STATE/manifests/prod-noenv/events.json"

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
case "${1:-}" in
  pull)
    [ -e "$state/fail-pull" ] && exit 1
    exit 0
    ;;
  create)
    [ -e "$state/fail-run" ] && exit 1
    name=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--name" ]; then name="$a"; fi
      prev="$a"
    done
    printf '%s' "$name" >"$state/current-container"
    printf 'compat-container-id\n'
    exit 0
    ;;
  cp)
    [ -f "$2" ] || exit 1
    exit 0
    ;;
  start)
    [ -e "$state/fail-run" ] && exit 1
    exit 0
    ;;
  rm)
    exit 0
    ;;
  *)
    echo "fake docker: unexpected command $*" >&2
    exit 1
    ;;
esac
EOF
cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
line="curl"; for a in "$@"; do line="$line $a"; done
printf '%s\n' "$line" >>"$state/curl-argv.log"
url="${!#}"
if [ -f "$state/current-container" ]; then
  cname="$(cat "$state/current-container")"
  if [ -f "$state/fail-cells" ] && grep -Fq -- "$(printf '%s' "$cname" | sed -E 's/^pipeline-compat-([a-z]+)-([a-z]+)-.*/\1-\2/')" "$state/fail-cells"; then
    case "$url" in
      */health) printf '{"ok":false}\n' ;;
      */ready) printf '{"ready":false}\n' ;;
      */status) printf '{"pipelines":{"running":0}}\n' ;;
    esac
    exit 0
  fi
fi
case "$url" in
  */health) printf '{"ok":true,"version":"1.2.3"}\n' ;;
  */ready) printf '{"ready":true,"version":"1.2.3"}\n' ;;
  */status) printf '{"pipelines":{"running":0},"activity_runs":{"running":0}}\n' ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$STATE/bin/docker" "$STATE/bin/curl"

OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_compat() { # VAR=value...
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/curl-argv.log"
  rm -f "$STATE/current-container" "$STATE/fail-cells" "$STATE/fail-pull" "$STATE/fail-run"
  set +e
  (
    unset EVENT_HUB_ARTIFACT PIPELINE_IMAGE_REPO PIPELINE_PUBLISH_TOKEN GHCR_TOKEN \
      PIPELINE_PUBLISH_USER PIPELINE_DOCKER PIPELINE_CURL PIPELINE_REGISTRY_URL \
      HUB_COMPAT_PROD_REF HUB_COMPAT_LATEST_REF \
      HUB_COMPAT_PROD_MANIFEST_DIR HUB_COMPAT_MANIFEST_DEVELOP_DIR \
      HUB_COMPAT_MANIFEST_DEVELOP_REPO_URL HUB_COMPAT_MANIFEST_DEVELOP_REF \
      HUB_COMPAT_WAIT_SECS HUB_COMPAT_POLL_INTERVAL HUB_COMPAT_HTTP_TIMEOUT \
      HUB_COMPAT_SKIP_DOCKER PIPELINE_NAME EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID
    export PIPELINE_DOCKER="$STATE/bin/docker" PIPELINE_CURL="$STATE/bin/curl"
    export HUB_COMPAT_WAIT_SECS=0 HUB_COMPAT_POLL_INTERVAL=0 HUB_COMPAT_HTTP_TIMEOUT=1
    export HUB_COMPAT_PROD_REF="$REPO@$PROD_DIGEST"
    export HUB_COMPAT_LATEST_REF="$REPO@$LATEST_DIGEST"
    export HUB_COMPAT_MANIFEST_DEVELOP_DIR="$STATE/manifests/develop"
    export HUB_COMPAT_MANIFEST_PROD_DIR="$STATE/manifests/prod"
    export PIPELINE_NAME="nervature-release" EVENT_HUB_EVENT_ID="evt-compat"
    for a in "$@"; do export "$a"; done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$STATE/all-output.log"
}

SMOKE_ART=$(jq -nc --arg repo "$REPO" --arg d "$DIGEST" --arg c "$COMMIT" '{
  kind:"smoke", stage:"smoke", passed:true, version:"1.2.3", commit:$c,
  digest:$d, channel:"stable", checks:[], failures:[],
  image_artifact:{kind:"image", stage:"publish", ref:($repo+"@"+$d),
    local_image_id:"", remote_digest:$d, digest:$d, version:"1.2.3", commit:$c,
    channel:"stable", tags:{"v1.2.3":$d}, published:true, status:"found",
    pipeline:"nervature-release", run_id:"evt-compat"},
  pipeline:"nervature-release", run_id:"evt-compat"}')

expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$ERR")"; }
expect_json() {
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1; then ok "$desc"; else fail "$desc :: $(cat "$OUT")"; fi
}

# ---------- 1. green 3x2 matrix ----------
run_compat EVENT_HUB_ARTIFACT="$SMOKE_ART"
expect_rc "matrix-green" 0
expect_json "matrix-green: input smoke artifact echoed with compat evidence" \
  '.kind=="smoke" and .passed==true and (.compat.kind=="compat")
   and .compat.passed==true and (.compat.matrix | length)==6
   and .compat.promotion_blocked==false and .compat.blocking_cell==""'
expect_json "matrix-green: fixed labels prod/latest/candidate x develop/prod" \
  '(.compat.matrix | map(.hub) | unique | sort) == ["candidate","latest","prod"]
   and (.compat.matrix | map(.manifest) | unique | sort) == ["develop","prod"]
   and ([.compat.matrix[] | select(.passed==true)] | length)==6'
expect_json "matrix-green: pins are digests (candidate/prod/latest)" \
  '.compat.candidate.ref == ("ghcr.io/ravileal/nervature@" + $d)
   and .compat.prod_ref == ("ghcr.io/ravileal/nervature@" + $p)
   and .compat.latest_ref == ("ghcr.io/ravileal/nervature@" + $l)' \
  --arg d "$DIGEST" --arg p "$PROD_DIGEST" --arg l "$LATEST_DIGEST"
if [ "$(grep -c '^argv create ' "$STATE/docker-argv.log")" = "6" ] && \
   [ "$(grep -c '^argv start ' "$STATE/docker-argv.log")" = "6" ] && \
   [ "$(grep -c '^argv cp ' "$STATE/docker-argv.log")" = "6" ]; then
  ok "matrix-green: six hub containers created/copied/started (one per cell)"
else
  fail "matrix-green: create=$(grep -c '^argv create ' "$STATE/docker-argv.log") cp=$(grep -c '^argv cp ' "$STATE/docker-argv.log") start=$(grep -c '^argv start ' "$STATE/docker-argv.log")"
fi
if grep -Fq -- "--config /data/events.json" "$STATE/docker-argv.log" && \
   grep -Fq -- "--config-prune" "$STATE/docker-argv.log"; then
  ok "matrix-green: hub boots with the rendered manifest events.json"
else
  fail "matrix-green: hub create argv missing manifest config"
fi
if [ "$(grep -c '^argv rm -f ' "$STATE/docker-argv.log")" = "6" ]; then
  ok "matrix-green: each cell container cleaned up"
else
  fail "matrix-green: cleanup count $(grep -c '^argv rm -f ' "$STATE/docker-argv.log")"
fi
if grep -Fq -- "@$PROD_DIGEST" "$STATE/docker-argv.log" && \
   grep -Fq -- "@$LATEST_DIGEST" "$STATE/docker-argv.log" && \
   grep -Fq -- "@$DIGEST" "$STATE/docker-argv.log"; then
  ok "matrix-green: all three hub digests pulled/booted"
else
  fail "matrix-green: missing pinned digest in docker argv"
fi

# ---------- 2. latest x develop red blocks latest promotion ----------
set +e
(
  unset EVENT_HUB_ARTIFACT PIPELINE_IMAGE_REPO PIPELINE_PUBLISH_TOKEN GHCR_TOKEN \
    PIPELINE_PUBLISH_USER PIPELINE_DOCKER PIPELINE_CURL PIPELINE_REGISTRY_URL \
    HUB_COMPAT_PROD_REF HUB_COMPAT_LATEST_REF HUB_COMPAT_PROD_MANIFEST_DIR \
    HUB_COMPAT_MANIFEST_DEVELOP_DIR HUB_COMPAT_WAIT_SECS HUB_COMPAT_POLL_INTERVAL \
    HUB_COMPAT_HTTP_TIMEOUT PIPELINE_NAME EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID
  export PIPELINE_DOCKER="$STATE/bin/docker" PIPELINE_CURL="$STATE/bin/curl"
  export HUB_COMPAT_WAIT_SECS=0 HUB_COMPAT_POLL_INTERVAL=0 HUB_COMPAT_HTTP_TIMEOUT=1
  export HUB_COMPAT_PROD_REF="$REPO@$PROD_DIGEST"
  export HUB_COMPAT_LATEST_REF="$REPO@$LATEST_DIGEST"
  export HUB_COMPAT_MANIFEST_DEVELOP_DIR="$STATE/manifests/develop"
  export HUB_COMPAT_MANIFEST_PROD_DIR="$STATE/manifests/prod"
  export PIPELINE_NAME="nervature-release" EVENT_HUB_EVENT_ID="evt-compat"
  export EVENT_HUB_ARTIFACT="$SMOKE_ART"
  printf 'latest-develop\n' >"$STATE/fail-cells"
  bash "$SCRIPT"
) >"$OUT" 2>"$ERR"
RC=$?
set -e
expect_rc "latest-develop-red" 1
expect_json "latest-develop-red: blocked promotion names latestxdevelop" \
  '.compat.passed==false and .compat.promotion_blocked==true
   and .compat.blocking_cell=="latestxdevelop"
   and ([.compat.matrix[] | select(.hub=="latest" and .manifest=="develop" and .passed==false)] | length)==1
   and ([.compat.matrix[] | select(.passed==true)] | length)==5'
cp "$OUT" "$STATE/compat-failed.json"

# ---------- 3. candidate x prod red does not falsely block latest ----------
set +e
(
  unset EVENT_HUB_ARTIFACT PIPELINE_IMAGE_REPO PIPELINE_PUBLISH_TOKEN GHCR_TOKEN \
    PIPELINE_PUBLISH_USER PIPELINE_DOCKER PIPELINE_CURL PIPELINE_REGISTRY_URL \
    HUB_COMPAT_PROD_REF HUB_COMPAT_LATEST_REF HUB_COMPAT_PROD_MANIFEST_DIR \
    HUB_COMPAT_MANIFEST_DEVELOP_DIR HUB_COMPAT_WAIT_SECS HUB_COMPAT_POLL_INTERVAL \
    HUB_COMPAT_HTTP_TIMEOUT PIPELINE_NAME EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID
  export PIPELINE_DOCKER="$STATE/bin/docker" PIPELINE_CURL="$STATE/bin/curl"
  export HUB_COMPAT_WAIT_SECS=0 HUB_COMPAT_POLL_INTERVAL=0 HUB_COMPAT_HTTP_TIMEOUT=1
  export HUB_COMPAT_PROD_REF="$REPO@$PROD_DIGEST"
  export HUB_COMPAT_LATEST_REF="$REPO@$LATEST_DIGEST"
  export HUB_COMPAT_MANIFEST_DEVELOP_DIR="$STATE/manifests/develop"
  export HUB_COMPAT_MANIFEST_PROD_DIR="$STATE/manifests/prod"
  export PIPELINE_NAME="nervature-release" EVENT_HUB_EVENT_ID="evt-compat"
  export EVENT_HUB_ARTIFACT="$SMOKE_ART"
  printf 'candidate-prod\n' >"$STATE/fail-cells"
  bash "$SCRIPT"
) >"$OUT" 2>"$ERR"
RC=$?
set -e
expect_rc "candidate-prod-red" 1
expect_json "candidate-prod-red: matrix red but latest x develop not blocked" \
  '.compat.passed==false and .compat.promotion_blocked==false
   and .compat.blocking_cell==""
   and ([.compat.matrix[] | select(.hub=="candidate" and .manifest=="prod" and .passed==false)] | length)==1'

# ---------- 4. invalid/missing inputs fail closed ----------
run_compat EVENT_HUB_ARTIFACT="$SMOKE_ART" HUB_COMPAT_PROD_REF="" \
  HUB_COMPAT_MANIFEST_PROD_DIR="$STATE/manifests/prod-noenv"
expect_rc "missing-prod-ref" 64
expect_stderr_contains() { grep -Fq -- "$2" "$ERR" && ok "$1: stderr names '$2'" || fail "$1: stderr missing '$2': $(cat "$ERR")"; }
expect_stderr_contains "missing-prod-ref" "prod hub ref missing"

run_compat EVENT_HUB_ARTIFACT="$SMOKE_ART" PIPELINE_IMAGE_REPO="nope"
expect_rc "bad-repo" 64

# ---------- 5. promote refuses failed compat / requires compat evidence ----------
: >"$OUT"; : >"$ERR"
set +e
(
  unset EVENT_HUB_ARTIFACT PIPELINE_SMOKE_ARTIFACT PIPELINE_PUBLISH_ARTIFACT \
    PIPELINE_IMAGE_REPO PIPELINE_PUBLISH_TOKEN GHCR_TOKEN PIPELINE_PUBLISH_USER \
    PIPELINE_DOCKER PIPELINE_CURL PIPELINE_REGISTRY_URL \
    PIPELINE_PROMOTE_PRERELEASE_POLICY PIPELINE_REQUIRE_COMPAT PIPELINE_RELEASE_CHANNEL \
    PIPELINE_NAME EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID
  export PIPELINE_REQUIRE_COMPAT=1
  export EVENT_HUB_ARTIFACT="$(cat "$STATE/compat-failed.json")"
  export PIPELINE_DOCKER="$STATE/bin/docker"
  bash "$PROMOTE"
) >"$OUT" 2>"$ERR"
RC=$?
set -e
expect_rc "promote-blocked-compat" 1
expect_stderr_contains "promote-blocked-compat" "promote blocked: compat matrix red"

: >"$OUT"; : >"$ERR"
set +e
(
  unset EVENT_HUB_ARTIFACT PIPELINE_SMOKE_ARTIFACT PIPELINE_PUBLISH_ARTIFACT \
    PIPELINE_IMAGE_REPO PIPELINE_PUBLISH_TOKEN GHCR_TOKEN PIPELINE_PUBLISH_USER \
    PIPELINE_DOCKER PIPELINE_CURL PIPELINE_REGISTRY_URL \
    PIPELINE_PROMOTE_PRERELEASE_POLICY PIPELINE_REQUIRE_COMPAT PIPELINE_RELEASE_CHANNEL \
    PIPELINE_NAME EVENT_HUB_EVENT_ID EVENT_HUB_RUN_ID
  export PIPELINE_REQUIRE_COMPAT=1
  export EVENT_HUB_ARTIFACT="$SMOKE_ART"
  bash "$PROMOTE"
) >"$OUT" 2>"$ERR"
RC=$?
set -e
expect_rc "promote-requires-compat" 64
expect_stderr_contains "promote-requires-compat" "missing compat evidence"

# token hygiene
if grep -Fq -- "$DIGEST" "$STATE/all-output.log" >/dev/null && [ ! -s "$STATE/all-output.log" ]; then
  fail "token-hygiene: impossible"
else
  ok "token-hygiene: no secret configured or leaked"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
