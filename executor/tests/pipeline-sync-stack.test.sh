#!/bin/bash
# Contract of pipeline-sync-stack.sh with fake git/docker, a stub restart and
# a stub PIPELINE_CURL: clone -> sync files -> render -> anime events guard ->
# rebuild executor image -> restart script -> post-boot /topics verification.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-sync-stack.sh"
RUN_ID="evt-sync-1"
URL="https://github.com/ravileal/media-server-stack.git"
SHA=$(printf 'a%.0s' {1..40})
ART_SRC=$(jq -nc --arg run_id "$RUN_ID" --arg url "$URL" --arg sha "$SHA" \
  '{kind:"source", ref:$url, commit:$sha, run_id:$run_id, pipeline:"media-stack"}')
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-sync-stack-test.XXXXXX")
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin"
export FAKE_STATE="$STATE"

# Minimal realistic fixtures: the complete anime events.json declares the three
# guarded pairs plus an extra subscriber on another topic (post-boot checks all).
cat >"$STATE/events-complete.json" <<'EOF'
{
  "topics": {
    "airing.scan": {
      "subscribers": [
        {"name": "anideck-airing", "kind": "webhook", "url": "http://anideck:8481/api/v1/events/airing.scan"},
        {"name": "translator", "kind": "webhook", "url": "http://translator:8080/events"}
      ]
    },
    "download.completed": {
      "subscribers": [
        {"name": "anideck-api", "kind": "webhook", "url": "http://anideck:8481/api/v1/events/download.completed"}
      ]
    },
    "torrent.watchdog.tick": {
      "subscribers": [
        {"name": "anideck-watchdog", "kind": "webhook", "url": "http://anideck:8481/api/v1/events/torrent.watchdog.tick"}
      ]
    }
  }
}
EOF
cat >"$STATE/events-incomplete.json" <<'EOF'
{"topics":{"media.imported":{"subscribers":[{"name":"translator","kind":"webhook","url":"http://translator:8080/events"}]}}}
EOF
cp "$STATE/events-complete.json" "$STATE/render-events.json"

all_active_response() {
  jq '[.topics | to_entries[] | {name: .key, subscribers: [(.value.subscribers // [])[] | {name: .name, kind: .kind, active: 1}]}]' "$1" >"$STATE/topics-response.json"
}
all_active_response "$STATE/events-complete.json"

cat >"$STATE/bin/git" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/git-argv.log"
if [ "${1:-}" = "clone" ]; then
  if [ -e "$state/fail-clone" ]; then
    echo "fake git: clone failed" >&2
    exit 1
  fi
  dest="${!#}"
  mkdir -p "$dest/executor/scripts/lib" "$dest/scripts"
  printf 'synced-script\n' >"$dest/executor/scripts/newcmd.sh"
  printf 'new-running-script\n' >"$dest/executor/scripts/pipeline-sync-stack.sh"
  printf 'package-script\n' >"$dest/executor/scripts/pipeline-package-build.sh"
  printf 'package-lib\n' >"$dest/executor/scripts/lib/pipeline-package-lib.sh"
  printf 'executor-dockerfile\n' >"$dest/executor/Dockerfile"
  printf 'runner-py\n' >"$dest/executor/runner.py"
  printf 'compose-hub\n' >"$dest/docker-compose.hub.yml"
  printf 'compose-translator\n' >"$dest/docker-compose.translator.yml"
  printf 'compose-anime\n' >"$dest/docker-compose.anime.yml"
  printf 'compose-player\n' >"$dest/docker-compose.player.yml"
  printf '{"topics":{}}\n' >"$dest/scripts/events.json"
  cat >"$dest/scripts/events-render.py" <<'PY'
