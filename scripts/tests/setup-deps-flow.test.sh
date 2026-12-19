#!/usr/bin/env bash
# ============================================================
# setup-deps-flow.test.sh — wiring of ensure_dependencies into setup.sh.
#
# Task 1 proved the preflight itself. This test proves the FLOW:
#   1. static: the call sites sit between the flavor detection and the .env
#      write, and the Docker recheck sits after .env and before `compose up`;
#   2. dynamic: setup.sh really runs the preflight before writing .env and the
#      recheck before the up, measured by stub markers in an isolated copy;
#   3. fail-closed: a dependency that is still missing after the install
#      attempt (or without consent in --yes) aborts before .env and before up.
#
# The isolated copy runs with a restricted PATH: docker/jq/curl/sudo are stubs,
# so the host's real binaries cannot mask a case. sed/mv wrappers log the flow
# events (SETUP_OS_RELEASE read = preflight; `mv .env.tmp .env` = env write).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
SETUP="$REPO/setup.sh"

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

STATE=$(mktemp -d "${TMPDIR:-/tmp}/setup-deps-flow-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# --- static wiring: markers and their order inside setup.sh ---------------
line_of() { # line_of <literal> — first matching line, empty when absent
  grep -nF -- "$1" "$SETUP" | head -1 | cut -d: -f1 || true
}

expect_before() { # expect_before <desc> <first> <then> [<limit>]
  local a="$2" b="$3" limit="${4:-}"
  if [ -z "$a" ] || [ -z "$b" ]; then
    fail "$1 (missing marker: first='$a' then='$b')"
  elif [ "$a" -lt "$b" ] && { [ -z "$limit" ] || [ "$a" -le "$limit" ]; }; then
    ok "$1"
  else
    fail "$1 ('$a' is not before '$b')"
  fi
}

expect_marker_once() { # expect_marker_once <desc> <literal>
  local n
  n=$(grep -cF -- "$2" "$SETUP" || true)
  if [ "$n" = "1" ]; then
    ok "$1"
  else
    fail "$1 (found $n occurrence(s))"
  fi
}

extract_block() { # extract_block <name>
  sed -n "/^# >>> $1 >>>$/,/^# <<< $1 <<<$/p" "$SETUP"
}
DEPS_BLOCK=$(extract_block setup-deps)
RECHECK_BLOCK=$(extract_block setup-deps-recheck)
if [ -n "$DEPS_BLOCK" ] && [ -n "$RECHECK_BLOCK" ]; then
  printf '%s\n%s\n' "$DEPS_BLOCK" "$RECHECK_BLOCK" >"$STATE/recheck-block.sh"
  ok "setup.sh exposes the setup-deps and recheck blocks"
else
  : >"$STATE/recheck-block.sh"
  fail "setup.sh exposes the setup-deps and recheck blocks"
fi

FLAVOR=$(line_of '# --- 4. Media server: plex (default) ou jellyfin (sem claim/conta) ---')
CHECK_MARK=$(line_of '# >>> setup-deps-check >>>')
ENV_SECTION=$(line_of '# --- 5. Gera .env ---')
ENV_HEREDOC=$(line_of 'cat > .env.tmp <<EOF')
ENV_MV=$(line_of 'mv .env.tmp .env')
RECHECK_MARK=$(line_of '# >>> setup-deps-recheck >>>')
UP=$(line_of 'docker compose $COMPOSE_F up -d --remove-orphans')

expect_marker_once "setup.sh has one preflight call site" '# >>> setup-deps-check >>>'
expect_marker_once "setup.sh has one docker recheck call site" '# >>> setup-deps-recheck >>>'
expect_before "preflight runs after flavor detection" "$FLAVOR" "$CHECK_MARK"
expect_before "preflight runs before the .env section" "$CHECK_MARK" "$ENV_SECTION"
expect_before "preflight runs before the .env heredoc" "$CHECK_MARK" "$ENV_HEREDOC"
expect_before "recheck runs after .env is written" "$ENV_MV" "$RECHECK_MARK"
expect_before "recheck runs before compose up" "$RECHECK_MARK" "$UP"

# The old sparse `command -v docker` + exit 1 must be gone; the recheck block
# is the only place that guards the up now.
if [ -n "$RECHECK_MARK" ] && sed -n "${RECHECK_MARK},$((RECHECK_MARK + 4))p" "$SETUP" | grep -qF 'ensure_dependencies docker'; then
  ok "recheck uses ensure_dependencies for Docker only"
else
  fail "recheck uses ensure_dependencies for Docker only"
fi

# --- isolated copy: setup.sh runs without touching this worktree ----------
copy_repo() { # copy_repo <dest>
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
REAL_SED=$(command -v sed)
REAL_MV=$(command -v mv)
for util in bash env sed tr head cut awk grep id ip dirname basename mkdir cp mv \
  rm chmod chown date uname hostname readlink realpath find wc cat sleep sort \
  stat install nproc mktemp ls python3; do
  src=$(command -v "$util" 2>/dev/null || true)
  [ -n "$src" ] && ln -sf "$src" "$SYSBIN/$util"
done

new_case() { # new_case <name> — prints the case dir with stubs + fake os-release
  local d="$STATE/$1"
  mkdir -p "$d/bin"
  printf 'ID=cachyos\nID_LIKE=arch\n' >"$d/os-release"
  : >"$d/stdin"
  : >"$d/events.log"
  : >"$d/sudo.log"

  cat >"$d/bin/sed" <<SH
#!/bin/bash
for a in "\$@"; do
  if [ -n "\${SETUP_OS_RELEASE:-}" ] && [ "\$a" = "\$SETUP_OS_RELEASE" ]; then
    printf 'event=preflight\n' >>"\${FLOW_EVENT_LOG:?}"
  fi
done
exec "$REAL_SED" "\$@"
SH

  cat >"$d/bin/mv" <<SH
#!/bin/bash
if [ "\$#" -eq 2 ] && [ "\$1" = ".env.tmp" ] && [ "\$2" = ".env" ]; then
  printf 'event=env-write\n' >>"\${FLOW_EVENT_LOG:?}"
fi
exec "$REAL_MV" "\$@"
SH

  cat >"$d/bin/docker" <<'SH'
#!/bin/bash
if [ "${1:-}" = compose ] && [ "${2:-}" = version ]; then
  [ -f "${FLOW_COMPOSE_MARK:-/nonexistent}" ] || exit 1
  exit 0
fi
case " $* " in
  *" up "*)
    printf 'event=up\n' >>"${FLOW_EVENT_LOG:?}"
    exit 1
    ;;
esac
exit 0
SH

  cat >"$d/bin/sudo" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"${FLOW_SUDO_LOG:?}"
exit 0
SH

  chmod +x "$d/bin/sed" "$d/bin/mv" "$d/bin/docker" "$d/bin/sudo"
  printf '#!/bin/bash\nexit 0\n' >"$d/bin/jq"
  printf '#!/bin/bash\nexit 0\n' >"$d/bin/curl"
  chmod +x "$d/bin/jq" "$d/bin/curl"
  : >"$d/compose-ok"
  printf '%s' "$d"
}

run_setup() { # run_setup <case-dir> <args...> — stdout+rc; stdin from <case>/stdin
  local dir="$1"
  shift
  local root="$dir/stack" out rc=0
  copy_repo "$root"
  if out="$(
    cd "$root"
    PATH="$dir/bin:$SYSBIN" \
      SETUP_OS_RELEASE="$dir/os-release" \
      FLOW_EVENT_LOG="$dir/events.log" \
      FLOW_SUDO_LOG="$dir/sudo.log" \
      FLOW_COMPOSE_MARK="$dir/compose-ok" \
      MEDIA_DIR="$root/animes" \
      DOWNLOAD_DIR="$root/downloads" \
      STACK=plex HUB=0 ANIME=0 PTBR_SUBS=0 PLAYER=0 DNS=0 PROXY=0 \
      VPN=none DEPLOY_REGISTRY_USER= DEPLOY_REGISTRY_TOKEN= \
      bash ./setup.sh "$@" 2>&1 <"$dir/stdin"
  )"; then
    rc=0
  else
    rc=$?
  fi
  printf 'rc=%s\n%s\n' "$rc" "$out"
}

