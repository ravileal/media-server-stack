#!/bin/bash
# ============================================================
# pipeline-smoke-image.test.sh — contract of scripts/pipeline-smoke-image.sh
#
# Real script + fake docker + fake curl (HTTP table in state/http.json).
# Covers positive profiles nervature/anideck/liveplay (health/version/
# dependency/contract assertions), negative health/dependency/contract, tag
# digest mismatch, pull/run failure, container cleanup, input rejects
# (unpublished/digest/latest/profile), and token hygiene (login stdin only).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-smoke-image.sh"

VERSION="1.2.3"
COMMIT=$(printf 'a%.0s' {1..40})
DIGEST="sha256:$(printf '1%.0s' {1..64})"
LOCAL_ID="sha256:$(printf 'c%.0s' {1..64})"
TOKEN="s3cr3t-smoke-token"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-smoke-test.XXXXXX")
export FAKE_STATE="$STATE"
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin"

cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
case "${1:-}" in
  login)
    cat >"$state/login-stdin" || true
    [ -e "$state/fail-login" ] && exit 1
    exit 0
    ;;
  pull)
    [ -e "$state/fail-pull" ] && { echo "fake docker: pull failed" >&2; exit 1; }
    exit 0
    ;;
  image)
    if [ "${2:-}" = "inspect" ]; then
      [ -e "$state/fail-inspect" ] && exit 1
      # target is always the last argument
      args=("$@"); target="${args[${#args[@]}-1]}"
      joined=" $* "
      if [[ "$joined" == *"RepoDigests"* ]]; then
        cat "$state/repo-digests"
      else
        printf '%s\n' "$(cat "$state/local-id" 2>/dev/null || printf 'sha256:%064d' 0)"
      fi
      exit 0
    fi
    exit 1
    ;;
  run)
    if [ -e "$state/fail-run" ]; then
      echo "fake docker: run failed" >&2
      exit 1
    fi
    printf 'container-id-123\n'
    exit 0
    ;;
  rm)
    exit 0
    ;;
  *)
    echo "fake docker: unexpected command $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$STATE/bin/docker"

cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/curl-argv.log"
outfile=""
wfmt=""
args=("$@")
prev=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then outfile="$a"; fi
  if [ "$prev" = "-w" ]; then wfmt="$a"; fi
  prev="$a"
done
last="${args[${#args[@]}-1]}"
path=$(printf '%s' "$last" | sed -E 's#^https?://[^/]+##')
[ -z "$path" ] && path="/"
entry=$(jq -c --arg p "$path" '.[$p] // empty' "$state/http.json" 2>/dev/null || true)
[ -z "$entry" ] && entry='{"status":"404","body":{}}'
if [ "$(printf '%s' "$entry" | jq -r '.fail // false')" = "true" ]; then
  exit 7
fi
status=$(printf '%s' "$entry" | jq -r '.status // "200"')
body=$(printf '%s' "$entry" | jq -r 'if has("body") then (.body | if type == "string" then . else tojson end) else "" end')
if [ -n "$outfile" ] && [ "$outfile" != "/dev/null" ]; then
  printf '%s' "$body" >"$outfile"
fi
case "$wfmt" in
  *'%{http_code}'*) printf '%s' "$status" ;;
esac
exit 0
EOF
chmod +x "$STATE/bin/curl"

printf '%s\n' "$LOCAL_ID" >"$STATE/local-id"
printf '{}\n' >"$STATE/http.json"

reset_http() { printf '{}\n' >"$STATE/http.json"; }
set_http() { # path status body_json
  jq --arg p "$1" --arg s "$2" --argjson b "$3" '.[$p] = {status:$s, body:$b}' "$STATE/http.json" >"$STATE/http.tmp"
  mv "$STATE/http.tmp" "$STATE/http.json"
}
set_http_fail() { # path
  jq --arg p "$1" '.[$p] = {fail:true}' "$STATE/http.json" >"$STATE/http.tmp"
  mv "$STATE/http.tmp" "$STATE/http.json"
}
set_digests() { # repo digest
  printf '%s@%s\n' "$1" "$2" >"$STATE/repo-digests"
}

