#!/bin/bash
# ============================================================
# pipeline-smoke-image.test.sh — contract of scripts/pipeline-smoke-image.sh
#
# Real script + fake docker that ONLY answers container operations/exec
# (HTTP table in state/http.json consumed inside the fake target container).
# The fake curl is a sentinel that fails if called, proving the executor
# loopback is never used for probes. Covers positive profiles
# nervature(curl)/anideck(node+sidecar)/liveplay(python3)/generic,
# negative health/dependency/contract, tag digest mismatch, pull/run/cp
# failure, cleanup, missing probe tool, input rejects and token hygiene.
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
export FAKE_PROBE_HELPER="$HERE/fake_container_probe.py"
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
    if { [[ " $* " == *" --entrypoint node "* ]] || [[ " $* " == *" --entrypoint python3 "* ]]; } && [ -e "$state/fail-sidecar" ]; then
      echo "fake docker: sidecar run failed" >&2
      exit 1
    fi
    name=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--name" ]; then name="$a"; fi
      prev="$a"
    done
    ref="${!#}"
    if [ -n "$name" ] && ! printf ' %s ' "$*" | grep -Eq -- ' --entrypoint (node|python3) '; then
      mkdir -p "$state/refs"
      printf '%s' "$ref" >"$state/refs/$name"
    fi
    printf 'container-id-123\n'
    exit 0
    ;;
  rm)
    exit 0
    ;;
  cp)
    if [ -e "$state/fail-cp" ]; then
      echo "fake docker: cp failed" >&2
      exit 1
    fi
    src="$2"; dst="$3"
    case "$src" in
      *:*)
        ctr="${src%%:*}"; tmp="${src#*:}"
        safe="$(printf '%s' "$tmp" | tr '/' '_')"
        srcfile="$state/cfiles/${ctr}__${safe}"
        [ -f "$srcfile" ] || { echo "fake docker: missing container file $src" >&2; exit 1; }
        cp "$srcfile" "$dst"
        ;;
      *)
        exit 0
        ;;
    esac
    exit 0
    ;;
  exec)
    shift
    while [ "${1:-}" = "-u" ]; do shift 2; done
    ctr="$1"; shift
    if [ -f "$state/force-tools" ]; then
      tools="$(cat "$state/force-tools")"
    else
      ref="$(cat "$state/refs/$ctr" 2>/dev/null || true)"
      case "$ref" in
        *nervature*) tools="curl" ;;
        *anideck*) tools="node" ;;
        *liveplay*) tools="python3" ;;
        *translator*) tools="python3" ;;
        *) tools="curl python3 node wget" ;;
      esac
    fi
    FAKE_CONTAINER_TOOLS="$tools" exec python3 "$FAKE_PROBE_HELPER" "$state" "$ctr" "$@"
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
{ printf 'argv'; printf ' %s' "$@"; printf '\n'; } >>"$state/curl-called.log"
exit 97
EOF
chmod +x "$STATE/bin/curl"

printf '%s\n' "$LOCAL_ID" >"$STATE/local-id"
: >"$STATE/curl-called.log"
printf '{}\n' >"$STATE/http.json"

reset_http() { printf '{}\n' >"$STATE/http.json"; }
set_http() { # path status body_json [effect]
  local effect="${4:-}"
  jq --arg p "$1" --arg s "$2" --argjson b "$3" --arg e "$effect" \
    '.[$p] = ({status:$s, body:$b} + (if $e != "" then {effect:$e} else {} end))' \
    "$STATE/http.json" >"$STATE/http.tmp"
  mv "$STATE/http.tmp" "$STATE/http.json"
}
set_http_b64() { # path status body_b64 [effect]
  local effect="${4:-}"
  jq --arg p "$1" --arg s "$2" --arg b "$3" --arg e "$effect" \
    '.[$p] = ({status:$s, body_b64:$b} + (if $e != "" then {effect:$e} else {} end))' \
    "$STATE/http.json" >"$STATE/http.tmp"
  mv "$STATE/http.tmp" "$STATE/http.json"
}
set_http_text() { # path status text_body [effect]
  local effect="${4:-}"
  jq --arg p "$1" --arg s "$2" --arg b "$3" --arg e "$effect" \
    '.[$p] = ({status:$s, body:$b} + (if $e != "" then {effect:$e} else {} end))' \
    "$STATE/http.json" >"$STATE/http.tmp"
  mv "$STATE/http.tmp" "$STATE/http.json"
}
set_http_fail() { # path
  jq --arg p "$1" '.[$p] = {fail:true}' "$STATE/http.json" >"$STATE/http.tmp"
  mv "$STATE/http.tmp" "$STATE/http.json"
}
set_digests() { # repo digest
  printf '%s@%s\n' "$1" "$2" >"$STATE/repo-digests"
}

