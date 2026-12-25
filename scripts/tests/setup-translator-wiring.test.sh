#!/usr/bin/env bash
# ============================================================
# setup-translator-wiring.test.sh — AniDeck-only translation wiring.
#
# Proves:
#   1. setup.sh fails closed when PTBR_SUBS=1 or PLAYER=1 without ANIME=1
#      (before writing .env);
#   2. with ANIME=1 PTBR_SUBS=1 the compose chain includes
#      docker-compose.translator.yml and .env gets a generated, masked
#      TRANSLATION_JOB_TOKEN plus ANIDECK_CALLBACK_URL;
#   3. events-render.py receives --translator-container (NAME_PREFIX aware)
#      and the rendered events.json carries ephemeral_services and no
#      translator subscriber/producer;
#   4. with ANIME=1 PTBR_SUBS=0 the translator overlay is not included;
#   5. docker-compose.player.yml renders TRANSLATOR_URL through AniDeck and
#      has no depends_on on the translator service;
#   6. setup never builds or ups the translator (image/deploy only via the
#      translator-release pipeline), and DEPLOY_AUTO=1 defaults include that
#      pipeline in both rendered events.json and .env PIPELINE_FLAVORS.
#
# The setup cases run in an isolated copy with docker/jq/curl/sudo stubs so
# the host's real binaries cannot mask anything.
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/setup-translator-wiring.XXXXXX")
trap 'rm -rf "$STATE"' EXIT

copy_repo() {
  local dest="$1"
  mkdir -p "$dest"
  (
    cd "$REPO"
    tar -cf - \
      --exclude=.git --exclude=.superpowers --exclude=docs --exclude=.env \
      --exclude=executor --exclude=ffmpeg-tools --exclude=spec \
      --exclude=node_modules --exclude=animes --exclude=downloads \
      . 2>/dev/null
  ) | tar -xf - -C "$dest"
}

SYSBIN="$STATE/sysbin"
mkdir -p "$SYSBIN"
for util in bash env sed tr head cut awk grep id ip dirname basename mkdir cp mv \
  rm chmod chown date uname hostname readlink realpath find wc cat sleep sort \
  stat install nproc mktemp ls python3 paste; do
  src=$(command -v "$util" 2>/dev/null || true)
  # ~/.local/bin/env can be a PATH wrapper that does not exec its arguments.
  [ "$util" = "env" ] && [ -x /usr/bin/env ] && src=/usr/bin/env
  [ -n "$src" ] && ln -sf "$src" "$SYSBIN/$util"
done

new_case() { # new_case <name>
  local d="$STATE/$1"
  mkdir -p "$d/bin"
  printf 'ID=cachyos\nID_LIKE=arch\n' >"$d/os-release"
  : >"$d/stdin"
  cat >"$d/bin/docker" <<'SH'
#!/bin/bash
if [ -n "${DOCKER_ARGV_LOG:-}" ]; then
  {
    printf 'argv'
    printf ' %s' "$@"
    printf '\n'
  } >>"$DOCKER_ARGV_LOG"
fi
if [ "${1:-}" = compose ]; then
  if [ "${2:-}" = version ]; then
    exit 0
  fi
  case " $* " in
    *" --services "*)
      printf 'anideck\nhub\nnginx\ntranslator\n'
      exit 0
      ;;
  esac
  exit 0
fi
if [ "${1:-}" = run ]; then
  case " $* " in
    *" --list "*)
      printf 'anime-download-progress\ntransmission-add\ntransmission-remove\ntransmission-select-files\n'
      exit 0
      ;;
    *" --help "*)
      printf -- '--executor-scripts --executor-stack-dir\n'
      exit 0
      ;;
  esac
  exit 0
fi
if [ "${1:-}" = image ] && [ "${2:-}" = inspect ]; then
  exit 0
fi
if [ "${1:-}" = inspect ]; then
  exit 1
fi
exit 0
SH
  printf '#!/bin/bash\nexit 0\n' >"$d/bin/sudo"
  printf '#!/bin/bash\nexit 0\n' >"$d/bin/jq"
  printf '#!/bin/bash\nexit 0\n' >"$d/bin/curl"
  chmod +x "$d/bin/docker" "$d/bin/sudo" "$d/bin/jq" "$d/bin/curl"
  printf '%s' "$d"
}

