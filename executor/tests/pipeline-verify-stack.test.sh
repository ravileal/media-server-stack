#!/bin/bash
# Contract of pipeline-verify-stack.sh with fake docker + stub curl:
# healthy stack -> exit 0; a dead container or a dead HTTP/ingress URL -> exit 1
# naming the failed service, while the remaining services are still reported.
# States per scenario: before (no dead markers -> healthy), during (marker ->
# named FAIL, never "healthy" for that service), after (marker removed ->
# healthy again). Positive and negative assertions in every state.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-verify-stack.sh"
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-verify-stack-test.XXXXXX")
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin"
export FAKE_STATE="$STATE"

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
# Last argument is the container name on `inspect --format ... <name>`.
for last; do :; done
case "${1:-}" in
  inspect)
    if [ -e "$state/dead-$last" ]; then
      if [ -e "$state/dead-$last-exit1" ]; then
        echo "fake docker: no such container $last" >&2
        exit 1
      fi
      printf 'false\n'
      exit 0
    fi
    printf 'true\n'
    ;;
  *)
    echo "fake docker: unsupported argv: $*" >&2
    exit 1
    ;;
esac
EOF
cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
for last; do :; done
if [ -e "$state/curl-fail-all" ]; then
  exit 7
fi
if [ -s "$state/curl-fail-substr" ]; then
  substr=$(cat "$state/curl-fail-substr")
  case "$last" in
    *"$substr"*) exit 7 ;;
  esac
fi
exit 0
EOF
chmod +x "$STATE/bin/docker" "$STATE/bin/curl"

OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_verify() {
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"
  rm -f "$STATE"/dead-* "$STATE/curl-fail-all" "$STATE/curl-fail-substr"
  set +e
  (
    unset VERIFY_CONTAINERS VERIFY_HUB_HEALTH_URL VERIFY_ANIDECK_HEALTH_URL \
      VERIFY_PLAYER_HEALTH_URL VERIFY_INGRESS_URL VERIFY_INGRESS_ALT_URL \
      VERIFY_INGRESS_PORT VERIFY_INGRESS_ALT_PORT VERIFY_TIMEOUT VERIFY_TRIES \
      VERIFY_DELAY STACK_DIR DEPLOY_PROJECT VERIFY_ACCESS_URL VERIFY_STACK \
      VERIFY_LAN_DOMAIN EVENT_HUB_INPUT_STACK EVENT_HUB_INPUT_LAN_DOMAIN
    for a in "$@"; do
      case "$a" in
        dead:*)
          name="${a#dead:}"
          touch "$STATE/dead-$name"
          ;;
        dead-exit1:*)
          name="${a#dead-exit1:}"
          touch "$STATE/dead-$name" "$STATE/dead-$name-exit1"
          ;;
        curl-fail-substr:*)
          printf '%s' "${a#curl-fail-substr:}" >"$STATE/curl-fail-substr"
          ;;
        curl-fail-all) touch "$STATE/curl-fail-all" ;;
        *) export "$a" ;;
      esac
    done
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_CURL="$STATE/bin/curl"
    export VERIFY_TRIES="${VERIFY_TRIES:-1}"
    export VERIFY_DELAY="${VERIFY_DELAY:-0}"
    export VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-2}"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >"$STATE/combined"
}

assert_contains() { # <fragment> <label>
  if grep -Fq -- "$1" "$STATE/combined"; then ok "$2"; else fail "$2 (missing: $1)"; fi
}
assert_not_contains() { # <fragment> <label>
  if grep -Fq -- "$1" "$STATE/combined"; then fail "$2 (unexpected: $1)"; else ok "$2"; fi
}

# --- before: healthy stack, default anime2 containers/URLs -------------------
run_verify
if [ "$RC" = 0 ]; then ok "healthy(defaults): exit 0"; else fail "healthy(defaults): exit $RC"; fi
for svc in hub anideck player translator nginx transmission anime-db; do
  assert_contains ": $svc: healthy" "healthy(defaults): $svc reported healthy"
