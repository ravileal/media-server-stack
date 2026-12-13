#!/bin/bash
# ============================================================
# pipeline-progress.sh — shared PROGRESS marker helper (event-hub)
#
# Source this file from a stage, then call:
#   progress <n> <total> "<label>"
#
# It writes exactly `PROGRESS <n>/<total> <label>\n` to stderr and NOTHING to
# stdout. stdout is reserved for the stage's JSON artifact: the hub parses it
# with `.ok()` from result.stdout, so a marker there would silently break the
# artifact. The hub's live sink copies stderr into step.output, which is what
# `nrv pipeline run` already parses for intra-stage percentage and detail.
#
# No calls here: the helper only defines the format (single owner of the rule).
# ============================================================
progress() {
  printf 'PROGRESS %s/%s %s\n' "$1" "$2" "$3" >&2
}