import os, sys
state = os.environ["FAKE_STATE"]
with open(os.path.join(state, "render-argv.log"), "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
with open(os.path.join(state, "render-events.json")) as src:
    body = src.read()
with open(sys.argv[2], "w") as out:
    out.write(body)
PY
  exit 0
fi
if [ "${1:-}" = "-C" ]; then
  exit 0
fi
exit 0
EOF
cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
if [ "${1:-}" = "image" ] && [ "${2:-}" = "inspect" ]; then
  [ -f "$state/docker-expected-id" ] && cat "$state/docker-expected-id"
  exit 0
fi
if [ "${1:-}" = "inspect" ]; then
  [ -f "$state/docker-current-id" ] && cat "$state/docker-current-id"
  exit 0
fi
if [ "${1:-}" = "build" ]; then
  echo build >>"$state/calls.log"
  exit 0
fi
exit 0
EOF
cat >"$STATE/restart-stub.sh" <<'EOF'
#!/bin/bash
if [ -z "${EXPECT_IMAGE:-}" ]; then
  echo "restart-stub: missing EXPECT_IMAGE" >&2
  exit 64
fi
echo "restart-called STACK_DIR=${STACK_DIR:-} EXPECT_IMAGE=${EXPECT_IMAGE:-} HUB_EXPECT_VERSION=${HUB_EXPECT_VERSION:-} HUB_DEPLOY_FORCE_SWAP=${HUB_DEPLOY_FORCE_SWAP:-}" >>"$FAKE_STATE/calls.log"
exit 0
EOF
cat >"$STATE/curl-stub.sh" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
printf '%s\n' "$*" >>"$state/curl-argv.log"
url="${!#}"
if [ "${url%/config/reload}" != "$url" ]; then
  cfg=""
  prev=""
  for a in "$@"; do
    [ "$prev" = "-K" ] && cfg="$a"
    prev="$a"
  done
  if [ -n "$cfg" ] && [ -f "$cfg" ] && grep -Fq 'x-mesh-token: test-mesh-token' "$cfg"; then
    echo "reload-auth-ok" >>"$state/reload.log"
  elif [ -n "$cfg" ] && [ -f "$cfg" ]; then
    echo "reload-auth-bad" >>"$state/reload.log"
  else
    echo "reload-auth-missing" >>"$state/reload.log"
  fi
  printf '%s\n' "$cfg" >>"$state/reload-cfg-path.log"
  if [ -e "$state/reload-fail" ]; then
    echo "curl: (22) reload failed" >&2
    exit 22
  fi
  if [ -f "$state/reload-response.json" ]; then
    cat "$state/reload-response.json"
  else
    printf '{"applied":["db"],"unchanged":[],"failed":[],"requires_restart":[]}\n'
  fi
  exit 0
fi
if [ -e "$state/curl-fail" ]; then
  echo "curl: (7) Failed to connect" >&2
  exit 7
fi
cat "$state/topics-response.json"
EOF
chmod +x "$STATE/bin/git" "$STATE/bin/docker" "$STATE/restart-stub.sh" "$STATE/curl-stub.sh"

STACK="$STATE/stack"
OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_sync() {
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/git-argv.log"; : >"$STATE/calls.log"; : >"$STATE/curl-argv.log"; : >"$STATE/render-argv.log"
  : >"$STATE/reload.log"; : >"$STATE/reload-cfg-path.log"
  rm -f "$STATE/fail-clone"
  rm -rf "$STACK"
  mkdir -p "$STACK/executor/scripts"
  if [ -f "$STATE/seed-old-script" ]; then
    printf 'old-running-script\n' >"$STACK/executor/scripts/pipeline-sync-stack.sh"
    stat -c '%i' "$STACK/executor/scripts/pipeline-sync-stack.sh" >"$STATE/old-sync-inode.txt"
  fi
  if [ -f "$STATE/stack-env-override" ]; then
    cp "$STATE/stack-env-override" "$STACK/.env"
  elif [ "${SKIP_DEFAULT_STACK_ENV:-0}" != "1" ]; then
    printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\n' >"$STACK/.env"
  fi
  set +e
  (
    unset EVENT_HUB_ARTIFACT PIPELINE_DOCKER PIPELINE_GIT GITHUB_TOKEN \
      STACK_DIR PIPELINE_RESTART_SCRIPT PIPELINE_SYNC_TMP PIPELINE_EXECUTOR_IMAGE \
      EXPECT_IMAGE HUB_DEPLOY_EXPECT_IMAGE HUB_EXPECT_VERSION \
      PIPELINE_CURL PIPELINE_STACK_RENDER_ARGS HUB_HEALTH_URL \
      EVENT_HUB_DATA_DIR EVENT_HUB_ENVIRONMENT HUB_DEPLOY_FORCE_SWAP
    export PIPELINE_CURL="$STATE/curl-stub.sh"
    for a in "$@"; do
      case "$a" in
        fail-clone) touch "$STATE/fail-clone" ;;
        *) export "$a" ;;
      esac
    done
    export PATH="$STATE/bin:$PATH"
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_GIT="$STATE/bin/git"
    export PIPELINE_RESTART_SCRIPT="$STATE/restart-stub.sh"
    export STACK_DIR="$STACK"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}
reset_fixture() {
  cp "$STATE/events-complete.json" "$STATE/render-events.json"
  all_active_response "$STATE/events-complete.json"
  rm -f "$STATE/stack-env-override" "$STATE/curl-fail" \
    "$STATE/docker-expected-id" "$STATE/docker-current-id" \
    "$STATE/reload-response.json" "$STATE/reload-fail"
}

run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "ok: exit 0"; else fail "ok: exit $RC ($(cat "$ERR"))"; fi
if grep -Fxq "synced-script" "$STACK/executor/scripts/newcmd.sh" 2>/dev/null; then
  ok "ok: executor scripts synced"
else
  fail "ok: scripts not synced"
fi
if jq -e '.topics["airing.scan"].subscribers[] | select(.name == "anideck-airing")' "$STACK/events.json" >/dev/null 2>&1; then
  ok "ok: events.json rendered into the stack"
else
  fail "ok: rendered events missing or invalid"
fi
if grep -Fxq "package-script" "$STACK/executor/scripts/pipeline-package-build.sh" 2>/dev/null; then
  ok "ok: package script synced"
else
  fail "ok: package script missing"
fi
if grep -Fxq "package-lib" "$STACK/executor/scripts/lib/pipeline-package-lib.sh" 2>/dev/null; then
  ok "ok: package lib synced"
else
  fail "ok: package lib missing"
fi
if grep -Fxq "executor-dockerfile" "$STACK/executor/Dockerfile" 2>/dev/null; then
  ok "ok: executor Dockerfile synced"
