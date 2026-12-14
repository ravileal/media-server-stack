#!/usr/bin/env bash
# ============================================================
# e2e-provision.sh — E2E de dominio do provision, ANTES do up.
#
# Os runs reais 21/22 do motor generico do hub nervature morreram em erros de
# dominio DESTE repo: events.json como diretorio vazio criado pelo daemon,
# transmission/config/settings.json ausente num clone limpo, o conf do nginx
# fora da cadeia de renders, vpn/warp.conf faltando para o gluetun. Este E2E
# mora aqui de proposito: numa copia temporaria e descartavel do repo, gera
# os artefatos pre-up do flavor AniDeck/headless pelos MESMOS scripts/render
# que o setup.sh usa, asserta bind-source por bind-source (arquivo vs
# diretorio) e valida `docker compose config -q` — tudo antes de qualquer
# container existir. O nervature segue generico; nada de media-stack la'.
#
# Por que shell e nao o harness .mjs (e2e-tc.mjs/journey-lib): os renders do
# setup ja' sao python/sed orquestrados em shell (setup.sh §5b/§6), e esta
# lane e' pre-up/config-only — nao precisa de Testcontainers, npm nem imagem
# nenhuma para pegar o erro. O que ela reusa do harness e' o desenho de
# isolamento: tempdir proprio, projeto/portas proprios, teardown no finally
# (aqui: trap), recusa de producao.
#
# Uso:
#   bash scripts/e2e-provision.sh                  # config-only (default)
#   E2E_NO_VPN=1 bash scripts/e2e-provision.sh     # sem gluetun/warp (offline)
#   E2E_REAL_UP=1 bash scripts/e2e-provision.sh    # opt-in: up descartavel + saude
#
# Env:
#   E2E_REAL_UP=1            sobe o projeto descartavel depois do config,
#                            espera nginx/hub/anideck (teto nomeado) e derruba
#                            no trap mesmo em falha. Caro: pull/build de
#                            hub/anideck/player/translator — opt-in explicito.
#   E2E_NO_VPN=1             sem vpn-gluetun/netns: nao chama warp-register.py
#                            e o upstream do nginx fica transmission:9091.
#   E2E_PROVISION_SIMULATE_MISSING=<path-relativo>
#                            remove o artefato da copia depois dos renders —
#                            a costura do RED nomeado (teste de contrato).
#   E2E_PROVISION_KEEP=1     derruba os containers mas mantem o temp p/ inspecao.
#   E2E_PROVISION_TMP=<dir>  pai do tempdir (default ${TMPDIR:-/tmp}).
#   ANIME_IMAGE/ANIME_DIR/HUB_IMAGE  repassados ao .env minimo, como no setup.
#
# Ban-list: nunca /opt/stacks, projeto anime2, portas de producao, MEDIA_DIR
# real ou imagens hub-executor:* — tudo em tempdir com projeto pe2e-<id>.
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)

# Guarda do pai do temp: lib unica, a mesma que o teste de contrato consome.
source "$HERE/e2e-provision-guard.sh"

log()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

CHECKS=0
FAILS=0
BINDS=0
ok()   { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

# Recusa de producao: exit 2 ANTES de criar tempdir. Mesma guarda do harness
# (resolveStackDir em journey-lib/env.mjs), estendida ao projeto anime2.
refuse() {
  printf 'RECUSADO: %s — este E2E nunca toca o stack de producao (/opt/stacks, projeto anime2).\n' "$1" >&2
  exit 2
}
case "$ROOT" in
  /opt/stacks|/opt/stacks/*) refuse "checkout em $ROOT" ;;
esac
for _v in COMPOSE_PROJECT_NAME E2E_PROVISION_PROJECT; do
  _val="${!_v:-}"
  case "$_val" in
    *anime2*) refuse "$_v=$_val nomeia o projeto de producao" ;;
  esac
done
for _v in MEDIA_DIR DOWNLOAD_DIR ANIME_DATA HUB_DATA STACK_DIR E2E_PROVISION_STACK_DIR; do
  _val="${!_v:-}"
  case "$_val" in
    /opt/stacks|/opt/stacks/*|*"/anime2"|*"/anime2/"*) refuse "$_v=$_val aponta para o stack de producao" ;;
  esac
done
unset _v _val

E2E_NO_VPN="${E2E_NO_VPN:-0}"
E2E_REAL_UP="${E2E_REAL_UP:-0}"
E2E_PROVISION_KEEP="${E2E_PROVISION_KEEP:-0}"
E2E_PROVISION_SIMULATE_MISSING="${E2E_PROVISION_SIMULATE_MISSING:-}"
case "$E2E_NO_VPN" in 0|1) ;; *) echo "RECUSADO: E2E_NO_VPN='$E2E_NO_VPN' (use 0 ou 1)" >&2; exit 2 ;; esac
case "$E2E_REAL_UP" in 0|1) ;; *) echo "RECUSADO: E2E_REAL_UP='$E2E_REAL_UP' (use 0 ou 1)" >&2; exit 2 ;; esac
if [ -n "$E2E_PROVISION_SIMULATE_MISSING" ]; then
  case "$E2E_PROVISION_SIMULATE_MISSING" in
    /*|*../*|../*|*/..|..) echo "RECUSADO: E2E_PROVISION_SIMULATE_MISSING='$E2E_PROVISION_SIMULATE_MISSING' (path relativo dentro da copia)" >&2; exit 2 ;;
  esac