make_artifact() { # repo version commit digest tag channel
  jq -nc --arg repo "$1" --arg version "$2" --arg commit "$3" --arg digest "$4" \
    --arg tag "$5" --arg channel "${6:-stable}" --arg local "$LOCAL_ID" '
    {kind:"image", stage:"publish", ref:($repo+"@"+$digest),
     local_image_id:$local, remote_digest:$digest, digest:$digest,
     version:$version, commit:$commit, channel:$channel,
     tags:{($tag):$digest}, published:true, status:"found",
     pipeline:"release", run_id:"evt-smoke-1"}'
}

OUT="$STATE/out"; ERR="$STATE/err"; ALL="$STATE/all-output.log"; RC=0
run_smoke() { # VAR=value... | fail-pull fail-run fail-inspect fail-login
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/curl-argv.log"; : >"$STATE/login-stdin"
  rm -f "$STATE/fail-pull" "$STATE/fail-run" "$STATE/fail-inspect" "$STATE/fail-login"
  for a in "$@"; do
    case "$a" in
      fail-pull) touch "$STATE/fail-pull" ;;
      fail-run) touch "$STATE/fail-run" ;;
      fail-inspect) touch "$STATE/fail-inspect" ;;
      fail-login) touch "$STATE/fail-login" ;;
    esac
  done
  set +e
  (
    unset EVENT_HUB_ARTIFACT PIPELINE_IMAGE_REPO PIPELINE_SMOKE_TAG \
      PIPELINE_SMOKE_PROFILE PIPELINE_SMOKE_CONTAINER_PORT \
      PIPELINE_SMOKE_BASE_URL PIPELINE_SMOKE_RUN_ARGS PIPELINE_SMOKE_WAIT_SECS \
      PIPELINE_SMOKE_POLL_INTERVAL PIPELINE_SMOKE_HTTP_TIMEOUT \
      PIPELINE_SMOKE_HEALTH_PATH PIPELINE_SMOKE_READY_PATH \
      PIPELINE_SMOKE_CONFIG_PATH PIPELINE_SMOKE_ROUTE \
      PIPELINE_SMOKE_MIN_CONTRACT PIPELINE_SMOKE_EXPECT_VERSION \
      PIPELINE_SMOKE_EXTRA_CMD PIPELINE_PUBLISH_TOKEN PIPELINE_PUBLISH_USER \
      GHCR_TOKEN PIPELINE_DOCKER PIPELINE_CURL PIPELINE_NAME EVENT_HUB_EVENT_ID
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_CURL="$STATE/bin/curl"
    export PIPELINE_SMOKE_BASE_URL="http://127.0.0.1:9"
    export PIPELINE_SMOKE_WAIT_SECS=0
    export PIPELINE_SMOKE_POLL_INTERVAL=0
    export PIPELINE_SMOKE_HTTP_TIMEOUT=1
    export PIPELINE_NAME="release-test"
    export EVENT_HUB_EVENT_ID="evt-smoke-1"
    for a in "$@"; do
      case "$a" in fail-pull|fail-run|fail-inspect|fail-login) continue ;; esac
      export "$a"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$ALL"
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$ERR")"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(cat "$OUT")" || ok "$1: stdout empty"; }
expect_stderr_names() { grep -Eqi -- "$2" "$ERR" && ok "$1: stderr names $2" || fail "$1: stderr missing '$2': $(cat "$ERR")"; }
estic() { # desc filter [jq args...]
  local desc="$1" filter="$2"; shift 2
  jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1 && ok "$desc" || fail "$desc (stdout: $(cat "$OUT"))"
}
docker_called_run() { grep -Eq -- 'argv run ' "$STATE/docker-argv.log" && ok "$1: container run invoked" || fail "$1: no docker run"; }
docker_cleanup_called() { grep -Eq -- 'argv rm -f pipeline-smoke-' "$STATE/docker-argv.log" && ok "$1: container cleanup invoked" || fail "$1: no container cleanup"; }

