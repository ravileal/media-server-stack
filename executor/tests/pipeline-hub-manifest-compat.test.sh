#!/bin/bash
# ============================================================
# pipeline-hub-manifest-compat.test.sh — F1.6 hub x media-stack manifest
# compatibility matrix contract.
#
# Real script + fake docker that only answers container operations/exec
# (HTTP table consumed inside the fake hub container) + fake curl sentinel
# (fails if called, proving no executor loopback probe) + fixture manifests.
# Proves:
#   - fixed 3x2 matrix: {prod, latest, candidate} x {develop, prod}
#   - every hub image is pinned by digest; each cell boots the digest against
#     the rendered manifest and probes /health + /ready + /status via docker
#     exec inside the hub container (no -p / executor curl)
#   - input artifact (smoke) is echoed with the compat matrix attached
#   - latest x develop red blocks promotion (passed:false,
#     promotion_blocked:true, blocking_cell:latestxdevelop, exit 1)
#   - candidate x prod red is reported without falsely blaming latest x develop
#   - missing prod ref/manifest fails closed (64/1)
#   - pipeline-promote-image refuses a failed compat matrix and requires
#     compat evidence when PIPELINE_REQUIRE_COMPAT=1
#   - HUB_COMPAT_SKIP_DOCKER=1 uses each manifest's own SHA and never masks
#     a skipped cell as passed (fail closed)
#   - missing probe tool inside the hub container fails closed per cell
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
export FAKE_PROBE_HELPER="$HERE/fake_container_probe.py"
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
    if [ -e "$state/fail-cp" ]; then exit 1; fi
    src="$2"; dst="$3"
    case "$src" in
      *:*)
        ctr="${src%%:*}"; tmp="${src#*:}"
        safe="$(printf '%s' "$tmp" | tr '/' '_')"
        srcfile="$state/cfiles/${ctr}__${safe}"
        [ -f "$srcfile" ] || { echo "fake docker: missing container file $src" >&2; exit 1; }
        cp "$srcfile" "$dst"
        ;;
      *)
        exit 0
        ;;
    esac
    exit 0
    ;;
  start)
    [ -e "$state/fail-run" ] && exit 1
    exit 0
    ;;
  rm)
    exit 0
    ;;
  exec)
    ctr="$2"; shift 2
    if [ -f "$state/force-tools" ]; then
      tools="$(cat "$state/force-tools")"
    else
      tools="curl"
    fi
    table="$state/http.json"
    if [ -f "$state/fail-cells" ]; then
      label="$(printf '%s' "$ctr" | sed -E 's/^pipeline-compat-([a-z]+)-([a-z]+)-.*/\1-\2/')"
      if grep -Fq -- "$label" "$state/fail-cells"; then
        table="$state/http-fail.json"
      fi
    fi
    FAKE_CONTAINER_TOOLS="$tools" FAKE_HTTP_TABLE="$table" \
      exec python3 "$FAKE_PROBE_HELPER" "$state" "$ctr" "$@"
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
{ printf 'argv'; printf ' %s' "$@"; printf '\n'; } >>"$state/curl-called.log"
exit 97
EOF
chmod +x "$STATE/bin/docker" "$STATE/bin/curl"
jq -n '{
  "/health": {status:"200", body:{ok:true, version:"1.2.3"}},
  "/ready": {status:"200", body:{ready:true, version:"1.2.3"}},
  "/status": {status:"200", body:{pipelines:{running:0}, activity_runs:{running:0}}}
}' >"$STATE/http.json"
jq -n '{
  "/health": {status:"200", body:{ok:false}},
  "/ready": {status:"200", body:{ready:false}},
  "/status": {status:"200", body:{pipelines:{running:0}}}
}' >"$STATE/http-fail.json"
: >"$STATE/curl-called.log"

OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_compat() { # VAR=value...
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"
  rm -f "$STATE/current-container" "$STATE/fail-cells" "$STATE/fail-pull" "$STATE/fail-run" "$STATE/fail-cp" "$STATE/force-tools"
  rm -rf "$STATE/cfiles"
  for a in "$@"; do
    case "$a" in no-tools) : >"$STATE/force-tools" ;; esac
  done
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
    for a in "$@"; do
      case "$a" in no-tools) continue ;; esac
      export "$a"
    done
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
   [ "$(grep -c '^argv cp ' "$STATE/docker-argv.log")" -ge 6 ]; then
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
if grep -Fq -- " -p 127.0.0.1:" "$STATE/docker-argv.log"; then
  fail "matrix-green: published host loopback port (-p)"
else
  ok "matrix-green: no -p 127.0.0.1 publish"
fi
if grep -Fq -- "argv exec pipeline-compat-" "$STATE/docker-argv.log" && \
   grep -Fq -- "curl --version" "$STATE/docker-argv.log"; then
  ok "matrix-green: probes run via docker exec curl inside the hub container"
else
  fail "matrix-green: container exec probe missing: $(cat "$STATE/docker-argv.log")"
fi
if [ ! -s "$STATE/curl-called.log" ]; then
  ok "matrix-green: executor curl never called for probes"
else
  fail "matrix-green: executor curl called: $(head -3 "$STATE/curl-called.log")"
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

# ---------- 3b. missing probe tool inside hub container fails closed ----------
run_compat EVENT_HUB_ARTIFACT="$SMOKE_ART" no-tools
expect_rc "no-probe-tool" 1
expect_json "no-probe-tool: every cell red named, no masking" \
  '.compat.passed==false and (.compat.matrix | length)==6
   and ([.compat.matrix[] | select(.passed==false and (.detail | contains("no HTTP probe tool")))] | length)==6
   and (.compat.failures | length)==6'

# ---------- 3c. HUB_COMPAT_SKIP_DOCKER=1 fixture mode is fail-closed + own SHA ----------
DEVELOP_SHA=$(sha256sum "$STATE/manifests/develop/events.json" | awk '{print $1}')
PROD_SHA=$(sha256sum "$STATE/manifests/prod/events.json" | awk '{print $1}')
run_compat EVENT_HUB_ARTIFACT="$SMOKE_ART" HUB_COMPAT_SKIP_DOCKER=1
expect_rc "skip-docker-fixture" 1
expect_json "skip-docker-fixture: never masked green; prod cells carry prod SHA" \
  '.compat.passed==false and (.compat.matrix | length)==6
   and ([.compat.matrix[] | select(.passed==false)] | length)==6
   and ([.compat.matrix[] | select(.manifest=="develop" and .manifest_sha256==$d)] | length)==3
   and ([.compat.matrix[] | select(.manifest=="prod" and .manifest_sha256==$p)] | length)==3
   and ([.compat.matrix[] | select(.manifest=="prod" and .manifest_sha256==$d)] | length)==0
   and ([.compat.matrix[] | select(.detail | contains("HUB_COMPAT_SKIP_DOCKER=1"))] | length)==6
   and (.compat.failures | length)==6' \
  --arg d "$DEVELOP_SHA" --arg p "$PROD_SHA"
if [ ! -s "$STATE/docker-argv.log" ]; then
  ok "skip-docker-fixture: no docker create/pull/exec in fixture mode"
else
  fail "skip-docker-fixture: docker invoked: $(head -3 "$STATE/docker-argv.log")"
fi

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

# no executor loopback curl across all scenarios
if [ ! -s "$STATE/curl-called.log" ]; then
  ok "no-loopback: executor curl never called in any compat scenario"
else
  fail "no-loopback: executor curl called: $(head -3 "$STATE/curl-called.log")"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