else
  fail "ok: executor Dockerfile missing"
fi
if grep -Fxq "runner-py" "$STACK/executor/runner.py" 2>/dev/null; then
  ok "ok: executor runner.py synced"
else
  fail "ok: runner.py missing"
fi
if grep -Fq "build" "$STATE/calls.log"; then ok "ok: executor image rebuilt"; else fail "ok: image build missing"; fi
if grep -Fq -- "argv build -t hub-executor:local " "$STATE/docker-argv.log"; then
  ok "ok: executor rebuilt as hub-executor:local"
else
  fail "ok: build tag not hub-executor:local: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq "trace-95538a3" "$STATE/docker-argv.log"; then
  fail "ok: pinned trace-95538a3 tag was targeted"
else
  ok "ok: pinned trace-95538a3 tag untouched"
fi
if grep -Fq "restart-called" "$STATE/calls.log"; then ok "ok: restart script invoked"; else fail "ok: restart not invoked"; fi
if grep -Fq "EXPECT_IMAGE=ghcr.io/ravileal/nervature:1.1.0 HUB_EXPECT_VERSION=1.1.0" "$STATE/calls.log"; then
  ok "ok: EXPECT_IMAGE derived from stack .env HUB_IMAGE and version derived from exact tag"
else
  fail "ok: restart env missing derived EXPECT_IMAGE/HUB_EXPECT_VERSION: $(cat "$STATE/calls.log")"
fi
if grep -Fq -- "--stack headless --with translator --with anideck --anime --without sonarr --deploy --pipelines anideck,media-stack,event-hub,anideck-release,liveplay-release,nervature-release,nervature-packages-release,translator-release" "$STATE/render-argv.log"; then
  ok "ok: default render args use current anideck name and pipelines"
else
  fail "ok: default render args stale: $(cat "$STATE/render-argv.log")"
fi
if grep -Fq -- "--translator-container translator" "$STATE/render-argv.log"; then
  ok "ok: default render passes --translator-container translator"
else
  fail "ok: default render missing --translator-container translator: $(cat "$STATE/render-argv.log")"
fi
if grep -Fxq "compose-translator" "$STACK/docker-compose.translator.yml" 2>/dev/null; then
  ok "ok: translator compose overlay synced into the stack"
else
  fail "ok: docker-compose.translator.yml missing from stack"
fi
if grep -Fxq "compose-anime" "$STACK/docker-compose.anime.yml" 2>/dev/null; then
  ok "ok: anime compose synced into the stack"
else
  fail "ok: docker-compose.anime.yml missing from stack"
fi
if grep -Fxq "compose-player" "$STACK/docker-compose.player.yml" 2>/dev/null; then
  ok "ok: player compose synced into the stack"
else
  fail "ok: docker-compose.player.yml missing from stack"
fi
if grep -Fq "HUB_DEPLOY_FORCE_SWAP=1" "$STATE/calls.log"; then
  ok "ok: production sync passes HUB_DEPLOY_FORCE_SWAP=1 to restart"
else
  fail "ok: production sync missing HUB_DEPLOY_FORCE_SWAP=1: $(cat "$STATE/calls.log")"
fi
if grep -Fq "anime-tracker" "$STATE/render-argv.log"; then
  fail "ok: default render args still cite anime-tracker"
else
  ok "ok: default render args cite no anime-tracker"
fi
if grep -Fq "http://anime2-hub:8095/topics" "$STATE/curl-argv.log"; then
  ok "ok: post-boot /topics derived from HUB_HEALTH_URL"
else
  fail "ok: post-boot /topics not called on derived URL: $(cat "$STATE/curl-argv.log")"
fi

run_sync
if [ "$RC" = 64 ]; then ok "no-artifact: exit 64"; else fail "no-artifact: exit $RC"; fi

run_sync EVENT_HUB_ARTIFACT="$ART_SRC" fail-clone
if [ "$RC" = 1 ]; then ok "clone-fail: exit 1"; else fail "clone-fail: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "clone-fail: restart ran"; else ok "clone-fail: restart never ran"; fi

run_sync EVENT_HUB_ARTIFACT="$ART_SRC" PIPELINE_EXECUTOR_IMAGE="hub-executor:trace-95538a3"
if [ "$RC" = 64 ]; then ok "pinned-guard: exit 64"; else fail "pinned-guard: exit $RC"; fi
if grep -Fq "refusing to build pinned executor tag" "$ERR"; then
  ok "pinned-guard: refusal named"
else
  fail "pinned-guard: refusal not named ($(tr '\n' '|' <"$ERR"))"
fi
if [ -s "$STATE/docker-argv.log" ]; then
  fail "pinned-guard: docker was invoked"
else
  ok "pinned-guard: docker untouched"
fi
if [ -s "$STATE/git-argv.log" ]; then
  fail "pinned-guard: git clone touched"
else
  ok "pinned-guard: git untouched"
fi

run_sync EVENT_HUB_ARTIFACT="$ART_SRC" PIPELINE_EXECUTOR_IMAGE="hub-executor:trace-95538a3-copy"
if [ "$RC" = 0 ]; then
  ok "custom-tag: non-pinned name allowed"
else
  fail "custom-tag: exit $RC"