run_setup_as() { # run_setup_as <case-dir> <env assignments...> -- <args...>
  local dir="$1"
  shift
  local extra=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    extra+=("$1")
    shift
  done
  [ "${1:-}" = "--" ] && shift
  local root="$dir/stack" out rc=0
  copy_repo "$root"
  : >"$dir/docker-argv.log"
  if out="$(
    cd "$root"
    /usr/bin/env -u PIPELINE_PACKAGE_GPG_KEY_B64 -u PIPELINE_PACKAGE_GPG_PASSPHRASE \
      -u PIPELINE_PACKAGE_APK_KEY_B64 -u PIPELINE_PACKAGE_APK_PASSPHRASE \
      -u TRANSLATION_JOB_TOKEN -u ANIDECK_CALLBACK_URL -u NAME_PREFIX \
      -u PLAYER_TRANSLATOR_URL -u TRANSLATOR_CONTAINER -u TRANSLATOR_GATE_PORT \
      -u DEPLOY_AUTO -u PIPELINE_FLAVORS \
      PATH="$dir/bin:$SYSBIN" \
      DOCKER_ARGV_LOG="$dir/docker-argv.log" \
      SETUP_OS_RELEASE="$dir/os-release" \
      MEDIA_DIR="$root/animes" \
      DOWNLOAD_DIR="$root/downloads" \
      STACK=plex HUB=0 ANIME=0 PTBR_SUBS=0 PLAYER=0 DNS=0 PROXY=0 \
      VPN=none DEPLOY_REGISTRY_USER= DEPLOY_REGISTRY_TOKEN= \
      HUB_SCRIPTS_DIR="$root/scripts" \
      "${extra[@]}" \
      bash ./setup.sh "$@" 2>&1 <"$dir/stdin"
  )"; then
    rc=0
  else
    rc=$?
  fi
  printf 'rc=%s\n%s\n' "$rc" "$out"
}

field() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }
expect_rc() {
  local got
  got="$(field "$2" rc)"
  if [ "$got" = "$3" ]; then ok "$1: exit $3"; else fail "$1: exit '$got' (wanted '$3')"; fi
}
expect_contains() {
  if printf '%s\n' "$2" | grep -qF -- "$3"; then ok "$1"; else fail "$1 (missing: $3)"; fi
}
expect_absent() {
  if printf '%s\n' "$2" | grep -qF -- "$3"; then fail "$1 (unexpected: $3)"; else ok "$1"; fi
}
expect_file() { if [ -f "$2" ]; then ok "$1"; else fail "$1 (missing: $2)"; fi; }
expect_no_file() { if [ -e "$2" ]; then fail "$1 (unexpected: $2)"; else ok "$1"; fi; }
env_line() { sed -n "s/^$2=//p" "$1" | head -1; }
env_has() { grep -qxF -- "$2" "$1"; }
expect_env_has() { # desc file line
  if grep -qxF -- "$3" "$2"; then ok "$1"; else fail "$1 (missing line: $3)"; fi
}
expect_env_lacks() { # desc file line
  if grep -qxF -- "$3" "$2"; then fail "$1 (unexpected line: $3)"; else ok "$1"; fi
}
expect_env_no_key() { # desc file key
  if grep -q "^$3=" "$2"; then fail "$1 (unexpected key: $3)"; else ok "$1"; fi
}

# --- 1. PTBR_SUBS=1 without ANIME=1 fails closed before .env ---------------
D=$(new_case ptbr-without-anime)
out=$(run_setup_as "$D" HUB=1 ANIME=0 PTBR_SUBS=1 PLAYER=0 -- --yes --no-up)
expect_rc "ptbr-without-anime: fails closed" "$out" 1
expect_contains "ptbr-without-anime: names the ANIME requirement" "$out" "PTBR_SUBS=1 exige ANIME=1"
expect_no_file "ptbr-without-anime: .env never written" "$D/stack/.env"

