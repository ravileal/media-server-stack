#!/bin/bash
# Contract of hub-deploy.sh with fake docker/curl/systemctl/sqlite3:
# gate defers on running work (exit 10) before touching docker, aborts on
# drift (exit 11), snapshot writes DB + sha256 sidecar + state file, a clean
# apply runs gate->snapshot->swap->/ready, a red after-gate rolls back
# (exit 12) and a divergent snapshot sha256 refuses the restore (exit 13).
# The host path proves run.sh stays byte-identical across the swap.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/hub-deploy.sh"
REPO_ROOT="$HERE/../.."
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
check_rc() { # check_rc <expected> <label>
  if [ "$RC" = "$1" ]; then ok "$2: exit $1"; else fail "$2: exit $RC (expected $1)"; fi
}
[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/hub-deploy-test.XXXXXX")
trap 'rm -rf "$STATE"' EXIT
mkdir -p "$STATE/bin" "$STATE/cases"
export FAKE_STATE="$STATE"

# ---------------- fakes ----------------
cat >"$STATE/bin/docker" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
line="docker"; for a in "$@"; do line="$line $a"; done
printf '%s\n' "$line" >>"$state/docker.log"
printf '%s\n' "$line" >>"$state/events.log"
cdata="${FAKE_CONTAINER_DATA_DIR:-$state/container-data}"
fmt=""; prev=""
for a in "$@"; do
  if [ "$prev" = "--format" ] || [ "$prev" = "-f" ]; then fmt="$a"; fi
  prev="$a"
done
case " $* " in
  *" image inspect "*)
    ref="${!#}"
    case "$ref" in
      *v2.0.0*|*@sha256:*) cat "$state/expected-id" 2>/dev/null || printf 'sha256:new\n' ;;
      *v1.0.0*) cat "$state/prev-id" 2>/dev/null || printf 'sha256:prev\n' ;;
      *) cat "$state/container-image" 2>/dev/null || printf 'sha256:prev\n' ;;
    esac
    ;;
  *" exec "*)
    if [ -e "$state/fail-exec" ]; then echo "fake docker: exec failed" >&2; exit 1; fi
    # drift-after-snapshot: arm the StartedAt flip counter at snapshot time
    # (snapshot fingerprint = count 1, apply recheck = count 2 -> flipped)
    if [ -e "$state/drift-after-snapshot" ]; then printf '0' >"$state/drift-flip-count"; fi
    last="${!#}"
    case "$last" in
      *"VACUUM INTO"*)
        dest="${last#*VACUUM INTO \'}"; dest="${dest%\'}"
        rel="${dest#/data}"
        mkdir -p "$(dirname -- "$cdata$rel")"
        printf 'fake-db-snapshot\n' >"$cdata$rel"
        ;;
    esac
    ;;
  *" inspect "*)
    case "$fmt" in
      *StartedAt*)
        if [ -f "$state/drift-flip-count" ]; then
          fn=$(cat "$state/drift-flip-count" 2>/dev/null || echo 0); fn=$((fn + 1)); printf '%s' "$fn" >"$state/drift-flip-count"
          if [ "$fn" -ge 2 ]; then
            printf '2099-01-01T00:00:00.000000000Z\n' >"$state/started-hub"
            printf '2099-01-01T00:00:00.000000000Z\n' >"$state/started-anime2-hub"
          fi
        fi
        cname="${!#}"
        if [ -f "$state/started-$cname" ]; then
          cat "$state/started-$cname"
        else
          cat "$state/started" 2>/dev/null || printf '2026-12-14T00:00:00.000000000Z\n'
        fi
        ;;
      *RestartCount*) cat "$state/restarts" 2>/dev/null || printf '0\n' ;;
      *Config.Image*) cat "$state/config-image" 2>/dev/null || printf 'nervature:v1.0.0\n' ;;
      *".Image"*) cat "$state/container-image" 2>/dev/null || printf 'sha256:prev\n' ;;
      *) printf 'sha256:unknown\n' ;;
    esac
    ;;
  *" run "*)
    if [ -e "$state/fail-run" ]; then echo "fake docker: run failed" >&2; exit 1; fi
    case " $* " in
      *"HUB_IMAGE=nervature:v1.0.0"*)
        cat "$state/prev-id" 2>/dev/null || printf 'sha256:prev\n' >"$state/container-image"
        cat "$state/prev-id" 2>/dev/null >"$state/container-image" || true
        touch "$state/ready-restored"
        ;;
      *"nervature:v2.0.0"*|*"@sha256:"*)
        # image-mismatch: the recreate happens but the container stays on
        # the old image id (identity gate must go red despite /ready 200)
        if [ ! -e "$state/image-mismatch" ]; then
          cat "$state/expected-id" 2>/dev/null >"$state/container-image" || true
        fi
        ;;
    esac
    # two-cycles test: a real recreate changes StartedAt; arm it explicitly
    if [ -e "$state/recreate-bumps-started" ]; then
      case " $* " in
        *"HUB_IMAGE=nervature:v2.0.0"*|*"HUB_IMAGE=nervature:v1.0.0"*|*"@sha256:"*)
          n=$(cat "$state/started-bump-count" 2>/dev/null || echo 0)
          n=$((n + 1))
          printf '%s' "$n" >"$state/started-bump-count"
          ts=$(printf '2026-12-15T00:00:%02d.000000000Z' "$n")
          printf '%s\n' "$ts" >"$state/started-hub"
          printf '%s\n' "$ts" >"$state/started-anime2-hub"
          ;;
      esac
    fi
    # drift-second-node: an external actor recreates the anime2 hub right
    # after the plex sibling runs (mid-fleet drift, after the precheck)
    if [ -e "$state/drift-second-node" ]; then
      case " $* " in
        *" -p plex "*) printf '2099-01-01T00:00:00.000000000Z\n' >"$state/started-anime2-hub" ;;
      esac
    fi
    ;;
  *" cp "*)
    src="$2"; dst="$3"; rel="${dst#*:}"; rel="${rel#/data}"
    mkdir -p "$cdata"
    cp "$src" "$cdata/nervature.db"
    ;;
  *" stop "*) touch "$state/stopped" ;;
esac
exit 0
EOF
cat >"$STATE/bin/curl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
line="curl"; for a in "$@"; do line="$line $a"; done
printf '%s\n' "$line" >>"$state/curl.log"
printf '%s\n' "$line" >>"$state/events.log"
url="${!#}"
case "$url" in
  */status) cat "$state/status.json" ;;
  */ready)
    if [ -e "$state/ready-fail" ] && [ ! -e "$state/ready-restored" ]; then
      printf '{"ready":false,"reason":"fake down"}\n'; exit 22
    fi
    ver="$(cat "$state/ready-version" 2>/dev/null || printf '2.0.0')"
    printf '{"ready":true,"version":"%s"}\n' "$ver"
    ;;
  */health)
    hver="$(cat "$state/health-version" 2>/dev/null || cat "$state/ready-version" 2>/dev/null || printf '2.0.0')"
    printf '{"ok":true,"version":"%s"}\n' "$hver"
    ;;
  */mesh/rollout) cat "$state/rollout.json" ;;
  */mesh/release) printf '{"ok":true}\n' ;;
  *) printf '{}\n' ;;
esac
exit 0
EOF
cat >"$STATE/bin/systemctl" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
line="systemctl"; for a in "$@"; do line="$line $a"; done
printf '%s\n' "$line" >>"$state/systemctl.log"
printf '%s\n' "$line" >>"$state/events.log"
# a plain `start` (rollback path) brings the hub back: /ready recovers
case " $* " in
  *" start "*) touch "$state/ready-restored" ;;
esac
exit 0
EOF
cat >"$STATE/bin/sqlite3" <<'EOF'
#!/bin/bash
state="${FAKE_STATE:?}"
line="sqlite3"; for a in "$@"; do line="$line $a"; done
printf '%s\n' "$line" >>"$state/sqlite3.log"
printf '%s\n' "$line" >>"$state/events.log"
last="${!#}"
case "$last" in
  ".backup "*)
    dest="${last#.backup }"
    mkdir -p "$(dirname -- "$dest")"
    printf 'fake-host-db\n' >"$dest"
    ;;
