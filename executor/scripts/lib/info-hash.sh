#!/bin/bash
# ============================================================
# info-hash.sh — torrent info_hash normalisation, in one place.
#
# Pure function (bash only, no RPC, no logging): trims the surrounding whitespace
# and lowercases. Only 40 hex characters are accepted — that is the form
# Transmission expects in `ids` and the form the event contract promises
# (`abc...`, lower-case; `null` when the producer has no hash).
#
# Usage:
#   normalise_info_hash <value>
#     stdout: 40-char lower-case hex when valid
#     exit:   0 when valid; 1 when empty, absent or out of format
#
# Sourced by transmission-remove.sh; exercised by tests/info-hash.test.sh.
# ============================================================

normalise_info_hash() {
  local raw="${1:-}"

  # trim both ends (spaces, tabs, newlines)
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  raw="${raw,,}"

  if [[ "$raw" =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s\n' "$raw"
    return 0
  fi
  return 1
}
