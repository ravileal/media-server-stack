#!/bin/bash
# ============================================================
# pipeline-release-runtime.test.sh — integration contract of the release
# pipelines against the hub motor semantics (real scripts, fake docker and
# loopback fake registry/GHCR APIs, local bare git repo).
#
# Proves:
#   - run inputs arrive as EVENT_HUB_INPUT_<NAME> (nested input.inputs from
#     /nerv/run), never as static PIPELINE_RELEASE_* env; motor env simulation
#     mirrors stage_env/when_matches; release pipelines have no dead `when`;
#   - checkout is pinned to PIPELINE_RELEASE_REF/COMMIT (not SOURCE_REF/main)
#     and a mismatched release commit is rejected before publishing;
#   - build injects APP_VERSION/APP_REVISION/APP_SOURCE + OCI labels and
#     patches temporary VERSION/Cargo version for the smoke identity;
#   - publish -> smoke -> promote -> prune chain carries the artifacts through
#     the single EVENT_HUB_ARTIFACT slot (smoke carries image_artifact;
#     promote carries image_artifact+smoke_artifact; prune consumes it);
#   - prerelease promote is a passed/skipped artifact (never moves latest)
#     when the pipeline environment enables the skip policy.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SCRIPTS="$ROOT/executor/scripts"
EVENTS="$ROOT/scripts/events.json"
REGISTRY_SERVER="$HERE/fake-registry/server.py"
GHCR_SERVER="$HERE/fake-ghcr/server.py"
REAL_CURL=$(command -v curl)

VERSION="1.2.3"
TOKEN="s3cr3t-release-token"
BEARER="test-bearer"
LOCAL_ID="sha256:$(printf 'c%.0s' {1..64})"
DIGEST="sha256:$(printf '1%.0s' {1..64})"
REPO="ghcr.io/ravileal/anideck-api"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-release-runtime.XXXXXX")
PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  rm -rf "$STATE"
}
trap cleanup EXIT
export FAKE_STATE="$STATE"
export FAKE_PROBE_HELPER="$HERE/fake_container_probe.py"

# ---------------- local bare git repo with VERSION/Cargo files ----------------
WORK="$STATE/work"
mkdir -p "$WORK/repo"
git -C "$WORK/repo" init -q
git -C "$WORK/repo" config user.name test
git -C "$WORK/repo" config user.email test@example.invalid
cat >"$WORK/repo/VERSION" <<'EOF'
0.0.0
EOF
cat >"$WORK/repo/Cargo.toml" <<'EOF'
[package]
name = "nervature"
version = "0.0.1"
EOF
cat >"$WORK/repo/Cargo.lock" <<'EOF'
[[package]]
name = "nervature"
version = "0.0.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
EOF
mkdir -p "$WORK/repo/apps/api"
printf 'FROM scratch\n' >"$WORK/repo/apps/api/Dockerfile"
git -C "$WORK/repo" add VERSION Cargo.toml Cargo.lock apps/api/Dockerfile
git -C "$WORK/repo" -c commit.gpgsign=false commit -q -m "release 1.2.3"
git -C "$WORK/repo" tag -a v1.2.3 -m "v1.2.3"
COMMIT=$(git -C "$WORK/repo" rev-parse HEAD)
WRONG_COMMIT=$(printf 'a%.0s' {1..40})
git clone -q --bare "$WORK/repo" "$WORK/repo.git"
# Release config pins the real GitHub URL; rewrite it to the local bare repo
# for this sandbox without touching the manifest or git argv.
URL="https://github.com/ravileal/AniDeck.git"
cat >"$STATE/gitconfig" <<EOF
[url "file://$WORK/repo.git"]
    insteadOf = $URL
EOF
export GIT_CONFIG_GLOBAL="$STATE/gitconfig"

