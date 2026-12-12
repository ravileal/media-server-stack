#!/usr/bin/env bash
# ============================================================
# setup-deps.test.sh — contract of DEPS/ensure_dependencies in setup.sh.
#
# setup.sh installs host prerequisites (docker + compose plugin, jq, curl)
# before writing .env. This test extracts the `# >>> setup-deps >>>` block
# (ask() + the dependency preflight) and sources it in a subshell with a
# stubbed PATH:
#   presence   real `command -v` against a per-case bin dir
#   sudo       stub that logs argv, can fail, and can materialize the
#              installed binary / the compose marker
#   stdin      piped answers for ask() and the manual confirmation
#
# Cases: accept, refuse, no mapped installer, install failure, AUTOYES=1,
#        debian mapping, compose plugin check, install that does not deliver.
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

STATE=$(mktemp -d "${TMPDIR:-/tmp}/setup-deps-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# Minimal PATH for the sourced preflight: only the tools dep_detect_manager and
# the stubs need. Never `/usr/bin`, where real jq/curl/docker would mask a case.
SYSBIN="$STATE/sysbin"
mkdir -p "$SYSBIN"
for util in sed tr head uname chmod; do
  ln -s "$(command -v "$util")" "$SYSBIN/$util"
done

BLOCK_FILE="$STATE/setup-deps.sh"
BLOCK="$(sed -n '/^# >>> setup-deps >>>$/,/^# <<< setup-deps <<<$/p' "$SETUP")"
if [ -n "$BLOCK" ]; then
  printf '%s\n' "$BLOCK" >"$BLOCK_FILE"
  ok "setup.sh has the setup-deps markers"
else
  : >"$BLOCK_FILE"
  fail "setup.sh has the setup-deps markers"
fi

tool() { # tool <dir> <name> — writes an executable stub into <dir>/bin
  local dir="$1" name="$2"
  case "$name" in
    docker)
      cat >"$dir/bin/docker" <<'SH'
#!/bin/bash
if [ "${1:-}" = compose ] && [ "${2:-}" = version ]; then
  [ -f "${STUB_COMPOSE_MARK:-/nonexistent}" ] || exit 1
  exit 0
fi
exit 0
SH
      ;;
    sudo)
      cat >"$dir/bin/sudo" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"${STUB_SUDO_LOG:?}"
[ "${STUB_SUDO_RC:-0}" -eq 0 ] || exit "${STUB_SUDO_RC:-0}"
if [ -n "${STUB_INSTALL_BIN:-}" ] && [ -n "${STUB_BIN_DIR:-}" ]; then
  printf '#!/bin/bash\nexit 0\n' >"$STUB_BIN_DIR/${STUB_INSTALL_BIN}"
  chmod +x "$STUB_BIN_DIR/${STUB_INSTALL_BIN}"
fi
if [ -n "${STUB_AFTER:-}" ]; then : >"$STUB_AFTER"; fi
exit 0
SH
      ;;
    *)
      printf '#!/bin/bash\nexit 0\n' >"$dir/bin/$name"
      ;;
  esac
  chmod +x "$dir/bin/$name"
}

new_case() { # new_case <name> — prints the case dir; compose marker starts green
  local d="$STATE/$1"
  mkdir -p "$d/bin" "$d/state"
  : >"$d/state/compose-ok"
  printf '%s' "$d"
}

run_ensure() { # run_ensure <dir> <os-release-body> <stdin> <ENV=VAL>...
  local dir="$1" osrel="$2" input="$3"
  shift 3
  printf '%s\n' "$osrel" >"$dir/os-release"
  local out rc=0
  if out="$(
    set -euo pipefail
    cd "$dir"
    for assignment in "$@"; do export "$assignment"; done
    export AUTOYES="${AUTOYES:-0}"
    export PATH="$dir/bin:$SYSBIN"
    export SETUP_OS_RELEASE="$dir/os-release"
    export STUB_SUDO_LOG="$dir/sudo.log"
    export STUB_COMPOSE_MARK="$dir/state/compose-ok"
    export STUB_BIN_DIR="$dir/bin"
    # shellcheck disable=SC1090
    source "$BLOCK_FILE"
    printf '%s' "$input" | ensure_dependencies 2>&1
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
  if [ -x "$2" ]; then
    ok "$1"
  else
    fail "$1 (missing executable: $2)"
  fi
}

expect_no_sudo() { # expect_no_sudo <desc> <dir>
  if [ -s "$2/sudo.log" ]; then
    fail "$1 (sudo was called: $(tr '\n' ';' <"$2/sudo.log"))"
  else
    ok "$1"
  fi
}

ARCH='ID=cachyos
ID_LIKE=arch'
UBUNTU='ID=ubuntu
ID_LIKE=debian'
UNKNOWN='ID=void
ID_LIKE='

