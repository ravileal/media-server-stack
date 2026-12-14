#!/bin/bash
# ============================================================
# hub-deploy.sh — smooth deploy of one Nervature hub instance
#
# Swaps the hub binary/image of ONE instance (host systemd `nervature`,
# container `plex`, container `anime2`) behind four layers: an idle+drift
# gate, a DB snapshot with a sha256 sidecar, the swap itself, and a
# readiness+identity gate afterwards that rolls back to the previous
# reference + snapshot when it goes red. The fleet mode publishes the
# desired version through the mesh and applies members before the leader.
#
# One path per flow (deliberately single, declared here):
#   - containers: swap ALWAYS goes through the detached sibling recreate
#     (docker:27-cli sleeps, then `docker compose up -d --no-deps
#     --force-recreate hub`), the same pattern as pipeline-restart-hub.sh,
#     whether this script runs on the stack host or inside a pipeline
#     executor. The direct `compose up` path is never used from here,
#     because recreating the hub can kill the very caller pipeline.
#     The health-gate / image-rollback shape of deploy.sh is the
#     reference for the after-gate + rollback, but deploy.sh is not
#     invoked (it deploys arbitrary services, this targets only `hub`).
#   - host: atomic binary swap (`cp` to a temp file in the same directory +
#     `mv`) + `systemctl --user restart`. The live run.sh is NEVER
#     rewritten and its argv is NEVER regenerated: the swap only checks
#     that run.sh did not change (sha256 before/after).
#   - fleet publish: a single PUT /mesh/release on the leader hub; the
#     mesh fans the release out to trusted peers by itself.
#
# Snapshot (one-shot, before any swap):
#   - host:      sqlite3 <db> ".backup <dest>" + <dest>.sha256 sidecar, and
#                a retained copy of the previous binary next to the state.
#   - container: VACUUM INTO via `docker exec <hub> sqlite3 <db>
#                "VACUUM INTO '<dest>'"` into the hub backup dir inside the
#                container (visible on the host through the /data bind),
#                + the same .sha256 sidecar written host-side.
# The previous reference (container image ref / host binary path), the
# previous image id / binary sha256, the drift fingerprint, the snapshot
# path + sha256 and (host) the run.sh sha256 are kept in a per-instance
# state file ($HUB_DEPLOY_STATE_DIR/<instance>.state).
#
# Drift fingerprint: container StartedAt + RestartCount (docker inspect);
# host = sha256 of the live binary. An expected fingerprint can come from
# the state file written by `snapshot`, or from the env overrides below.
# A mismatch aborts BEFORE anything is touched (exit 11).
#
# Env (never hardcoded; token only via env/file, never in argv/URL/log):
#   PIPELINE_DOCKER   (default docker) docker CLI/stand-in
#   PIPELINE_CURL     (default curl) curl CLI/stand-in
#   HUB_DEPLOY_SYSTEMCTL (default systemctl)
#   HUB_DEPLOY_SQLITE3   (default sqlite3)
#   HUB_DEPLOY_STATE_DIR (default <host-state>/hub-deploy for host,
#                         <stack-dir>/.hub-deploy for containers)
#   HUB_DEPLOY_URL    generic hub base URL override
#   HUB_DEPLOY_HOST_URL / _PLEX_URL / _ANIME2_URL per-instance base URLs
#                     (defaults: host http://127.0.0.1:8097,
#                      plex http://hub:8095, anime2 http://anime2-hub:8095)
#   HUB_DEPLOY_HOST_STATE_DIR (default ~/.local/state/nervature)
#   HUB_DEPLOY_HOST_BINARY    (default <host-state>/nervature-bin)
#   HUB_DEPLOY_HOST_RUN_SH    (default <host-state>/run.sh)
#   HUB_DEPLOY_HOST_DB        (default <host-state>/nervature.db)
#   HUB_DEPLOY_HOST_UNIT      (default nervature.service)
#   HUB_DEPLOY_HOST_BACKUP_DIR(default <host-state>/hub-deploy-backups)
#   HUB_DEPLOY_NEW_BINARY     (required for host apply) new hub binary
#   HUB_DEPLOY_EXPECT_IMAGE / EXPECT_IMAGE container image ref expected
#                         after the swap (identity gate + sibling HUB_IMAGE)
#   HUB_DEPLOY_<PLEX|ANIME2>_CONTAINER/_PROJECT/_STACK_DIR/_DATA_DIR
#                         container defaults: plex hub/plex//opt/stacks/plex,
#                         anime2 anime2-hub/anime2//opt/stacks/anime2;
#                         DATA_DIR defaults to <stack>/hub-data (bind of /data)
#   HUB_DEPLOY_CONTAINER_DB        (default /data/nervature.db)
#   HUB_DEPLOY_CONTAINER_BACKUP_DIR(default /data/backups)
#   HUB_DEPLOY_CONTAINER_DATA_ROOT (default /data)
#   HUB_DEPLOY_CONTAINER_SERVICE   (default hub)
#   HUB_DEPLOY_<PLEX|ANIME2>_COMPOSE_FILES :-separated compose chain
#                         (anime2 defaults to the pipeline-restart-hub chain)
#   HUB_DEPLOY_EXPECTED_STARTED_AT / _EXPECTED_RESTARTS /
#   HUB_DEPLOY_EXPECTED_BINARY_SHA256  expected drift fingerprint (gate)
#   HUB_DEPLOY_HTTP_TIMEOUT (default 5)
#   HUB_DEPLOY_LEADER_URL  (default http://127.0.0.1:8097) fleet leader hub
#   HUB_DEPLOY_MESH_TOKEN / HUB_DEPLOY_MESH_TOKEN_FILE
#                         mesh token for PUT /mesh/release (header
#                         x-mesh-token, passed via a 0600 curl -K temp file)
# Needs: jq, sha256sum, awk. stdout is reserved; logs go to stderr.
#
# Exit codes (stable):
#   0   phase(s) ok
#   1   generic failure (status unreachable/unparseable, fingerprint or
#       snapshot failed, swap scheduling failed before anything changed)
#   10  deferred: pipeline or activity run `running` on the target hub;
#       nothing was touched
#   11  drift: fingerprint diverges from the expected snapshot, or (fleet)
#       a node already drifts from the current desired version; nothing
#       was touched (fleet: no publish, no apply)
#   64  invalid invocation (unknown phase/instance, missing argument or
#       required env); nothing was touched
#
# Usage:
#   hub-deploy.sh gate     <host|plex|anime2>
#   hub-deploy.sh snapshot <host|plex|anime2>
#   hub-deploy.sh apply    <host|plex|anime2>
#   hub-deploy.sh rollback <host|plex|anime2>
#   hub-deploy.sh fleet    <desired-version>
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { printf 'hub-deploy: %s\n' "$*" >&2; }