# --- 2. PLAYER=1 without ANIME=1 fails closed before .env -----------------
D=$(new_case player-without-anime)
out=$(run_setup_as "$D" HUB=1 ANIME=0 PTBR_SUBS=0 PLAYER=1 -- --yes --no-up)
expect_rc "player-without-anime: fails closed" "$out" 1
expect_contains "player-without-anime: names the ANIME requirement" "$out" "PLAYER=1 exige ANIME=1"
expect_no_file "player-without-anime: .env never written" "$D/stack/.env"

# --- 3. ANIME=1 PTBR_SUBS=1: overlay, token, events ephemeral -------------
D=$(new_case anime-ptbr)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=0 -- --yes --no-up)
expect_rc "anime-ptbr: setup succeeds with --no-up" "$out" 0
ENV_FILE="$D/stack/.env"
expect_file "anime-ptbr: .env written" "$ENV_FILE"
if [ -f "$ENV_FILE" ]; then
  COMPOSE_LINE="$(env_line "$ENV_FILE" COMPOSE_FILE)"
  case "$COMPOSE_LINE" in
    *docker-compose.translator.yml*) ok "anime-ptbr: translator overlay in COMPOSE_FILE" ;;
    *) fail "anime-ptbr: translator overlay missing from COMPOSE_FILE ($COMPOSE_LINE)" ;;
  esac
  case "$COMPOSE_LINE" in
    *docker-compose.anime.yml*) ok "anime-ptbr: anime overlay in COMPOSE_FILE" ;;
    *) fail "anime-ptbr: anime overlay missing from COMPOSE_FILE" ;;
  esac
  TOKEN="$(env_line "$ENV_FILE" TRANSLATION_JOB_TOKEN)"
  if printf '%s' "$TOKEN" | grep -Eq '^[0-9a-f]{48}$'; then
    ok "anime-ptbr: TRANSLATION_JOB_TOKEN generated (48 hex)"
  else
    fail "anime-ptbr: TRANSLATION_JOB_TOKEN missing or malformed (${#TOKEN} chars)"
  fi
  expect_contains "anime-ptbr: .env dump masks token" "$out" "TRANSLATION_JOB_TOKEN=<oculto>"
  if [ -n "$TOKEN" ]; then
    expect_absent "anime-ptbr: .env dump hides token value" "$out" "$TOKEN"
  else
    fail "anime-ptbr: cannot prove token is hidden (empty)"
  fi
  expect_env_has "anime-ptbr: callback URL recorded in .env" \
    "$ENV_FILE" "ANIDECK_CALLBACK_URL=http://anideck:8481/api/v1/events/translation-job"
  EVENTS="$D/stack/events.json"
  expect_file "anime-ptbr: events.json rendered" "$EVENTS"
  if [ -f "$EVENTS" ]; then
    if python3 - "$EVENTS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert "translator" not in d, "raw translator opt-in block leaked"
svc = (d.get("ephemeral_services") or [])[0]
assert svc["name"] == "translator"
assert svc["namespace"] == "anime2"
assert svc["containers"] == ["translator"], svc["containers"]
assert svc["target_url"] == "http://translator:8080"
assert svc["gate_port"] == 8091
assert svc["idle_after_seconds"] == 300
assert svc["wake_timeout_ms"] == 60000
assert svc["health_path"] == "/health"
assert "translator" not in [s.get("name") for s in d["topics"]["media.imported"]["subscribers"]]
assert d["topics"]["subtitle.status"]["subscribers"] == []
assert "translator" not in (d.get("producers") or {})
assert "TRANSLATION_JOB_TOKEN" not in json.dumps(d)
PY
    then ok "anime-ptbr: rendered events.json has ephemeral_services and no translator wiring"
    else fail "anime-ptbr: rendered events.json contract violated"; fi
  fi
  # Rerun without the token in the environment: the previous .env value is preserved,
  # never regenerated, and still masked in the dump.
  out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=0 -- --yes --no-up)
  expect_rc "anime-ptbr-rerun: setup succeeds with --no-up" "$out" 0
  if [ -f "$ENV_FILE" ]; then
    TOKEN_AFTER="$(env_line "$ENV_FILE" TRANSLATION_JOB_TOKEN)"
    if [ -n "$TOKEN" ] && [ "$TOKEN_AFTER" = "$TOKEN" ]; then
      ok "anime-ptbr-rerun: TRANSLATION_JOB_TOKEN preserved"
    else
      fail "anime-ptbr-rerun: TRANSLATION_JOB_TOKEN changed or lost"
    fi
    expect_contains "anime-ptbr-rerun: .env dump masks token" "$out" "TRANSLATION_JOB_TOKEN=<oculto>"
    if [ -n "$TOKEN" ]; then
      expect_absent "anime-ptbr-rerun: .env dump hides token value" "$out" "$TOKEN"
    fi
  else
    fail "anime-ptbr-rerun: .env missing"
  fi
