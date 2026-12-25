#!/bin/bash
# ============================================================
# deploy.test.sh — contract of scripts/deploy.sh, no real docker/network.
#
# Fake docker/curl keep state in files. Covered:
#   - legacy behavior: login->pull->up, named service --no-deps, host path
#     rewrite/link, ingress alias reattach, token only on stdin, pull failure;
#   - published artifact per service: anideck->ANIME_IMAGE, hub->HUB_IMAGE,
#     player->PLAYER_IMAGE+PLAYER_VERSION, explicit DEPLOY_ARTIFACT_ENV;
#     digest/immutable ref validation (mutable/:local/local-without-opt-in and
#     digest mismatches are exit 64 before any docker touch);
#   - post-up identity proof: RepoDigests must contain repo@remote_digest (or
#     image id equals local_image_id) even when health is 200;
#   - health gate JSON payload assertions (status/db/hub/version): HTTP 200
#     with db down or wrong version fails and rolls back;
#   - rollback restores previous ref/image + re-verifies health and digest;
#     rollback failures return 22;
#   - local prune uses the deployed service repository and never runs on a
#     failed identity/health/rollback path.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/deploy.sh"

SERVICE="anideck"
PROJECT="media"
REGISTRY="ghcr.io"
USER="ravileal"
TOKEN="s3cr3t-registry-token"
IMG_BEFORE="sha256:$(printf 'a%.0s' {1..64})"
IMG_AFTER="sha256:$(printf 'b%.0s' {1..64})"
IMG_OLD="sha256:$(printf 'c%.0s' {1..64})"
IMG_OTHER="sha256:$(printf 'd%.0s' {1..64})"
CONTAINER="c0ffee123456"
REMOTE_DIGEST="sha256:$(printf '1%.0s' {1..64})"
PREV_DIGEST="sha256:$(printf '2%.0s' {1..64})"
ANIDEK_REPO="ghcr.io/ravileal/anideck-api"
PLAYER_REPO="ghcr.io/ravileal/liveplay"
HUB_REPO="ghcr.io/ravileal/nervature"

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
DIR="$STATE/ctr/stack"
HOST_DIR="$STATE/host/stack"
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
    if printf '%s' " $* " | grep -q 'Networks "'; then
      printf '%s\n' "${3:-}" >>"$state/net-format.log"
      net="$(printf '%s' "${3:-}" | sed -n 's/.*Networks "\([^"]*\)".*/\1/p')"
      expected=""
      [ -e "$state/net-expected" ] && expected="$(cat "$state/net-expected")"
      if [ -e "$state/net-attached" ] && [ "$net" = "${expected:-$net}" ]; then
        cat "$state/net-aliases"
      fi
    elif printf '%s' " $* " | grep -q 'Config.Image'; then
      cat "$state/config-image"
    else
      cat "$state/image"
    fi
    ;;
  image)
    # image inspect --format ... <id>
    fmt=""; id=""
    for a in "$@"; do
      case "$a" in
        *RepoDigests*|*\.Id*) fmt="$a" ;;
      esac
      id="$a"
    done
    if printf '%s' "$fmt" | grep -q 'RepoDigests'; then
      f="$state/repo-digests-$id"
      [ -f "$f" ] && cat "$f"
    elif printf '%s' "$fmt" | grep -q '\.Id'; then
      printf '%s\n' "$id"
    fi
    ;;
  network)
    case "${2:-}" in
      disconnect)
        echo disconnect >>"$state/calls.log"
        rm -f "$state/net-attached" "$state/net-aliases"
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
      ps)
        [ -f "$state/no-container" ] && exit 0
        cat "$state/container"
        ;;
      pull)
        if [ -e "$state/fail-pull" ]; then
          echo "fake docker: pull failed" >&2
          exit 1
        fi
        echo pull >>"$state/calls.log"
        ;;
      up)
        echo up >>"$state/calls.log"
        target=""
        if [ -n "${PLAYER_IMAGE:-}" ]; then
          target="${PLAYER_IMAGE}:${PLAYER_VERSION:-}"
        elif [ -n "${HUB_IMAGE:-}" ]; then
          target="$HUB_IMAGE"
        elif [ -n "${ANIME_IMAGE:-}" ]; then
          target="$ANIME_IMAGE"
        elif [ -n "${TRANSLATOR_IMAGE:-}" ]; then
          target="$TRANSLATOR_IMAGE"
        fi
        [ -n "$target" ] || target="$(cat "$state/next-ref" 2>/dev/null || true)"
        mapped=""
        if [ -n "$target" ] && [ -f "$state/ref-map" ]; then
          mapped="$(awk -v r="$target" '$1 == r {print $2; exit}' "$state/ref-map")"
        fi
        if [ -z "$mapped" ] && [ -n "$target" ] && [ "$target" = "$(cat "$state/prev-ref" 2>/dev/null || true)" ]; then
          mapped="$(cat "$state/prev-image" 2>/dev/null || true)"
        fi
        if [ -n "$mapped" ]; then
          printf '%s\n' "$mapped" >"$state/image"
        else
          cp "$state/next-image" "$state/image"
        fi
        if [ -n "$target" ]; then
          printf '%s\n' "$target" >"$state/config-image"
        fi
        printf '%s\n' "$target" >>"$state/up-refs.log"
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
cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
url="${!#}"
printf '%s\n' "$*" >>"$state/curl.log"
if [ -f "$state/health-fail-count" ]; then
  n="$(cat "$state/health-fail-count")"
  if [ "$n" -gt 0 ]; then
    printf '%s\n' "$((n - 1))" >"$state/health-fail-count"
    exit 7
  fi
fi
if [ -f "$state/health-down-count" ]; then
  n="$(cat "$state/health-down-count")"
  if [ "$n" -gt 0 ]; then
    printf '%s\n' "$((n - 1))" >"$state/health-down-count"
    [ -f "$state/health-down-body" ] && cat "$state/health-down-body"
    exit 0
  fi
fi
if [ -f "$state/health-body" ]; then
  cat "$state/health-body"
  exit 0
