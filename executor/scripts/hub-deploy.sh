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
# Fleet abort semantics: BEFORE publishing, every node is prechecked
# read-only with the full gate (idle /status counts + drift fingerprint
# against its state). Any precheck red aborts the whole fleet with that
# gate code (10/11/1) — nothing published, nothing applied. Once the
# publish/apply loop starts there is NO fleet compensation: if a later
# node's apply goes red, the nodes already swapped STAY swapped, the
# remaining nodes (the leader included, when not yet reached) are left
# untouched, and the fleet returns that node's exit code.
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
# state file ($HUB_DEPLOY_STATE_DIR/<instance>.state). A green apply (and a
# successful rollback) refreshes the expected fingerprint to the running
# instance, so the next deploy cycle with the same state dir does not report
# false drift for the StartedAt/restarts/binary it just created.
#
# Drift fingerprint: container StartedAt + RestartCount (docker inspect);
# host = sha256 of the live binary. An expected fingerprint can come from
# the state file written by `snapshot`, or from the env overrides below.
# A mismatch aborts BEFORE anything is touched (exit 11).
#
# /status contract (gate): the hub must publish exact running counts —
# "pipelines": {"running": N, ...} (a legacy array of pipeline runs is
# still accepted for pipelines) and activity runs ONLY as the exact
# counts object "activity_runs": {"running": N, ...}. The paginated
# dashboard list "activities" is REFUSED as a counting source: its page
# (LIMIT 50, oldest slots first) can hide a running run, so counting
# only the listed objects could prove a false idle — anything but the
# activity_runs counts object (missing key included) is an ERROR
# (exit 1, fail closed), never idle. Same for pipelines: key missing,
# unrecognized format, or non-numeric/negative/fractional count → 1.
#
# After-gate boot-log check (plan Task 6): CUT in this front, declared
# here instead of implemented. The boot logs live on different surfaces
# per instance (docker logs for containers, systemd journal + the
# append-only hub.log file for the host) with no bounded single read,
# and a grep over free-form log text would be a fragile contract. The
# gate-before (zero running) + /ready + identity layers already cover
# the named failure modes; unexpected-recovery detection belongs to a
# hub-side structured boot report (follow-up in the nervature repo).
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
#                         after the swap (identity gate + sibling HUB_IMAGE);
#                         REQUIRED for container apply: missing/invalid is a
#                         usage error (exit 64) BEFORE any swap, and an image
#                         id that stays unresolved/divergent after the swap
#                         is a RED after-gate (rollback 12/13) — the identity
#                         check is never bypassed by a bare /ready 200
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
#   HUB_DEPLOY_SIBLING_DELAY (default 3) stagger inside the detached sibling
#   HUB_DEPLOY_READY_TRIES (default 90) / _READY_DELAY (default 2) /
#   HUB_DEPLOY_INITIAL_DELAY (default 5) after-gate /ready polling
#   HUB_DEPLOY_EXPECT_VERSION (optional) require GET /ready and GET /health
#                         JSON bodies to report this version during the
#                         after-gate (mode new only; rollback ignores it).
#                         Derived from EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION /
#                         PIPELINE_RELEASE_VERSION or the carried artifact's
#                         image_artifact.version/version when unset; legacy
#                         HUB_DEPLOY_EXPECTED_VERSION is accepted as alias.
#   HUB_DEPLOY_PRECONDITIONED (default 0) apply skips its own gate+snapshot
#                         when the caller already ran `gate` and `snapshot`
#                         (self-deploy pipeline: gate -> snapshot -> apply);
#                         the drift recheck before the swap still runs
#   HUB_DEPLOY_FORCE_SWAP (default 0) with HUB_DEPLOY_PRECONDITIONED=1, skip
#                         the same-image no-op and run the normal container
#                         swap even when the running image id already equals
#                         the expected one (media-stack sync rewrote
#                         events.json/scripts and needs the hub recreated to
#                         reload them)
#   HUB_DEPLOY_LEADER_URL  (default http://127.0.0.1:8097) fleet leader hub
#   HUB_DEPLOY_MESH_TOKEN / HUB_DEPLOY_MESH_TOKEN_FILE
#                         mesh token for PUT /mesh/release (header
#                         x-mesh-token, passed via a 0600 curl -K temp file)
# Needs: jq, sha256sum, awk. stdout is reserved; logs go to stderr.
#
# Exit codes (stable):
#   0   phase(s) ok
#   1   generic failure (status unreachable/unparseable — including a
#       missing pipelines/activity_runs count or a non-numeric count, see
#       the /status contract above; fingerprint or snapshot failed, swap
#       scheduling failed before anything changed)
#   10  deferred: pipeline or activity run `running` on the target hub;
#       nothing was touched
#   11  drift: fingerprint diverges from the expected snapshot, or (fleet)
#       a node already drifts from the current desired version; nothing
#       was touched (fleet: no publish, no apply)
#   12  after-gate went red and the rollback restored the previous
#       reference + snapshot (standalone `rollback`: previous version
#       restored and ready)
#   13  rollback failed; manual recovery needed, report on stderr
#   64  invalid invocation (unknown phase/instance, missing argument or
#       required env); nothing was touched
#
# Usage:
#   hub-deploy.sh gate     <host|plex|anime2>
#   hub-deploy.sh snapshot <host|plex|anime2>
#   hub-deploy.sh apply    <host|plex|anime2>
#   hub-deploy.sh rollback <host|plex|anime2>
#   hub-deploy.sh fleet    <desired-version>
#
# Pipeline invocation (no argv; the executor runner passes only the command
# name): phase may come from HUB_DEPLOY_PHASE or be derived from
# EVENT_HUB_STAGE (hub-gate -> gate, hub-snapshot -> snapshot, hub-apply ->
# apply, hub-rollback -> rollback, hub-fleet -> fleet), and instance from
# HUB_DEPLOY_INSTANCE (fleet: HUB_DEPLOY_DESIRED_VERSION or
# HUB_DEPLOY_EXPECTED_VERSION). With HUB_DEPLOY_SKIP_PRERELEASE=1 and release
# channel EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL/PIPELINE_RELEASE_CHANNEL =
# prerelease, the phase exits 0 without touching anything (prerelease never
# deploys the hub). Missing phase/instance still exits 64 as before.
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { printf 'hub-deploy: %s\n' "$*" >&2; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/lib/ref-guard.sh" ]; then
  echo "hub-deploy: missing helper $SCRIPT_DIR/lib/ref-guard.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/ref-guard.sh"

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

refresh_expected_fingerprint() { # persist the CURRENT fingerprint as expected after a green swap/rollback
  current_fingerprint || return 1
  EXP_STARTED="$FP_STARTED"
  EXP_RESTARTS="$FP_RESTARTS"
  EXP_BINARY_SHA="$FP_BINARY_SHA"
  write_state || return 1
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

# Running-work counts from GET /status — FAIL CLOSED (see the /status
# contract in the header): a missing pipelines/activity_runs key, an
# unrecognized format, or a non-numeric/negative/fractional count makes
# jq error out and the gate returns 1. Never coerced to idle/0. Pipelines
# accept a counts object {"running": N} or the legacy array of runs;
# activities accept ONLY the exact activity_runs counts object — the
# paginated "activities" list is refused here (count_exact errors on
# arrays). deliveries is logged only.
STATUS_COUNTS_JQ='
  def count_running($label; $present; $x):
    if ($present | not) then error("missing \($label)")
    elif ($x | type) == "array" then
      if ([$x[] | select(type != "object")] | length) > 0 then error("malformed \($label)")
      else ([$x[] | select(
        ((.status // .state // "") == "running")
        or ((.last_run.status // "") == "running")
        or ((.run.status // "") == "running")
        or (.running == true)
      )] | length) end
    elif ($x | type) == "object" then
      if ($x | has("running") | not) then error("\($label) counts object has no running key")
      elif ($x.running | type) != "number" then error("\($label).running is not a number")
      elif ($x.running < 0) or (($x.running | floor) != $x.running) then error("\($label).running is not a non-negative integer")
      else $x.running end
    else error("unrecognized \($label) format") end;
  def count_exact($label; $present; $x):
    if ($present | not) then error("missing \($label)")
    elif ($x | type) == "array" then error("\($label) given as a paginated list; exact counts object required")
    elif ($x | type) == "object" then
      if ($x | has("running") | not) then error("\($label) counts object has no running key")
      elif ($x.running | type) != "number" then error("\($label).running is not a number")
      elif ($x.running < 0) or (($x.running | floor) != $x.running) then error("\($label).running is not a non-negative integer")
      else $x.running end
    else error("unrecognized \($label) format") end;
  def pipe_present: ((.pipelines != null) or (.stats.pipelines != null));
  def pipe_src: (.pipelines // .stats.pipelines);
  def act_present: (.activity_runs != null);
  def act_src: .activity_runs;
  def delivering_count:
    if (.deliveries | type) == "object" and ((.deliveries.delivering // null) | type) == "number" then .deliveries.delivering
    elif (.stats.deliveries | type) == "object" and ((.stats.deliveries.delivering // null) | type) == "number" then .stats.deliveries.delivering
    else -1 end;
  "\([count_running("pipelines"; pipe_present; pipe_src), count_exact("activity_runs"; act_present; act_src), delivering_count] | @tsv)"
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
  # Belt and braces over the jq contract: anything non-numeric is an error,
  # never idle (no coercion to 0 — that was the silent-idle hole).
  case "${pipe_run:-}" in
    ''|*[!0-9]*)
      log "gate: pipelines running count missing/non-numeric in /status; failing closed"
      return 1
      ;;
  esac
  case "${act_run:-}" in
    ''|*[!0-9]*)
      log "gate: activities running count missing/non-numeric in /status; failing closed"
      return 1
      ;;
  esac
  # A pipeline stage always runs inside its own pipeline run, and /status counts
  # that run as `running`. When invoked from a pipeline stage (EVENT_HUB_RUN_ID /
  # EVENT_HUB_EVENT_ID present), discount exactly that self run; any other
  # running pipeline still blocks the gate. Standalone invocations discount nothing.
  local self_run=0 effective_pipe="${pipe_run:-0}"
  if [ -n "${EVENT_HUB_RUN_ID:-${EVENT_HUB_EVENT_ID:-}}" ]; then
    self_run=1
    if [ "$effective_pipe" -gt 0 ]; then
      effective_pipe=$((effective_pipe - 1))
    fi
  fi
  log "gate: pipelines_running=$pipe_run (self=$self_run) activities_running=$act_run deliveries_delivering=${delivering:-0}"
  if [ "$effective_pipe" -gt 0 ] || [ "${act_run:-0}" -gt 0 ]; then
    log "gate: deferred, running work on $INST; nothing touched"
    return 10
  fi
  current_fingerprint || {
    log "gate: cannot fingerprint $INST"
    return 1
  }
  rc=0
  drift_check || rc=$?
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

valid_ref() { # valid_ref <image-ref> — safe to embed in the sibling command
  case "${1:-}" in
    ''|-*) return 1 ;;
    *[!A-Za-z0-9._/:@-]*) return 1 ;;
    *) return 0 ;;
  esac
}

valid_release_ref() { # valid_release_ref <image-ref> — digest or immutable version tag only
  valid_ref "${1:-}" || return 1
  ref_guard_is_release_ref "${1:-}"
}

sibling_up() { # sibling_up <image-ref|empty> — detached recreate of the hub service
  local ref="$1" cmd="" file_args="" f
  local -a _files=()
  IFS=':' read -r -a _files <<<"$FILES_CHAIN"
  for f in "${_files[@]}"; do
    [ -n "$f" ] || continue
    file_args="$file_args -f $f"
  done
  cmd="sleep ${HUB_DEPLOY_SIBLING_DELAY:-3}; "
  if [ -n "$ref" ]; then
    cmd+="HUB_IMAGE=$ref "
  fi
  cmd+="docker compose -p $PROJECT --project-directory $STACK_DIR --env-file $STACK_DIR/.env$file_args up -d --no-deps --force-recreate $CONTAINER_SERVICE"
  local -a run_args=(run -d --rm --entrypoint sh)
  if [ -n "$ref" ]; then
    run_args+=(-e "HUB_IMAGE=$ref")
  fi
  run_args+=(-v /var/run/docker.sock:/var/run/docker.sock
    -v "$STACK_DIR:$STACK_DIR" -w "$STACK_DIR" docker:27-cli -c "$cmd")
  "$DOCKER" "${run_args[@]}" >/dev/null || return 1
  return 0
}

swap_container() { # swap_container — schedule the sibling recreate; 0 scheduled, 1 not touched, 64 missing/invalid ref
  local desired="${HUB_DEPLOY_EXPECT_IMAGE:-${EXPECT_IMAGE:-}}"
  if [ -z "$desired" ]; then
    # Usage error, decided BEFORE the swap: without an expected ref the
    # after-gate identity check would be unverifiable, and recreating the
    # hub first only to roll it back would be churn. Exit 64, no sibling.
    log "swap: HUB_DEPLOY_EXPECT_IMAGE/EXPECT_IMAGE required for container apply (identity gate); nothing scheduled"
    return 64
  fi
  if ! valid_release_ref "$desired"; then
    log "swap: invalid release ref '$desired' (must be digest or immutable version tag; :local/:latest refused)"
    return 64
  fi
  sibling_up "$desired" || {
    log "swap: could not schedule the hub recreate sibling"
    return 1
  }
  log "swap: hub recreate scheduled (project $PROJECT, expected image $desired)"
  return 0
}

swap_host() { # swap_host — atomic binary swap + restart; 0 ok, 1 untouched, 2 touched (needs rollback), 64 nothing touched
  local new_bin="${HUB_DEPLOY_NEW_BINARY:-}"
  [ -n "$new_bin" ] && [ -f "$new_bin" ] || {
    log "swap: HUB_DEPLOY_NEW_BINARY missing or not a file; nothing touched"
    return 64
  }
  ST_DESIRED_BINARY_SHA="$(sha256_of "$new_bin")" || return 1
  write_state || return 1
  local dir tmp
  dir="$(dirname -- "$HOST_BINARY")"
  tmp="$(mktemp "$dir/.nervature-bin.new.XXXXXX")" || return 1
  if ! cp -- "$new_bin" "$tmp"; then
    rm -f "$tmp"
    log "swap: cannot stage new binary next to $HOST_BINARY; nothing touched"
    return 1
  fi
  chmod 0755 "$tmp" || { rm -f "$tmp"; return 1; }
  if ! mv -- "$tmp" "$HOST_BINARY"; then
    rm -f "$tmp"
    log "swap: atomic mv of the new binary failed; nothing touched"
    return 1
  fi
  # From here on the live binary is the new one: failures face the after-gate
  # and roll back. run.sh is only ever read (sha256), never rewritten.
  if [ -n "$ST_RUN_SH_SHA" ] && [ -f "$HOST_RUN_SH" ]; then
    local now_run=""
    now_run="$(sha256_of "$HOST_RUN_SH" 2>/dev/null || true)"
    if [ "$now_run" != "$ST_RUN_SH_SHA" ]; then
      log "swap: run.sh changed during the swap (sha256 mismatch); rolling back"
      return 2
    fi
  fi
  "$SYSTEMCTL" --user restart "$HOST_UNIT" || {
    log "swap: systemctl --user restart $HOST_UNIT failed; rolling back"
    return 2
  }
  return 0
}

wait_ready() { # wait_ready <new|prev> — poll GET /ready (200) + identity (+ version); 0 ok, 1 never
  local mode="$1"
  # The recreate stops the old hub under its compose stop_grace_period
  # (90s) before the new container starts: 30*2s+5s was shorter than the
  # legitimate recreate window and flagged a healthy rollout red.
  local tries="${HUB_DEPLOY_READY_TRIES:-90}"
  local delay="${HUB_DEPLOY_READY_DELAY:-2}"
  local initial="${HUB_DEPLOY_INITIAL_DELAY:-5}"
  local expected_id="" desired_ref=""
  if [ "$KIND" = "container" ] && [ "$mode" = "new" ]; then
    desired_ref="${HUB_DEPLOY_EXPECT_IMAGE:-${EXPECT_IMAGE:-}}"
    if [ -z "$desired_ref" ]; then
      # Defense in depth (apply exits 64 before the swap in this case):
      # no expected ref means identity can never be proven — red after-gate.
      log "ready: identity unverifiable, no expected image configured; failing the after-gate"
      return 1
    fi
    expected_id="$("$DOCKER" image inspect --format '{{.Id}}' "$desired_ref" 2>/dev/null || true)"
    if [ -z "$expected_id" ]; then
      log "ready: expected image $desired_ref not resolved to an id yet; identity stays red until it does"
    fi
  fi
  if [ "$KIND" = "container" ] && [ "$mode" = "prev" ]; then
    expected_id="$ST_PREV_IMAGE_ID"
    if [ -z "$expected_id" ]; then
      log "ready: previous image id not recorded; rollback identity unverifiable, failing"
      return 1
    fi
  fi
  if [ "${initial:-0}" != "0" ]; then
    sleep "$initial" || true
  fi
  local i ready_ok id_ok actual live_sha
  local check_version=""
  if [ "$mode" = "new" ]; then
    check_version="${HUB_DEPLOY_EXPECT_VERSION:-${HUB_DEPLOY_EXPECTED_VERSION:-}}"
  fi
  local ready_body health_body version_fail="" last_version_fail=""
  for i in $(seq 1 "$tries"); do
    ready_ok=0
    id_ok=0
    version_fail=""
    if ready_body="$("$CURL" -fsS --max-time 3 "$BASE_URL/ready" 2>/dev/null)"; then
      ready_ok=1
      if [ -n "$check_version" ]; then
        if ! printf '%s' "$ready_body" | jq -e --arg v "$check_version"           '(.ready == true) and (((.version // "") | tostring) == $v)' >/dev/null 2>&1; then
          ready_ok=0
          version_fail="ready body version mismatch on $INST (expected $check_version)"
        else
          health_body="$("$CURL" -fsS --max-time 3 "$BASE_URL/health" 2>/dev/null || true)"
          if ! printf '%s' "$health_body" | jq -e --arg v "$check_version"             '(.ok == true) and (((.version // "") | tostring) == $v)' >/dev/null 2>&1; then
            ready_ok=0
            version_fail="health body version mismatch on $INST (expected $check_version)"
          fi
        fi
      fi
    fi
    if [ "$KIND" = "host" ]; then
      live_sha="$(sha256_of "$HOST_BINARY" 2>/dev/null || true)"
      if [ "$mode" = "new" ]; then
        if [ -n "$ST_DESIRED_BINARY_SHA" ] && [ "$live_sha" = "$ST_DESIRED_BINARY_SHA" ]; then
          id_ok=1
        fi
      elif [ -n "$ST_PREV_BINARY_SHA" ] && [ "$live_sha" = "$ST_PREV_BINARY_SHA" ]; then
        id_ok=1
      fi
    else
      # Identity is never bypassed: an unresolved expected id stays red
      # (the sibling may still pull/resolve the image inside the window,
      # so re-resolve while polling); a resolved id must match exactly.
      if [ -z "$expected_id" ] && [ -n "$desired_ref" ]; then
        expected_id="$("$DOCKER" image inspect --format '{{.Id}}' "$desired_ref" 2>/dev/null || true)"
      fi
      if [ -n "$expected_id" ]; then
        actual="$("$DOCKER" inspect --format '{{.Image}}' "$CONTAINER" 2>/dev/null || true)"
        if [ -n "$actual" ] && [ "$actual" = "$expected_id" ]; then
          id_ok=1
        fi
      fi
    fi
    if [ "$ready_ok" -eq 1 ] && [ "$id_ok" -eq 1 ]; then
      log "ready: $INST ready and identity ok ($mode, try $i/$tries)"
      return 0
    fi
    if [ -n "$version_fail" ] && [ "$version_fail" != "$last_version_fail" ]; then
      log "ready: $version_fail"
      last_version_fail="$version_fail"
    fi
    sleep "$delay" || true
  done
  log "ready: $INST not ready or identity mismatch after $tries tries (mode $mode)"
  return 1
}

rollback_instance() { # rollback_instance <instance> — 0 restored, 1 failed, 64 bad instance
  local inst="$1"
  instance_config "$inst" || return 64
  load_state
  log "phase rollback: instance=$INST"
  if [ -z "$ST_SNAPSHOT_DB" ]; then
    log "rollback: no snapshot recorded for $INST; cannot restore"
    return 1
  fi
  # The snapshot hash is verified BEFORE any mutating command: a divergent
  # snapshot means refusing to touch the running instance at all.
  if ! verify_snapshot "$ST_SNAPSHOT_DB" "$ST_SNAPSHOT_SHA"; then
    log "rollback: snapshot sha256 mismatch ($ST_SNAPSHOT_DB); refusing to restore anything"
    return 1
  fi
  log "rollback: snapshot sha256 verified: $ST_SNAPSHOT_DB"
  if [ "$KIND" = "host" ]; then
    local prev_bin="$STATE_DIR/$INST.prev-bin"
    [ -f "$prev_bin" ] || {
      log "rollback: previous binary was not retained ($prev_bin)"
      return 1
    }
    "$SYSTEMCTL" --user stop "$HOST_UNIT" || {
      log "rollback: systemctl --user stop $HOST_UNIT failed"
      return 1
    }
    local dir tmp
    dir="$(dirname -- "$HOST_BINARY")"
    tmp="$(mktemp "$dir/.nervature-bin.rollback.XXXXXX")" || return 1
    if ! cp -- "$prev_bin" "$tmp" || ! chmod 0755 "$tmp" || ! mv -- "$tmp" "$HOST_BINARY"; then
      rm -f "$tmp"
      log "rollback: cannot restore the previous binary"
      return 1
    fi
    tmp="$(mktemp "$(dirname -- "$HOST_DB")/.nervature-db.rollback.XXXXXX")" || return 1
    if ! cp -- "$ST_SNAPSHOT_DB" "$tmp" || ! mv -- "$tmp" "$HOST_DB"; then
      rm -f "$tmp"
      log "rollback: cannot restore the snapshot DB over $HOST_DB"
      return 1
    fi
    "$SYSTEMCTL" --user start "$HOST_UNIT" || {
      log "rollback: systemctl --user start $HOST_UNIT failed"
      return 1
    }
    wait_ready prev || {
      log "rollback: previous version did not become ready on $INST"
      return 1
    }
  else
    "$DOCKER" stop "$CONTAINER" >/dev/null || {
      log "rollback: docker stop $CONTAINER failed"
      return 1
    }
    "$DOCKER" cp "$ST_SNAPSHOT_DB" "$CONTAINER:$CONTAINER_DB" || {
      log "rollback: docker cp of the snapshot into $CONTAINER failed"
      return 1
    }
    local prev_ref="${ST_PREV_REF:-$ST_PREV_IMAGE_ID}"
    if [ -n "$prev_ref" ] && ! valid_ref "$prev_ref"; then
      prev_ref="$ST_PREV_IMAGE_ID"
    fi
    sibling_up "$prev_ref" || {
      log "rollback: cannot schedule the recreate on the previous ref (${prev_ref:-none})"
      return 1
    }
    wait_ready prev || {
      log "rollback: previous version did not become ready on $INST"
      return 1
    }
  fi
  if ! refresh_expected_fingerprint; then
    log "rollback: warning: could not refresh expected fingerprint for $INST (next gate may report drift)"
  fi
  log "rollback: $INST restored to the previous reference and snapshot"
  return 0
}

apply_instance() { # apply_instance <instance> — gate -> snapshot -> swap -> after-gate (rollback on red)
  local inst="$1" rc=0
  local preconditioned="${HUB_DEPLOY_PRECONDITIONED:-0}"
  local desired=""
  # Validate the expected release ref BEFORE any gate/snapshot mutation for
  # container applies: missing/mutable/:local refs are usage errors (64).
  case "$inst" in
    host) ;;
    plex|anime2)
      instance_config "$inst" || return 64
      desired="${HUB_DEPLOY_EXPECT_IMAGE:-${EXPECT_IMAGE:-}}"
      if [ -z "$desired" ]; then
        log "swap: HUB_DEPLOY_EXPECT_IMAGE/EXPECT_IMAGE required for container apply (identity gate); nothing scheduled"
        return 64
      fi
      if ! valid_release_ref "$desired"; then
        log "swap: invalid release ref '$desired' (must be digest or immutable version tag; :local/:latest refused); nothing touched"
        return 64
      fi
      ;;
  esac
  if [ "$preconditioned" = "1" ]; then
    instance_config "$inst" || return 64
    load_state
  else
    gate_instance "$inst" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    rc=0
    snapshot_instance "$inst" || rc=$?
    if [ "$rc" -ne 0 ]; then
      log "apply: snapshot failed on $INST; nothing swapped"
      return 1
    fi
  fi
  # Drift recheck in the snapshot->swap window: another actor recreating
  # the instance between the two phases aborts before we touch anything.
  instance_config "$inst" || return 64
  load_state
  current_fingerprint || {
    log "apply: cannot fingerprint $INST after snapshot"
    return 1
  }
  rc=0
  drift_check || rc=$?
  if [ "$rc" -eq 11 ]; then
    log "apply: drift after snapshot on $INST; aborting before swap"
    return 11
  fi
  [ "$rc" -eq 0 ] || return 1
  if [ "$preconditioned" = "1" ] && [ "$KIND" = "container" ] && [ "${HUB_DEPLOY_FORCE_SWAP:-0}" != "1" ]; then
    local expected_id current_id
    expected_id="$("$DOCKER" image inspect --format '{{.Id}}' "$desired" 2>/dev/null || true)"
    current_id="$("$DOCKER" inspect --format '{{.Image}}' "$CONTAINER" 2>/dev/null || true)"
    if [ -n "$expected_id" ] && [ -n "$current_id" ] && [ "$expected_id" = "$current_id" ]; then
      log "apply: $INST already runs expected image $expected_id; no swap needed"
      log "phase ready: instance=$INST"
      if wait_ready new; then
        if ! refresh_expected_fingerprint; then
          log "apply: $INST already at expected image but could not refresh expected fingerprint in $STATE_FILE"
          return 1
        fi
        log "apply: $INST already at expected image and ready"
        return 0
      fi
      log "apply: $INST already at expected image but after-gate red; nothing swapped"
      return 1
    fi
  fi
  log "phase swap: instance=$INST"
  rc=0
  if [ "$KIND" = "host" ]; then
    swap_host || rc=$?
  else
    swap_container || rc=$?
  fi
  if [ "$rc" -eq 64 ]; then
    return 64
  fi
  if [ "$rc" -eq 1 ]; then
    log "apply: swap of $INST failed before anything changed"
    return 1
  fi
  # rc 0: swapped cleanly. rc 2: swapped but restart/run.sh check failed.
  # Both face the same after-gate, which rolls back when red.
  log "phase ready: instance=$INST"
  if wait_ready new; then
    if ! refresh_expected_fingerprint; then
      log "apply: $INST swapped and ready but could not refresh expected fingerprint in $STATE_FILE"
      return 1
    fi
    log "apply: $INST swapped and ready"
    return 0
  fi
  log "apply: after-gate red on $INST; rolling back"
  if rollback_instance "$inst"; then
    log "apply: $INST rolled back to the previous version"
    return 12
  fi
  log "apply: ROLLBACK FAILED on $INST; manual recovery needed (see state $STATE_FILE)"
  return 13
}

map_node() { # map_node <name> <namespace> — prints the instance for a mesh node
  local name="$1" ns="$2"
  case "$ns" in
    host) printf 'host\n'; return 0 ;;
    anime2) printf 'anime2\n'; return 0 ;;
    plex) printf 'plex\n'; return 0 ;;
  esac
  case "$name" in
    *anime2*) printf 'anime2\n' ;;
    *plex*) printf 'plex\n' ;;
    *host*) printf 'host\n' ;;
    *) return 1 ;;
  esac
}

