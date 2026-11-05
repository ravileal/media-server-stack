#!/bin/bash
# ============================================================
# info-hash.test.sh — tests for the info_hash normalisation (no framework).
#
# The repo has no runner: call `normalise_info_hash` with values that really show
# up in the `file.removed` event (lower-case hash, upper-case hash, padded hash, a
# 39/41-char hash, a non-hex hash, empty and missing) and compare stdout/exit code,
# printing ok/FAIL per case and exiting 1 on the first failure.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../scripts/lib/info-hash.sh
. "$HERE/../scripts/lib/info-hash.sh"

FAILS=0
HASH=0123456789abcdef0123456789abcdef01234567

check_ok() {  # check_ok <description> <input> <expected>
  local desc="$1" input="$2" expected="$3" actual
  if ! actual=$(normalise_info_hash "$input"); then
    printf 'FAIL - %s: expected %s, got exit != 0\n' "$desc" "$expected"
    FAILS=$((FAILS + 1))
    return
  fi
  if [ "$actual" = "$expected" ]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'FAIL - %s: expected %s, got %s\n' "$desc" "$expected" "$actual"
    FAILS=$((FAILS + 1))
  fi
}

check_fail() {  # check_fail <description> <input>
  local desc="$1" input="${2:-}" actual
  if actual=$(normalise_info_hash "$input"); then
    printf 'FAIL - %s: expected exit != 0, got %s\n' "$desc" "$actual"
    FAILS=$((FAILS + 1))
  else
    printf 'ok - %s\n' "$desc"
  fi
}

check_ok "valid lower-case hash" "$HASH" "$HASH"
check_ok "upper-case hash becomes lower-case" \
  '0123456789ABCDEF0123456789ABCDEF01234567' "$HASH"
check_ok "surrounding spaces are trimmed" \
  '  0123456789abcdef0123456789abcdef01234567  ' "$HASH"
check_ok "surrounding tabs and newlines are trimmed" \
  $'\t0123456789abcdef0123456789abcdef01234567\n' "$HASH"
check_fail "39 characters" '0123456789abcdef0123456789abcdef0123456'
check_fail "41 characters" '0123456789abcdef0123456789abcdef012345678'
check_fail "non-hex character" '0123456789abcdef0123456789abcdef0123456g'
check_fail "empty" ''
check_fail "JSON null (jq -r renders it as the string null)" 'null'
if actual=$(normalise_info_hash); then
  printf 'FAIL - missing field (no argument): expected exit != 0, got %s\n' "$actual"
  FAILS=$((FAILS + 1))
else
  printf 'ok - missing field (no argument)\n'
fi

if [ "$FAILS" -ne 0 ]; then
  exit 1
fi
printf 'all %d cases ok\n' 10