fi

# ---------- production restart env guard (EXPECT_IMAGE ref guard) ----------
rm -f "$STATE/stack-env-override"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:latest\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 64 ]; then ok "mutable HUB_IMAGE: exit 64"; else fail "mutable HUB_IMAGE: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "mutable HUB_IMAGE: restart invoked"; else ok "mutable HUB_IMAGE: restart never called"; fi
if grep -Fq "release-ref-refused" "$ERR"; then ok "mutable HUB_IMAGE: refusal named"; else fail "mutable HUB_IMAGE: stderr missing named refusal"; fi

printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:local\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 64 ]; then ok "local HUB_IMAGE: exit 64"; else fail "local HUB_IMAGE: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "local HUB_IMAGE: restart invoked"; else ok "local HUB_IMAGE: restart never called"; fi

rm -f "$STATE/stack-env-override"
SKIP_DEFAULT_STACK_ENV=1 run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 64 ]; then ok "missing HUB_IMAGE: exit 64"; else fail "missing HUB_IMAGE: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then fail "missing HUB_IMAGE: restart invoked"; else ok "missing HUB_IMAGE: restart never called"; fi
if grep -Fq "EXPECT_IMAGE/HUB_IMAGE ausente" "$ERR"; then ok "missing HUB_IMAGE: refusal named"; else fail "missing HUB_IMAGE: stderr missing named refusal"; fi

rm -f "$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC" EXPECT_IMAGE="ghcr.io/ravileal/nervature:v2.0.0"
if [ "$RC" = 0 ]; then ok "explicit EXPECT_IMAGE: exit 0"; else fail "explicit EXPECT_IMAGE: exit $RC"; fi
if grep -Fq "EXPECT_IMAGE=ghcr.io/ravileal/nervature:v2.0.0 HUB_EXPECT_VERSION=2.0.0" "$STATE/calls.log"; then
  ok "explicit EXPECT_IMAGE wins over stack .env and derives version"
else
  fail "explicit EXPECT_IMAGE env not passed: $(cat "$STATE/calls.log")"
fi

# ---------- anime events guard (pre-build, rejected before docker/restart) ----------
reset_fixture
cp "$STATE/events-incomplete.json" "$STATE/render-events.json"
all_active_response "$STATE/events-incomplete.json"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" -ne 0 ]; then ok "anime-missing: exit nonzero ($RC)"; else fail "anime-missing: exit 0"; fi
if grep -Fq "torrent.watchdog.tick" "$ERR" && grep -Fq "anideck-watchdog" "$ERR"; then
  ok "anime-missing: stderr names topic and subscriber"
else
  fail "anime-missing: stderr missing names ($(tr '\n' '|' <"$ERR"))"
fi
if grep -Fq "build" "$STATE/calls.log" || [ -s "$STATE/docker-argv.log" ]; then
  fail "anime-missing: docker build was invoked"
else
  ok "anime-missing: docker build never ran"
fi
if grep -Fq "restart-called" "$STATE/calls.log"; then
  fail "anime-missing: restart was called"
else
  ok "anime-missing: restart never called"
fi

reset_fixture
jq '.topics["download.completed"].subscribers[0].url = "http://other:8481/api/v1/events/download.completed"' \
  "$STATE/events-complete.json" >"$STATE/render-events.json"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" -ne 0 ]; then ok "anime-bad-webhook: exit nonzero ($RC)"; else fail "anime-bad-webhook: exit 0"; fi
if grep -Fq "download.completed" "$ERR" && grep -Fq "anideck-api" "$ERR"; then
  ok "anime-bad-webhook: stderr names subscriber"
else
  fail "anime-bad-webhook: stderr missing subscriber name ($(tr '\n' '|' <"$ERR"))"
fi
if grep -Fq "restart-called" "$STATE/calls.log" || [ -s "$STATE/docker-argv.log" ]; then
  fail "anime-bad-webhook: build/restart ran"
else
  ok "anime-bad-webhook: build and restart untouched"
fi

reset_fixture
printf '{"rendered":true}\n' >"$STATE/render-events.json"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" -ne 0 ]; then ok "anime-invalid-events: exit nonzero ($RC)"; else fail "anime-invalid-events: exit 0"; fi
if grep -Fq "topics" "$ERR"; then
  ok "anime-invalid-events: stderr names topics contract"
else
  fail "anime-invalid-events: stderr does not name topics ($(tr '\n' '|' <"$ERR"))"
fi
if [ -s "$STATE/docker-argv.log" ]; then fail "anime-invalid-events: docker ran"; else ok "anime-invalid-events: docker untouched"; fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "anime-complete-active: exit 0"; else fail "anime-complete-active: exit $RC ($(tr '\n' '|' <"$ERR"))"; fi
if grep -Fq "build" "$STATE/calls.log" && grep -Fq "restart-called" "$STATE/calls.log"; then
  ok "anime-complete-active: build and restart ran"
else
  fail "anime-complete-active: build/restart missing"
fi
if grep -Fq "http://anime2-hub:8095/topics" "$STATE/curl-argv.log"; then
  ok "anime-complete-active: post-boot queried /topics"
else
  fail "anime-complete-active: /topics not queried"
fi