# ---------------- fake docker ----------------
mkdir -p "$STATE/bin"
cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
{
  printf 'argv'
  printf ' %s' "$@"
  printf '\n'
} >>"$state/docker-argv.log"
cmd="${1:-}"
case "$cmd" in
  build)
    ctx="${!#}"
    if [ "${FAKE_CHECK_VERSION:-1}" = "1" ]; then
      if [ ! -f "$ctx/VERSION" ] || [ "$(tr -d '[:space:]' <"$ctx/VERSION")" != "${FAKE_EXPECT_VERSION:-}" ]; then
        echo "fake docker: VERSION not patched to ${FAKE_EXPECT_VERSION:-}" >&2
        exit 1
      fi
      if ! grep -Fq "version = \"${FAKE_EXPECT_VERSION:-}\"" "$ctx/Cargo.toml"; then
        echo "fake docker: Cargo.toml version not patched" >&2
        exit 1
      fi
      if ! awk -v want="${FAKE_EXPECT_VERSION:-}" '/^name = "nervature"/{n=1;next} n&&/^version = "/{ok=($0=="version = \"" want "\"");exit} END{exit !ok}' "$ctx/Cargo.lock"; then
        echo "fake docker: Cargo.lock version not patched" >&2
        exit 1
      fi
      printf 'version-patch-ok\n' >>"$state/docker-checks.log"
    fi
    exit 0
    ;;
  image)
    if [ "${2:-}" = "inspect" ]; then
      if [[ " $* " == *"RepoDigests"* ]]; then
        printf '%s@%s\n' "${FAKE_REPO:-$REPO}" "${FAKE_DIGEST:-$DIGEST}"
      else
        printf '%s\n' "${FAKE_LOCAL_ID:-$LOCAL_ID}"
      fi
      exit 0
    fi
    echo "fake docker: unsupported image $*" >&2
    exit 1
    ;;
  login)
    cat >"$state/login-stdin" || true
    exit 0
    ;;
  tag)
    printf '%s -> %s\n' "${2:-}" "${3:-}" >>"$state/tags.log"
    exit 0
    ;;
  push)
    printf '%s\n' "${2:-}" >>"$state/push.log"
    exit 0
    ;;
  pull)
    printf '%s\n' "${2:-}" >>"$state/pull.log"
    exit 0
    ;;
  run)
    name=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--name" ]; then name="$a"; fi
      prev="$a"
    done
    ref="${!#}"
    if [ -n "$name" ] && ! printf ' %s ' "$*" | grep -q -- ' --entrypoint node '; then
      mkdir -p "$state/refs"
      printf '%s' "$ref" >"$state/refs/$name"
    fi
    printf 'fake-container-1\n'
    exit 0
    ;;
  rm)
    exit 0
    ;;
  cp)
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
    ctr="$2"; shift 2
    if [ -f "$state/force-tools" ]; then
      tools="$(cat "$state/force-tools")"
    else
      ref="$(cat "$state/refs/$ctr" 2>/dev/null || true)"
      case "$ref" in
        *nervature*) tools="curl" ;;
        *anideck*) tools="node" ;;
        *liveplay*) tools="python3" ;;
        *) tools="curl python3 node wget" ;;
      esac
    fi
    FAKE_CONTAINER_TOOLS="$tools" exec python3 "$FAKE_PROBE_HELPER" "$state" "$ctr" "$@"
    ;;
  *)
    echo "fake docker: unsupported command $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$STATE/bin/docker"

# ---------------- loopback fake registry + GHCR API + health server ----------------
port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'; }
REG_PORT=$(port); GHCR_PORT=$(port)
REG_STATE="$STATE/registry"; GHCR_STATE="$STATE/ghcr"
mkdir -p "$REG_STATE" "$GHCR_STATE"
jq -nc --arg user "ravileal" --arg token "$TOKEN" --arg bearer "$BEARER" \
  --arg digest "$DIGEST" \
  --argjson digests "$(jq -nc --arg d "$DIGEST" '{"v1.2.3":$d,"latest":$d}')" \
  '{user:$user, token:$token, bearer:$bearer, digest:$digest, digests:$digests, fail:0, allow_anonymous:0}' \
  >"$REG_STATE/config.json"
jq -nc --arg token "$TOKEN" --arg digest "$DIGEST" --arg other "sha256:$(printf '2%.0s' {1..64})" '{
  token:$token, fail_list:0, fail_delete_ids:[],
  versions:[
    {id:200, updated_at:"2026-12-18T10:00:00Z", metadata:{container:{tags:["v1.2.3","latest"], digest:$digest}}},
    {id:100, updated_at:"2026-12-01T10:00:00Z", metadata:{container:{tags:["v1.0.0"], digest:$other}}}
  ]}' >"$GHCR_STATE/config.json"

