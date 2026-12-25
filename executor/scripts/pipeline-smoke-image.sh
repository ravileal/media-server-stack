#!/bin/bash
# ============================================================
# pipeline-smoke-image.sh — hub-executor command (smoke stage)
#
# Pulls a PUBLISHED image artifact in a clean daemon/container context and
# verifies exact tag + digest identity and the artifact health contract:
#   - pull repo@sha256:<remote_digest> and the exact immutable tag;
#   - reject stale/mismatched tags: RepoDigests of the tag must contain
#     repo@<remote_digest>;
#   - run a fresh container from repo@<remote_digest>;
#   - profile checks (auto-detected from the package name, overridable by
#     PIPELINE_SMOKE_PROFILE):
#       nervature : GET /health 200 + JSON version == release; /ready 200;
#                   route 2xx/3xx (PIPELINE_SMOKE_ROUTE, default /)
#       anideck   : GET /health 200 + JSON status/db/hub == ok and
#                   version == release; GET /config 200 + version;
#                   route 2xx/3xx (default /api/v1/series)
#       liveplay  : GET /api/health 200 + JSON ok == true, version == release,
#                   contract >= PIPELINE_SMOKE_MIN_CONTRACT (default 1), plus
#                   REAL functional checks against the pulled image using an
#                   external ffmpeg/ffprobe and a 40 s generated fixture:
#                   thumb JPEG, HLS master/index/first segment/init, throttle
#                   (ffmpeg paused by liveplay with HLS_THROTTLE_AHEAD=2) and
#                   lifecycle (DELETE /api/local/hls stops ffmpeg + idempotent
#                   204, DELETE /api/local/session 204). Fail-closed if the
#                   external binaries or fixture are missing.
#       translator: GET /health 200 + JSON status == ok, busy == false; a fake
#                   AniDeck sidecar shares the netns on 127.0.0.1:8481 and
#                   records authenticated callbacks in
#                   /tmp/anideck-callbacks.jsonl; POST /jobs 202 for the
#                   external ffmpeg MKV fixture (/tmp/smoke-ep.mkv, tracks
#                   Letreiro and Dialogue), wait for the callback with
#                   job_id/lease_token/status ok and valid
#                   X-Translation-Token, ffprobe inside the container for a
#                   PT-BR subtitle track, no /tmp/.translate.tmp.mkv, and
#                   legacy POST /events and /translate must return 404.
#       generic   : GET health 200 (+ version when expect-version=1)
#     Optional PIPELINE_SMOKE_ROUTE and PIPELINE_SMOKE_EXTRA_CMD hook (gets
#     BASE_URL/REF/REPO/TAG/DIGEST/VERSION/COMMIT in env) cover additional
#     artifact-specific checks.
#   - a red check is named on stderr, emits a structured smoke object with
#     passed:false and exits 1; promote/prune refuse it.
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT        (required) published image artifact
#   PIPELINE_IMAGE_REPO       (optional) registry/owner/pkg; defaults to the
#                             repo part of artifact.ref
#   PIPELINE_SMOKE_TAG        (optional) exact immutable tag (default first
#                             artifact tag)
#   PIPELINE_SMOKE_PROFILE    (optional) nervature|anideck|liveplay|generic
#   PIPELINE_SMOKE_CONTAINER_PORT (optional, profile defaults 8095/8481/8080)
#   PIPELINE_SMOKE_BASE_URL   (optional) base URL probed INSIDE the target
#                             container namespace (default
#                             http://127.0.0.1:<container port>); the probe
#                             runs via docker exec in the container, never from
#                             the executor's loopback
#   PIPELINE_SMOKE_RUN_ARGS   (optional) extra whitespace-separated argv for
#                             docker run (e.g. -e HUB_URL=...)
#   PIPELINE_SMOKE_HUB_SIDECAR (default 1 for anideck when RUN_ARGS has no
#                             HUB_URL): start a fake hub sidecar from the same
#                             pulled image (node HTTP /health 200) sharing the
#                             container network namespace, so /health can prove
#                             db=ok+hub=ok without a real hub or a local daemon.
#   PIPELINE_SMOKE_HUB_WAIT_SECS (default 15) sidecar /health readiness window
#                             (used by the anideck hub sidecar and the
#                             translator AniDeck callback sidecar)
#   PIPELINE_SMOKE_WAIT_SECS  (default 30) readiness window
#   PIPELINE_SMOKE_POLL_INTERVAL (default 1)
#   PIPELINE_SMOKE_HTTP_TIMEOUT (default 5)
#   PIPELINE_SMOKE_HEALTH_PATH, PIPELINE_SMOKE_READY_PATH,
#   PIPELINE_SMOKE_CONFIG_PATH, PIPELINE_SMOKE_ROUTE,
#   PIPELINE_SMOKE_MIN_CONTRACT, PIPELINE_SMOKE_EXPECT_VERSION,
#   PIPELINE_SMOKE_EXTRA_CMD (optional overrides/hooks)
#   PIPELINE_SMOKE_FFMPEG / PIPELINE_SMOKE_FFPROBE (default FFMPEG_BIN/
#                             FFPROBE_BIN or ffmpeg/ffprobe) external binaries
#                             used to build the liveplay fixture and copied
#                             into the smoke container
#   PIPELINE_SMOKE_FIXTURE_SECONDS (default 40), PIPELINE_SMOKE_FIXTURE_SIZE
#                             (default 320x240), PIPELINE_SMOKE_FIXTURE_RATE
#                             (default 15)
#   PIPELINE_SMOKE_HLS_WAIT_SECS (default 60),
#   PIPELINE_SMOKE_HLS_POLL_INTERVAL (default 0.5),
#   PIPELINE_SMOKE_HLS_MIN_SEGMENTS (default 2),
#   PIPELINE_SMOKE_HLS_PRESET (default slow),
#   PIPELINE_SMOKE_THROTTLE_WAIT_SECS (default 15),
#   PIPELINE_SMOKE_STOP_WAIT_SECS (default 10)
#   PIPELINE_PUBLISH_TOKEN / GHCR_TOKEN (optional for private pulls; login
#                             always via --password-stdin, never argv/log)
#   PIPELINE_PUBLISH_USER, PIPELINE_DOCKER (default docker),
#   PIPELINE_NAME, EVENT_HUB_EVENT_ID/RUN_ID. HTTP probes run inside the target
#   container via docker exec (curl/python3/node/wget detection in
#   lib/container-probe.sh) and bodies come out with docker cp; the executor's
#   own 127.0.0.1/PIPELINE_CURL is never used for probes.
#
# Output (stdout, exactly one object):
#   {"kind":"smoke","stage":"smoke","passed":true|false,
#    "version":...,"commit":...,"digest":...,"image":"<repo>@<digest>",
#    "repo":...,"tag":...,"channel":...,"profile":...,
#    "checks":[{"name":...,"passed":bool,"detail":...}],
#    "failures":[...],"image_artifact":<published image artifact>,
#    "pipeline":...,"run_id":...}
#
# Exit codes: 0 passed; 64 invalid env/artifact; 1 smoke red.
# ============================================================
set -euo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/lib/image-publish.sh" ]; then
  echo "smoke-image: missing helper $SCRIPT_DIR/lib/image-publish.sh" >&2
  exit 1
fi
if [ ! -f "$SCRIPT_DIR/lib/container-probe.sh" ]; then
  echo "smoke-image: missing helper $SCRIPT_DIR/lib/container-probe.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/image-publish.sh"
. "$SCRIPT_DIR/lib/container-probe.sh"

log() { printf 'smoke-image: %s\n' "$*" >&2; }

ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-release}"
DOCKER="${PIPELINE_DOCKER:-docker}"
TOKEN="${PIPELINE_PUBLISH_TOKEN:-${GHCR_TOKEN:-}}"