DOCKER="${PIPELINE_DOCKER:-docker}"
CURL="${PIPELINE_CURL:-curl}"
SYSTEMCTL="${HUB_DEPLOY_SYSTEMCTL:-systemctl}"
SQLITE3="${HUB_DEPLOY_SQLITE3:-sqlite3}"
HTTP_TIMEOUT="${HUB_DEPLOY_HTTP_TIMEOUT:-5}"

# Per-instance configuration, resolved by instance_config().
INST=""
KIND=""
BASE_URL=""
CONTAINER=""
PROJECT=""
STACK_DIR=""
DATA_DIR=""
FILES_CHAIN=""
HOST_STATE=""
HOST_BINARY=""
HOST_RUN_SH=""
HOST_DB=""
HOST_UNIT=""
HOST_BACKUP_DIR=""
STATE_DIR=""
STATE_FILE=""
CONTAINER_DB="/data/nervature.db"
CONTAINER_BACKUP_DIR="/data/backups"
CONTAINER_DATA_ROOT="/data"
CONTAINER_SERVICE="hub"
# Fleet per-node base URL override (node public_url), empty = default.
FLEET_BASE_URL=""

# State-file values (loaded by load_state, written by write_state).
ST_PREV_REF=""
ST_PREV_IMAGE_ID=""
ST_PREV_BINARY_SHA=""
ST_SNAPSHOT_DB=""
ST_SNAPSHOT_SHA=""
ST_RUN_SH_SHA=""
ST_DESIRED_BINARY_SHA=""
EXP_STARTED=""
EXP_RESTARTS=""
EXP_BINARY_SHA=""