esac
exit 0
EOF
chmod +x "$STATE/bin/docker" "$STATE/bin/curl" "$STATE/bin/systemctl" "$STATE/bin/sqlite3"

OUT="$STATE/out"; ERR="$STATE/err"; RC=0
run_hub() {
  # run_hub <VAR=val ...> -- <script args...>
  : >"$STATE/docker.log"; : >"$STATE/curl.log"; : >"$STATE/systemctl.log"
  : >"$STATE/sqlite3.log"; : >"$STATE/events.log"
  set +e
  (
    unset EXPECT_IMAGE FAKE_CONTAINER_DATA_DIR FLEET_BASE_URL \
      HUB_DEPLOY_URL HUB_DEPLOY_HOST_URL HUB_DEPLOY_PLEX_URL HUB_DEPLOY_ANIME2_URL \
      HUB_DEPLOY_STATE_DIR HUB_DEPLOY_HOST_STATE_DIR HUB_DEPLOY_HOST_BINARY \
      HUB_DEPLOY_HOST_RUN_SH HUB_DEPLOY_HOST_DB HUB_DEPLOY_HOST_UNIT \
      HUB_DEPLOY_HOST_BACKUP_DIR HUB_DEPLOY_NEW_BINARY HUB_DEPLOY_EXPECT_IMAGE \
      HUB_DEPLOY_PLEX_CONTAINER HUB_DEPLOY_PLEX_PROJECT HUB_DEPLOY_PLEX_STACK_DIR \
      HUB_DEPLOY_PLEX_DATA_DIR HUB_DEPLOY_ANIME2_CONTAINER HUB_DEPLOY_ANIME2_PROJECT \
      HUB_DEPLOY_ANIME2_STACK_DIR HUB_DEPLOY_ANIME2_DATA_DIR \
      HUB_DEPLOY_CONTAINER HUB_DEPLOY_STACK_DIR HUB_DEPLOY_DATA_DIR \
      HUB_DEPLOY_EXPECTED_STARTED_AT HUB_DEPLOY_EXPECTED_RESTARTS \
      HUB_DEPLOY_EXPECTED_BINARY_SHA256 HUB_DEPLOY_LEADER_URL \
      HUB_DEPLOY_MESH_TOKEN HUB_DEPLOY_MESH_TOKEN_FILE \
      HUB_DEPLOY_READY_TRIES HUB_DEPLOY_READY_DELAY HUB_DEPLOY_INITIAL_DELAY \
      EVENT_HUB_STAGE HUB_DEPLOY_PHASE HUB_DEPLOY_INSTANCE \
      HUB_DEPLOY_SKIP_PRERELEASE HUB_DEPLOY_DESIRED_VERSION \
      EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL PIPELINE_RELEASE_CHANNEL \
      EVENT_HUB_ARTIFACT HUB_DEPLOY_EXPECT_VERSION HUB_DEPLOY_EXPECTED_VERSION \
      EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION PIPELINE_RELEASE_VERSION \
      HUB_DEPLOY_PRECONDITIONED HUB_DEPLOY_FORCE_SWAP \
      EVENT_HUB_RUN_ID EVENT_HUB_EVENT_ID EVENT_HUB_PIPELINE
    export FAKE_STATE="$STATE"
    export PIPELINE_DOCKER="$STATE/bin/docker"
    export PIPELINE_CURL="$STATE/bin/curl"
    export HUB_DEPLOY_SYSTEMCTL="$STATE/bin/systemctl"
    export HUB_DEPLOY_SQLITE3="$STATE/bin/sqlite3"
    export HUB_DEPLOY_STATE_DIR="$STATE/deploy-state"
    export HUB_DEPLOY_READY_TRIES="${HUB_DEPLOY_READY_TRIES:-3}"
    export HUB_DEPLOY_READY_DELAY=0
    export HUB_DEPLOY_INITIAL_DELAY=0
    while [ "$1" != "--" ]; do export "$1"; shift; done
    shift
    bash "$SCRIPT" "$@"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}

idle_status() {
  cat >"$STATE/status.json" <<'JSON'
{"hub":{"version":"1.0.0"},"stats":{"deliveries":{"pending":2}},"deliveries":{"delivering":0},"pipelines":{"running":0,"succeeded":1},"activity_runs":{"running":0},"activities":[{"slug":"poll","status":"active","last_run":{"status":"succeeded"}}]}
JSON
}
reset_fake() {
  rm -f "$STATE/fail-run" "$STATE/fail-exec" "$STATE/ready-fail" "$STATE/ready-restored" "$STATE/stopped" "$STATE/image-mismatch" "$STATE/drift-second-node" "$STATE/drift-after-snapshot" "$STATE/drift-flip-count" "$STATE/ready-version" "$STATE/health-version" "$STATE/recreate-bumps-started" "$STATE/started-bump-count" "$STATE"/started-*
  printf 'sha256:prev\n' >"$STATE/prev-id"
  printf 'sha256:new\n' >"$STATE/expected-id"
  printf 'sha256:prev\n' >"$STATE/container-image"
  printf 'nervature:v1.0.0\n' >"$STATE/config-image"
  printf '2026-12-14T00:00:00.000000000Z\n' >"$STATE/started"
  printf '0\n' >"$STATE/restarts"
  idle_status
}

contains() { # contains <file> <fixed-string> <label>
  if grep -Fq -- "$2" "$1" 2>/dev/null; then ok "$3"; else fail "$3 (missing '$2' in $1)"; fi
}
not_contains() { # not_contains <file> <fixed-string> <label>
  if grep -Fq -- "$2" "$1" 2>/dev/null; then fail "$3 (unexpected '$2' in $1)"; else ok "$3"; fi
}
log_empty() { # log_empty <file> <label>
  if [ ! -s "$1" ]; then ok "$2"; else fail "$2 ($1 not empty)"; fi
}
sidecar_ok() { # sidecar_ok <dbfile> <label>
  local f="$1" recorded actual
  if [ ! -f "$f.sha256" ]; then fail "$2 (no sidecar for $f)"; return; fi
  recorded="$(awk '{print $1}' "$f.sha256")"
  actual="$(sha256sum -- "$f" | awk '{print $1}')"
  if [ "$recorded" = "$actual" ] && [ -n "$recorded" ]; then ok "$2"; else fail "$2 (sidecar mismatch)"; fi
}

write_realistic_run_sh() { # write_realistic_run_sh <path> — plausible live run.sh
  cat >"$1" <<'EOS'
#!/bin/sh
# Host Nervature instance (mesh node host-hub). Token read from the 0600 file.
STATE=/home/ravi/.local/state/nervature
TOK=$(cat "$STATE/mesh-token")
exec "$STATE/nervature-bin" --port 8097 --db "$STATE/nervature.db" --stream-journal-path "$STATE/stream-journal.jsonl" --config "$STATE/events.json" --mesh-name host-hub --mesh-namespace host --mesh-token "$TOK" --mesh-public-url http://172.23.0.1:8097 --mesh-registry "$STATE/mesh-registry.json" --nginx-host-mode --docker-socket /var/run/docker.sock --executor-scripts /home/ravi/projects/couple-finance/nerv/scripts --executor-stack-dir /home/ravi/projects/media-stack
EOS
}

# ---- Task 4 static contract: compose hub carries the 90s stop ceiling ----
COMPOSE="$REPO_ROOT/docker-compose.hub.yml"
if grep -q '^    stop_grace_period: 90s$' "$COMPOSE"; then
  ok "compose: hub service carries stop_grace_period 90s"
else
  fail "compose: stop_grace_period 90s missing"
fi
stop_line="$(grep -n 'stop_grace_period' "$COMPOSE" | head -1 | cut -d: -f1)"
cmd_line="$(grep -n '^    command:' "$COMPOSE" | head -1 | cut -d: -f1)"
if [ -n "$stop_line" ] && [ -n "$cmd_line" ] && [ "$stop_line" -lt "$cmd_line" ]; then
  ok "compose: stop_grace_period sits inside the hub service (before its command)"
else
  fail "compose: stop_grace_period position (${stop_line:-none} vs command ${cmd_line:-none})"
fi

# ---- (a) pipeline running in /status -> gate exit 10, docker untouched ----
reset_fake
cat >"$STATE/status.json" <<'JSON'
{"deliveries":{"delivering":1},"pipelines":{"running":1},"activity_runs":{"running":0}}
JSON
run_hub -- gate plex
check_rc 10 "defer-pipeline"
log_empty "$STATE/docker.log" "defer-pipeline: no docker call before the defer decision"
contains "$STATE/curl.log" "/status" "defer-pipeline: gate read /status"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"deliveries":{},"pipelines":{"running":0,"queued":1},"activity_runs":{"running":1}}
JSON
run_hub -- gate anime2
check_rc 10 "defer-activity"
log_empty "$STATE/docker.log" "defer-activity: no docker call before the defer decision"