mesh_token() { # prints the mesh token (env, then file); never logged
  if [ -n "${HUB_DEPLOY_MESH_TOKEN:-}" ]; then
    printf '%s' "$HUB_DEPLOY_MESH_TOKEN"
    return 0
  fi
  if [ -n "${HUB_DEPLOY_MESH_TOKEN_FILE:-}" ] && [ -f "$HUB_DEPLOY_MESH_TOKEN_FILE" ]; then
    cat "$HUB_DEPLOY_MESH_TOKEN_FILE"
  fi
  return 0
}

publish_release() { # publish_release <leader-url> <json-payload> — PUT /mesh/release
  local leader_url="$1" payload="$2" token="" cfg="" rc=0
  token="$(mesh_token)"
  if [ -n "$token" ]; then
    cfg="$(mktemp "${TMPDIR:-/tmp}/hub-deploy-curlcfg.XXXXXX")" || return 1
    chmod 600 "$cfg" || { rm -f "$cfg"; return 1; }
    # The token travels in a 0600 curl config file, never in argv/URL/log.
    printf 'header = "x-mesh-token: %s"\n' "$token" >"$cfg" || { rm -f "$cfg"; return 1; }
    "$CURL" -fsS --max-time "$HTTP_TIMEOUT" -K "$cfg" -X PUT \
      -H 'Content-Type: application/json' -d "$payload" "$leader_url/mesh/release" >/dev/null || rc=$?
    rm -f "$cfg"
    return "$rc"
  fi
  "$CURL" -fsS --max-time "$HTTP_TIMEOUT" -X PUT \
    -H 'Content-Type: application/json' -d "$payload" "$leader_url/mesh/release" >/dev/null || return 1
  return 0
}