fi
if [ "$url" = "http://127.0.0.1:9/health" ]; then
  exit 7
fi
exit 7
EOF
cat >"$STATE/bin/wget" <<'EOF'
#!/bin/bash
exit 7
EOF
chmod +x "$STATE/bin/docker" "$STATE/bin/curl" "$STATE/bin/wget"

OUT="$STATE/out"
ERR="$STATE/err"

set_state() { # set_state <before-image> <after-image> [before-ref]
  rm -f "$STATE/fail-pull" "$STATE/no-container" "$STATE/health-body" \
    "$STATE/health-down-body" "$STATE/health-down-count" "$STATE/health-fail-count" \
    "$STATE/ref-map" "$STATE/next-ref" "$STATE"/repo-digests-*
  printf '%s\n' "$CONTAINER" >"$STATE/container"
  printf '%s\n' "$1" >"$STATE/image"
  printf '%s\n' "$1" >"$STATE/prev-image"
  printf '%s\n' "$2" >"$STATE/next-image"
  printf '%s\n' "${3:-$ANIDEK_REPO:v1.0.0}" >"$STATE/config-image"
  printf '%s\n' "${3:-$ANIDEK_REPO:v1.0.0}" >"$STATE/prev-ref"
}

write_images_preset() { # <repo>
  cat >"$STATE/images-preset" <<EOF
$1 $IMG_AFTER 2026-12-06 03:00:00 +0000 UTC
$1 $IMG_BEFORE 2026-12-06 02:00:00 +0000 UTC
$1 $IMG_OLD 2026-12-06 01:00:00 +0000 UTC
ghcr.io/other/service $IMG_OTHER 2026-12-06 01:30:00 +0000 UTC
EOF
}

expect_rmi() {
  if grep -Fxq "$2" "$STATE/rmi.log"; then ok "$1: rmi $2"; else fail "$1: did not rmi $2"; fi
}
expect_no_rmi() {
  if grep -Fxq "$2" "$STATE/rmi.log"; then fail "$1: unexpectedly rmi $2"; else ok "$1: did not rmi $2"; fi
}

run_deploy() {
  : >"$STATE/argv.log"
  : >"$STATE/calls.log"
  : >"$STATE/login.stdin"
  : >"$STATE/rmi.log"
  : >"$STATE/up-refs.log"
  : >"$STATE/curl.log"
  rm -f "$STATE/images-list" "$STATE/rmi-fail"
  if [ -e "$STATE/images-preset" ]; then
    cp "$STATE/images-preset" "$STATE/images-list"
    rm -f "$STATE/images-preset"
  fi
  if [ -e "$STATE/rmi-fail-preset" ]; then
    cp "$STATE/rmi-fail-preset" "$STATE/rmi-fail"
    rm -f "$STATE/rmi-fail-preset"
  fi
  rm -rf "$HOST_DIR"
  rm -f "$STATE/net-attached" "$STATE/net-aliases" "$STATE/net-container" \
    "$STATE/net-expected" "$STATE/net-format.log" "$STATE/fail-connect"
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
    unset DEPLOY_PROJECT DEPLOY_SERVICE DEPLOY_DIR DEPLOY_STACK_DIR DEPLOY_FILES \
      DEPLOY_REGISTRY DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN \
      INGRESS_TRACKER_ALIAS INGRESS_NETWORK \
      DEPLOY_HEALTH_URL DEPLOY_HEALTH_RETRIES DEPLOY_HEALTH_DELAY \
      DEPLOY_HEALTH_REQUIRE DEPLOY_HEALTH_EXPECT_VERSION DEPLOY_HEALTH_VERSION_FROM_ARTIFACT \
      DEPLOY_USE_ARTIFACT EVENT_HUB_ARTIFACT DEPLOY_ARTIFACT_ENV DEPLOY_ARTIFACT_ALLOW_LOCAL \
      DEPLOY_PRUNE_OLD_IMAGES DEPLOY_KEEP_PREVIOUS_IMAGES \
      ANIME_IMAGE HUB_IMAGE PLAYER_IMAGE PLAYER_VERSION TRANSLATOR_IMAGE
    export DEPLOY_DIR="$DIR"
    export DEPLOY_STACK_DIR="$HOST_DIR"
    export DEPLOY_FILES="$FILES"
    for assignment in "$@"; do
      export "$assignment"
    done
    PATH="$STATE/bin:$PATH" bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR" || RC=$?
}

expect_rc() {
  if [ "$RC" = "$2" ]; then ok "$1: exit $2"; else fail "$1: exit $RC (wanted $2)"; fi
}
expect_stdout() {
  if [ "$(cat "$OUT")" = "$2" ] && [ "$(wc -l <"$OUT")" = "1" ]; then
    ok "$1: stdout is exactly '$2'"
  else
    fail "$1: stdout is '$(cat "$OUT")'"
  fi
}
expect_empty_stdout() {
  if [ -s "$OUT" ]; then fail "$1: stdout not empty: $(cat "$OUT")"; else ok "$1: stdout empty"; fi
}
expect_no_docker() {
  if [ -s "$STATE/argv.log" ]; then fail "$1: docker was invoked: $(cat "$STATE/argv.log")"; else ok "$1: docker never invoked"; fi
}
expect_err_contains() {
  if grep -Fq -- "$2" "$ERR"; then ok "$1: stderr contains '$2'"; else fail "$1: stderr missing '$2' (got: $(tr '\n' '|' <"$ERR"))"; fi
}
expect_err_not_contains() {
  if grep -Fq -- "$2" "$ERR"; then fail "$1: stderr unexpectedly contains '$2'"; else ok "$1: stderr lacks '$2'"; fi
}
calls() { cat "$STATE/calls.log"; }

published_artifact() { # published_artifact <repo> <version> <digest> <ref>
  jq -nc --arg repo "$1" --arg v "$2" --arg d "$3" --arg ref "$4" --arg ld "$IMG_AFTER" --arg rcpt "$4" \
    '{kind:"image",stage:"publish",ref:$ref,local_image_id:$ld,remote_digest:$d,digest:$d,
      version:$v,commit:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",channel:"stable",
      tags:{("v"+$v):$d},published:true,status:"found",pipeline:"release",run_id:"r1"}'
}