fi

# Flavor fixado da lane (o dos runs 21/22): AniDeck/headless completo.
STACK_FLAVOR=headless
ANIME_FLAVOR=1
HUB_FLAVOR=1
PTBR_FLAVOR=1
PLAYER_FLAVOR=1
LAN_DOMAIN_LANE="${E2E_PROVISION_LAN_DOMAIN:-e2e.local}"
WHITELIST_LANE="127.0.0.1,::1,172.*"
if [ "$E2E_NO_VPN" = "1" ]; then VPN_FLAVOR=none; else VPN_FLAVOR=gluetun; fi

# Pai do temp: resolvido e canonicalizado ANTES de qualquer mktemp — um pai
# dentro de /opt/stacks (direto, via `..` ou via symlink) e' recusado aqui,
# senao o mktemp escreveria no stack de producao antes de qualquer teardown.
TMP_PARENT_RAW="${E2E_PROVISION_TMP:-${TMPDIR:-/tmp}}"
TMP_PARENT=$(pe2e_canonical_tmp_parent "$TMP_PARENT_RAW")
case "$TMP_PARENT" in
  /) ;;
  */) TMP_PARENT="${TMP_PARENT%/}" ;;
esac
if pe2e_tmp_parent_is_forbidden "$TMP_PARENT"; then
  refuse "pai do temp '$TMP_PARENT_RAW' (resolvido: $TMP_PARENT) dentro de /opt/stacks"
fi

# Disco: esta campanha ja' encheu o host 2x. Cabeçalho honesto + piso nomeado.
for _bin in docker python3 tar; do
  command -v "$_bin" >/dev/null 2>&1 || { echo "FAIL - $_bin nao encontrado no PATH (a lane precisa dele)" >&2; exit 1; }
done
DISK_AVAIL_KB=$(df -P "$TMP_PARENT" 2>/dev/null | awk 'NR==2 {print $4}')
MIN_DISK_KB="${E2E_PROVISION_MIN_DISK_KB:-1048576}"
if [ -z "$DISK_AVAIL_KB" ] || [ "$DISK_AVAIL_KB" -lt "$MIN_DISK_KB" ]; then
  echo "FAIL - disco em $TMP_PARENT com ${DISK_AVAIL_KB:-?} KiB livres (minimo $MIN_DISK_KB KiB): a lane aborta antes de copiar anything" >&2
  exit 1
fi

# Id unico do run: projeto/portas/diretorio proprios, nunca anime2.
RUN_ID="pe2e-$(date +%s)-$$-${RANDOM}"
PROJECT="${E2E_PROVISION_PROJECT:-$RUN_ID}"
case "$PROJECT" in
  pe2e-*) ;;
  *) PROJECT="pe2e-${PROJECT}" ;;
esac
NAME_PREFIX_LANE="${PROJECT}-"

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}
HTTP_PORT=$(free_port)
ALT_PORT=$(free_port)
PLEX_PORT_LANE=$(free_port)
for _p in "$HTTP_PORT" "$ALT_PORT" "$PLEX_PORT_LANE"; do
  case "$_p" in
    80|32400|32560|8096|9091|8481) echo "FAIL - porta de producao sorteada: $_p" >&2; exit 1 ;;
  esac
done
if [ "$HTTP_PORT" = "$ALT_PORT" ] || [ "$HTTP_PORT" = "$PLEX_PORT_LANE" ] || [ "$ALT_PORT" = "$PLEX_PORT_LANE" ]; then
  echo "FAIL - portas repetidas: http=$HTTP_PORT alt=$ALT_PORT plex=$PLEX_PORT_LANE" >&2; exit 1
fi