python3 "$REGISTRY_SERVER" "$REG_PORT" "$REG_STATE" >"$STATE/registry.out" 2>"$STATE/registry.err" &
PIDS+=("$!")
python3 "$GHCR_SERVER" "$GHCR_PORT" "$GHCR_STATE" >"$STATE/ghcr.out" 2>"$STATE/ghcr.err" &
PIDS+=("$!")
# HTTP fixture for container-internal probes (no executor loopback server).
jq -n --arg v "$VERSION" '{
  "/health": {status:"200", body:{status:"ok", db:"ok", hub:"ok", version:$v}},
  "/config": {status:"200", body:{version:$v}},
  "/api/v1/series": {status:"200", body:[]}
}' >"$STATE/http.json"
: >"$STATE/curl-called.log"
for _ in $(seq 1 100); do
  if "$REAL_CURL" -s -o /dev/null "http://127.0.0.1:$REG_PORT/token" \
     && "$REAL_CURL" -s -o /dev/null "http://127.0.0.1:$GHCR_PORT/users/ravileal/packages/container/anideck-api/versions"; then
    break
  fi
  sleep 0.05
done

# ---------------- motor-env simulation (exact stage_env/when_matches contract) ----------------
motor_env() { # motor_env <pipeline> <stage> <artifact-or-empty> <inputs-json>
  python3 - "$ROOT" "$1" "$2" "$3" "$4" <<'PY'
import json, os, shlex, sys
root, slug, stage_name, artifact, inputs_json = sys.argv[1:6]
data = json.load(open(os.path.join(root, "scripts", "events.json")))
pipe = next(p for p in data["deploy"]["pipelines"] if p["slug"] == slug)
inputs_given = json.loads(inputs_json)
declared = [f["name"] for f in pipe.get("inputs") or []]
env_name = "release"
# /nerv/run shape: inputs nested under input.inputs + __nrv_inputs metadata
run_input = {
    "inputs": inputs_given,
    "environment": env_name,
    "__nrv_inputs": {"declared": declared, "secret": []},
}
public_input = json.dumps({k: v for k, v in run_input.items() if k != "__nrv_inputs"},
                          separators=(",", ":"))
# declared_inputs: names declared + values string/bool, env-name valid
stage_inputs = {}
for name in declared:
    v = inputs_given.get(name)
    if isinstance(v, bool):
        v = "true" if v else "false"
    if isinstance(v, str) and name.isupper():
        stage_inputs[name] = v
idx = next(i for i, s in enumerate(pipe["stages"]) if s["name"] == stage_name)
stage = pipe["stages"][idx]
# when_matches: compares TOP-LEVEL raw run_input keys (not input.inputs)
for key, want in (stage.get("when") or {}).items():
    if run_input.get(key) != want:
        print("MOTOR_SKIP=1")
        sys.exit(0)
print("MOTOR_SKIP=0")
base = {
    "EVENT_HUB_PIPELINE": slug,
    "EVENT_HUB_RUN_ID": "4242",
    "EVENT_HUB_EVENT_ID": "4242",
    "EVENT_HUB_STAGE": stage_name,
    "EVENT_HUB_STAGE_INDEX": str(idx),
    "EVENT_HUB_ATTEMPT": "1",
    "EVENT_HUB_EVENT": public_input,
}
if artifact:
    base["EVENT_HUB_ARTIFACT"] = artifact
env = dict(base)
overrides = (pipe.get("environments") or {}).get(env_name) or {}
env.update(overrides)
for name in stage.get("env") or []:
    if name in overrides:
        continue
    if name in os.environ:
        env[name] = os.environ[name]
# declared inputs go last, always as EVENT_HUB_INPUT_<NAME>
for name, value in stage_inputs.items():
    env["EVENT_HUB_INPUT_" + name] = value
for k, v in env.items():
    print("export %s=%s" % (k, shlex.quote(v)))
PY
}

