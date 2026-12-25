#!/bin/bash
# ============================================================
# pipeline-sync-stack.sh — hub-executor command (media-stack pipeline)
#
# Deploys a media-stack checkout (the gated pipeline's checkout stage hands
# over a source artifact) into the running stack directory: executor scripts,
# the hub compose override and the freshly rendered events.json. Then it
# rebuilds the hub-executor image from the synced scripts and applies the new
# topology to the live hub: when the hub already runs the expected image
# (binary unchanged) it calls POST /config/reload online, so the sync does not
# recreate the hub orchestrating its own pipeline run; when the image differs
# or the reload is rejected it falls back to pipeline-restart-hub.sh with
# HUB_DEPLOY_FORCE_SWAP=1 so the hub boots with the new events.json.
#
# Env (never hardcoded):
#   EVENT_HUB_ARTIFACT   (required) source artifact {"kind":"source",...}
#   STACK_DIR            destination stack dir on the HOST. Resolution (never a
#                        silent /opt/stacks/anime2 default): the declared input
#                        EVENT_HUB_INPUT_STACK_DIR wins ("writable-host" =
#                        EXECUTOR_WRITABLE_ROOT_HOST, the local test clone);
#                        else the environment-provided STACK_DIR (anime2
#                        context); else FAIL CLOSED. /opt/stacks/anime2 is
#                        refused outside EVENT_HUB_ENVIRONMENT=anime2.
#   EVENT_HUB_DATA_DIR   (optional) container filesystem path where the stage's
#                        declared data_dir is mounted (hub exports it as /data
#                        for data_dir: /opt/stacks/anime2). STACK_DIR stays the
#                        host path (export/log/sibling bind); all stack file
#                        reads/writes use STACK_DIR_FS=${EVENT_HUB_DATA_DIR:-
#                        $STACK_DIR} so the host path is never written when the
#                        stage runs inside a sibling executor container. Without
#                        the mount it falls back to STACK_DIR (legacy behavior).
#   PIPELINE_STACK_RENDER_ARGS (default the anime2 render flags, space-split)
#   PIPELINE_RESTART_SCRIPT    (default /scripts/pipeline-restart-hub.sh)
#   PIPELINE_CURL             (default curl) used for the post-boot /topics check
#   HUB_HEALTH_URL            (default http://anime2-hub:8095/health) its
#                             /health suffix is removed to derive <base>/topics
#   EXPECT_IMAGE         (optional) immutable hub image ref expected after the
#                        restart (digest or exact version tag). When unset it is
#                        derived from HUB_IMAGE in <STACK_DIR_FS>/.env and validated
#                        by lib/ref-guard.sh; missing/mutable fails closed before
#                        the restart (never launches restart without EXPECT_IMAGE).
#   HUB_EXPECT_VERSION   (optional) hub version reported by /ready+/health; when
#                        unset derived from an exact version tag (v1.2.3 -> 1.2.3)
#   GITHUB_TOKEN         (optional) clone credential (Basic extraheader)
#   PIPELINE_DOCKER      (default docker)
#   PIPELINE_GIT         (default git)
#   PIPELINE_EXECUTOR_IMAGE (default hub-executor:local) image tag rebuilt
#                        from the synced executor tree; the pinned
#                        hub-executor:trace-95538a3 tag is never targeted
#   EXECUTOR_WRITABLE_ROOT       (optional) writable work copy root in this
#                               container (provision's STACK_ROOT); its generated
#                               files are promoted to the host stack below
#   EXECUTOR_WRITABLE_ROOT_HOST  (optional) same copy's path on the HOST, used as
#                               the sibling bind source for the promotion
#
# Exit codes:
#   0  synced, executor image rebuilt, hub healthy after recreate
#   64 missing EVENT_HUB_ARTIFACT or refused executor image target
#   1  malformed artifact, clone/render/build/restart failure
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "sync-stack: $*" >&2; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
DOCKER="${PIPELINE_DOCKER:-docker}"
GIT="${PIPELINE_GIT:-git}"
CURL="${PIPELINE_CURL:-curl}"
RESTART_SCRIPT="${PIPELINE_RESTART_SCRIPT:-/scripts/pipeline-restart-hub.sh}"
EXECUTOR_IMAGE="${PIPELINE_EXECUTOR_IMAGE:-hub-executor:local}"
if [ ! -f "$SCRIPT_DIR/lib/ref-guard.sh" ]; then
  log "missing helper $SCRIPT_DIR/lib/ref-guard.sh"
  exit 1