set_ref_map() { # set_ref_map <ref> <image-id> [more pairs...]
  : >"$STATE/ref-map"
  while [ "$#" -ge 2 ]; do
    printf '%s %s\n' "$1" "$2" >>"$STATE/ref-map"
    shift 2
  done
}

# ---------- 1. same image before and after ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" DEPLOY_REGISTRY_USER="$USER" DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "unchanged" 0
expect_stdout "unchanged" "deploy: unchanged"

# ---------- 2. new image after up ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" DEPLOY_REGISTRY_USER="$USER" DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "recreated" 0
expect_stdout "recreated" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"

# ---------- 3. login before pull, pull before up; up named/--no-deps ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" DEPLOY_REGISTRY_USER="$USER" DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "order" 0
if [ "$(calls | tr '\n' ' ')" = "login pull up " ]; then ok "order: login -> pull -> up"; else fail "order: calls were '$(calls | tr '\n' ' ')'"; fi
if awk '/^argv compose / && / ps -q '"$SERVICE"'$/' "$STATE/argv.log" | grep -q .; then ok "order: ps uses -q and the named service"; else fail "order: no 'compose ... ps -q $SERVICE'"; fi
if awk '/^argv compose / && / pull /' "$STATE/argv.log" | grep -q " pull $SERVICE\$"; then ok "order: pull targets the named service"; else fail "order: no 'compose ... pull $SERVICE'"; fi
up_calls=$(awk '/^argv compose / && / up /' "$STATE/argv.log")
if [ -n "$up_calls" ] && [ -z "$(printf '%s\n' "$up_calls" | grep -v -- " up -d --no-deps $SERVICE\$")" ]; then
  ok "order: every up is 'up -d --no-deps $SERVICE'"
else
  fail "order: an up call lacks --no-deps/named service"
fi

# ---------- 4. compose paths + host link ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" DEPLOY_REGISTRY_USER="$USER" DEPLOY_REGISTRY_TOKEN="$TOKEN"
expect_rc "paths" 0
compose_calls=$(grep '^argv compose ' "$STATE/argv.log")
if [ -n "$compose_calls" ] && [ -z "$(printf '%s\n' "$compose_calls" | grep -v -- "--project-directory $HOST_DIR ")" ]; then
  ok "paths: every compose call uses --project-directory $HOST_DIR"
else
  fail "paths: a compose call lacks --project-directory $HOST_DIR"
fi
if [ -n "$compose_calls" ] && [ -z "$(printf '%s\n' "$compose_calls" | grep -v -- "--env-file $HOST_DIR/.env ")" ]; then
  ok "paths: every compose call uses --env-file $HOST_DIR/.env"
else
  fail "paths: a compose call lacks --env-file $HOST_DIR/.env"
fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $HOST_DIR/docker-compose.yml"; then ok "paths: base file rewritten to host path"; else fail "paths: base file not rewritten"; fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $HOST_DIR/docker-compose.headless.yml"; then ok "paths: override file rewritten to host path"; else fail "paths: override file not rewritten"; fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $DIR/"; then fail "paths: an -f entry still points inside container dir"; else ok "paths: no -f entry points inside container dir"; fi
if printf '%s\n' "$compose_calls" | grep -qF -- "-f $EXTRA_FILE"; then ok "paths: entry outside both dirs passed unchanged"; else fail "paths: outside entry rewritten"; fi
if [ -L "$HOST_DIR" ] && [ "$(readlink "$HOST_DIR")" = "$DIR" ]; then ok "host-link: host path is a symlink to container stack"; else fail "host-link: host path link wrong"; fi
expect_err_contains "host-link" "host project dir $HOST_DIR -> $DIR"

# ---------- 5. ingress alias reattached after up ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" DEPLOY_REGISTRY_USER="$USER" DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  INGRESS_TRACKER_ALIAS="anime2-tracker"
expect_rc "ingress" 0
expect_stdout "ingress" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
if grep -qF -- "network connect --alias anime2-tracker ingress $CONTAINER" "$STATE/argv.log"; then ok "ingress: connects alias on ingress"; else fail "ingress: no connect call"; fi
if grep -qF -- "network disconnect -f ingress $CONTAINER" "$STATE/argv.log"; then ok "ingress: detaches stale attachment first"; else fail "ingress: no disconnect call"; fi
if grep -Fq "ingress: $CONTAINER -> anime2-tracker" "$ERR"; then ok "ingress: stderr reports reattachment"; else fail "ingress: stderr missing report"; fi
if grep -Fq "container is not connected to network" "$ERR"; then fail "ingress: expected disconnect failure leaked"; else ok "ingress: disconnect error silent"; fi
up_line=$(grep -n -- '^argv compose .* up -d --no-deps ' "$STATE/argv.log" | tail -n1 | cut -d: -f1)
connect_line=$(grep -n -- '^argv network connect ' "$STATE/argv.log" | tail -n1 | cut -d: -f1)
if [ -n "$up_line" ] && [ -n "$connect_line" ] && [ "$connect_line" -gt "$up_line" ]; then ok "ingress: connect happens after up"; else fail "ingress: connect not after up"; fi

# ---------- 6. alias already present: no network calls ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
printf 'anime2-tracker\n' >"$STATE/net-preset-alias"
printf 'traefik-ingress\n' >"$STATE/net-preset-network"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" DEPLOY_REGISTRY_USER="$USER" DEPLOY_REGISTRY_TOKEN="$TOKEN" \
  INGRESS_TRACKER_ALIAS="anime2-tracker" INGRESS_NETWORK="traefik-ingress"