if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (published image artifact required)"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid EVENT_HUB_ARTIFACT (not JSON)"
  exit 1
fi
kind=$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')
if [ "$kind" != "image" ]; then
  log "unsupported artifact kind '${kind:-<empty>}' (want published image)"
  exit 1
fi
published=$(printf '%s' "$ARTIFACT" | jq -r '.published // false')
LOCAL_ARTIFACT=0
if [ "$published" = "true" ]; then
  LOCAL_ARTIFACT=0
elif [ "$published" = "false" ]; then
  if [ "${PIPELINE_SMOKE_LOCAL_ARTIFACT:-0}" != "1" ]; then
    log "smoke requires a published image artifact (published:true with remote_digest); unpublished local artifacts require PIPELINE_SMOKE_LOCAL_ARTIFACT=1"
    exit 64
  fi
  LOCAL_ARTIFACT=1
else
  log "invalid artifact .published (must be boolean)"
  exit 64
fi
ARTIFACT_REF=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
VERSION=$(printf '%s' "$ARTIFACT" | jq -r '.version // empty')
COMMIT=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
ARTIFACT_CHANNEL=$(printf '%s' "$ARTIFACT" | jq -r '.channel // empty')
if [ "$LOCAL_ARTIFACT" = "1" ]; then
  LOCAL_IMAGE_ID=$(printf '%s' "$ARTIFACT" | jq -r '.local_image_id // empty')
  if ! ip_is_sha256 "$LOCAL_IMAGE_ID"; then
    log "local artifact missing/invalid local_image_id"
    exit 64
  fi
  if [ -z "$ARTIFACT_REF" ] || [[ "$ARTIFACT_REF" == *[[:space:][:cntrl:]]* ]]; then
    log "local artifact missing/malformed ref"
    exit 64
  fi
  case "$ARTIFACT_REF" in
    *@*)
      log "local artifact ref must be repo:tag (got '$ARTIFACT_REF')"
      exit 64
      ;;
    *:*)
      REF_REPO="${ARTIFACT_REF%:*}"
      TAG="${ARTIFACT_REF##*:}"
      ;;
    *)
      log "local artifact ref must be repo:tag (got '$ARTIFACT_REF')"
      exit 64
      ;;
  esac
  if [ -n "${PIPELINE_IMAGE_REPO:-}" ] && [ "$PIPELINE_IMAGE_REPO" != "$REF_REPO" ]; then
    log "PIPELINE_IMAGE_REPO ($PIPELINE_IMAGE_REPO) does not match artifact ref repo ($REF_REPO)"
    exit 64
  fi
  REPO="$REF_REPO"
  DIGEST="$LOCAL_IMAGE_ID"
  if [ -n "$VERSION" ] && [[ "$VERSION" == *[[:space:]]* ]]; then
    log "invalid artifact version"
    exit 64
  fi
  if [ -z "$COMMIT" ] || [[ "$COMMIT" == *[[:space:]]* ]]; then
    log "invalid or missing artifact commit"
    exit 64
  fi
  case "$ARTIFACT_CHANNEL" in
    ""|stable|prerelease) ;;
    *)
      log "invalid artifact channel '${ARTIFACT_CHANNEL}' (want empty, stable or prerelease)"
      exit 64
      ;;
  esac
else
  DIGEST=$(printf '%s' "$ARTIFACT" | jq -r '.remote_digest // empty')
  if ! ip_is_sha256 "$DIGEST"; then
    log "invalid or missing artifact remote_digest"
    exit 64
  fi
  if [ -z "$VERSION" ] || [[ "$VERSION" == *[[:space:]]* ]]; then
    log "invalid or missing artifact version"
    exit 64
  fi
  if [ -z "$COMMIT" ] || [[ "$COMMIT" == *[[:space:]]* ]]; then
    log "invalid or missing artifact commit"
    exit 64
  fi
  case "$ARTIFACT_CHANNEL" in
    stable|prerelease) ;;
    *)
      log "invalid artifact channel '${ARTIFACT_CHANNEL}' (want stable or prerelease)"
      exit 64
      ;;
  esac
  REF_REPO="${ARTIFACT_REF%%@*}"
  if [ -n "${PIPELINE_IMAGE_REPO:-}" ]; then
    REPO="$PIPELINE_IMAGE_REPO"
    if [ -n "$REF_REPO" ] && [ "$REF_REPO" != "$PIPELINE_IMAGE_REPO" ]; then
      log "PIPELINE_IMAGE_REPO ($PIPELINE_IMAGE_REPO) does not match artifact ref repo ($REF_REPO)"
      exit 64
    fi
  else
    REPO="$REF_REPO"
  fi
  if ! ip_parse_repo "$REPO"; then
    log "invalid image repo '$REPO' (want registry/owner/package)"
    exit 64
  fi
  if ! printf '%s' "$ARTIFACT" | jq -e --arg digest "$DIGEST" '
        if (.tags | type) == "object" then ([.tags[]] | all(. == $digest))
        elif (.tags | type) == "array" then true
        else false end' >/dev/null 2>&1; then
    log "invalid artifact tags (tags must list immutable tags mapping to remote_digest)"
    exit 64
  fi
  mapfile -t ARTIFACT_TAGS < <(printf '%s' "$ARTIFACT" | jq -r '
    if (.tags | type) == "object" then (.tags | keys[])
    elif (.tags | type) == "array" then (.tags[])
    else empty end')
  TAG="${PIPELINE_SMOKE_TAG:-${ARTIFACT_TAGS[0]:-}}"
  if [ -z "$TAG" ]; then
    log "no exact tag to smoke (artifact has no tags and PIPELINE_SMOKE_TAG is empty)"
    exit 64
  fi
fi
if [ "$LOCAL_ARTIFACT" = "1" ] && [ -n "${PIPELINE_SMOKE_TAG:-}" ] && [ "$PIPELINE_SMOKE_TAG" != "$TAG" ]; then
  log "PIPELINE_SMOKE_TAG ($PIPELINE_SMOKE_TAG) does not match local artifact ref tag ($TAG)"
  exit 64
fi
case "$TAG" in
  latest|local|:local)
    log "refusing mutable tag '$TAG' for smoke (exact immutable tag required)"
    exit 64
    ;;
esac
if ! [[ "$TAG" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
  log "invalid smoke tag '$TAG'"
  exit 64
fi

PROFILE="${PIPELINE_SMOKE_PROFILE:-}"
if [ -z "$PROFILE" ]; then
  case "$IP_PACKAGE" in
    nervature) PROFILE="nervature" ;;
    anideck-api|anideck) PROFILE="anideck" ;;
    liveplay) PROFILE="liveplay" ;;
    translator) PROFILE="translator" ;;
    *) PROFILE="" ;;
  esac
fi
if [ -z "$PROFILE" ]; then
  case "${REPO:-}" in
    *translator*) PROFILE="translator" ;;
    *) PROFILE="generic" ;;
  esac
fi
case "$PROFILE" in
  nervature|anideck|liveplay|translator|generic) ;;
  *)
    log "invalid PIPELINE_SMOKE_PROFILE '$PROFILE' (want nervature|anideck|liveplay|translator|generic)"
    exit 64
    ;;
