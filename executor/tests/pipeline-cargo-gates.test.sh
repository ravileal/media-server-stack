#!/bin/bash
# Contract of pipeline-cargo-gates.sh with a fake docker (clone run vs cargo run).
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-cargo-gates.sh"
RUN_ID="evt-cargo-1"
URL="https://github.com/ravileal/event-hub.git"
SHA=$(printf 'a%.0s' {1..40})
TOKEN="s3cr3t-cargo-token"
ART_SRC=$(jq -nc --arg run_id "$RUN_ID" --arg url "$URL" --arg sha "$SHA" \
  '{kind:"source", ref:$url, commit:$sha, run_id:$run_id, pipeline:"event-hub"}')
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-cargo-gates-test.XXXXXX")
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
joined=" $* "
case "$joined" in
  *" git clone "*)
    echo clone >>"$state/calls.log"
    [ -e "$state/fail-clone" ] && exit 1
    ;;
  *"cat > /work/pipeline-progress.sh"*)
    cat > "$state/helper-copy.sh"
    echo helper-copy >>"$state/calls.log"
    ;;
  *"cargo test"*)
    echo cargo >>"$state/calls.log"
    printf '%s\n' "$*" >"$state/cargo-argv.log"
    echo "fake cargo output"
    [ -e "$state/fail-cargo" ] && exit 1
    ;;
  *"rm -rf /work/src/target"*)
    echo cleanup >>"$state/calls.log"
    printf '%s\n' "$*" >"$state/cleanup-argv.log"
    ;;
  *)
    echo "fake docker: unexpected run: $*" >&2
    exit 1
    ;;
esac
exit 0
EOF
chmod +x "$STATE/bin/docker"

OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_cargo() {
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/calls.log"
  rm -f "$STATE/fail-clone" "$STATE/fail-cargo"
  set +e
  (
    unset EVENT_HUB_ARTIFACT GITHUB_TOKEN PIPELINE_DOCKER \
      PIPELINE_CARGO_IMAGE PIPELINE_GATES_GIT_IMAGE PIPELINE_GATES_VOLUME \
      PIPELINE_GATES_SKIP_TARGETS PIPELINE_GATES_SKIP_TESTS \
      PIPELINE_GATES_APT_PACKAGES
    for a in "$@"; do
      case "$a" in
        fail-clone) touch "$STATE/fail-clone" ;;
        fail-cargo) touch "$STATE/fail-cargo" ;;
        *) export "$a" ;;
      esac
    done
    export PATH="$STATE/bin:$PATH"
    export PIPELINE_DOCKER="$STATE/bin/docker"
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}

run_cargo EVENT_HUB_ARTIFACT="$ART_SRC"
if [ "$RC" = 0 ]; then ok "ok: exit 0"; else fail "ok: exit $RC"; fi
if [ "$(cat "$OUT")" = "$ART_SRC" ]; then ok "ok: artifact echoed unchanged"; else fail "ok: stdout mismatch"; fi
if [ "$(cat "$STATE/calls.log")" = "$(printf 'clone\nhelper-copy\ncargo\ncleanup')" ]; then
  ok "ok: clone, cargo test and build-dir cleanup in order"
else
  fail "ok: unexpected order: $(cat "$STATE/calls.log")"
fi

# The suite shells out to curl/timeout/kill/unshare/git; rust:1-slim ships none
# of them and the spawn ENOENT surfaces as an opaque "No such file or directory"
# inside a test (tests/mdns_cli.rs). The gate installs that baseline itself.
CARGO_ARGV=$(tr '\n' ' ' <"$STATE/cargo-argv.log")
missing=""
for pkg in ca-certificates curl git hostname procps util-linux; do
  case "$CARGO_ARGV" in
    *"$pkg"*) ;;
    *) missing="$missing $pkg" ;;
  esac
done
if [ -z "$missing" ]; then
  ok "runtime-deps: apt installs curl/curl-deps/timeout/kill/unshare/git"
else
  fail "runtime-deps: missing from cargo run:$missing"
fi
case "$CARGO_ARGV" in
  *"apt-get install"*) ok "runtime-deps: apt-get install present" ;;
  *) fail "runtime-deps: no apt-get install in the cargo run" ;;
esac
case "$CARGO_ARGV" in
  *"--test-threads=1"*) ok "serial: --test-threads=1 kept" ;;
  *) fail "serial: --test-threads=1 dropped" ;;
esac
case "$CARGO_ARGV" in
  *"cargo test --no-run"*) ok "compile: every target built before the run step" ;;
  *) fail "compile: no cargo test --no-run (host-bound targets uncompiled)" ;;
esac
case "$CARGO_ARGV" in
  *PIPELINE_GATES_SKIP_TARGETS=nrv_chat_e2e*) ok "scope: host-bound targets named" ;;
  *) fail "scope: PIPELINE_GATES_SKIP_TARGETS not passed to the container" ;;