RUN_DIR=""
STACK_DIR=""
UP_ATTEMPTED=0
COMPOSE_ARGS=()

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  step "teardown ($PROJECT)"
  if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
    log "  consumo do run antes da limpeza: $(du -sh "$RUN_DIR" 2>/dev/null | cut -f1) em $RUN_DIR"
  fi
  if [ "$UP_ATTEMPTED" = "1" ] && [ -n "$STACK_DIR" ] && [ -d "$STACK_DIR" ]; then
    (cd "$STACK_DIR" && docker compose -p "$PROJECT" "${COMPOSE_ARGS[@]}" down -v --remove-orphans) >/dev/null 2>&1 || true
    _vols=$(docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null || true)
    [ -n "$_vols" ] && printf '%s\n' "$_vols" | xargs -r docker volume rm >/dev/null 2>&1 || true
    _left=$(docker ps -a --format '{{.Names}}' --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null | wc -l)
    log "  auditoria pos-down: ${_left:-0} container(s) do projeto $PROJECT"
    if [ "${_left:-0}" != "0" ] && [ "$rc" = "0" ]; then rc=1; fi
  fi
  if [ "$E2E_PROVISION_KEEP" = "1" ]; then
    log "  E2E_PROVISION_KEEP=1 — temp preservado para inspecao: $RUN_DIR"
  elif [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
    case "$RUN_DIR" in
      "$TMP_PARENT"/pe2e-*) rm -rf "$RUN_DIR" ;;
      *) log "  !! recusa apagar $RUN_DIR (fora de $TMP_PARENT/pe2e-*)" ;;
    esac
    if [ -e "$RUN_DIR" ]; then log "  !! SOBROU: $RUN_DIR ainda existe"; [ "$rc" = "0" ] && rc=1
    else log "  ok: temp removido"; fi
  fi
  exit "$rc"
}

RUN_DIR=$(mktemp -d "${TMP_PARENT}/pe2e-run.XXXXXX") || { echo "FAIL - mktemp em $TMP_PARENT/pe2e-run.XXXXXX" >&2; exit 1; }
STACK_DIR="$RUN_DIR/stack"
MEDIA_DIR_LANE="$RUN_DIR/media"
DOWNLOAD_DIR_LANE="$RUN_DIR/downloads"
trap cleanup EXIT
trap 'exit 130' INT TERM

log "== E2E provision (dominio media-stack) em $RUN_DIR"
log "  projeto=$PROJECT flavor=$STACK_FLAVOR vpn=$VPN_FLAVOR portas: nginx=$HTTP_PORT/$ALT_PORT plex=$PLEX_PORT_LANE"
log "  disco livre em $TMP_PARENT: ${DISK_AVAIL_KB} KiB (piso ${MIN_DISK_KB} KiB)"
log "  base: $ROOT (leitura; a copia e' o alvo de toda escrita)"

die() { printf 'FAIL - %s\n' "$1" >&2; exit 1; }

# ---------------------------------------------------------------------------
# A copia limpa: o working tree menos .git e menos tudo que um clone limpo
# nao tem (e' a premissa dos runs 21/22: se um artefato herdado mascarasse a
# ausencia, a lane passaria mentindo). Os renders abaixo recriam cada item.
# ---------------------------------------------------------------------------
step "copia limpa do repo para o temp (sem artefatos gerados)"
mkdir -p "$STACK_DIR" "$MEDIA_DIR_LANE" "$DOWNLOAD_DIR_LANE" || die "mkdir do run em $RUN_DIR"
(cd "$ROOT" && tar -cf - \
    --exclude='./.git' --exclude='./.env' \
    --exclude='./events.json' --exclude='./proxy.json' \
    --exclude='./nginx/nginx.generated.conf' --exclude='./nginx/nginx.player.conf' \
    --exclude='./nginx/nginx.lan.conf' --exclude='./nginx/nginx.headless.conf' \
    --exclude='./transmission/config' --exclude='./vpn' \
    --exclude='./hub-data' --exclude='./anime-data' \
    --exclude='./config' --exclude='./transcode' \
    --exclude='./animes' --exclude='./downloads' \
    --exclude='./sonarr/config' --exclude='./seerr/config' --exclude='./jellyfin/config' \
    --exclude='*/__pycache__' --exclude='./scripts/journey-lib/node_modules' \
    .) | tar -xf - -C "$STACK_DIR" || die "copia do repo para $STACK_DIR"

# ANTES: a copia nasce sem os artefatos — prova de que o verde nao e' herança.
for _clean in events.json proxy.json transmission/config/settings.json nginx/nginx.generated.conf; do
  if [ -e "$STACK_DIR/$_clean" ]; then fail "copia limpa violada: $_clean herdado da arvore (a lane nao provaria ausencia)"
  else ok "copia limpa sem $_clean (antes dos renders)"; fi
done
unset _clean

