#!/bin/bash
# ============================================================
# deploy.test.sh — contract of scripts/deploy.sh, no real docker.
#
# A fake `docker`, earlier in PATH, records the argv of every call and the
# stdin of `login`, and keeps the container/image state in files:
#   compose ... ps -q <service>          -> the container id from the state
#   inspect --format {{.Image}} <id>     -> the image id from the state
#   compose ... pull <service>           -> recorded, state untouched
#   compose ... up -d --no-deps <service>-> recorded, state adopts next-image
#   login <registry> --username --password-stdin -> reads stdin, prints "Login Succeeded"
#
# Contract under test:
#   stdout  exactly ONE state line: `deploy: unchanged` or `deploy: recreated <id12>`
#   stderr  human logs only
#   exit    0 success, 64 invalid invocation, 1 docker/compose failure
#
# Cases:
#   unchanged        same image before/after: rc 0, stdout `deploy: unchanged`
#   recreated        new image after up: rc 0, stdout `deploy: recreated <12 hex>`
#   order            login -> pull -> up; every up has --no-deps and the service
#   paths            every compose call uses --project-directory <host dir>,
#                    --env-file <host>/.env and -f entries rewritten to host paths
#                    (so the config hash matches setup); non-$DIR entries pass through
#   host-link        the host project dir becomes a symlink to the container stack dir,
#                    so compose can read include:/client-side files at the host path
#   ingress          INGRESS_TRACKER_ALIAS set: reattach the alias after up, one state line
#   ingress-present  alias already on INGRESS_NETWORK: no network calls, inspect names it
#   ingress-off      INGRESS_TRACKER_ALIAS empty: no network calls
#   ingress-fail     network connect fails: rc 1, empty stdout
#   no-service       DEPLOY_SERVICE empty: rc 64, docker never invoked
#   no-stack-dir     DEPLOY_STACK_DIR empty: rc 64, docker never invoked
#   token-stdin      the token is in the login stdin, never in any argv
#   no-credentials   neither registry user nor token: no login, pull/up still run
#   partial-creds    only the user: still no login
#   pull-fail        pull exits 1: rc 1, empty stdout, no up
#   prune-default    success removes old repo images beyond current+1
#   prune-off        DEPLOY_PRUNE_OLD_IMAGES=0 removes nothing
#   prune-keep0      DEPLOY_KEEP_PREVIOUS_IMAGES=0 keeps only the running image
#   prune-refused    removal refused (in use): deploy still succeeds, image kept
#   prune-health-fail health gate fails: rollback path, nothing pruned
#
# Prints ok/FAIL per assertion and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/deploy.sh"

SERVICE="anime-tracker-api"
PROJECT="media"
REGISTRY="ghcr.io"
USER="ravileal"
TOKEN="s3cr3t-registry-token"
# 64 hex chars, distinct per image so the 12-char prefix is unambiguous.
IMG_BEFORE="sha256:$(printf 'a%.0s' {1..64})"
IMG_AFTER="sha256:$(printf 'b%.0s' {1..64})"
IMG_OLD="sha256:$(printf 'c%.0s' {1..64})"
IMG_OTHER="sha256:$(printf 'd%.0s' {1..64})"
CONTAINER="c0ffee123456"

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

[ -x "$SCRIPT" ] || {
  printf 'FAIL - %s missing or not executable\n' "$SCRIPT"
  exit 1
}

STATE=$(mktemp -d "${TMPDIR:-/tmp}/deploy-test.XXXXXX")
# Two real temp dirs stand in for the container mount and the host path; both are
# absolute, as in the executor container.
DIR="$STATE/ctr/stack"
HOST_DIR="$STATE/host/stack"
# Two files under the in-container dir (rewritten to the host path) and one outside it
# (passed through unchanged). Both dirs are absolute, as in the executor container.
FILES="$DIR/docker-compose.yml:$DIR/docker-compose.headless.yml:/shared/extra.yml"
EXTRA_FILE="/shared/extra.yml"
mkdir -p "$DIR" "$(dirname "$HOST_DIR")"
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