expect_rc "ingress-present" 0
if grep -q -- '^argv network ' "$STATE/argv.log"; then fail "ingress-present: network called"; else ok "ingress-present: no network calls"; fi
if grep -Fq 'Networks "traefik-ingress"' "$STATE/net-format.log"; then ok "ingress-present: inspect targets INGRESS_NETWORK"; else fail "ingress-present: inspect network wrong"; fi
if grep -Fq "ingress: $CONTAINER already has alias anime2-tracker" "$ERR"; then ok "ingress-present: reports existing alias"; else fail "ingress-present: missing alias report"; fi

# ---------- 7. no alias configured ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE"
expect_rc "ingress-off" 0
if grep -q -- '^argv network ' "$STATE/argv.log"; then fail "ingress-off: network called"; else ok "ingress-off: no network calls"; fi

# ---------- 8. connect failure fatal ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
touch "$STATE/net-preset-fail-connect"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  INGRESS_TRACKER_ALIAS="anime2-tracker"
expect_rc "ingress-fail" 1
expect_empty_stdout "ingress-fail"

# ---------- 9. missing service / stack dir: exit 64, docker untouched ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT"
expect_rc "no-service" 64
expect_empty_stdout "no-service"
expect_no_docker "no-service"

set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" DEPLOY_STACK_DIR=
expect_rc "no-stack-dir" 64
expect_empty_stdout "no-stack-dir"
expect_err_contains "no-stack-dir" "DEPLOY_STACK_DIR"
expect_no_docker "no-stack-dir"

# ---------- 10. token stdin only ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_REGISTRY="$REGISTRY" DEPLOY_REGISTRY_USER="$USER" DEPLOY_REGISTRY_TOKEN="$TOKEN"
if [ "$(cat "$STATE/login.stdin")" = "$TOKEN" ]; then ok "token-stdin: login stdin is exact token"; else fail "token-stdin: login stdin wrong"; fi
if grep -Fq -- "login $REGISTRY --username $USER --password-stdin" "$STATE/argv.log"; then ok "token-stdin: login argv shape"; else fail "token-stdin: login argv shape missing"; fi
if grep -Fq "Login Succeeded" "$ERR"; then ok "token-stdin: login banner on stderr"; else fail "token-stdin: banner missing"; fi
if grep -Fq -- "$TOKEN" "$STATE/argv.log" "$OUT" "$ERR"; then fail "token-stdin: token leaked"; else ok "token-stdin: token in no argv/stdout/stderr"; fi

# ---------- 11. no credentials / partial ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" DEPLOY_REGISTRY="$REGISTRY"
expect_rc "no-credentials" 0
if grep -qx login "$STATE/calls.log"; then fail "no-credentials: login happened"; else ok "no-credentials: no login"; fi
if grep -qx pull "$STATE/calls.log" && grep -qx up "$STATE/calls.log"; then ok "no-credentials: pull and up still run"; else fail "no-credentials: pull/up missing"; fi

set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" DEPLOY_REGISTRY_USER="$USER"
expect_rc "partial-creds" 0
if grep -qx login "$STATE/calls.log"; then fail "partial-creds: login happened"; else ok "partial-creds: no login"; fi

# ---------- 12. pull failure ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
touch "$STATE/fail-pull"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE"
expect_rc "pull-fail" 1
expect_empty_stdout "pull-fail"
if grep -qx up "$STATE/calls.log"; then fail "pull-fail: up ran after failed pull"; else ok "pull-fail: no up"; fi

# ---------- 13. published artifact -> anideck maps ANIME_IMAGE, digest-pinned ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n%s\n' "$ANIDEK_REPO@$REMOTE_DIGEST" "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
ART_PUB=$(published_artifact "$ANIDEK_REPO" "1.2.3" "$REMOTE_DIGEST" "$ANIDEK_REPO@$REMOTE_DIGEST")
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PUB"
expect_rc "artifact-anideck" 0
expect_stdout "artifact-anideck" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
expect_err_contains "artifact-anideck" "ANIME_IMAGE=$ANIDEK_REPO@$REMOTE_DIGEST"
if [ "$(sed -n '1p' "$STATE/up-refs.log")" = "$ANIDEK_REPO@$REMOTE_DIGEST" ]; then
  ok "artifact-anideck: compose up received ANIME_IMAGE=repo@digest"
else
  fail "artifact-anideck: up ref '$(sed -n '1p' "$STATE/up-refs.log")'"
fi
if grep -Fq "ANIME_IMAGE=$ANIDEK_REPO@$REMOTE_DIGEST" "$ERR"; then ok "artifact-anideck: ANIME_IMAGE exported"; else fail "artifact-anideck: env report missing"; fi
expect_err_contains "artifact-anideck" "artifact identity ok"

# ---------- 14. published artifact -> hub maps HUB_IMAGE ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$HUB_REPO@$PREV_DIGEST"
printf '%s\n' "$HUB_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$HUB_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$HUB_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$HUB_REPO@$PREV_DIGEST" "$IMG_BEFORE"
ART_HUB=$(published_artifact "$HUB_REPO" "2.0.0" "$REMOTE_DIGEST" "$HUB_REPO@$REMOTE_DIGEST")
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="hub" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_HUB"
expect_rc "artifact-hub" 0
expect_err_contains "artifact-hub" "HUB_IMAGE=$HUB_REPO@$REMOTE_DIGEST"
if [ "$(sed -n '1p' "$STATE/up-refs.log")" = "$HUB_REPO@$REMOTE_DIGEST" ]; then ok "artifact-hub: compose up received HUB_IMAGE"; else fail "artifact-hub: up ref wrong"; fi

# ---------- 15. published artifact -> player maps PLAYER_IMAGE + PLAYER_VERSION and checks digest ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17"
printf '%s\n' "$PLAYER_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$PLAYER_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$PLAYER_REPO:v0.7.0" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17" "$IMG_BEFORE"
ART_PLAYER=$(published_artifact "$PLAYER_REPO" "0.7.0" "$REMOTE_DIGEST" "$PLAYER_REPO@$REMOTE_DIGEST")
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="player" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PLAYER"
expect_rc "artifact-player" 0
expect_err_contains "artifact-player" "PLAYER_IMAGE=$PLAYER_REPO PLAYER_VERSION=v0.7.0"
if [ "$(sed -n '1p' "$STATE/up-refs.log")" = "$PLAYER_REPO:v0.7.0" ]; then
  ok "artifact-player: compose up used repo:immutable-version"
