#!/usr/bin/env bash
# ============================================================
# e2e-provision.sh — E2E de dominio do provision, ANTES do up.
#
# Os runs reais 21/22 do motor generico do hub nervature morreram em erros de
# dominio DESTE repo: events.json como diretorio vazio criado pelo daemon,
# transmission/config/settings.json ausente num clone limpo, o conf do nginx
# fora da cadeia de renders, vpn/warp.conf faltando para o gluetun. Este E2E
# mora aqui de proposito: numa copia temporaria e descartavel do repo, gera
# os artefatos pre-up do flavor pedido (anideck|plex|jellyfin) pelos MESMOS
# scripts/render que o setup.sh usa, asserta bind-source por bind-source
# (arquivo vs diretorio) e valida `docker compose config -q` — tudo antes de
# qualquer container existir. O fileset, o `--stack` do events e o conf base do
# nginx vem do provision.yaml (o mesmo manifesto que o engine do hub consome):
# esta lane nao tem uma segunda copia dessas decisoes. O nervature segue
# generico; nada de media-stack la'.
#
# Por que shell e nao o harness .mjs (e2e-tc.mjs/journey-lib): os renders do
# setup ja' sao python/sed orquestrados em shell (setup.sh §5b/§6), e esta
# lane e' pre-up/config-only — nao precisa de Testcontainers, npm nem imagem
# nenhuma para pegar o erro. O que ela reusa do harness e' o desenho de
# isolamento: tempdir proprio, projeto/portas proprios, teardown no finally
# (aqui: trap), recusa de producao.
#
# Uso:
#   bash scripts/e2e-provision.sh                       # config-only, flavor anideck
#   E2E_FLAVOR=plex bash scripts/e2e-provision.sh       # config-only, flavor plex
#   E2E_FLAVOR=jellyfin bash scripts/e2e-provision.sh   # config-only, flavor jellyfin
#   E2E_NO_VPN=1 bash scripts/e2e-provision.sh          # sem gluetun/warp (offline)
#   E2E_REAL_UP=1 bash scripts/e2e-provision.sh         # opt-in: up descartavel + saude
#
# Env:
#   E2E_FLAVOR=anideck|plex|jellyfin
#                            perfil da lane (default anideck). Todo dado de flavor
#                            (fileset do compose, --stack do events, conf base do
#                            nginx) vem do provision.yaml — a lane nao redigita
#                            esses valores; um flavor fora da lista e' recusado.
#   E2E_REAL_UP=1            sobe o projeto descartavel depois do config,
#                            espera o health do flavor (teto nomeado) e derruba
#                            no trap mesmo em falha. Caro: pull/build de
#                            hub/anideck/plex/jellyfin — opt-in explicito.
#   E2E_NO_VPN=1             sem vpn-gluetun/netns: nao chama warp-register.py
#                            e o upstream do nginx fica transmission:9091.
#   E2E_WARP_CONF_FIXTURE=<path>
#                            sembra o vpn/warp.conf com o arquivo dado e pula o
#                            registo WARP real (idempotente). Path inexistente
#                            falha nomeadamente antes de qualquer render.
#   E2E_PROVISION_SIMULATE_MISSING=<path-relativo>
#                            remove o artefato da copia depois dos renders —
#                            a costura do RED nomeado (teste de contrato).
#   E2E_PROVISION_KEEP=1     derruba os containers mas mantem o temp p/ inspecao.
#   E2E_PROVISION_TMP=<dir>  pai do tempdir (default ${TMPDIR:-/tmp}).
#   E2E_PROVISION_MEDIA_POOL=<a.b>[,<c.d>]
#                            pools de teste (default: 172.16..172.31, todos dentro
#                            do `172.*` do whitelist do transmission) de onde a
#                            lane aloca a /24 LIVRE da media_net. A lane mede as
#                            subnets ja' ocupadas no host e injeta MEDIA_NET_SUBNET
#                            no .env minimo — o mesmo papel do engine, que aloca
#                            uma /24 por run.
#   HUB_IMAGE                repassado ao .env minimo, como no setup.
#   ANIME_IMAGE/ANIME_DIR    NAO vem do ambiente: o flavor anideck sobe pela
#                            imagem publicada do provision.yaml e o `context` do
#                            build aponta para um diretorio vazio DA COPIA — a
#                            lane nao depende (nem cita) o checkout do host.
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
# Fixture do vpn/warp.conf: semeia o arquivo na copia e o caminho idempotente
# do warp-register o preserva sem chamar a rede. Path invalido falha AQUI,
# antes de qualquer temp/render.
E2E_WARP_CONF_FIXTURE="${E2E_WARP_CONF_FIXTURE:-}"
if [ -n "$E2E_WARP_CONF_FIXTURE" ]; then
  if [ ! -f "$E2E_WARP_CONF_FIXTURE" ]; then
    echo "FAIL - E2E_WARP_CONF_FIXTURE='$E2E_WARP_CONF_FIXTURE' nao existe (esperado path de um arquivo de conf WireGuard)" >&2
    exit 1
  fi
  E2E_WARP_CONF_FIXTURE="$(cd "$(dirname "$E2E_WARP_CONF_FIXTURE")" && pwd)/$(basename "$E2E_WARP_CONF_FIXTURE")"
fi

# Flavor da lane: so' o NOME e' validado aqui (antes de qualquer temp). Os dados
# do perfil vem do provision.yaml, lidos mais abaixo depois do check de bins.
E2E_FLAVOR="${E2E_FLAVOR:-anideck}"
case "$E2E_FLAVOR" in
  anideck|plex|jellyfin) ;;
  *) echo "RECUSADO: E2E_FLAVOR='$E2E_FLAVOR' — use 'anideck', 'plex' ou 'jellyfin'." >&2; exit 2 ;;