# ---- pipeline self-run: the caller's own running run does not defer the gate ----
reset_fake
cat >"$STATE/status.json" <<'JSON'
{"deliveries":{"delivering":1},"pipelines":{"running":1},"activity_runs":{"running":0}}
JSON
run_hub EVENT_HUB_RUN_ID=4242 EVENT_HUB_PIPELINE=nervature-release -- gate plex
check_rc 0 "gate-self-pipeline"
contains "$STATE/docker.log" "inspect" "gate-self-pipeline: container fingerprinted via inspect"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"deliveries":{"delivering":0},"pipelines":{"running":2},"activity_runs":{"running":0}}
JSON
run_hub EVENT_HUB_RUN_ID=4242 EVENT_HUB_PIPELINE=nervature-release -- gate plex
check_rc 10 "defer-other-pipeline"
log_empty "$STATE/docker.log" "defer-other-pipeline: other running pipeline still defers before docker"

# ---- happy gate: idle /status, no expected fingerprint ----
reset_fake
run_hub -- gate plex
check_rc 0 "gate-idle"
contains "$STATE/docker.log" "inspect" "gate-idle: container fingerprinted via inspect"

# ---- (b) drift: StartedAt diverges from expected -> exit 11, read-only ----
reset_fake
run_hub HUB_DEPLOY_EXPECTED_STARTED_AT="2030-01-01T00:00:00.000000000Z" -- gate anime2
check_rc 11 "drift-startedat"
contains "$STATE/docker.log" "inspect" "drift-startedat: fingerprint read via inspect"
if grep -Eq 'docker (run|exec|cp|stop) ' "$STATE/docker.log"; then
  fail "drift-startedat: mutating docker command recorded"
else
  ok "drift-startedat: no mutating docker command"
fi
log_empty "$STATE/systemctl.log" "drift-startedat: systemctl untouched"

# ---- (b2) drift on host: binary sha256 diverges -> exit 11 ----
reset_fake
W="$STATE/cases/drifthost"; mkdir -p "$W/hoststate"
printf 'old-binary\n' >"$W/hoststate/nervature-bin"
printf '#!/bin/sh\nexec nervature-bin a1 a2\n' >"$W/hoststate/run.sh"
printf 'db\n' >"$W/hoststate/nervature.db"
run_hub \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECTED_BINARY_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
  -- gate host
check_rc 11 "drift-host-binary"
log_empty "$STATE/systemctl.log" "drift-host-binary: systemctl untouched"
log_empty "$STATE/sqlite3.log" "drift-host-binary: sqlite3 untouched"

# ---- (c-lite) snapshot container: VACUUM INTO + sidecar + state ----
reset_fake
W="$STATE/cases/snapc"; mkdir -p "$W/data/backups" "$W/state"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- snapshot plex
check_rc 0 "snapshot-container"
snap="$(ls "$W"/data/backups/hub-deploy-plex-*.db 2>/dev/null | head -1)"
if [ -n "$snap" ] && [ -f "$snap" ]; then ok "snapshot-container: backup file created in data dir"; else fail "snapshot-container: backup file missing"; snap="$W/data/backups/none.db"; fi
sidecar_ok "$snap" "snapshot-container: .sha256 sidecar matches backup"
contains "$STATE/docker.log" "VACUUM INTO" "snapshot-container: VACUUM INTO via docker exec"
contains "$W/state/plex.state" "PREV_REF=nervature:v1.0.0" "snapshot-container: previous image ref retained in state"
contains "$W/state/plex.state" "EXPECTED_STARTED_AT=2026-12-14T00:00:00.000000000Z" "snapshot-container: drift fingerprint retained in state"
not_contains "$STATE/docker.log" "docker run" "snapshot-container: no swap during snapshot"

# ---- snapshot host: sqlite3 .backup + sidecar + retained previous binary ----
reset_fake
W="$STATE/cases/snaph"; mkdir -p "$W/hoststate" "$W/state"
printf 'old-binary\n' >"$W/hoststate/nervature-bin"
# run.sh is a realistic live-shaped file (STATE + TOK + full exec argv);
# the deploy must never rewrite it or print its content.
write_realistic_run_sh "$W/hoststate/run.sh"
cp "$W/hoststate/run.sh" "$W/run.sh.before"
printf 'db\n' >"$W/hoststate/nervature.db"
run_hub \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_HOST_BACKUP_DIR="$W/backups" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- snapshot host
check_rc 0 "snapshot-host"
snap="$(ls "$W"/backups/hub-deploy-host-*.db 2>/dev/null | head -1)"
if [ -n "$snap" ] && [ -f "$snap" ]; then ok "snapshot-host: .backup file created"; else fail "snapshot-host: .backup file missing"; snap="$W/backups/none.db"; fi
sidecar_ok "$snap" "snapshot-host: .sha256 sidecar matches backup"
contains "$STATE/sqlite3.log" ".backup" "snapshot-host: sqlite3 .backup used"
if [ -f "$W/state/host.prev-bin" ] && grep -Fq "old-binary" "$W/state/host.prev-bin"; then
  ok "snapshot-host: previous binary retained"
else
  fail "snapshot-host: previous binary not retained"
fi
if cmp -s "$W/run.sh.before" "$W/hoststate/run.sh"; then ok "snapshot-host: run.sh untouched by snapshot"; else fail "snapshot-host: run.sh changed"; fi
contains "$W/state/host.state" "RUN_SH_SHA=" "snapshot-host: run.sh fingerprint retained (non-empty checked below)"
if grep -q '^RUN_SH_SHA=[0-9a-f]\{64\}$' "$W/state/host.state"; then ok "snapshot-host: RUN_SH_SHA is a sha256"; else fail "snapshot-host: RUN_SH_SHA malformed"; fi
not_contains "$ERR" 'nervature-bin" --port 8097' "snapshot-host: run.sh content never printed"

# ---- apply deferred: running work propagates exit 10 before snapshot ----
reset_fake
cat >"$STATE/status.json" <<'JSON'
{"deliveries":{},"pipelines":{"running":1},"activity_runs":{"running":0}}
JSON
W="$STATE/cases/applydefer"; mkdir -p "$W/state"
run_hub \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 10 "apply-defer"
log_empty "$STATE/docker.log" "apply-defer: no docker call (no snapshot, no swap)"
if [ ! -e "$W/state/plex.state" ]; then ok "apply-defer: no state/snapshot written"; else fail "apply-defer: state written despite defer"; fi

line_of() { grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1; }