mkdir -p "$STATE/bin"
export FAKE_STATE="$STATE"

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/argv.log"

case "${1:-}" in
  login)
    cat >"$state/login.stdin"
    echo login >>"$state/calls.log"
    echo "Login Succeeded"
    ;;
  inspect)
    id="${!#}"
    if [ "$id" != "$(cat "$state/container")" ]; then
      echo "fake docker: inspect on unknown container '$id'" >&2
      exit 1
    fi
    case "${2:-}" in
      -f)
        # Alias inspect: record the format and honour only the network the case expects.
        # A hardcoded/wrong network in the format therefore looks "not attached" and the
        # present-alias case fails.
        printf '%s\n' "${3:-}" >>"$state/net-format.log"
        net="$(printf '%s' "${3:-}" | sed -n 's/.*Networks "\([^"]*\)".*/\1/p')"
        expected=""
        [ -e "$state/net-expected" ] && expected="$(cat "$state/net-expected")"
        if [ -e "$state/net-attached" ] && [ "$net" = "${expected:-$net}" ]; then
          cat "$state/net-aliases"
        fi
        ;;
      *)
        cat "$state/image"
        ;;
    esac
    ;;
  network)
    case "${2:-}" in
      disconnect)
        echo disconnect >>"$state/calls.log"
        rm -f "$state/net-attached" "$state/net-aliases"
        # Like the real CLI when the container is not on that network: fail loudly.
        echo "Error response from daemon: container is not connected to network" >&2
        exit 1
        ;;
      connect)
        if [ -e "$state/fail-connect" ]; then
          echo "Error response from daemon: failed to connect to network" >&2
          exit 1
        fi
        echo connect >>"$state/calls.log"
        printf '%s\n' "${!#}" >"$state/net-container"
        printf '["%s"]\n' "${4:-}" >"$state/net-aliases"
        touch "$state/net-attached"
        ;;
      *)
        echo "fake docker: unsupported network subcommand '${2:-}'" >&2
        exit 1
        ;;
    esac
    ;;
  compose)
    shift
    sub=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        ps|pull|up) sub="$1"; shift; break ;;
      esac
      shift
    done
    case "$sub" in
      ps) cat "$state/container" ;;
      pull)
        if [ -e "$state/fail-pull" ]; then
          echo "fake docker: pull failed" >&2
          exit 1
        fi
        echo pull >>"$state/calls.log"
        ;;
      up)
        echo up >>"$state/calls.log"
        cp "$state/next-image" "$state/image"
        ;;
      *)
        echo "fake docker: unsupported compose subcommand '$sub'" >&2
        exit 1
        ;;
    esac
    ;;
  images)
    [ -f "$state/images-list" ] && cat "$state/images-list"
    ;;
  rmi)
    id="${!#}"
    printf '%s\n' "$id" >>"$state/rmi.log"
    if [ -f "$state/rmi-fail" ] && grep -Fxq "$id" "$state/rmi-fail"; then
      echo "fake docker: image is being used by a container" >&2
      exit 1
    fi
    ;;
  *)
    echo "fake docker: unsupported command $*" >&2
    exit 1
    ;;
esac
exit 0
EOF
chmod +x "$STATE/bin/docker"

OUT="$STATE/out"
ERR="$STATE/err"

set_state() { # set_state <before-image> <after-image>
  rm -f "$STATE/fail-pull"
  printf '%s\n' "$CONTAINER" >"$STATE/container"
  printf '%s\n' "$1" >"$STATE/image"
  printf '%s\n' "$2" >"$STATE/next-image"
}

write_images_preset() {
  cat >"$STATE/images-preset" <<EOF
ghcr.io/ravileal/anime-tracker-api $IMG_AFTER 2026-12-06 03:00:00 +0000 UTC
ghcr.io/ravileal/anime-tracker-api $IMG_BEFORE 2026-12-06 02:00:00 +0000 UTC
ghcr.io/ravileal/anime-tracker-api $IMG_OLD 2026-12-06 01:00:00 +0000 UTC
ghcr.io/other/service $IMG_OTHER 2026-12-06 01:30:00 +0000 UTC
EOF
}