run_stage() { # run_stage <slug> <stage> <artifact-or-empty> <inputs-json> -> sets OUT/ERR/RC
  local slug="$1" stage="$2" artifact="$3" inputs="$4"
  local envf="$STATE/stage-env.sh"
  : >"$STATE/stage-env.sh"
  SOURCE_REF="${SOURCE_REF:-main}" motor_env "$slug" "$stage" "$artifact" "$inputs" >"$envf"
  if grep -Fq 'MOTOR_SKIP=1' "$envf"; then
    RC="SKIPPED"; return 0
  fi
  # shellcheck disable=SC1090
  set +e
  (
    unset PIPELINE_RELEASE_VERSION PIPELINE_RELEASE_CHANNEL PIPELINE_RELEASE_COMMIT PIPELINE_RELEASE_REF
    . "$envf"
    bash "$SCRIPTS/$(python3 - "$EVENTS" "$slug" "$stage" <<'PY'
import json, sys
d=json.load(open(sys.argv[1]))
p=next(x for x in d["deploy"]["pipelines"] if x["slug"]==sys.argv[2])
print(next(s["command"] for s in p["stages"] if s["name"]==sys.argv[3]))
PY
).sh"
  ) >"$STATE/out" 2>"$STATE/err"
  RC=$?
  set -e
  OUT=$(cat "$STATE/out")
  ERR=$(cat "$STATE/err")
}

assert_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$STATE/err")"; }
assert_stdout_json() { # <desc> <filter> [jq args...]
  local desc="$1" filter="$2"; shift 2
  if jq -e "$@" "$filter" "$STATE/out" >/dev/null 2>&1; then ok "$desc"; else fail "$desc (stdout: $(cat "$STATE/out"))"; fi
}

# ---------------- motor contract: declared inputs -> EVENT_HUB_INPUT_* ----------------
INPUTS=$(jq -nc --arg v "$VERSION" --arg c "$COMMIT" --arg r "v1.2.3" \
  '{PIPELINE_RELEASE_VERSION:$v, PIPELINE_RELEASE_CHANNEL:"stable",
    PIPELINE_RELEASE_COMMIT:$c, PIPELINE_RELEASE_REF:$r}')
for st in checkout gates build publish smoke promote deploy prune; do
  envtxt=$(motor_env "anideck-release" "$st" "" "$INPUTS")
  if printf '%s' "$envtxt" | grep -Eq "export EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION='?$VERSION'?$" \
     && printf '%s' "$envtxt" | grep -Eq "export EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL='?stable'?$" \
     && printf '%s' "$envtxt" | grep -Eq "export EVENT_HUB_INPUT_PIPELINE_RELEASE_COMMIT='?$COMMIT'?$" \
     && printf '%s' "$envtxt" | grep -Eq "export EVENT_HUB_INPUT_PIPELINE_RELEASE_REF='?v1.2.3'?$"; then
    ok "motor release input injection: $st receives EVENT_HUB_INPUT_PIPELINE_RELEASE_*"
  else
    fail "motor release input injection missing for $st"
  fi
  if printf '%s' "$envtxt" | grep -Eq "export PIPELINE_RELEASE_(VERSION|CHANNEL|COMMIT|REF)="; then
    fail "motor release input leaked as plain PIPELINE_RELEASE_* at $st"
  else
    ok "motor release input not plain env at $st (inputs only via EVENT_HUB_INPUT_*)"
  fi
  if printf '%s' "$envtxt" | grep -Fq 'MOTOR_SKIP=0'; then
    ok "release stage $st is runnable (no dead when condition)"
  else
    fail "release stage $st skipped by motor when_matches (dead condition on nested input)"
  fi
done
if python3 - "$EVENTS" <<'PY'
import json, sys
d=json.load(open(sys.argv[1]))
bad=[]
for p in d["deploy"]["pipelines"]:
    if not p["slug"].endswith("-release"): continue
    for s in p["stages"]:
        if s.get("when"): bad.append((p["slug"], s["name"], s["when"]))
raise SystemExit(1 if bad else 0)
PY
then
  ok "release pipelines declare no when on nested input keys (scripts enforce channel)"
else
  fail "release pipeline still has dead when condition"
fi

# Hub self-deploy stages receive EVENT_HUB_STAGE + release env flags + inputs.
HUB_ENVTXT=$(HUB_DEPLOY_INSTANCE=anime2 motor_env "nervature-release" "hub-apply" "" "$INPUTS")
if printf '%s' "$HUB_ENVTXT" | grep -Fq "export EVENT_HUB_STAGE=hub-apply" \
   && printf '%s' "$HUB_ENVTXT" | grep -Fq "export HUB_DEPLOY_SKIP_PRERELEASE=1" \
   && printf '%s' "$HUB_ENVTXT" | grep -Fq "export HUB_DEPLOY_INSTANCE=anime2" \
   && printf '%s' "$HUB_ENVTXT" | grep -Eq "export EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL='?stable'?$"; then
  ok "hub-deploy stage env exposes stage/instance/skip flag and release channel input"
