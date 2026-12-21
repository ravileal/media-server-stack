#!/bin/bash
# ============================================================
# pipeline-hub-manifest-compat.sh — hub x media-stack manifest compatibility (F1.6)
#
# Runs the fixed compatibility matrix:
#   hubs      {prod, latest, candidate}
#   manifests {develop, prod}
#   => 3 x 2 = 6 cells, each booting the pinned hub image digest against the
#      manifest and proving /health + /ready + /status respond.
#
# Owner: pipeline de release do hub (`nervature-release`, stage `compat`),
# triggered only by an explicit release run or by operator command
# (`nrv pipeline run`/direct command). No activity/cron and no GitHub Actions.
# Promotion of `latest` is blocked when `latest x develop` fails: the compat
# stage runs before `promote` and the smoke artifact is returned with the
# `compat` matrix attached; `pipeline-promote-image` refuses a failed matrix.
#
# Inputs (never hardcoded):
#   EVENT_HUB_ARTIFACT        smoke/promote/image artifact carrying the
#                             published candidate image (published:true +
#                             remote_digest) or a promote artifact with
#                             image_artifact.
#   PIPELINE_IMAGE_REPO       registry/owner/pkg of the candidate (optional;
#                             defaults to the artifact ref repo)
#   HUB_COMPAT_PROD_REF       pinned prod hub ref; if unset, use HUB_IMAGE (running hub),
#                             HUB_COMPAT_PROD_MANIFEST_DIR/.env
#   HUB_COMPAT_LATEST_REF     latest hub ref; default <repo>:latest (resolved
#                             to a digest through the registry)
#   HUB_COMPAT_PROD_MANIFEST_DIR    prod manifest dir (copy/fixture; read only)
#   HUB_COMPAT_MANIFEST_DEVELOP_DIR develop manifest dir (or clone below)
#   HUB_COMPAT_MANIFEST_DEVELOP_REPO_URL (default media-server-stack repo)
#   HUB_COMPAT_MANIFEST_DEVELOP_REF      (default main)
#   PIPELINE_PUBLISH_TOKEN / GHCR_TOKEN, PIPELINE_PUBLISH_USER
#   PIPELINE_DOCKER (default docker), PIPELINE_CURL (default curl; registry
#                             digest resolution only — container probes run via
#                             docker exec inside the hub container, never curl
#                             on the executor loopback)
#   PIPELINE_REGISTRY_URL / PIPELINE_CURL (digest resolution)
#   HUB_COMPAT_WAIT_SECS (default 30), HUB_COMPAT_POLL_INTERVAL (default 1),
#   HUB_COMPAT_HTTP_TIMEOUT (default 5)
#   HUB_COMPAT_SKIP_DOCKER (default 0; 1 = manifest-only fixture mode: validates
#                             manifests but fails closed — no cell is marked
#                             green and no docker call is made)
#   PIPELINE_NAME, EVENT_HUB_EVENT_ID/RUN_ID
#
# Manifest dir: either rendered events.json at its root, or
# scripts/events.json + scripts/events-render.py (rendered to a temp copy with
# `--stack headless --anime --deploy`). Prod manifests are only copied/read;
# /opt/stacks is never written.
#
# Output (stdout, exactly one object): the input artifact augmented with
#   {"compat":{"kind":"compat","stage":"compat","passed":bool,
#    "matrix":[{hub,manifest,hub_ref,manifest_sha256,passed,detail},...],
#    "promotion_blocked":bool,"blocking_cell":"latestxdevelop"|"",
#    "failures":[...],"candidate":{...},"prod_ref":...,"latest_ref":...,
#    "manifests":{develop:{...},prod:{...}}}}
# Exit codes: 0 green matrix; 64 invalid/missing config; 1 matrix red
# (latest x develop red also sets promotion_blocked=true).
# ============================================================
set -euo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { printf 'hub-compat: %s\n' "$*" >&2; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
for helper in lib/image-publish.sh lib/ref-guard.sh lib/release-inputs.sh lib/container-probe.sh pipeline-capture.sh; do
  if [ ! -f "$SCRIPT_DIR/$helper" ]; then
    echo "hub-compat: missing helper $SCRIPT_DIR/$helper" >&2
    exit 1
  fi
done
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/image-publish.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/container-probe.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/ref-guard.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/release-inputs.sh"
release_load_inputs

DOCKER="${PIPELINE_DOCKER:-docker}"
TOKEN="${PIPELINE_PUBLISH_TOKEN:-${GHCR_TOKEN:-}}"
USER_NAME="${PIPELINE_PUBLISH_USER:-}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-release}}"
PIPELINE="${PIPELINE_NAME:-nervature-release}"
TMP_ROOT="${PIPELINE_COMPAT_TMP:-${PIPELINE_SOURCE_TMP:-${TMPDIR:-/tmp}}}"
WAIT_SECS="${HUB_COMPAT_WAIT_SECS:-30}"
POLL_INTERVAL="${HUB_COMPAT_POLL_INTERVAL:-1}"
HTTP_TIMEOUT="${HUB_COMPAT_HTTP_TIMEOUT:-5}"

if ! [[ "$WAIT_SECS" =~ ^[0-9]+$ ]]; then
  log "invalid HUB_COMPAT_WAIT_SECS '$WAIT_SECS'"
  exit 64
fi
if ! [[ "$POLL_INTERVAL" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  log "invalid HUB_COMPAT_POLL_INTERVAL '$POLL_INTERVAL'"
  exit 64
fi
if ! [[ "$HTTP_TIMEOUT" =~ ^[0-9]+$ ]]; then
  log "invalid HUB_COMPAT_HTTP_TIMEOUT '$HTTP_TIMEOUT'"
  exit 64
fi

INPUT_ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
if [ -z "$INPUT_ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (published candidate image artifact required)"
  exit 64
fi
if ! printf '%s' "$INPUT_ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid EVENT_HUB_ARTIFACT (not JSON)"
  exit 1
fi

# Unwrap carried artifacts from smoke/promote stages.
ARTIFACT="$INPUT_ARTIFACT"
in_kind=$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')
case "$in_kind" in
  promote|smoke|compat)
    carried=$(printf '%s' "$ARTIFACT" | jq -c '.image_artifact // empty' 2>/dev/null || true)
    if [ -n "$carried" ] && printf '%s' "$carried" | jq -e '.kind == "image"' >/dev/null 2>&1; then
      ARTIFACT="$carried"
      in_kind="image"
    fi
    ;;
esac
if [ "$in_kind" != "image" ]; then
  log "unsupported artifact kind '${in_kind:-<empty>}' (want image/smoke/promote carrying a published image)"
  exit 64
fi
if [ "$(printf '%s' "$ARTIFACT" | jq -r '.published // false')" != "true" ]; then
  log "compat requires a published candidate image artifact (published:true)"
  exit 64
fi
DIGEST=$(printf '%s' "$ARTIFACT" | jq -r '.remote_digest // empty')
if ! ip_is_sha256 "$DIGEST"; then
  log "invalid or missing candidate remote_digest"
  exit 64
fi
VERSION=$(printf '%s' "$ARTIFACT" | jq -r '.version // empty')
COMMIT=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
CHANNEL=$(printf '%s' "$ARTIFACT" | jq -r '.channel // empty')
ARTIFACT_REF=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
REF_REPO="${ARTIFACT_REF%%@*}"
REPO="${PIPELINE_IMAGE_REPO:-$REF_REPO}"
if [ -n "$REF_REPO" ] && [ -n "${PIPELINE_IMAGE_REPO:-}" ] && [ "$REF_REPO" != "${PIPELINE_IMAGE_REPO}" ]; then
  log "PIPELINE_IMAGE_REPO (${PIPELINE_IMAGE_REPO}) does not match artifact ref repo ($REF_REPO)"
  exit 64
fi
if ! ip_parse_repo "$REPO"; then
  log "invalid candidate image repo '$REPO' (want registry/owner/package)"
  exit 64
fi
USER_NAME="${USER_NAME:-$IP_OWNER}"
CANDIDATE_REF="${REPO}@${DIGEST}"

# Registry login for private hub digests (password via stdin only).
if [ "${HUB_COMPAT_SKIP_DOCKER:-0}" != "1" ] && [ -n "$TOKEN" ]; then
  if ! ip_docker_login "$DOCKER" "$IP_REGISTRY" "${USER_NAME:-$IP_OWNER}" "$TOKEN" hub-compat; then
    log "docker login to $IP_REGISTRY failed"
    exit 1
  fi
fi

WORK=$(mktemp -d "$TMP_ROOT/pipeline-hub-compat.XXXXXX") || {
  log "could not create temp dir under $TMP_ROOT"
  exit 1
}
CLEANUP_DIRS=("$WORK")
cleanup() {
  for d in "${CLEANUP_DIRS[@]:-}"; do
    [ -n "$d" ] && rm -rf "$d"
  done
}
trap cleanup EXIT

resolve_hub_ref() { # resolve_hub_ref <label> <raw-ref> -> repo@sha256:<digest>
  local label="$1" raw="$2"
  if [ -z "$raw" ]; then
    log "$label hub ref is empty"
    return 1
  fi
  case "$raw" in
    *@sha256:*)
      if ! ref_guard_is_release_ref "$raw"; then
        log "$label hub ref '$raw' is not a valid pinned digest ref"
        return 1
      fi
      printf '%s' "$raw"
      return 0
      ;;
  esac
  local repo tag digest
  repo="$(ref_guard_repo_of "$raw")"
  tag="$(ref_guard_tag_of "$raw" 2>/dev/null || true)"
  if [ -z "$repo" ] || [ -z "$tag" ]; then
    log "$label hub ref '$raw' cannot be parsed as repo:tag or repo@digest"
    return 1
  fi
  if ! digest=$(ip_resolve_digest "$SCRIPT_DIR" "$raw" "$USER_NAME" "$TOKEN" hub-compat "$RUN_ID" "$PIPELINE" 2>/dev/null); then
    log "$label hub ref '$raw' digest could not be resolved in the registry"
    return 1
  fi
  printf '%s@%s' "$repo" "$digest"
}

# ---------- materialize the develop manifest ----------
DEVELOP_MANIFEST_DIR="${HUB_COMPAT_MANIFEST_DEVELOP_DIR:-}"
DEVELOP_SOURCE="dir"
if [ -z "$DEVELOP_MANIFEST_DIR" ]; then
  DEVELOP_SOURCE="git-clone"
  DEV_URL="${HUB_COMPAT_MANIFEST_DEVELOP_REPO_URL:-https://github.com/ravileal/media-server-stack.git}"
  DEV_REF="${HUB_COMPAT_MANIFEST_DEVELOP_REF:-main}"
  DEVELOP_MANIFEST_DIR="$WORK/develop-manifest"
  git_env=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    case "$DEV_URL" in
      https://*)
        _auth="${DEV_URL#https://}"
        _auth="${_auth%%/*}"
        _auth="${_auth##*@}"
        _basic=$(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')
        export GIT_CONFIG_COUNT=2
        export GIT_CONFIG_KEY_0="http.https://$_auth/.extraheader"
        export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $_basic"
        export GIT_CONFIG_KEY_1="credential.helper"
        export GIT_CONFIG_VALUE_1=""
        ;;
    esac
  fi
  export GIT_TERMINAL_PROMPT=0
  if ! git clone --depth 1 --branch "$DEV_REF" "$DEV_URL" "$DEVELOP_MANIFEST_DIR" >/dev/null 2>&1; then
    log "could not clone develop manifest from $DEV_URL ref $DEV_REF; pass HUB_COMPAT_MANIFEST_DEVELOP_DIR"
    exit 64
  fi
fi
if [ ! -d "$DEVELOP_MANIFEST_DIR" ]; then
  log "develop manifest dir not found: $DEVELOP_MANIFEST_DIR"
  exit 64
fi

# ---------- materialize the prod manifest (read-only copy/fixture) ----------
PROD_MANIFEST_DIR="${HUB_COMPAT_MANIFEST_PROD_DIR:-}"
PROD_SOURCE="${PROD_MANIFEST_DIR:+dir}"
if [ -z "$PROD_MANIFEST_DIR" ]; then
  # Safe read-only copy of the mounted stack directory (/stack), never writing
  # there and never touching /opt/stacks directly.
  if [ -f "/stack/events.json" ] || [ -f "/stack/provision.yaml" ] || [ -f "/stack/nerv.json" ]; then
    PROD_MANIFEST_DIR="$WORK/prod-manifest"
    PROD_SOURCE="stack-copy"
    mkdir -p "$PROD_MANIFEST_DIR"
    for f in events.json provision.yaml nerv.json .env; do
      if [ -r "/stack/$f" ]; then
        cp "/stack/$f" "$PROD_MANIFEST_DIR/$f" 2>/dev/null || true
      fi
    done
  else
    log "prod manifest unavailable: pass HUB_COMPAT_MANIFEST_PROD_DIR (fixture/copy); /stack has no manifest"
    exit 64
  fi
fi
if [ ! -d "$PROD_MANIFEST_DIR" ]; then
  log "prod manifest dir not found: $PROD_MANIFEST_DIR"
  exit 64
fi

# ---------- resolve the three hub images (pinned digests) ----------
PROD_RAW="${HUB_COMPAT_PROD_REF:-${HUB_IMAGE:-}}"
if [ -z "$PROD_RAW" ] && [ -f "$PROD_MANIFEST_DIR/.env" ]; then
  PROD_RAW="$(sed -n 's/^HUB_IMAGE=//p' "$PROD_MANIFEST_DIR/.env" | head -1 | tr -d '"'\''')"
fi
if [ -z "$PROD_RAW" ]; then
  log "prod hub ref missing (set HUB_COMPAT_PROD_REF or HUB_IMAGE in HUB_COMPAT_PROD_MANIFEST_DIR/.env)"
  exit 64
fi
if ! PROD_REF=$(resolve_hub_ref prod "$PROD_RAW"); then
  exit 64
fi
LATEST_RAW="${HUB_COMPAT_LATEST_REF:-${REPO}:latest}"
if ! LATEST_REF=$(resolve_hub_ref latest "$LATEST_RAW"); then
  exit 64
fi

# ---------- render/validate one manifest's events config ----------
manifest_events_file() { # manifest_events_file <label> <dir> <out>
  local label="$1" dir="$2" out="$3"
  if [ -f "$dir/events.json" ]; then
    cp "$dir/events.json" "$out" || return 1
  elif [ -f "$dir/scripts/events.json" ]; then
    if [ -f "$dir/scripts/events-render.py" ]; then
      if ! python3 "$dir/scripts/events-render.py" "$dir/scripts/events.json" "$out" \
           --stack headless --anime --deploy >/dev/null 2>&1; then
        log "$label manifest events-render failed"
        return 1
      fi
    else
      cp "$dir/scripts/events.json" "$out" || return 1
    fi
  else
    log "$label manifest has no events.json or scripts/events.json"
    return 1
  fi
  if ! jq -e '(.topics | type) == "object"' "$out" >/dev/null 2>&1; then
    log "$label manifest events.json is not a valid hub config (missing topics object)"
    return 1
  fi
  return 0
}

if ! manifest_events_file develop "$DEVELOP_MANIFEST_DIR" "$WORK/develop-events.json"; then
  exit 1
fi
if ! manifest_events_file prod "$PROD_MANIFEST_DIR" "$WORK/prod-events.json"; then
  exit 1
fi
DEVELOP_EVENTS="$DEVELOP_MANIFEST_DIR/events.json"
if [ ! -f "$DEVELOP_EVENTS" ]; then
  DEVELOP_EVENTS="$DEVELOP_MANIFEST_DIR/scripts/events.json"
fi
PROD_EVENTS="$PROD_MANIFEST_DIR/events.json"
if [ ! -f "$PROD_EVENTS" ]; then
  PROD_EVENTS="$PROD_MANIFEST_DIR/scripts/events.json"
fi
DEVELOP_SHA="$(sha256sum "$WORK/develop-events.json" | awk '{print $1}')"
PROD_SHA="$(sha256sum "$WORK/prod-events.json" | awk '{print $1}')"
# ---------- boot each pinned hub digest against each manifest ----------
CELL_TSV="$WORK/cells.tsv"
: >"$CELL_TSV"
FAILURES_JSON="$WORK/failures.jsonl"
: >"$FAILURES_JSON"

run_cell() { # run_cell <hub-label> <hub-ref> <manifest-label> <events-file>
  local hub="$1" hub_ref="$2" manifest="$3" events_file="$4"
  local cname="pipeline-compat-${hub}-${manifest}-$$-${RANDOM:-0}"
  local base="http://127.0.0.1:8095"
  local rc=0 detail="" body status sha="" probe_tool="" probe_body=""
  if [ "$manifest" = "develop" ]; then sha="$DEVELOP_SHA"; else sha="$PROD_SHA"; fi
  if [ "${HUB_COMPAT_SKIP_DOCKER:-0}" = "1" ]; then
    # Fixture/manifest-only mode: manifests were validated above, but no hub
    # was booted, so the cell is explicitly red (never passed=1 masking) and
    # carries the manifest SHA of its own source.
    detail="fixture-only: docker smoke skipped (HUB_COMPAT_SKIP_DOCKER=1); manifest validated"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" "$sha" 0 "$detail" >>"$CELL_TSV"
    return 1
  fi
  local pull_out="" create_out="" cp_out="" start_out=""
  if ! pull_out=$("$DOCKER" pull "$hub_ref" 2>&1); then
    detail="docker pull $hub_ref failed: $(printf '%s' "$pull_out" | tail -c 300)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" \
      "$sha" 0 "$detail" >>"$CELL_TSV"
    return 1
  fi
  # Create + docker cp + start: the events file lives inside this executor
  # container's /tmp, which the host daemon cannot bind-mount (and /opt/stacks
  # must never be written). docker cp into the container layer keeps the
  # manifest read-only from the stack's point of view.
  if ! create_out=$("$DOCKER" create --name "$cname" \
       "$hub_ref" --port 8095 --db /data/nervature.db --config /data/events.json --config-prune 2>&1); then
    detail="docker create failed for $hub_ref x $manifest: $(printf '%s' "$create_out" | tail -c 300)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" \
      "$sha" 0 "$detail" >>"$CELL_TSV"
    return 1
  fi
  if ! cp_out=$("$DOCKER" cp "$events_file" "$cname:/data/events.json" 2>&1); then
    "$DOCKER" rm -f "$cname" >/dev/null 2>&1 || true
    detail="docker cp manifest failed for $hub_ref x $manifest: $(printf '%s' "$cp_out" | tail -c 300)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" \
      "$sha" 0 "$detail" >>"$CELL_TSV"
    return 1
  fi
  if ! start_out=$("$DOCKER" start "$cname" 2>&1); then
    "$DOCKER" rm -f "$cname" >/dev/null 2>&1 || true
    detail="docker start failed for $hub_ref x $manifest: $(printf '%s' "$start_out" | tail -c 300)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" \
      "$sha" 0 "$detail" >>"$CELL_TSV"
    return 1
  fi
  if ! container_probe_detect "$DOCKER" "$cname" "curl"; then
    "$DOCKER" rm -f "$cname" >/dev/null 2>&1 || true
    detail="hub $hub_ref x manifest $manifest red (no HTTP probe tool curl/wget/python3/node inside hub container)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" "$sha" 0 "$detail" >>"$CELL_TSV"
    return 1
  fi
  probe_tool="$CONTAINER_PROBE_TOOL"
  probe_body="$WORK/probe-${hub}-${manifest}.body"
  local deadline_at=$(( $(date +%s) + WAIT_SECS ))
  local health_ok=0 ready_ok=0 status_ok=0 last="" code=""
  while :; do
    health_ok=0; ready_ok=0; status_ok=0
    if code=$(container_probe_request "$DOCKER" "$cname" "$probe_tool" GET "$base/health" "$probe_body" "$HTTP_TIMEOUT" 2>/dev/null) \
       && [ "$code" = "200" ]; then
      if jq -e '.ok == true' "$probe_body" >/dev/null 2>&1; then health_ok=1; fi
    fi
    if [ "$health_ok" = "1" ]; then
      if code=$(container_probe_request "$DOCKER" "$cname" "$probe_tool" GET "$base/ready" "$probe_body" "$HTTP_TIMEOUT" 2>/dev/null) \
         && [ "$code" = "200" ]; then
        if jq -e '.ready == true' "$probe_body" >/dev/null 2>&1; then ready_ok=1; fi
      fi
    fi
    if [ "$ready_ok" = "1" ]; then
      if code=$(container_probe_request "$DOCKER" "$cname" "$probe_tool" GET "$base/status" "$probe_body" "$HTTP_TIMEOUT" 2>/dev/null) \
         && [ "$code" = "200" ]; then
        if jq -e 'type == "object"' "$probe_body" >/dev/null 2>&1; then status_ok=1; fi
      fi
    fi
    if [ "$health_ok" = "1" ] && [ "$ready_ok" = "1" ] && [ "$status_ok" = "1" ]; then
      break
    fi
    if [ "$(date +%s)" -ge "$deadline_at" ]; then
      last="health=$health_ok ready=$ready_ok status=$status_ok"
      break
    fi
    sleep "$POLL_INTERVAL"
  done
  "$DOCKER" rm -f "$cname" >/dev/null 2>&1 || true
  if [ "$health_ok" = "1" ] && [ "$ready_ok" = "1" ] && [ "$status_ok" = "1" ]; then
    detail="health 200 ok=true; ready 200 ready=true; status 200 JSON (docker exec $probe_tool inside hub)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" "$sha" 1 "$detail" >>"$CELL_TSV"
    return 0
  fi
  detail="hub $hub_ref x manifest $manifest red (${last:-no response})"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hub" "$hub_ref" "$manifest" "$sha" 0 "$detail" >>"$CELL_TSV"
  return 1
}

HUB_LABELS=(prod latest candidate)
HUB_REFS=("$PROD_REF" "$LATEST_REF" "$CANDIDATE_REF")
MANIFEST_LABELS=(develop prod)
MANIFEST_FILES_ARR=("$WORK/develop-events.json" "$WORK/prod-events.json")

for i in 0 1 2; do
  for j in 0 1; do
    if ! run_cell "${HUB_LABELS[$i]}" "${HUB_REFS[$i]}" "${MANIFEST_LABELS[$j]}" "${MANIFEST_FILES_ARR[$j]}"; then
      jq -nc --arg cell "${HUB_LABELS[$i]}x${MANIFEST_LABELS[$j]}" '{cell:$cell}' >>"$FAILURES_JSON"
    fi
  done
done

MATRIX_JSON=$(awk -F '\t' '
  BEGIN { printf "[" }
  {
    if (NR > 1) printf ","
    gsub(/\\/,"\\\\",$6); gsub(/"/,"\\\"",$6)
    printf "{\"hub\":\"%s\",\"hub_ref\":\"%s\",\"manifest\":\"%s\",\"manifest_sha256\":\"%s\",\"passed\":%s,\"detail\":\"%s\"}", $1,$2,$3,$4,($5==1?"true":"false"),$6
  }
  END { printf "]" }
' "$CELL_TSV")
FAILURES_ARR=$(jq -s '.' "$FAILURES_JSON")
FAIL_COUNT=$(printf '%s' "$FAILURES_ARR" | jq 'length')
BLOCKED=false
BLOCKING_CELL=""
if printf '%s' "$MATRIX_JSON" | jq -e 'any(.[]; .hub == "latest" and .manifest == "develop" and .passed == false)' >/dev/null 2>&1; then
  BLOCKED=true
  BLOCKING_CELL="latestxdevelop"
fi
PASSED=false
if [ "$FAIL_COUNT" = "0" ]; then PASSED=true; fi

COMPAT_JSON=$(jq -nc \
  --argjson passed "$PASSED" \
  --argjson matrix "$MATRIX_JSON" \
  --argjson failures "$FAILURES_ARR" \
  --argjson blocked "$BLOCKED" \
  --arg blocking_cell "$BLOCKING_CELL" \
  --arg repo "$REPO" \
  --arg version "$VERSION" \
  --arg commit "$COMMIT" \
  --arg channel "$CHANNEL" \
  --arg digest "$DIGEST" \
  --arg candidate_ref "$CANDIDATE_REF" \
  --arg prod_ref "$PROD_REF" \
  --arg latest_ref "$LATEST_REF" \
  --arg develop_sha "$DEVELOP_SHA" \
  --arg prod_sha "$PROD_SHA" \
  --arg prod_source "${PROD_SOURCE:-dir}" \
  --arg develop_source "$DEVELOP_SOURCE" \
  '{kind:"compat", stage:"compat", passed:$passed, matrix:$matrix,
    failures:$failures, promotion_blocked:$blocked,
    blocking_cell:$blocking_cell,
    candidate:{repo:$repo, version:$version, commit:$commit,
               channel:$channel, digest:$digest, ref:$candidate_ref},
    prod_ref:$prod_ref, latest_ref:$latest_ref,
    manifests:{develop:{sha256:$develop_sha, source:$develop_source},
               prod:{sha256:$prod_sha, source:$prod_source}}}')

# Echo the input artifact augmented with the compat evidence so downstream
# promote/prune stages still see the same smoke/image artifact contract.
if ! printf '%s' "$INPUT_ARTIFACT" | jq -c --argjson compat "$COMPAT_JSON" '. + {compat:$compat}' >"$WORK/out.json"; then
  log "could not build compat output artifact"
  exit 1
fi
if [ "$PASSED" = "true" ]; then
  log "matrix green (6/6 cells) candidate=$CANDIDATE_REF"
  cat "$WORK/out.json"
  exit 0
fi
log "matrix red ($FAIL_COUNT failure(s)) blocked=$BLOCKED cell=${BLOCKING_CELL:-none}"
cat "$WORK/out.json"
exit 1