# Stub external ffmpeg/ffprobe for deterministic liveplay fixture tests; the
# optional real-ffmpeg case below exercises the real binary when available.
cat >"$STATE/bin/ffmpeg" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{ printf 'argv'; printf ' %s' "$@"; printf '\n'; } >>"$state/ffmpeg-argv.log"
[ -e "$state/fail-ffmpeg" ] && exit 1
printf 'fixture-bytes' >"${@: -1}"
exit 0
EOF
cat >"$STATE/bin/ffprobe" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$STATE/bin/ffmpeg" "$STATE/bin/ffprobe"
printf '%s\n' "$STATE/bin/ffmpeg" >"$STATE/ffmpeg-stub-path"
printf '%s\n' "$STATE/bin/ffprobe" >"$STATE/ffprobe-stub-path"
LIVE_REF=$(printf '%s' '/tmp/smoke-fixture.mkv' | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '=')

make_artifact() { # repo version commit digest tag channel
  jq -nc --arg repo "$1" --arg version "$2" --arg commit "$3" --arg digest "$4" \
    --arg tag "$5" --arg channel "${6:-stable}" --arg local "$LOCAL_ID" '
    {kind:"image", stage:"publish", ref:($repo+"@"+$digest),
     local_image_id:$local, remote_digest:$digest, digest:$digest,
     version:$version, commit:$commit, channel:$channel,
     tags:{($tag):$digest}, published:true, status:"found",
     pipeline:"release", run_id:"evt-smoke-1"}'
}

make_local_artifact() { # ref [local_id]
  jq -nc --arg ref "$1" --arg local "${2:-$LOCAL_ID}" --arg commit "$COMMIT" '
    {kind:"image", ref:$ref, digest:$local, local_image_id:$local,
     version:"", commit:$commit,
     source_ref:"https://github.com/ravileal/media-server-stack.git",
     channel:"", tags:[], remote_digest:"", published:false, status:"found",
     pipeline:"translator-release", run_id:"42"}'
}

OUT="$STATE/out"; ERR="$STATE/err"; ALL="$STATE/all-output.log"; RC=0
run_smoke() { # VAR=value... | fail-pull fail-run fail-inspect fail-login fail-cp fail-chown fail-ffmpeg
  : >"$OUT"; : >"$ERR"; : >"$STATE/docker-argv.log"; : >"$STATE/login-stdin"
  : >"$STATE/ffmpeg-argv.log"
  rm -f "$STATE/fail-pull" "$STATE/fail-run" "$STATE/fail-inspect" "$STATE/fail-login" "$STATE/fail-cp" "$STATE/fail-chown" "$STATE/fail-ffmpeg" "$STATE/fail-sidecar" "$STATE/sidecar-unready" "$STATE/force-tools"
  rm -rf "$STATE/refs" "$STATE/cfiles"
  printf '1 0\n' >"$STATE/ffmpeg-counts"
  printf '%s\n' "$LOCAL_ID" >"$STATE/local-id"
  rm -f "$STATE/leftover-tmp"
  printf '%s\n' '{"status":"ok","path":"/tmp/smoke-ep.mkv","file":"/tmp/smoke-ep.mkv"}' >"$STATE/hub-events.jsonl"
  printf '%s\n' '{"method":"POST","path":"/api/v1/events/translation-job","token_valid":true,"body":{"job_id":"smoke","lease_token":"smoke-lease","status":"ok"}}' >"$STATE/anideck-callbacks.jsonl"
  printf '%s\n' '{"streams":[{"codec_type":"subtitle","tags":{"language":"por","title":"PT-BR"}}]}' >"$STATE/container-ffprobe.json"
  for a in "$@"; do
    case "$a" in
      fail-pull) touch "$STATE/fail-pull" ;;
      fail-run) touch "$STATE/fail-run" ;;
      fail-inspect) touch "$STATE/fail-inspect" ;;
      fail-login) touch "$STATE/fail-login" ;;
      fail-cp) touch "$STATE/fail-cp" ;;
      fail-chown) touch "$STATE/fail-chown" ;;
      fail-ffmpeg) touch "$STATE/fail-ffmpeg" ;;
      fail-sidecar) touch "$STATE/fail-sidecar" ;;
      sidecar-unready) touch "$STATE/sidecar-unready" ;;
      no-tools) : >"$STATE/force-tools" ;;
      local-id-mismatch) printf 'sha256:%064d\n' 9 >"$STATE/local-id" ;;
      callback-missing) : >"$STATE/anideck-callbacks.jsonl" ;;
      callback-bad-token) printf '%s\n' '{"method":"POST","path":"/api/v1/events/translation-job","token_valid":false,"body":{"job_id":"smoke","lease_token":"smoke-lease","status":"ok"}}' >"$STATE/anideck-callbacks.jsonl" ;;
      busy) set_http /health 200 '{"status":"ok","busy":true}' ;;
      legacy-route-200) set_http "POST /events" 200 '{}' ;;
      pt-track-missing) printf '{"streams":[]}\n' >"$STATE/container-ffprobe.json" ;;
      leftover-tmp) touch "$STATE/leftover-tmp" ;;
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
      PIPELINE_SMOKE_FFMPEG PIPELINE_SMOKE_FFPROBE \
      PIPELINE_SMOKE_FIXTURE_SECONDS PIPELINE_SMOKE_FIXTURE_SIZE \
      PIPELINE_SMOKE_FIXTURE_RATE PIPELINE_SMOKE_HLS_WAIT_SECS \
      PIPELINE_SMOKE_HLS_POLL_INTERVAL PIPELINE_SMOKE_HLS_MIN_SEGMENTS \
      PIPELINE_SMOKE_HLS_PRESET PIPELINE_SMOKE_THROTTLE_WAIT_SECS \
      PIPELINE_SMOKE_STOP_WAIT_SECS FFMPEG_BIN FFPROBE_BIN \
      PIPELINE_SMOKE_HUB_SIDECAR PIPELINE_SMOKE_HUB_WAIT_SECS \
      PIPELINE_SMOKE_LOCAL_ARTIFACT PIPELINE_SMOKE_TRANSLATOR_WAIT_SECS \
      GHCR_TOKEN PIPELINE_DOCKER PIPELINE_CURL PIPELINE_NAME EVENT_HUB_EVENT_ID
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_CURL="$STATE/bin/curl"
    export PIPELINE_SMOKE_WAIT_SECS=0
    export PIPELINE_SMOKE_POLL_INTERVAL=0
    export PIPELINE_SMOKE_HTTP_TIMEOUT=1
    export PIPELINE_SMOKE_FFMPEG="$STATE/bin/ffmpeg"
    export PIPELINE_SMOKE_FFPROBE="$STATE/bin/ffprobe"
    export PIPELINE_SMOKE_FIXTURE_SECONDS=2
    export PIPELINE_SMOKE_HLS_WAIT_SECS=0
    export PIPELINE_SMOKE_HLS_POLL_INTERVAL=0
    export PIPELINE_SMOKE_HLS_MIN_SEGMENTS=2
    export PIPELINE_SMOKE_THROTTLE_WAIT_SECS=0
    export PIPELINE_SMOKE_STOP_WAIT_SECS=0
    export PIPELINE_SMOKE_TRANSLATOR_WAIT_SECS=0
    export PIPELINE_NAME="release-test"
    export EVENT_HUB_EVENT_ID="evt-smoke-1"
    for a in "$@"; do
      case "$a" in fail-pull|fail-run|fail-inspect|fail-login|fail-cp|fail-chown|fail-ffmpeg|fail-sidecar|sidecar-unready|no-tools|local-id-mismatch|callback-missing|callback-bad-token|busy|legacy-route-200|pt-track-missing|leftover-tmp) continue ;; esac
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
if grep -Fq -- " -p 127.0.0.1:" "$STATE/docker-argv.log"; then
  fail "nervature-ok: published host loopback port (-p)"
