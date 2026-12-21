#!/bin/bash
# ============================================================
# player-version.test.sh — contract of the default player release.
#
# The player image is pinned by PLAYER_VERSION. Two defaults exist:
#   - docker-compose.player.yml fallback used when the stack .env does not
#     set PLAYER_VERSION (the `nrv pipeline run` provision path writes no
#     PLAYER_VERSION; it relies on this fallback);
#   - setup.sh default for `./setup.sh` runs.
# They drifted once (compose v0.3.11, setup v0.6.3) and a pipeline-created
# stack booted the ancient player without the ffmpeg lifecycle/throttle
# fixes (liveplay v0.6.14+), burning 100% CPU on playback.
#
# Contract under test:
#   - both fallbacks exist and name exactly one version each;
#   - both agree (one default, not two);
#   - the common version is >= v0.6.14 (carries the ffmpeg fixes).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
COMPOSE="$ROOT/docker-compose.player.yml"
SETUP="$ROOT/setup.sh"
MIN_FIX=v0.6.14

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

[ -f "$COMPOSE" ] || { fail "compose file missing"; exit 1; }
[ -f "$SETUP" ] || { fail "setup.sh missing"; exit 1; }

# All ${PLAYER_VERSION:-<fallback>} expansions in the compose file.
mapfile -t COMPOSE_VALS < <(
  grep -o '\${PLAYER_VERSION:-[^}]*}' "$COMPOSE" \
    | sed 's/^\${PLAYER_VERSION:-//; s/}$//' | sort -u
)
if [ "${#COMPOSE_VALS[@]}" -eq 1 ] && [ -n "${COMPOSE_VALS[0]}" ]; then
  compose_v="${COMPOSE_VALS[0]}"
  ok "docker-compose.player.yml has one PLAYER_VERSION fallback ($compose_v)"
else
  compose_v=""
  fail "docker-compose.player.yml must have exactly one PLAYER_VERSION fallback (got: ${COMPOSE_VALS[*]:-none})"
fi

setup_v="$(sed -n 's/^PLAYER_VERSION="\${PLAYER_VERSION:-\([^}]*\)}"$/\1/p' "$SETUP" | head -1)"
if [ -n "$setup_v" ]; then
  ok "setup.sh declares PLAYER_VERSION default ($setup_v)"
else
  fail "setup.sh has no PLAYER_VERSION default"
fi

if [ -n "$compose_v" ] && [ -n "$setup_v" ] && [ "$compose_v" = "$setup_v" ]; then
  ok "compose and setup defaults agree ($compose_v)"
else
  fail "compose default ($compose_v) != setup default ($setup_v)"
fi

common_v="${compose_v:-$setup_v}"
if [ -n "$common_v" ]; then
  oldest="$(printf '%s\n' "$MIN_FIX" "$common_v" | sort -V | head -1)"
  if [ "$oldest" = "$MIN_FIX" ]; then
    ok "default player version ($common_v) is >= $MIN_FIX (ffmpeg lifecycle/throttle fixes)"
  else
    fail "default player version ($common_v) is older than $MIN_FIX (missing ffmpeg fixes)"
  fi
else
  fail "cannot check minimum version without a default"
fi

# Pin imutavel: nunca latest/:local silencioso; pull_policy acompanha o pin.
case "$common_v" in
  latest|local|*":latest"|*":local")
    fail "player default '$common_v' is mutable (latest/:local)" ;;
  *) ok "player default is an exact immutable release tag ($common_v)" ;;
esac
if grep -q 'pull_policy: missing' "$COMPOSE"; then
  ok "player compose pins pull_policy: missing coherent with immutable tag"
else
  fail "player compose has no pull_policy: missing for the immutable pin"
fi
if grep -q 'PLAYER_VERSION=latest\|PLAYER_VERSION=local' "$SETUP"; then
  fail "setup.sh allows mutable PLAYER_VERSION default"
else
  ok "setup.sh refuses latest/local PLAYER_VERSION guard present"
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
