#!/bin/bash
# ============================================================
# pipeline-verify-stack.sh — hub-executor command (pipeline stage)
#
# Verifies the health of the stack at the end of the setup-apply pipeline:
# every expected container must be running and every health/ingress URL must
# answer. Each check prints one clear line (healthy, or FAIL with the reason);
# all checks always run, so a dead service never hides the state of the rest.
#
# Env (never hardcoded; defaults are the anime2 stack):
#   STACK_DIR        (default /opt/stacks/anime2) stack directory on the host
#   DEPLOY_PROJECT   (default anime2) compose project / container prefix
#   PIPELINE_DOCKER  (default docker) docker CLI/stand-in
#   PIPELINE_CURL    (default curl) curl CLI/stand-in
#   VERIFY_CONTAINERS (default "<project>-hub <project>-anideck
#                      <project>-player <project>-translator <project>-nginx
#                      <project>-transmission <project>-anime-db";
#                      empty disables the container checks)
#   VERIFY_HUB_HEALTH_URL      (default http://<project>-hub:8095/health)
#   VERIFY_ANIDECK_HEALTH_URL  (default http://<project>-anideck:8481/health)
#   VERIFY_PLAYER_HEALTH_URL   (default http://<project>-player:8080/api/health)
#   VERIFY_INGRESS_URL         (default http://127.0.0.1:$VERIFY_INGRESS_PORT/)
#   VERIFY_INGRESS_ALT_URL     (default http://127.0.0.1:$VERIFY_INGRESS_ALT_PORT/)
#   VERIFY_INGRESS_PORT        (default 8090) published nginx port (anime2)
#   VERIFY_INGRESS_ALT_PORT    (default 32562) published nginx alt port (anime2)
#   EVENT_HUB_INPUT_STACK       stack flavor from the pipeline inputs
#                               (plex|jellyfin|headless; VERIFY_STACK overrides when
#                               the pipeline input is absent)
#   EVENT_HUB_INPUT_LAN_DOMAIN  LAN suffix from the pipeline inputs
#                               (VERIFY_LAN_DOMAIN likewise; "-" or empty = no LAN host)
#   VERIFY_ACCESS_URL (no default) explicit access URL printed at the end;
#                               set but empty disables the access line
#   VERIFY_TIMEOUT   (default 5) per-attempt curl --max-time, seconds
#   VERIFY_TRIES     (default 3) attempts per URL check
#   VERIFY_DELAY     (default 2) seconds between URL attempts
#   An empty URL variable disables that HTTP check.
#
# Exit codes:
#   0   every configured check healthy
#   1   at least one check failed (each failure is named on its own line)
#   64  nothing configured to verify
# ============================================================
set -euo pipefail

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "verify-stack: $*" >&2; }

DOCKER="${PIPELINE_DOCKER:-docker}"
CURL="${PIPELINE_CURL:-curl}"
STACK_DIR="${STACK_DIR:-/opt/stacks/anime2}"
PROJECT="${DEPLOY_PROJECT:-anime2}"
TIMEOUT="${VERIFY_TIMEOUT:-5}"
TRIES="${VERIFY_TRIES:-3}"
DELAY="${VERIFY_DELAY:-2}"

# ${VAR-default} (not :-) on purpose: an explicitly empty value disables the check.
CONTAINERS="${VERIFY_CONTAINERS-$PROJECT-hub $PROJECT-anideck $PROJECT-player $PROJECT-translator $PROJECT-nginx $PROJECT-transmission $PROJECT-anime-db}"
HUB_URL="${VERIFY_HUB_HEALTH_URL-http://$PROJECT-hub:8095/health}"
ANIDECK_URL="${VERIFY_ANIDECK_HEALTH_URL-http://$PROJECT-anideck:8481/health}"
PLAYER_URL="${VERIFY_PLAYER_HEALTH_URL-http://$PROJECT-player:8080/api/health}"
INGRESS_URL="${VERIFY_INGRESS_URL-http://127.0.0.1:${VERIFY_INGRESS_PORT:-8090}/}"
INGRESS_ALT_URL="${VERIFY_INGRESS_ALT_URL-http://127.0.0.1:${VERIFY_INGRESS_ALT_PORT:-32562}/}"

