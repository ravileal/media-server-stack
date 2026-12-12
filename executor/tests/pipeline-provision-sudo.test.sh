#!/usr/bin/env bash
# Contract of the sudo pre-auth in pipeline-provision-stack.sh:
#   TTY       — one native `sudo -v` at the start, a keepalive renewing the
#               timestamp every PIPELINE_SUDO_KEEPALIVE_SECONDS (default 60)
#               until the script ends (killed by the EXIT trap), and
#               dep_install keeps using `sudo -n` over the cached credential.
#   no TTY    — no prompt at all: fail-fast `sudo -n`, current behaviour.
#   sudo -v fails — abort before anything is installed, naming the failure.
# The setup-deps block is sourced with a stub sudo logging argv. The TTY
# cases run the driver under a real pty (`script`), so [ -t 0 ] is true.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-provision-stack.sh"
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
expect() { # expect <desc> <condition...>
  local desc="$1"; shift
  if "$@"; then ok "$desc"; else fail "$desc"; fi
}
count_exact() { # count_exact <file> <line>
  [ -f "$1" ] && grep -cxF -- "$2" "$1" || true
}

[ -f "$SCRIPT" ] || { printf 'FAIL - %s missing\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-provision-sudo-test.XXXXXX")
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin"

cat >"$STATE/bin/sudo" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"${STUB_SUDO_LOG:?}"
if [ "${1:-}" = "-v" ] && [ "${STUB_SUDO_V_FAIL:-0}" = "1" ]; then
  echo "stub sudo: -v refused" >&2
  exit 1
fi
exit 0
SH
chmod +x "$STATE/bin/sudo"

BLOCK_FILE="$STATE/setup-deps.sh"
sed -n '/^# >>> setup-deps >>>$/,/^# <<< setup-deps <<<$/p' "$SCRIPT" >"$BLOCK_FILE"
if [ -s "$BLOCK_FILE" ]; then
  ok "pipeline-provision-stack.sh exposes the setup-deps block"
else
  fail "pipeline-provision-stack.sh exposes the setup-deps block"
fi

# Static simplification: the old per-call TTY gate is gone; dep_install and
# ufw are plain `sudo -n` over the pre-authenticated cache.
expect "no sudo_tty_allowed gate left" \
  bash -c '! grep -q sudo_tty_allowed "$1"' _ "$SCRIPT"
expect "ufw runs sudo -n ufw status" \
  grep -qF 'sudo -n ufw status' "$SCRIPT"
expect "no _sudo_flags plumbing left" \
  bash -c '! grep -q _sudo_flags "$1"' _ "$SCRIPT"

write_driver() { # write_driver <path> <sleep-seconds>
  cat >"$1" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export AUTOYES=1
export PATH="$STATE/bin:\$PATH"
export STUB_SUDO_LOG="$STATE/sudo.log"
export PIPELINE_SUDO_KEEPALIVE_SECONDS=1
# shellcheck disable=SC1090
source "$BLOCK_FILE"
printf '%s' "\${_SUDO_KEEPALIVE_PID:-}" >"$STATE/keepalive.pid"
sleep "$2"
dep_install pacman jq
echo DRIVER_OK
EOF
}

reset_log() {
  : >"$STATE/sudo.log"
  rm -f "$STATE/keepalive.pid"
}

pid_dead() { # pid_dead <pid>
  local pid="$1" i=0
  [ -n "$pid" ] || return 1
  while [ "$i" -lt 20 ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# --- TTY: pre-auth once, keepalive renews, dep_install reuses cache --------
reset_log
write_driver "$STATE/driver-tty.sh" 2.5
if script -qec "bash '$STATE/driver-tty.sh'" /dev/null </dev/null >"$STATE/out-tty" 2>&1; then
  rc=0
else
  rc=$?
fi
[ "$rc" = 0 ] && ok "tty: driver exits 0" || fail "tty: driver exits 0 (rc=$rc)"
expect "tty: driver completed" grep -q DRIVER_OK "$STATE/out-tty"
n_v=$(count_exact "$STATE/sudo.log" "-v")
[ "${n_v:-0}" = 1 ] && ok "tty: exactly one initial sudo -v" || fail "tty: exactly one initial sudo -v (got ${n_v:-0})"
n_renew=$(count_exact "$STATE/sudo.log" "-n -v")
[ "${n_renew:-0}" -ge 2 ] && ok "tty: keepalive renewed >= 2 times while running ($n_renew)" || fail "tty: keepalive renewed >= 2 times while running (got ${n_renew:-0})"
expect "tty: dep_install uses sudo -n over the cache" \
  grep -qxF -- "-n pacman -S --noconfirm jq" "$STATE/sudo.log"
expect "tty: dep_install never runs plain sudo" \
  bash -c '! grep -qxF -- "pacman -S --noconfirm jq" "$1"' _ "$STATE/sudo.log"
keepalive_pid=$(cat "$STATE/keepalive.pid" 2>/dev/null || true)
[ -n "$keepalive_pid" ] && ok "tty: keepalive pid recorded ($keepalive_pid)" || fail "tty: keepalive pid recorded"
expect "tty: keepalive dead after EXIT" pid_dead "$keepalive_pid"
sleep 2
n_renew_after=$(count_exact "$STATE/sudo.log" "-n -v")
[ "${n_renew_after:-0}" = "${n_renew:-0}" ] && ok "tty: no renewals after exit" || fail "tty: no renewals after exit (before=$n_renew after=$n_renew_after)"

# --- no TTY: no prompt, fail-fast sudo -n, current behaviour ---------------
reset_log
write_driver "$STATE/driver-notty.sh" 0.2
if bash "$STATE/driver-notty.sh" </dev/null >"$STATE/out-notty" 2>&1; then
  rc=0
else
  rc=$?
fi
[ "$rc" = 0 ] && ok "notty: driver exits 0" || fail "notty: driver exits 0 (rc=$rc)"
expect "notty: driver completed" grep -q DRIVER_OK "$STATE/out-notty"
n_v=$(count_exact "$STATE/sudo.log" "-v")
[ "${n_v:-0}" = 0 ] && ok "notty: no initial sudo -v" || fail "notty: no initial sudo -v (got ${n_v:-0})"
n_renew=$(count_exact "$STATE/sudo.log" "-n -v")
[ "${n_renew:-0}" = 0 ] && ok "notty: no keepalive renewals" || fail "notty: no keepalive renewals (got ${n_renew:-0})"
expect "notty: dep_install keeps sudo -n fail-fast" \
  grep -qxF -- "-n pacman -S --noconfirm jq" "$STATE/sudo.log"
keepalive_pid=$(cat "$STATE/keepalive.pid" 2>/dev/null || true)
[ -z "$keepalive_pid" ] && ok "notty: no keepalive started" || fail "notty: no keepalive started (pid=$keepalive_pid)"

# --- TTY + sudo -v refuses: abort before installing anything ---------------
reset_log
write_driver "$STATE/driver-vfail.sh" 0.2
if STUB_SUDO_V_FAIL=1 script -qec "bash '$STATE/driver-vfail.sh'" /dev/null </dev/null >"$STATE/out-vfail" 2>&1; then
  rc=0
else
  rc=$?
fi
[ "$rc" != 0 ] && ok "vfail: driver aborts (rc=$rc)" || fail "vfail: driver aborts (rc=0)"
expect "vfail: failure is named" grep -q "sudo -v falhou" "$STATE/out-vfail"
n_v=$(count_exact "$STATE/sudo.log" "-v")
[ "${n_v:-0}" = 1 ] && ok "vfail: sudo -v tried exactly once" || fail "vfail: sudo -v tried exactly once (got ${n_v:-0})"
expect "vfail: nothing installed after refused pre-auth" \
  bash -c '! grep -q pacman "$1"' _ "$STATE/sudo.log"

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = 0 ]