else
  ok "nervature-ok: no -p 127.0.0.1 publish"
fi
if grep -Fq -- "argv exec pipeline-smoke-" "$STATE/docker-argv.log" && grep -Fq -- "curl --version" "$STATE/docker-argv.log"; then
  ok "nervature-ok: probes executed via docker exec curl inside the container"
else
  fail "nervature-ok: container exec probe missing: $(cat "$STATE/docker-argv.log")"
fi
if [ ! -s "$STATE/curl-called.log" ]; then
  ok "nervature-ok: executor curl never called (no loopback probe)"
else
  fail "nervature-ok: executor curl was called: $(cat "$STATE/curl-called.log")"
fi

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
   and ([.checks[] | select(.passed==true and (.name=="health" or .name=="config" or .name=="route"))] | length)==3
   and ([.checks[] | select(.passed==true and .name=="hub_sidecar")] | length)==1'
if grep -Fq -- "--entrypoint node" "$STATE/docker-argv.log" &&
   grep -Fq -- "--network container:pipeline-smoke-" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e HUB_URL=http://127.0.0.1:8095" "$STATE/docker-argv.log"; then
  ok "anideck-ok: fake hub sidecar shares the app netns and HUB_URL points at loopback"
else
  fail "anideck-ok: sidecar/HUB_URL wiring missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Eq -- 'rm -f pipeline-smoke-hub-' "$STATE/docker-argv.log"; then
  ok "anideck-ok: hub sidecar cleanup invoked"
else
  fail "anideck-ok: no hub sidecar cleanup"
fi

# AniDeck smoke refuses without a working hub sidecar (fail closed, health still strict)
run_smoke EVENT_HUB_ARTIFACT="$ANIDECK_ART" fail-sidecar
expect_rc "anideck-sidecar-start-fail" 1
estic "anideck-sidecar-start-fail: named hub_sidecar failure, passed:false" \
  '.passed==false and (.failures | index("hub_sidecar")) != null'
expect_stderr_names "anideck-sidecar-start-fail" "hub_sidecar"