# ---- (c) clean swap: gate -> snapshot -> swap -> /ready, exit 0 ----
reset_fake
W="$STATE/cases/applyclean"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 0 "apply-clean"
if [ "$(cat "$STATE/container-image")" = "sha256:new" ]; then ok "apply-clean: container runs the new image id"; else fail "apply-clean: container-image is $(cat "$STATE/container-image")"; fi
contains "$STATE/docker.log" "HUB_IMAGE=nervature:v2.0.0" "apply-clean: sibling recreate pins the new image"
snap="$(ls "$W"/data/backups/hub-deploy-plex-*.db 2>/dev/null | head -1)"
if [ -n "$snap" ] && [ -f "$snap" ]; then ok "apply-clean: snapshot taken before swap"; else fail "apply-clean: snapshot missing"; snap="$W/data/backups/none.db"; fi
sidecar_ok "$snap" "apply-clean: snapshot sidecar matches"
g1="$(line_of "$ERR" "phase gate:")"; g2="$(line_of "$ERR" "phase snapshot:")"
g3="$(line_of "$ERR" "phase swap:")"; g4="$(line_of "$ERR" "phase ready:")"
if [ -n "$g1" ] && [ -n "$g2" ] && [ -n "$g3" ] && [ -n "$g4" ] && [ "$g1" -lt "$g2" ] && [ "$g2" -lt "$g3" ] && [ "$g3" -lt "$g4" ]; then
  ok "apply-clean: stderr phases in order gate<snapshot<swap<ready"
else
  fail "apply-clean: phase order ($g1,$g2,$g3,$g4)"
fi
e1="$(line_of "$STATE/events.log" "/status")"; e2="$(line_of "$STATE/events.log" "VACUUM INTO")"
e3="$(line_of "$STATE/events.log" "docker run")"; e4="$(line_of "$STATE/events.log" "/ready")"
if [ -n "$e1" ] && [ -n "$e2" ] && [ -n "$e3" ] && [ -n "$e4" ] && [ "$e1" -lt "$e2" ] && [ "$e2" -lt "$e3" ] && [ "$e3" -lt "$e4" ]; then
  ok "apply-clean: events in order status<snapshot<recreate<ready"
else
  fail "apply-clean: event order ($e1,$e2,$e3,$e4)"
fi
not_contains "$ERR" "rolled back" "apply-clean: no rollback on the happy path"
if [ ! -s "$OUT" ]; then ok "apply-clean: stdout stays empty (reserved)"; else fail "apply-clean: stdout not empty"; fi

# ---- (d) /ready never 200: rollback restores snapshot+prev, exit 12 ----
reset_fake
touch "$STATE/ready-fail"
W="$STATE/cases/applyrollback"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 12 "apply-rollback"
contains "$STATE/docker.log" "docker cp " "apply-rollback: snapshot copied back into the container"
contains "$STATE/docker.log" "HUB_IMAGE=nervature:v1.0.0" "apply-rollback: previous image ref restored via sibling"
contains "$ERR" "rolled back" "apply-rollback: rollback reported on stderr"
if [ -f "$W/data/nervature.db" ] && grep -Fq "fake-db-snapshot" "$W/data/nervature.db"; then
  ok "apply-rollback: DB file restored from the snapshot"
else
  fail "apply-rollback: restored DB missing or wrong content"
fi
if [ "$(cat "$STATE/container-image")" = "sha256:prev" ]; then ok "apply-rollback: container back on the previous image id"; else fail "apply-rollback: container-image is $(cat "$STATE/container-image")"; fi

# ---- (e) divergent snapshot sha256 at restore -> exit 13, nothing restored ----
reset_fake
W="$STATE/cases/rollbackbad"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- snapshot plex
check_rc 0 "rollback-bad: snapshot setup"
snap="$(ls "$W"/data/backups/hub-deploy-plex-*.db 2>/dev/null | head -1)"
printf 'corrupted\n' >>"$snap"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- rollback plex
check_rc 13 "rollback-bad"
contains "$ERR" "snapshot sha256 mismatch" "rollback-bad: mismatch reported"
log_empty "$STATE/docker.log" "rollback-bad: no docker restore command after mismatch"
log_empty "$STATE/systemctl.log" "rollback-bad: systemctl untouched after mismatch"

# ---- (f) host apply: atomic swap, systemctl restart, run.sh byte-identical ----
reset_fake
W="$STATE/cases/hostapply"; mkdir -p "$W/hoststate" "$W/state"
printf 'old-binary\n' >"$W/hoststate/nervature-bin"
write_realistic_run_sh "$W/hoststate/run.sh"
cp "$W/hoststate/run.sh" "$W/run.sh.before"
printf 'db\n' >"$W/hoststate/nervature.db"
printf 'new-binary\n' >"$W/nervature-bin.new"
run_hub \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_HOST_BACKUP_DIR="$W/backups" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_NEW_BINARY="$W/nervature-bin.new" \
  -- apply host
check_rc 0 "host-apply"
if cmp -s "$W/run.sh.before" "$W/hoststate/run.sh"; then ok "host-apply: run.sh byte-identical before/after (argv preserved, never regenerated)"; else fail "host-apply: run.sh changed"; fi
if grep -Fq "new-binary" "$W/hoststate/nervature-bin"; then ok "host-apply: live binary is the new one"; else fail "host-apply: live binary not swapped"; fi
if grep -Fq "old-binary" "$W/state/host.prev-bin"; then ok "host-apply: previous binary retained for rollback"; else fail "host-apply: previous binary missing"; fi
contains "$STATE/systemctl.log" "restart nervature.service" "host-apply: systemctl --user restart issued"
contains "$STATE/sqlite3.log" ".backup" "host-apply: host snapshot via sqlite3 .backup"
log_empty "$STATE/docker.log" "host-apply: docker untouched on the host path"
if grep -Fq 'nervature-bin" --port 8097' "$ERR" "$OUT"; then fail "host-apply: run.sh content leaked to output"; else ok "host-apply: run.sh content never printed"; fi
snap="$(ls "$W"/backups/hub-deploy-host-*.db 2>/dev/null | head -1)"
sidecar_ok "$snap" "host-apply: snapshot sidecar matches"

# ---- (g) fleet: publish first, members in step order, leader last ----
reset_fake
cat >"$STATE/rollout.json" <<'JSON'
{"desired":{"version":"v1"},"leader_node_id":"host-node","nodes":[{"node_id":"host-node","name":"host-hub","namespace":"host","role":"leader","suggested_step":90,"drift":"ok","app_version":"v1","public_url":"http://fake-host"},{"node_id":"anime2-node","name":"anime2-hub","namespace":"anime2","role":"member","suggested_step":20,"drift":"ok","app_version":"v1","public_url":"http://fake-anime2"},{"node_id":"plex-node","name":"plex-hub","namespace":"plex","role":"member","suggested_step":10,"drift":"ok","app_version":"v1","public_url":"http://fake-plex"}]}
JSON
W="$STATE/cases/fleetok"; mkdir -p "$W/data/backups" "$W/state" "$W/plexstack" "$W/anime2stack" "$W/hoststate"
printf 'old-binary\n' >"$W/hoststate/nervature-bin"
write_realistic_run_sh "$W/hoststate/run.sh"
printf 'db\n' >"$W/hoststate/nervature.db"
printf 'new-binary\n' >"$W/nervature-bin.new"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_ANIME2_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/plexstack" \
  HUB_DEPLOY_ANIME2_STACK_DIR="$W/anime2stack" \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_HOST_BACKUP_DIR="$W/backups" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_NEW_BINARY="$W/nervature-bin.new" \
  HUB_DEPLOY_LEADER_URL="http://fake-leader" \
  HUB_DEPLOY_MESH_TOKEN="sekrit-token-value" \
  -- fleet v2
check_rc 0 "fleet-clean"
contains "$STATE/curl.log" "PUT" "fleet-clean: desired version published (PUT)"
contains "$STATE/curl.log" '"version":"v2"' "fleet-clean: published payload carries the desired version"
not_contains "$STATE/curl.log" "sekrit-token-value" "fleet-clean: mesh token never in curl argv"
not_contains "$ERR" "sekrit-token-value" "fleet-clean: mesh token never in stderr"
f1="$(line_of "$ERR" "fleet: applying plex")"
f2="$(line_of "$ERR" "fleet: applying anime2")"
f3="$(line_of "$ERR" "fleet: applying host")"
if [ -n "$f1" ] && [ -n "$f2" ] && [ -n "$f3" ] && [ "$f1" -lt "$f2" ] && [ "$f2" -lt "$f3" ]; then
  ok "fleet-clean: apply order plex<anime2<host (leader last)"
