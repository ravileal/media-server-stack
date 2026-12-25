#!/bin/bash
# ============================================================
# pipeline-prune-local.sh — hub-executor command (local-prune stage)
#
# Best-effort cleanup of the local Docker daemon after a green release:
#   - prunes Docker build cache with `builder prune -af`;
#   - prunes old dangling images with
#     `image prune -f --filter until=<PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL>`
#     (default 24h, preserving recent rollback images);
#   - never uses `image prune -a`, `system prune` or `rmi`, so bases,
#     running images and other stacks are untouched; protected tags
#     (hub-executor:local, hub-executor:trace-95538a3, ffmpeg-tools:local,
#     translator:latest) are never targeted;
#   - failures are warnings, never aborting an already green release.
#
# Inputs:
#   PIPELINE_LOCAL_PRUNE                     (0|1, default 1) master switch
#   PIPELINE_LOCAL_PRUNE_BUILD_CACHE         (0|1, default 1)
#   PIPELINE_LOCAL_PRUNE_DANGLING            (0|1, default 1)
#   PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL      (default 24h; ^[0-9]+(s|m|h)$)
#   PIPELINE_DOCKER                          (default docker)
#   PIPELINE_NAME, EVENT_HUB_EVENT_ID/RUN_ID
#
# Output (stdout, exactly one JSON line):
#   {"kind":"local_prune","stage":"local-prune","passed":true,
#    "result":"pruned|disabled|noop|partial",
#    "build_cache":"pruned|skipped|failed",
#    "dangling":"pruned|skipped|failed",
#    "warnings":[...],"pipeline":...,"run_id":...}
#
# Exit codes: 0 disabled/pruned/noop/partial; 64 invalid configuration
# (stderr named, empty stdout, zero Docker calls).
# ============================================================
set -euo pipefail

log() { printf 'prune-local: %s\n' "$*" >&2; }

LOCAL_PRUNE="${PIPELINE_LOCAL_PRUNE:-1}"
BUILD_CACHE="${PIPELINE_LOCAL_PRUNE_BUILD_CACHE:-1}"
DANGLING="${PIPELINE_LOCAL_PRUNE_DANGLING:-1}"
UNTIL="${PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL:-24h}"
DOCKER="${PIPELINE_DOCKER:-docker}"
PIPELINE="${PIPELINE_NAME:-release}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
RUN_ID="${RUN_ID:-release}"

# Validate every flag before any Docker call.
validate_flag() {
  local name="$1" value="$2"
  case "$value" in
    0|1) ;;
    *)
      printf "prune-local: invalid %s '%s' (want 0 or 1)\n" "$name" "$value" >&2
      exit 64
      ;;
  esac
}
validate_flag PIPELINE_LOCAL_PRUNE "$LOCAL_PRUNE"
validate_flag PIPELINE_LOCAL_PRUNE_BUILD_CACHE "$BUILD_CACHE"
validate_flag PIPELINE_LOCAL_PRUNE_DANGLING "$DANGLING"
if ! [[ "$UNTIL" =~ ^[0-9]+(s|m|h)$ ]]; then
  printf "prune-local: invalid PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL '%s' (want <number><s|m|h>, e.g. 24h)\n" "$UNTIL" >&2
  exit 64
fi

WARNINGS_JSON="[]"
add_warning() {
  WARNINGS_JSON=$(jq -nc --argjson arr "$WARNINGS_JSON" --arg w "$1" '$arr + [$w]')
}

emit_json() { # result build_cache dangling
  jq -nc \
    --arg result "$1" \
    --arg build_cache "$2" \
    --arg dangling "$3" \
    --argjson warnings "$WARNINGS_JSON" \
    --arg pipeline "$PIPELINE" \
    --arg run_id "$RUN_ID" \
    '{kind:"local_prune", stage:"local-prune", passed:true,
      result:$result, build_cache:$build_cache, dangling:$dangling,
      warnings:$warnings, pipeline:$pipeline, run_id:$run_id}'
}

if [ "$LOCAL_PRUNE" = "0" ]; then
  log "disabled by PIPELINE_LOCAL_PRUNE=0"
  emit_json "disabled" "skipped" "skipped"
  exit 0
fi

BUILD_STATE="skipped"
DANGLING_STATE="skipped"
RAN=0
FAILED=0

if [ "$BUILD_CACHE" = "1" ]; then
  RAN=1
  if out=$("$DOCKER" builder prune -af 2>&1); then
    BUILD_STATE="pruned"
    summary=$(printf '%s' "$out" | tail -n 1 || true)
    log "build cache pruned${summary:+: $summary}"
  else
    BUILD_STATE="failed"
    FAILED=1
    msg="build cache prune failed"
    add_warning "$msg"
    summary=$(printf '%s' "$out" | tail -n 1 || true)
    log "warning: $msg${summary:+: $summary}"
  fi
fi

if [ "$DANGLING" = "1" ]; then
  RAN=1
  if out=$("$DOCKER" image prune -f --filter "until=$UNTIL" 2>&1); then
    DANGLING_STATE="pruned"
    summary=$(printf '%s' "$out" | tail -n 1 || true)
    log "dangling images pruned (until=$UNTIL)${summary:+: $summary}"
  else
    DANGLING_STATE="failed"
    FAILED=1
    msg="dangling image prune failed (until=$UNTIL)"
    add_warning "$msg"
    summary=$(printf '%s' "$out" | tail -n 1 || true)
    log "warning: $msg${summary:+: $summary}"
  fi
fi

if [ "$FAILED" = "1" ]; then
  RESULT="partial"
elif [ "$RAN" = "1" ]; then
  RESULT="pruned"
else
  RESULT="noop"
fi

log "result=$RESULT build_cache=$BUILD_STATE dangling=$DANGLING_STATE"
emit_json "$RESULT" "$BUILD_STATE" "$DANGLING_STATE"
exit 0