run_smoke EVENT_HUB_ARTIFACT="$ANIDECK_ART" sidecar-unready PIPELINE_SMOKE_HUB_WAIT_SECS=0
expect_rc "anideck-sidecar-unready" 1
estic "anideck-sidecar-unready: named hub_sidecar failure" \
  '.passed==false and (.failures | index("hub_sidecar")) != null'

# explicit RUN_ARGS HUB_URL disables the sidecar (external hub path)
reset_http
set_http /health 200 '{"status":"ok","db":"ok","hub":"ok","version":"1.4.0"}'
set_http /config 200 '{"version":"1.4.0"}'
set_http /api/v1/series 200 '[]'
run_smoke EVENT_HUB_ARTIFACT="$ANIDECK_ART" PIPELINE_SMOKE_RUN_ARGS="-e HUB_URL=http://hub:8095"
expect_rc "anideck-external-hub-runargs" 0
if grep -Fq -- "--entrypoint node" "$STATE/docker-argv.log"; then
  fail "anideck-external-hub-runargs: sidecar started despite HUB_URL RUN_ARGS"
else
  ok "anideck-external-hub-runargs: sidecar skipped when HUB_URL supplied"
fi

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

# ---------- 3. liveplay positive (health + real thumb/HLS/throttle/lifecycle) + negatives ----------
LIVE_REPO="ghcr.io/ravileal/liveplay"
LIVE_ART=$(make_artifact "$LIVE_REPO" "0.6.17" "$COMMIT" "$DIGEST" "v0.6.17" stable)
set_digests "$LIVE_REPO" "$DIGEST"
THUMB_B64=$(python3 -c 'import base64; print(base64.b64encode(b"\xff\xd8\xff" + b"A" * 1200).decode())')
SEG_B64=$(python3 -c 'import base64; print(base64.b64encode(b"B" * 1200).decode())')
INIT_B64=$(python3 -c 'import base64; print(base64.b64encode(b"init-segment").decode())')
liveplay_http_ok() {
  reset_http
  set_http /api/health 200 '{"ok":true,"version":"0.6.17","contract":2}'
  set_http_b64 "/thumb/local/$LIVE_REF?t=1&w=160" 200 "$THUMB_B64"
  set_http_text "/hls/local/$LIVE_REF/master.m3u8" 200 $'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nindex.m3u8\n'
  set_http_text "/hls/local/$LIVE_REF/index.m3u8" 200 $'#EXTM3U\n#EXTINF:4.0,\nseg00000.m4s\n#EXTINF:4.0,\nseg00001.m4s\n'
  set_http_b64 "/hls/local/$LIVE_REF/seg00000.m4s" 200 "$SEG_B64" throttled
  set_http_b64 "/hls/local/$LIVE_REF/init.mp4" 200 "$INIT_B64"
  set_http "DELETE /api/local/hls?ref=$LIVE_REF" 204 '{}' stopped
  set_http "DELETE /api/local/session?ref=$LIVE_REF" 204 '{}' stopped
}

liveplay_http_ok
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2 GHCR_TOKEN="$TOKEN"
expect_rc "liveplay-ok" 0
estic "liveplay-ok: health+thumb+hls+throttle+lifecycle passed, failures empty" \
  '.passed==true and .profile=="liveplay" and .failures==[]
   and ([.checks[] | select(.name=="health" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="liveplay_fixture" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="thumb" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="hls" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="throttle" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="lifecycle" and .passed==true)] | length)==1'
if grep -Fq -- "-e HLS_THROTTLE_AHEAD=2" "$STATE/docker-argv.log" &&
   ! grep -Fq -- "-e HLS_THROTTLE_AHEAD=1" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e HLS_VIDEO_TRANSCODE=force" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e FFMPEG_BIN=/tmp/smoke-ffmpeg" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e LIBRARY_ROOT=/tmp" "$STATE/docker-argv.log"; then
  ok "liveplay-ok: container env wires throttled forced-transcode with external ffmpeg"
else
  fail "liveplay-ok: missing liveplay container env: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "cp " "$STATE/docker-argv.log" &&
   grep -Fq -- "smoke-fixture.mkv" "$STATE/docker-argv.log" &&
   grep -Fq -- "smoke-ffmpeg" "$STATE/docker-argv.log" &&
   grep -Fq -- "smoke-ffprobe" "$STATE/docker-argv.log"; then
  ok "liveplay-ok: fixture + external ffmpeg/ffprobe copied into container"
else
  fail "liveplay-ok: docker cp calls missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "testsrc=size=" "$STATE/ffmpeg-argv.log" &&
   grep -Fq -- "-c:v libx264" "$STATE/ffmpeg-argv.log"; then
  ok "liveplay-ok: external ffmpeg generated the fixture"
else
  fail "liveplay-ok: ffmpeg fixture argv: $(cat "$STATE/ffmpeg-argv.log")"
fi
if grep -Fq -- "HLS_VIDEO_MODE" "$STATE/docker-argv.log"; then
  fail "liveplay-ok: wrong env name HLS_VIDEO_MODE reached container argv"