# ---------- 1. nervature positive (login via stdin + health/ready/route) ----------
NERVE_REPO="ghcr.io/ravileal/nervature"
NERVE_ART=$(make_artifact "$NERVE_REPO" "$VERSION" "$COMMIT" "$DIGEST" "v$VERSION" stable)
reset_http
set_http /health 200 '{"version":"1.2.3","status":"ok"}'
set_http /ready 200 '{"ready":true}'
set_http / 200 '{"ok":true}'
set_digests "$NERVE_REPO" "$DIGEST"
: >"$ALL"
run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART" GHCR_TOKEN="$TOKEN"
expect_rc "nervature-ok" 0
estic "nervature-ok: structured smoke passed with identity/checks/failures" \
  '.kind=="smoke" and .stage=="smoke" and .passed==true and .failures==[]
   and .version=="1.2.3" and .commit==$commit and .digest==$digest
   and .image==($repo+"@"+$digest) and .repo==$repo and .tag=="v1.2.3"
   and .channel=="stable" and .profile=="nervature"
   and ([.checks[] | select(.name=="health" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="ready" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="route" and .passed==true)] | length)==1' \
  --arg commit "$COMMIT" --arg digest "$DIGEST" --arg repo "$NERVE_REPO"
if [ "$(cat "$STATE/login-stdin")" = "$TOKEN" ]; then ok "nervature-ok: token sent to login via stdin"; else fail "nervature-ok: login stdin mismatch"; fi
if grep -Fq -- "pull $NERVE_REPO@$DIGEST" "$STATE/docker-argv.log" && grep -Fq -- "pull $NERVE_REPO:v$VERSION" "$STATE/docker-argv.log"; then
  ok "nervature-ok: pulls exact digest and exact tag"
else
  fail "nervature-ok: pull argv: $(cat "$STATE/docker-argv.log")"
fi
docker_called_run "nervature-ok"
docker_cleanup_called "nervature-ok"

# ---------- 2. anideck positive + negative dependencies ----------
ANIDECK_REPO="ghcr.io/ravileal/anideck-api"
ANIDECK_ART=$(make_artifact "$ANIDECK_REPO" "1.4.0" "$COMMIT" "$DIGEST" "v1.4.0" stable)
set_digests "$ANIDECK_REPO" "$DIGEST"
reset_http
set_http /health 200 '{"status":"ok","db":"ok","hub":"ok","version":"1.4.0"}'
set_http /config 200 '{"version":"1.4.0"}'
set_http /api/v1/series 200 '[]'
run_smoke EVENT_HUB_ARTIFACT="$ANIDECK_ART"
expect_rc "anideck-ok" 0
estic "anideck-ok: health/config/route passed" \
  '.passed==true and .profile=="anideck"
   and ([.checks[] | select(.passed==true and (.name=="health" or .name=="config" or .name=="route"))] | length)==3'

reset_http
set_http /health 200 '{"status":"ok","db":"down","hub":"ok","version":"1.4.0"}'
set_http /config 200 '{"version":"1.4.0"}'
set_http /api/v1/series 200 '[]'
run_smoke EVENT_HUB_ARTIFACT="$ANIDECK_ART"
expect_rc "anideck-db-down" 1
estic "anideck-db-down: HTTP 200 with db=down is red, passed:false, health named" \
  '.passed==false and (.failures | index("health")) != null
   and ([.checks[] | select(.name=="health" and .passed==false)] | length)==1'
docker_cleanup_called "anideck-db-down"

reset_http
set_http /health 200 '{"status":"ok","db":"ok","hub":"down","version":"1.4.0"}'
set_http /config 200 '{"version":"1.4.0"}'
set_http /api/v1/series 200 '[]'
run_smoke EVENT_HUB_ARTIFACT="$ANIDECK_ART"
expect_rc "anideck-hub-down" 1
estic "anideck-hub-down: HTTP 200 with hub=down is red" \
  '.passed==false and (.failures | index("health")) != null'

# ---------- 3. liveplay positive + negative contract ----------
LIVE_REPO="ghcr.io/ravileal/liveplay"
LIVE_ART=$(make_artifact "$LIVE_REPO" "0.6.17" "$COMMIT" "$DIGEST" "v0.6.17" stable)
set_digests "$LIVE_REPO" "$DIGEST"
reset_http
set_http /api/health 200 '{"ok":true,"version":"0.6.17","contract":2}'
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-ok" 0
estic "liveplay-ok: health version+contract passed" \
  '.passed==true and .profile=="liveplay"
   and ([.checks[] | select(.name=="health" and .passed==true)] | length)==1'