run_setup_as() { # run_setup_as <case-dir> <extra-env...> -- <args...>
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
  if out="$(
    cd "$root"
    env -u PIPELINE_PACKAGE_GPG_KEY_B64 -u PIPELINE_PACKAGE_GPG_PASSPHRASE \
      -u PIPELINE_PACKAGE_APK_KEY_B64 -u PIPELINE_PACKAGE_APK_PASSPHRASE \
      PATH="$dir/bin:$SYSBIN" \
      SETUP_OS_RELEASE="$dir/os-release" \
      FLOW_EVENT_LOG="$dir/events.log" \
      FLOW_SUDO_LOG="$dir/sudo.log" \
      FLOW_COMPOSE_MARK="$dir/compose-ok" \
      MEDIA_DIR="$root/animes" \
      DOWNLOAD_DIR="$root/downloads" \
      STACK=plex HUB=0 ANIME=0 PTBR_SUBS=0 PLAYER=0 DNS=0 PROXY=0 \
      VPN=none DEPLOY_REGISTRY_USER= DEPLOY_REGISTRY_TOKEN= \
      "${extra[@]}" \
      bash ./setup.sh "$@" 2>&1 <"$dir/stdin"
  )"; then
    rc=0
  else
    rc=$?
  fi
  printf 'rc=%s\n%s\n' "$rc" "$out"
}