else
  ok "liveplay-ok: uses liveplay env name HLS_VIDEO_TRANSCODE (not HLS_VIDEO_MODE)"
fi
if grep -Fq -- "argv exec " "$STATE/docker-argv.log"; then
  ok "liveplay-ok: process count check used docker exec"
else
  fail "liveplay-ok: no docker exec for throttle/lifecycle"
fi
docker_cleanup_called "liveplay-ok"

# default fixture length when PIPELINE_SMOKE_FIXTURE_SECONDS is empty (40 s)
liveplay_http_ok
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2 \
  PIPELINE_SMOKE_FIXTURE_SECONDS=
expect_rc "liveplay-default-fixture" 0
estic "liveplay-default-fixture: liveplay smoke passed with default fixture" \
  '.passed==true and .profile=="liveplay" and .failures==[]'
if grep -Fq -- "duration=40" "$STATE/ffmpeg-argv.log"; then
  ok "liveplay-default-fixture: default fixture duration is 40s"
else
  fail "liveplay-default-fixture: ffmpeg argv: $(cat "$STATE/ffmpeg-argv.log")"
fi
if grep -Fq -- "-e HLS_THROTTLE_AHEAD=2" "$STATE/docker-argv.log" &&
   ! grep -Fq -- "-e HLS_THROTTLE_AHEAD=1" "$STATE/docker-argv.log"; then
  ok "liveplay-default-fixture: container gets HLS_THROTTLE_AHEAD=2"
else
  fail "liveplay-default-fixture: missing HLS_THROTTLE_AHEAD=2: $(cat "$STATE/docker-argv.log")"
fi

# health contract negatives (fail before functional checks)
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

# fixture fail-closed: missing ffmpeg or failing ffmpeg => red, no container run
: >"$STATE/docker-argv.log"
liveplay_http_ok
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2 \
  PIPELINE_SMOKE_FFMPEG="/nonexistent/ffmpeg"
expect_rc "liveplay-missing-ffmpeg" 1
estic "liveplay-missing-ffmpeg: fixture check fails closed" \
  '.passed==false and (.failures | index("liveplay_fixture")) != null'
expect_stderr_names "liveplay-missing-ffmpeg" "external ffmpeg not found"
if grep -Eq -- 'argv run ' "$STATE/docker-argv.log"; then fail "liveplay-missing-ffmpeg: container run"; else ok "liveplay-missing-ffmpeg: no container run"; fi

liveplay_http_ok
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2 fail-ffmpeg
expect_rc "liveplay-ffmpeg-fail" 1
estic "liveplay-ffmpeg-fail: ffmpeg failure is red fixture" \
  '.passed==false and (.failures | index("liveplay_fixture")) != null'

# thumb negative: non-JPEG body fails even with HTTP 200
liveplay_http_ok
set_http "/thumb/local/$LIVE_REF?t=1&w=160" 200 '"not-a-jpeg"'
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-thumb-bad" 1
estic "liveplay-thumb-bad: non-JPEG thumb is red" \
  '.passed==false and (.failures | index("thumb")) != null'
expect_stderr_names "liveplay-thumb-bad" "thumb"
docker_cleanup_called "liveplay-thumb-bad"

# hls negative: index never ready => named hls failure
liveplay_http_ok
set_http "/hls/local/$LIVE_REF/index.m3u8" 503 '{"error":"segment not ready"}'
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-hls-not-ready" 1
estic "liveplay-hls-not-ready: index 503 is red hls" \
  '.passed==false and (.failures | index("hls")) != null'
expect_stderr_names "liveplay-hls-not-ready" "index.m3u8 not ready"

# throttle negative: ffmpeg never paused => named throttle failure
liveplay_http_ok
set_http_b64 "/hls/local/$LIVE_REF/seg00000.m4s" 200 "$SEG_B64"
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-throttle-bad" 1
estic "liveplay-throttle-bad: unpaused ffmpeg is red throttle" \
  '.passed==false and (.failures | index("throttle")) != null'
expect_stderr_names "liveplay-throttle-bad" "not paused by HLS throttle"
docker_cleanup_called "liveplay-throttle-bad"

# lifecycle negative: DELETE 204 but ffmpeg stays alive => named lifecycle failure
liveplay_http_ok
set_http "DELETE /api/local/hls?ref=$LIVE_REF" 204 '{}'
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-lifecycle-alive" 1
estic "liveplay-lifecycle-alive: surviving ffmpeg after DELETE is red lifecycle" \
  '.passed==false and (.failures | index("lifecycle")) != null'
expect_stderr_names "liveplay-lifecycle-alive" "still alive after DELETE"

# lifecycle negative: stop endpoint refuses => named lifecycle failure
liveplay_http_ok
set_http "DELETE /api/local/hls?ref=$LIVE_REF" 500 '{"error":"boom"}'
run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2
expect_rc "liveplay-lifecycle-status" 1
estic "liveplay-lifecycle-status: DELETE non-204 is red lifecycle" \
  '.passed==false and (.failures | index("lifecycle")) != null'