expect_rmi() { # expect_rmi <desc> <image-id>
  if grep -Fxq "$2" "$STATE/rmi.log"; then
    ok "$1: rmi $2"
  else
    fail "$1: did not rmi $2"
  fi
}

expect_no_rmi() { # expect_no_rmi <desc> <image-id>
  if grep -Fxq "$2" "$STATE/rmi.log"; then
    fail "$1: unexpectedly rmi $2"
  else
    ok "$1: did not rmi $2"
  fi
}

run_deploy() { # run_deploy <VAR=value>...
  : >"$STATE/argv.log"
  : >"$STATE/calls.log"
  : >"$STATE/login.stdin"
  : >"$STATE/rmi.log"
  rm -f "$STATE/images-list" "$STATE/rmi-fail"
  if [ -e "$STATE/images-preset" ]; then
    cp "$STATE/images-preset" "$STATE/images-list"
    rm -f "$STATE/images-preset"
  fi
  if [ -e "$STATE/rmi-fail-preset" ]; then
    cp "$STATE/rmi-fail-preset" "$STATE/rmi-fail"
    rm -f "$STATE/rmi-fail-preset"
  fi
  # Each run starts with the host path absent so link creation is observable, and with no
  # ingress attachment so a connect is observable.
  rm -rf "$HOST_DIR"
  rm -f "$STATE/net-attached" "$STATE/net-aliases" "$STATE/net-container" \
    "$STATE/net-expected" "$STATE/net-format.log" "$STATE/fail-connect"
  # A case can ask for the alias to be already attached at run start, on a given network.
  if [ -e "$STATE/net-preset-alias" ]; then
    printf '["%s"]\n' "$(cat "$STATE/net-preset-alias")" >"$STATE/net-aliases"
    touch "$STATE/net-attached"
    cat "$STATE/net-preset-network" >"$STATE/net-expected"
    rm -f "$STATE/net-preset-alias" "$STATE/net-preset-network"
  fi
  if [ -e "$STATE/net-preset-fail-connect" ]; then
    touch "$STATE/fail-connect"
    rm -f "$STATE/net-preset-fail-connect"
  fi
  RC=0
  (
    # Clean slate per case: no variable leaks from the caller or a prior run.
    unset DEPLOY_PROJECT DEPLOY_SERVICE DEPLOY_DIR DEPLOY_STACK_DIR DEPLOY_FILES \
      DEPLOY_REGISTRY DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN \
      INGRESS_TRACKER_ALIAS INGRESS_NETWORK \
      DEPLOY_HEALTH_URL DEPLOY_HEALTH_RETRIES DEPLOY_HEALTH_DELAY \
      DEPLOY_PRUNE_OLD_IMAGES DEPLOY_KEEP_PREVIOUS_IMAGES ANIME_IMAGE
    # The directories are required/define where the files live; cases that need one
    # missing override it with an empty assignment.
    export DEPLOY_DIR="$DIR"
    export DEPLOY_STACK_DIR="$HOST_DIR"
    export DEPLOY_FILES="$FILES"
    for assignment in "$@"; do
      export "$assignment"
    done
    PATH="$STATE/bin:$PATH" bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR" || RC=$?
}

expect_rc() { # expect_rc <desc> <wanted>
  if [ "$RC" = "$2" ]; then
    ok "$1: exit $2"
  else
    fail "$1: exit $RC (wanted $2)"
  fi
}

expect_stdout() { # expect_stdout <desc> <exact text>
  if [ "$(cat "$OUT")" = "$2" ] && [ "$(wc -l <"$OUT")" = "1" ]; then
    ok "$1: stdout is exactly '$2'"
  else
    fail "$1: stdout is '$(cat "$OUT")'"
  fi
}

expect_empty_stdout() {
  if [ -s "$OUT" ]; then
    fail "$1: stdout not empty: $(cat "$OUT")"
  else
    ok "$1: stdout empty"
  fi
}

calls() { cat "$STATE/calls.log"; }

# ---------- 1. same image before and after ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "unchanged" 0
expect_stdout "unchanged" "deploy: unchanged"

# ---------- 2. new image after up ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "recreated" 0
expect_stdout "recreated" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"

# ---------- 3. login before pull, pull before up; up is named and --no-deps ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "order" 0
expect_stdout "order" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
if [ "$(calls | tr '\n' ' ')" = "login pull up " ]; then
  ok "order: login -> pull -> up"
else
  fail "order: calls were '$(calls | tr '\n' ' ')'"
fi
if awk '/^argv compose / && / ps -q '"$SERVICE"'$/' "$STATE/argv.log" | grep -q .; then
  ok "order: ps uses -q and the named service"
else
  fail "order: no 'compose ... ps -q $SERVICE' in argv"
fi
if awk '/^argv compose / && / pull /' "$STATE/argv.log" | grep -q " pull $SERVICE\$"; then
  ok "order: pull targets the named service"
else
  fail "order: no 'compose ... pull $SERVICE' in argv"
fi
if awk '/^argv compose / && / up /' "$STATE/argv.log" | grep -q " up -d --no-deps $SERVICE\$"; then
  ok "order: up is 'up -d --no-deps $SERVICE'"
else
  fail "order: no 'compose ... up -d --no-deps $SERVICE' in argv"
fi
up_calls=$(awk '/^argv compose / && / up /' "$STATE/argv.log")
if [ -n "$up_calls" ] && printf '%s\n' "$up_calls" | grep -qv -- " up -d --no-deps $SERVICE\$"; then
  fail "order: an up call lacks --no-deps or the named service"
elif [ -z "$up_calls" ]; then
  fail "order: no up call at all"
else
  ok "order: every up carries --no-deps and the named service"
fi

# The project directory must be the HOST path: compose resolves relative binds and
# client-side reads (include:) against it. The -f entries are rewritten to the same host
# paths setup uses, so the config hash matches and setup does not trigger a recreate.
compose_calls=$(grep '^argv compose ' "$STATE/argv.log")
if [ -n "$compose_calls" ] && [ -z "$(printf '%s\n' "$compose_calls" | grep -v -- "--project-directory $HOST_DIR ")" ]; then
  ok "paths: every compose call uses --project-directory $HOST_DIR"
else
  fail "paths: a compose call lacks '--project-directory $HOST_DIR'"
fi
if [ -n "$compose_calls" ] && [ -z "$(printf '%s\n' "$compose_calls" | grep -v -- "--env-file $HOST_DIR/.env ")" ]; then
  ok "paths: every compose call uses --env-file $HOST_DIR/.env"
else
  fail "paths: a compose call lacks '--env-file $HOST_DIR/.env'"
fi
if printf '%s\n' "$compose_calls" | grep -q -- "--project-directory $DIR "; then
  fail "paths: the container dir was used as project-directory"
else
  ok "paths: the container dir is not the project-directory"
fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $HOST_DIR/docker-compose.yml"; then
  ok "paths: the base file is passed as $HOST_DIR/docker-compose.yml"
else
  fail "paths: the base file was not rewritten to the host path"
fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $HOST_DIR/docker-compose.headless.yml"; then
  ok "paths: the override file is passed as $HOST_DIR/docker-compose.headless.yml"
else
  fail "paths: the override file was not rewritten to the host path"
fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $DIR/"; then
  fail "paths: an -f entry still points inside the container dir"
else
  ok "paths: no -f entry points inside the container dir"
fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $EXTRA_FILE"; then
  ok "paths: an entry outside both dirs is passed unchanged"
else
  fail "paths: an entry outside both dirs was rewritten"
fi

# ---------- 4. host project dir linked to the in-container stack dir ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "host-link" 0
if [ -L "$HOST_DIR" ]; then
  ok "host-link: the host project dir is a symlink"
else
  fail "host-link: the host project dir is not a symlink"
fi
if [ "$(readlink "$HOST_DIR" 2>/dev/null)" = "$DIR" ]; then
  ok "host-link: it points at the in-container stack dir"
else
  fail "host-link: it points at '$(readlink "$HOST_DIR" 2>/dev/null)' (wanted $DIR)"
fi
if grep -Fq "host project dir $HOST_DIR -> $DIR" "$ERR"; then
  ok "host-link: stderr reports the link"
else
  fail "host-link: stderr does not report the link"
fi

# ---------- 5. ingress alias reattached after the recreate ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  INGRESS_TRACKER_ALIAS="anime2-tracker"
expect_rc "ingress" 0
expect_stdout "ingress" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
if grep -qF -- "network connect --alias anime2-tracker ingress $CONTAINER" "$STATE/argv.log"; then
  ok "ingress: connects with the alias on the ingress network"
else
  fail "ingress: no 'network connect --alias anime2-tracker ingress $CONTAINER' call"
fi
if grep -qF -- "network disconnect -f ingress $CONTAINER" "$STATE/argv.log"; then
  ok "ingress: detaches the stale attachment first"
else
  fail "ingress: no 'network disconnect -f ingress' call"
fi
if grep -Fq "ingress: $CONTAINER -> anime2-tracker" "$ERR"; then
  ok "ingress: stderr reports the reattachment"
else
  fail "ingress: stderr does not report the reattachment"
fi
if grep -Fq "container is not connected to network" "$ERR"; then
  fail "ingress: the expected disconnect failure leaked to stderr"
else
  ok "ingress: the expected disconnect failure is silent"
fi
up_line=$(grep -n -- '^argv compose .* up -d --no-deps ' "$STATE/argv.log" | tail -n1 | cut -d: -f1)
connect_line=$(grep -n -- '^argv network connect ' "$STATE/argv.log" | tail -n1 | cut -d: -f1)
if [ -n "$up_line" ] && [ -n "$connect_line" ] && [ "$connect_line" -gt "$up_line" ]; then
  ok "ingress: connect happens after up -d --no-deps"
else
  fail "ingress: connect is not after up (up line '$up_line', connect line '$connect_line')"
fi

# ---------- 6. alias already attached: no network calls ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
printf 'anime2-tracker\n' >"$STATE/net-preset-alias"
printf 'traefik-ingress\n' >"$STATE/net-preset-network"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  INGRESS_TRACKER_ALIAS="anime2-tracker" \
  INGRESS_NETWORK="traefik-ingress"
expect_rc "ingress-present" 0
expect_stdout "ingress-present" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
if grep -q -- '^argv network ' "$STATE/argv.log"; then
  fail "ingress-present: docker network was called: $(grep '^argv network ' "$STATE/argv.log")"
else
  ok "ingress-present: no network calls"
fi
if grep -Fq 'Networks "traefik-ingress"' "$STATE/net-format.log"; then
  ok "ingress-present: the alias inspect targets INGRESS_NETWORK"
else
  fail "ingress-present: the alias inspect does not target INGRESS_NETWORK"
fi
if grep -Fq "ingress: $CONTAINER already has alias anime2-tracker" "$ERR"; then
  ok "ingress-present: stderr reports the existing alias"
else
  fail "ingress-present: stderr does not report the existing alias"
fi

# ---------- 7. no alias configured: no network calls ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "ingress-off" 0
expect_stdout "ingress-off" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
if grep -q -- '^argv network ' "$STATE/argv.log"; then
  fail "ingress-off: docker network was called: $(grep '^argv network ' "$STATE/argv.log")"
else
  ok "ingress-off: no network calls"
fi

# ---------- 8. connect failure is fatal: rc 1, no state line ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
touch "$STATE/net-preset-fail-connect"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  INGRESS_TRACKER_ALIAS="anime2-tracker"
expect_rc "ingress-fail" 1
expect_empty_stdout "ingress-fail"

# ---------- 9. missing service: invalid invocation, docker untouched ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "no-service" 64
expect_empty_stdout "no-service"
if [ -s "$STATE/argv.log" ]; then
  fail "no-service: docker was invoked: $(cat "$STATE/argv.log")"
else
  ok "no-service: docker never invoked"
fi

# ---------- 10. missing host stack dir: invalid invocation, docker untouched ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_STACK_DIR= \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "no-stack-dir" 64
expect_empty_stdout "no-stack-dir"
if grep -q "DEPLOY_STACK_DIR" "$ERR"; then
  ok "no-stack-dir: stderr names DEPLOY_STACK_DIR"
else
  fail "no-stack-dir: stderr does not name DEPLOY_STACK_DIR"
fi
if [ -s "$STATE/argv.log" ]; then
  fail "no-stack-dir: docker was invoked: $(cat "$STATE/argv.log")"
else
  ok "no-stack-dir: docker never invoked"
fi

# ---------- 11. the token reaches login on stdin, never argv ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
if [ "$(cat "$STATE/login.stdin")" = "$TOKEN" ]; then
  ok "token-stdin: login stdin is exactly the token"
else
  fail "token-stdin: login stdin was '$(cat "$STATE/login.stdin")'"
fi
if grep -Fq -- "login $REGISTRY --username $USER --password-stdin" "$STATE/argv.log"; then
  ok "token-stdin: login argv is registry, username and --password-stdin"
else
  fail "token-stdin: login argv shape not found"
fi
if grep -Fq "Login Succeeded" "$ERR"; then
  ok "token-stdin: login banner went to stderr"
else
  fail "token-stdin: login banner missing from stderr"
fi
if grep -Fq -- "$TOKEN" "$STATE/argv.log" "$OUT" "$ERR"; then
  fail "token-stdin: the token leaked into argv/stdout/stderr"
else
  ok "token-stdin: the token is in no argv, stdout or stderr"
fi

# ---------- 12. no credentials: no login, pull/up still run ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY"
expect_rc "no-credentials" 0
expect_stdout "no-credentials" "deploy: unchanged"
if grep -qx login "$STATE/calls.log"; then
  fail "no-credentials: a login happened without credentials"
else
  ok "no-credentials: no login"
fi
if grep -qx pull "$STATE/calls.log" && grep -qx up "$STATE/calls.log"; then
  ok "no-credentials: pull and up still run"
else
  fail "no-credentials: pull/up missing ('$(calls | tr '\n' ' ')')"
fi

# ---------- 13. only the user: still no login ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER"
expect_rc "partial-creds" 0
if grep -qx login "$STATE/calls.log"; then
  fail "partial-creds: login happened with only DEPLOY_REGISTRY_USER"
else
  ok "partial-creds: no login"
fi

# ---------- 14. pull failure: rc 1, no state line, no up ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
touch "$STATE/fail-pull"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" \
  DEPLOY_REGISTRY_USER="$USER" \
  DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "pull-fail" 1
expect_empty_stdout "pull-fail"
if grep -qx up "$STATE/calls.log"; then
  fail "pull-fail: up ran after a failed pull"
else
  ok "pull-fail: no up after the failed pull"
fi

# ---------- artifact override: DEPLOY_USE_ARTIFACT=1 + image artifact sets ANIME_IMAGE ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
ARTIFACT_IMG='{"kind":"image","ref":"override-image:latest","digest":"'"$IMG_BEFORE"'","status":"found","pipeline":"'"$PROJECT"'","run_id":"r"}'
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 \
  EVENT_HUB_ARTIFACT="$ARTIFACT_IMG"
expect_rc "artifact-override" 0
expect_stdout "artifact-override" "deploy: unchanged"
if grep -Fq "deploy: artifact image override-image:latest" "$ERR"; then
  ok "artifact-override: stderr reports the artifact image"
else
  fail "artifact-override: stderr missing artifact image"
fi

# ---------- no override: without opt-in the artifact is ignored ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  EVENT_HUB_ARTIFACT="$ARTIFACT_IMG"
expect_rc "artifact-ignored" 0
expect_stdout "artifact-ignored" "deploy: unchanged"
if grep -Fq "deploy: artifact image" "$ERR"; then
  fail "artifact-ignored: artifact was applied without opt-in"
else
  ok "artifact-ignored: artifact ignored without DEPLOY_USE_ARTIFACT"
fi

# ---------- artifact failure: non-image artifact does not override ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
ARTIFACT_SRC='{"kind":"source","ref":"https://example.com/repo.git","commit":"'"$(printf 'a%.0s' {1..40})"'","path":"","status":"found","pipeline":"'"$PROJECT"'","run_id":"r"}'
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 \
  EVENT_HUB_ARTIFACT="$ARTIFACT_SRC"
expect_rc "artifact-source" 0
expect_stdout "artifact-source" "deploy: unchanged"
if grep -Fq "deploy: artifact image" "$ERR"; then
  fail "artifact-source: a source artifact overrode ANIME_IMAGE"
else
  ok "artifact-source: non-image artifact is ignored"
fi

# ---------- prune: default keeps current + 1 previous, removes older ----------
write_images_preset
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="ghcr.io/ravileal/anime-tracker-api:latest"
expect_rc "prune-default" 0
expect_rmi "prune-default: oldest removed" "$IMG_OLD"
expect_no_rmi "prune-default: previous kept" "$IMG_BEFORE"
expect_no_rmi "prune-default: current kept" "$IMG_AFTER"
expect_no_rmi "prune-default: other repo untouched" "$IMG_OTHER"

# ---------- prune off: DEPLOY_PRUNE_OLD_IMAGES=0 removes nothing ----------
write_images_preset
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="ghcr.io/ravileal/anime-tracker-api:latest" \
  DEPLOY_PRUNE_OLD_IMAGES=0
expect_rc "prune-off" 0
expect_no_rmi "prune-off: oldest kept" "$IMG_OLD"
expect_no_rmi "prune-off: previous kept" "$IMG_BEFORE"

# ---------- prune keep 0: only the running image survives ----------
write_images_preset
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="ghcr.io/ravileal/anime-tracker-api:latest" \
  DEPLOY_KEEP_PREVIOUS_IMAGES=0
expect_rc "prune-keep0" 0
expect_rmi "prune-keep0: previous removed" "$IMG_BEFORE"
expect_rmi "prune-keep0: oldest removed" "$IMG_OLD"
expect_no_rmi "prune-keep0: current kept" "$IMG_AFTER"

# ---------- prune refused: in-use image is kept, deploy still succeeds ----------
write_images_preset
printf '%s\n' "$IMG_OLD" >"$STATE/rmi-fail-preset"
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="ghcr.io/ravileal/anime-tracker-api:latest"
expect_rc "prune-refused" 0
expect_rmi "prune-refused: removal attempted" "$IMG_OLD"
if grep -Fq "removal refused" "$ERR"; then
  ok "prune-refused: stderr reports the refused removal"
else
  fail "prune-refused: stderr missing removal-refused report"
fi

# ---------- prune after health failure: rollback path never prunes ----------
write_images_preset
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" \
  DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="ghcr.io/ravileal/anime-tracker-api:latest" \
  DEPLOY_HEALTH_URL="http://127.0.0.1:9/health" \
  DEPLOY_HEALTH_RETRIES=1 \
  DEPLOY_HEALTH_DELAY=0
expect_rc "prune-health-fail" 1
expect_empty_stdout "prune-health-fail"
expect_no_rmi "prune-health-fail: previous kept for rollback" "$IMG_BEFORE"
expect_no_rmi "prune-health-fail: oldest kept" "$IMG_OLD"

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