field() { # field <output> <name>
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1
}
expect_rc() { # expect_rc <desc> <output> <wanted>
  local got
  got="$(field "$2" rc)"
  if [ "$got" = "$3" ]; then
    ok "$1: exit $3"
  else
    fail "$1: exit '$got' (wanted '$3')"
  fi
}
expect_contains() { # expect_contains <desc> <text> <needle>
  if printf '%s\n' "$2" | grep -qF -- "$3"; then
    ok "$1"
  else
    fail "$1 (missing: $3)"
  fi
}
expect_absent() { # expect_absent <desc> <text> <needle>
  if printf '%s\n' "$2" | grep -qF -- "$3"; then
    fail "$1 (unexpected: $3)"
  else
    ok "$1"
  fi
}
expect_file() { # expect_file <desc> <path>
  if [ -f "$2" ]; then
    ok "$1"
  else
    fail "$1 (missing: $2)"
  fi
}
expect_no_file() { # expect_no_file <desc> <path>
  if [ -e "$2" ]; then
    fail "$1 (unexpected: $2)"
  else
    ok "$1"
  fi
}
collapsed_events() { # collapsed_events <case> — consecutive duplicates merged
  awk 'NR == 1 || $0 != prev { print } { prev = $0 }' "$1/events.log"
}
expect_sequence() { # expect_sequence <desc> <case> <event>...
  local desc="$1" dir="$2" want got
  shift 2
  want="$(printf 'event=%s\n' "$@")"
  got="$(collapsed_events "$dir")"
  if [ "$got" = "$want" ]; then
    ok "$desc"
  else
    fail "$desc (got: $(printf '%s' "${got:-<empty>}" | tr '\n' ' '))"
  fi
}

# --- success path: preflight, .env, recheck, up, in that order ------------
D=$(new_case success)
out=$(run_setup "$D" --yes)
expect_rc "success: aborts at the stubbed up" "$out" 1
expect_file "success: .env was written" "$D/stack/.env"
expect_contains "success: preflight reports the deps" "$out" "deps: Docker ok"
expect_contains "success: recheck reports Docker green" "$out" "deps: Docker ok"
expect_sequence "success: flow is preflight -> .env -> recheck -> up" "$D" preflight env-write preflight up

# --- missing dep in --yes: fail closed before .env and before up ----------
D=$(new_case autoyes-missing-jq)
rm -f "$D/bin/jq"
out=$(run_setup "$D" --yes)
expect_rc "autoyes-missing-jq: exits 1" "$out" 1
expect_contains "autoyes-missing-jq: names the missing dep" "$out" "falta jq"
expect_contains "autoyes-missing-jq: explains the refusal" "$out" "AUTOYES=1 nao instala sem aceite"
expect_no_file "autoyes-missing-jq: .env is never written" "$D/stack/.env"
expect_absent "autoyes-missing-jq: never reaches up" "$(cat "$D/events.log")" "event=up"
expect_absent "autoyes-missing-jq: no install without consent" "$(cat "$D/sudo.log")" "pacman"
expect_sequence "autoyes-missing-jq: stops right after the preflight" "$D" preflight

