#!/bin/bash
# ============================================================
# pipeline-cargo-gates.sh — hub-executor command (event-hub pipeline)
#
# Runs `cargo test` against the source artifact handed over by the checkout
# stage, before any image is built or deployed. The tree is materialized in
# the same shared Docker volume pipeline-gates.sh uses, then tested in a
# rust container.
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT          (required) source artifact {"kind":"source",...}
#   GITHUB_TOKEN                (optional) clone credential; injected into the
#                               clone container through GIT_CONFIG_* env entries
#                               (scoped http.extraheader, value passed by name
#                               only), never in the URL, argv, stdout or stderr
#   PIPELINE_CARGO_IMAGE        (default rust:1-slim) test runtime image
#   PIPELINE_GATES_GIT_IMAGE    (default alpine/git:latest) clone image
#   PIPELINE_GATES_VOLUME       (default event-hub-gates-work) shared volume
#   PIPELINE_GATES_APT_PACKAGES (default CI baseline: ca-certificates curl git
#                                hostname procps util-linux) test runtime deps
#   PIPELINE_GATES_SKIP_TARGETS (default: the two nrv_chat suites) host-bound
#                                test binaries left out of the run step
#   PIPELINE_GATES_SKIP_TESTS   (default: 5 host-bound test names) individual
#                                tests left out of otherwise portable binaries
#   PIPELINE_DOCKER             (default docker)
#
# Output (stdout, exactly one object): the input source artifact unchanged.
#
# Exit codes:
#   0  cargo test passed, artifact echoed
#   64 missing EVENT_HUB_ARTIFACT
#   1  malformed artifact, wrong kind, clone/checkout/test failure
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "cargo-gates: $*" >&2; }

# Single owner of the PROGRESS format; stdout stays reserved for the artifact.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/pipeline-progress.sh" ]; then
  echo "cargo-gates: missing progress helper $SCRIPT_DIR/pipeline-progress.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/pipeline-progress.sh"

progress 1 5 "validando artefato"
ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
DOCKER="${PIPELINE_DOCKER:-docker}"
GIT_IMAGE="${PIPELINE_GATES_GIT_IMAGE:-alpine/git:latest}"
RUST_IMAGE="${PIPELINE_CARGO_IMAGE:-rust:1-slim}"
VOLUME="${PIPELINE_GATES_VOLUME:-event-hub-gates-work}"
TOKEN="${GITHUB_TOKEN:-}"

# Suites that need a real host (docker socket, user+net namespace, a live hub on
# 8097 with ~/.config/event-hub/mesh-token, a media-stack checkout next to the
# crate). They can never pass inside an ephemeral rust container, so the gate
# names them instead of pretending the suite is portable. Everything else —
# including any new test file — runs by default.
SKIP_TARGETS="${PIPELINE_GATES_SKIP_TARGETS:-nrv_chat_e2e nrv_chat_wait}"
SKIP_TESTS="${PIPELINE_GATES_SKIP_TESTS:-host_plugin_refuses_bind_path_outside_roots selection_falls_back_to_noop_without_host_mode boot_capture_sem_targets_sobe_e_loga_captures embedded_skill_served_and_listed_with_empty_skills_dir interpreter_extensions_match_runner_py}"
TEST_PACKAGES="${PIPELINE_GATES_APT_PACKAGES:-ca-certificates curl git hostname procps util-linux python3 bash}"

if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (nothing to test)"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid EVENT_HUB_ARTIFACT (not JSON)"
  exit 1
fi
kind=$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')
if [ "$kind" != "source" ]; then
  log "unsupported artifact kind: ${kind:-<empty>} (want source)"
  exit 1
fi
url=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
commit=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
if [ -z "$url" ]; then
  log "source artifact has no ref URL to clone"
  exit 1
fi

# Credential travels as scoped git config env entries (GIT_CONFIG_* names
# only): URL stays credential-free and the token never enters argv/logs.
export GIT_TERMINAL_PROMPT=0
clone_env=(-e GIT_TERMINAL_PROMPT)
if [ -n "$TOKEN" ]; then
  SCOPE=""
  case "$url" in
    *://*)
      scheme="${url%%://*}"
      authority="${url#*://}"
      authority="${authority%%/*}"
      authority="${authority##*@}"
      if [ -n "$scheme" ] && [ -n "$authority" ]; then
        SCOPE="$scheme://$authority/"
      fi
      ;;
  esac
  if [ -n "$SCOPE" ]; then
    _basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="http.$SCOPE.extraheader"
    export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $_basic"
    clone_env+=(-e GIT_CONFIG_COUNT -e GIT_CONFIG_KEY_0 -e GIT_CONFIG_VALUE_0)
  else
    log "GITHUB_TOKEN ignored for non-HTTP URL (no credential config injected)"
  fi