fleet_main() { # fleet_main <desired-version> — publish via mesh, members first, leader last
  local version="$1"
  local leader_url="${HUB_DEPLOY_LEADER_URL:-http://127.0.0.1:8097}"
  log "phase fleet: leader=$leader_url desired=$version"
  local rollout="" desired_current="" leader_id="" drift_nodes=""
  rollout="$("$CURL" -fsS --max-time "$HTTP_TIMEOUT" "$leader_url/mesh/rollout" 2>/dev/null)" || {
    log "fleet: cannot read $leader_url/mesh/rollout"
    return 1
  }
  desired_current="$(printf '%s' "$rollout" | jq -r '.desired.version // ""' 2>/dev/null)" || {
    log "fleet: cannot parse the rollout response"
    return 1
  }
  leader_id="$(printf '%s' "$rollout" | jq -r '.leader_node_id // ""' 2>/dev/null || true)"
  # Pre-existing drift against the CURRENT desired version is unexplained:
  # abort the whole fleet before publishing or applying anything.
  drift_nodes="$(printf '%s' "$rollout" | jq -r '[.nodes[]? | select(.drift == "drift") | (.name // .node_id // "?")] | join(",")' 2>/dev/null || true)"
  if [ -n "$desired_current" ] && [ -n "$drift_nodes" ]; then
    log "fleet: unexplained drift on node(s) $drift_nodes against current desired $desired_current; aborting before publish/apply"
    return 11
  fi
  local rows=""
  rows="$(printf '%s' "$rollout" | jq -r --arg leader "$leader_id" '
    [.nodes[]?
     | {name:(.name//""), ns:(.namespace//""), role:(.role//""), step:(.suggested_step//50),
        drift:(.drift//""), url:(.public_url//""), node_id:(.node_id//""),
        is_leader: ((.role == "leader") or ($leader != "" and .node_id == $leader))}]
    | sort_by([if .is_leader then 1 else 0 end, .step, .name])
    | .[] | [.name, .ns, .role, (.step | tostring), .drift, .node_id, .url] | join("|")
  ' 2>/dev/null)" || {
    log "fleet: cannot parse rollout nodes"
    return 1
  }
  [ -n "$rows" ] || {
    log "fleet: rollout has no nodes"
    return 1
  }
  local image_ref="${HUB_DEPLOY_EXPECT_IMAGE:-${EXPECT_IMAGE:-}}"
  if [ -n "$image_ref" ] && ! valid_release_ref "$image_ref"; then
    log "fleet: invalid release ref '$image_ref' (must be digest or immutable version tag; :local/:latest refused); aborting before publish"
    return 64
  fi
  # Fleet precheck (read-only, BEFORE publish): the full gate — idle
  # counts + drift fingerprint — for EVERY node. Any red aborts the whole
  # fleet with the gate code before anything is published or applied.
  local name="" ns="" role="" step="" drift="" nodeid="" url="" inst="" rc=0
  while IFS='|' read -r name ns role step drift nodeid url; do
    [ -n "${name}${ns}" ] || continue
    inst="$(map_node "$name" "$ns")" || {
      log "fleet: cannot map mesh node name=$name namespace=$ns to an instance; aborting before publish"
      return 1
    }
    if [ "$inst" != "host" ] && [ -z "$image_ref" ]; then
      log "fleet: HUB_DEPLOY_EXPECT_IMAGE/EXPECT_IMAGE required to apply container node $inst; aborting before publish"
      return 64
    fi
    FLEET_BASE_URL="$url"
    log "fleet: prechecking $inst (node $name role $role step $step)"
    rc=0
    gate_instance "$inst" || rc=$?
    FLEET_BASE_URL=""
    if [ "$rc" -ne 0 ]; then
      log "fleet: precheck of $inst returned $rc; aborting fleet before publish (nothing published, nothing applied)"
      return "$rc"
    fi
  done <<<"$rows"
  local payload=""
  payload="$(jq -cn --arg version "$version" --arg image "$image_ref" '{version:$version, image:$image}')" || return 1
  log "fleet: publishing desired version $version via $leader_url/mesh/release"
  publish_release "$leader_url" "$payload" || {
    log "fleet: PUT /mesh/release failed; nothing applied"
    return 1
  }
  local name="" ns="" role="" step="" drift="" nodeid="" url="" inst="" rc=0
  while IFS='|' read -r name ns role step drift nodeid url; do
    [ -n "${name}${ns}" ] || continue
    inst="$(map_node "$name" "$ns")" || {
      log "fleet: cannot map mesh node name=$name namespace=$ns to an instance; aborting fleet"
      return 1
    }
    FLEET_BASE_URL="$url"
    log "fleet: applying $inst (node $name role $role step $step)"
    rc=0
    apply_instance "$inst" || rc=$?
    FLEET_BASE_URL=""
    if [ "$rc" -ne 0 ]; then
      log "fleet: $inst returned $rc; aborting fleet — nodes already applied stay applied (no fleet compensation), later nodes untouched"
      return "$rc"
    fi
  done <<<"$rows"
  log "fleet: all nodes applied, leader last"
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
  local phase="${1:-}" arg="${2:-}" rc=0
  if [ -z "$phase" ]; then
    phase="${HUB_DEPLOY_PHASE:-}"
  fi
  if [ -z "$phase" ]; then
    case "${EVENT_HUB_STAGE:-}" in
      hub-gate|gate) phase="gate" ;;
      hub-snapshot|snapshot) phase="snapshot" ;;
      hub-apply|apply) phase="apply" ;;
      hub-rollback|rollback) phase="rollback" ;;
      hub-fleet|fleet) phase="fleet" ;;
    esac
  fi
  if [ -z "$arg" ] && [ -n "$phase" ]; then
    if [ "$phase" = "fleet" ]; then
      arg="${HUB_DEPLOY_DESIRED_VERSION:-${HUB_DEPLOY_EXPECT_VERSION:-${HUB_DEPLOY_EXPECTED_VERSION:-}}}"
    else
      arg="${HUB_DEPLOY_INSTANCE:-}"
    fi
  fi
  if [ "${HUB_DEPLOY_SKIP_PRERELEASE:-}" = "1" ]; then
    local rel_channel="${EVENT_HUB_INPUT_PIPELINE_RELEASE_CHANNEL:-${PIPELINE_RELEASE_CHANNEL:-}}"
    if [ "$rel_channel" = "prerelease" ]; then
      log "release channel prerelease: hub deploy phase '${phase:-none}' skipped (nothing touched)"
      return 0
    fi
  fi
  # Legacy alias from the first events/compose wiring; the script canonical
  # env is HUB_DEPLOY_EXPECT_VERSION.
  if [ -z "${HUB_DEPLOY_EXPECT_VERSION:-}" ] && [ -n "${HUB_DEPLOY_EXPECTED_VERSION:-}" ]; then
    export HUB_DEPLOY_EXPECT_VERSION="$HUB_DEPLOY_EXPECTED_VERSION"
  fi
  # Release pipeline stages receive the previous stage artifact in
  # EVENT_HUB_ARTIFACT. Derive the expected immutable image ref (repo@digest)
  # from the promote artifact's carried image_artifact when the env var was not
  # supplied explicitly, so apply does not fail closed on missing EXPECT_IMAGE.
  if [ -z "${HUB_DEPLOY_EXPECT_IMAGE:-}" ] && [ -z "${EXPECT_IMAGE:-}" ] && [ -n "${EVENT_HUB_ARTIFACT:-}" ]; then
    local _art_ref=""
    if printf '%s' "$EVENT_HUB_ARTIFACT" | jq -e . >/dev/null 2>&1; then
      _art_ref=$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.image_artifact.ref // .ref // empty' 2>/dev/null || true)
    fi
    case "$_art_ref" in
      *@sha256:*) export HUB_DEPLOY_EXPECT_IMAGE="$_art_ref" ;;
    esac
  fi
  # Derive the expected hub version from the release input or the carried
  # artifact when the caller did not set it explicitly; the after-gate then
  # proves /ready + /health report exactly the released version.
  if [ -z "${HUB_DEPLOY_EXPECT_VERSION:-}" ]; then
    local _rel_version="${EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION:-${PIPELINE_RELEASE_VERSION:-}}"
    if [ -z "$_rel_version" ] && [ -n "${EVENT_HUB_ARTIFACT:-}" ] \
       && printf '%s' "$EVENT_HUB_ARTIFACT" | jq -e . >/dev/null 2>&1; then
      _rel_version=$(printf '%s' "$EVENT_HUB_ARTIFACT" | jq -r '.image_artifact.version // .version // empty' 2>/dev/null || true)
    fi
    if [ -n "$_rel_version" ]; then
      export HUB_DEPLOY_EXPECT_VERSION="$_rel_version"
    fi
  fi
  case "$phase" in
    gate)
      [ -n "$arg" ] || { usage; return 64; }
      gate_instance "$arg" || rc=$?
      ;;
    snapshot)
      [ -n "$arg" ] || { usage; return 64; }
      snapshot_instance "$arg" || rc=$?
      ;;
    apply)
      [ -n "$arg" ] || { usage; return 64; }
      apply_instance "$arg" || rc=$?
      ;;
    rollback)
      [ -n "$arg" ] || { usage; return 64; }
      rollback_instance "$arg" || rc=$?
      # Standalone rollback mirrors the apply codes: 12 restored, 13 failed.
      if [ "$rc" -eq 0 ]; then
        rc=12
      elif [ "$rc" -ne 64 ]; then
        rc=13
      fi
      ;;
    fleet)
      [ -n "$arg" ] || { usage; return 64; }
      fleet_main "$arg" || rc=$?
      ;;
    *)
      usage
      return 64
      ;;
  esac
  return "$rc"
}

main "$@" || exit $?