# --- accept: missing jq, user says yes, pacman delivers it -----------------
D=$(new_case accept-jq)
for t in docker docker-compose curl sudo; do tool "$D" "$t"; done
out="$(run_ensure "$D" "$ARCH" $'s\n' STUB_INSTALL_BIN=jq)"
expect_rc "accept: exits 0" "$out" 0
expect_contains "accept: missing jq is detected" "$out" "falta jq"
expect_absent "accept: no manual fallback when accepted" "$out" "instale manualmente"
expect_contains "accept: installs with sudo -n pacman" "$(cat "$D/sudo.log")" "-n pacman -S --noconfirm jq"
expect_file "accept: jq present after recheck" "$D/bin/jq"
expect_contains "accept: recheck reports green" "$out" "deps: jq ok"

# --- refuse: user declines, no sudo, fail-closed ---------------------------
D=$(new_case refuse-jq)
for t in docker docker-compose curl sudo; do tool "$D" "$t"; done
out="$(run_ensure "$D" "$ARCH" $'n\nn\n')"
expect_rc "refuse: exits 1" "$out" 1
expect_no_sudo "refuse: never calls sudo" "$D"
expect_contains "refuse: prints the manual command" "$out" "instale manualmente: sudo pacman -S --noconfirm jq"
expect_contains "refuse: fails closed" "$out" "continua ausente"
expect_absent "refuse: does not report jq green" "$out" "deps: jq ok"

# --- no mapped installer: instruct and wait, then fail-closed --------------
D=$(new_case no-installer)
for t in docker docker-compose curl sudo; do tool "$D" "$t"; done
out="$(run_ensure "$D" "$UNKNOWN" $'s\n')"
expect_rc "no-installer: exits 1" "$out" 1
expect_no_sudo "no-installer: never calls sudo" "$D"
expect_contains "no-installer: prints a manual command" "$out" "instale manualmente:"
expect_absent "no-installer: does not report jq green" "$out" "deps: jq ok"

# --- install failure: stop with exit 1, do not check remaining deps --------
D=$(new_case install-fail)
for t in docker docker-compose curl sudo; do tool "$D" "$t"; done
out="$(run_ensure "$D" "$ARCH" $'s\n' STUB_SUDO_RC=1)"
expect_rc "install-fail: exits 1" "$out" 1
expect_contains "install-fail: names the failure" "$out" "falha ao instalar jq"
expect_contains "install-fail: sudo ran once" "$(cat "$D/sudo.log")" "pacman -S --noconfirm jq"
expect_absent "install-fail: stops before curl" "$out" "deps: curl ok"

# --- AUTOYES=1: default is "no install", never sudo ------------------------
D=$(new_case autoyes)
for t in docker docker-compose curl sudo; do tool "$D" "$t"; done
out="$(run_ensure "$D" "$ARCH" $'s\n' AUTOYES=1)"
expect_rc "autoyes: exits 1" "$out" 1
expect_no_sudo "autoyes: never installs without explicit consent" "$D"
expect_contains "autoyes: explains the refusal" "$out" "AUTOYES=1 nao instala sem aceite"
expect_absent "autoyes: does not report jq green" "$out" "deps: jq ok"

# --- debian mapping: apt-get update + install ------------------------------
D=$(new_case debian-curl)
for t in docker docker-compose jq sudo; do tool "$D" "$t"; done
out="$(run_ensure "$D" "$UBUNTU" $'s\n' STUB_INSTALL_BIN=curl)"
expect_rc "debian: exits 0" "$out" 0
expect_contains "debian: apt-get update runs" "$(cat "$D/sudo.log")" "-n apt-get update"
expect_contains "debian: apt-get install runs" "$(cat "$D/sudo.log")" "-n apt-get install -y curl"
expect_file "debian: curl present after recheck" "$D/bin/curl"

# --- compose check uses `docker compose version`, not `command -v` ---------
D=$(new_case compose-plugin)
for t in docker jq curl sudo; do tool "$D" "$t"; done
rm -f "$D/state/compose-ok"
out="$(run_ensure "$D" "$ARCH" $'s\n' STUB_INSTALL_BIN=docker-compose STUB_AFTER="$D/state/compose-ok")"
expect_rc "compose: exits 0" "$out" 0
expect_contains "compose: detects the plugin as missing" "$out" "falta Docker Compose plugin"
expect_contains "compose: installs the arch package" "$(cat "$D/sudo.log")" "-n pacman -S --noconfirm docker-compose"
expect_contains "compose: recheck reports green" "$out" "deps: Docker Compose plugin ok"

# --- install "succeeds" but delivers nothing: fail-closed -------------------
D=$(new_case no-delivery)
for t in docker docker-compose curl sudo; do tool "$D" "$t"; done
out="$(run_ensure "$D" "$ARCH" $'s\n')"
expect_rc "no-delivery: exits 1" "$out" 1
expect_contains "no-delivery: sudo ran" "$(cat "$D/sudo.log")" "pacman -S --noconfirm jq"
expect_contains "no-delivery: fails after the recheck" "$out" "ainda ausente depois da instalacao"
expect_absent "no-delivery: does not report jq green" "$out" "deps: jq ok"

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