fi
clone_script='u=$1; rm -rf /work/src; git clone "$u" /work/src; if [ -n "$2" ]; then git -C /work/src checkout "$2"; fi'
progress 2 5 "clonando fonte"
if ! "$DOCKER" run --rm --entrypoint sh -v "$VOLUME:/work" "${clone_env[@]}" "$GIT_IMAGE" -c "$clone_script" _ "$url" "$commit" >/dev/null; then
  log "clone failed for $url"
  exit 1
fi

# Build artifacts must not survive the stage: a full `cargo test` links 106 test
# binaries with debug info — 24.7 GB measured — on a volume that shares a
# filesystem running near 95%. The in-container trap drops /work/src/target on
# every exit path; this host-level fallback covers a container killed before the
# trap could run. Only the build dir goes: the crate cache in /work/.cargo-home
# stays for the retries, and no image is touched.
cleanup_build_dir() {
  rc=$?
  trap - EXIT
  attempt=0
  while [ "$attempt" -lt 2 ]; do
    attempt=$((attempt + 1))
    if err=$("$DOCKER" run --rm -v "$VOLUME:/work" --entrypoint sh "$GIT_IMAGE" \
               -c 'rm -rf /work/src/target' 2>&1); then
      exit "$rc"
    fi
    log "warning: build-dir cleanup attempt $attempt failed: $err"
    command -v sleep >/dev/null 2>&1 && sleep 2
  done
  log "warning: /work/src/target may still occupy volume $VOLUME"
  exit "$rc"
}
trap cleanup_build_dir EXIT

# The test container needs the shared marker helper. Copy it into the volume
# through stdin (never argv, never stdout) and fail loudly if the copy breaks;
# stdout here stays clean because `cat > file` prints nothing.
if ! "$DOCKER" run -i --rm --entrypoint sh -v "$VOLUME:/work" "$GIT_IMAGE" \
       -c 'cat > /work/pipeline-progress.sh' < "$SCRIPT_DIR/pipeline-progress.sh"; then
  log "could not copy progress helper into volume $VOLUME"
  exit 1
fi

# Test runtime deps: the suites shell out to curl/timeout/kill/unshare/git and
# rust:1-slim ships none of them, so the spawn ENOENT surfaces as an opaque
# "No such file or directory" from inside a test (tests/mdns_cli.rs). The gate
# installs the same baseline the ubuntu-latest CI runner provides before it runs
# the suite. CARGO_HOME lives outside /work/src so the crate cache survives the
# `rm -rf /work/src` of a retry.
#
# `cargo test --no-run` is the compile gate for every target, host-bound ones
# included; the run step then executes the portable subset, one test binary per
# name so a fresh tests/*.rs joins the gate without touching this script.
test_script='set -eu
export DEBIAN_FRONTEND=noninteractive
export CARGO_HOME=/work/.cargo-home
export CARGO_TERM_COLOR=never
finish() {
  rc=$?
  rm -rf /work/src/target
  exit $rc
}
trap finish EXIT
if [ ! -f /work/pipeline-progress.sh ]; then
  echo "cargo-gates: missing progress helper in volume /work" >&2
  exit 1
fi
. /work/pipeline-progress.sh
apt-get update -qq
apt-get install -y -qq --no-install-recommends "$@"
progress 3 5 "instalando dependências"
cargo test --no-run
progress 4 5 "compilando testes"
args=""
for f in tests/*.rs; do
  t=${f#tests/}; t=${t%.rs}
  case " $PIPELINE_GATES_SKIP_TARGETS " in *" $t "*) echo "cargo-gates: skipping host-bound target $t" >&2; continue ;; esac
  args="$args --test $t"
done
skip=""
for t in $PIPELINE_GATES_SKIP_TESTS; do skip="$skip --skip $t"; done
cargo test --lib --bins $args --no-fail-fast -- --test-threads=1 $skip
progress 5 5 "executando testes"'
if ! "$DOCKER" run --rm -v "$VOLUME:/work" -w /work/src \
      -e PIPELINE_GATES_SKIP_TARGETS="$SKIP_TARGETS" \
      -e PIPELINE_GATES_SKIP_TESTS="$SKIP_TESTS" \
      "$RUST_IMAGE" sh -c "$test_script" _ $TEST_PACKAGES >&2; then
  log "cargo test failed (see failing test names above)"
  exit 1
fi

printf '%s\n' "$ARTIFACT"