esac
case "$PROFILE" in
  nervature)
    HEALTH_PATH="${PIPELINE_SMOKE_HEALTH_PATH:-/health}"
    CONTAINER_PORT="${PIPELINE_SMOKE_CONTAINER_PORT:-8095}"
    ;;
  anideck)
    HEALTH_PATH="${PIPELINE_SMOKE_HEALTH_PATH:-/health}"
    CONTAINER_PORT="${PIPELINE_SMOKE_CONTAINER_PORT:-8481}"
    ;;
  liveplay)
    HEALTH_PATH="${PIPELINE_SMOKE_HEALTH_PATH:-/api/health}"
    CONTAINER_PORT="${PIPELINE_SMOKE_CONTAINER_PORT:-8080}"
    ;;
  translator)
    HEALTH_PATH="${PIPELINE_SMOKE_HEALTH_PATH:-/health}"
    CONTAINER_PORT="${PIPELINE_SMOKE_CONTAINER_PORT:-8080}"
    ;;
  generic)
    HEALTH_PATH="${PIPELINE_SMOKE_HEALTH_PATH:-/health}"
    CONTAINER_PORT="${PIPELINE_SMOKE_CONTAINER_PORT:-8080}"
    ;;
esac
if ! [[ "$CONTAINER_PORT" =~ ^[0-9]+$ ]] || [ "$CONTAINER_PORT" = "0" ]; then
  log "invalid PIPELINE_SMOKE_CONTAINER_PORT '$CONTAINER_PORT'"
  exit 64
fi
WAIT_SECS="${PIPELINE_SMOKE_WAIT_SECS:-30}"
POLL_INTERVAL="${PIPELINE_SMOKE_POLL_INTERVAL:-1}"
HTTP_TIMEOUT="${PIPELINE_SMOKE_HTTP_TIMEOUT:-5}"
if ! [[ "$WAIT_SECS" =~ ^[0-9]+$ ]]; then
  log "invalid PIPELINE_SMOKE_WAIT_SECS '$WAIT_SECS'"
  exit 64