else
  fail "anime-ptbr: cannot inspect .env (missing)"
fi

# --- 4. ANIME=1 PTBR_SUBS=0: translator overlay excluded ------------------
D=$(new_case anime-without-ptbr)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=0 PLAYER=0 -- --yes --no-up)
expect_rc "anime-without-ptbr: setup succeeds with --no-up" "$out" 0
if [ -f "$D/stack/.env" ]; then
  COMPOSE_LINE="$(env_line "$D/stack/.env" COMPOSE_FILE)"
  case "$COMPOSE_LINE" in
    *docker-compose.translator.yml*) fail "anime-without-ptbr: translator overlay unexpectedly included" ;;
    *) ok "anime-without-ptbr: translator overlay excluded" ;;
  esac
  expect_env_no_key "anime-without-ptbr: no token generated" "$D/stack/.env" "TRANSLATION_JOB_TOKEN"
  if [ -f "$D/stack/events.json" ] && python3 - "$D/stack/events.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert "ephemeral_services" not in d
assert "translator" not in d
PY
  then ok "anime-without-ptbr: events.json omits ephemeral_services"
  else fail "anime-without-ptbr: events.json unexpectedly declares ephemeral_services"; fi
else
  fail "anime-without-ptbr: .env missing"
fi

# --- 5. NAME_PREFIX flows to --translator-container and player URL --------
D=$(new_case prefixed-player)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=1 NAME_PREFIX=anime2- -- --yes --no-up)
expect_rc "prefixed-player: setup succeeds with --no-up" "$out" 0
if [ -f "$D/stack/events.json" ]; then
  if python3 - "$D/stack/events.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
svc = (d.get("ephemeral_services") or [])[0]
assert svc["containers"] == ["anime2-translator"], svc["containers"]
PY
  then ok "prefixed-player: translator container carries NAME_PREFIX"
  else fail "prefixed-player: translator container does not carry NAME_PREFIX"; fi
else
  fail "prefixed-player: events.json missing"
fi
if [ -f "$D/stack/.env" ]; then
  expect_env_has "prefixed-player: PLAYER_TRANSLATOR_URL points at AniDeck" \
    "$D/stack/.env" "PLAYER_TRANSLATOR_URL=http://anideck:8481/api/v1/translator"
  COMPOSE_LINE="$(env_line "$D/stack/.env" COMPOSE_FILE)"
  case "$COMPOSE_LINE" in
    *docker-compose.player.yml*) ok "prefixed-player: player overlay included" ;;
    *) fail "prefixed-player: player overlay missing" ;;
  esac
else
  fail "prefixed-player: .env missing"
fi

# --- 5b. named project derives the prefix before render -------------------
D=$(new_case named-project)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=0 COMPOSE_PROJECT_NAME=e2e -- --yes --no-up)
expect_rc "named-project: setup succeeds with --no-up" "$out" 0
if [ -f "$D/stack/events.json" ]; then
  if python3 - "$D/stack/events.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
svc = (d.get("ephemeral_services") or [])[0]
assert svc["containers"] == ["e2e-translator"], svc["containers"]
PY
  then ok "named-project: translator container derives COMPOSE_PROJECT_NAME prefix"
  else fail "named-project: translator container misses derived prefix"; fi
else
  fail "named-project: events.json missing"
fi
if [ -f "$D/stack/.env" ]; then
  expect_env_has "named-project: .env records derived NAME_PREFIX" \
    "$D/stack/.env" "NAME_PREFIX=e2e-"
else
  fail "named-project: .env missing"
fi