else
  fail "hub-deploy stage env missing runtime contract"
fi
if ! grep -Fq "HUB_DEPLOY_EXPECTED_VERSION" "$EVENTS" \
   && grep -Fq "HUB_DEPLOY_EXPECT_VERSION" "$EVENTS"; then
  ok "events.json uses HUB_DEPLOY_EXPECT_VERSION (aligned with hub-deploy.sh)"
else
  fail "events.json still uses HUB_DEPLOY_EXPECTED_VERSION"
fi
if python3 - "$EVENTS" <<'PY'
import json, sys
d=json.load(open(sys.argv[1]))
pipes={p["slug"]:p for p in d["deploy"]["pipelines"]}
for slug in ("anideck-release","liveplay-release"):
    by={s["name"]:s for s in pipes[slug]["stages"]}
    assert by["deploy"]["command"]=="deploy", slug
    assert by["deploy"]["depends_on"]==["promote"], slug
    assert by["prune"]["depends_on"]==["deploy"], slug
    assert pipes[slug]["environments"]["release"]["DEPLOY_USE_ARTIFACT"]=="1", slug
hr={s["name"]:s for s in pipes["nervature-release"]["stages"]}
assert hr["compat"]["command"]=="pipeline-hub-manifest-compat"
assert hr["compat"]["depends_on"]==["smoke"]
assert hr["promote"]["depends_on"]==["compat"]
pk=[s["command"] for s in pipes["nervature-packages-release"]["stages"]]
assert pk[:2]==["pipeline-source-github","pipeline-cargo-gates"], pk
PY
then
  ok "release pipelines wire deploy/compat/gates stages per contract"
else
  fail "release pipeline stage wiring mismatch"
fi
COMPAT_ENVTXT=$(motor_env "nervature-release" "compat" "" "$INPUTS")
if printf '%s' "$COMPAT_ENVTXT" | grep -Fq "export EVENT_HUB_STAGE=compat" \
   && printf '%s' "$COMPAT_ENVTXT" | grep -Fq "MOTOR_SKIP=0"; then
  ok "compat stage is runnable through the motor env (compat evidence before promote)"
else
  fail "compat stage not runnable through motor env"
fi

# ---------------- 1. checkout pinned to release ref/commit ----------------
export SOURCE_REF="main"  # stale process env must lose to release input ref
run_stage "anideck-release" "checkout" "" "$INPUTS"
assert_rc "checkout-pinned" 0
assert_stdout_json "checkout artifact is pinned release commit" \
  '.kind=="source" and .ref==$url and .commit==$commit and .path!=""' \
  --arg url "$URL" --arg commit "$COMMIT"
SOURCE_ART="$OUT"
if [ -d "$(jq -r '.path' "$STATE/out")/.git" ] && [ "$(git -C "$(jq -r '.path' "$STATE/out")" rev-parse HEAD)" = "$COMMIT" ]; then
  ok "checkout clone HEAD equals release commit"
else
  fail "checkout clone HEAD is not the release commit"
fi

BAD_INPUTS=$(jq -nc --arg v "$VERSION" --arg c "$WRONG_COMMIT" --arg r "v1.2.3" \
  '{PIPELINE_RELEASE_VERSION:$v, PIPELINE_RELEASE_CHANNEL:"stable",
    PIPELINE_RELEASE_COMMIT:$c, PIPELINE_RELEASE_REF:$r}')
run_stage "anideck-release" "checkout" "" "$BAD_INPUTS"
assert_rc "checkout-wrong-commit" 1
if [ ! -s "$STATE/out" ]; then ok "checkout-wrong-commit: empty stdout"; else fail "checkout-wrong-commit: emitted artifact"; fi

# ---------------- 2. build release: commit + version args/labels/patch ----------------
export PATH="$STATE/bin:$PATH" PIPELINE_DOCKER="$STATE/bin/docker" FAKE_EXPECT_VERSION="$VERSION" FAKE_REPO="$REPO" FAKE_DIGEST="$DIGEST" FAKE_LOCAL_ID="$LOCAL_ID"
: >"$STATE/docker-argv.log"; : >"$STATE/docker-checks.log"
run_stage "anideck-release" "build" "$SOURCE_ART" "$INPUTS"
assert_rc "build-release" 0
assert_stdout_json "build artifact carries release version/commit locally" \
  '.kind=="image" and .version==$v and .commit==$c and .published==false and .local_image_id==$id' \
  --arg v "$VERSION" --arg c "$COMMIT" --arg id "$LOCAL_ID"