# Diretorios que o setup.sh cria no passo 7, aqui dentro da copia.
mkdir -p "$STACK_DIR/config" "$STACK_DIR/transcode" "$STACK_DIR/jellyfin/config" \
  "$STACK_DIR/sonarr/config" "$STACK_DIR/seerr/config" "$STACK_DIR/hub-data" \
  "$STACK_DIR/anime-data" "$STACK_DIR/transmission/config" "$RUN_DIR/bootstrap" \
  || die "mkdir dos diretorios do passo 7 na copia"
[ "$VPN_FLAVOR" = "gluetun" ] && mkdir -p "$STACK_DIR/vpn"

# ---------------------------------------------------------------------------
# .env minimo do temp (so' o que a cadeia headless interpola)
# ---------------------------------------------------------------------------
PLAYER_TOKEN_LANE=$(python3 -c 'import secrets; print(secrets.token_hex(24))')
if [ "$VPN_FLAVOR" = "gluetun" ]; then
  TRANSMISSION_URL_LANE="http://vpn:9091/transmission/rpc"
  TRANSMISSION_HOST_LANE="vpn"
  VPN_PROXY_LANE=""
else
  TRANSMISSION_URL_LANE="http://transmission:9091/transmission/rpc"
  TRANSMISSION_HOST_LANE="transmission"
  VPN_PROXY_LANE=""
fi
COMPOSE_FILE_LANE="docker-compose.yml:docker-compose.headless.yml:docker-compose.hub.yml:docker-compose.anime.yml:docker-compose.ffmpeg.yml:docker-compose.translator.yml:docker-compose.player.yml:docker-compose.nginx-conf.yml"
[ "$VPN_FLAVOR" = "gluetun" ] && COMPOSE_FILE_LANE="$COMPOSE_FILE_LANE:docker-compose.vpn-gluetun.yml:docker-compose.vpn-netns.yml"

cat > "$STACK_DIR/.env" <<EOF
PUID=$(id -u)
PGID=$(id -g)
TZ=America/Fortaleza
WHITELIST=$WHITELIST_LANE
MEDIA_DIR=$MEDIA_DIR_LANE
DOWNLOAD_DIR=$DOWNLOAD_DIR_LANE
STACK=$STACK_FLAVOR
ANIME=$ANIME_FLAVOR
HUB=$HUB_FLAVOR
PTBR_SUBS=$PTBR_FLAVOR
PLAYER=$PLAYER_FLAVOR
PLAYER_TOKEN=$PLAYER_TOKEN_LANE
PLAYER_TRANSMISSION_URL=$TRANSMISSION_URL_LANE
NAME_PREFIX=$NAME_PREFIX_LANE
COMPOSE_PROJECT_NAME=$PROJECT
NGINX_HTTP_PORT=$HTTP_PORT
NGINX_ALT_PORT=$ALT_PORT
PLEX_PORT=$PLEX_PORT_LANE
JELLYFIN_HTTP_PORT=$PLEX_PORT_LANE
JELLYFIN_PORT=8096
COMPOSE_FILE=$COMPOSE_FILE_LANE
COMPOSE_PROFILES=ffmpeg-player
ANIME_IMAGE=${ANIME_IMAGE:-anideck-api:local}
ANIME_DIR=${ANIME_DIR:-$HOME/projects/AniDeck}
ANIME_DATA=$STACK_DIR/anime-data
ANIME_INPLACE=1
ANIME_INDEXERS=nyaa,tokyotosho
HUB_IMAGE=${HUB_IMAGE:-ghcr.io/ravileal/nervature:local}
HUB_EXECUTOR_IMAGE=${HUB_EXECUTOR_IMAGE:-hub-executor:local}
HUB_SCRIPTS_DIR=$STACK_DIR/executor/scripts
HUB_DATA=$STACK_DIR/hub-data
HUB_EVENTS=$STACK_DIR/events.json
HUB_PROXY_FILE=$STACK_DIR/proxy.json
HUB_EXECUTOR_NETWORK=${PROJECT}_media_net
HUB_EXECUTOR_BOOTSTRAP_DIR=$RUN_DIR/bootstrap
PROXY_SUBNET=10.99.0.0/24
TRANSMISSION_URL=$TRANSMISSION_URL_LANE
TRANSMISSION_HOST=$TRANSMISSION_HOST_LANE
VPN=$VPN_FLAVOR
VPN_CONF=vpn/warp.conf
VPN_CONF_FILE=/vpn/warp.conf
EOF