fi
if ! [[ "$POLL_INTERVAL" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  log "invalid PIPELINE_SMOKE_POLL_INTERVAL '$POLL_INTERVAL'"
  exit 64
fi
HLS_WAIT_SECS="${PIPELINE_SMOKE_HLS_WAIT_SECS:-60}"
HLS_POLL_INTERVAL="${PIPELINE_SMOKE_HLS_POLL_INTERVAL:-0.5}"
HLS_MIN_SEGMENTS="${PIPELINE_SMOKE_HLS_MIN_SEGMENTS:-2}"
THROTTLE_WAIT_SECS="${PIPELINE_SMOKE_THROTTLE_WAIT_SECS:-15}"
STOP_WAIT_SECS="${PIPELINE_SMOKE_STOP_WAIT_SECS:-10}"
for _numeric in "PIPELINE_SMOKE_HLS_WAIT_SECS=$HLS_WAIT_SECS" \
    "PIPELINE_SMOKE_THROTTLE_WAIT_SECS=$THROTTLE_WAIT_SECS" \
    "PIPELINE_SMOKE_STOP_WAIT_SECS=$STOP_WAIT_SECS"; do
  _name="${_numeric%%=*}"
  _value="${_numeric#*=}"
  if ! [[ "$_value" =~ ^[0-9]+$ ]]; then
    log "invalid $_name '$_value'"
    exit 64
  fi
done
if ! [[ "$HLS_POLL_INTERVAL" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  log "invalid PIPELINE_SMOKE_HLS_POLL_INTERVAL '$HLS_POLL_INTERVAL'"
  exit 64
fi
if ! [[ "$HLS_MIN_SEGMENTS" =~ ^[0-9]+$ ]] || [ "$HLS_MIN_SEGMENTS" -lt 1 ]; then
  log "invalid PIPELINE_SMOKE_HLS_MIN_SEGMENTS '$HLS_MIN_SEGMENTS'"
  exit 64
fi
TRANSLATOR_WAIT_SECS="${PIPELINE_SMOKE_TRANSLATOR_WAIT_SECS:-180}"
if ! [[ "$TRANSLATOR_WAIT_SECS" =~ ^[0-9]+$ ]]; then
  log "invalid PIPELINE_SMOKE_TRANSLATOR_WAIT_SECS '$TRANSLATOR_WAIT_SECS'"
  exit 64
fi

if [ "$LOCAL_ARTIFACT" = "1" ]; then
  REF="$ARTIFACT_REF"
else
  REF="${REPO}@${DIGEST}"
fi
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-smoke.XXXXXX")
CHECKS_FILE="$TMP_DIR/checks.jsonl"
: >"$CHECKS_FILE"
CONTAINER_NAME=""
HUB_SIDECAR_NAME=""
ANIDECK_SIDECAR_NAME=""
cleanup() {
  local rc=$?
  trap - EXIT
  if [ -n "$ANIDECK_SIDECAR_NAME" ]; then
    "$DOCKER" rm -f "$ANIDECK_SIDECAR_NAME" >/dev/null 2>&1 || true
  fi
  if [ -n "$HUB_SIDECAR_NAME" ]; then
    "$DOCKER" rm -f "$HUB_SIDECAR_NAME" >/dev/null 2>&1 || true
  fi
  if [ -n "$CONTAINER_NAME" ]; then
    "$DOCKER" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
  exit "$rc"
}
trap cleanup EXIT

record_check() { # name passed(false|true) detail
  jq -nc --arg name "$1" --argjson passed "$2" --arg detail "$3" \
    '{name:$name, passed:$passed, detail:$detail}' >>"$CHECKS_FILE"
}
emit_smoke() { # passed_token (true|false)
  local passed="$1"
  local checks="[]"
  local failures="[]"
  if [ -s "$CHECKS_FILE" ]; then
    checks=$(jq -s '.' "$CHECKS_FILE")
    failures=$(printf '%s' "$checks" | jq -c '[.[] | select(.passed != true) | .name]')
  fi
  jq -nc \
    --arg kind smoke \
    --argjson passed "$passed" \
    --arg version "$VERSION" \
    --arg commit "$COMMIT" \
    --arg digest "$DIGEST" \
    --arg channel "$ARTIFACT_CHANNEL" \
    --arg repo "$REPO" \
    --arg tag "$TAG" \
    --arg image "$REF" \
    --arg profile "$PROFILE" \
    --argjson checks "$checks" \
    --argjson failures "$failures" \
    --argjson image_artifact "$ARTIFACT" \
    --arg pipeline "$PIPELINE" \
    --arg run_id "${RUN_ID:-release}" \
    '{kind:$kind, stage:"smoke", passed:$passed, version:$version,
      commit:$commit, digest:$digest, image:$image, repo:$repo, tag:$tag,
      channel:$channel, profile:$profile, checks:$checks, failures:$failures,
      image_artifact:$image_artifact, pipeline:$pipeline, run_id:$run_id}'
}
smoke_fail() { # name detail
  log "FAIL $1: $2"
  record_check "$1" false "$2"
  emit_smoke false
  exit 1
}

if [ "$LOCAL_ARTIFACT" = "1" ]; then
  local_id=$("$DOCKER" image inspect --format '{{.Id}}' "$REF" 2>/dev/null || true)
  local_id=$(printf '%s' "$local_id" | tr -d '[:space:]')
  if [ -z "$local_id" ]; then
    smoke_fail "local_image" "local image $REF not present in daemon"
  fi
  if [ "$local_id" != "$LOCAL_IMAGE_ID" ]; then
    smoke_fail "local_image" "local image $REF id $local_id != artifact local_image_id $LOCAL_IMAGE_ID"
  fi
  record_check "local_image" true "local image $REF id matches local_image_id $LOCAL_IMAGE_ID"
else
  USER_NAME="${PIPELINE_PUBLISH_USER:-$IP_OWNER}"
  if [ -n "$TOKEN" ]; then
    if ! ip_docker_login "$DOCKER" "$IP_REGISTRY" "$USER_NAME" "$TOKEN" smoke-image; then
      smoke_fail "registry_login" "docker login to $IP_REGISTRY failed"
    fi
    record_check "registry_login" true "logged in to $IP_REGISTRY via stdin"
  fi

  if ! "$DOCKER" pull "$REF" >/dev/null 2>&1; then
    smoke_fail "pull_digest" "docker pull $REF failed"
  fi
  if ! "$DOCKER" image inspect "$REF" >/dev/null 2>&1; then
    smoke_fail "pull_digest" "pulled digest image $REF not present in daemon"
  fi
  record_check "pull_digest" true "pulled $REF"

  if ! "$DOCKER" pull "${REPO}:${TAG}" >/dev/null 2>&1; then
    smoke_fail "pull_tag" "docker pull ${REPO}:${TAG} failed"
  fi
  record_check "pull_tag" true "pulled ${REPO}:${TAG}"

  REPO_DIGESTS=$("$DOCKER" image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "${REPO}:${TAG}" 2>/dev/null || true)
  if ! printf '%s\n' "$REPO_DIGESTS" | tr -d '\r' | grep -Fxq "${REPO}@${DIGEST}"; then
    smoke_fail "tag_digest" "tag ${REPO}:${TAG} does not resolve to ${DIGEST} (stale tag or digest mismatch)"
  fi
  record_check "tag_digest" true "${REPO}:${TAG} resolves to ${DIGEST}"
fi

# BASE is the URL INSIDE the target container namespace (probed via docker
# exec in lib/container-probe.sh; no host port publish is needed).
if [ -n "${PIPELINE_SMOKE_BASE_URL:-}" ]; then
  BASE="${PIPELINE_SMOKE_BASE_URL%/}"
else
  BASE="http://127.0.0.1:${CONTAINER_PORT}"
fi

LIVE_FIXTURE_HOST=""
LIVE_FIXTURE_CONTAINER="/tmp/smoke-fixture.mkv"
LIVE_REF=""
TRANSLATOR_FIXTURE_HOST=""
TRANSLATOR_FIXTURE_CONTAINER="/tmp/smoke-ep.mkv"
FFMPEG_RESOLVED=""
FFPROBE_RESOLVED=""
resolve_tool() {
  local candidate="$1"
  if [[ "$candidate" == */* ]]; then
    if [ -x "$candidate" ]; then printf '%s' "$candidate"; fi
  else
    command -v "$candidate" 2>/dev/null || true
  fi
}
if [ "$PROFILE" = "liveplay" ] || [ "$PROFILE" = "translator" ]; then
  if [ "$PROFILE" = "translator" ]; then
    FIXTURE_SECONDS="${PIPELINE_SMOKE_FIXTURE_SECONDS:-4}"
  else
    FIXTURE_SECONDS="${PIPELINE_SMOKE_FIXTURE_SECONDS:-40}"
  fi
  FIXTURE_SIZE="${PIPELINE_SMOKE_FIXTURE_SIZE:-320x240}"
  FIXTURE_RATE="${PIPELINE_SMOKE_FIXTURE_RATE:-15}"
  if ! [[ "$FIXTURE_SECONDS" =~ ^[0-9]+$ ]] || [ "$FIXTURE_SECONDS" -lt 1 ] || [ "$FIXTURE_SECONDS" -gt 120 ]; then
    log "invalid PIPELINE_SMOKE_FIXTURE_SECONDS '$FIXTURE_SECONDS' (want 1..120)"
    exit 64
  fi
  if ! [[ "$FIXTURE_SIZE" =~ ^[0-9]+x[0-9]+$ ]]; then
    log "invalid PIPELINE_SMOKE_FIXTURE_SIZE '$FIXTURE_SIZE' (want WxH)"
    exit 64
  fi
  if ! [[ "$FIXTURE_RATE" =~ ^[0-9]+$ ]] || [ "$FIXTURE_RATE" -lt 1 ] || [ "$FIXTURE_RATE" -gt 60 ]; then
    log "invalid PIPELINE_SMOKE_FIXTURE_RATE '$FIXTURE_RATE' (want 1..60)"
    exit 64
  fi
  # Explicit PIPELINE_SMOKE_FFMPEG is authoritative (a missing explicit path
  # stays fail-closed). FFMPEG_BIN comes from the stack .env and may point to a
  # host-only path (e.g. /opt/ffmpeg/ffmpeg): if it is not executable in this
  # executor, fall back to the ffmpeg installed in the executor PATH.
  FFMPEG_RESOLVED=""
  if [ -n "${PIPELINE_SMOKE_FFMPEG:-}" ]; then
    FFMPEG_RESOLVED=$(resolve_tool "$PIPELINE_SMOKE_FFMPEG" || true)
  else
    if [ -n "${FFMPEG_BIN:-}" ]; then
      FFMPEG_RESOLVED=$(resolve_tool "$FFMPEG_BIN" || true)
    fi
    [ -n "$FFMPEG_RESOLVED" ] || FFMPEG_RESOLVED=$(resolve_tool ffmpeg || true)
  fi
  if [ -z "$FFMPEG_RESOLVED" ]; then
    smoke_fail "${PROFILE}_fixture" "external ffmpeg not found or not executable (${PIPELINE_SMOKE_FFMPEG:-${FFMPEG_BIN:-ffmpeg}})"
  fi
  if [ "$PROFILE" = "liveplay" ]; then
    FFPROBE_RESOLVED=""
    if [ -n "${PIPELINE_SMOKE_FFPROBE:-}" ]; then
      FFPROBE_RESOLVED=$(resolve_tool "$PIPELINE_SMOKE_FFPROBE" || true)
    else
      if [ -n "${FFPROBE_BIN:-}" ]; then
        FFPROBE_RESOLVED=$(resolve_tool "$FFPROBE_BIN" || true)
      fi
      if [ -z "$FFPROBE_RESOLVED" ]; then
        case "$FFMPEG_RESOLVED" in
          */ffmpeg)
            if [ -x "${FFMPEG_RESOLVED%/*}/ffprobe" ]; then
              FFPROBE_RESOLVED="${FFMPEG_RESOLVED%/*}/ffprobe"
            fi
            ;;
        esac
      fi
      [ -n "$FFPROBE_RESOLVED" ] || FFPROBE_RESOLVED=$(resolve_tool ffprobe || true)
    fi
    if [ -z "$FFPROBE_RESOLVED" ]; then
      smoke_fail "liveplay_fixture" "external ffprobe not found or not executable (${PIPELINE_SMOKE_FFPROBE:-${FFPROBE_BIN:-ffprobe}})"
    fi
    LIVE_FIXTURE_HOST="$TMP_DIR/smoke-fixture.mkv"
    fixture_cmd=("$FFMPEG_RESOLVED" -hide_banner -loglevel error -y \
      -f lavfi -i "testsrc=size=${FIXTURE_SIZE}:rate=${FIXTURE_RATE}:duration=${FIXTURE_SECONDS}" \
      -f lavfi -i "sine=frequency=440:duration=${FIXTURE_SECONDS}" \
      -map 0:v:0 -map 1:a:0 \
      -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac \
      "$LIVE_FIXTURE_HOST")
    if ! "${fixture_cmd[@]}" >/dev/null 2>&1 || [ ! -s "$LIVE_FIXTURE_HOST" ]; then
      smoke_fail "liveplay_fixture" "external ffmpeg failed to generate the smoke fixture ($FFMPEG_RESOLVED)"
    fi
    chmod 644 "$LIVE_FIXTURE_HOST" 2>/dev/null || true
    LIVE_REF=$(printf '%s' "$LIVE_FIXTURE_CONTAINER" | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '=')
    if [ -z "$LIVE_REF" ]; then
      smoke_fail "liveplay_fixture" "could not encode fixture ref"
    fi
  else
    TRANSLATOR_FIXTURE_HOST="$TMP_DIR/smoke-ep.mkv"
    cat >"$TMP_DIR/signs.srt" <<'EOF'
1
00:00:00,000 --> 00:00:00,500
Episode One

2
00:00:00,500 --> 00:00:01,000
Next Episode
EOF
    cat >"$TMP_DIR/dialogue.srt" <<'EOF'
1
00:00:00,000 --> 00:00:00,500
Where are you going tonight?

2
00:00:00,500 --> 00:00:01,000
I do not know what happened.

3
00:00:01,000 --> 00:00:01,500
We should leave this place now.

4
00:00:01,500 --> 00:00:02,000
She told me the truth yesterday.

5
00:00:02,000 --> 00:00:02,500
They are waiting for us outside.

6
00:00:02,500 --> 00:00:03,000
Please do not forget your promise.
EOF
    fixture_cmd=("$FFMPEG_RESOLVED" -hide_banner -loglevel error -y \
      -f lavfi -i "color=c=black:s=${FIXTURE_SIZE}:r=${FIXTURE_RATE}:d=${FIXTURE_SECONDS}" \
      -f lavfi -i "anullsrc=r=44100:cl=mono" \
      -i "$TMP_DIR/signs.srt" -i "$TMP_DIR/dialogue.srt" \
      -map 0:v:0 -map 1:a:0 -map 2:s:0 -map 3:s:0 \
      -t "$FIXTURE_SECONDS" \
      -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -c:s srt \
      -metadata:s:s:0 language=eng -metadata:s:s:0 title="Letreiro" \
      -metadata:s:s:1 language=eng -metadata:s:s:1 title="Dialogue" \
      "$TRANSLATOR_FIXTURE_HOST")
    if ! "${fixture_cmd[@]}" >/dev/null 2>&1 || [ ! -s "$TRANSLATOR_FIXTURE_HOST" ]; then
      smoke_fail "translator_fixture" "external ffmpeg failed to generate the translator smoke fixture ($FFMPEG_RESOLVED)"
    fi
    chmod 644 "$TRANSLATOR_FIXTURE_HOST" 2>/dev/null || true
  fi
fi

RUN_ARGS=()
if [ -n "${PIPELINE_SMOKE_RUN_ARGS:-}" ]; then
  _run_args_norm=$(printf '%s' "$PIPELINE_SMOKE_RUN_ARGS" | tr '\n\t' '  ')
  read -r -a RUN_ARGS <<<"$_run_args_norm" || true
fi
CONTAINER_NAME="pipeline-smoke-$$-${RANDOM:-0}"
run_cmd=("$DOCKER" run -d --rm --name "$CONTAINER_NAME")
if [ "$PROFILE" = "liveplay" ]; then
  # HLS_THROTTLE_AHEAD=2 accompanies HLS_MIN_SEGMENTS=2: the throttle must not
  # pause ffmpeg before the smoke has the required segments (a pause at 1
  # segment would stall index.m3u8 until timeout).
  run_cmd+=(-e LIBRARY_ROOT=/tmp -e HLS_DIR=/tmp/hls
    -e FFMPEG_BIN=/tmp/smoke-ffmpeg -e FFPROBE_BIN=/tmp/smoke-ffprobe
    -e HLS_THROTTLE_AHEAD=2 -e HLS_THROTTLE_RESUME=0
    -e HLS_VIDEO_TRANSCODE=force
    -e "HLS_TRANSCODE_PRESET=${PIPELINE_SMOKE_HLS_PRESET:-slow}"
    -e SUB_TRANSLATE=off -e TRANSLATOR_MODE=local)
elif [ "$PROFILE" = "anideck" ]; then
  # A clean AniDeck container needs a hub for /health to report hub=ok. If the
  # caller did not supply HUB_URL in RUN_ARGS, point it at the loopback fake
  # hub sidecar started below (same network namespace, port 8095).
  if ! printf ' %s ' "${PIPELINE_SMOKE_RUN_ARGS:-}" | grep -q 'HUB_URL'; then
    run_cmd+=(-e HUB_URL=http://127.0.0.1:8095)
  fi
elif [ "$PROFILE" = "translator" ]; then
  # The translator is a stateless executor: it posts the outcome back to the
  # AniDeck callback URL with the per-job token. Point both at the loopback
  # fake AniDeck sidecar started below unless RUN_ARGS overrides them.
  if ! printf ' %s ' "${PIPELINE_SMOKE_RUN_ARGS:-}" | grep -q 'ANIDECK_CALLBACK_URL'; then
    run_cmd+=(-e ANIDECK_CALLBACK_URL=http://127.0.0.1:8481/api/v1/events/translation-job)
  fi
  if ! printf ' %s ' "${PIPELINE_SMOKE_RUN_ARGS:-}" | grep -q 'TRANSLATION_JOB_TOKEN'; then
    run_cmd+=(-e TRANSLATION_JOB_TOKEN=smoke-token)
  fi
  if ! printf ' %s ' "${PIPELINE_SMOKE_RUN_ARGS:-}" | grep -q 'TRANSLATOR_SCRATCH_DIR'; then
    run_cmd+=(-e TRANSLATOR_SCRATCH_DIR=/work)
  fi
fi
if [ "${#RUN_ARGS[@]}" -gt 0 ]; then
  run_cmd+=("${RUN_ARGS[@]}")
fi
run_cmd+=("$REF")
if ! run_out=$("${run_cmd[@]}" 2>&1); then
  smoke_fail "container_start" "docker run failed for $REF: $run_out"
fi
record_check "container_start" true "started clean container $CONTAINER_NAME from $REF"
if [ "$PROFILE" = "anideck" ] && [ "${PIPELINE_SMOKE_HUB_SIDECAR:-1}" != "0" ] \
   && ! printf ' %s ' "${PIPELINE_SMOKE_RUN_ARGS:-}" | grep -q 'HUB_URL'; then
  HUB_SIDECAR_NAME="pipeline-smoke-hub-$$-${RANDOM:-0}"
  HUB_SIDECAR_CODE='const http=require("node:http");http.createServer((q,r)=>{r.writeHead(200,{"content-type":"application/json"});r.end("{\"ok\":true,\"status\":\"ok\"}");}).listen(8095,"127.0.0.1",()=>console.error("hub-sidecar ready"));'
  if ! sidecar_out=$("$DOCKER" run -d --rm --name "$HUB_SIDECAR_NAME" \
       --network "container:$CONTAINER_NAME" --entrypoint node "$REF" -e "$HUB_SIDECAR_CODE" 2>&1); then
    smoke_fail "hub_sidecar" "failed to start fake hub sidecar from $REF: $sidecar_out"
  fi
  HUB_WAIT_SECS="${PIPELINE_SMOKE_HUB_WAIT_SECS:-15}"
  if ! [[ "$HUB_WAIT_SECS" =~ ^[0-9]+$ ]]; then
    log "invalid PIPELINE_SMOKE_HUB_WAIT_SECS '$HUB_WAIT_SECS'"
    exit 64
  fi
  hub_deadline_at=$(( $(date +%s) + HUB_WAIT_SECS ))
  hub_ready=0
  while :; do
    if "$DOCKER" exec "$HUB_SIDECAR_NAME" node -e \
        'fetch("http://127.0.0.1:8095/health").then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))' \
        >/dev/null 2>&1; then
      hub_ready=1
      break
    fi
    if [ "$(date +%s)" -ge "$hub_deadline_at" ]; then
      break
    fi
    sleep 0.2
  done
  if [ "$hub_ready" != "1" ]; then
    smoke_fail "hub_sidecar" "fake hub sidecar $HUB_SIDECAR_NAME did not answer /health within ${HUB_WAIT_SECS}s"
  fi
  record_check "hub_sidecar" true "fake hub sidecar answered /health 200 on 127.0.0.1:8095"
fi
if [ "$PROFILE" = "translator" ]; then
  ANIDECK_SIDECAR_NAME="pipeline-smoke-anideck-$$-${RANDOM:-0}"
  ANIDECK_SIDECAR_CODE='import http.server, json
TOKEN = "smoke-token"
LOG = "/tmp/anideck-callbacks.jsonl"
class H(http.server.BaseHTTPRequestHandler):
    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        if self.path == "/health":
            self._send(200, {"status": "ok"})
        else:
            self._send(404, {})
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            body = json.loads(raw or b"{}")
        except Exception:
            body = {}
        token_ok = self.headers.get("X-Translation-Token", "") == TOKEN
        rec = {"method": "POST", "path": self.path, "token_valid": token_ok, "body": body}
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec) + "\n")
        if not token_ok:
            self._send(401, {"ok": False})
        else:
            self._send(200, {"ok": True})
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", 8481), H).serve_forever()'
  if ! sidecar_out=$("$DOCKER" run -d --rm --name "$ANIDECK_SIDECAR_NAME" \
       --network "container:$CONTAINER_NAME" --entrypoint python3 "$REF" -c "$ANIDECK_SIDECAR_CODE" 2>&1); then
    smoke_fail "anideck_sidecar" "failed to start fake AniDeck sidecar from $REF: $sidecar_out"
  fi
  ANIDECK_WAIT_SECS="${PIPELINE_SMOKE_HUB_WAIT_SECS:-15}"
  if ! [[ "$ANIDECK_WAIT_SECS" =~ ^[0-9]+$ ]]; then
    log "invalid PIPELINE_SMOKE_HUB_WAIT_SECS '$ANIDECK_WAIT_SECS'"
    exit 64
  fi
  anideck_deadline_at=$(( $(date +%s) + ANIDECK_WAIT_SECS ))
  anideck_ready=0
  while :; do
    if "$DOCKER" exec "$ANIDECK_SIDECAR_NAME" python3 -c \
        'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8481/health", timeout=1)' \
        >/dev/null 2>&1; then
      anideck_ready=1
      break
    fi
    if [ "$(date +%s)" -ge "$anideck_deadline_at" ]; then
      break
    fi
    sleep 0.2
  done
  if [ "$anideck_ready" != "1" ]; then
    smoke_fail "anideck_sidecar" "fake AniDeck sidecar $ANIDECK_SIDECAR_NAME did not answer /health within ${ANIDECK_WAIT_SECS}s"
  fi
  record_check "anideck_sidecar" true "fake AniDeck sidecar answered /health 200 on 127.0.0.1:8481"
fi
if [ "$PROFILE" = "liveplay" ]; then
  if ! "$DOCKER" cp "$LIVE_FIXTURE_HOST" "$CONTAINER_NAME:${LIVE_FIXTURE_CONTAINER}" >/dev/null 2>&1; then
    smoke_fail "liveplay_fixture" "docker cp fixture into container failed"
  fi
  if ! "$DOCKER" cp "$FFMPEG_RESOLVED" "$CONTAINER_NAME:/tmp/smoke-ffmpeg" >/dev/null 2>&1 ||
     ! "$DOCKER" cp "$FFPROBE_RESOLVED" "$CONTAINER_NAME:/tmp/smoke-ffprobe" >/dev/null 2>&1; then
    smoke_fail "liveplay_tools" "docker cp external ffmpeg/ffprobe into container failed"
  fi
  record_check "liveplay_fixture" true "generated fixture with $FFMPEG_RESOLVED and copied external tools into container"
fi
if [ "$PROFILE" = "translator" ]; then
  if ! "$DOCKER" cp "$TRANSLATOR_FIXTURE_HOST" "$CONTAINER_NAME:${TRANSLATOR_FIXTURE_CONTAINER}" >/dev/null 2>&1; then
    smoke_fail "translator_fixture" "docker cp fixture into container failed"
  fi
  # docker cp as root leaves the fixture root-owned; the translator runs as
  # uid/gid 1000 and its atomic `mv -f` over a root-owned file in sticky /tmp
  # fails with EPERM. Hand the fixture to the translator user before starting.
  if ! "$DOCKER" exec -u 0 "$CONTAINER_NAME" chown 1000:1000 "$TRANSLATOR_FIXTURE_CONTAINER" >/dev/null 2>&1; then
    smoke_fail "translator_fixture" "could not chown ${TRANSLATOR_FIXTURE_CONTAINER} to 1000:1000 inside container"
  fi
  record_check "translator_fixture" true "generated fixture with $FFMPEG_RESOLVED and copied to ${TRANSLATOR_FIXTURE_CONTAINER} as 1000:1000"
fi

PROBE_PREFERRED=""
case "$PROFILE" in
  nervature) PROBE_PREFERRED="curl" ;;
  anideck) PROBE_PREFERRED="node" ;;
  liveplay) PROBE_PREFERRED="python3" ;;
  translator) PROBE_PREFERRED="python3" ;;
  generic) PROBE_PREFERRED="" ;;