# --- 5c. legacy PLAYER_TRANSLATOR_URL in .env is migrated -----------------
D=$(new_case legacy-player-url)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=1 -- --yes --no-up)
expect_rc "legacy-player-url: initial setup succeeds" "$out" 0
if [ -f "$D/stack/.env" ]; then
  sed -i 's|^PLAYER_TRANSLATOR_URL=.*|PLAYER_TRANSLATOR_URL=http://translator:8080|' "$D/stack/.env"
  out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=1 -- --yes --no-up)
  expect_rc "legacy-player-url: rerun succeeds" "$out" 0
  expect_env_has "legacy-player-url: .env migrated to AniDeck" \
    "$D/stack/.env" "PLAYER_TRANSLATOR_URL=http://anideck:8481/api/v1/translator"
  expect_contains "legacy-player-url: rerun warns about migration" "$out" "PLAYER_TRANSLATOR_URL legado"
  if grep -qxF "PLAYER_TRANSLATOR_URL=http://translator:8080" "$D/stack/.env"; then
    fail "legacy-player-url: legacy URL still present in .env"
  else
    ok "legacy-player-url: legacy URL removed from .env"
  fi
else
  fail "legacy-player-url: .env missing"
fi

# --- 5d. custom PLAYER_TRANSLATOR_URL is preserved on rerun ---------------
D=$(new_case custom-player-url)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=1 PLAYER_TRANSLATOR_URL=http://custom:1234 -- --yes --no-up)
expect_rc "custom-player-url: initial setup succeeds" "$out" 0
if [ -f "$D/stack/.env" ]; then
  expect_env_has "custom-player-url: custom value stored" \
    "$D/stack/.env" "PLAYER_TRANSLATOR_URL=http://custom:1234"
  out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=1 -- --yes --no-up)
  expect_rc "custom-player-url: rerun succeeds" "$out" 0
  expect_env_has "custom-player-url: custom value preserved on rerun" \
    "$D/stack/.env" "PLAYER_TRANSLATOR_URL=http://custom:1234"
else
  fail "custom-player-url: .env missing"
fi

# --- 5e. setup never builds/ups the translator; local up skips it ---------
D=$(new_case translator-local-up)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=0 STACK=headless -- --yes)
expect_rc "translator-local-up: setup succeeds" "$out" 0
DLOG="$D/docker-argv.log"
if grep -Eq -- '--build' "$DLOG"; then
  fail "translator-local-up: setup invoked --build: $(grep -E -- '--build' "$DLOG" | head -1)"
else
  ok "translator-local-up: setup never passes --build"
fi
if awk '{for(i=1;i<=NF;i++) if($i=="up"){for(j=i+1;j<=NF;j++) if($j=="translator") bad=1}} END{exit bad?0:1}' "$DLOG"; then
  fail "translator-local-up: setup ups translator: $(grep -E ' up ' "$DLOG" | head -1)"
else
  ok "translator-local-up: no compose up targets translator"
fi
UP_LINE="$(grep -E ' up -d --remove-orphans ' "$DLOG" | head -1)"
UP_TAIL="$(printf '%s\n' "$UP_LINE" | sed 's/.* up -d --remove-orphans //')"
if printf '%s\n' "$UP_LINE" | grep -q ' up -d --remove-orphans ' \
   && printf '%s\n' "$UP_TAIL" | grep -qw 'anideck' \
   && ! printf '%s\n' "$UP_TAIL" | grep -qw 'translator'; then
  ok "translator-local-up: generic up passes explicit services without translator"
else
  fail "translator-local-up: generic up missing explicit services or targets translator ($UP_LINE)"
fi
expect_contains "translator-local-up: hint points to translator-release pipeline" "$out" "translator-release"

# --- 5f. DO_UP=external never ups/builds translator either ----------------
D=$(new_case translator-up-external)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=0 STACK=headless -- --yes --up-external)
expect_rc "translator-up-external: setup succeeds" "$out" 0
DLOG="$D/docker-argv.log"
if grep -Eq ' up ' "$DLOG"; then
  fail "translator-up-external: external setup invoked compose up: $(grep -E ' up ' "$DLOG" | head -1)"
else
  ok "translator-up-external: external setup never invokes compose up"
fi
if grep -Eq -- '--build' "$DLOG"; then
  fail "translator-up-external: external setup invoked --build: $(grep -E -- '--build' "$DLOG" | head -1)"