reset_http
set_http /api/health 200 '{"ok":true,"version":"0.6.17","contract":1}'
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-old-contract" 1
estic "liveplay-old-contract: contract below minimum is red" \
  '.passed==false and (.failures | index("health")) != null'

reset_http
set_http /api/health 200 '{"ok":true,"version":"0.6.0","contract":2}'
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-wrong-version" 1
estic "liveplay-wrong-version: version mismatch is red" \
  '.passed==false and (.failures | index("health")) != null'

# ---------- 4. nervature negative health identity / ready ----------
set_digests "$NERVE_REPO" "$DIGEST"
reset_http
set_http /health 200 '{"version":"9.9.9"}'
set_http /ready 200 '{}'
set_http / 200 '{}'
run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART"
expect_rc "nervature-wrong-version" 1
estic "nervature-wrong-version: wrong version is red" \
  '.passed==false and (.failures | index("health")) != null'
expect_stderr_names "nervature-wrong-version" "FAIL health"

reset_http
set_http /health 200 '{"version":"1.2.3"}'
set_http /ready 503 '{"ready":false}'
set_http / 200 '{}'
run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART"
expect_rc "nervature-ready-503" 1
estic "nervature-ready-503: ready 503 is red" \
  '.passed==false and (.failures | index("ready")) != null'

# ---------- 5. digest mismatch / pull / run failures ----------
set_digests "$NERVE_REPO" "sha256:$(printf '9%.0s' {1..64})"
reset_http
set_http /health 200 '{"version":"1.2.3"}'
set_http /ready 200 '{}'
set_http / 200 '{}'
: >"$STATE/docker-argv.log"
run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART"
expect_rc "tag-digest-mismatch" 1
estic "tag-digest-mismatch: red with tag_digest failure" \
  '.passed==false and (.failures | index("tag_digest")) != null'
if grep -Eq -- 'argv run ' "$STATE/docker-argv.log"; then fail "tag-digest-mismatch: container run after mismatch"; else ok "tag-digest-mismatch: container never run"; fi
set_digests "$NERVE_REPO" "$DIGEST"

run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART" fail-pull
expect_rc "pull-fail" 1
estic "pull-fail: red with pull_digest failure" \
  '.passed==false and (.failures | index("pull_digest")) != null'

run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART" fail-run
expect_rc "run-fail" 1
estic "run-fail: red with container_start failure" \
  '.passed==false and (.failures | index("container_start")) != null'

# ---------- 6. input rejects ----------
run_smoke
expect_rc "no-artifact" 64; expect_empty_stdout "no-artifact"
if [ -s "$STATE/docker-argv.log" ]; then fail "no-artifact: docker invoked"; else ok "no-artifact: docker never invoked"; fi

UNPUB=$(printf '%s' "$NERVE_ART" | jq -c '.published=false')
run_smoke EVENT_HUB_ARTIFACT="$UNPUB"
expect_rc "unpublished" 64; expect_empty_stdout "unpublished"; expect_stderr_names "unpublished" "published image artifact"

BAD_DIGEST=$(printf '%s' "$NERVE_ART" | jq -c '.remote_digest="sha256:short"')
run_smoke EVENT_HUB_ARTIFACT="$BAD_DIGEST"
expect_rc "bad-digest" 64; expect_empty_stdout "bad-digest"

run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART" PIPELINE_SMOKE_TAG="latest"
expect_rc "latest-tag" 64; expect_empty_stdout "latest-tag"; expect_stderr_names "latest-tag" "mutable tag"

run_smoke EVENT_HUB_ARTIFACT="$NERVE_ART" PIPELINE_SMOKE_PROFILE="nope"
expect_rc "bad-profile" 64; expect_empty_stdout "bad-profile"

# ---------- 7. token hygiene ----------
if grep -Fq -- "$TOKEN" "$STATE/docker-argv.log" "$STATE/curl-argv.log" "$ALL"; then
  fail "token-hygiene: token leaked into argv/stdout/stderr"
else
  ok "token-hygiene: token absent from docker argv, curl argv, stdout and stderr"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