# Contexto local de teste (Frente G): os inputs COMPOSE_PROJECT_NAME/
# NAME_PREFIX do run declaram o projeto do stack de teste. Nesse caso os
# checks sao so por docker inspect nos containers DELE (nomes via prefixo) e
# nenhuma URL do anime2 e consultada — DNS entre redes nao resolve a partir
# do stage local, e mirar o anime2-hub por engano foi o incidente do run 11.
# Sem esses inputs, tudo abaixo fica exatamente como o legado anime2.
if [ -n "${EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME:-}" ]; then
  PROJECT="$EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME"
  if [ -n "${EVENT_HUB_INPUT_NAME_PREFIX:-}" ]; then
    _pfx="$EVENT_HUB_INPUT_NAME_PREFIX"
    CONTAINERS="${_pfx}hub ${_pfx}anideck ${_pfx}nginx ${_pfx}transmission"
  else
    CONTAINERS="$PROJECT-hub-1 $PROJECT-anideck-1 $PROJECT-nginx-1 $PROJECT-transmission-1"
  fi
  HUB_URL=""
  ANIDECK_URL=""
  PLAYER_URL=""
  INGRESS_URL=""
  INGRESS_ALT_URL=""
  _verify_local=1
fi

# Zero-config (Frente H): sem input de projeto, o nome gerado pelo provision
# esta' no .env da raiz gravavel (COMPOSE_PROJECT_NAME=media-stack-<sufixo>).
# Nesse caso o projeto/prefixo — e as portas resolvidas — vem DELE, nunca dos
# valores fixos do anime2 (8090/32562). O ingress e' conferido pela porta
# resolvida via gateway da rede do stage (porta publicada e do host).
if [ -z "${_verify_local:-}" ] && [ -n "${EXECUTOR_WRITABLE_ROOT:-}" ] && [ -f "$EXECUTOR_WRITABLE_ROOT/.env" ]; then
  _zc_project="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$EXECUTOR_WRITABLE_ROOT/.env" | head -1)"
  case "$_zc_project" in
    media-stack-*)
      PROJECT="$_zc_project"
      _pfx="$(sed -n 's/^NAME_PREFIX=//p' "$EXECUTOR_WRITABLE_ROOT/.env" | head -1)"
      if [ -n "$_pfx" ]; then
        CONTAINERS="${_pfx}hub ${_pfx}anideck ${_pfx}nginx ${_pfx}transmission"
      else
        CONTAINERS="$PROJECT-hub-1 $PROJECT-anideck-1 $PROJECT-nginx-1 $PROJECT-transmission-1"
      fi
      HUB_URL=""
      ANIDECK_URL=""
      PLAYER_URL=""
      INGRESS_URL=""
      INGRESS_ALT_URL=""
      _verify_local=1
      ;;
  esac
fi

# Portas resolvidas propagadas (Frente H): em contexto local, o ingress e'
# conferido nas portas que o provision gravou no .env (sondadas em runtime),
# alcancaveis pelo gateway padrao da rede do stage. Sem .env/porta/gateway,
# os checks de URL ficam desligados como na Frente G.
if [ -n "${_verify_local:-}" ] && [ -n "${EXECUTOR_WRITABLE_ROOT:-}" ] && [ -f "$EXECUTOR_WRITABLE_ROOT/.env" ]; then
  _gw=""
  if command -v ip >/dev/null 2>&1; then
    _gw="$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')"
  fi
  if [ -z "$_gw" ] && [ -r /proc/net/route ]; then
    # A imagem do executor nao tem iproute2 (verify exit 127 no run 14):
    # gateway padrao em /proc/net/route (hex little-endian, campo 3).
    _gwh="$(awk '$2 == "00000000" && $3 != "00000000" {print $3; exit}' /proc/net/route)"
    if [ -n "$_gwh" ]; then
      _gw="$((0x${_gwh:6:2})).$((0x${_gwh:4:2})).$((0x${_gwh:2:2})).$((0x${_gwh:0:2}))"
    fi
  fi
  _p1="$(sed -n 's/^NGINX_HTTP_PORT=//p' "$EXECUTOR_WRITABLE_ROOT/.env" | head -1)"
  _p2="$(sed -n 's/^NGINX_ALT_PORT=//p' "$EXECUTOR_WRITABLE_ROOT/.env" | head -1)"
  if [ -n "$_gw" ] && [ -n "$_p1" ]; then INGRESS_URL="http://${_gw}:${_p1}/"; fi
  if [ -n "$_gw" ] && [ -n "$_p2" ]; then INGRESS_ALT_URL="http://${_gw}:${_p2}/"; fi