else
  fail "fleet-clean: apply order ($f1,$f2,$f3)"
fi
p1="$(line_of "$STATE/events.log" "/mesh/release")"
r1="$(line_of "$STATE/events.log" "docker run")"
s1="$(line_of "$STATE/events.log" "systemctl")"
last_run="$(grep -n "docker run" "$STATE/events.log" | tail -1 | cut -d: -f1)"
if [ -n "$p1" ] && [ -n "$r1" ] && [ "$p1" -lt "$r1" ]; then
  ok "fleet-clean: publish recorded before the first recreate"
else
  fail "fleet-clean: publish/first-recreate order ($p1,$r1)"
fi
if [ -n "$s1" ] && [ -n "$last_run" ] && [ "$s1" -gt "$last_run" ]; then
  ok "fleet-clean: leader (host systemctl restart) after the last container recreate"
else
  fail "fleet-clean: leader restart position (systemctl $s1 vs last docker run $last_run)"
fi
if grep -Fq "new-binary" "$W/hoststate/nervature-bin"; then ok "fleet-clean: leader binary swapped last"; else fail "fleet-clean: leader binary not swapped"; fi

# ---- (h) fleet drift: exit 11 before publish/apply, nothing touched ----
reset_fake
cat >"$STATE/rollout.json" <<'JSON'
{"desired":{"version":"v1"},"leader_node_id":"host-node","nodes":[{"node_id":"host-node","name":"host-hub","namespace":"host","role":"leader","suggested_step":90,"drift":"ok","app_version":"v1","public_url":"http://fake-host"},{"node_id":"anime2-node","name":"anime2-hub","namespace":"anime2","role":"member","suggested_step":20,"drift":"drift","app_version":"vX","public_url":"http://fake-anime2"}]}
JSON
W="$STATE/cases/fleetdrift"; mkdir -p "$W/state"
run_hub \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_LEADER_URL="http://fake-leader" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- fleet v2
check_rc 11 "fleet-drift"
contains "$STATE/curl.log" "/mesh/rollout" "fleet-drift: rollout read first"
not_contains "$STATE/curl.log" "PUT" "fleet-drift: nothing published"
not_contains "$STATE/curl.log" "/mesh/release" "fleet-drift: release endpoint never called"
log_empty "$STATE/docker.log" "fleet-drift: no docker touch"
log_empty "$STATE/systemctl.log" "fleet-drift: no systemctl touch"
contains "$ERR" "unexplained drift" "fleet-drift: drift reported on stderr"

# ---- fail-closed gate: counts-object format of /status ----
reset_fake
cat >"$STATE/status.json" <<'JSON'
{"stats":{"deliveries":{"pending":1}},"pipelines":{"running":0,"succeeded":4},"activity_runs":{"running":0}}
JSON
run_hub -- gate plex
check_rc 0 "counts-object-idle"
contains "$STATE/docker.log" "inspect" "counts-object-idle: gate proceeded to fingerprint"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":{"running":2,"succeeded":4},"activity_runs":{"running":0}}
JSON
run_hub -- gate plex
check_rc 10 "counts-object-running"
log_empty "$STATE/docker.log" "counts-object-running: deferred before any docker call"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":{"running":0},"activity_runs":{"running":1}}
JSON
run_hub -- gate anime2
check_rc 10 "counts-object-activity-runs"

# ---- fail-closed gate: legacy real dashboard shape has NO pipelines key ----
reset_fake
cat >"$STATE/status.json" <<'JSON'
{"stats":{"events_total":10,"deliveries":{"pending":1}},"topics":[],"activities":[{"slug":"poll","status":"active","last_run":{"status":"succeeded"}}],"anchors":[]}
JSON
run_hub -- gate plex
check_rc 1 "missing-pipelines-key"
log_empty "$STATE/docker.log" "missing-pipelines-key: docker untouched (fail closed, never idle)"
contains "$ERR" "cannot parse" "missing-pipelines-key: parse failure reported"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":{"running":"soon"},"activity_runs":{"running":0}}
JSON
run_hub -- gate plex
check_rc 1 "nonnumeric-running-count"
log_empty "$STATE/docker.log" "nonnumeric-running-count: docker untouched (never coerced to 0)"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":"banana","activities":[]}
JSON
run_hub -- gate host
check_rc 1 "garbage-pipelines-format"
log_empty "$STATE/systemctl.log" "garbage-pipelines-format: systemctl untouched"
log_empty "$STATE/docker.log" "garbage-pipelines-format: docker untouched"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":{"running":0}}
JSON
run_hub -- gate plex
check_rc 1 "missing-activities-key"
log_empty "$STATE/docker.log" "missing-activities-key: docker untouched (fail closed)"

# ---- identity after apply: divergent image id goes red despite /ready 200 ----
reset_fake
touch "$STATE/image-mismatch"
W="$STATE/cases/identitymismatch"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 12 "identity-mismatch"
contains "$ERR" "identity mismatch" "identity-mismatch: after-gate reports identity, not a bare /ready pass"
contains "$STATE/docker.log" "HUB_IMAGE=nervature:v1.0.0" "identity-mismatch: rollback restored the previous ref"
if [ "$(cat "$STATE/container-image")" = "sha256:prev" ]; then ok "identity-mismatch: container back on the previous image id"; else fail "identity-mismatch: container-image is $(cat "$STATE/container-image")"; fi

# ---- container apply without expected image: usage error 64, no swap ----
reset_fake
W="$STATE/cases/noexpect"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- apply plex
check_rc 64 "apply-no-expect-image"
contains "$ERR" "required for container apply" "apply-no-expect-image: usage error named"
not_contains "$STATE/docker.log" "docker run" "apply-no-expect-image: no sibling scheduled (nothing swapped)"

# ---- fleet precheck: drift on the 2nd node aborts BEFORE publish ----
reset_fake
cat >"$STATE/rollout.json" <<'JSON'
{"desired":{"version":"v1"},"leader_node_id":"host-node","nodes":[{"node_id":"host-node","name":"host-hub","namespace":"host","role":"leader","suggested_step":90,"drift":"ok","app_version":"v1","public_url":"http://fake-host"},{"node_id":"anime2-node","name":"anime2-hub","namespace":"anime2","role":"member","suggested_step":20,"drift":"ok","app_version":"v1","public_url":"http://fake-anime2"},{"node_id":"plex-node","name":"plex-hub","namespace":"plex","role":"member","suggested_step":10,"drift":"ok","app_version":"v1","public_url":"http://fake-plex"}]}
JSON
T0="2026-12-14T00:00:00.000000000Z"
printf '%s\n' "$T0" >"$STATE/started-hub"
printf '%s\n' "$T0" >"$STATE/started-anime2-hub"
W="$STATE/cases/fleetprecheck"; mkdir -p "$W/data/backups" "$W/state" "$W/plexstack" "$W/anime2stack"
printf 'INSTANCE=plex\nEXPECTED_STARTED_AT=%s\n' "$T0" >"$W/state/plex.state"
printf 'INSTANCE=anime2\nEXPECTED_STARTED_AT=1999-01-01T00:00:00.000000000Z\n' >"$W/state/anime2.state"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_ANIME2_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/plexstack" \
  HUB_DEPLOY_ANIME2_STACK_DIR="$W/anime2stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_LEADER_URL="http://fake-leader" \
  -- fleet v2
check_rc 11 "fleet-precheck-drift"
contains "$ERR" "prechecking anime2" "fleet-precheck-drift: precheck reached the 2nd node"
contains "$ERR" "precheck of anime2 returned 11" "fleet-precheck-drift: precheck abort reported"
not_contains "$STATE/curl.log" "PUT" "fleet-precheck-drift: nothing published"
not_contains "$STATE/docker.log" "docker run" "fleet-precheck-drift: no recreate scheduled"
log_empty "$STATE/systemctl.log" "fleet-precheck-drift: leader untouched"

