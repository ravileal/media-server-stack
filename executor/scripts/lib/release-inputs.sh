#!/bin/bash
# ============================================================
# release-inputs.sh — single owner of how release pipeline inputs arrive.
#
# Declared pipeline inputs are injected by the hub engine as
# EVENT_HUB_INPUT_<NAME> (from `<run input>.inputs`, filtered by the
# manifest's declared names). Scripts also accept the plain NAME as a
# direct/manual env override (local runs and existing contract tests).
# Precedence: EVENT_HUB_INPUT_<NAME> (the run input) wins over NAME so a
# stale value in the hub process/.env never overrides an explicit run input.
# ============================================================

release_input_value() { # release_input_value <NAME>
  local name="${1:-}"
  [ -n "$name" ] || return 0
  local input_name="EVENT_HUB_INPUT_${name}"
  if [ -n "${!input_name:-}" ]; then
    printf '%s' "${!input_name}"
    return 0
  fi
  if [ -n "${!name:-}" ]; then
    printf '%s' "${!name}"
    return 0
  fi
  return 0
}

release_export_inputs() { # release_export_inputs <NAME>...
  local name value
  for name in "$@"; do
    value="$(release_input_value "$name")"
    printf -v "$name" '%s' "$value"
    export "$name"
  done
}

release_load_inputs() {
  release_export_inputs \
    PIPELINE_RELEASE_VERSION \
    PIPELINE_RELEASE_CHANNEL \
    PIPELINE_RELEASE_COMMIT \
    PIPELINE_RELEASE_REF
}