else
  fail "artifact-player: up ref '$(sed -n '1p' "$STATE/up-refs.log")'"
fi

# ---------- 16. explicit DEPLOY_ARTIFACT_ENV overrides the map ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
run_deploy \
  DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="anideck" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PUB" \
  DEPLOY_ARTIFACT_ENV="HUB_IMAGE"
expect_rc "artifact-explicit-env" 0
expect_err_contains "artifact-explicit-env" "HUB_IMAGE=$ANIDEK_REPO@$REMOTE_DIGEST"
if [ "$(sed -n '1p' "$STATE/up-refs.log")" = "$ANIDEK_REPO@$REMOTE_DIGEST" ]; then ok "artifact-explicit-env: HUB_IMAGE was exported"; else fail "artifact-explicit-env: wrong up ref"; fi

# ---------- 17. artifact negative validation: exit 64, docker untouched ----------
artifact_reject() { # <label> <artifact-json> [extra env...]
  local label="$1" art="$2"; shift 2
  set_state "$IMG_BEFORE" "$IMG_AFTER"
  run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="anideck" \
    DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$art" "$@"
  expect_rc "$label" 64
  expect_empty_stdout "$label"
  expect_no_docker "$label"
}
artifact_reject "artifact-invalid-json" '{not-json'
artifact_reject "artifact-source-kind" '{"kind":"source","ref":"https://example.com/x.git","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","published":false}'
artifact_reject "artifact-local-missing-identity" '{"kind":"image","ref":"anideck-api:local","published":false}'
artifact_reject "artifact-missing-remote-digest" '{"kind":"image","ref":"ghcr.io/ravileal/anideck-api:v1.2.3","version":"1.2.3","tags":{"v1.2.3":"'"$REMOTE_DIGEST"'"},"published":true}'
artifact_reject "artifact-local-tag-published" '{"kind":"image","ref":"ghcr.io/ravileal/anideck-api:local","remote_digest":"'"$REMOTE_DIGEST"'","version":"1.2.3","tags":{},"published":true}'
artifact_reject "artifact-latest-published" '{"kind":"image","ref":"ghcr.io/ravileal/anideck-api:latest","remote_digest":"'"$REMOTE_DIGEST"'","version":"1.2.3","tags":{"latest":"'"$REMOTE_DIGEST"'"},"published":true}'
artifact_reject "artifact-digest-ref-mismatch" '{"kind":"image","ref":"ghcr.io/ravileal/anideck-api@sha256:'"$(printf '9%.0s' {1..64})"'","remote_digest":"'"$REMOTE_DIGEST"'","version":"1.2.3","tags":{},"published":true}'
artifact_reject "artifact-tag-map-mismatch" '{"kind":"image","ref":"ghcr.io/ravileal/anideck-api:v1.2.3","remote_digest":"'"$REMOTE_DIGEST"'","version":"1.2.3","tags":{"v1.2.3":"sha256:'"$(printf '8%.0s' {1..64})"'"},"published":true}'
artifact_reject "artifact-bad-local-id" '{"kind":"image","ref":"anideck-api:local","local_image_id":"not-a-digest","published":false}' DEPLOY_ARTIFACT_ALLOW_LOCAL=1
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="unknown-svc" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PUB"
expect_rc "artifact-unknown-service" 64
expect_err_contains "artifact-unknown-service" "no artifact env mapping"
expect_no_docker "artifact-unknown-service"

# ---------- 18. local artifact common opt-in (identity = local_image_id) ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
set_ref_map "anideck-api:local" "$IMG_AFTER"
ART_LOCAL='{"kind":"image","ref":"anideck-api:local","local_image_id":"'"$IMG_AFTER"'","version":"","commit":"","published":false,"tags":[],"remote_digest":"","status":"found"}'
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="anideck" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_LOCAL"
expect_rc "artifact-local-ok" 0
expect_stdout "artifact-local-ok" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
expect_err_contains "artifact-local-ok" "local_id=$IMG_AFTER"

# local artifact injected by DEPLOY_ARTIFACT_ENV without the explicit flag is refused
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="anideck" \
  DEPLOY_ARTIFACT_ENV="ANIME_IMAGE" EVENT_HUB_ARTIFACT="$ART_LOCAL"
expect_rc "artifact-local-needs-optin" 64
expect_no_docker "artifact-local-needs-optin"
expect_err_contains "artifact-local-needs-optin" "DEPLOY_USE_ARTIFACT=1"

# local artifact still honors the legacy ALLOW_LOCAL opt-in
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="anideck" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_LOCAL" DEPLOY_ARTIFACT_ALLOW_LOCAL=1
expect_rc "artifact-local-allow-local" 0

# unpublished remote capture: pins repo@remote_digest and verifies RepoDigests
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
ART_CAPTURE_REMOTE='{"kind":"image","ref":"ghcr.io/ravileal/anideck-api:latest","digest":"'"$REMOTE_DIGEST"'","remote_digest":"'"$REMOTE_DIGEST"'","local_image_id":"","version":"","commit":"","published":false,"tags":[],"status":"found"}'
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="anideck" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_CAPTURE_REMOTE"
expect_rc "artifact-remote-capture" 0
expect_stdout "artifact-remote-capture" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
expect_err_contains "artifact-remote-capture" "ANIME_IMAGE=$ANIDEK_REPO@$REMOTE_DIGEST"
if [ "$(sed -n '1p' "$STATE/up-refs.log")" = "$ANIDEK_REPO@$REMOTE_DIGEST" ]; then
  ok "artifact-remote-capture: mutable capture tag was pinned to repo@digest"
else
  fail "artifact-remote-capture: up ref '$(sed -n '1p' "$STATE/up-refs.log")'"
fi