expect_stderr_names "liveplay-lifecycle-status" "returned HTTP 500"

# FFMPEG_BIN pointing to a host-only path falls back to the executor PATH
liveplay_http_ok
PATH="$STATE/bin:$PATH" run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2 \
  FFMPEG_BIN="/nonexistent/opt/ffmpeg" FFPROBE_BIN="/nonexistent/opt/ffprobe"
expect_rc "liveplay-ffmpeg-bin-fallback" 0
estic "liveplay-ffmpeg-bin-fallback: PATH ffmpeg/ffprobe used when FFMPEG_BIN path is absent" \
  '.passed==true and (.failures==[])'

# real external ffmpeg fixture generation (when host ffmpeg exists)
if REAL_FFMPEG=$(command -v ffmpeg 2>/dev/null) && REAL_FFPROBE=$(command -v ffprobe 2>/dev/null); then
  cat >"$STATE/bin/real-ffmpeg" <<EOF
#!/bin/bash
{ printf 'argv'; printf ' %s' "\$@"; printf '\n'; } >>"$STATE/ffmpeg-argv.log"
exec "$REAL_FFMPEG" "\$@"
EOF
  chmod +x "$STATE/bin/real-ffmpeg"
  liveplay_http_ok
  run_smoke EVENT_HUB_ARTIFACT="$LIVE_ART" PIPELINE_SMOKE_MIN_CONTRACT=2 \
    PIPELINE_SMOKE_FFMPEG="$STATE/bin/real-ffmpeg" PIPELINE_SMOKE_FFPROBE="$REAL_FFPROBE" \
    PIPELINE_SMOKE_FIXTURE_SECONDS=1 PIPELINE_SMOKE_FIXTURE_SIZE=160x120 \
    PIPELINE_SMOKE_FIXTURE_RATE=10
  expect_rc "liveplay-real-fixture" 0
  estic "liveplay-real-fixture: real ffmpeg generated fixture and smoke passed" \
    '.passed==true and ([.checks[] | select(.name=="liveplay_fixture" and .passed==true)] | length)==1'
  if grep -Fq -- "testsrc=size=160x120:rate=10:duration=1" "$STATE/ffmpeg-argv.log"; then
    ok "liveplay-real-fixture: real ffmpeg got expected lavfi argv"
  else
    fail "liveplay-real-fixture: ffmpeg argv: $(cat "$STATE/ffmpeg-argv.log")"
  fi
fi

# generic profile: auto-detect curl on a generic image and probe inside container
GENERIC_REPO="ghcr.io/ravileal/generic-app"
GENERIC_ART=$(make_artifact "$GENERIC_REPO" "1.0.0" "$COMMIT" "$DIGEST" "v1.0.0" stable)
set_digests "$GENERIC_REPO" "$DIGEST"
reset_http
set_http /health 200 '{"status":"ok"}'
run_smoke EVENT_HUB_ARTIFACT="$GENERIC_ART" PIPELINE_SMOKE_PROFILE="generic"
expect_rc "generic-ok" 0
estic "generic-ok: auto-detected probe inside container passed" '.passed==true and .profile=="generic"'
if grep -Fq -- "argv exec pipeline-smoke-" "$STATE/docker-argv.log" && \
   grep -Eq -- "(python3|node|curl|wget)" "$STATE/docker-argv.log"; then
  ok "generic-ok: probe auto-detected and executed inside the container via docker exec"
else
  fail "generic-ok: missing container probe exec: $(cat "$STATE/docker-argv.log")"
fi

# missing probe tool inside container -> fail closed named probe_tool
reset_http
set_http /health 200 '{"status":"ok"}'
run_smoke EVENT_HUB_ARTIFACT="$GENERIC_ART" PIPELINE_SMOKE_PROFILE="generic" no-tools
expect_rc "no-probe-tool" 1
estic "no-probe-tool: named probe_tool failure, passed:false" \
  '.passed==false and (.failures | index("probe_tool")) != null'
expect_stderr_names "no-probe-tool" "probe_tool"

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

# ---------- 3b. translator profile (published + local artifact) ----------
translator_http_ok() {
  reset_http
  set_http /health 200 '{"status":"ok","busy":false}'
  set_http "POST /jobs" 202 '{"accepted":true,"job_id":"smoke"}'
  set_http "POST /events" 404 '{"error":"route desconhecida"}'
  set_http "POST /translate" 404 '{"error":"route desconhecida"}'
}

TRANSLATOR_REPO="ghcr.io/ravileal/translator"
TRANSLATOR_ART=$(make_artifact "$TRANSLATOR_REPO" "1.0.0" "$COMMIT" "$DIGEST" "v1.0.0" stable)
set_digests "$TRANSLATOR_REPO" "$DIGEST"
translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_ART"
expect_rc "translator-published-ok" 0
estic "translator-published-ok: profile auto-detected and passed" \
  '.passed==true and .profile=="translator" and .failures==[]'