done
assert_contains ": ingress: healthy" "healthy(defaults): ingress reported healthy"
assert_contains ": ingress-alt: healthy" "healthy(defaults): ingress-alt reported healthy"
assert_not_contains "FAIL" "healthy(defaults): no FAIL reported"
# Defaults must be the anime2 ones: internal health URLs + host ingress ports.
assert_contains "http://anime2-hub:8095/health" "healthy(defaults): hub URL default anime2"
assert_contains "http://anime2-anideck:8481/health" "healthy(defaults): anideck URL default anime2"
assert_contains "http://anime2-player:8080/api/health" "healthy(defaults): player URL default anime2"
assert_contains "http://127.0.0.1:8090/" "healthy(defaults): ingress port default 8090"
assert_contains "http://127.0.0.1:32562/" "healthy(defaults): ingress-alt port default 32562"

# --- during: one container dead (inspect says not running) -------------------
run_verify VERIFY_CONTAINERS="anime2-hub anime2-player" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" \
  VERIFY_ANIDECK_HEALTH_URL="" VERIFY_PLAYER_HEALTH_URL="" \
  VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" dead:anime2-player
if [ "$RC" = 1 ]; then ok "dead-container: exit 1"; else fail "dead-container: exit $RC"; fi
assert_contains ": player: FAIL" "dead-container: player named FAIL"
assert_not_contains ": player: healthy" "dead-container: player never healthy"
assert_contains ": hub: healthy" "dead-container: hub still reported healthy"

# --- during: container missing (inspect exits 1) -----------------------------
run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  dead-exit1:anime2-hub
if [ "$RC" = 1 ]; then ok "missing-container: exit 1"; else fail "missing-container: exit $RC"; fi
assert_contains ": hub: FAIL" "missing-container: hub named FAIL"
assert_not_contains ": hub: healthy" "missing-container: hub never healthy"

# --- during: HTTP health endpoint dead ---------------------------------------
run_verify VERIFY_CONTAINERS="" \
  VERIFY_HUB_HEALTH_URL="" VERIFY_ANIDECK_HEALTH_URL="http://anime2-anideck:8481/health" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  curl-fail-substr:anime2-anideck
if [ "$RC" = 1 ]; then ok "dead-http: exit 1"; else fail "dead-http: exit $RC"; fi
assert_contains ": anideck: FAIL" "dead-http: anideck named FAIL"
assert_not_contains ": anideck: healthy" "dead-http: anideck never healthy"

# --- during: ingress port dead -----------------------------------------------
run_verify VERIFY_CONTAINERS="" \
  VERIFY_HUB_HEALTH_URL="" VERIFY_ANIDECK_HEALTH_URL="" VERIFY_PLAYER_HEALTH_URL="" \
  VERIFY_INGRESS_URL="http://127.0.0.1:8090/" VERIFY_INGRESS_ALT_URL="" \
  curl-fail-substr:8090
if [ "$RC" = 1 ]; then ok "dead-ingress: exit 1"; else fail "dead-ingress: exit $RC"; fi
assert_contains ": ingress: FAIL" "dead-ingress: ingress named FAIL"
assert_not_contains ": ingress: healthy" "dead-ingress: ingress never healthy"

# --- after: dead markers removed, same short config healthy again ------------
run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL=""
if [ "$RC" = 0 ]; then ok "recovered: exit 0"; else fail "recovered: exit $RC"; fi
assert_contains ": hub: healthy" "recovered: hub healthy again"
assert_not_contains "FAIL" "recovered: no FAIL reported"

# --- nothing configured to check: usage error, never a silent pass -----------
run_verify VERIFY_CONTAINERS="" \
  VERIFY_HUB_HEALTH_URL="" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL=""
if [ "$RC" = 64 ]; then ok "empty-config: exit 64"; else fail "empty-config: exit $RC"; fi
assert_contains "nothing to verify" "empty-config: clear reason reported"