# promote/smoke artifact wraps image_artifact: deploy unwraps it
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
ART_PROMOTE=$(jq -nc --argjson img "$ART_PUB" --arg d "$REMOTE_DIGEST" \
  '{kind:"promote",stage:"promote",passed:true,result:"promoted",digest:$d,image_artifact:$img}')
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="anideck" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PROMOTE"
expect_rc "artifact-promote-unwrap" 0
expect_stdout "artifact-promote-unwrap" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
expect_err_contains "artifact-promote-unwrap" "ANIME_IMAGE=$ANIDEK_REPO@$REMOTE_DIGEST"

# ---------- 19. negative: divergent digest despite healthy 200 -> rollback -> exit 20 ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@sha256:$(printf '7%.0s' {1..64})" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
printf '{"ready":true}\n' >"$STATE/health-body"
ART_BAD_DIGEST=$(published_artifact "$ANIDEK_REPO" "1.2.3" "$REMOTE_DIGEST" "$ANIDEK_REPO@$REMOTE_DIGEST")
write_images_preset "$ANIDEK_REPO"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_BAD_DIGEST" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0
expect_rc "digest-mismatch-health200" 20
expect_empty_stdout "digest-mismatch-health200"
expect_err_contains "digest-mismatch-health200" "healthcheck ok (new 1/1)"
expect_err_contains "digest-mismatch-health200" "identity-mismatch"
expect_err_contains "digest-mismatch-health200" "rolled back to $ANIDEK_REPO@$PREV_DIGEST"
if [ "$(cat "$STATE/image")" = "$IMG_BEFORE" ]; then ok "digest-mismatch-health200: container restored to previous image"; else fail "digest-mismatch-health200: container image $(cat "$STATE/image")"; fi
if [ "$(sed -n '2p' "$STATE/up-refs.log")" = "$ANIDEK_REPO@$PREV_DIGEST" ]; then ok "digest-mismatch-health200: rollback up used previous ref"; else fail "digest-mismatch-health200: rollback ref '$(sed -n '2p' "$STATE/up-refs.log")'"; fi
expect_no_rmi "digest-mismatch-health200: prune blocked" "$IMG_OLD"
expect_err_contains "digest-mismatch-health200" "healthcheck ok (rollback"

# ---------- 20. negative: rollback digest verification fails -> exit 22 ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@sha256:$(printf '6%.0s' {1..64})" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@sha256:$(printf '5%.0s' {1..64})" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_BAD_DIGEST"
expect_rc "rollback-digest-bad" 22
expect_err_contains "rollback-digest-bad" "rollback-failed: restored image digest does not include"
expect_no_rmi "rollback-digest-bad: prune blocked" "$IMG_OLD"

# ---------- 21. health JSON assertions: positive status/db/hub/version ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
printf '{"status":"ok","db":"ok","hub":"ok","version":"1.2.3"}\n' >"$STATE/health-body"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PUB" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="status=ok,db=ok,hub=ok" DEPLOY_HEALTH_EXPECT_VERSION="1.2.3"
expect_rc "health-json-ok" 0
expect_err_contains "health-json-ok" "healthcheck ok (new 1/1)"
expect_err_contains "health-json-ok" "ANIME_IMAGE=$ANIDEK_REPO@$REMOTE_DIGEST"

# ---------- 22. negative: HTTP 200 with db=down fails health, rolls back -> exit 21 ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
printf '{"status":"ok","db":"ok","hub":"ok","version":"1.2.3"}\n' >"$STATE/health-body"
printf '{"status":"ok","db":"down","hub":"ok","version":"1.2.3"}\n' >"$STATE/health-down-body"
printf '1\n' >"$STATE/health-down-count"
write_images_preset "$ANIDEK_REPO"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PUB" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="status=ok,db=ok,hub=ok" DEPLOY_HEALTH_EXPECT_VERSION="1.2.3"
expect_rc "health-db-down" 21
expect_empty_stdout "health-db-down"
expect_err_contains "health-db-down" "health-require-mismatch db=ok (got down)"
expect_err_contains "health-db-down" "health-failed: health-require-mismatch"
expect_err_contains "health-db-down" "rolled back to $ANIDEK_REPO@$PREV_DIGEST"
if [ "$(cat "$STATE/image")" = "$IMG_BEFORE" ]; then ok "health-db-down: previous image restored"; else fail "health-db-down: image $(cat "$STATE/image")"; fi
expect_no_rmi "health-db-down: prune blocked" "$IMG_OLD"

# ---------- 23. negative: non-JSON 200 with require fails named ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
printf '{"status":"ok","db":"ok","hub":"ok"}\n' >"$STATE/health-body"
printf 'not-json\n' >"$STATE/health-down-body"
printf '1\n' >"$STATE/health-down-count"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="status=ok,db=ok,hub=ok"
expect_rc "health-non-json" 21
expect_err_contains "health-non-json" "health-json-invalid"

# ---------- 24. negative: wrong version in health JSON fails named ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
printf '{"status":"ok","db":"ok","hub":"ok","version":"1.2.3"}\n' >"$STATE/health-body"
printf '{"status":"ok","db":"ok","hub":"ok","version":"9.9.9"}\n' >"$STATE/health-down-body"
printf '1\n' >"$STATE/health-down-count"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="status=ok,db=ok,hub=ok" DEPLOY_HEALTH_EXPECT_VERSION="1.2.3"
expect_rc "health-version-mismatch" 21
expect_err_contains "health-version-mismatch" "health-version-mismatch expected=1.2.3 got=9.9.9"

# ---------- 25. negative: rollback health stays red -> exit 22 ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
printf '{"status":"ok","db":"ok","hub":"ok"}\n' >"$STATE/health-body"
printf '{"status":"ok","db":"down","hub":"ok"}\n' >"$STATE/health-down-body"
printf '10\n' >"$STATE/health-down-count"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="status=ok,db=ok,hub=ok"
expect_rc "rollback-health-red" 22
expect_err_contains "rollback-health-red" "rollback-failed: previous version health red"