if grep -Fq -- "pull $TRANSLATOR_REPO@$DIGEST" "$STATE/docker-argv.log"; then
  ok "translator-published-ok: published artifact pulled by digest"
else
  fail "translator-published-ok: pull argv: $(cat "$STATE/docker-argv.log")"
fi

TRANSLATOR_LOCAL=$(make_local_artifact "translator:trace-42")
translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator
expect_rc "translator-local-refused" 64
expect_empty_stdout "translator-local-refused"
expect_stderr_names "translator-local-refused" "PIPELINE_SMOKE_LOCAL_ARTIFACT"
if [ -s "$STATE/docker-argv.log" ]; then
  fail "translator-local-refused: docker invoked"
else
  ok "translator-local-refused: docker never invoked"
fi

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1
expect_rc "translator-ok" 0
estic "translator-ok: local artifact profile passed with all checks" \
  '.passed==true and .profile=="translator" and .failures==[]
   and .image=="translator:trace-42" and .digest==$id and .tag=="trace-42"
   and ([.checks[] | select(.name=="health" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="local_image" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="anideck_sidecar" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="translator_fixture" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="translator_job" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="translator_callback" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="translator_pt_track" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="translator_tmp_clean" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="translator_events_404" and .passed==true)] | length)==1
   and ([.checks[] | select(.name=="translator_translate_404" and .passed==true)] | length)==1' \
  --arg id "$LOCAL_ID"
if grep -Eq -- 'argv pull ' "$STATE/docker-argv.log"; then
  fail "translator-ok: pull ran for local artifact"
else
  ok "translator-ok: pull skipped for local artifact"
fi
if grep -Fq -- "image inspect --format {{.Id}} translator:trace-42" "$STATE/docker-argv.log"; then
  ok "translator-ok: local image inspected by artifact.ref"
else
  fail "translator-ok: image inspect argv: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "run -d --rm --name pipeline-smoke-" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e ANIDECK_CALLBACK_URL=http://127.0.0.1:8481/api/v1/events/translation-job" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e TRANSLATION_JOB_TOKEN=smoke-token" "$STATE/docker-argv.log" &&
   grep -Fq -- "-e TRANSLATOR_SCRATCH_DIR=/work" "$STATE/docker-argv.log"; then
  ok "translator-ok: container gets AniDeck callback URL, smoke token and scratch dir"
else
  fail "translator-ok: translator env missing from container run: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "HUB_URL" "$STATE/docker-argv.log"; then
  fail "translator-ok: legacy HUB_URL still passed to translator"
else
  ok "translator-ok: no legacy HUB_URL passed to translator"
fi
if grep -Fq -- "--network container:pipeline-smoke-" "$STATE/docker-argv.log" &&
   grep -Fq -- "--entrypoint python3" "$STATE/docker-argv.log" &&
   grep -Fq -- "8481" "$STATE/docker-argv.log" &&
   grep -Fq -- "/tmp/anideck-callbacks.jsonl" "$STATE/docker-argv.log"; then
  ok "translator-ok: fake AniDeck sidecar shares the app netns on 8481"
else
  fail "translator-ok: sidecar wiring missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "cp " "$STATE/docker-argv.log" &&
   grep -Fq -- "smoke-ep.mkv" "$STATE/docker-argv.log"; then
  ok "translator-ok: fixture copied into /tmp/smoke-ep.mkv"
else
  fail "translator-ok: docker cp fixture missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Eq -- 'argv exec -u 0 pipeline-smoke-[^ ]+ chown 1000:1000 /tmp/smoke-ep\.mkv' "$STATE/docker-argv.log"; then
  ok "translator-ok: fixture chowned to translator uid inside container"
else
  fail "translator-ok: fixture chown missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "signs.srt" "$STATE/ffmpeg-argv.log" &&
   grep -Fq -- "dialogue.srt" "$STATE/ffmpeg-argv.log" &&
   grep -Fq -- "title=Letreiro" "$STATE/ffmpeg-argv.log" &&
   grep -Fq -- "title=Dialogue" "$STATE/ffmpeg-argv.log"; then
  ok "translator-ok: external ffmpeg generated fixture with signs and dialogue tracks"
else
  fail "translator-ok: ffmpeg argv: $(cat "$STATE/ffmpeg-argv.log")"
fi
if grep -Fq -- "POST http://127.0.0.1:8080/jobs" "$STATE/docker-argv.log" &&
   grep -Fq -- '"job_id":"smoke"' "$STATE/docker-argv.log" &&
   grep -Fq -- '"lease_token":"smoke-lease"' "$STATE/docker-argv.log" &&
   grep -Fq -- '"path":"/tmp/smoke-ep.mkv"' "$STATE/docker-argv.log" &&
   grep -Fq -- '"fingerprint"' "$STATE/docker-argv.log"; then
  ok "translator-ok: POST /jobs issued inside container with job payload"