esac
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
# ---------------------------------------------------------------------------
# Dados do flavor: o provision.yaml e' a fonte unica (o mesmo arquivo que o
# engine generico do hub consome). A lane NAO redigita fileset/--stack/conf
# base — se o manifesto mudar, esta lane muda junto ou reprova nomeando.
# ---------------------------------------------------------------------------
MANIFEST="$ROOT/provision.yaml"
[ -f "$MANIFEST" ] || { echo "FAIL - manifesto ausente: $MANIFEST (a lane precisa dele p/ o flavor $E2E_FLAVOR)" >&2; exit 1; }
_MANIFEST_OUT=$(python3 - "$MANIFEST" "$E2E_FLAVOR" <<'PY'
import sys, yaml
path, name = sys.argv[1], sys.argv[2]
try:
    spec = yaml.safe_load(open(path, encoding="utf-8")) or {}
except Exception as exc:  # noqa: BLE001 - report, never traceback
    sys.exit(f"manifesto ilegivel em {path}: {exc}")
prof = (spec.get("profiles") or {}).get(name)
if not isinstance(prof, dict):
    sys.exit(f"perfil '{name}' ausente em {path}")
def field(key):
    val = prof.get(key)
    if not isinstance(val, str) or not val:
        sys.exit(f"perfil '{name}': campo '{key}' ausente ou vazio em {path}")
    return val
files = prof.get("compose_files")
if not (isinstance(files, list) and files and all(isinstance(f, str) and f for f in files)):
    sys.exit(f"perfil '{name}': campo 'compose_files' ausente ou vazio em {path}")
print("PROFILE_STACK=" + field("stack_flavor"))
print("PROFILE_NGINX_BASE=" + field("nginx_base"))
print("PROFILE_ANIME=" + ("1" if prof.get("anime") is True else "0"))
print("PROFILE_FILES=" + " ".join(files))
image = prof.get("image")
if image is not None and (not isinstance(image, str) or not image):
    sys.exit(f"perfil '{name}': campo 'image' presente mas vazio em {path}")
print("PROFILE_IMAGE=" + (image or ""))
PY
) || { echo "FAIL - leitura do perfil '$E2E_FLAVOR' em $MANIFEST falhou (motivo acima)" >&2; exit 1; }
STACK_FLAVOR=""; NGINX_BASE=""; PROFILE_ANIME=""; PROFILE_FILES=""; PROFILE_IMAGE=""
while IFS='=' read -r _k _v; do
  case "$_k" in
    PROFILE_STACK) STACK_FLAVOR="$_v" ;;
    PROFILE_NGINX_BASE) NGINX_BASE="$_v" ;;
    PROFILE_ANIME) PROFILE_ANIME="$_v" ;;
    PROFILE_FILES) PROFILE_FILES="$_v" ;;
    PROFILE_IMAGE) PROFILE_IMAGE="$_v" ;;
  esac
done <<< "$_MANIFEST_OUT"
unset _MANIFEST_OUT _k _v
for _need in STACK_FLAVOR NGINX_BASE PROFILE_FILES; do
  [ -n "${!_need}" ] || { echo "FAIL - manifesto: $MANIFEST sem $_need p/ o perfil $E2E_FLAVOR" >&2; exit 1; }
done
unset _need
for _f in $PROFILE_FILES; do
  case "$_f" in
    docker-compose*.yml) ;;
    *) echo "FAIL - compose_files do perfil '$E2E_FLAVOR' com nome inesperado: '$_f'" >&2; exit 1 ;;
  esac
  [ -f "$ROOT/$_f" ] || { echo "FAIL - compose_files do perfil '$E2E_FLAVOR' cita $_f, que nao existe em $ROOT" >&2; exit 1; }