# Current drift fingerprint (set by current_fingerprint).
FP_STARTED=""
FP_RESTARTS=""
FP_BINARY_SHA=""

instance_config() { # instance_config <host|plex|anime2>; rc 64 on unknown
  INST="$1"
  KIND=""
  BASE_URL=""
  CONTAINER=""
  PROJECT=""
  STACK_DIR=""
  DATA_DIR=""
  FILES_CHAIN=""
  HOST_STATE=""
  HOST_BINARY=""
  HOST_RUN_SH=""
  HOST_DB=""
  HOST_UNIT=""
  HOST_BACKUP_DIR=""
  CONTAINER_DB="${HUB_DEPLOY_CONTAINER_DB:-/data/nervature.db}"
  CONTAINER_BACKUP_DIR="${HUB_DEPLOY_CONTAINER_BACKUP_DIR:-/data/backups}"
  CONTAINER_DATA_ROOT="${HUB_DEPLOY_CONTAINER_DATA_ROOT:-/data}"
  CONTAINER_SERVICE="${HUB_DEPLOY_CONTAINER_SERVICE:-hub}"
  case "$INST" in
    host)
      KIND="host"
      HOST_STATE="${HUB_DEPLOY_HOST_STATE_DIR:-$HOME/.local/state/nervature}"
      HOST_BINARY="${HUB_DEPLOY_HOST_BINARY:-$HOST_STATE/nervature-bin}"
      HOST_RUN_SH="${HUB_DEPLOY_HOST_RUN_SH:-$HOST_STATE/run.sh}"
      HOST_DB="${HUB_DEPLOY_HOST_DB:-$HOST_STATE/nervature.db}"
      HOST_UNIT="${HUB_DEPLOY_HOST_UNIT:-nervature.service}"
      HOST_BACKUP_DIR="${HUB_DEPLOY_HOST_BACKUP_DIR:-$HOST_STATE/hub-deploy-backups}"
      BASE_URL="${HUB_DEPLOY_HOST_URL:-${HUB_DEPLOY_URL:-http://127.0.0.1:8097}}"
      STATE_DIR="${HUB_DEPLOY_STATE_DIR:-$HOST_STATE/hub-deploy}"
      ;;
    plex)
      KIND="container"
      CONTAINER="${HUB_DEPLOY_PLEX_CONTAINER:-hub}"
      PROJECT="${HUB_DEPLOY_PLEX_PROJECT:-plex}"
      STACK_DIR="${HUB_DEPLOY_PLEX_STACK_DIR:-/opt/stacks/plex}"
      DATA_DIR="${HUB_DEPLOY_PLEX_DATA_DIR:-$STACK_DIR/hub-data}"
      FILES_CHAIN="${HUB_DEPLOY_PLEX_COMPOSE_FILES:-docker-compose.yml:docker-compose.hub.yml}"
      BASE_URL="${HUB_DEPLOY_PLEX_URL:-${HUB_DEPLOY_URL:-http://hub:8095}}"
      STATE_DIR="${HUB_DEPLOY_STATE_DIR:-$STACK_DIR/.hub-deploy}"
      ;;
    anime2)
      KIND="container"
      CONTAINER="${HUB_DEPLOY_ANIME2_CONTAINER:-anime2-hub}"
      PROJECT="${HUB_DEPLOY_ANIME2_PROJECT:-anime2}"
      STACK_DIR="${HUB_DEPLOY_ANIME2_STACK_DIR:-/opt/stacks/anime2}"
      DATA_DIR="${HUB_DEPLOY_ANIME2_DATA_DIR:-$STACK_DIR/hub-data}"
      FILES_CHAIN="${HUB_DEPLOY_ANIME2_COMPOSE_FILES:-docker-compose.yml:docker-compose.headless.yml:docker-compose.hub.yml:docker-compose.anime.yml:docker-compose.ffmpeg.yml:docker-compose.translator.yml:docker-compose.player.yml:docker-compose.nginx-conf.yml}"
      BASE_URL="${HUB_DEPLOY_ANIME2_URL:-${HUB_DEPLOY_URL:-http://anime2-hub:8095}}"
      STATE_DIR="${HUB_DEPLOY_STATE_DIR:-$STACK_DIR/.hub-deploy}"
      ;;
    *)
      log "unknown instance: $INST (expected host|plex|anime2)"
      return 64
      ;;
  esac
  if [ -n "${HUB_DEPLOY_CONTAINER:-}" ] && [ "$KIND" = "container" ]; then
    CONTAINER="$HUB_DEPLOY_CONTAINER"
  fi
  if [ -n "${HUB_DEPLOY_STACK_DIR:-}" ] && [ "$KIND" = "container" ]; then
    STACK_DIR="$HUB_DEPLOY_STACK_DIR"
  fi
  if [ -n "${HUB_DEPLOY_DATA_DIR:-}" ] && [ "$KIND" = "container" ]; then
    DATA_DIR="$HUB_DEPLOY_DATA_DIR"
  fi
  if [ -n "$FLEET_BASE_URL" ]; then
    BASE_URL="$FLEET_BASE_URL"
  fi
  STATE_FILE="$STATE_DIR/$INST.state"
  return 0
}