# ---------- 26. player rollback restores PLAYER_IMAGE + PLAYER_VERSION ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17"
printf '%s\n' "$PLAYER_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$PLAYER_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$PLAYER_REPO:v0.7.0" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17" "$IMG_BEFORE"
printf '{"ok":true,"version":"v0.7.0"}\n' >"$STATE/health-body"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="player" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PLAYER" \
  DEPLOY_HEALTH_URL="http://player/api/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="ok=true" DEPLOY_HEALTH_EXPECT_VERSION="v0.8.0"
expect_rc "player-rollback" 21
if [ "$(sed -n '2p' "$STATE/up-refs.log")" = "$PLAYER_REPO:v0.6.17" ]; then
  ok "player-rollback: restored PLAYER_IMAGE:VERSION from previous ref"
else
  fail "player-rollback: rollback up ref '$(sed -n '2p' "$STATE/up-refs.log")'"
fi
if [ "$(cat "$STATE/image")" = "$IMG_BEFORE" ]; then ok "player-rollback: previous image restored"; else fail "player-rollback: image wrong"; fi

# ---------- 26a. health version prefix: artifact 0.7.0 vs health v0.7.0 ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17"
printf '%s\n' "$PLAYER_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$PLAYER_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$PLAYER_REPO:v0.7.0" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17" "$IMG_BEFORE"
printf '{"ok":true,"version":"v0.7.0"}\n' >"$STATE/health-body"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="player" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PLAYER" \
  DEPLOY_HEALTH_URL="http://player/api/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_VERSION_FROM_ARTIFACT=1
expect_rc "health-version-prefix-artifact" 0
expect_stdout "health-version-prefix-artifact" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
expect_err_contains "health-version-prefix-artifact" "healthcheck ok (new 1/1)"
expect_err_contains "health-version-prefix-artifact" "PLAYER_VERSION=v0.7.0"
if [ "$(sed -n '1p' "$STATE/up-refs.log")" = "$PLAYER_REPO:v0.7.0" ]; then
  ok "health-version-prefix-artifact: up used PLAYER_VERSION=v0.7.0"
else
  fail "health-version-prefix-artifact: up ref '$(sed -n '1p' "$STATE/up-refs.log")'"
fi

# ---------- 26b. health version prefix: explicit v0.8.0 vs health 0.8.0 ----------
set_state "$IMG_BEFORE" "$IMG_AFTER"
printf '{"status":"ok","version":"0.8.0"}\n' >"$STATE/health-body"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_EXPECT_VERSION="v0.8.0"
expect_rc "health-version-prefix-explicit" 0
expect_stdout "health-version-prefix-explicit" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
expect_err_contains "health-version-prefix-explicit" "healthcheck ok (new 1/1)"

# ---------- 26c. health version prefix: mismatch keeps original values and rolls back ----------
set_state "$IMG_BEFORE" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17"
printf '%s\n' "$PLAYER_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$PLAYER_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$PLAYER_REPO:v0.7.0" "$IMG_AFTER" "$PLAYER_REPO:v0.6.17" "$IMG_BEFORE"
printf '{"ok":true,"version":"v0.7.1"}\n' >"$STATE/health-body"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="player" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PLAYER" \
  DEPLOY_HEALTH_URL="http://player/api/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="ok=true" DEPLOY_HEALTH_VERSION_FROM_ARTIFACT=1
expect_rc "health-version-prefix-mismatch" 21
expect_empty_stdout "health-version-prefix-mismatch"
expect_err_contains "health-version-prefix-mismatch" "health-version-mismatch expected=0.7.0 got=v0.7.1"
expect_err_contains "health-version-prefix-mismatch" "rolled back to $PLAYER_REPO:v0.6.17"
if [ "$(cat "$STATE/image")" = "$IMG_BEFORE" ]; then
  ok "health-version-prefix-mismatch: previous image restored"
else
  fail "health-version-prefix-mismatch: image $(cat "$STATE/image")"
fi
if [ "$(sed -n '2p' "$STATE/up-refs.log")" = "$PLAYER_REPO:v0.6.17" ]; then
  ok "health-version-prefix-mismatch: rollback up used previous ref"
else
  fail "health-version-prefix-mismatch: rollback ref '$(sed -n '2p' "$STATE/up-refs.log")'"
fi

# ---------- 27. prune uses deployed service repo (not ANIME_IMAGE decoy) ----------
write_images_preset "$HUB_REPO"
set_state "$IMG_BEFORE" "$IMG_AFTER" "$HUB_REPO@$PREV_DIGEST"
printf '%s\n' "$HUB_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
set_ref_map "$HUB_REPO@$REMOTE_DIGEST" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="hub" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_HUB" \
  ANIME_IMAGE="ghcr.io/other/decoy:latest"
expect_rc "prune-service-repo" 0
expect_rmi "prune-service-repo: oldest service image removed" "$IMG_OLD"
expect_no_rmi "prune-service-repo: previous kept" "$IMG_BEFORE"
expect_no_rmi "prune-service-repo: current kept" "$IMG_AFTER"
expect_no_rmi "prune-service-repo: other repo untouched" "$IMG_OTHER"

# ---------- 28. prune off / keep0 / refused / health fail ----------
write_images_preset "$ANIDEK_REPO"
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="$ANIDEK_REPO:latest" DEPLOY_PRUNE_OLD_IMAGES=0
expect_rc "prune-off" 0
expect_no_rmi "prune-off: oldest kept" "$IMG_OLD"
expect_no_rmi "prune-off: previous kept" "$IMG_BEFORE"

write_images_preset "$ANIDEK_REPO"
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="$ANIDEK_REPO:latest" DEPLOY_KEEP_PREVIOUS_IMAGES=0
expect_rc "prune-keep0" 0
expect_rmi "prune-keep0: previous removed" "$IMG_BEFORE"
expect_rmi "prune-keep0: oldest removed" "$IMG_OLD"
expect_no_rmi "prune-keep0: current kept" "$IMG_AFTER"

write_images_preset "$ANIDEK_REPO"
printf '%s\n' "$IMG_OLD" >"$STATE/rmi-fail-preset"
set_state "$IMG_BEFORE" "$IMG_AFTER"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="$ANIDEK_REPO:latest"
expect_rc "prune-refused" 0
expect_rmi "prune-refused: removal attempted" "$IMG_OLD"
expect_err_contains "prune-refused" "removal refused"