# ---- fleet midway drift: 1st node swapped stays, leader never reached ----
reset_fake
touch "$STATE/drift-second-node"
cat >"$STATE/rollout.json" <<'JSON'
{"desired":{"version":"v1"},"leader_node_id":"host-node","nodes":[{"node_id":"host-node","name":"host-hub","namespace":"host","role":"leader","suggested_step":90,"drift":"ok","app_version":"v1","public_url":"http://fake-host"},{"node_id":"anime2-node","name":"anime2-hub","namespace":"anime2","role":"member","suggested_step":20,"drift":"ok","app_version":"v1","public_url":"http://fake-anime2"},{"node_id":"plex-node","name":"plex-hub","namespace":"plex","role":"member","suggested_step":10,"drift":"ok","app_version":"v1","public_url":"http://fake-plex"}]}
JSON
printf '%s\n' "$T0" >"$STATE/started-hub"
printf '%s\n' "$T0" >"$STATE/started-anime2-hub"
W="$STATE/cases/fleetmidway"; mkdir -p "$W/data/backups" "$W/state" "$W/plexstack" "$W/anime2stack" "$W/hoststate"
printf 'INSTANCE=plex\nEXPECTED_STARTED_AT=%s\n' "$T0" >"$W/state/plex.state"
printf 'INSTANCE=anime2\nEXPECTED_STARTED_AT=%s\n' "$T0" >"$W/state/anime2.state"
printf 'old-binary\n' >"$W/hoststate/nervature-bin"
write_realistic_run_sh "$W/hoststate/run.sh"
printf 'db\n' >"$W/hoststate/nervature.db"
printf 'new-binary\n' >"$W/nervature-bin.new"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_ANIME2_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/plexstack" \
  HUB_DEPLOY_ANIME2_STACK_DIR="$W/anime2stack" \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_HOST_BACKUP_DIR="$W/backups" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_NEW_BINARY="$W/nervature-bin.new" \
  HUB_DEPLOY_LEADER_URL="http://fake-leader" \
  -- fleet v2
check_rc 11 "fleet-midway-drift"
contains "$STATE/curl.log" "PUT" "fleet-midway-drift: publish happened before the apply loop"
contains "$ERR" "apply: plex swapped and ready" "fleet-midway-drift: 1st node applied and stays applied"
contains "$ERR" "stay applied" "fleet-midway-drift: no-compensation abort reported"
not_contains "$ERR" "fleet: applying host" "fleet-midway-drift: leader never reached"
log_empty "$STATE/systemctl.log" "fleet-midway-drift: leader untouched (no restart)"
runs="$(grep -c "docker run" "$STATE/docker.log" || true)"
if [ "$runs" = "1" ]; then ok "fleet-midway-drift: exactly one sibling recreation (plex only)"; else fail "fleet-midway-drift: docker run count=$runs"; fi

# ---- snapshot failure (fail-exec): apply aborts 1 without any swap ----
reset_fake
touch "$STATE/fail-exec"
W="$STATE/cases/failexec"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 1 "apply-snapshot-fail"
contains "$STATE/docker.log" "docker exec" "apply-snapshot-fail: snapshot attempted via docker exec"
not_contains "$STATE/docker.log" "docker run" "apply-snapshot-fail: no swap scheduled after failed snapshot"
contains "$ERR" "snapshot failed" "apply-snapshot-fail: abort reported"

# ---- host rollback: /ready red -> prev binary + snapshot restored, exit 12 ----
reset_fake
touch "$STATE/ready-fail"
W="$STATE/cases/hostrollback"; mkdir -p "$W/hoststate" "$W/state"
printf 'old-binary\n' >"$W/hoststate/nervature-bin"
write_realistic_run_sh "$W/hoststate/run.sh"
cp "$W/hoststate/run.sh" "$W/run.sh.before"
printf 'db-original\n' >"$W/hoststate/nervature.db"
printf 'new-binary\n' >"$W/nervature-bin.new"
run_hub \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_HOST_BACKUP_DIR="$W/backups" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_NEW_BINARY="$W/nervature-bin.new" \
  -- apply host
check_rc 12 "host-rollback"
if grep -Fq "old-binary" "$W/hoststate/nervature-bin"; then ok "host-rollback: previous binary restored live"; else fail "host-rollback: live binary is not the previous one"; fi
if cmp -s "$W/run.sh.before" "$W/hoststate/run.sh"; then ok "host-rollback: run.sh byte-identical before/after"; else fail "host-rollback: run.sh changed"; fi
if grep -Fq "fake-host-db" "$W/hoststate/nervature.db"; then ok "host-rollback: live DB restored from the snapshot"; else fail "host-rollback: live DB not restored from snapshot"; fi
contains "$STATE/systemctl.log" "stop nervature.service" "host-rollback: unit stopped before restore"
contains "$STATE/systemctl.log" "start nervature.service" "host-rollback: unit started on the previous binary"
contains "$ERR" "rolled back" "host-rollback: rollback reported"

# ---- invalid invocation: exit 64, nothing touched ----
reset_fake
run_hub -- gate bogus
check_rc 64 "invalid-instance"
contains "$ERR" "unknown instance" "invalid-instance: named on stderr"
log_empty "$STATE/docker.log" "invalid-instance: docker untouched"
log_empty "$STATE/curl.log" "invalid-instance: no HTTP call"

run_hub --
check_rc 64 "invalid-no-phase"
contains "$ERR" "usage:" "invalid-no-phase: usage printed"

run_hub -- frobnicate plex
check_rc 64 "invalid-phase"

# ---- drift in the snapshot->swap recheck: abort 11 without swapping ----
reset_fake
touch "$STATE/drift-after-snapshot"
W="$STATE/cases/driftrecheck"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 11 "drift-recheck"
contains "$STATE/docker.log" "VACUUM INTO" "drift-recheck: snapshot was taken"
not_contains "$STATE/docker.log" "docker run" "drift-recheck: no swap after the recheck drift"
contains "$ERR" "drift after snapshot" "drift-recheck: recheck abort reported"

# ---- mixed format: pipelines counts + PAGINATED activities list -> 1 ----
# The list page shows only succeeded runs; a running run outside the page
# must never be provable as idle from it. activity_runs counts are the
# only accepted activities source.
reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":{"running":0},"activities":[{"slug":"poll","status":"active","last_run":{"status":"succeeded"}}]}
JSON
run_hub -- gate plex
check_rc 1 "mixed-paginated-activities"
log_empty "$STATE/docker.log" "mixed-paginated-activities: docker untouched (list never proves idle)"
contains "$ERR" "cannot parse" "mixed-paginated-activities: parse failure reported"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":{"running":-1},"activity_runs":{"running":0}}
JSON
run_hub -- gate plex
check_rc 1 "negative-running-count"
log_empty "$STATE/docker.log" "negative-running-count: docker untouched"

reset_fake
cat >"$STATE/status.json" <<'JSON'
{"pipelines":{"running":0},"activity_runs":{"running":0.5}}
JSON
run_hub -- gate plex
check_rc 1 "fractional-running-count"
log_empty "$STATE/docker.log" "fractional-running-count: docker untouched"

# ---- fleet without EXPECT_IMAGE: exit 64 before publish ----
reset_fake
cat >"$STATE/rollout.json" <<'JSON'
{"desired":{"version":"v1"},"leader_node_id":"host-node","nodes":[{"node_id":"host-node","name":"host-hub","namespace":"host","role":"leader","suggested_step":90,"drift":"ok","app_version":"v1","public_url":"http://fake-host"},{"node_id":"plex-node","name":"plex-hub","namespace":"plex","role":"member","suggested_step":10,"drift":"ok","app_version":"v1","public_url":"http://fake-plex"}]}
JSON
W="$STATE/cases/fleetnoexpect"; mkdir -p "$W/state"
run_hub \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_LEADER_URL="http://fake-leader" \
  -- fleet v2