sha256_of() { # sha256_of <file> — hex digest on stdout
  sha256sum -- "$1" | awk '{print $1}'
}

write_sidecar() { # write_sidecar <file> — writes <file>.sha256 (sha256sum format)
  local f="$1" d b hex
  d="$(dirname -- "$f")"
  b="$(basename -- "$f")"
  hex="$(sha256_of "$f")" || return 1
  (cd "$d" && sha256sum -- "$b" >"$b.sha256") || return 1
  printf '%s' "$hex"
}

verify_snapshot() { # verify_snapshot <file> [expected-hex] — file vs sidecar vs expected
  local f="$1" expected="${2:-}" recorded actual
  [ -n "$f" ] && [ -f "$f" ] || return 1
  [ -f "$f.sha256" ] || return 1
  recorded="$(awk '{print $1}' "$f.sha256")"
  [ -n "$recorded" ] || return 1
  actual="$(sha256_of "$f")" || return 1
  [ "$recorded" = "$actual" ] || return 1
  if [ -n "$expected" ]; then
    [ "$expected" = "$actual" ] || return 1
  fi
  return 0
}

load_state() { # load_state — per-instance globals from STATE_FILE (missing = empty)
  ST_PREV_REF=""
  ST_PREV_IMAGE_ID=""
  ST_PREV_BINARY_SHA=""
  ST_SNAPSHOT_DB=""
  ST_SNAPSHOT_SHA=""
  ST_RUN_SH_SHA=""
  ST_DESIRED_BINARY_SHA=""
  EXP_STARTED=""
  EXP_RESTARTS=""
  EXP_BINARY_SHA=""
  [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE" ] || return 0
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      PREV_REF) ST_PREV_REF="$v" ;;
      PREV_IMAGE_ID) ST_PREV_IMAGE_ID="$v" ;;
      PREV_BINARY_SHA) ST_PREV_BINARY_SHA="$v" ;;
      SNAPSHOT_DB) ST_SNAPSHOT_DB="$v" ;;
      SNAPSHOT_SHA) ST_SNAPSHOT_SHA="$v" ;;
      RUN_SH_SHA) ST_RUN_SH_SHA="$v" ;;
      DESIRED_BINARY_SHA) ST_DESIRED_BINARY_SHA="$v" ;;
      EXPECTED_STARTED_AT) EXP_STARTED="$v" ;;
      EXPECTED_RESTARTS) EXP_RESTARTS="$v" ;;
      EXPECTED_BINARY_SHA256) EXP_BINARY_SHA="$v" ;;
    esac
  done <"$STATE_FILE"
  return 0
}