fi

# Access link inputs (pipeline stage env wins over the VERIFY_* overrides).
ACCESS_STACK="${EVENT_HUB_INPUT_STACK:-${VERIFY_STACK:-}}"
ACCESS_LAN_DOMAIN="${EVENT_HUB_INPUT_LAN_DOMAIN:-${VERIFY_LAN_DOMAIN:-}}"
if [ "$ACCESS_LAN_DOMAIN" = "-" ]; then
  ACCESS_LAN_DOMAIN=""
fi

CHECKS=0
FAILURES=0

service_of() { # <container> -> service name without the project prefix
  case "$1" in
    "$PROJECT"-*) printf '%s\n' "${1#"$PROJECT"-}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

check_container() { # <container>
  local container="$1" svc running
  svc=$(service_of "$container")
  CHECKS=$((CHECKS + 1))
  if ! running=$("$DOCKER" inspect --format '{{.State.Running}}' "$container" 2>/dev/null); then
    log "$svc: FAIL (container $container not found or docker unavailable)"
    FAILURES=$((FAILURES + 1))
    return
  fi
  if [ "$running" = "true" ]; then
    log "$svc: healthy (container $container running, stack $STACK_DIR)"
  else
    log "$svc: FAIL (container $container not running: ${running:-empty})"
    FAILURES=$((FAILURES + 1))
  fi
}

check_url() { # <name> <url>
  local name="$1" url="$2" attempt=1
  [ -n "$url" ] || return 0
  CHECKS=$((CHECKS + 1))
  while [ "$attempt" -le "$TRIES" ]; do
    if "$CURL" -fsS --max-time "$TIMEOUT" "$url" >/dev/null 2>&1; then
      log "$name: healthy ($url)"
      return 0
    fi
    if [ "$attempt" -lt "$TRIES" ] && [ "$DELAY" != "0" ]; then
      sleep "$DELAY"
    fi
    attempt=$((attempt + 1))
  done
  log "$name: FAIL (no healthy answer from $url after $TRIES attempt(s), timeout ${TIMEOUT}s)"
  FAILURES=$((FAILURES + 1))
}

print_access_url() {
  # Final user-facing link to the selected interface. Hostnames come from the
  # repo nginx confs (plex/jellyfin/anime server_name blocks; lan-domain-render
  # adds <label><stack-suffix>.<LAN_DOMAIN>), so no new hostname is hardcoded:
  # only the label each existing flavor already serves. Without a LAN domain
  # (or for an unknown flavor) the ingress URL is the link — its default_server
  # is exactly the selected flavor's UI in every rendered conf.
  local url label suffix port
  if [ "${VERIFY_ACCESS_URL+x}" = "x" ]; then
    url="$VERIFY_ACCESS_URL"
  else
    case "$ACCESS_STACK" in
      plex) label="plex" ;;
      jellyfin) label="jellyfin" ;;
      headless) label="anime" ;; # AniDeck: the anime server block upstream
      *) label="" ;;
    esac
    if [ -n "$label" ] && [ -n "$ACCESS_LAN_DOMAIN" ]; then
      suffix="${PROJECT%-}"
      suffix="${suffix##*[!0-9]}"
      port="${VERIFY_INGRESS_PORT:-8090}"
      url="http://${label}${suffix}.$(printf '%s' "$ACCESS_LAN_DOMAIN" | tr 'A-Z' 'a-z')"
      if [ "$port" != "80" ]; then
        url="${url}:${port}"
      fi
      url="${url}/"
    else
      url="$INGRESS_URL"
    fi
  fi
  if [ -n "$url" ]; then
    log "Acesso: $url"
  fi
  return 0
}

for _container in $CONTAINERS; do
  check_container "$_container"
done

check_url hub "$HUB_URL"
check_url anideck "$ANIDECK_URL"
check_url player "$PLAYER_URL"
check_url ingress "$INGRESS_URL"
check_url ingress-alt "$INGRESS_ALT_URL"

print_access_url

if [ "$CHECKS" -eq 0 ]; then
  log "nothing to verify (no containers and no URLs configured)"
  exit 64
fi
if [ "$FAILURES" -gt 0 ]; then
  log "FAILED ($FAILURES of $CHECKS checks failed, stack $STACK_DIR)"
  exit 1
fi
log "OK (all $CHECKS checks healthy, stack $STACK_DIR)"
exit 0
