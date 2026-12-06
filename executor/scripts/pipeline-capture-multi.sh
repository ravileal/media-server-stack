#!/bin/bash
# ============================================================
# pipeline-capture-multi.sh — hub-executor command (pipeline.requested)
#
# Runs the two existing collectors (pipeline-capture.sh for GHCR and
# pipeline-capture-local.sh for the local daemon), validates each stdout as an
# image artifact and prints exactly ONE of them on stdout. The chosen artifact
# has the same shape the `deploy` stage already consumes, so neither the engine
# nor deploy.sh changes.
#
# Env (never hardcoded):
#   EVENT_HUB_EVENT_ID            (required) run id injected by the engine
#   CAPTURE_PREFER                (default local) local|registry; invalid -> 64
#   PIPELINE_CAPTURE_REGISTRY_CMD (default pipeline-capture.sh next to this script)
#   PIPELINE_CAPTURE_LOCAL_CMD    (default pipeline-capture-local.sh next to this script)
#
# The two collector paths are test injection points. Collectors are invoked with
# no arguments: credentials stay in the inherited environment and are never
# placed on argv, stdout or stderr by this command.
#
# Flow:
#   1. reject a missing run id or an invalid preference before calling anything;
#   2. run both collectors with `set +e`, each stdout into its own temp file and
#      each stderr straight through to the caller's stderr;
#   3. discard a non-zero exit or a malformed artifact from either source;
#   4. pick the preferred valid source, else the other one (fallback), else fail;
#   5. print the chosen artifact with `jq -c .` and log the decision on stderr.
#
# Exit codes:
#   0  one valid artifact chosen and printed
#   1  neither source produced a valid artifact (nothing published)
#   64 invalid env: missing EVENT_HUB_EVENT_ID or CAPTURE_PREFER outside
#      local|registry; no collector is invoked
# ============================================================
set -euo pipefail

# The runner may hand a reduced PATH to a command; jq must remain reachable.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "capture-multi: $*" >&2; }

RUN_ID="${EVENT_HUB_EVENT_ID:-}"
PREFER="${CAPTURE_PREFER:-local}"

if [ -z "$RUN_ID" ]; then
  log "missing EVENT_HUB_EVENT_ID (nothing published)"
  exit 64
fi
if [ "$PREFER" != "local" ] && [ "$PREFER" != "registry" ]; then
  log "invalid CAPTURE_PREFER=$PREFER (want local|registry); nothing published"
  exit 64
fi

HERE=$(cd "$(dirname "$0")" && pwd)
REGISTRY_CMD="${PIPELINE_CAPTURE_REGISTRY_CMD:-$HERE/pipeline-capture.sh}"
LOCAL_CMD="${PIPELINE_CAPTURE_LOCAL_CMD:-$HERE/pipeline-capture-local.sh}"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-capture-multi.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

valid_artifact() { # valid_artifact <file>
  jq -se 'length == 1 and (.[0] | type == "object" and .status == "found" and .kind == "image"
         and (.image | type == "string" and length > 0)
         and (.digest | type == "string" and length > 0))' "$1" >/dev/null 2>&1
}

run_collector() { # run_collector <source> <command> <output-file>
  local source="$1" cmd="$2" file="$3" rc
  : >"$file"
  set +e
  "$cmd" >"$file"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log "source=$source collector exited $rc"
    return 1
  fi
  if ! valid_artifact "$file"; then
    log "source=$source produced an invalid artifact"
    return 1
  fi
  return 0
}

LOCAL_OK=0
REGISTRY_OK=0
if run_collector local "$LOCAL_CMD" "$TMP/local.json"; then
  LOCAL_OK=1
fi
if run_collector registry "$REGISTRY_CMD" "$TMP/registry.json"; then
  REGISTRY_OK=1
fi

SOURCE=""
REASON=""
ARTIFACT=""
if [ "$PREFER" = "local" ]; then
  if [ "$LOCAL_OK" = "1" ]; then
    SOURCE=local REASON=preference ARTIFACT="$TMP/local.json"
  elif [ "$REGISTRY_OK" = "1" ]; then
    SOURCE=registry REASON=fallback ARTIFACT="$TMP/registry.json"
  fi
else
  if [ "$REGISTRY_OK" = "1" ]; then
    SOURCE=registry REASON=preference ARTIFACT="$TMP/registry.json"
  elif [ "$LOCAL_OK" = "1" ]; then
    SOURCE=local REASON=fallback ARTIFACT="$TMP/local.json"
  fi
fi

if [ -z "$ARTIFACT" ]; then
  log "no valid image from local or registry (nothing published)"
  exit 1
fi

IMAGE=$(jq -r '.image' "$ARTIFACT")
DIGEST=$(jq -r '.digest' "$ARTIFACT")
log "source=$SOURCE reason=$REASON image=$IMAGE digest=$DIGEST"

jq -c . "$ARTIFACT"