# ---------- ANIME=0 / missing .env: guard does not block ----------
reset_fixture
cp "$STATE/events-incomplete.json" "$STATE/render-events.json"
all_active_response "$STATE/events-incomplete.json"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=0\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "anime-disabled: exit 0"; else fail "anime-disabled: exit $RC ($(tr '\n' '|' <"$ERR"))"; fi
if grep -Fq "build" "$STATE/calls.log" && grep -Fq "restart-called" "$STATE/calls.log"; then
  ok "anime-disabled: build and restart ran"
else
  fail "anime-disabled: build/restart missing"
fi

reset_fixture
cp "$STATE/events-incomplete.json" "$STATE/render-events.json"
all_active_response "$STATE/events-incomplete.json"
rm -f "$STATE/stack-env-override"
SKIP_DEFAULT_STACK_ENV=1 run_sync EVENT_HUB_ARTIFACT="$ART_SRC" EXPECT_IMAGE="ghcr.io/ravileal/nervature:v2.0.0"
if [ "$RC" = 0 ]; then ok "no-env-file: guard does not block exit 0"; else fail "no-env-file: exit $RC ($(tr '\n' '|' <"$ERR"))"; fi
if ! grep -Fq "restart-called" "$STATE/calls.log"; then fail "no-env-file: restart missing"; else ok "no-env-file: restart ran"; fi

# ---------- PIPELINE_STACK_RENDER_ARGS override with --anime triggers guard ----------
reset_fixture
cp "$STATE/events-incomplete.json" "$STATE/render-events.json"
all_active_response "$STATE/events-incomplete.json"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC" PIPELINE_STACK_RENDER_ARGS="--stack headless --with anideck --anime --without sonarr"
if [ "$RC" -ne 0 ]; then ok "override-anime: guard blocks exit nonzero ($RC)"; else fail "override-anime: exit 0"; fi
if grep -Fq "anideck-watchdog" "$ERR"; then
  ok "override-anime: stderr names missing subscriber"
else
  fail "override-anime: stderr missing name ($(tr '\n' '|' <"$ERR"))"
fi
if grep -Fq -- "--stack headless --with anideck --anime --without sonarr" "$STATE/render-argv.log"; then
  ok "override-anime: render override preserved verbatim"
else
  fail "override-anime: override not passed: $(cat "$STATE/render-argv.log")"
fi
if [ -s "$STATE/docker-argv.log" ] || grep -Fq "restart-called" "$STATE/calls.log"; then
  fail "override-anime: build/restart ran"
else
  ok "override-anime: build and restart untouched"
fi

# ---------- post-boot /topics verification states ----------
reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
jq '[.topics | to_entries[] | {name: .key, subscribers: [(.value.subscribers // [])[] | {name: .name, kind: .kind, active: (if .name == "anideck-watchdog" then 0 else 1 end)}]}]' \
  "$STATE/events-complete.json" >"$STATE/topics-response.json"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 1 ]; then ok "post-boot-inactive: exit 1"; else fail "post-boot-inactive: exit $RC"; fi
if grep -Fq "anideck-watchdog" "$ERR" && grep -Fq "torrent.watchdog.tick" "$ERR"; then
  ok "post-boot-inactive: stderr names inactive subscriber"
else
  fail "post-boot-inactive: stderr missing inactive name ($(tr '\n' '|' <"$ERR"))"
fi
if grep -Fq "restart-called" "$STATE/calls.log"; then ok "post-boot-inactive: restart ran before check"; else fail "post-boot-inactive: restart missing"; fi
if grep -Fq "build" "$STATE/calls.log"; then ok "post-boot-inactive: build ran"; else fail "post-boot-inactive: build missing"; fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
jq '[.topics | to_entries[] | {name: .key, subscribers: [(.value.subscribers // [])[] | select(.name != "anideck-api") | {name: .name, kind: .kind, active: 1}]}]' \
  "$STATE/events-complete.json" >"$STATE/topics-response.json"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 1 ]; then ok "post-boot-missing: exit 1"; else fail "post-boot-missing: exit $RC"; fi
if grep -Fq "download.completed" "$ERR" && grep -Fq "anideck-api" "$ERR"; then
  ok "post-boot-missing: stderr names missing subscriber"
else
  fail "post-boot-missing: stderr missing name ($(tr '\n' '|' <"$ERR"))"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
touch "$STATE/curl-fail"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
rm -f "$STATE/curl-fail"
if [ "$RC" = 1 ]; then ok "post-boot-network: exit 1"; else fail "post-boot-network: exit $RC"; fi
if grep -Fq "http://anime2-hub:8095/topics" "$ERR"; then
  ok "post-boot-network: stderr names /topics URL"
else
  fail "post-boot-network: stderr missing URL ($(tr '\n' '|' <"$ERR"))"
fi
if grep -Fq "restart-called" "$STATE/calls.log"; then ok "post-boot-network: restart ran before check"; else fail "post-boot-network: restart missing"; fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\n' >"$STATE/stack-env-override"
printf '{not-json\n' >"$STATE/topics-response.json"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 1 ]; then ok "post-boot-bad-json: exit 1"; else fail "post-boot-bad-json: exit $RC"; fi
if grep -Fq "JSON" "$ERR"; then
  ok "post-boot-bad-json: stderr names JSON failure"
