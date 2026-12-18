#!/bin/bash
# ============================================================
# pipeline-env.test.sh — contract of the env derivation blocks in setup.sh.
#
# setup.sh cannot be run end-to-end in a test (it talks to Docker, prompts,
# writes .env), so the two derivations that are pure shell live between stable
# markers and are extracted and sourced here in a subshell:
#   # >>> pipeline-env >>>   PIPELINE_IMAGE / DEPLOY_REGISTRY / credentials / guard
#   # >>> hub-image-env >>>  HUB_VERSION default / HUB_IMAGE read-back / default
#
# Contract under test:
#   PIPELINE_IMAGE  mirrors ANIME_IMAGE when unset; an explicit value wins
#   DEPLOY_REGISTRY derives from the image; an explicit value wins
#   DEPLOY_REGISTRY_USER/TOKEN are read from .env
#   DEPLOY_AUTO=1 + local tag (no "/") exits 1; DEPLOY_AUTO=0 does not
#   HUB_IMAGE  a LOCAL tag (no "/") from .env is preserved across runs
#   HUB_IMAGE  a REGISTRY ref from .env is ignored so the HUB_VERSION default wins
#   HUB_VERSION default is an exact published release (never latest/local)
#   HUB_PULL_POLICY: digest/exact version tag -> missing; mutable tag -> always
#   HUB_IMAGE  :latest/:beta/alias mutavel de registro -> always
#   HUB_IMAGE  digest @sha256: -> missing
#
# Prints ok/FAIL per assertion and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SETUP="$HERE/../../setup.sh"

FAILS=0
CHECKS=0
ok() {
  CHECKS=$((CHECKS + 1))
  printf 'ok - %s\n' "$1"
}
fail() {
  CHECKS=$((CHECKS + 1))
  FAILS=$((FAILS + 1))
  printf 'FAIL - %s\n' "$1"
}

[ -f "$SETUP" ] || {
  printf 'FAIL - %s missing\n' "$SETUP"
  exit 1
}

extract() { # extract <marker-name>
  sed -n "/^# >>> $1 >>>$/,/^# <<< $1 <<<$/p" "$SETUP"
}

PIPELINE_BLOCK="$(extract pipeline-env)"
HUB_BLOCK="$(extract hub-image-env)"

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-env-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

PIPELINE_FILE="$STATE/pipeline-env.sh"
HUB_FILE="$STATE/hub-image-env.sh"

if [ -n "$PIPELINE_BLOCK" ]; then
  printf '%s\n' "$PIPELINE_BLOCK" >"$PIPELINE_FILE"
  ok "setup.sh has the pipeline-env markers"
else
  fail "setup.sh has no pipeline-env markers"
fi
if [ -n "$HUB_BLOCK" ]; then
  printf '%s\n' "$HUB_BLOCK" >"$HUB_FILE"
  ok "setup.sh has the hub-image-env markers"
else
  fail "setup.sh has no hub-image-env markers"
fi

# Run one block in a throwaway cwd with the given .env content and env overrides.
# Prints `rc=<code>` followed by the variables the block is expected to derive.
run_block() { # run_block <block-file> <dotenv-lines> <VAR=value>...
  local block="$1" dotenv="$2"
  shift 2
  local dir out rc
  dir="$STATE/run.$RANDOM.$RANDOM"
  mkdir -p "$dir"
  if [ -n "$dotenv" ]; then
    printf '%s\n' "$dotenv" >"$dir/.env"
  fi
  # The block runs with the same strict flags as setup.sh. `unset` first so a
  # leaked variable from the caller can never make a case pass by accident.
  if out="$(
    cd "$dir"
    set -euo pipefail
    unset PIPELINE_IMAGE DEPLOY_REGISTRY DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN \
      DEPLOY_AUTO ANIME_IMAGE HUB_IMAGE HUB_VERSION HUB_PULL_POLICY
    for assignment in "$@"; do
      export "$assignment"
    done
    # shellcheck disable=SC1090
    source "$block"
    printf 'PIPELINE_IMAGE=%s\n' "${PIPELINE_IMAGE-}"
    printf 'DEPLOY_REGISTRY=%s\n' "${DEPLOY_REGISTRY-}"
    printf 'DEPLOY_REGISTRY_USER=%s\n' "${DEPLOY_REGISTRY_USER-}"
    printf 'DEPLOY_REGISTRY_TOKEN=%s\n' "${DEPLOY_REGISTRY_TOKEN-}"
    printf 'HUB_IMAGE=%s\n' "${HUB_IMAGE-}"
    printf 'HUB_PULL_POLICY=%s\n' "${HUB_PULL_POLICY-}"
  )"; then
    rc=0
  else
    rc=$?
  fi
  printf 'rc=%s\n%s\n' "$rc" "$out"
}

field() { # field <block-output> <name>
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1
}

expect_field() { # expect_field <desc> <block-output> <name> <wanted>
  local got
  got="$(field "$2" "$3")"
  if [ "$got" = "$4" ]; then
    ok "$1: $3=$4"
  else
    fail "$1: $3='$got' (wanted '$4')"
  fi
}

expect_rc() { # expect_rc <desc> <block-output> <wanted>
  local got
  got="$(printf '%s\n' "$2" | sed -n 's/^rc=//p' | head -1)"
  if [ "$got" = "$3" ]; then
    ok "$1: exit $3"
  else
    fail "$1: exit '$got' (wanted '$3')"
  fi
}