else
  fail "translator-ok: POST /jobs missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "POST http://127.0.0.1:8080/events" "$STATE/docker-argv.log" &&
   grep -Fq -- "POST http://127.0.0.1:8080/translate" "$STATE/docker-argv.log"; then
  ok "translator-ok: legacy POST /events and /translate checked"
else
  fail "translator-ok: legacy 404 route checks missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- "translate?path=" "$STATE/docker-argv.log"; then
  fail "translator-ok: obsolete POST /translate?path still called"
else
  ok "translator-ok: obsolete POST /translate?path not called"
fi
if grep -Fq -- "ffprobe -v error -print_format json -show_streams /tmp/smoke-ep.mkv" "$STATE/docker-argv.log"; then
  ok "translator-ok: ffprobe run inside container"
else
  fail "translator-ok: container ffprobe missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Eq -- 'rm -f pipeline-smoke-anideck-' "$STATE/docker-argv.log"; then
  ok "translator-ok: AniDeck sidecar cleanup invoked"
else
  fail "translator-ok: no AniDeck sidecar cleanup"
fi
docker_cleanup_called "translator-ok"

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 local-id-mismatch
expect_rc "translator-local-id-mismatch" 1
estic "translator-local-id-mismatch: named local_image failure" \
  '.passed==false and (.failures | index("local_image")) != null'
if grep -Eq -- 'argv run ' "$STATE/docker-argv.log"; then
  fail "translator-local-id-mismatch: container ran despite id mismatch"
else
  ok "translator-local-id-mismatch: container never run"
fi

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 callback-missing
expect_rc "translator-callback-missing" 1
estic "translator-callback-missing: named translator_callback failure" \
  '.passed==false and (.failures | index("translator_callback")) != null'
expect_stderr_names "translator-callback-missing" "translator_callback"

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 callback-bad-token
expect_rc "translator-callback-bad-token" 1
estic "translator-callback-bad-token: token_valid=false is rejected" \
  '.passed==false and (.failures | index("translator_callback")) != null'
expect_stderr_names "translator-callback-bad-token" "translator_callback"

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 busy
expect_rc "translator-busy" 1
estic "translator-busy: /health busy=true is rejected" \
  '.passed==false and (.failures | index("health")) != null'
expect_stderr_names "translator-busy" "health"

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 legacy-route-200
expect_rc "translator-legacy-route" 1
estic "translator-legacy-route: non-404 /events is rejected" \
  '.passed==false and (.failures | index("translator_events_404")) != null'
expect_stderr_names "translator-legacy-route" "translator_events_404"

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 pt-track-missing
expect_rc "translator-pt-missing" 1
estic "translator-pt-missing: named translator_pt_track failure" \
  '.passed==false and (.failures | index("translator_pt_track")) != null'
expect_stderr_names "translator-pt-missing" "translator_pt_track"

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 leftover-tmp
expect_rc "translator-leftover-tmp" 1
estic "translator-leftover-tmp: named translator_tmp_clean failure" \
  '.passed==false and (.failures | index("translator_tmp_clean")) != null'
expect_stderr_names "translator-leftover-tmp" "translator_tmp_clean"

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 fail-sidecar
expect_rc "translator-sidecar-fail" 1
estic "translator-sidecar-fail: named anideck_sidecar failure" \
  '.passed==false and (.failures | index("anideck_sidecar")) != null'

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 sidecar-unready PIPELINE_SMOKE_HUB_WAIT_SECS=0
expect_rc "translator-sidecar-unready" 1
estic "translator-sidecar-unready: named anideck_sidecar failure" \
  '.passed==false and (.failures | index("anideck_sidecar")) != null'

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 fail-ffmpeg
expect_rc "translator-ffmpeg-fail" 1
estic "translator-ffmpeg-fail: named translator_fixture failure" \
  '.passed==false and (.failures | index("translator_fixture")) != null'

translator_http_ok
run_smoke EVENT_HUB_ARTIFACT="$TRANSLATOR_LOCAL" PIPELINE_SMOKE_PROFILE=translator \
  PIPELINE_SMOKE_LOCAL_ARTIFACT=1 fail-chown
expect_rc "translator-chown-fail" 1
estic "translator-chown-fail: named translator_fixture failure" \
  '.passed==false and (.failures | index("translator_fixture")) != null'
expect_stderr_names "translator-chown-fail" "translator_fixture"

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

# no executor loopback curl in any scenario
if [ ! -s "$STATE/curl-called.log" ]; then
  ok "no-loopback: executor curl never called in any smoke scenario"
else
  fail "no-loopback: executor curl called: $(head -3 "$STATE/curl-called.log")"
fi

# ---------- 7. token hygiene ----------
if grep -Fq -- "$TOKEN" "$STATE/docker-argv.log" "$STATE/curl-called.log" "$ALL"; then
  fail "token-hygiene: token leaked into argv/stdout/stderr"
else
  ok "token-hygiene: token absent from docker argv, curl argv, stdout and stderr"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