else
  ok "translator-up-external: external setup never passes --build"
fi
expect_contains "translator-up-external: hint points to translator-release pipeline" "$out" "translator-release"

# --- 5g. DEPLOY_AUTO=1 default PIPELINE_FLAVORS includes translator-release
D=$(new_case deploy-auto-translator-release)
out=$(run_setup_as "$D" HUB=1 ANIME=1 PTBR_SUBS=1 PLAYER=0 DEPLOY_AUTO=1 -- --yes --no-up)
expect_rc "deploy-auto: setup succeeds with --no-up" "$out" 0
if [ -f "$D/stack/events.json" ] && python3 - "$D/stack/events.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
slugs = [p.get("slug") for p in d.get("pipelines", [])]
assert "translator-release" in slugs, slugs
PY
then
  ok "deploy-auto: rendered pipelines include translator-release"
else
  fail "deploy-auto: rendered pipelines miss translator-release"
fi
if [ -f "$D/stack/.env" ]; then
  FLAVORS="$(env_line "$D/stack/.env" PIPELINE_FLAVORS)"
  case ",$FLAVORS," in
    *,translator-release,*) ok "deploy-auto: .env PIPELINE_FLAVORS contains translator-release" ;;
    *) fail "deploy-auto: .env PIPELINE_FLAVORS missing translator-release ($FLAVORS)" ;;
  esac
else
  fail "deploy-auto: .env missing"
fi

# --- 6. docker-compose.player.yml rendered contract -----------------------
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  if MEDIA_DIR=/tmp/animes DOWNLOAD_DIR=/tmp/downloads \
    docker compose -f "$REPO/docker-compose.yml" -f "$REPO/docker-compose.player.yml" \
      config >"$STATE/player.yml" 2>"$STATE/player.err"; then
    ok "player compose config sai 0"
    if python3 - "$STATE/player.yml" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
svc = cfg["services"]["player"]
env = svc.get("environment") or {}
if isinstance(env, list):
    env = dict(str(i).split("=", 1) for i in env if "=" in str(i))
assert env.get("TRANSLATOR_URL") == "http://anideck:8481/api/v1/translator", env.get("TRANSLATOR_URL")
dep = svc.get("depends_on") or {}
assert "translator" not in dep, dep
assert "transmission" in dep, dep
PY
    then ok "player compose: TRANSLATOR_URL via AniDeck and no translator dependency"
    else fail "player compose: TRANSLATOR_URL/depends_on contract violated"; fi
    if MEDIA_DIR=/tmp/animes DOWNLOAD_DIR=/tmp/downloads \
      PLAYER_TRANSLATOR_URL=http://custom:1234 \
      docker compose -f "$REPO/docker-compose.yml" -f "$REPO/docker-compose.player.yml" \
        config 2>/dev/null | python3 -c '
import sys, yaml
cfg = yaml.safe_load(sys.stdin)
env = cfg["services"]["player"].get("environment") or {}
if isinstance(env, list):
    env = dict(str(i).split("=", 1) for i in env if "=" in str(i))
sys.exit(0 if env.get("TRANSLATOR_URL") == "http://custom:1234" else 1)
'; then
      ok "player compose: PLAYER_TRANSLATOR_URL overrides the default"
    else
      fail "player compose: PLAYER_TRANSLATOR_URL override ignored"
    fi
  else
    fail "player compose config failed: $(head -3 "$STATE/player.err" | tr '\n' ' ')"
  fi
else
  PLAYER_CFG=$(cat "$REPO/docker-compose.player.yml")
  if printf '%s\n' "$PLAYER_CFG" | grep -qF 'TRANSLATOR_URL=${PLAYER_TRANSLATOR_URL:-http://anideck:8481/api/v1/translator}'; then
    ok "player compose (structural): TRANSLATOR_URL via AniDeck"
  else
    fail "player compose (structural): TRANSLATOR_URL default missing"
  fi
  if printf '%s\n' "$PLAYER_CFG" | grep -Eq '^[[:space:]]+translator:[[:space:]]*$'; then
    fail "player compose (structural): translator still in depends_on"
  else
    ok "player compose (structural): no translator dependency"
  fi
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