esac
case "$CARGO_ARGV" in
  *"rm -rf /work/src/target"*) ok "cleanup: build dir removed inside the test container" ;;
  *) fail "cleanup: no in-container removal (defers to the host teardown race)" ;;
esac
case "$CARGO_ARGV" in
  *CARGO_HOME=/work/src*) fail "cargo-home: cache inside the wiped clone dir" ;;
  *CARGO_HOME=*) ok "cargo-home: crate cache outside the wiped clone dir" ;;
  *) fail "cargo-home: no CARGO_HOME set (redownloads crates every attempt)" ;;
esac

# Env present but EMPTY (docker-compose passes ${VAR:-}) must behave like unset
# and keep the skip defaults, same as TEST_PACKAGES already does.
run_cargo EVENT_HUB_ARTIFACT="$ART_SRC" \
  PIPELINE_GATES_SKIP_TARGETS="" PIPELINE_GATES_SKIP_TESTS="" \
  PIPELINE_GATES_APT_PACKAGES=""
if [ "$RC" = 0 ] && [ "$(cat "$OUT")" = "$ART_SRC" ]; then
  ok "empty-env: empty skip/package envs still use defaults and pass"
else
  fail "empty-env: exit $RC or artifact mismatch"
fi
EMPTY_ENV_ARGV=$(tr '\n' ' ' <"$STATE/cargo-argv.log")
if printf '%s' "$EMPTY_ENV_ARGV" | grep -Fq -- "PIPELINE_GATES_SKIP_TARGETS=nrv_chat_e2e nrv_chat_wait" && \
   printf '%s' "$EMPTY_ENV_ARGV" | grep -Fq -- "PIPELINE_GATES_SKIP_TESTS=host_plugin_refuses_bind_path_outside_roots selection_falls_back_to_noop_without_host_mode" && \
   printf '%s' "$EMPTY_ENV_ARGV" | grep -Fq -- "interpreter_extensions_match_runner_py" && \
   printf '%s' "$EMPTY_ENV_ARGV" | grep -Fq -- "ca-certificates curl git hostname procps util-linux python3 bash"; then
  ok "empty-env: skip defaults and runtime packages preserved when envs are empty"
else
  fail "empty-env: skip/package defaults lost on empty env: $EMPTY_ENV_ARGV"
fi

run_cargo
if [ "$RC" = 64 ]; then ok "no-artifact: exit 64"; else fail "no-artifact: exit $RC"; fi

run_cargo EVENT_HUB_ARTIFACT="$ART_SRC" fail-cargo
if [ "$RC" = 1 ]; then ok "cargo-fail: exit 1"; else fail "cargo-fail: exit $RC"; fi
if [ -s "$OUT" ]; then fail "cargo-fail: stdout not empty"; else ok "cargo-fail: stdout empty"; fi
if [ "$(cat "$STATE/calls.log")" = "$(printf 'clone\nhelper-copy\ncargo\ncleanup')" ]; then
  ok "cargo-fail: build-dir cleanup still runs"
else
  fail "cargo-fail: cleanup missing on the failure path: $(cat "$STATE/calls.log")"
fi
CLEAN_ARGV=""
[ -f "$STATE/cleanup-argv.log" ] && CLEAN_ARGV=$(tr '\n' ' ' <"$STATE/cleanup-argv.log")
case "$CLEAN_ARGV" in
  "") fail "cleanup: no cleanup docker call recorded" ;;
  *".cargo-home"*) fail "cleanup: crate cache would be removed" ;;
  *) ok "cleanup: crate cache untouched" ;;
esac

run_cargo EVENT_HUB_ARTIFACT="$ART_SRC" GITHUB_TOKEN="$TOKEN"
if grep -Fq -- "$TOKEN" "$STATE/docker-argv.log"; then
  fail "token-by-name: token value in argv"
else
  ok "token-by-name: token value absent from argv"
fi
if grep -Eq 'x-access-token|GIT_TOKEN|https://[^" ]*@' "$STATE/docker-argv.log"; then
  fail "token-by-name: credential injected into clone URL/argv"
else
  ok "token-by-name: URL stays credential-free (no x-access-token in argv)"
fi
if grep -Fq -- "-e GIT_CONFIG_VALUE_0" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e GIT_CONFIG_KEY_0" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e GIT_TERMINAL_PROMPT" "$STATE/docker-argv.log"; then
  ok "token-by-name: GIT_CONFIG_* and GIT_TERMINAL_PROMPT passed as named env entries"
else
  fail "token-by-name: named env entries missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "http.https://github.com/.extraheader" "$STATE/docker-argv.log"; then
  fail "token-by-name: extraheader config value leaked into argv"
else
  ok "token-by-name: extraheader value not on argv (only env name)"
fi

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