write_state() { # write_state — full rewrite of STATE_FILE from the globals
  mkdir -p "$STATE_DIR" || return 1
  local tmp="$STATE_FILE.tmp.$$"
  {
    printf 'INSTANCE=%s\n' "$INST"
    printf 'PREV_REF=%s\n' "$ST_PREV_REF"
    printf 'PREV_IMAGE_ID=%s\n' "$ST_PREV_IMAGE_ID"
    printf 'PREV_BINARY_SHA=%s\n' "$ST_PREV_BINARY_SHA"
    printf 'SNAPSHOT_DB=%s\n' "$ST_SNAPSHOT_DB"
    printf 'SNAPSHOT_SHA=%s\n' "$ST_SNAPSHOT_SHA"
    printf 'RUN_SH_SHA=%s\n' "$ST_RUN_SH_SHA"
    printf 'DESIRED_BINARY_SHA=%s\n' "$ST_DESIRED_BINARY_SHA"
    printf 'EXPECTED_STARTED_AT=%s\n' "$EXP_STARTED"
    printf 'EXPECTED_RESTARTS=%s\n' "$EXP_RESTARTS"
    printf 'EXPECTED_BINARY_SHA256=%s\n' "$EXP_BINARY_SHA"
  } >"$tmp" || return 1
  mv "$tmp" "$STATE_FILE" || return 1
  return 0
}

current_fingerprint() { # sets FP_*; rc 1 when the instance cannot be read
  FP_STARTED=""
  FP_RESTARTS=""
  FP_BINARY_SHA=""
  if [ "$KIND" = "host" ]; then
    [ -f "$HOST_BINARY" ] || return 1
    FP_BINARY_SHA="$(sha256_of "$HOST_BINARY")" || return 1
    [ -n "$FP_BINARY_SHA" ] || return 1
  else
    FP_STARTED="$("$DOCKER" inspect --format '{{.State.StartedAt}}' "$CONTAINER" 2>/dev/null)" || return 1
    FP_RESTARTS="$("$DOCKER" inspect --format '{{.RestartCount}}' "$CONTAINER" 2>/dev/null)" || return 1
    [ -n "$FP_STARTED" ] || return 1
  fi
  return 0
}

drift_check() { # drift_check — FP_* vs expected (state file, env wins); 0 ok, 11 drift, 1 unreadable-in-caller
  local exp_started exp_restarts exp_binary
  exp_started="${HUB_DEPLOY_EXPECTED_STARTED_AT:-$EXP_STARTED}"
  exp_restarts="${HUB_DEPLOY_EXPECTED_RESTARTS:-$EXP_RESTARTS}"
  exp_binary="${HUB_DEPLOY_EXPECTED_BINARY_SHA256:-$EXP_BINARY_SHA}"
  if [ "$KIND" = "host" ]; then
    if [ -n "$exp_binary" ] && [ "$exp_binary" != "$FP_BINARY_SHA" ]; then
      log "gate: drift on $INST binary sha256 expected=$exp_binary current=$FP_BINARY_SHA"
      return 11
    fi
  else
    if [ -n "$exp_started" ] && [ "$exp_started" != "$FP_STARTED" ]; then
      log "gate: drift on $INST StartedAt expected=$exp_started current=$FP_STARTED"
      return 11
    fi
    if [ -n "$exp_restarts" ] && [ "$exp_restarts" != "$FP_RESTARTS" ]; then
      log "gate: drift on $INST restarts expected=$exp_restarts current=$FP_RESTARTS"
      return 11
    fi
  fi
  return 0
}