# Fileset na MESMA ordem do setup.sh para este flavor (nginx-conf por ultimo
# entre os nao-vpn; vpn-gluetun+netns depois, como no passo da VPN).
COMPOSE_ARGS=(
  -f docker-compose.yml
  -f docker-compose.headless.yml
  -f docker-compose.hub.yml
  -f docker-compose.anime.yml
  -f docker-compose.ffmpeg.yml
  -f docker-compose.translator.yml
  -f docker-compose.player.yml
  -f docker-compose.nginx-conf.yml
)
[ "$VPN_FLAVOR" = "gluetun" ] && COMPOSE_ARGS+=(-f docker-compose.vpn-gluetun.yml -f docker-compose.vpn-netns.yml)

# ---------------------------------------------------------------------------
# Os renders do setup, na copia, com os mesmos scripts e argumentos.
# ---------------------------------------------------------------------------
step "renders pre-up (mesmos scripts do setup.sh)"
cd "$STACK_DIR" || die "cd $STACK_DIR"

# events.json (setup.sh:856): flavor headless + translator + anideck, sem sonarr.
python3 scripts/events-render.py scripts/events.json ./events.json \
  --stack "$STACK_FLAVOR" --with translator --with anideck --anime --without sonarr \
  || die "render de events.json via scripts/events-render.py falhou"

# proxy.json: o hub monta o arquivo mesmo com PROXY=0 (journey-lib/env.mjs) —
# a lane copia incondicionalmente para o bind nunca nascer como diretorio.
rm -rf ./proxy.json
cp scripts/proxy.json ./proxy.json || die "copia de proxy.json de scripts/proxy.json falhou"

# vpn/warp.conf (idempotente no script): gluetun sem ele morre no boot.
if [ "$VPN_FLAVOR" = "gluetun" ]; then
  mkdir -p vpn
  python3 scripts/warp-register.py --out vpn/warp.conf \
    || die "vpn/warp.conf via scripts/warp-register.py falhou (rede p/ Cloudflare? rode com E2E_NO_VPN=1 p/ o modo sem VPN)"
fi

# transmission/config/settings.json (setup §6): template + whitelist.
mkdir -p transmission/config
sed -e "s|__LAN_WHITELIST__|$WHITELIST_LANE|g" -e "s|__VPN_PROXY__|$VPN_PROXY_LANE|g" \
  transmission/settings.template.json > transmission/config/settings.json \
  || die "render de transmission/config/settings.json do template falhou"

# nginx (setup §5b): player -> lan-domain -> headless -> netns. O conf do
# flavor (nginx/nginx.conf) nunca e' editado; so' os intermediarios da copia.
SRC_CONF="nginx/nginx.conf"
if [ "$PLAYER_FLAVOR" = "1" ]; then
  python3 scripts/player-render-conf.py "$SRC_CONF" nginx/nginx.player.conf \
    || die "cadeia nginx: scripts/player-render-conf.py falhou"
  SRC_CONF="nginx/nginx.player.conf"
fi
# SUFIXO VAZIO explicito (espelha o engine): derivar sufixo do projeto
# descartavel pe2e-<id> geraria nomes LAN que o deploy real nunca emite.
LAN_DOMAIN_SUFFIX="" python3 scripts/lan-domain-render.py \
  "$SRC_CONF" nginx/nginx.lan.conf "$LAN_DOMAIN_LANE" \
  || die "cadeia nginx: scripts/lan-domain-render.py falhou (LAN_DOMAIN=$LAN_DOMAIN_LANE)"
SRC_CONF="nginx/nginx.lan.conf"
python3 scripts/headless-render-conf.py "$SRC_CONF" nginx/nginx.headless.conf \
  || die "cadeia nginx: scripts/headless-render-conf.py falhou"
SRC_CONF="nginx/nginx.headless.conf"
if [ "$VPN_FLAVOR" = "gluetun" ]; then
  sed 's|set \$tr_upstream transmission:9091;|set $tr_upstream vpn:9091;|' "$SRC_CONF" > nginx/nginx.generated.conf \
    || die "cadeia nginx: sed do netns (upstream transmission->vpn) falhou"
else
  cp "$SRC_CONF" nginx/nginx.generated.conf || die "cadeia nginx: cp para nginx/nginx.generated.conf falhou"
fi

# Costura do RED: remove um artefato DEPOIS dos renders, so' na copia.
if [ -n "$E2E_PROVISION_SIMULATE_MISSING" ]; then
  rm -rf "$STACK_DIR/$E2E_PROVISION_SIMULATE_MISSING"
  log "  !! artefato removido de proposito (RED): $E2E_PROVISION_SIMULATE_MISSING"
fi