# --- accepted install that delivers nothing: stop before .env/up ----------
D=$(new_case install-no-delivery)
rm -f "$D/bin/jq"
printf 's\n' >"$D/stdin"
out=$(run_setup "$D")
expect_rc "install-no-delivery: exits 1" "$out" 1
expect_contains "install-no-delivery: the install ran" "$(cat "$D/sudo.log")" "-n pacman -S --noconfirm jq"
expect_contains "install-no-delivery: fails after the recheck" "$out" "ainda ausente depois da instalacao"
expect_no_file "install-no-delivery: .env is never written" "$D/stack/.env"
expect_no_file "install-no-delivery: .env.tmp is never left behind" "$D/stack/.env.tmp"
expect_absent "install-no-delivery: never reaches up" "$(cat "$D/events.log")" "event=up"
expect_absent "install-no-delivery: .env write event is absent" "$(cat "$D/events.log")" "event=env-write"
expect_sequence "install-no-delivery: stops right after the preflight" "$D" preflight

# --- recheck in a fresh shell: missing Docker fails closed, up never runs --
D=$(new_case recheck-missing-docker)
rm -f "$D/bin/docker"
out="$(
  cd "$STATE"
  PATH="$D/bin:$SYSBIN" \
    SETUP_OS_RELEASE="$D/os-release" \
    FLOW_EVENT_LOG="$D/events.log" \
    FLOW_SUDO_LOG="$D/sudo.log" \
    AUTOYES=1 \
    bash -c '
      # shellcheck disable=SC1090
      source "$1"
      ensure_dependencies docker
      printf "event=after-recheck\n"
    ' _ "$STATE/recheck-block.sh" 2>&1
)" && rc=0 || rc=$?
if [ "$rc" = "1" ]; then
  ok "recheck-missing-docker: exits 1"
else
  fail "recheck-missing-docker: exits '$rc' (wanted 1)"
fi
expect_contains "recheck-missing-docker: recheck names Docker" "$out" "falta Docker"
expect_contains "recheck-missing-docker: fails closed" "$out" "AUTOYES=1 nao instala"
expect_absent "recheck-missing-docker: never proceeds to the up" "$out" "event=after-recheck"

# --- package signing secrets: written, masked, and preserved on rerun -----
D=$(new_case pkg-signing-env)
out=$(run_setup_as "$D" \
  PIPELINE_PACKAGE_GPG_KEY_B64=s3cr3t-gpg-b64-a \
  PIPELINE_PACKAGE_GPG_PASSPHRASE=s3cr3t-gpg-pass-b \
  PIPELINE_PACKAGE_APK_KEY_B64=s3cr3t-apk-b64-c \
  PIPELINE_PACKAGE_APK_PASSPHRASE=s3cr3t-apk-pass-d \
  -- --yes)
expect_rc "pkg-signing-env: aborts at stubbed up" "$out" 1
ENV_FILE="$D/stack/.env"
expect_file "pkg-signing-env: .env written" "$ENV_FILE"
ENV_PAIRS=(
  "PIPELINE_PACKAGE_GPG_KEY_B64=s3cr3t-gpg-b64-a"
  "PIPELINE_PACKAGE_GPG_PASSPHRASE=s3cr3t-gpg-pass-b"
  "PIPELINE_PACKAGE_APK_KEY_B64=s3cr3t-apk-b64-c"
  "PIPELINE_PACKAGE_APK_PASSPHRASE=s3cr3t-apk-pass-d"
)
for pair in "${ENV_PAIRS[@]}"; do
  var="${pair%%=*}"
  val="${pair#*=}"
  expect_contains "pkg-signing-env: .env stores $var" "$(cat "$ENV_FILE")" "$pair"
  expect_contains "pkg-signing-env: dump masks $var" "$out" "$var=<oculto>"
  expect_absent "pkg-signing-env: dump hides $var value" "$out" "$val"
done

out=$(run_setup_as "$D" -- --yes)
expect_rc "pkg-signing-env-rerun: aborts at stubbed up" "$out" 1
for pair in "${ENV_PAIRS[@]}"; do
  var="${pair%%=*}"
  val="${pair#*=}"
  expect_contains "pkg-signing-env-rerun: preserves $var from previous .env" "$(cat "$ENV_FILE")" "$pair"
  expect_contains "pkg-signing-env-rerun: dump masks $var" "$out" "$var=<oculto>"
  expect_absent "pkg-signing-env-rerun: dump hides $var value" "$out" "$val"
done

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