# --- pipeline-env ---------------------------------------------------------

out="$(run_block "$PIPELINE_FILE" "" \
  ANIME_IMAGE=ghcr.io/ravileal/anideck-api:latest DEPLOY_AUTO=0)"
expect_rc "pipeline image unset" "$out" 0
expect_field "pipeline image unset" "$out" PIPELINE_IMAGE \
  ghcr.io/ravileal/anideck-api:latest
expect_field "pipeline image unset" "$out" DEPLOY_REGISTRY ghcr.io

out="$(run_block "$PIPELINE_FILE" "" \
  ANIME_IMAGE=ghcr.io/ravileal/anideck-api:latest DEPLOY_AUTO=0 \
  PIPELINE_IMAGE=quay.io/other/api:v2)"
expect_field "explicit image wins" "$out" PIPELINE_IMAGE quay.io/other/api:v2
expect_field "registry follows explicit image" "$out" DEPLOY_REGISTRY quay.io

out="$(run_block "$PIPELINE_FILE" "" \
  ANIME_IMAGE=ghcr.io/ravileal/anideck-api:latest DEPLOY_AUTO=0 \
  DEPLOY_REGISTRY=registry.example.com)"
expect_field "explicit registry wins" "$out" DEPLOY_REGISTRY registry.example.com

out="$(run_block "$PIPELINE_FILE" \
  "DEPLOY_REGISTRY_USER=ravileal
DEPLOY_REGISTRY_TOKEN=s3cr3t-token" \
  ANIME_IMAGE=ghcr.io/ravileal/anideck-api:latest DEPLOY_AUTO=0)"
expect_field "credentials from .env" "$out" DEPLOY_REGISTRY_USER ravileal
expect_field "credentials from .env" "$out" DEPLOY_REGISTRY_TOKEN s3cr3t-token

out="$(run_block "$PIPELINE_FILE" "" \
  ANIME_IMAGE=event-hub:local DEPLOY_AUTO=1)"
expect_rc "local tag with DEPLOY_AUTO=1" "$out" 1

out="$(run_block "$PIPELINE_FILE" "" \
  ANIME_IMAGE=event-hub:local DEPLOY_AUTO=0)"
expect_rc "local tag with DEPLOY_AUTO=0" "$out" 0
expect_field "local tag with DEPLOY_AUTO=0" "$out" PIPELINE_IMAGE event-hub:local
expect_field "local tag with DEPLOY_AUTO=0" "$out" DEPLOY_REGISTRY ""

# --- hub-image-env --------------------------------------------------------

out="$(run_block "$HUB_FILE" "HUB_IMAGE=event-hub:local" HUB_VERSION=9.9.9)"
expect_rc "local HUB_IMAGE read-back" "$out" 0
expect_field "local HUB_IMAGE read-back" "$out" HUB_IMAGE event-hub:local
expect_field "local HUB_IMAGE pull policy" "$out" HUB_PULL_POLICY missing

out="$(run_block "$HUB_FILE" "HUB_IMAGE=ghcr.io/x/y:tag" HUB_VERSION=1.13.1)"
expect_rc "registry HUB_IMAGE ignored" "$out" 0
expect_field "registry HUB_IMAGE ignored" "$out" HUB_IMAGE \
  ghcr.io/ravileal/nervature:1.13.1
expect_field "exact version pull policy" "$out" HUB_PULL_POLICY missing

out="$(run_block "$HUB_FILE" "" HUB_VERSION=1.14.0)"
expect_rc "no HUB_IMAGE in .env" "$out" 0
expect_field "no HUB_IMAGE in .env" "$out" HUB_IMAGE \
  ghcr.io/ravileal/nervature:1.14.0
expect_field "no HUB_IMAGE in .env pull policy" "$out" HUB_PULL_POLICY missing

out="$(run_block "$HUB_FILE" "")"
expect_rc "default HUB_IMAGE (sem env nem .env)" "$out" 0
expect_field "default HUB_IMAGE (sem env nem .env)" "$out" HUB_IMAGE \
  ghcr.io/ravileal/nervature@sha256:aea280f9fbf03ca418ba3843266edf6a22db6faf42f4730b2721e6783f8211d7
expect_field "default HUB_IMAGE pull policy" "$out" HUB_PULL_POLICY missing

out="$(run_block "$HUB_FILE" "" \
  HUB_IMAGE=ghcr.io/ravileal/nervature@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef)"
expect_rc "digest HUB_IMAGE" "$out" 0
expect_field "digest HUB_IMAGE pinned" "$out" HUB_IMAGE \
  ghcr.io/ravileal/nervature@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
expect_field "digest HUB_IMAGE pull policy" "$out" HUB_PULL_POLICY missing

for mutable in latest local beta edge main; do
  out="$(run_block "$HUB_FILE" "" HUB_IMAGE="ghcr.io/ravileal/nervature:$mutable")"
  expect_rc "mutable HUB_IMAGE :$mutable" "$out" 0
  expect_field "mutable HUB_IMAGE :$mutable pull policy" "$out" HUB_PULL_POLICY always
done

out="$(run_block "$HUB_FILE" "" HUB_IMAGE=ghcr.io/ravileal/nervature:v0.6.17)"
expect_rc "v-prefixed exact version" "$out" 0
expect_field "v-prefixed exact version pull policy" "$out" HUB_PULL_POLICY missing

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