BUILD_ART="$STATE/build-art.json"
cp "$STATE/out" "$BUILD_ART"
if grep -Fq -- "--build-arg APP_VERSION=$VERSION" "$STATE/docker-argv.log" \
   && grep -Fq -- "--build-arg APP_REVISION=$COMMIT" "$STATE/docker-argv.log" \
   && grep -Fq -- "--build-arg APP_SOURCE=$URL" "$STATE/docker-argv.log" \
   && grep -Fq -- "--label org.opencontainers.image.version=$VERSION" "$STATE/docker-argv.log" \
   && grep -Fq -- "--label org.opencontainers.image.revision=$COMMIT" "$STATE/docker-argv.log"; then
  ok "build-release injects APP_VERSION/APP_REVISION/APP_SOURCE and OCI labels"
else
  fail "build-release missing release build args/labels: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq 'version-patch-ok' "$STATE/docker-checks.log" \
   && [ "$(tr -d '[:space:]' <"$WORK/repo/VERSION")" = "0.0.0" ]; then
  ok "build-release patches temporary VERSION/Cargo version (source repo untouched)"
else
  fail "build-release did not patch temporary VERSION/Cargo version"
fi
if grep -Fq -- "--build-arg APP_VERSION=0" "$STATE/docker-argv.log"; then
  fail "build-release used wrong version"
else
  ok "build-release used the release version"
fi
run_stage "anideck-release" "build" "$(jq -c '.commit="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' "$BUILD_ART")" "$INPUTS"
assert_rc "build-commit-mismatch" 64

# ---------------- 3. publish -> smoke -> promote -> prune end to end ----------------
export PIPELINE_REGISTRY_URL="http://127.0.0.1:$REG_PORT" GHCR_TOKEN="$TOKEN" \
  PIPELINE_GHCR_API_URL="http://127.0.0.1:$GHCR_PORT" \
  PIPELINE_PRUNE_REFERENCES="ghcr.io/ravileal/anideck-api:v1.2.3"

: >"$STATE/push.log"; : >"$STATE/tags.log"
run_stage "anideck-release" "publish" "$(cat "$BUILD_ART")" "$INPUTS"
assert_rc "publish-stage-inputs-only" 0
assert_stdout_json "publish output: immutable tag + remote digest, no latest" \
  '.kind=="image" and .published==true and .version==$v and .commit==$c
   and .channel=="stable" and .remote_digest==$d
   and ((.tags | keys) == ["v1.2.3"])' \
  --arg v "$VERSION" --arg c "$COMMIT" --arg d "$DIGEST"
PUB_ART="$STATE/pub-art.json"; cp "$STATE/out" "$PUB_ART"
if grep -Fq -- "latest" "$STATE/push.log" || grep -Fq -- "latest" "$STATE/tags.log"; then
  fail "publish-stage-inputs-only touched latest"
else
  ok "publish-stage-inputs-only never pushes/tags latest"
fi

run_stage "anideck-release" "smoke" "$(cat "$PUB_ART")" "$INPUTS"
assert_rc "smoke-stage" 0
assert_stdout_json "smoke output carries passed result + image_artifact" \
  '.kind=="smoke" and .passed==true and .version==$v and .commit==$c
   and .digest==$d and (.image_artifact.kind=="image")
   and (.image_artifact.published==true)' \
  --arg v "$VERSION" --arg c "$COMMIT" --arg d "$DIGEST"
if grep -Fq -- "argv exec pipeline-smoke-" "$STATE/docker-argv.log" && \
   grep -Fq -- "typeof fetch" "$STATE/docker-argv.log"; then
  ok "smoke-stage: probes executed via docker exec node inside the anideck container"
else
  fail "smoke-stage: container probe exec missing: $(cat "$STATE/docker-argv.log")"
fi
if grep -Fq -- " -p 127.0.0.1:" "$STATE/docker-argv.log"; then
  fail "smoke-stage: published host loopback port (-p)"