write_images_preset "$ANIDEK_REPO"
set_state "$IMG_BEFORE" "$IMG_AFTER"
printf '{"ready":true}\n' >"$STATE/health-body"
printf '1\n' >"$STATE/health-fail-count"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  ANIME_IMAGE="$ANIDEK_REPO:latest" \
  DEPLOY_HEALTH_URL="http://svc/health" \
  DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0
expect_rc "prune-health-fail" 21
expect_empty_stdout "prune-health-fail"
expect_no_rmi "prune-health-fail: previous kept for rollback" "$IMG_BEFORE"
expect_no_rmi "prune-health-fail: oldest kept" "$IMG_OLD"

# ---------- 29. config validation: health require without URL, bad entry ----------
set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_HEALTH_REQUIRE="status=ok"
expect_rc "health-require-no-url" 64
expect_no_docker "health-require-no-url"

set_state "$IMG_BEFORE" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_HEALTH_URL="http://svc/health" DEPLOY_HEALTH_REQUIRE="broken-entry"
expect_rc "health-require-bad" 64
expect_no_docker "health-require-bad"

# ---------- 30. local artifact (translator): skip pull, identity by local id, rollback keeps old tag ----------
ART_LOCAL_TRANSLATOR='{"kind":"image","ref":"translator:trace-42","local_image_id":"'"$IMG_AFTER"'","version":"","commit":"","published":false,"tags":[],"remote_digest":"","status":"found","pipeline":"translator-release","run_id":"42"}'
set_state "$IMG_BEFORE" "$IMG_AFTER" "translator:trace-41"
set_ref_map "translator:trace-42" "$IMG_AFTER" "translator:trace-41" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="translator" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_LOCAL_TRANSLATOR" \
  DEPLOY_ARTIFACT_ENV=TRANSLATOR_IMAGE
expect_rc "artifact-local-translator" 0
expect_stdout "artifact-local-translator" "deploy: recreated $(printf '%s' "${IMG_AFTER#sha256:}" | cut -c1-12)"
if grep -Eq -- 'argv compose .* pull ' "$STATE/argv.log"; then
  fail "artifact-local-translator: compose pull ran for local artifact"
else
  ok "artifact-local-translator: compose pull skipped for local artifact"
fi
if grep -Fq -- " up -d --no-deps translator" "$STATE/argv.log"; then
  ok "artifact-local-translator: compose up targets translator with --no-deps"
else
  fail "artifact-local-translator: up argv: $(cat "$STATE/argv.log")"
fi
if [ "$(sed -n '1p' "$STATE/up-refs.log")" = "translator:trace-42" ]; then
  ok "artifact-local-translator: compose up received TRANSLATOR_IMAGE=artifact.ref"
else
  fail "artifact-local-translator: up ref '$(sed -n '1p' "$STATE/up-refs.log")'"
fi
expect_err_contains "artifact-local-translator" "artifact identity ok (translator:trace-42)"
expect_err_contains "artifact-local-translator" "TRANSLATOR_IMAGE=translator:trace-42"

# published artifact still pulls before up
set_state "$IMG_BEFORE" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST"
printf '%s\n' "$ANIDEK_REPO@$REMOTE_DIGEST" >"$STATE/repo-digests-$IMG_AFTER"
printf '%s\n' "$ANIDEK_REPO@$PREV_DIGEST" >"$STATE/repo-digests-$IMG_BEFORE"
set_ref_map "$ANIDEK_REPO@$REMOTE_DIGEST" "$IMG_AFTER" "$ANIDEK_REPO@$PREV_DIGEST" "$IMG_BEFORE"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="$SERVICE" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_PUB"
expect_rc "artifact-published-pulls" 0
if grep -qx pull "$STATE/calls.log"; then
  ok "artifact-published-pulls: published artifact still runs compose pull"
else
  fail "artifact-published-pulls: pull missing from calls '$(calls | tr '\n' ' ')'"
fi

# health red on local artifact rolls back to previous tag/image and keeps old tag
set_state "$IMG_BEFORE" "$IMG_AFTER" "translator:trace-41"
set_ref_map "translator:trace-42" "$IMG_AFTER" "translator:trace-41" "$IMG_BEFORE"
printf '{"status":"ok"}\n' >"$STATE/health-body"
printf '{"status":"down"}\n' >"$STATE/health-down-body"
printf '1\n' >"$STATE/health-down-count"
write_images_preset "translator"
run_deploy DEPLOY_PROJECT="$PROJECT" DEPLOY_SERVICE="translator" \
  DEPLOY_USE_ARTIFACT=1 EVENT_HUB_ARTIFACT="$ART_LOCAL_TRANSLATOR" \
  DEPLOY_ARTIFACT_ENV=TRANSLATOR_IMAGE \
  DEPLOY_HEALTH_URL="http://translator/health" DEPLOY_HEALTH_RETRIES=1 DEPLOY_HEALTH_DELAY=0 \
  DEPLOY_HEALTH_REQUIRE="status=ok"
expect_rc "artifact-local-translator-rollback" 21
expect_empty_stdout "artifact-local-translator-rollback"
expect_err_contains "artifact-local-translator-rollback" "rolled back to translator:trace-41"
if [ "$(sed -n '2p' "$STATE/up-refs.log")" = "translator:trace-41" ]; then
  ok "artifact-local-translator-rollback: rollback up used previous tag translator:trace-41"
else
  fail "artifact-local-translator-rollback: rollback ref '$(sed -n '2p' "$STATE/up-refs.log")'"
fi
if [ "$(cat "$STATE/image")" = "$IMG_BEFORE" ]; then
  ok "artifact-local-translator-rollback: previous image restored"
else
  fail "artifact-local-translator-rollback: image $(cat "$STATE/image")"
fi
expect_no_rmi "artifact-local-translator-rollback: prune blocked" "$IMG_OLD"

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