done
unset _f
case "$NGINX_BASE" in
  nginx/*) ;;
  *) echo "FAIL - nginx_base do perfil '$E2E_FLAVOR' fora de nginx/: '$NGINX_BASE'" >&2; exit 1 ;;
esac
[ -f "$ROOT/$NGINX_BASE" ] || { echo "FAIL - nginx_base do perfil '$E2E_FLAVOR' nao existe: $NGINX_BASE" >&2; exit 1; }

# Features do flavor derivadas do manifesto: com anime=true entram o anideck
# como biblioteca e os topicos do anime (e o sonarr sai, como no setup §5b).
# PTBR/PLAYER ficam 0 porque os overlays deles nao estao no fileset declarado.
ANIME_FLAVOR="$PROFILE_ANIME"
HUB_FLAVOR=1
PTBR_FLAVOR=0
PLAYER_FLAVOR=0
if [ "$ANIME_FLAVOR" = "1" ]; then
  EVENTS_EXTRA=(--with anideck --anime --without sonarr)
else
  EVENTS_EXTRA=()
fi

# Image-only: com anime=true o app sobe pela imagem publicada do manifesto,
# nunca do checkout local do AniDeck nem de build de fonte. Sem `image` no
# perfil a lane reprova nomeando antes do temp; com ela, o `context` do build
# e' derivado do compose para provar que o checkout do host nao entra.
ANIME_IMAGE_LANE="$PROFILE_IMAGE"
ANIME_SRC_HOST=""
if [ "$ANIME_FLAVOR" = "1" ]; then
  [ -n "$ANIME_IMAGE_LANE" ] || {
    echo "FAIL - manifesto: perfil '$E2E_FLAVOR' sem o campo 'image' (a lane image-only sobe o app pela imagem publicada, nunca buildando fonte)" >&2
    exit 1
  }
  # Default do context do build lido do PROPRIO compose (fonte unica, sem
  # segunda copia do valor): e' o checkout do host que o render nao pode citar.
  ANIME_SRC_HOST=$(sed -n 's|.*context:[[:space:]]*\${ANIME_DIR:-\(.*\)}.*|\1|p' "$ROOT/docker-compose.anime.yml" 2>/dev/null | head -n 1)
  [ -n "$ANIME_SRC_HOST" ] || {
    echo "FAIL - nao derivei o context default de $ROOT/docker-compose.anime.yml: a lane precisa dele p/ provar que o checkout do host nao entra" >&2
    exit 1
  }
fi

RUN_ID="pe2e-$(date +%s)-$$-${RANDOM}"
PROJECT="${E2E_PROVISION_PROJECT:-$RUN_ID}"
case "$PROJECT" in
  pe2e-*) ;;
  *) PROJECT="pe2e-${PROJECT}" ;;
esac
NAME_PREFIX_LANE="${PROJECT}-"

# ---------------------------------------------------------------------------
# Subnet da media_net: o compose aceita MEDIA_NET_SUBNET (IPAM explicito) e a
# lane injeta uma /24 LIVRE medida no host — papel do engine, que aloca uma /24
# por run. Sem subnet fixa o Docker sorteia um /20 (run 32: 192.168.48.0/20) e o
# whitelist do transmission, gerado com `172.*`, barra o RPC com 403. O assert
# do config resolvido exige EXATAMENTE esta subnet na media_net.
# ---------------------------------------------------------------------------
# Pool de teste: as /16 de 172.16 a 172.31 ficam DENTRO do `172.*` que o
# whitelist do transmission usa (fora disso o RPC seria barrado por desenho) e
# fora do pool automatico do Docker quando livre. Host com as 16 tomadas falha
# nomeando em vez de sortear. Override: E2E_PROVISION_MEDIA_POOL=<a.b>[,<c.d>].
if [ -n "${E2E_PROVISION_MEDIA_POOL:-}" ]; then
  MEDIA_NET_POOLS="${E2E_PROVISION_MEDIA_POOL//,/ }"
else
  MEDIA_NET_POOLS=""
  for _o in $(seq 16 31); do MEDIA_NET_POOLS="$MEDIA_NET_POOLS 172.$_o"; done
fi
for _pool in $MEDIA_NET_POOLS; do
  case "$_pool" in
    172.*) MEDIA_NET_POOL_LABEL="$MEDIA_NET_POOLS" ;;
    *) echo "RECUSADO: E2E_PROVISION_MEDIA_POOL='$_pool' fora de 172.0.0.0/8 — o whitelist do transmission e' '172.*'" >&2; exit 2 ;;
  esac
done
unset _o _pool
# Subnets ja' ocupadas no host: uma /24 que colidisse com outra rede Docker
# passaria no `config` e explodiria no `up` ("Pool overlaps"), entao a escolha
# e' medida, nao sorteada. FAIL-CLOSED: se nao da' para medir (daemon fora,
# permissao, saida nao parseavel) a lane aborta AQUI nomeando a falha — tratar
# como "nenhuma rede ocupada" alocaria uma subnet em uso, que e' o bug.
_NET_IDS=$(docker network ls -q) \
  || { echo "FAIL - alocacao da subnet da media_net: 'docker network ls -q' falhou (sem a lista de redes existentes a /24 seria escolhida as cegas)" >&2; exit 1; }
_USED_SUBNETS_RAW=$(printf '%s\n' "$_NET_IDS" \
  | xargs -r docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}') \
  || { echo "FAIL - alocacao da subnet da media_net: 'docker network inspect' falhou nas redes do host (ids: $(printf '%s ' $_NET_IDS))" >&2; exit 1; }
unset _NET_IDS
_USED_SUBNETS=$(printf '%s\n' "$_USED_SUBNETS_RAW" | tr ' ' '\n' | sed '/^$/d')
unset _USED_SUBNETS_RAW
MEDIA_SUBNET_LANE=$(python3 - "$MEDIA_NET_POOLS" "$_USED_SUBNETS" <<'PY'
import ipaddress, sys
pools = []
for pool in sys.argv[1].split():
    octets = pool.split(".")
    if len(octets) != 2 or not all(o.isdigit() and 0 <= int(o) <= 255 for o in octets):
        sys.exit(f"pool '{pool}' nao e' dois octetos (0-255)")
    pools.append(pool)
used = []
for line in sys.argv[2].splitlines():
    line = line.strip()
    if not line:
        continue
    try:
        used.append(ipaddress.ip_network(line, strict=False))
    except ValueError:
        # fail-closed: uma subnet que nao parseia invalida a medicao inteira
        sys.exit(f"subnet de rede existente nao parseavel: '{line}'")
for pool in pools:
    for host in range(256):
        cand = ipaddress.ip_network(f"{pool}.{host}.0/24")
        if any(cand.overlaps(u) for u in used):
            continue
        print(f"{pool}.{host}.0/24")
        sys.exit(0)
sys.exit(f"nenhuma /24 livre nos pools {sys.argv[1].strip()}")
PY
) || { echo "FAIL - alocacao da subnet de teste nos pools $MEDIA_NET_POOL_LABEL falhou (motivo acima)" >&2; exit 1; }
unset _USED_SUBNETS MEDIA_NET_POOL_LABEL

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}
HTTP_PORT=$(free_port)
ALT_PORT=$(free_port)
MEDIA_PORT_LANE=$(free_port)
for _p in "$HTTP_PORT" "$ALT_PORT" "$MEDIA_PORT_LANE"; do
  case "$_p" in
    80|32400|32560|8096|9091|8481) echo "FAIL - porta de producao sorteada: $_p" >&2; exit 1 ;;
  esac
done
if [ "$HTTP_PORT" = "$ALT_PORT" ] || [ "$HTTP_PORT" = "$MEDIA_PORT_LANE" ] || [ "$ALT_PORT" = "$MEDIA_PORT_LANE" ]; then
  echo "FAIL - portas repetidas: http=$HTTP_PORT alt=$ALT_PORT media=$MEDIA_PORT_LANE" >&2; exit 1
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
log "  projeto=$PROJECT perfil=$E2E_FLAVOR stack=$STACK_FLAVOR vpn=$VPN_FLAVOR portas: nginx=$HTTP_PORT/$ALT_PORT media=$MEDIA_PORT_LANE"
log "  fileset do manifesto: $PROFILE_FILES + docker-compose.nginx-conf.yml$([ "$VPN_FLAVOR" = "gluetun" ] && echo ' + vpn-gluetun/netns')"
log "  nginx_base: $NGINX_BASE"
log "  media_net: $MEDIA_SUBNET_LANE (/24 livre medido no host, injetada como MEDIA_NET_SUBNET)"
log "  imagem do anideck: ${ANIME_IMAGE_LANE:-nenhuma (flavor sem app buildavel; nada de build de fonte)}"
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

# Image-only do anideck: o working tree pode ja' ter um `anime-src/` com
# conteudo (rodada anterior, residuo do operador) e a copia o herdaria. O
# context do build TEM de nascer vazio, entao o alvo dentro da copia e'
# apagado e recriado — somente ele, somente depois de provar que o caminho
# resolvido e' exatamente `<stack da copia>/anime-src`; qualquer outro alvo e'
# recusado nomeadamente em vez de apagado.
if [ "$ANIME_FLAVOR" = "1" ]; then
  ANIME_SRC_COPY="$STACK_DIR/anime-src"
  _src_canon=$(realpath -m "$ANIME_SRC_COPY")
  _stack_canon=$(realpath -m "$STACK_DIR")
  case "$_src_canon" in
    "$_stack_canon"/anime-src) ;;
    *) echo "RECUSADO: context do anideck '$_src_canon' fora da copia validada '$_stack_canon' — nada e' apagado" >&2; exit 2 ;;
  esac
  _anime_resid=$(find "$ANIME_SRC_COPY" -mindepth 1 2>/dev/null | wc -l)
  rm -rf -- "$ANIME_SRC_COPY" || die "remocao do context herdado do anideck: $ANIME_SRC_COPY"
  mkdir -p "$ANIME_SRC_COPY" || die "mkdir do context vazio do anideck na copia"
  _anime_left=$(find "$ANIME_SRC_COPY" -mindepth 1 2>/dev/null | wc -l)
  if [ -d "$ANIME_SRC_COPY" ] && [ "$_anime_left" = "0" ]; then
    ok "context do anideck vazio na copia (residuo: ${_anime_resid} entrada(s) removida(s))"
  else
    fail "context do anideck nao ficou vazio na copia: $ANIME_SRC_COPY (${_anime_left} entrada(s) restante(s))"
  fi
  unset _src_canon _stack_canon _anime_resid _anime_left
fi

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
# Fileset do flavor: base declarada no manifesto, nginx-conf sempre por ultimo
# e os overlays da VPN depois (regra do engine — o manifesto nao declara isso).
COMPOSE_FILES_LANE=()
for _f in $PROFILE_FILES; do COMPOSE_FILES_LANE+=("$_f"); done
COMPOSE_FILES_LANE+=(docker-compose.nginx-conf.yml)
[ "$VPN_FLAVOR" = "gluetun" ] && COMPOSE_FILES_LANE+=(docker-compose.vpn-gluetun.yml docker-compose.vpn-netns.yml)
COMPOSE_ARGS=()
COMPOSE_FILE_LANE=""
for _f in "${COMPOSE_FILES_LANE[@]}"; do
  COMPOSE_ARGS+=(-f "$_f")
  COMPOSE_FILE_LANE="${COMPOSE_FILE_LANE:+$COMPOSE_FILE_LANE:}$_f"
done
unset _f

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
PLEX_PORT=$MEDIA_PORT_LANE
JELLYFIN_HTTP_PORT=$MEDIA_PORT_LANE
JELLYFIN_PORT=8096
COMPOSE_FILE=$COMPOSE_FILE_LANE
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
MEDIA_NET_SUBNET=$MEDIA_SUBNET_LANE
TRANSMISSION_URL=$TRANSMISSION_URL_LANE
TRANSMISSION_HOST=$TRANSMISSION_HOST_LANE
VPN=$VPN_FLAVOR
VPN_CONF=vpn/warp.conf
VPN_CONF_FILE=/vpn/warp.conf
EOF

# Image-only do anideck: a imagem vem do manifesto e o context do build
# aponta para o diretorio vazio ja' recriado acima — nenhum caminho do
# checkout do host entra no .env nem no render, e o `up` sem `--build`
# puxa a imagem publicada.
if [ "$ANIME_FLAVOR" = "1" ]; then
  cat >> "$STACK_DIR/.env" <<EOF
ANIME_IMAGE=$ANIME_IMAGE_LANE
ANIME_DIR=$STACK_DIR/anime-src
EOF
fi

# Fileset do flavor: base declarada no manifesto, nginx-conf sempre por ultimo
# (o COMPOSE_ARGS foi montado acima, na mesma ordem do .env).
# O setup.sh declara o mesmo racional: `-f` substitui a lista default, por isso
# os files sao sempre explicitos e na ordem.

# ---------------------------------------------------------------------------
# Os renders do setup, na copia, com os mesmos scripts e argumentos.
# ---------------------------------------------------------------------------
step "renders pre-up (mesmos scripts do setup.sh)"
cd "$STACK_DIR" || die "cd $STACK_DIR"

# events.json (setup.sh:856): --stack do flavor declarado no manifesto + os
# extras do anime quando o perfil declara anime=true.
python3 scripts/events-render.py scripts/events.json ./events.json \
  --stack "$STACK_FLAVOR" "${EVENTS_EXTRA[@]}" \
  || die "render de events.json via scripts/events-render.py falhou (--stack $STACK_FLAVOR)"

# proxy.json: o hub monta o arquivo mesmo com PROXY=0 (journey-lib/env.mjs) —
# a lane copia incondicionalmente para o bind nunca nascer como diretorio.
rm -rf ./proxy.json
cp scripts/proxy.json ./proxy.json || die "copia de proxy.json de scripts/proxy.json falhou"

# vpn/warp.conf (idempotente no script): gluetun sem ele morre no boot. Com
# E2E_WARP_CONF_FIXTURE o arquivo nasce da fixture (material dummy) e o registo
# real do WARP nao roda — o caminho sem rede e' o que o contrato exercita.
if [ "$VPN_FLAVOR" = "gluetun" ]; then
  mkdir -p vpn
  if [ -n "$E2E_WARP_CONF_FIXTURE" ]; then
    cp "$E2E_WARP_CONF_FIXTURE" vpn/warp.conf \
      || die "copia da fixture $E2E_WARP_CONF_FIXTURE para vpn/warp.conf falhou"
    log "  vpn/warp.conf semeado da fixture ($E2E_WARP_CONF_FIXTURE) — sem chamada de rede"
  fi
  python3 scripts/warp-register.py --out vpn/warp.conf \
    || die "vpn/warp.conf via scripts/warp-register.py falhou (rede p/ Cloudflare? rode com E2E_NO_VPN=1 ou semeie E2E_WARP_CONF_FIXTURE)"
fi

# transmission/config/settings.json (setup §6): template + whitelist.
mkdir -p transmission/config
sed -e "s|__LAN_WHITELIST__|$WHITELIST_LANE|g" -e "s|__VPN_PROXY__|$VPN_PROXY_LANE|g" \
  transmission/settings.template.json > transmission/config/settings.json \
  || die "render de transmission/config/settings.json do template falhou"

# nginx (setup §5b): base do flavor -> lan-domain -> headless (so' no headless)
# -> netns. O conf do flavor (nginx_base do manifesto) nunca e' editado; so' os
# intermediarios da copia. Player/PTBR ficam fora: os overlays deles nao estao
# no fileset declarado no manifesto.
SRC_CONF="$NGINX_BASE"
# SUFIXO VAZIO explicito (espelha o engine): derivar sufixo do projeto
# descartavel pe2e-<id> geraria nomes LAN que o deploy real nunca emite.
LAN_DOMAIN_SUFFIX="" python3 scripts/lan-domain-render.py \
  "$SRC_CONF" nginx/nginx.lan.conf "$LAN_DOMAIN_LANE" \
  || die "cadeia nginx: scripts/lan-domain-render.py falhou (LAN_DOMAIN=$LAN_DOMAIN_LANE, base=$NGINX_BASE)"
SRC_CONF="nginx/nginx.lan.conf"
if [ "$STACK_FLAVOR" = "headless" ]; then
  python3 scripts/headless-render-conf.py "$SRC_CONF" nginx/nginx.headless.conf \
    || die "cadeia nginx: scripts/headless-render-conf.py falhou"
  SRC_CONF="nginx/nginx.headless.conf"
fi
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
for _d in hub-data transmission/config executor/scripts; do
  assert_dir "$_d"
done
[ "$ANIME_FLAVOR" = "1" ] && assert_dir anime-data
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
if [ "$_defaults" = "1" ]; then ok "nginx.generated.conf com exatamente 1 default_server (flavor $E2E_FLAVOR)"
else fail "nginx.generated.conf com $_defaults default_server (esperado 1, flavor $E2E_FLAVOR)"; fi
unset _defaults
# O default_server tem de estar no bloco do media server DESTE flavor: no
# headless o render move o default do bloco do plex para o do anideck (IP:porta
# sem Host nao pode cair num upstream que o flavor nao tem).
case "$STACK_FLAVOR" in
  headless) DEFAULT_SERVER_NAME="anime.localhost"; LAN_SERVER_NAME="anime" ;;
  plex) DEFAULT_SERVER_NAME="plex.localhost"; LAN_SERVER_NAME="plex" ;;
  jellyfin) DEFAULT_SERVER_NAME="jellyfin.localhost"; LAN_SERVER_NAME="jellyfin" ;;
esac
_DEFAULT_BLOCK=$(python3 - "$STACK_DIR/nginx/nginx.generated.conf" <<'PY'
import re, sys
blocks, cur, started = [], {"names": [], "default": False}, False
for line in open(sys.argv[1], encoding="utf-8"):
    if re.match(r"\s*server\s*\{", line):
        if started:
            blocks.append(cur)
        cur, started = {"names": [], "default": False}, True
        continue
    if not started:
        continue
    m = re.match(r"\s*server_name\s+([^;]+);", line)
    if m:
        cur["names"].extend(m.group(1).split())
    if re.match(r"\s*listen\s+.*default_server", line):
        cur["default"] = True
if started:
    blocks.append(cur)
print(" | ".join(" ".join(b["names"]) for b in blocks if b["default"]))
PY
) || _DEFAULT_BLOCK=""
if printf '%s' "$_DEFAULT_BLOCK" | grep -Fq "$DEFAULT_SERVER_NAME"; then
  ok "default_server no bloco do flavor: $DEFAULT_SERVER_NAME"
else fail "default_server fora do bloco $DEFAULT_SERVER_NAME (bloco(s): '${_DEFAULT_BLOCK:-?}')"; fi
unset _DEFAULT_BLOCK
if grep -Fq "${LAN_SERVER_NAME}.${LAN_DOMAIN_LANE}" "$STACK_DIR/nginx/nginx.generated.conf"; then
  ok "nginx.generated.conf com nome LAN sem sufixo: ${LAN_SERVER_NAME}.${LAN_DOMAIN_LANE}"
else fail "nginx/nginx.generated.conf sem ${LAN_SERVER_NAME}.${LAN_DOMAIN_LANE} (sufixo LAN deveria ser vazio)"; fi
# Proveniencia da base: cada conf tem um marcador que o outro nao tem
# (couple.localhost so' existe em nginx.conf; litefin-seerr so' no jellyfin).
if [ "$STACK_FLAVOR" = "jellyfin" ]; then
  OWN_MARK="litefin-seerr"; OTHER_MARK="couple.localhost"
else
  OWN_MARK="couple.localhost"; OTHER_MARK="litefin-seerr"
fi
if grep -Fq "$OWN_MARK" "$STACK_DIR/nginx/nginx.generated.conf"; then ok "conf gerado veio da base do flavor (marcador $OWN_MARK)"
else fail "conf gerado sem o marcador $OWN_MARK (base $NGINX_BASE nao foi a origem?)"; fi
if grep -Fq "$OTHER_MARK" "$STACK_DIR/nginx/nginx.generated.conf"; then fail "conf gerado com marcador de OUTRA base: $OTHER_MARK (esperado flavor $E2E_FLAVOR)"
else ok "conf gerado sem o marcador da outra base ($OTHER_MARK)"; fi
unset OWN_MARK OTHER_MARK
if cmp -s "$ROOT/$NGINX_BASE" "$STACK_DIR/$NGINX_BASE"; then ok "conf do flavor $NGINX_BASE intacto (cadeia so' leu)"
else fail "$NGINX_BASE do flavor foi editado na copia"; fi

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
  # Conjunto EXATO de services resolvidos por flavor, pinado a partir do
  # `docker compose config` do fileset declarado: servico a mais OU a menos
  # reprova nomeando esperado vs observado. Isto e' o que pega o
  # docker-compose.jellyfin.yml somado a base Plex (o jellyfin.yml TROCA a base,
  # como no setup.sh) e qualquer overlay que entre sem contrato.
  case "$E2E_FLAVOR" in
    anideck) _expected_svcs="anideck hub nginx transmission" ;;
    plex) _expected_svcs="hub nginx plex seerr sonarr transmission" ;;
    jellyfin) _expected_svcs="hub jellyfin nginx seerr sonarr transmission" ;;
  esac
  # A VPN habilitada acrescenta o service gluetun (regra do engine: overlay de
  # vpn depois do nginx-conf), entao ele so' entra na lista esperada nesse modo.
  [ "$VPN_FLAVOR" = "gluetun" ] && _expected_svcs="$_expected_svcs vpn"
  _svc_out=$(python3 - "$RENDERED" "$_expected_svcs" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
obs = sorted(data.get("services") or {})
exp = sorted(sys.argv[2].split())
print("OBSERVED=" + " ".join(obs))
print("EXPECTED=" + " ".join(exp))
if obs == exp:
    print("MATCH=1")
else:
    print("MATCH=0")
    extra = [s for s in obs if s not in exp]
    missing = [s for s in exp if s not in obs]
    if extra:
        print("DIVERGE servico a mais: " + " ".join(extra))
    if missing:
        print("DIVERGE servico a menos: " + " ".join(missing))
PY
  ) || _svc_out=""
  _obs_svcs=$(printf '%s\n' "$_svc_out" | sed -n 's/^OBSERVED=//p')
  if printf '%s\n' "$_svc_out" | grep -qx 'MATCH=1'; then
    ok "services do flavor == lista pinada ($_expected_svcs)"
  else
    fail "services do flavor divergem: esperado '$_expected_svcs' observado '${_obs_svcs:-?}'"
    printf '%s\n' "$_svc_out" | grep '^DIVERGE' >&2 || true
    [ -s "$RUN_DIR/compose-render.err" ] && tail -5 "$RUN_DIR/compose-render.err" >&2
  fi
  unset _expected_svcs _svc_out _obs_svcs

  # Subnet da media_net: o `config` resolvido tem de carregar EXATAMENTE a /24
  # que a lane injetou (e nenhuma outra) — e' o que prova que o IPAM le
  # MEDIA_NET_SUBNET em vez de o Docker sortear um /20. Asserção dupla: a subnet
  # esperada presente e o conjunto sem subnet extra/divergente.
  _media_out=$(python3 - "$RENDERED" "$MEDIA_SUBNET_LANE" "$PROJECT" <<'PY'
import json, sys
rendered, want, project = sys.argv[1:4]
data = json.load(open(rendered))
net = (data.get("networks") or {}).get("media_net") or {}
cfg = ((net.get("ipam") or {}).get("config") or [])
subnets = [c.get("subnet") for c in cfg if isinstance(c, dict) and c.get("subnet")]
problems = []
if not subnets:
    problems.append(f"DIVERGE media_net sem subnet no render (esperado {want})")
elif subnets != [want]:
    problems.append(f"DIVERGE media_net subnet esperado {want} observado {' '.join(subnets)}")
name = net.get("name") or ""
if name != f"{project}_media_net":
    problems.append(f"DIVERGE media_net nome esperado {project}_media_net observado {name or '?'}")
print("MEDIA_NET=" + (" ".join(subnets) or "?"))
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
)
  _mrc=$?
  if [ "$_mrc" = "0" ]; then
    ok "media_net com a subnet injetada ($MEDIA_SUBNET_LANE) e sem subnet extra"
  else
    fail "media_net nao carrega a subnet injetada ($MEDIA_SUBNET_LANE):"
    printf '%s\n' "$_media_out" | grep '^DIVERGE' >&2 || true
    [ -s "$RUN_DIR/compose-render.err" ] && tail -5 "$RUN_DIR/compose-render.err" >&2
  fi
  unset _media_out _mrc

  # Image-only: a imagem resolvida do anideck tem de ser EXATAMENTE a do
  # manifesto e o render nao pode citar o checkout do host (nem como context de
  # build). Nos flavors sem app buildavel nao pode existir service anideck.
  _image_out=$(python3 - "$RENDERED" "$ANIME_IMAGE_LANE" "$ANIME_SRC_HOST" "$E2E_FLAVOR" <<'PY'
import json, sys
rendered, want, host, flavor = sys.argv[1:5]
data = json.load(open(rendered))
svc = (data.get("services") or {}).get("anideck")
problems, observed = [], ""
if want:
    if not isinstance(svc, dict):
        problems.append(f"DIVERGE service anideck ausente no flavor {flavor} (o manifesto declara image)")
    else:
        observed = svc.get("image") or ""
        if observed != want:
            problems.append(f"DIVERGE imagem do anideck esperado {want} observado {observed or '?'}")
        ctx = ((svc.get("build") or {}).get("context") or "")
        if host and (ctx == host or ctx.startswith(host.rstrip("/") + "/")):
            problems.append(f"DIVERGE build.context do anideck no checkout do host: {ctx}")
elif isinstance(svc, dict):
    problems.append(f"DIVERGE service anideck no flavor {flavor} sem 'image' no manifesto (a lane nao builda de fonte)")
if host and host in json.dumps(data):
    problems.append(f"DIVERGE render do compose cita o checkout do host: {host}")
print("IMAGE=" + observed)
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
)
  _irc=$?
  if [ "$_irc" = "0" ]; then
    if [ -n "$ANIME_IMAGE_LANE" ]; then
      ok "imagem do anideck == manifesto ($ANIME_IMAGE_LANE) e render sem o checkout do host"
    else
      ok "flavor $E2E_FLAVOR sem service anideck e render sem o checkout do host (image-only)"
    fi
  else
    fail "imagem/checkout do anideck divergem do contrato image-only:"
    printf '%s\n' "$_image_out" | grep '^DIVERGE' >&2 || true
  fi
  unset _image_out _irc

  # Lista PINADA dos binds do fileset DE CADA FLAVOR (path relativo ao run +
  # tipo + multiplicidade entre services, derivada do fileset declarado no
  # provision.yaml; com VPN `stack/vpn` soma 1 bind bruto). Igualdade exata de
  # MULTICONJUNTO (path+tipo): faltando, extra, multiplicidade maior/menor ou
  # tipo errado reprova nomeando o path e esperado x observado (DIVERGE).
  _binds_out=$(python3 - "$RENDERED" "$RUN_DIR" "$VPN_FLAVOR" "$E2E_FLAVOR" <<'PY'
import json, os, sys
from collections import Counter
rendered, run_dir, vpn, flavor = sys.argv[1:5]
data = json.load(open(rendered))
EXPECTED = {
    "anideck": {
        "bootstrap": ("dir", 1),
        "downloads": ("dir", 2),
        "media": ("dir", 2),
        "stack/anime-data": ("dir", 1),
        "stack/events.json": ("file", 1),
        "stack/hub-data": ("dir", 1),
        "stack/nginx": ("dir", 1),
        "stack/nginx/nginx.generated.conf": ("file", 1),
        "stack/proxy.json": ("file", 1),
        "stack/transmission/config": ("dir", 1),
        "stack/transmission/on-torrent-done.sh": ("file", 1),
    },
    "plex": {
        "bootstrap": ("dir", 1),
        "downloads": ("dir", 2),
        "media": ("dir", 2),
        "stack/config": ("dir", 1),
        "stack/events.json": ("file", 1),
        "stack/hub-data": ("dir", 1),
        "stack/nginx": ("dir", 1),
        "stack/nginx/nginx.generated.conf": ("file", 1),
        "stack/proxy.json": ("file", 1),
        "stack/seerr/config": ("dir", 1),
        "stack/sonarr/config": ("dir", 1),
        "stack/transcode": ("dir", 1),
        "stack/transmission/config": ("dir", 1),
    },
    "jellyfin": {
        "bootstrap": ("dir", 1),
        "downloads": ("dir", 2),
        "media": ("dir", 2),
        "stack/events.json": ("file", 1),
        "stack/hub-data": ("dir", 1),
        "stack/jellyfin/config": ("dir", 1),
        "stack/nginx": ("dir", 1),
        "stack/nginx/nginx.generated.conf": ("file", 1),
        "stack/proxy.json": ("file", 1),
        "stack/seerr/config": ("dir", 1),
        "stack/sonarr/config": ("dir", 1),
        "stack/transmission/config": ("dir", 1),
    },
}
if flavor not in EXPECTED:
    print(f"DIVERGE flavor sem lista pinada: {flavor}")
    sys.exit(1)
expected = dict(EXPECTED[flavor])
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
print(f"EXPECTED={sum(exp.values())}")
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
  BINDS_EXPECTED=$(printf '%s\n' "$_binds_out" | sed -n 's/^EXPECTED=//p')
  ok "binds do fileset $E2E_FLAVOR == lista pinada (esperado x$BINDS_EXPECTED, binds=${BINDS:-0} brutos)"
else
  fail "binds do fileset $E2E_FLAVOR divergem da lista pinada:"
  printf '%s\n' "$_binds_out" | grep '^DIVERGE' >&2 || true
  [ -s "$RUN_DIR/compose-render.err" ] && tail -5 "$RUN_DIR/compose-render.err" >&2
fi
unset _binds_out _brc RENDERED BINDS_EXPECTED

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
  # Ingress do flavor: Host do media server + path que ele responde. O nginx
  # do flavor é quem roteia (anideck/jellyfin respondem /health; o plex em
  # /identity).
  case "$E2E_FLAVOR" in
    anideck) _ingress_host="anime.localhost"; _ingress_path="/health"; _health_svcs="hub anideck" ;;
    plex) _ingress_host="plex.localhost"; _ingress_path="/identity"; _health_svcs="hub" ;;
    jellyfin) _ingress_host="jellyfin.localhost"; _ingress_path="/health"; _health_svcs="hub" ;;
  esac
  _deadline=$(( $(date +%s) + HEALTH_TIMEOUT )); _healthy=0
  while [ "$(date +%s)" -lt "$_deadline" ]; do
    if curl -fsS -m 5 -H "Host: $_ingress_host" "http://127.0.0.1:$ALT_PORT$_ingress_path" >/dev/null 2>&1; then _healthy=1; break; fi
    sleep 5
  done
  if [ "$_healthy" = "1" ]; then ok "saude nginx (Host: $_ingress_host em $_ingress_path, teto ${HEALTH_TIMEOUT}s)"
  else fail "saude nginx nao atingida em ${HEALTH_TIMEOUT}s (http://127.0.0.1:$ALT_PORT$_ingress_path Host: $_ingress_host)"; fi
  for _svc in $_health_svcs; do
    _deadline=$(( $(date +%s) + HEALTH_TIMEOUT )); _healthy=0
    while [ "$(date +%s)" -lt "$_deadline" ]; do
      _st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${PROJECT}-${_svc}" 2>/dev/null || true)
      if [ "$_st" = "healthy" ]; then _healthy=1; break; fi
      sleep 5
    done
    if [ "$_healthy" = "1" ]; then ok "saude ${_svc} healthy (teto ${HEALTH_TIMEOUT}s)"
    else fail "saude ${_svc} nao atingida em ${HEALTH_TIMEOUT}s (status '${_st:-?}')"; fi
  done
  # Media server sem healthcheck no compose (plex/jellyfin): porta publicada
  # direto, que é o que o operador toca no primeiro acesso.
  if [ "$E2E_FLAVOR" = "plex" ]; then _media_url="http://127.0.0.1:$MEDIA_PORT_LANE/identity"
  elif [ "$E2E_FLAVOR" = "jellyfin" ]; then _media_url="http://127.0.0.1:$MEDIA_PORT_LANE/health"
  else _media_url=""; fi
  if [ -n "$_media_url" ]; then
    _deadline=$(( $(date +%s) + HEALTH_TIMEOUT )); _healthy=0
    while [ "$(date +%s)" -lt "$_deadline" ]; do
      if curl -fsS -m 5 "$_media_url" >/dev/null 2>&1; then _healthy=1; break; fi
      sleep 5
    done
    if [ "$_healthy" = "1" ]; then ok "saude $E2E_FLAVOR direto na porta ($_media_url, teto ${HEALTH_TIMEOUT}s)"
    else fail "saude $E2E_FLAVOR nao atingida em ${HEALTH_TIMEOUT}s ($_media_url)"; fi
  fi
  unset _svc _deadline _healthy _st _ingress_host _ingress_path _health_svcs _media_url
else
  log ""
  log "== config-only: E2E_REAL_UP nao setado — nenhum container foi criado."
  log "   O up real e' opt-in explicito: E2E_REAL_UP=1 bash scripts/e2e-provision.sh"
  log "   (sobe o projeto descartavel, espera a saude do flavor $E2E_FLAVOR e derruba no trap)."
fi

printf '\nRESULTADO provision-e2e: flavor=%s checks=%s failed=%s binds=%s project=%s modo=%s\n' \
  "$E2E_FLAVOR" "$CHECKS" "$FAILS" "$BINDS" "$PROJECT" "$([ "$E2E_REAL_UP" = "1" ] && echo real-up || echo config-only)"
if [ "$FAILS" != "0" ]; then
  exit 1
fi
log "== ok: artefatos pre-up e config validos no temp descartavel =="
exit 0