else
  ok "smoke-stage: no -p 127.0.0.1 publish / no executor loopback dependency"
fi
if [ ! -s "$STATE/curl-called.log" ]; then
  ok "smoke-stage: no executor curl loopback probe"
else
  fail "smoke-stage: executor curl called"
fi
SMOKE_ART="$STATE/smoke-art.json"; cp "$STATE/out" "$SMOKE_ART"

: >"$STATE/push.log"; : >"$STATE/tags.log"
run_stage "anideck-release" "promote" "$(cat "$SMOKE_ART")" "$INPUTS"
assert_rc "promote-from-smoke-artifact" 0
assert_stdout_json "promote output carries promoted latest + image/smoke artifacts" \
  '.kind=="promote" and .passed==true and .result=="promoted"
   and .channel=="stable" and .digest==$d
   and (.image_artifact.kind=="image") and (.smoke_artifact.kind=="smoke")' \
  --arg d "$DIGEST"
PROMOTE_ART="$STATE/promote-art.json"; cp "$STATE/out" "$PROMOTE_ART"
if grep -Fq -- "latest" "$STATE/push.log"; then ok "promote moved latest"; else fail "promote did not push latest"; fi

run_stage "anideck-release" "prune" "$(cat "$PROMOTE_ART")" "$INPUTS"
assert_rc "prune-from-promote-artifact" 0
assert_stdout_json "prune consumes carried artifacts, removes old release, keeps current" \
  '.kind=="prune" and .passed==true and .result=="pruned"
   and .version==$v and .digest==$d and .removed_count==1
   and .removed[0].id==100' \
  --arg v "$VERSION" --arg d "$DIGEST"

# ---------------- 4. prerelease promote skip policy via motor env ----------------
PRE_INPUTS=$(jq -nc --arg v "1.3.0-beta.1" --arg c "$COMMIT" --arg r "v1.3.0-beta.1" \
  '{PIPELINE_RELEASE_VERSION:$v, PIPELINE_RELEASE_CHANNEL:"prerelease",
    PIPELINE_RELEASE_COMMIT:$c, PIPELINE_RELEASE_REF:$r}')
PRE_IMG=$(jq -nc --arg repo "$REPO" --arg d "$DIGEST" --arg c "$COMMIT" '{
  kind:"image", stage:"publish", ref:($repo+"@"+$d), local_image_id:"", remote_digest:$d,
  digest:$d, version:"1.3.0-beta.1", commit:$c, channel:"prerelease",
  tags:{"v1.3.0-beta.1":$d}, published:true, status:"found", pipeline:"anideck-release", run_id:"4242"}')
PRE_SMOKE=$(jq -nc --argjson img "$PRE_IMG" --arg d "$DIGEST" --arg c "$COMMIT" '{
  kind:"smoke", stage:"smoke", passed:true, version:"1.3.0-beta.1", commit:$c,
  digest:$d, channel:"prerelease", checks:[], failures:[],
  image_artifact:$img, pipeline:"anideck-release", run_id:"4242"}')
: >"$STATE/push.log"; : >"$STATE/tags.log"
run_stage "anideck-release" "promote" "$PRE_SMOKE" "$PRE_INPUTS"
assert_rc "promote-prerelease-skip" 0
assert_stdout_json "promote prerelease emits passed/skipped artifact and never moves latest" \
  '.kind=="promote" and .passed==true and .result=="skipped"
   and .channel=="prerelease" and (.image_artifact.kind=="image")
   and (.smoke_artifact.kind=="smoke")'
if [ -s "$STATE/push.log" ] || [ -s "$STATE/tags.log" ]; then
  fail "promote prerelease called docker push/tag"
else
  ok "promote prerelease made no docker push/tag"
fi

# ---------------- 5. shared release-input helper mapping ----------------
MAP=$(EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION="9.9.9" PIPELINE_RELEASE_VERSION="0.0.1" bash -c '
  . "'"$SCRIPTS"'/lib/release-inputs.sh"
  release_load_inputs
  printf "%s\n" "$PIPELINE_RELEASE_VERSION"')
if [ "$MAP" = "9.9.9" ]; then
  ok "release-inputs helper prefers EVENT_HUB_INPUT_* over stale plain env"
else
  fail "release-inputs helper returned '$MAP' (wanted 9.9.9)"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ]