else
  fail "post-boot-bad-json: stderr missing JSON failure ($(tr '\n' '|' <"$ERR"))"
fi
if grep -Fq "{not-json" "$ERR" || grep -Fq "{not-json" "$OUT"; then
  fail "post-boot-bad-json: raw response leaked"
else
  ok "post-boot-bad-json: raw response not printed"
fi

# ---------- container data_dir mount (EVENT_HUB_DATA_DIR) ----------
reset_fixture
HOST_STACK="$STATE/host-stack"
CONTAINER_STACK="$STATE/container-stack"
rm -rf "$HOST_STACK" "$CONTAINER_STACK"
mkdir -p "$CONTAINER_STACK/executor/scripts"
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\n' >"$CONTAINER_STACK/.env"
: >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/git-argv.log"
: >"$STATE/calls.log"; : >"$STATE/curl-argv.log"; : >"$STATE/render-argv.log"
set +e
(
  unset EVENT_HUB_ARTIFACT PIPELINE_DOCKER PIPELINE_GIT GITHUB_TOKEN \
    STACK_DIR PIPELINE_RESTART_SCRIPT PIPELINE_SYNC_TMP PIPELINE_EXECUTOR_IMAGE \
    EXPECT_IMAGE HUB_DEPLOY_EXPECT_IMAGE HUB_EXPECT_VERSION \
    PIPELINE_CURL PIPELINE_STACK_RENDER_ARGS HUB_HEALTH_URL \
    EVENT_HUB_DATA_DIR EVENT_HUB_ENVIRONMENT HUB_DEPLOY_FORCE_SWAP
  export PIPELINE_CURL="$STATE/curl-stub.sh"
  export EVENT_HUB_ARTIFACT="$ART_SRC"
  export EVENT_HUB_ENVIRONMENT="anime2"
  export STACK_DIR="$HOST_STACK"
  export EVENT_HUB_DATA_DIR="$CONTAINER_STACK"
  export PATH="$STATE/bin:$PATH"
  export PIPELINE_DOCKER="$STATE/bin/docker"
  export PIPELINE_GIT="$STATE/bin/git"
  export PIPELINE_RESTART_SCRIPT="$STATE/restart-stub.sh"
  bash "$SCRIPT"
) >"$OUT" 2>"$ERR"
RC=$?
set -e
if [ "$RC" = 0 ]; then
  ok "container-mount: exit 0"
else
  fail "container-mount: exit $RC ($(tr '\n' '|' <"$ERR"))"
fi
if grep -Fxq "synced-script" "$CONTAINER_STACK/executor/scripts/newcmd.sh" 2>/dev/null; then
  ok "container-mount: executor scripts synced into container mount"
else
  fail "container-mount: scripts not synced into container mount"
fi
if grep -Fxq "executor-dockerfile" "$CONTAINER_STACK/executor/Dockerfile" 2>/dev/null \
  && grep -Fxq "runner-py" "$CONTAINER_STACK/executor/runner.py" 2>/dev/null \
  && grep -Fxq "compose-hub" "$CONTAINER_STACK/docker-compose.hub.yml" 2>/dev/null \
  && grep -Fxq "compose-translator" "$CONTAINER_STACK/docker-compose.translator.yml" 2>/dev/null; then
  ok "container-mount: Dockerfile/runner.py/compose synced into container mount"
else
  fail "container-mount: Dockerfile/runner.py/compose missing in container mount"
fi
if jq -e '.topics["airing.scan"].subscribers[] | select(.name == "anideck-airing")' \
  "$CONTAINER_STACK/events.json" >/dev/null 2>&1; then
  ok "container-mount: events.json rendered into container mount"
else
  fail "container-mount: rendered events missing in container mount"
fi
if [ ! -e "$HOST_STACK" ]; then
  ok "container-mount: nothing written at host stack path"
else
  fail "container-mount: host stack path was written: $(find "$HOST_STACK" -type f 2>/dev/null | tr '\n' ' ')"
fi
if grep -Fq "restart-called STACK_DIR=$HOST_STACK " "$STATE/calls.log"; then
  ok "container-mount: restart script received host STACK_DIR"
else
  fail "container-mount: restart STACK_DIR not the host path: $(cat "$STATE/calls.log")"
fi
if grep -Fq "EXPECT_IMAGE=ghcr.io/ravileal/nervature:1.1.0 HUB_EXPECT_VERSION=1.1.0" "$STATE/calls.log"; then
  ok "container-mount: EXPECT_IMAGE derived from container mount .env"
else
  fail "container-mount: EXPECT_IMAGE missing from container mount .env: $(cat "$STATE/calls.log")"
fi

# ---------- online config reload (same hub image, no self-kill) ----------
reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nMESH_TOKEN=test-mesh-token\n' >"$STATE/stack-env-override"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-expected-id"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-current-id"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "reload-same-image: exit 0"; else fail "reload-same-image: exit $RC ($(tr '\n' '|' <"$ERR"))"; fi
if grep -Fq "http://anime2-hub:8095/config/reload" "$STATE/curl-argv.log"; then
  ok "reload-same-image: POST /config/reload called"