fi
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/ref-guard.sh"

# --- destino do sync: contexto explicito, nunca default silencioso ----------
# O default /opt/stacks/anime2 fez o run LOCAL do hub do host promover os
# arquivos do stack de teste para o anime2 e derrubar o hub dele (run 11).
# Agora: input explicito vence; o environment (anime2) fornece o seu; sem
# nenhum dos dois, falha fechado ANTES de clone/copia/restart.
SYNC_MODE=""
if [ -n "${EVENT_HUB_INPUT_STACK_DIR:-}" ]; then
  SYNC_MODE="explicit"
  if [ "$EVENT_HUB_INPUT_STACK_DIR" = "writable-host" ]; then
    if [ -z "${EXECUTOR_WRITABLE_ROOT_HOST:-}" ]; then
      log "STACK_DIR=writable-host mas EXECUTOR_WRITABLE_ROOT_HOST esta ausente; recusando"
      exit 1
    fi
    STACK_DIR="$EXECUTOR_WRITABLE_ROOT_HOST"
  else
    STACK_DIR="$EVENT_HUB_INPUT_STACK_DIR"
  fi
elif [ -n "${STACK_DIR:-}" ]; then
  SYNC_MODE="environment"
elif [ -n "${EXECUTOR_WRITABLE_ROOT_HOST:-}" ]; then
  # Zero-config (Frente H): sem input nem environment, o destino e' o clone
  # gravavel do proprio run no host — o stack de teste ja vive la (o provision
  # o gerou e o subiu dali). Ordem: input > environment > writable-host.
  SYNC_MODE="writable-host"
  STACK_DIR="$EXECUTOR_WRITABLE_ROOT_HOST"
else
  log "STACK_DIR nao resolvido: declare o input STACK_DIR (absoluto ou writable-host), rode sob um environment que o forneca ou injete EXECUTOR_WRITABLE_ROOT_HOST; recusando o default /opt/stacks/anime2 fora de contexto"
  exit 1
fi
if [ "$STACK_DIR" = "/opt/stacks/anime2" ] && [ "${EVENT_HUB_ENVIRONMENT:-}" != "anime2" ]; then
  log "recusando destino /opt/stacks/anime2 fora do environment anime2 (o contexto atual miraria o stack de producao)"
  exit 1
fi
export STACK_DIR
# Path of the stack files INSIDE this container: the hub mounts the stage's
# data_dir at /data and exports EVENT_HUB_DATA_DIR; STACK_DIR remains the HOST
# path (exported for pipeline-restart-hub/hub-deploy and the sibling bind).
STACK_DIR_FS="${EVENT_HUB_DATA_DIR:-$STACK_DIR}"
log "sync destino: $STACK_DIR (modo $SYNC_MODE)"
TMP_ROOT="${PIPELINE_SYNC_TMP:-${TMPDIR:-/tmp}}"

anime_mode() {
  if [ -f "$STACK_DIR_FS/.env" ] && grep -qx 'ANIME=1' "$STACK_DIR_FS/.env"; then
    return 0
  fi
  if [ -n "${PIPELINE_STACK_RENDER_ARGS:-}" ] && \
    printf '%s\n' "$PIPELINE_STACK_RENDER_ARGS" | grep -Eq '(^|[[:space:]])--anime([[:space:]]|$)'; then
    return 0
  fi
  return 1
}