# --- access link: exact URL per flavor with LAN_DOMAIN (anime2 suffix 2) -------
run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  EVENT_HUB_INPUT_STACK=plex EVENT_HUB_INPUT_LAN_DOMAIN=ravipc-cachy.local
if [ "$RC" = 0 ]; then ok "access(plex+lan): exit 0"; else fail "access(plex+lan): exit $RC"; fi
assert_contains "Acesso: http://plex2.ravipc-cachy.local:8090/" "access(plex+lan): exact plex LAN URL"
assert_not_contains "Acesso: http://plex.ravipc" "access(plex+lan): stack suffix applied"

run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  EVENT_HUB_INPUT_STACK=jellyfin EVENT_HUB_INPUT_LAN_DOMAIN=ravipc-cachy.local
assert_contains "Acesso: http://jellyfin2.ravipc-cachy.local:8090/" "access(jellyfin+lan): exact jellyfin LAN URL"

run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  EVENT_HUB_INPUT_STACK=headless EVENT_HUB_INPUT_LAN_DOMAIN=ravipc-cachy.local
assert_contains "Acesso: http://anime2.ravipc-cachy.local:8090/" "access(headless+lan): AniDeck LAN URL via anime host"

# --- access link: no LAN_DOMAIN -> ingress URL as-is (plex default_server) -----
run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_ALT_URL="" \
  EVENT_HUB_INPUT_STACK=plex
assert_contains "Acesso: http://127.0.0.1:8090/" "access(plex, no lan): ingress URL"

run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_ALT_URL="" \
  EVENT_HUB_INPUT_STACK=jellyfin EVENT_HUB_INPUT_LAN_DOMAIN=-
assert_contains "Acesso: http://127.0.0.1:8090/" "access(jellyfin, lan=-): ingress URL"

# --- access link: port 80 is omitted from the LAN URL --------------------------
run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  VERIFY_INGRESS_PORT=80 \
  EVENT_HUB_INPUT_STACK=plex EVENT_HUB_INPUT_LAN_DOMAIN=ravipc-cachy.local
assert_contains "Acesso: http://plex2.ravipc-cachy.local/" "access(port 80): no explicit port"
assert_not_contains "plex2.ravipc-cachy.local:80/" "access(port 80): :80 absent"

# --- access link: printed even when a check fails (exit stays != 0) ------------
run_verify VERIFY_CONTAINERS="anime2-hub anime2-player" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  EVENT_HUB_INPUT_STACK=plex EVENT_HUB_INPUT_LAN_DOMAIN=ravipc-cachy.local \
  dead:anime2-player
if [ "$RC" = 1 ]; then ok "access(failure): exit 1 preserved"; else fail "access(failure): exit $RC"; fi
assert_contains "Acesso: http://plex2.ravipc-cachy.local:8090/" "access(failure): link still printed"

# --- access link: explicit override wins; explicit empty disables --------------
run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  VERIFY_ACCESS_URL="http://custom.example:9999/ui" \
  EVENT_HUB_INPUT_STACK=plex EVENT_HUB_INPUT_LAN_DOMAIN=ravipc-cachy.local
assert_contains "Acesso: http://custom.example:9999/ui" "access(override): explicit URL wins"
assert_not_contains "plex2.ravipc-cachy.local" "access(override): derived URL not printed"

run_verify VERIFY_CONTAINERS="anime2-hub" \
  VERIFY_HUB_HEALTH_URL="http://hub.test/health" VERIFY_ANIDECK_HEALTH_URL="" \
  VERIFY_PLAYER_HEALTH_URL="" VERIFY_INGRESS_URL="" VERIFY_INGRESS_ALT_URL="" \
  VERIFY_ACCESS_URL="" \
  EVENT_HUB_INPUT_STACK=plex EVENT_HUB_INPUT_LAN_DOMAIN=ravipc-cachy.local
assert_not_contains "Acesso:" "access(disabled): explicit empty prints no link"

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