else
  fail "reload-same-image: reload not called: $(cat "$STATE/curl-argv.log")"
fi
if grep -Fxq "reload-auth-ok" "$STATE/reload.log"; then
  ok "reload-same-image: x-mesh-token sent via curl config file"
else
  fail "reload-same-image: auth header wrong/missing: $(cat "$STATE/reload.log" 2>/dev/null)"
fi
if grep -Fq "test-mesh-token" "$STATE/curl-argv.log" || grep -Fq "test-mesh-token" "$OUT" || grep -Fq "test-mesh-token" "$ERR"; then
  fail "reload-same-image: token leaked into argv/output"
else
  ok "reload-same-image: token never in argv or output"
fi
if grep -Fq "restart-called" "$STATE/calls.log"; then
  fail "reload-same-image: restart script ran (would self-kill)"
else
  ok "reload-same-image: hub not recreated"
fi
if grep -Fq "http://anime2-hub:8095/topics" "$STATE/curl-argv.log"; then
  ok "reload-same-image: topics verified after reload"
else
  fail "reload-same-image: topics not verified: $(cat "$STATE/curl-argv.log")"
fi
_reload_cfg=$(tail -1 "$STATE/reload-cfg-path.log" 2>/dev/null || true)
if [ -n "$_reload_cfg" ] && [ ! -e "$_reload_cfg" ]; then
  ok "reload-same-image: token temp file removed"
else
  fail "reload-same-image: token temp file left behind ($_reload_cfg)"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nMESH_TOKEN=test-mesh-token\n' >"$STATE/stack-env-override"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-expected-id"
printf 'sha256:bbbbbbbb\n' >"$STATE/docker-current-id"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "reload-image-differs: exit 0"; else fail "reload-image-differs: exit $RC ($(tr '\n' '|' <"$ERR"))"; fi
if grep -Fq "config/reload" "$STATE/curl-argv.log"; then
  fail "reload-image-differs: reload called for a different image"
else
  ok "reload-image-differs: reload skipped"
fi
if grep -Fq "restart-called" "$STATE/calls.log" && grep -Fq "HUB_DEPLOY_FORCE_SWAP=1" "$STATE/calls.log"; then
  ok "reload-image-differs: falls back to forced restart"
else
  fail "reload-image-differs: forced restart missing: $(cat "$STATE/calls.log")"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nMESH_TOKEN=test-mesh-token\n' >"$STATE/stack-env-override"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-expected-id"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-current-id"
printf '{"applied":[],"unchanged":[],"failed":["db"],"requires_restart":[]}\n' >"$STATE/reload-response.json"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "reload-failed-section: exit 0 after fallback"; else fail "reload-failed-section: exit $RC ($(tr '\n' '|' <"$ERR"))"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then
  ok "reload-failed-section: falls back to restart"
else
  fail "reload-failed-section: restart fallback missing"
fi
if grep -Fq "reload" "$ERR"; then
  ok "reload-failed-section: fallback reason logged"
else
  fail "reload-failed-section: stderr missing fallback reason"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nMESH_TOKEN=test-mesh-token\n' >"$STATE/stack-env-override"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-expected-id"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-current-id"
touch "$STATE/reload-fail"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "reload-http-fail: exit 0 after fallback"; else fail "reload-http-fail: exit $RC ($(tr '\n' '|' <"$ERR"))"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then
  ok "reload-http-fail: falls back to restart"
else
  fail "reload-http-fail: restart fallback missing"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nMESH_TOKEN=test-mesh-token\n' >"$STATE/stack-env-override"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-expected-id"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-current-id"
jq '.topics["media.imported"].subscribers[0].name = "other"' "$STATE/events-complete.json" >"$STATE/topics-response.json"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 1 ]; then ok "reload-topics-inactive: exit 1"; else fail "reload-topics-inactive: exit $RC"; fi
if grep -Fq "restart-called" "$STATE/calls.log"; then
  fail "reload-topics-inactive: restart ran after failed verify"
else
  ok "reload-topics-inactive: hub not recreated on failed verify"
fi

# ---------- self-replace is atomic: running bash keeps its old inode ----------
reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nMESH_TOKEN=test-mesh-token\n' >"$STATE/stack-env-override"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-expected-id"
printf 'sha256:aaaaaaaa\n' >"$STATE/docker-current-id"
rm -f "$STATE/old-sync-inode.txt"
touch "$STATE/seed-old-script"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
rm -f "$STATE/seed-old-script"
if [ "$(cat "$STACK/executor/scripts/pipeline-sync-stack.sh" 2>/dev/null)" = "new-running-script" ]; then
  ok "atomic-sync: running script replaced with new content"
else
  fail "atomic-sync: script content not updated"
fi
# Replacing by rename gives the target a new inode, while an in-place
# copy/truncate keeps the old inode and corrupts the script bash is still
# reading through its open fd.
_old_ino=$(cat "$STATE/old-sync-inode.txt" 2>/dev/null || true)
if [ -n "$_old_ino" ] && [ "$(stat -c '%i' "$STACK/executor/scripts/pipeline-sync-stack.sh" 2>/dev/null)" != "$_old_ino" ]; then
  ok "atomic-sync: target inode replaced (rename, not in-place truncate)"