guard_anime_events() {
  anime_mode || return 0
  local events="$STACK_DIR_FS/events.json" failures
  if [ ! -f "$events" ] || ! jq -e '(.topics | type) == "object"' "$events" >/dev/null 2>&1; then
    log "anime events guard: $events ausente, JSON invalido ou sem objeto topics"
    return 1
  fi
  failures=$(jq -r '
    def check($topic; $name):
      (.topics[$topic] // null) as $t
      | if $t == null then "topico \($topic) ausente (subscriber exigido: \($name))"
        elif (($t.subscribers // []) | type) != "array" then "topico \($topic) sem array subscribers (subscriber exigido: \($name))"
        elif ([ $t.subscribers[] | select(.name == $name) ] | length) == 0 then "topico \($topic) sem subscriber \($name)"
        elif ([ $t.subscribers[]
                | select(.name == $name)
                | select(
                    .kind == "webhook"
                    and ((.url // "") | type) == "string"
                    and ((.url // "") | tostring | test("^https?://anideck([:/?#]|$)"))
                  ) ] | length) == 0 then "topico \($topic) subscriber \($name) invalido (kind webhook e url do host anideck obrigatorios)"
        else empty end;
    check("airing.scan"; "anideck-airing"),
    check("download.completed"; "anideck-api"),
    check("torrent.watchdog.tick"; "anideck-watchdog")
  ' "$events" 2>/dev/null) || {
    log "anime events guard: falha ao avaliar $events"
    return 1
  }
  if [ -n "$failures" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      log "anime events guard: $line"
    done <<< "$failures"
    return 1
  fi
  return 0
}

verify_hub_topics() {
  local events="$STACK_DIR_FS/events.json"
  local health_url="${HUB_HEALTH_URL:-http://anime2-hub:8095/health}"
  local base="${health_url%/health}"
  base="${base%/}"
  local topics_url="$base/topics"
  local tmp err failures msg
  tmp=$(mktemp "${TMP_ROOT%/}/pipeline-sync-topics.XXXXXX") || return 1
  err=$(mktemp "${TMP_ROOT%/}/pipeline-sync-topics-err.XXXXXX") || { rm -f "$tmp"; return 1; }
  cleanup_dirs+=("$tmp" "$err")
  if [ ! -f "$events" ] || ! jq -e '(.topics | type) == "object"' "$events" >/dev/null 2>&1; then
    log "pos-boot: $events ausente ou JSON invalido sem topics"
    rm -f "$tmp" "$err"
    return 1
  fi
  if ! "$CURL" -fsS --max-time 15 "$topics_url" >"$tmp" 2>"$err"; then
    msg=$(head -c 200 "$err" | tr '\n' ' ')
    log "pos-boot: falha ao consultar $topics_url${msg:+ ($msg)}"
    rm -f "$tmp" "$err"
    return 1
  fi
  if ! jq -e 'type == "array"' "$tmp" >/dev/null 2>&1; then
    log "pos-boot: JSON invalido ou inesperado em $topics_url (esperado array de topicos)"
    rm -f "$tmp" "$err"
    return 1
  fi
  failures=$(jq -n -r --slurpfile decl "$events" --slurpfile live "$tmp" '
    ($decl[0].topics // {}) as $topics
    | ($live[0]) as $live_topics
    | [
        $topics | to_entries[] | .key as $topic
        | ((.value.subscribers // [])[]) as $sub
        | select(
            ([ $live_topics[]
               | select(.name == $topic)
               | ((.subscribers // [])[])
               | select(.name == $sub.name)
               | select(.active == 1 or .active == true)
             ] | length) == 0
          )
        | "topico \($topic) subscriber \($sub.name // "<sem-nome>") ausente ou inativo"
      ]
    | .[]
  ' 2>/dev/null) || {
    log "pos-boot: falha ao comparar $events com $topics_url"
    rm -f "$tmp" "$err"
    return 1
  }
  if [ -n "$failures" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      log "pos-boot: $line"
    done <<< "$failures"
    rm -f "$tmp" "$err"
    return 1
  fi
  rm -f "$tmp" "$err"
  return 0
}

if [ -z "$ARTIFACT" ]; then
  log "missing EVENT_HUB_ARTIFACT (nothing to sync)"
  exit 64
fi
case "$EXECUTOR_IMAGE" in
  hub-executor:trace-95538a3|*:trace-95538a3)
    log "refusing to build pinned executor tag '$EXECUTOR_IMAGE' (hub-executor:trace-95538a3 is preserved; nothing touched)"
    exit 64
    ;;
esac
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

cleanup_dirs=()
cleanup() {
  for d in "${cleanup_dirs[@]:-}"; do
    [ -n "$d" ] && rm -rf "$d"
  done
}
trap cleanup EXIT

if [ -n "${GITHUB_TOKEN:-}" ]; then
  case "$url" in
    https://*)
      _auth="${url#https://}"
      _auth="${_auth%%/*}"
      _auth="${_auth##*@}"
      _basic=$(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')
      export GIT_CONFIG_COUNT=1
      export GIT_CONFIG_KEY_0="http.https://$_auth/.extraheader"
      export GIT_CONFIG_VALUE_0="AUTHORIZATION: Basic $_basic"
      ;;
  esac
fi

src_root=$(mktemp -d "$TMP_ROOT/pipeline-sync-stack.XXXXXX")
cleanup_dirs+=("$src_root")
if ! "$GIT" clone "$url" "$src_root/repo" >/dev/null 2>&1; then
  log "git clone failed for $url"
  exit 1
fi
if [ -n "$commit" ]; then
  if ! "$GIT" -C "$src_root/repo" checkout "$commit" >/dev/null 2>&1; then
    log "git checkout failed for $commit"
    exit 1
  fi
fi

mkdir -p "$STACK_DIR_FS/executor/scripts"
# Install through a sibling staging dir + rename: an in-place copy truncates
# the inode bash is still reading, and this script overwrites itself here.
# rename(2) swaps the directory entry so the running fd keeps the old inode.
_scripts_stage="$STACK_DIR_FS/executor/.scripts-stage.$$"
rm -rf "$_scripts_stage"
mkdir -p "$_scripts_stage"
cp -a "$src_root/repo/executor/scripts/." "$_scripts_stage/"
while IFS= read -r -d '' _src; do
  _rel="${_src#"$_scripts_stage"/}"
  _dst="$STACK_DIR_FS/executor/scripts/$_rel"
  if [ -d "$_src" ] && [ ! -L "$_src" ]; then
    mkdir -p "$_dst"
  else
    mkdir -p "$(dirname "$_dst")"
    mv -f "$_src" "$_dst"
  fi
done < <(find "$_scripts_stage" -mindepth 1 -print0)
rm -rf "$_scripts_stage"
for _meta in Dockerfile runner.py; do
  if [ -f "$src_root/repo/executor/$_meta" ]; then
    cp "$src_root/repo/executor/$_meta" "$STACK_DIR_FS/executor/$_meta"
  fi
done
cp "$src_root/repo/docker-compose.hub.yml" "$STACK_DIR_FS/docker-compose.hub.yml"
for _compose in docker-compose.translator.yml docker-compose.anime.yml docker-compose.player.yml; do
  if [ -f "$src_root/repo/$_compose" ]; then
    cp "$src_root/repo/$_compose" "$STACK_DIR_FS/$_compose"
  fi
done
# Translation wiring lives in the stack .env (shared job token, player pointing at the
# AniDeck prefix). Preserve an existing token and custom URLs; only generate the missing
# token and migrate the legacy direct translator URL. The token never reaches stdout.
if [ -f "$STACK_DIR_FS/.env" ]; then
  python3 - "$STACK_DIR_FS/.env" <<'PY'
import secrets
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    raw = fh.read()
lines = raw.splitlines()

def value_of(key):
    for line in lines:
        if line.startswith(key + "="):
            value = line.split("=", 1)[1].strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            return value
    return ""

def set_key(key, value):
    prefix = key + "="
    for idx, line in enumerate(lines):
        if line.startswith(prefix):
            lines[idx] = prefix + value
            return
    lines.append(prefix + value)

changed = False
if value_of("ANIME") == "1" and value_of("PTBR_SUBS") == "1" and not value_of("TRANSLATION_JOB_TOKEN"):
    set_key("TRANSLATION_JOB_TOKEN", secrets.token_hex(24))
    changed = True
    print("sync-stack: translation job token generated in stack .env", file=sys.stderr)
if value_of("PLAYER") == "1" and value_of("PLAYER_TRANSLATOR_URL") == "http://translator:8080":
    set_key("PLAYER_TRANSLATOR_URL", "http://anideck:8481/api/v1/translator")
    changed = True
    print("sync-stack: migrated PLAYER_TRANSLATOR_URL to AniDeck prefix", file=sys.stderr)
if changed:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
PY
fi
log "synced executor scripts/package + hub/translator/anime/player compose to $STACK_DIR (image target $EXECUTOR_IMAGE)"

# Promotion (Frente C): files the provision generated in its writable work copy
# (.env, rendered events.json, nginx confs, transmission settings) return to the
# real host stack through a sibling container with identity bind of STACK_DIR —
# the same pattern pipeline-restart-hub.sh uses to recreate the hub. Only when
# the hub wired the writable-root interface; otherwise legacy behavior below.
PROMOTED_EVENTS=0
WRITABLE_ROOT="${EXECUTOR_WRITABLE_ROOT:-}"
if [ -n "$WRITABLE_ROOT" ]; then
  if [ -z "${EXECUTOR_WRITABLE_ROOT_HOST:-}" ]; then
    log "EXECUTOR_WRITABLE_ROOT set but EXECUTOR_WRITABLE_ROOT_HOST missing; skipping promotion"
  else
    promo_files=()
    for _f in .env events.json nginx/nginx.generated.conf nginx/nginx.player.conf \
      nginx/nginx.lan.conf nginx/nginx.headless.conf \
      transmission/config/settings.json; do
      if [ -f "$WRITABLE_ROOT/$_f" ]; then
        promo_files+=("$_f")
      fi
    done
    if [ "$STACK_DIR" = "$EXECUTOR_WRITABLE_ROOT_HOST" ]; then
      # Destino E a propria copia gravavel no host (modo local writable-host):
      # os arquivos gerados ja estao la — promocao identitaria, sem sibling
      # (copiar um arquivo sobre ele mesmo so falha).
      log "destino == clone gravavel no host: promocao identitaria (arquivos ja no destino)"
      case " ${promo_files[*]} " in
        *" events.json "*) PROMOTED_EVENTS=1 ;;
      esac
    elif [ "${#promo_files[@]}" -gt 0 ]; then
      if ! "$DOCKER" run --rm -v "$STACK_DIR:$STACK_DIR" \
        -v "$EXECUTOR_WRITABLE_ROOT_HOST:/writable:ro" docker:27-cli sh -c \
        'stack="$0"; for f in "$@"; do mkdir -p "$stack/$(dirname "$f")"; cp "/writable/$f" "$stack/$f"; done' \
        "$STACK_DIR" "${promo_files[@]}"; then
        log "promotion of generated files from writable copy failed"
        exit 1
      fi
      log "promoted generated files from writable copy: ${promo_files[*]}"
      case " ${promo_files[*]} " in
        *" events.json "*) PROMOTED_EVENTS=1 ;;
      esac
    fi
  fi
fi

if [ "$PROMOTED_EVENTS" = 1 ]; then
  log "events.json promoted from writable copy (skipping own render)"
elif [ "$SYNC_MODE" = "explicit" ] || [ "$SYNC_MODE" = "writable-host" ]; then
  log "modo explicito/local sem events.json promovido: recusando renderizar com os flags do anime2 num destino que nao e o dele"
  exit 1
else
  # Translator container name follows the stack instance naming (same rule as
  # setup.sh): NAME_PREFIX from env/.env wins; a recorded empty NAME_PREFIX is
  # kept unprefixed; a named project without a recorded prefix derives
  # `<COMPOSE_PROJECT_NAME>-`.
  _translator_prefix="${NAME_PREFIX:-}"
  _translator_recorded=0
  if [ -f "$STACK_DIR_FS/.env" ] && grep -q '^NAME_PREFIX=' "$STACK_DIR_FS/.env"; then
    _translator_recorded=1
    if [ -z "$_translator_prefix" ]; then
      _translator_prefix="$(sed -n 's/^NAME_PREFIX=//p' "$STACK_DIR_FS/.env" | head -1)"
    fi
  fi
  if [ "$_translator_recorded" != "1" ] && [ -z "$_translator_prefix" ]; then
    _translator_project="${COMPOSE_PROJECT_NAME:-}"
    if [ -z "$_translator_project" ] && [ -f "$STACK_DIR_FS/.env" ]; then
      _translator_project="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$STACK_DIR_FS/.env" | head -1)"
    fi
    if [ -n "$_translator_project" ]; then
      _translator_prefix="${_translator_project}-"
    fi
  fi
  TRANSLATOR_CONTAINER="${_translator_prefix}translator"
  unset _translator_prefix _translator_recorded _translator_project
  render_args="${PIPELINE_STACK_RENDER_ARGS:---stack headless --with translator --with anideck --anime --without sonarr --deploy --pipelines anideck,media-stack,event-hub,anideck-release,liveplay-release,nervature-release,nervature-packages-release,translator-release}"
  case " $render_args " in
    *" --translator-container "*|*" --translator-container="*) ;;
    *) render_args="$render_args --translator-container $TRANSLATOR_CONTAINER" ;;
  esac
  # shellcheck disable=SC2086
  python3 "$src_root/repo/scripts/events-render.py" "$src_root/repo/scripts/events.json" \
    "$STACK_DIR_FS/events.json" $render_args 2>&1 | tail -1 >&2
  log "rendered events.json"
fi

if ! guard_anime_events; then
  exit 1
fi

if ! "$DOCKER" build -t "$EXECUTOR_IMAGE" "$src_root/repo/executor" >/dev/null 2>&1; then
  log "$EXECUTOR_IMAGE image build failed"
  exit 1
fi
log "$EXECUTOR_IMAGE rebuilt (pinned hub-executor:trace-95538a3 untouched)"

if [ "$SYNC_MODE" = "explicit" ] || [ "$SYNC_MODE" = "writable-host" ]; then
  # Contexto local/de teste: o provision ja subiu ESTE stack a partir dos
  # mesmos arquivos do destino — nao ha o que recriar, e o restart-hub padrao
  # miraria o anime2-hub (projeto/poll DNS dele). So conferir a saude do hub
  # DESTE stack via daemon (inspect alcancavel de qualquer rede). O nome vem
  # primeiro do .env gerado na raiz gravavel (zero-config: prefixo/projeto
  # automaticos nao sao inputs), depois dos inputs declarados.
  _hub_ctr=""
  _env_prefix=""
  _env_project=""
  if [ -n "$WRITABLE_ROOT" ] && [ -f "$WRITABLE_ROOT/.env" ]; then
    _env_prefix="$(sed -n 's/^NAME_PREFIX=//p' "$WRITABLE_ROOT/.env" | head -1)"
    _env_project="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$WRITABLE_ROOT/.env" | head -1)"
  fi
  _cands=()
  [ -n "$_env_prefix" ] && _cands+=("${_env_prefix}hub")
  [ -n "${EVENT_HUB_INPUT_NAME_PREFIX:-}" ] && _cands+=("${EVENT_HUB_INPUT_NAME_PREFIX}hub")
  [ -n "$_env_project" ] && _cands+=("${_env_project}-hub-1" "${_env_project}-hub")
  [ -n "${EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME:-}" ] && _cands+=("${EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME}-hub-1")
  for _cand in "${_cands[@]}"; do
    if "$DOCKER" inspect "$_cand" >/dev/null 2>&1; then _hub_ctr="$_cand"; break; fi
  done
  if [ -z "$_hub_ctr" ]; then
    log "modo explicito: container do hub de teste nao encontrado (prefixo/projeto dos inputs)"
    exit 1
  fi
  _hub_ok=0
  for _try in $(seq 1 30); do
    _st="$("$DOCKER" inspect -f '{{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$_hub_ctr" 2>/dev/null || true)"
    case "$_st" in
      "true healthy" | "true ") _hub_ok=1; break ;;
    esac
    sleep 2
  done
  if [ "$_hub_ok" != 1 ]; then
    log "hub de teste $_hub_ctr nao saudavel (ultimo estado: ${_st:-desconhecido})"
    exit 1
  fi
  log "hub de teste $_hub_ctr saudavel (modo explicito/local, sem restart do anime2)"
  exit 0
fi

# Production/environment sync: restart goes through pipeline-restart-hub.sh,
# which requires an immutable EXPECT_IMAGE. Derive it from the stack's HUB_IMAGE
# when the caller did not pass it, and refuse mutable/missing refs before the
# restart (never call the restart script without EXPECT_IMAGE).
EXPECT_IMAGE="${EXPECT_IMAGE:-${HUB_DEPLOY_EXPECT_IMAGE:-${HUB_IMAGE:-}}}"
if [ -z "$EXPECT_IMAGE" ] && [ -f "$STACK_DIR_FS/.env" ]; then
  EXPECT_IMAGE="$(sed -n 's/^HUB_IMAGE=//p' "$STACK_DIR_FS/.env" | head -1 | tr -d '\"'"'"''"'"'')"
fi
if [ -z "$EXPECT_IMAGE" ]; then
  log "EXPECT_IMAGE/HUB_IMAGE ausente: nao reinicio sem ref imutavel esperada (nada tocado)"
  exit 64
fi
if ! ref_guard_is_release_ref "$EXPECT_IMAGE"; then
  log "release-ref-refused: EXPECT_IMAGE='$EXPECT_IMAGE' nao e' imutavel (digest ou tag exata; :local/:latest recusados); nada tocado"
  exit 64
fi
export EXPECT_IMAGE
if [ -z "${HUB_EXPECT_VERSION:-}" ]; then
  case "$EXPECT_IMAGE" in
    *@sha256:*) ;;
    *)
      _tag="$(ref_guard_tag_of "$EXPECT_IMAGE" 2>/dev/null || true)"
      if ref_guard_immutable_tag "$_tag"; then
        HUB_EXPECT_VERSION="${_tag#v}"
      fi
      ;;
  esac
fi
if [ -n "${HUB_EXPECT_VERSION:-}" ]; then
  export HUB_EXPECT_VERSION
fi
# Online config reload: when the hub already runs the expected image (no
# binary change), POST /config/reload applies the rendered events.json and
# pipeline definitions in place. A hub recreate from inside a pipeline step
# kills the hub orchestrating this very run, so the same-image sync must not
# go through the restart path. Any failure (image mismatch, missing token,
# HTTP error, failed section) falls through to the forced restart below.
reload_hub_config() {
  local hub_container expected_id current_id token base cfg body err msg rc
  hub_container="${HUB_CONTAINER_NAME:-${DEPLOY_PROJECT:-anime2}-hub}"
  expected_id="$("$DOCKER" image inspect --format '{{.Id}}' "$EXPECT_IMAGE" 2>/dev/null || true)"
  current_id="$("$DOCKER" inspect --format '{{.Image}}' "$hub_container" 2>/dev/null || true)"
  if [ -z "$expected_id" ] || [ -z "$current_id" ] || [ "$expected_id" != "$current_id" ]; then
    log "config reload: hub $hub_container nao roda EXPECT_IMAGE (imagem difere); usando restart"
    return 1
  fi
  token="$(sed -n 's/^MESH_TOKEN=//p' "$STACK_DIR_FS/.env" 2>/dev/null | head -1 | tr -d '\"'"'"''"'"'')"
  if [ -z "$token" ]; then
    log "config reload: MESH_TOKEN ausente em $STACK_DIR_FS/.env; usando restart"
    return 1
  fi
  base="${HUB_HEALTH_URL:-http://anime2-hub:8095/health}"
  base="${base%/health}"
  base="${base%/}"
  cfg=$(mktemp "${TMP_ROOT%/}/pipeline-sync-reload.XXXXXX") || return 1
  body=$(mktemp "${TMP_ROOT%/}/pipeline-sync-reload-body.XXXXXX") || { rm -f "$cfg"; return 1; }
  err=$(mktemp "${TMP_ROOT%/}/pipeline-sync-reload-err.XXXXXX") || { rm -f "$cfg" "$body"; return 1; }
  chmod 600 "$cfg" 2>/dev/null || true
  printf 'header = "x-mesh-token: %s"\n' "$token" >"$cfg"
  rc=0
  "$CURL" -fsS --max-time 30 -X POST -K "$cfg" "$base/config/reload" >"$body" 2>"$err" || rc=$?
  rm -f "$cfg"
  if [ "$rc" -ne 0 ]; then
    msg=$(head -c 200 "$err" | tr '\n' ' ')
    rm -f "$body" "$err"
    log "config reload: POST $base/config/reload falhou (exit $rc${msg:+: $msg}); usando restart"
    return 1
  fi
  rm -f "$err"
  if ! jq -e 'type == "object" and (((.failed // []) | length) == 0)' "$body" >/dev/null 2>&1; then
    msg=$(jq -c '.failed // .' "$body" 2>/dev/null | head -c 200 || true)
    [ -n "$msg" ] || msg=$(head -c 200 "$body" | tr '\n' ' ')
    rm -f "$body"
    log "config reload: hub recusou/falhou a recarga (${msg:-resposta invalida}); usando restart"
    return 1
  fi
  msg=$(jq -c '{applied, unchanged}' "$body" 2>/dev/null || true)
  rm -f "$body"
  log "config reload: hub recarregou events.json online (${msg:-ok})"
  return 0
}

if reload_hub_config; then
  if ! verify_hub_topics; then
    exit 1
  fi
  exit 0
fi

# Fallback (hub image differs or online reload unavailable/rejected): force
# the hub recreate so the new events.json and topology are loaded on boot.
export HUB_DEPLOY_FORCE_SWAP=1
rc=0
bash "$RESTART_SCRIPT" || rc=$?
if [ "$rc" -ne 0 ]; then
  exit "$rc"
fi
if ! verify_hub_topics; then
  exit 1
fi
exit 0