esac
if ! container_probe_detect "$DOCKER" "$CONTAINER_NAME" "$PROBE_PREFERRED"; then
  smoke_fail "probe_tool" "no HTTP probe tool (curl/wget/python3/node) executable inside container $CONTAINER_NAME"
fi
PROBE_TOOL="$CONTAINER_PROBE_TOOL"
record_check "probe_tool" true "HTTP probes run inside $CONTAINER_NAME via docker exec ($PROBE_TOOL)"

deadline_at=$(( $(date +%s) + WAIT_SECS ))
while :; do
  _wait_code=$(container_probe_request "$DOCKER" "$CONTAINER_NAME" "$PROBE_TOOL" GET \
    "${BASE}${HEALTH_PATH}" "$TMP_DIR/wait.body" "$HTTP_TIMEOUT" 2>/dev/null || true)
  if [ "$_wait_code" = "200" ]; then
    break
  fi
  if [ "$(date +%s)" -ge "$deadline_at" ]; then
    smoke_fail "health" "no HTTP 200 at ${BASE}${HEALTH_PATH} probed inside container within ${WAIT_SECS}s (last status ${_wait_code:-none})"
  fi
  sleep "$POLL_INTERVAL"
done

PROBE_BODY=""
PROBE_STATUS=""
probe() { # name path
  local name="$1"
  local path="$2"
  PROBE_BODY="$TMP_DIR/${name}.body"
  local status
  if ! status=$(container_probe_request "$DOCKER" "$CONTAINER_NAME" "$PROBE_TOOL" GET \
      "${BASE}${path}" "$PROBE_BODY" "$HTTP_TIMEOUT" 2>/dev/null); then
    smoke_fail "$name" "GET $path failed inside container"
  fi
  PROBE_STATUS="$status"
}
require_200() { # name path
  probe "$1" "$2"
  if [ "$PROBE_STATUS" != "200" ]; then
    smoke_fail "$1" "GET $2 returned HTTP ${PROBE_STATUS:-?} (want 200)"
  fi
}
require_2xx3xx() { # name path
  probe "$1" "$2"
  case "$PROBE_STATUS" in
    2??|3??) ;;
    *) smoke_fail "$1" "GET $2 returned HTTP ${PROBE_STATUS:-?} (want 2xx/3xx)" ;;
  esac
}
check_json() { # name file filter detail [jq args...]
  local name="$1"
  local file="$2"
  local filter="$3"
  local detail="$4"
  shift 4
  if ! jq -e "$@" "$filter" "$file" >/dev/null 2>&1; then
    local actual
    actual=$(jq -c . "$file" 2>/dev/null || head -c 240 "$file" 2>/dev/null || true)
    smoke_fail "$name" "$detail (body: $actual)"
  fi
}
http_status() { # method path [outfile] [body]
  local method="$1"
  local path="$2"
  local out="${3:-$TMP_DIR/http-status.body}"
  local body="${4:-}"
  if [ "$out" = "/dev/null" ]; then
    out="$TMP_DIR/http-status.body"
  fi
  local status
  if ! status=$(container_probe_request "$DOCKER" "$CONTAINER_NAME" "$PROBE_TOOL" "$method" \
      "${BASE}${path}" "$out" "$HTTP_TIMEOUT" "$body" 2>/dev/null); then
    return 1
  fi
  printf '%s' "$status"
}
liveplay_process_counts() { # prints "alive stopped" for ffmpeg/ffprobe in the container
  "$DOCKER" exec "$CONTAINER_NAME" python -c '
import os
me = os.getpid()
alive = 0
stopped = 0
for entry in os.listdir("/proc"):
    if not entry.isdigit() or int(entry) == me:
        continue
    try:
        exe = os.path.basename(os.readlink("/proc/" + entry + "/exe"))
    except OSError:
        continue
    if "ffmpeg" not in exe:
        continue
    alive += 1
    try:
        with open("/proc/" + entry + "/status") as fh:
            status = fh.read()
    except OSError:
        continue
    if "State:\tT" in status:
        stopped += 1
print("%d %d" % (alive, stopped))
' 2>/dev/null || true
}