else
  fail "atomic-sync: target inode unchanged (in-place overwrite corrupts running bash)"
fi
rm -f "$STATE/old-sync-inode.txt"
if ls "$STACK/executor"/.scripts-stage.* >/dev/null 2>&1; then
  fail "atomic-sync: staging directory left behind"
else
  ok "atomic-sync: staging directory cleaned"
fi

# ---------- translator container name follows the stack .env prefix ----------
reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nNAME_PREFIX=anime2-\nCOMPOSE_PROJECT_NAME=anime2\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ] && grep -Fq -- "--translator-container anime2-translator" "$STATE/render-argv.log"; then
  ok "translator-name: NAME_PREFIX from stack .env flows to --translator-container"
else
  fail "translator-name: NAME_PREFIX missing (rc=$RC argv: $(cat "$STATE/render-argv.log"))"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nCOMPOSE_PROJECT_NAME=e2e\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ] && grep -Fq -- "--translator-container e2e-translator" "$STATE/render-argv.log"; then
  ok "translator-name: COMPOSE_PROJECT_NAME derives prefix when NAME_PREFIX is unrecorded"
else
  fail "translator-name: project-derived prefix missing (rc=$RC argv: $(cat "$STATE/render-argv.log"))"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nNAME_PREFIX=\nCOMPOSE_PROJECT_NAME=e2e\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ] && grep -Fq -- "--translator-container translator" "$STATE/render-argv.log"; then
  ok "translator-name: recorded empty NAME_PREFIX keeps unprefixed translator"
else
  fail "translator-name: empty recorded prefix was not preserved (rc=$RC argv: $(cat "$STATE/render-argv.log"))"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nNAME_PREFIX=anime2-\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC" \
  PIPELINE_STACK_RENDER_ARGS="--stack headless --with translator --with anideck --anime --without sonarr --deploy --pipelines anideck,translator-release --translator-container=custom-translator"
if [ "$RC" = 0 ] && grep -Fq -- "--translator-container=custom-translator" "$STATE/render-argv.log"; then
  if grep -Fq -- "--translator-container anime2-translator" "$STATE/render-argv.log"; then
    fail "translator-name: --translator-container= override still appended derived flag ($(cat "$STATE/render-argv.log"))"
  else
    ok "translator-name: --translator-container= override suppresses derived flag"
  fi
else
  fail "translator-name: --translator-container= override not preserved (rc=$RC argv: $(cat "$STATE/render-argv.log"))"
fi

# ---------- stack .env translation wiring migration ----------
reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\nPTBR_SUBS=1\nPLAYER=1\nPLAYER_TRANSLATOR_URL=http://translator:8080\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then
  ok "env-wiring: exit 0"
else
  fail "env-wiring: exit $RC ($(tr '\n' '|' <"$ERR"))"
fi
_generated_token=$(sed -n 's/^TRANSLATION_JOB_TOKEN=//p' "$STACK/.env" | head -1)
if [[ "$_generated_token" =~ ^[0-9a-f]{48}$ ]]; then
  ok "env-wiring: generated 48-hex TRANSLATION_JOB_TOKEN in stack .env"
else
  fail "env-wiring: generated token missing or malformed (len=${#_generated_token})"
fi
if [ -n "$_generated_token" ] && ! grep -Fq "$_generated_token" "$OUT" "$ERR"; then
  ok "env-wiring: generated token never printed"
else
  fail "env-wiring: generated token leaked to output"
fi
if grep -Fxq 'PLAYER_TRANSLATOR_URL=http://anideck:8481/api/v1/translator' "$STACK/.env"; then
  ok "env-wiring: legacy PLAYER_TRANSLATOR_URL migrated to AniDeck prefix"
else
  fail "env-wiring: PLAYER_TRANSLATOR_URL not migrated"
fi
if [ "$(grep -c '^TRANSLATION_JOB_TOKEN=' "$STACK/.env")" = 1 ]; then
  ok "env-wiring: single TRANSLATION_JOB_TOKEN key"
else
  fail "env-wiring: duplicate TRANSLATION_JOB_TOKEN keys"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\nPTBR_SUBS=1\nPLAYER=1\nPLAYER_TRANSLATOR_URL=http://custom-translator:9000\nTRANSLATION_JOB_TOKEN=preserved-token\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ] && grep -Fxq 'TRANSLATION_JOB_TOKEN=preserved-token' "$STACK/.env"; then
  ok "env-wiring: existing token preserved across sync"
else
  fail "env-wiring: existing token was replaced"
fi
if grep -Fxq 'PLAYER_TRANSLATOR_URL=http://custom-translator:9000' "$STACK/.env"; then
  ok "env-wiring: custom PLAYER_TRANSLATOR_URL preserved"
else
  fail "env-wiring: custom PLAYER_TRANSLATOR_URL was overwritten"
fi

reset_fixture
printf 'HUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\nANIME=1\nPTBR_SUBS=0\n' >"$STATE/stack-env-override"
run_sync EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ] && ! grep -q '^TRANSLATION_JOB_TOKEN=' "$STACK/.env"; then
  ok "env-wiring: no token generated when translator is disabled"
else
  fail "env-wiring: token generated with PTBR_SUBS=0"
fi
reset_fixture

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