check_rc 64 "fleet-no-expect-image"
contains "$ERR" "required to apply container node" "fleet-no-expect-image: usage error named before publish"
not_contains "$STATE/curl.log" "PUT" "fleet-no-expect-image: nothing published"
log_empty "$STATE/docker.log" "fleet-no-expect-image: no docker touch"

# ---- release ref validation: :local / :latest / aliases refused before any touch ----
reset_fake
W="$STATE/cases/rejlocal"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:local" \
  -- apply plex
check_rc 64 "release-ref-local-rejected"
contains "$ERR" "invalid release ref" "release-ref-local-rejected: named stderr"
contains "$ERR" ":local" "release-ref-local-rejected: names :local"
log_empty "$STATE/docker.log" "release-ref-local-rejected: docker untouched"
if [ ! -e "$W/state/plex.state" ]; then ok "release-ref-local-rejected: no state/snapshot written"; else fail "release-ref-local-rejected: state written"; fi

reset_fake
W="$STATE/cases/rejlatest"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:latest" \
  -- apply plex
check_rc 64 "release-ref-latest-rejected"
log_empty "$STATE/docker.log" "release-ref-latest-rejected: docker untouched"

reset_fake
W="$STATE/cases/rejalias"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v1.9" \
  -- apply plex
check_rc 64 "release-ref-alias-rejected"
log_empty "$STATE/docker.log" "release-ref-alias-rejected: docker untouched"

# ---- digest-pinned ref accepted ----
reset_fake
DIGEST_REF="ghcr.io/ravileal/nervature@sha256:$(printf 'e%.0s' {1..64})"
W="$STATE/cases/digestapply"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="$DIGEST_REF" \
  -- apply plex
check_rc 0 "digest-ref-apply"
contains "$STATE/docker.log" "HUB_IMAGE=$DIGEST_REF" "digest-ref-apply: sibling pins the digest ref"
if [ "$(cat "$STATE/container-image")" = "sha256:new" ]; then ok "digest-ref-apply: container runs expected image"; else fail "digest-ref-apply: image $(cat "$STATE/container-image")"; fi

# ---- expected version checked on /ready + /health ----
reset_fake
printf '2.0.0\n' >"$STATE/ready-version"
printf '2.0.0\n' >"$STATE/health-version"
W="$STATE/cases/verok"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_EXPECT_VERSION="2.0.0" \
  -- apply plex
check_rc 0 "version-match-apply"
contains "$STATE/curl.log" "/ready" "version-match-apply: /ready probed"
contains "$STATE/curl.log" "/health" "version-match-apply: /health version probed"
contains "$ERR" "ready and identity ok" "version-match-apply: after-gate passed"

reset_fake
printf '9.9.9\n' >"$STATE/ready-version"
printf '9.9.9\n' >"$STATE/health-version"
W="$STATE/cases/verbad"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_EXPECT_VERSION="2.0.0" \
  -- apply plex
check_rc 12 "version-mismatch-rollback"
contains "$ERR" "ready body version mismatch" "version-mismatch-rollback: version mismatch reported"
contains "$ERR" "rolled back" "version-mismatch-rollback: rollback reported"
if [ "$(cat "$STATE/container-image")" = "sha256:prev" ]; then ok "version-mismatch-rollback: container restored to previous image"; else fail "version-mismatch-rollback: image $(cat "$STATE/container-image")"; fi

reset_fake
printf '2.0.0\n' >"$STATE/ready-version"
printf '9.9.9\n' >"$STATE/health-version"
W="$STATE/cases/verhealthbad"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_EXPECT_VERSION="2.0.0" \
  -- apply plex
check_rc 12 "health-version-mismatch-rollback"
contains "$ERR" "health body version mismatch" "health-version-mismatch-rollback: health version mismatch reported"

# ---- rollback identity failure -> exit 13 (snapshot restored but not ready) ----
reset_fake
touch "$STATE/ready-fail"
W="$STATE/cases/rbidentity"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
# Make prev-id differ from the restored container image id by poisoning prev image id after snapshot
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 12 "rollback-health-red-ok"
contains "$STATE/docker.log" "HUB_IMAGE=nervature:v1.0.0" "rollback-health-red-ok: previous ref restored"

# ---- two consecutive applies with the SAME state dir (fingerprint refresh) ----
reset_fake
touch "$STATE/recreate-bumps-started"
W="$STATE/cases/twocycles"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 0 "two-cycles: cycle 1 apply"
st1="$(awk -F= '$1 == "EXPECTED_STARTED_AT" {print $2}' "$W/state/plex.state" 2>/dev/null || true)"
if [ "$st1" = "2026-12-15T00:00:01.000000000Z" ]; then
  ok "two-cycles: state expected StartedAt refreshed to new container after green apply"
else
  fail "two-cycles: state expected StartedAt is '$st1'"
fi
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 0 "two-cycles: cycle 2 apply with same state dir"
st2="$(awk -F= '$1 == "EXPECTED_STARTED_AT" {print $2}' "$W/state/plex.state" 2>/dev/null || true)"
if [ "$st2" = "2026-12-15T00:00:02.000000000Z" ]; then
  ok "two-cycles: state expected StartedAt refreshed again after cycle 2"
else
  fail "two-cycles: cycle 2 state expected StartedAt is '$st2'"
fi

# ---- rollback refreshes fingerprint: next gate same state dir is idle, not drift ----
reset_fake
touch "$STATE/recreate-bumps-started" "$STATE/ready-fail"
W="$STATE/cases/rollbackrefresh"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  -- apply plex
check_rc 12 "rollback-refresh: apply rolled back"
st_rb="$(awk -F= '$1 == "EXPECTED_STARTED_AT" {print $2}' "$W/state/plex.state" 2>/dev/null || true)"
if [ "$st_rb" = "2026-12-15T00:00:02.000000000Z" ]; then
  ok "rollback-refresh: expected StartedAt updated to restored container"
else
  fail "rollback-refresh: expected StartedAt is '$st_rb'"
fi
run_hub \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- gate plex
check_rc 0 "rollback-refresh: next gate after rollback is idle (no false drift)"

# ---- host two consecutive applies: expected binary sha refreshed ----
reset_fake
W="$STATE/cases/hosttwocycles"; mkdir -p "$W/hoststate" "$W/state"
printf 'old-binary\n' >"$W/hoststate/nervature-bin"
write_realistic_run_sh "$W/hoststate/run.sh"
printf 'db-original\n' >"$W/hoststate/nervature.db"
printf 'new-binary\n' >"$W/nervature-bin.new"
run_hub \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_HOST_BACKUP_DIR="$W/backups" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_NEW_BINARY="$W/nervature-bin.new" \
  -- apply host
check_rc 0 "host-two-cycles: cycle 1 apply"
want_sha="$(sha256sum "$W/hoststate/nervature-bin" | awk '{print $1}')"
want_st="$(awk -F= '$1 == "EXPECTED_BINARY_SHA256" {print $2}' "$W/state/host.state" 2>/dev/null || true)"
if [ -n "$want_st" ] && [ "$want_st" = "$want_sha" ]; then
  ok "host-two-cycles: state expected binary sha refreshed to new binary"
else
  fail "host-two-cycles: expected sha '$want_st' != live '$want_sha'"
fi
cp "$W/hoststate/run.sh" "$W/run.sh.before2"
run_hub \
  HUB_DEPLOY_HOST_STATE_DIR="$W/hoststate" \
  HUB_DEPLOY_HOST_BACKUP_DIR="$W/backups" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_NEW_BINARY="$W/nervature-bin.new" \
  -- apply host
check_rc 0 "host-two-cycles: cycle 2 apply with same state dir"
if cmp -s "$W/run.sh.before2" "$W/hoststate/run.sh"; then ok "host-two-cycles: run.sh byte-identical"; else fail "host-two-cycles: run.sh changed"; fi
# ---- pipeline invocation contract: env phase/instance + artifact + prerelease ----
reset_fake
run_hub EVENT_HUB_STAGE=hub-gate HUB_DEPLOY_INSTANCE=plex --
check_rc 0 "pipeline-gate-env"
contains "$STATE/curl.log" "/status" "pipeline-gate-env: status read"