case "$PROFILE" in
  nervature)
    require_200 health /health
    check_json health "$PROBE_BODY" '.version == $version' \
      "GET /health version mismatch (want $VERSION)" --arg version "$VERSION"
    record_check health true "GET /health 200 version=$VERSION"
    READY_PATH="${PIPELINE_SMOKE_READY_PATH:-/ready}"
    require_200 ready "$READY_PATH"
    record_check ready true "GET $READY_PATH 200"
    ROUTE_PATH="${PIPELINE_SMOKE_ROUTE:-/}"
    require_2xx3xx route "$ROUTE_PATH"
    record_check route true "GET $ROUTE_PATH status $PROBE_STATUS"
    ;;
  anideck)
    require_200 health /health
    check_json health "$PROBE_BODY" \
      '.status == "ok" and .db == "ok" and .hub == "ok" and .version == $version' \
      "GET /health dependencies/version not ok (want status/db/hub=ok version=$VERSION)" \
      --arg version "$VERSION"
    record_check health true "GET /health 200 status/db/hub=ok version=$VERSION"
    CONFIG_PATH="${PIPELINE_SMOKE_CONFIG_PATH:-/config}"
    require_200 config "$CONFIG_PATH"
    check_json config "$PROBE_BODY" '.version == $version' \
      "GET $CONFIG_PATH version mismatch (want $VERSION)" --arg version "$VERSION"
    record_check config true "GET $CONFIG_PATH 200 version=$VERSION"
    ROUTE_PATH="${PIPELINE_SMOKE_ROUTE:-/api/v1/series}"
    require_2xx3xx route "$ROUTE_PATH"
    record_check route true "GET $ROUTE_PATH status $PROBE_STATUS"
    ;;
  liveplay)
    require_200 health /api/health
    MIN_CONTRACT="${PIPELINE_SMOKE_MIN_CONTRACT:-1}"
    check_json health "$PROBE_BODY" \
      '.ok == true and .version == $version and (((.contract | tonumber? // -1)) >= ($min | tonumber? // 1))' \
      "GET /api/health ok/version/contract mismatch (want version=$VERSION contract>=$MIN_CONTRACT)" \
      --arg version "$VERSION" --arg min "$MIN_CONTRACT"
    record_check health true "GET /api/health 200 ok version=$VERSION contract>=$MIN_CONTRACT"

    THUMB_PATH="/thumb/local/${LIVE_REF}?t=1&w=160"
    require_200 thumb "$THUMB_PATH"
    THUMB_SIZE=$(wc -c <"$PROBE_BODY" | tr -d ' ')
    THUMB_MAGIC=$(od -An -tx1 -N3 "$PROBE_BODY" | tr -d ' \n')
    if [ "$THUMB_MAGIC" != "ffd8ff" ] || [ "$THUMB_SIZE" -lt 1000 ]; then
      smoke_fail "thumb" "GET $THUMB_PATH did not return a real JPEG (magic=$THUMB_MAGIC size=$THUMB_SIZE)"
    fi
    record_check thumb true "GET $THUMB_PATH JPEG $THUMB_SIZE bytes"

    require_200 hls "/hls/local/${LIVE_REF}/master.m3u8"
    if ! grep -Fq "#EXTM3U" "$PROBE_BODY" || ! grep -Fq "index.m3u8" "$PROBE_BODY"; then
      smoke_fail "hls" "master.m3u8 missing #EXTM3U/index.m3u8"
    fi
    INDEX_FILE="$TMP_DIR/index.m3u8"
    index_deadline_at=$(( $(date +%s) + HLS_WAIT_SECS ))
    while :; do
      index_status=$(container_probe_request "$DOCKER" "$CONTAINER_NAME" "$PROBE_TOOL" GET \
        "${BASE}/hls/local/${LIVE_REF}/index.m3u8" "$INDEX_FILE" "$HTTP_TIMEOUT" 2>/dev/null || true)
      if [ "$index_status" = "200" ] && grep -qE '^#EXTINF:' "$INDEX_FILE"; then
        index_segments=$(grep -v '^#' "$INDEX_FILE" | grep -cve '^[[:space:]]*$' || true)
        if [ "${index_segments:-0}" -ge "$HLS_MIN_SEGMENTS" ]; then
          break
        fi
      fi
      if [ "$(date +%s)" -ge "$index_deadline_at" ]; then
        smoke_fail "hls" "index.m3u8 not ready with >=$HLS_MIN_SEGMENTS segments (HTTP ${index_status:-error})"
      fi
      sleep "$HLS_POLL_INTERVAL"
    done
    SEGMENT=$(grep -v '^#' "$INDEX_FILE" | grep -ve '^[[:space:]]*$' | head -n1 | tr -d '\r[:space:]')
    if ! [[ "$SEGMENT" =~ ^[A-Za-z0-9._-]+$ ]]; then
      smoke_fail "hls" "invalid HLS segment name '$SEGMENT'"
    fi
    SEG_PATH="/hls/local/${LIVE_REF}/${SEGMENT}"
    require_200 hls "$SEG_PATH"
    SEG_SIZE=$(wc -c <"$PROBE_BODY" | tr -d ' ')
    if [ "$SEG_SIZE" -lt 1000 ]; then
      smoke_fail "hls" "HLS segment $SEGMENT too small ($SEG_SIZE bytes)"
    fi
    INIT_PATH="/hls/local/${LIVE_REF}/init.mp4"
    require_200 hls "$INIT_PATH"
    INIT_SIZE=$(wc -c <"$PROBE_BODY" | tr -d ' ')
    if [ "$INIT_SIZE" -le 0 ]; then
      smoke_fail "hls" "HLS init.mp4 is empty"
    fi
    record_check hls true "HLS master/index/${SEGMENT} ${SEG_SIZE}b + init.mp4 ${INIT_SIZE}b"

    throttle_deadline_at=$(( $(date +%s) + THROTTLE_WAIT_SECS ))
    while :; do
      counts=$(liveplay_process_counts)
      alive=$(printf '%s' "$counts" | awk '{print $1}')
      stopped=$(printf '%s' "$counts" | awk '{print $2}')
      if [[ "$alive" =~ ^[0-9]+$ ]] && [[ "$stopped" =~ ^[0-9]+$ ]] &&
         [ "$alive" -ge 1 ] && [ "$stopped" -ge 1 ]; then
        break
      fi
      if [ "$(date +%s)" -ge "$throttle_deadline_at" ]; then
        smoke_fail "throttle" "ffmpeg was not paused by HLS throttle (counts: ${counts:-unavailable})"
      fi
      sleep "$HLS_POLL_INTERVAL"
    done
    record_check throttle true "HLS throttle paused ffmpeg (alive=$alive stopped=$stopped)"

    if ! del_status=$(http_status DELETE "/api/local/hls?ref=${LIVE_REF}"); then
      smoke_fail "lifecycle" "DELETE /api/local/hls failed"
    fi
    if [ "$del_status" != "204" ]; then
      smoke_fail "lifecycle" "DELETE /api/local/hls returned HTTP $del_status (want 204)"
    fi
    stop_deadline_at=$(( $(date +%s) + STOP_WAIT_SECS ))
    while :; do
      counts=$(liveplay_process_counts)
      alive=$(printf '%s' "$counts" | awk '{print $1}')
      if [[ "$alive" =~ ^[0-9]+$ ]] && [ "$alive" -eq 0 ]; then
        break
      fi
      if [ "$(date +%s)" -ge "$stop_deadline_at" ]; then
        smoke_fail "lifecycle" "ffmpeg still alive after DELETE /api/local/hls (counts: ${counts:-unavailable})"
      fi
      sleep "$HLS_POLL_INTERVAL"
    done
    if ! del_status=$(http_status DELETE "/api/local/hls?ref=${LIVE_REF}"); then
      smoke_fail "lifecycle" "repeat DELETE /api/local/hls failed"
    fi
    if [ "$del_status" != "204" ]; then
      smoke_fail "lifecycle" "repeat DELETE /api/local/hls returned HTTP $del_status (want 204 idempotent)"
    fi
    if ! del_status=$(http_status DELETE "/api/local/session?ref=${LIVE_REF}"); then
      smoke_fail "lifecycle" "DELETE /api/local/session failed"
    fi
    if [ "$del_status" != "204" ]; then
      smoke_fail "lifecycle" "DELETE /api/local/session returned HTTP $del_status (want 204)"
    fi
    record_check lifecycle true "DELETE /api/local/hls stopped ffmpeg (idempotent 204) and /api/local/session purged 204"
    if [ -n "${PIPELINE_SMOKE_ROUTE:-}" ]; then
      require_2xx3xx route "$PIPELINE_SMOKE_ROUTE"
      record_check route true "GET $PIPELINE_SMOKE_ROUTE status $PROBE_STATUS"
    fi
    ;;
  translator)
    require_200 health /health
    check_json health "$PROBE_BODY" '.status == "ok" and .busy == false' \
      "GET /health status/busy not ok (want status=ok busy=false)"
    record_check health true "GET /health 200 status=ok busy=false"

    TRANSLATOR_JOB_BODY='{"job_id":"smoke","lease_token":"smoke-lease","path":"/tmp/smoke-ep.mkv","fingerprint":"smoke"}'
    if ! job_status=$(http_status POST "/jobs" "$TMP_DIR/jobs.body" "$TRANSLATOR_JOB_BODY"); then
      smoke_fail "translator_job" "POST /jobs failed inside container"
    fi
    if [ "$job_status" != "202" ]; then
      smoke_fail "translator_job" "POST /jobs returned HTTP ${job_status:-?} (want 202)"
    fi
    record_check translator_job true "POST /jobs accepted 202 for ${TRANSLATOR_FIXTURE_CONTAINER}"

    callback_deadline_at=$(( $(date +%s) + TRANSLATOR_WAIT_SECS ))
    callback_ok=0
    while :; do
      callbacks=$("$DOCKER" exec "$ANIDECK_SIDECAR_NAME" cat /tmp/anideck-callbacks.jsonl 2>/dev/null || true)
      if [ -n "$callbacks" ] && printf '%s\n' "$callbacks" | jq -e -s \
          'any(.[]; .method == "POST"
              and .path == "/api/v1/events/translation-job"
              and .token_valid == true
              and .body.job_id == "smoke"
              and .body.lease_token == "smoke-lease"
              and .body.status == "ok")' >/dev/null 2>&1; then
        callback_ok=1
        break
      fi
      if [ "$(date +%s)" -ge "$callback_deadline_at" ]; then
        break
      fi
      sleep 0.5
    done
    if [ "$callback_ok" != "1" ]; then
      smoke_fail "translator_callback" "no authenticated ok callback for smoke job (${TRANSLATOR_FIXTURE_CONTAINER}) within ${TRANSLATOR_WAIT_SECS}s"
    fi
    record_check translator_callback true "AniDeck sidecar received authenticated ok callback for ${TRANSLATOR_FIXTURE_CONTAINER}"

    if ! container_streams=$("$DOCKER" exec "$CONTAINER_NAME" ffprobe -v error -print_format json -show_streams "$TRANSLATOR_FIXTURE_CONTAINER" 2>/dev/null); then
      smoke_fail "translator_pt_track" "ffprobe inside container failed for ${TRANSLATOR_FIXTURE_CONTAINER}"
    fi
    if ! printf '%s' "$container_streams" | jq -e '
        [ .streams[]? | select(.codec_type == "subtitle") | (.tags // {}) |
          select((((.language // "") | ascii_downcase) as $l |
                  $l == "por" or $l == "pt" or $l == "pt-br" or $l == "pob" or $l == "pb")
                 or ((.title // "") | test("PT[- ]?BR|Portugu"; "i"))) ] | length >= 1' >/dev/null 2>&1; then
      smoke_fail "translator_pt_track" "no PT-BR subtitle track found in ${TRANSLATOR_FIXTURE_CONTAINER}"
    fi
    record_check translator_pt_track true "container ffprobe shows a PT-BR subtitle track"

    if ! "$DOCKER" exec "$CONTAINER_NAME" python3 -c \
        'import os,sys; sys.exit(1 if os.path.exists("/tmp/.translate.tmp.mkv") else 0)' >/dev/null 2>&1; then
      smoke_fail "translator_tmp_clean" "leftover /tmp/.translate.tmp.mkv inside container"
    fi
    record_check translator_tmp_clean true "no leftover .translate.tmp.mkv inside container"

    if ! events_status=$(http_status POST "/events"); then
      smoke_fail "translator_events_404" "POST /events probe failed inside container"
    fi
    if [ "$events_status" != "404" ]; then
      smoke_fail "translator_events_404" "POST /events returned HTTP ${events_status:-?} (want 404)"
    fi
    record_check translator_events_404 true "POST /events returned 404"

    if ! translate_status=$(http_status POST "/translate"); then
      smoke_fail "translator_translate_404" "POST /translate probe failed inside container"
    fi
    if [ "$translate_status" != "404" ]; then
      smoke_fail "translator_translate_404" "POST /translate returned HTTP ${translate_status:-?} (want 404)"
    fi
    record_check translator_translate_404 true "POST /translate returned 404"
    ;;
  generic)
    require_200 health "$HEALTH_PATH"
    if [ "${PIPELINE_SMOKE_EXPECT_VERSION:-0}" = "1" ]; then
      check_json health "$PROBE_BODY" '.version == $version' \
        "GET $HEALTH_PATH version mismatch (want $VERSION)" --arg version "$VERSION"
    fi
    record_check health true "GET $HEALTH_PATH 200"
    if [ -n "${PIPELINE_SMOKE_ROUTE:-}" ]; then
      require_2xx3xx route "$PIPELINE_SMOKE_ROUTE"
      record_check route true "GET $PIPELINE_SMOKE_ROUTE status $PROBE_STATUS"
    fi
    ;;
esac

if [ -n "${PIPELINE_SMOKE_EXTRA_CMD:-}" ]; then
  if ! env BASE_URL="$BASE" REF="$REF" REPO="$REPO" TAG="$TAG" DIGEST="$DIGEST" \
      VERSION="$VERSION" COMMIT="$COMMIT" bash -c "$PIPELINE_SMOKE_EXTRA_CMD" >/dev/null 2>&1; then
    smoke_fail "extra" "PIPELINE_SMOKE_EXTRA_CMD failed"
  fi
  record_check "extra" true "PIPELINE_SMOKE_EXTRA_CMD passed"
fi

emit_smoke true
exit 0