# ---------------------------------------------------------------------------
# DURANTE/DEPOIS dos renders: artefatos nomeados, tipo certo, conteudo.
# ---------------------------------------------------------------------------
step "asserts dos artefatos pre-up"
assert_file() {
  if [ -f "$STACK_DIR/$1" ] && [ ! -d "$STACK_DIR/$1" ]; then ok "arquivo regular: $1"
  else fail "arquivo regular ausente ou diretorio: $STACK_DIR/$1 (esperado arquivo)"; fi
}
assert_dir() {
  if [ -d "$STACK_DIR/$1" ]; then ok "diretorio: $1"
  else fail "diretorio ausente: $STACK_DIR/$1 (esperado diretorio)"; fi
}
for _f in events.json proxy.json transmission/config/settings.json nginx/nginx.generated.conf; do
  assert_file "$_f"
done
[ "$VPN_FLAVOR" = "gluetun" ] && assert_file vpn/warp.conf
for _d in hub-data anime-data transmission/config executor/scripts; do
  assert_dir "$_d"
done
[ "$VPN_FLAVOR" = "gluetun" ] && assert_dir vpn
unset _f _d

if [ -d "$MEDIA_DIR_LANE" ]; then ok "diretorio: MEDIA_DIR=$MEDIA_DIR_LANE"; else fail "diretorio ausente: MEDIA_DIR=$MEDIA_DIR_LANE"; fi
if [ -d "$DOWNLOAD_DIR_LANE" ]; then ok "diretorio: DOWNLOAD_DIR=$DOWNLOAD_DIR_LANE"; else fail "diretorio ausente: DOWNLOAD_DIR=$DOWNLOAD_DIR_LANE"; fi
case "$MEDIA_DIR_LANE" in
  "$RUN_DIR"/*) ok "MEDIA_DIR dentro do temp do run" ;;
  *) fail "MEDIA_DIR fora do temp do run: $MEDIA_DIR_LANE" ;;
esac

# Conteudo: JSON valido de verdade, placeholders fora, cadeia do nginx certa.
if python3 -m json.tool "$STACK_DIR/events.json" >/dev/null 2>&1; then ok "events.json e' JSON valido"
else fail "events.json nao e' JSON valido: $STACK_DIR/events.json"; fi
if python3 -m json.tool "$STACK_DIR/transmission/config/settings.json" >/dev/null 2>&1; then ok "transmission/config/settings.json e' JSON valido"
else fail "transmission/config/settings.json nao e' JSON valido"; fi
_settings_wl=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("rpc-whitelist",""))' "$STACK_DIR/transmission/config/settings.json" 2>/dev/null || true)
if [ "$_settings_wl" = "$WHITELIST_LANE" ]; then ok "settings.json com a whitelist substituida ($WHITELIST_LANE)"
else fail "settings.json rpc-whitelist inesperado: '$_settings_wl' (esperado $WHITELIST_LANE)"; fi
for _ph in __LAN_WHITELIST__ __VPN_PROXY__; do
  if grep -Fq "$_ph" "$STACK_DIR/transmission/config/settings.json"; then fail "placeholder nao substituido em transmission/config/settings.json: $_ph"
  else ok "sem placeholder $_ph no settings.json"; fi
done
unset _ph _settings_wl

if [ "$VPN_FLAVOR" = "gluetun" ]; then
  if grep -Fq 'set $tr_upstream vpn:9091;' "$STACK_DIR/nginx/nginx.generated.conf"; then ok "nginx.generated.conf com upstream vpn:9091 (netns)"
  else fail "nginx/nginx.generated.conf sem 'set \$tr_upstream vpn:9091;'"; fi
  if grep -Fq 'set $tr_upstream transmission:9091;' "$STACK_DIR/nginx/nginx.generated.conf"; then fail "nginx.generated.conf ainda com upstream transmission:9091 em modo netns"
  else ok "nginx.generated.conf sem upstream transmission:9091 (netns)"; fi
  if grep -Eq '^\[Interface\]' "$STACK_DIR/vpn/warp.conf" && grep -Eq '^PrivateKey' "$STACK_DIR/vpn/warp.conf" && grep -Eq '^Endpoint' "$STACK_DIR/vpn/warp.conf"; then
    ok "vpn/warp.conf com [Interface]/PrivateKey/Endpoint"
  else fail "vpn/warp.conf sem a forma WireGuard esperada: $STACK_DIR/vpn/warp.conf"; fi
else
  if grep -Fq 'set $tr_upstream transmission:9091;' "$STACK_DIR/nginx/nginx.generated.conf"; then ok "nginx.generated.conf com upstream transmission:9091 (sem VPN)"
  else fail "nginx/nginx.generated.conf sem 'set \$tr_upstream transmission:9091;'"; fi
fi
_defaults=$(grep -cE '^[[:space:]]*listen[[:space:]]+80[[:space:]]+default_server[[:space:]]*;' "$STACK_DIR/nginx/nginx.generated.conf" || true)
if [ "$_defaults" = "1" ]; then ok "nginx.generated.conf com exatamente 1 default_server (headless)"
else fail "nginx.generated.conf com $_defaults default_server (esperado 1)"; fi
unset _defaults
if grep -Fq "anime.${LAN_DOMAIN_LANE}" "$STACK_DIR/nginx/nginx.generated.conf"; then ok "nginx.generated.conf com nome LAN sem sufixo: anime.${LAN_DOMAIN_LANE}"
else fail "nginx/nginx.generated.conf sem anime.${LAN_DOMAIN_LANE} (sufixo LAN deveria ser vazio)"; fi
if grep -Fq "player.${LAN_DOMAIN_LANE}" "$STACK_DIR/nginx/nginx.generated.conf"; then ok "nginx.generated.conf com nome LAN sem sufixo: player.${LAN_DOMAIN_LANE}"
else fail "nginx/nginx.generated.conf sem player.${LAN_DOMAIN_LANE} (sufixo LAN deveria ser vazio)"; fi
if grep -Fq 'player.localhost' "$STACK_DIR/nginx/nginx.generated.conf"; then ok "nginx.generated.conf com a rota player.localhost (player-render)"
else fail "nginx/nginx.generated.conf sem player.localhost"; fi
if cmp -s "$ROOT/nginx/nginx.conf" "$STACK_DIR/nginx/nginx.conf"; then ok "conf do flavor nginx/nginx.conf intacto (cadeia so' leu)"
else fail "nginx/nginx.conf do flavor foi editado na copia"; fi

# ---------------------------------------------------------------------------
# docker compose config -q + binds do fileset contra a lista pinada.
# ---------------------------------------------------------------------------
step "docker compose config -q (projeto descartavel $PROJECT)"
if docker compose -p "$PROJECT" "${COMPOSE_ARGS[@]}" config -q >"$RUN_DIR/compose-config.log" 2>&1; then
  ok "docker compose config -q exit 0"
else
  fail "docker compose config -q falhou (log: $RUN_DIR/compose-config.log)"
  tail -20 "$RUN_DIR/compose-config.log" >&2
fi

RENDERED="$RUN_DIR/compose-rendered.json"
if docker compose -p "$PROJECT" "${COMPOSE_ARGS[@]}" config --format json >"$RENDERED" 2>"$RUN_DIR/compose-render.err"; then
  # Lista PINADA dos binds do fileset AniDeck (path relativo ao run + tipo +
  # multiplicidade entre services: media x4, downloads x3, o resto x1; com VPN
  # `stack/vpn` soma o 17o bind bruto). Igualdade exata de MULTICONJUNTO
  # (path+tipo): faltando, extra, multiplicidade maior/menor ou tipo errado
  # reprova nomeando o path e esperado x observado (prefixo DIVERGE).
  _binds_out=$(python3 - "$RENDERED" "$RUN_DIR" "$VPN_FLAVOR" <<'PY'
import json, os, sys
from collections import Counter
rendered, run_dir, vpn = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.load(open(rendered))
expected = {
    "bootstrap": ("dir", 1),
    "downloads": ("dir", 3),
    "media": ("dir", 4),
    "stack/anime-data": ("dir", 1),
    "stack/events.json": ("file", 1),
    "stack/hub-data": ("dir", 1),
    "stack/nginx": ("dir", 1),
    "stack/nginx/nginx.generated.conf": ("file", 1),
    "stack/proxy.json": ("file", 1),
    "stack/transmission/config": ("dir", 1),
    "stack/transmission/on-torrent-done.sh": ("file", 1),
}
if vpn == "gluetun":
    expected["stack/vpn"] = ("dir", 1)
exp = Counter()
for rel, (kind, n) in expected.items():
    exp[(rel, kind)] += n
obs = Counter()
raw = 0
for svc, spec in sorted((data.get("services") or {}).items()):
    for vol in spec.get("volumes") or []:
        if vol.get("type") != "bind":
            continue
        src = vol.get("source") or ""
        if not (src == run_dir or src.startswith(run_dir + os.sep)):
            continue  # socket do host etc: fora do run, fora desta lane
        raw += 1
        rel = os.path.relpath(src, run_dir)
        kind = "file" if os.path.isfile(src) else "dir" if os.path.isdir(src) else "missing"
        obs[(rel, kind)] += 1
problems = []
for rel in sorted({r for r, _k in exp} | {r for r, _k in obs}):
    for kind in ("file", "dir", "missing"):
        e = exp.get((rel, kind), 0)
        o = obs.get((rel, kind), 0)
        if e == o:
            continue
        if kind == "missing":
            ek = next((k for r, k in exp if r == rel), "?")
            problems.append(f"DIVERGE faltando {rel} ({ek}) esperado x{exp.get((rel, ek), 0)} observado x0")
        elif e == 0:
            problems.append(f"DIVERGE extra {rel} ({kind}) esperado x0 observado x{o}")
        elif o == 0:
            problems.append(f"DIVERGE faltando {rel} ({kind}) esperado x{e} observado x0")
        elif o > e:
            problems.append(f"DIVERGE multiplicidade maior {rel} ({kind}) esperado x{e} observado x{o}")
        else:
            problems.append(f"DIVERGE multiplicidade menor {rel} ({kind}) esperado x{e} observado x{o}")
print(f"BINDS={raw}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
)
  _brc=$?
else
  _binds_out=""; _brc=1
fi
if [ "$_brc" = "0" ]; then
  BINDS=$(printf '%s\n' "$_binds_out" | sed -n 's/^BINDS=//p')
  ok "binds do fileset == lista pinada (17 com VPN, 16 sem; binds=${BINDS:-0} brutos)"
else
  fail "binds do fileset divergem da lista pinada:"
  printf '%s\n' "$_binds_out" | grep '^DIVERGE' >&2 || true
  [ -s "$RUN_DIR/compose-render.err" ] && tail -5 "$RUN_DIR/compose-render.err" >&2
fi
unset _binds_out _brc RENDERED

# ---------------------------------------------------------------------------
# Opt-in: up real descartavel. Sem a flag a lane para AQUI (config-only).
# ---------------------------------------------------------------------------
if [ "$E2E_REAL_UP" = "1" ]; then
  step "E2E_REAL_UP=1: up descartavel do projeto $PROJECT"
  UP_ATTEMPTED=1
  _up_timeout="${E2E_PROVISION_UP_TIMEOUT:-900}"
  if timeout "$_up_timeout" docker compose -p "$PROJECT" "${COMPOSE_ARGS[@]}" up -d >"$RUN_DIR/up.log" 2>&1; then
    ok "docker compose up -d exit 0 (teto ${_up_timeout}s)"
  else
    fail "docker compose up -d falhou ou estourou o teto de ${_up_timeout}s (log: $RUN_DIR/up.log)"
  fi
  HEALTH_TIMEOUT="${E2E_PROVISION_HEALTH_TIMEOUT:-300}"
  # nginx pelo ingress (Host anime.localhost, como o wait do e2e-tc).
  _deadline=$(( $(date +%s) + HEALTH_TIMEOUT )); _healthy=0
  while [ "$(date +%s)" -lt "$_deadline" ]; do
    if curl -fsS -m 5 -H 'Host: anime.localhost' "http://127.0.0.1:$ALT_PORT/health" >/dev/null 2>&1; then _healthy=1; break; fi
    sleep 5
  done
  if [ "$_healthy" = "1" ]; then ok "saude nginx (Host: anime.localhost em /health, teto ${HEALTH_TIMEOUT}s)"
  else fail "saude nginx nao atingida em ${HEALTH_TIMEOUT}s (http://127.0.0.1:$ALT_PORT/health Host: anime.localhost)"; fi
  for _svc in hub anideck; do
    _deadline=$(( $(date +%s) + HEALTH_TIMEOUT )); _healthy=0
    while [ "$(date +%s)" -lt "$_deadline" ]; do
      _st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${PROJECT}-${_svc}" 2>/dev/null || true)
      if [ "$_st" = "healthy" ]; then _healthy=1; break; fi
      sleep 5
    done
    if [ "$_healthy" = "1" ]; then ok "saude ${_svc} healthy (teto ${HEALTH_TIMEOUT}s)"
    else fail "saude ${_svc} nao atingida em ${HEALTH_TIMEOUT}s (status '${_st:-?}')"; fi
  done
  unset _svc _deadline _healthy _st
else
  log ""
  log "== config-only: E2E_REAL_UP nao setado — nenhum container foi criado."
  log "   O up real e' opt-in explicito: E2E_REAL_UP=1 bash scripts/e2e-provision.sh"
  log "   (sobe o projeto descartavel, espera a saude de nginx/hub/anideck e derruba no trap)."
fi

printf '\nRESULTADO provision-e2e: checks=%s failed=%s binds=%s project=%s modo=%s\n' \
  "$CHECKS" "$FAILS" "$BINDS" "$PROJECT" "$([ "$E2E_REAL_UP" = "1" ] && echo real-up || echo config-only)"
if [ "$FAILS" != "0" ]; then
  exit 1
fi
log "== ok: artefatos pre-up e config validos no temp descartavel =="
exit 0