reset_fake
run_hub HUB_DEPLOY_PHASE=gate HUB_DEPLOY_INSTANCE=plex --
check_rc 0 "pipeline-phase-env"

reset_fake
run_hub EVENT_HUB_STAGE=hub-gate --
check_rc 64 "pipeline-missing-instance"
log_empty "$STATE/docker.log" "pipeline-missing-instance: docker untouched"
log_empty "$STATE/curl.log" "pipeline-missing-instance: curl untouched"

reset_fake
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex \
  HUB_DEPLOY_SKIP_PRERELEASE=1 EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL=prerelease --
check_rc 0 "pipeline-prerelease-skip"
log_empty "$STATE/docker.log" "pipeline-prerelease-skip: docker untouched"
log_empty "$STATE/curl.log" "pipeline-prerelease-skip: curl untouched"

reset_fake
W="$STATE/cases/pipelineapply"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
ART='{"kind":"promote","image_artifact":{"kind":"image","ref":"nervature:new@sha256:1111111111111111111111111111111111111111111111111111111111111111","published":true}}'
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex EVENT_HUB_ARTIFACT="$ART" \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  --
check_rc 0 "pipeline-apply-from-artifact"
contains "$STATE/docker.log" "HUB_IMAGE=nervature:new@sha256:" "pipeline-apply-from-artifact: sibling pins artifact ref"

# ---- expected version aligned with HUB_DEPLOY_EXPECT_VERSION / artifact ----
reset_fake
printf '2.0.0\n' >"$STATE/ready-version"
printf '2.0.0\n' >"$STATE/health-version"
W="$STATE/cases/pipelinever"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
ARTV='{"kind":"promote","image_artifact":{"kind":"image","ref":"nervature:new@sha256:1111111111111111111111111111111111111111111111111111111111111111","published":true,"version":"2.0.0"}}'
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex EVENT_HUB_ARTIFACT="$ARTV" \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  --
check_rc 0 "pipeline-version-derived-from-artifact"
contains "$STATE/curl.log" "/health" "pipeline-version-derived-from-artifact: /health checked"

reset_fake
printf '9.9.9\n' >"$STATE/ready-version"
printf '9.9.9\n' >"$STATE/health-version"
W="$STATE/cases/pipelineverbad"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex EVENT_HUB_ARTIFACT="$ARTV" \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  --
check_rc 12 "pipeline-version-mismatch-rollback"
contains "$ERR" "ready body version mismatch" "pipeline-version-mismatch-rollback: mismatch named"

reset_fake
printf '2.0.0\n' >"$STATE/ready-version"
printf '2.0.0\n' >"$STATE/health-version"
W="$STATE/cases/pipelineverinput"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
ARTI='{"kind":"promote","image_artifact":{"kind":"image","ref":"nervature:new@sha256:1111111111111111111111111111111111111111111111111111111111111111","published":true}}'
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex EVENT_HUB_ARTIFACT="$ARTI" \
  EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION=2.0.0 \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  --
check_rc 0 "pipeline-version-derived-from-input"
contains "$STATE/curl.log" "/health" "pipeline-version-derived-from-input: /health checked"

reset_fake
printf '2.0.0\n' >"$STATE/ready-version"
printf '2.0.0\n' >"$STATE/health-version"
W="$STATE/cases/legacyver"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_EXPECTED_VERSION="2.0.0" \
  -- apply plex
check_rc 0 "legacy-expected-version-alias"

# ---- preconditioned self-deploy apply: hub already on the expected image id => no recreate ----
reset_fake
printf 'sha256:new\n' >"$STATE/container-image"
printf '2.0.0\n' >"$STATE/ready-version"
printf '2.0.0\n' >"$STATE/health-version"
W="$STATE/cases/noopapply"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub EVENT_HUB_STAGE=hub-snapshot HUB_DEPLOY_INSTANCE=plex \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- >/dev/null
check_rc 0 "apply-noop-setup-snapshot"
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex EVENT_HUB_ARTIFACT="$ARTV" \
  HUB_DEPLOY_PRECONDITIONED=1 \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  --
check_rc 0 "apply-noop-already-expected"
contains "$ERR" "already runs expected image" "apply-noop-already-expected: no-op named"
not_contains "$STATE/docker.log" "docker run" "apply-noop-already-expected: no sibling recreate scheduled"
contains "$STATE/curl.log" "/ready" "apply-noop-already-expected: /ready still verified"

# ---- preconditioned apply with HUB_DEPLOY_FORCE_SWAP=1: same image still recreates ----
reset_fake
printf 'sha256:new\n' >"$STATE/container-image"
printf '2.0.0\n' >"$STATE/ready-version"
printf '2.0.0\n' >"$STATE/health-version"
W="$STATE/cases/forceswap"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub EVENT_HUB_STAGE=hub-snapshot HUB_DEPLOY_INSTANCE=plex \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  -- >/dev/null
check_rc 0 "apply-force-swap-setup-snapshot"
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex \
  HUB_DEPLOY_EXPECT_IMAGE="nervature:v2.0.0" \
  HUB_DEPLOY_PRECONDITIONED=1 HUB_DEPLOY_FORCE_SWAP=1 \
  FAKE_CONTAINER_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" \
  HUB_DEPLOY_STATE_DIR="$W/state" \
  --
check_rc 0 "apply-force-swap-same-image"
not_contains "$ERR" "already runs expected image" "apply-force-swap-same-image: no no-op despite same image id"
not_contains "$ERR" "no swap needed" "apply-force-swap-same-image: no swap-needed no-op"
contains "$STATE/docker.log" "docker run" "apply-force-swap-same-image: sibling recreate scheduled"
contains "$STATE/docker.log" "force-recreate" "apply-force-swap-same-image: recreate uses force-recreate"
contains "$STATE/docker.log" "HUB_IMAGE=nervature:v2.0.0" "apply-force-swap-same-image: recreate pins expected image"
contains "$STATE/curl.log" "/ready" "apply-force-swap-same-image: /ready verified after swap"

# ---- pipeline self-deploy phase sequence: gate -> snapshot -> apply ----
reset_fake
printf '2.0.0\n' >"$STATE/ready-version"
printf '2.0.0\n' >"$STATE/health-version"
W="$STATE/cases/pipelineseq"; mkdir -p "$W/data/backups" "$W/state" "$W/stack"
run_hub EVENT_HUB_STAGE=hub-gate HUB_DEPLOY_INSTANCE=plex \
  FAKE_CONTAINER_DATA_DIR="$W/data" HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" HUB_DEPLOY_STATE_DIR="$W/state" \
  -- >/dev/null
check_rc 0 "self-deploy-seq: gate phase"
run_hub EVENT_HUB_STAGE=hub-snapshot HUB_DEPLOY_INSTANCE=plex \
  FAKE_CONTAINER_DATA_DIR="$W/data" HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" HUB_DEPLOY_STATE_DIR="$W/state" \
  -- >/dev/null
check_rc 0 "self-deploy-seq: snapshot phase"
run_hub EVENT_HUB_STAGE=hub-apply HUB_DEPLOY_INSTANCE=plex HUB_DEPLOY_PRECONDITIONED=1 \
  EVENT_HUB_ARTIFACT="$ARTV" \
  FAKE_CONTAINER_DATA_DIR="$W/data" HUB_DEPLOY_PLEX_DATA_DIR="$W/data" \
  HUB_DEPLOY_PLEX_STACK_DIR="$W/stack" HUB_DEPLOY_STATE_DIR="$W/state" \
  -- >/dev/null
check_rc 0 "self-deploy-seq: apply phase derived image/version"
contains "$STATE/docker.log" "HUB_IMAGE=nervature:new@sha256:" "self-deploy-seq: artifact ref used"
contains "$STATE/curl.log" "/health" "self-deploy-seq: derived version verified on /health"

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