# Running-work counts from GET /status. Tolerant on purpose: pipelines may
# be an array of runs or a counts object; activities is the dashboard
# array (last_run.status) or a counts object; deliveries only logged.
STATUS_COUNTS_JQ='
  def src_pipe: (.pipelines // .stats.pipelines // {});
  def src_act: (.activities // .stats.activities // {});
  def src_act_runs: (.activity_runs // {});
  def count_running($x):
    if ($x | type) == "array" then
      ([$x[]? | select(
        ((.status // .state // "") == "running")
        or ((.last_run.status // "") == "running")
        or ((.run.status // "") == "running")
        or (.running == true)
      )] | length)
    elif ($x | type) == "object" then
      (($x.running // $x.runs_running // $x.running_runs // 0) | tonumber)
    else 0 end;
  def delivering_count:
    if (.deliveries | type) == "object" then (.deliveries.delivering // 0)
    elif (.stats.deliveries | type) == "object" then (.stats.deliveries.delivering // 0)
    else 0 end;
  "\([count_running(src_pipe), count_running(src_act) + count_running(src_act_runs), delivering_count] | @tsv)"
'

gate_instance() { # gate_instance <instance> — 0 idle, 10 deferred, 11 drift, 1 unreadable, 64 bad instance
  local inst="$1"
  instance_config "$inst" || return 64
  load_state
  log "phase gate: instance=$INST base=$BASE_URL"
  local body counts pipe_run act_run delivering rc
  body="$("$CURL" -fsS --max-time "$HTTP_TIMEOUT" "$BASE_URL/status" 2>/dev/null)" || {
    log "gate: cannot read $BASE_URL/status"
    return 1
  }
  counts="$(printf '%s' "$body" | jq -r "$STATUS_COUNTS_JQ" 2>/dev/null)" || {
    log "gate: cannot parse $BASE_URL/status"
    return 1
  }
  IFS="$(printf '\t')" read -r pipe_run act_run delivering <<<"$counts"
  case "${pipe_run:-}" in ''|*[!0-9-]*) pipe_run=0 ;; esac
  case "${act_run:-}" in ''|*[!0-9-]*) act_run=0 ;; esac
  log "gate: pipelines_running=$pipe_run activities_running=$act_run deliveries_delivering=${delivering:-0}"
  if [ "${pipe_run:-0}" -gt 0 ] || [ "${act_run:-0}" -gt 0 ]; then
    log "gate: deferred, running work on $INST; nothing touched"
    return 10
  fi
  current_fingerprint || {
    log "gate: cannot fingerprint $INST"
    return 1
  }
  drift_check
  rc=$?
  if [ "$rc" -eq 11 ]; then
    log "gate: drift abort on $INST; nothing touched"
    return 11
  fi
  if [ "$rc" -ne 0 ]; then
    return 1
  fi
  log "gate: idle, no drift on $INST"
  return 0
}

snapshot_instance() { # snapshot_instance <instance> — DB backup + sidecar + state file
  local inst="$1"
  instance_config "$inst" || return 64
  load_state
  log "phase snapshot: instance=$INST"
  mkdir -p "$STATE_DIR" || return 1
  local ts fname dest
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  fname="hub-deploy-$INST-$ts.db"
  ST_SNAPSHOT_SHA=""
  ST_RUN_SH_SHA=""
  if [ "$KIND" = "host" ]; then
    mkdir -p "$HOST_BACKUP_DIR" || return 1
    dest="$HOST_BACKUP_DIR/$fname"
    "$SQLITE3" "$HOST_DB" ".backup $dest" || {
      log "snapshot: sqlite3 .backup failed for $HOST_DB"
      return 1
    }
    [ -f "$dest" ] || {
      log "snapshot: backup file not created: $dest"
      return 1
    }
    ST_SNAPSHOT_DB="$dest"
    ST_SNAPSHOT_SHA="$(write_sidecar "$dest")" || return 1
    # Retain the previous binary bytes: the atomic swap replaces the live
    # path, so rollback needs the old content, not only its path.
    cp -p "$HOST_BINARY" "$STATE_DIR/$INST.prev-bin" || {
      log "snapshot: cannot retain previous binary $HOST_BINARY"
      return 1
    }
    ST_PREV_REF="$HOST_BINARY"
    ST_PREV_IMAGE_ID=""
    ST_PREV_BINARY_SHA="$(sha256_of "$HOST_BINARY")" || return 1
    if [ -f "$HOST_RUN_SH" ]; then
      ST_RUN_SH_SHA="$(sha256_of "$HOST_RUN_SH")" || return 1
    fi
  else
    ST_PREV_REF="$("$DOCKER" inspect --format '{{.Config.Image}}' "$CONTAINER" 2>/dev/null)" || {
      log "snapshot: cannot inspect $CONTAINER"
      return 1
    }
    ST_PREV_IMAGE_ID="$("$DOCKER" inspect --format '{{.Image}}' "$CONTAINER" 2>/dev/null)" || return 1
    ST_PREV_BINARY_SHA=""
    local sub dest_container dest_host
    sub="${CONTAINER_BACKUP_DIR#$CONTAINER_DATA_ROOT}"
    dest_container="$CONTAINER_BACKUP_DIR/$fname"
    dest_host="$DATA_DIR$sub/$fname"
    mkdir -p "$(dirname -- "$dest_host")" || return 1
    "$DOCKER" exec "$CONTAINER" sqlite3 "$CONTAINER_DB" "VACUUM INTO '$dest_container'" || {
      log "snapshot: VACUUM INTO via docker exec failed on $CONTAINER"
      return 1
    }
    [ -f "$dest_host" ] || {
      log "snapshot: backup not visible at $dest_host (DATA_DIR must be the host bind of $CONTAINER_DATA_ROOT)"
      return 1
    }
    ST_SNAPSHOT_DB="$dest_host"
    ST_SNAPSHOT_SHA="$(write_sidecar "$dest_host")" || return 1
  fi
  current_fingerprint || {
    log "snapshot: cannot fingerprint $INST after backup"
    return 1
  }
  EXP_STARTED="$FP_STARTED"
  EXP_RESTARTS="$FP_RESTARTS"
  EXP_BINARY_SHA="$FP_BINARY_SHA"
  ST_DESIRED_BINARY_SHA=""
  write_state || return 1
  log "snapshot: $ST_SNAPSHOT_DB sha256=$ST_SNAPSHOT_SHA previous_ref=${ST_PREV_REF:-none}"
  log "snapshot: state=$STATE_FILE"
  return 0
}

usage() {
  {
    printf '%s\n' "usage: hub-deploy.sh <gate|snapshot|apply|rollback|fleet> ..."
    printf '%s\n' "  gate     <host|plex|anime2>"
    printf '%s\n' "  snapshot <host|plex|anime2>"
    printf '%s\n' "  apply    <host|plex|anime2>"
    printf '%s\n' "  rollback <host|plex|anime2>"
    printf '%s\n' "  fleet    <desired-version>"
  } >&2
}

main() {
  local phase="${1:-}" arg="${2:-}"
  case "$phase" in
    gate)
      [ -n "$arg" ] || { usage; return 64; }
      gate_instance "$arg"
      ;;
    snapshot)
      [ -n "$arg" ] || { usage; return 64; }
      snapshot_instance "$arg"
      ;;
    apply|rollback|fleet)
      log "phase $phase is not implemented in this build yet"
      return 64
      ;;
    *)
      usage
      return 64
      ;;
  esac
}

main "$@"
