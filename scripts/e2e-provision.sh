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
#   E2E_REAL_UP=1 bash scripts/e2e-provision.sh         # up descartavel + saude + teardown
#   E2E_REAL_UP=1 E2E_DOWNLOAD=1 bash scripts/e2e-provision.sh  # + cena DL-01..13 (download real no temp)
#   E2E_FLAVOR=anideck bash scripts/ci-local.sh provision  # GATE: real-up anideck por padrao
#
# Env:
#   E2E_FLAVOR=anideck|plex|jellyfin
#                            perfil da lane (default anideck). Todo dado de flavor
#                            (fileset do compose, --stack do events, conf base do
#                            nginx) vem do provision.yaml — a lane nao redigita
#                            esses valores; um flavor fora da lista e' recusado.
#   E2E_REAL_UP=1            sobe o projeto descartavel depois do config, mede o
#                            disco pre-up, espera a saude nomeada de CADA servico
#                            (hub/anideck/transmission via nginx, vpn pelo health)
#                            com deadline por servico e derruba/asserta no teardown
#                            mesmo em falha. No `ci-local.sh provision` o flavor
#                            anideck roda com E2E_REAL_UP=1 por padrao; plex e
#                            jellyfin ficam opt-in por E2E_REAL_UP=1 (custo de
#                            imagem). Caro: pull de imagens.
#   E2E_DOWNLOAD=1             cena real de download apos a saude do real-up (exige
#                            E2E_REAL_UP=1 no mesmo run e o flavor anideck; recusas
#                            nomeadas antes de qualquer temp): pedido explicito via
#                            POST /api/v1/queue de DENTRO do container anideck,
#                            polling do torrent no Transmission do projeto ate 100%
#                            + importacao, afirmando DL-01..13 no output. O download
#                            real so' existe dentro do temp descartavel da lane.
#   E2E_DOWNLOAD_SERIES_ID=<id>
#                            serie do pedido; sem ela a cena descobre via
#                            GET /api/v1/series a serie com o episodio-alvo sem
#                            arquivo (nada de serie inventada se nao houver).
#   E2E_DOWNLOAD_SEASON=<n>  default 3.  E2E_DOWNLOAD_EPISODE=<n> default 2.
#                            A cena em si e' o driver Node
#                            scripts/e2e-download-scene.mjs, invocado apos a
#                            saude; a lane soma checks/fails do RESULTADO dele.
#   E2E_DOWNLOAD_TIMEOUT_SECONDS=<s>
#                            teto operacional da cena ate importar (default 900 =
#                            15 min; timeout nomeia torrent e ultimo progresso).
#   E2E_DOWNLOAD_POLL_SECONDS=<s>
#                            intervalo do polling (default 30, teto 60).
#   E2E_PROVISION_UP_MIN_DISK_KB=<KiB>
#                            piso de disco livre medido ANTES do `up` no
#                            filesystem do temp/workdir (default 10485760 =
#                            10 GiB). Abaixo disso aborta nomeado sem criar
#                            container.
#   E2E_PROVISION_HEALTH_TIMEOUT=<s>
#                            deadline por servico na espera de saude (default 180;
#                            aceita 1..180 com zeros a esquerda normalizados,
#                            acima de 180 e' recusado exit 2 sem comparar o
#                            valor bruto gigante em aritmetica do shell).
#   E2E_KEEP=1               escapa explicitamente o teardown: NAO derruba o
#                            projeto no trap, preserva o temp e loga o comando de
#                            down manual. Default 0 (teardown + asserts de zero
#                            containers e portas livres sempre).
#   E2E_NO_VPN=1             sem vpn-gluetun/netns: nao chama warp-register.py
#                            e o upstream do nginx fica transmission:9091.
#   E2E_WARP_CONF_FIXTURE=<path>
#                            sembra o vpn/warp.conf com o arquivo dado e pula o
#                            registo WARP real (idempotente). Path inexistente
#                            falha nomeadamente antes de qualquer render.
#   E2E_VPN_MOCK=1           modo gated: gera chaves WireGuard efemeras do
#                            perfil mockado (scripts/wg-mock-gen.py no temp,
#                            0700/0600, segredo nunca em log) e declara
#                            VPN_MOCK/VPN_CONF/WG_MOCK_DIR no disparo; o diretorio
#                            de chaves e' destruido com assercao no teardown.
#                            Default 0: caminho WARP real intocado.
#   E2E_PROVISION_SIMULATE_MISSING=<path-relativo>
#                            remove o artefato da copia depois dos renders —
#                            a costura do RED nomeado (teste de contrato).
#   E2E_PROVISION_KEEP=1     derruba os containers mas mantem o temp p/ inspecao.
#   E2E_PROVISION_TMP=<dir>  pai do tempdir (default ${TMPDIR:-/tmp}).
#   E2E_PROVISION_MEDIA_POOL=<a.b>[,<c.d>]
#                            pools primarios de teste (default: 172.16..172.31,
#                            todos dentro do `172.*` do whitelist do transmission)
#                            de onde a lane aloca a /24 LIVRE da media_net;
#                            esgotados, cai para o primeiro /16 livre de
#                            10.0.0.0/8. A lane mede as subnets ja' ocupadas no
#                            host e injeta MEDIA_NET_SUBNET no .env minimo — o
#                            mesmo papel do engine, que aloca uma subnet por run.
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
E2E_KEEP="${E2E_KEEP:-0}"
E2E_PROVISION_KEEP="${E2E_PROVISION_KEEP:-0}"
E2E_PROVISION_SIMULATE_MISSING="${E2E_PROVISION_SIMULATE_MISSING:-}"
case "$E2E_NO_VPN" in 0|1) ;; *) echo "RECUSADO: E2E_NO_VPN='$E2E_NO_VPN' (use 0 ou 1)" >&2; exit 2 ;; esac
case "$E2E_REAL_UP" in 0|1) ;; *) echo "RECUSADO: E2E_REAL_UP='$E2E_REAL_UP' (use 0 ou 1)" >&2; exit 2 ;; esac
case "$E2E_KEEP" in 0|1) ;; *) echo "RECUSADO: E2E_KEEP='$E2E_KEEP' (use 0 ou 1)" >&2; exit 2 ;; esac
UP_MIN_DISK_KB="${E2E_PROVISION_UP_MIN_DISK_KB:-10485760}"
case "$UP_MIN_DISK_KB" in ''|*[!0-9]*) echo "RECUSADO: E2E_PROVISION_UP_MIN_DISK_KB='$UP_MIN_DISK_KB' (use inteiro em KiB)" >&2; exit 2 ;; esac
HEALTH_TIMEOUT_RAW="${E2E_PROVISION_HEALTH_TIMEOUT:-180}"
case "$HEALTH_TIMEOUT_RAW" in ''|*[!0-9]*) echo "RECUSADO: E2E_PROVISION_HEALTH_TIMEOUT='$HEALTH_TIMEOUT_RAW' (use inteiro entre 1 e 180 segundos)" >&2; exit 2 ;; esac
# Normaliza zeros a esquerda ANTES de qualquer comparacao numerica: um valor
# gigante nao pode estourar o limite inteiro do Bash em `[ ... -gt 180 ]` e
# escapar da recusa. Depois do strip, >3 digitos reprova por tamanho; so'
# valores com ate 3 digitos (<=999) chegam ao `-gt 180`, sem overflow.
if [[ "$HEALTH_TIMEOUT_RAW" =~ ^0*(.*)$ ]]; then
  HEALTH_TIMEOUT_NORM="${BASH_REMATCH[1]}"
else
  HEALTH_TIMEOUT_NORM="$HEALTH_TIMEOUT_RAW"
fi
[ -n "$HEALTH_TIMEOUT_NORM" ] || HEALTH_TIMEOUT_NORM=0
if [ "$HEALTH_TIMEOUT_NORM" = "0" ] || [ "${#HEALTH_TIMEOUT_NORM}" -gt 3 ] || [ "$HEALTH_TIMEOUT_NORM" -gt 180 ]; then
  echo "RECUSADO: E2E_PROVISION_HEALTH_TIMEOUT='$HEALTH_TIMEOUT_RAW' acima do teto de 180s (use 1..180)" >&2
  exit 2
fi
HEALTH_TIMEOUT="$HEALTH_TIMEOUT_NORM"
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

# E2E_DOWNLOAD=1 (opt-in da cena DL-01..13): so' com o real-up do MESMO run e so'
# no flavor anideck — recusas nomeadas AQUI, antes de temp/container/rede. Os
# defaults da cena sao configuraveis por env (serie por override ou descoberta,
# season 3, episodio 2, teto 900 s, poll 30 s); valor invalido recusa nomeando.
E2E_DOWNLOAD="${E2E_DOWNLOAD:-0}"
case "$E2E_DOWNLOAD" in 0|1) ;; *) echo "RECUSADO: E2E_DOWNLOAD='$E2E_DOWNLOAD' (use 0 ou 1)" >&2; exit 2 ;; esac
if [ "$E2E_DOWNLOAD" = "1" ]; then
  if [ "$E2E_REAL_UP" != "1" ]; then
    echo "RECUSADO: E2E_DOWNLOAD=1 exige E2E_REAL_UP=1 no mesmo run (a cena dirige o stack real-up dentro do container anideck; sem ele nao ha o que dirigir)" >&2
    exit 2
  fi
  if [ "$E2E_FLAVOR" != "anideck" ]; then
    echo "RECUSADO: E2E_DOWNLOAD=1 fora do flavor anideck — a cena DL-01..13 e' do fluxo de anime (E2E_FLAVOR=$E2E_FLAVOR)" >&2
    exit 2
  fi
fi
# Inteiro positivo com teto por tamanho antes de aritmetica (o padrao do teto de
# saude): zeros a esquerda normalizam; mais digitos que o maximo reprova por
# tamanho sem comparar numero gigante no shell.
dl_validate_bounded_int() { # <var> <valor> <min> <max> <rotulo>
  local _name="$1" _val="$2" _min="$3" _max="$4" _label="$5"
  case "$_val" in
    ''|*[!0-9]*)
      echo "RECUSADO: $_name='$_val' invalido ($_label: use inteiro entre $_min e $_max)" >&2; exit 2 ;;
  esac
  while [ "${#_val}" -gt 1 ] && [ "${_val#0}" != "$_val" ]; do _val="${_val#0}"; done
  if [ "${#_val}" -gt "${#_max}" ] || [ "$_val" -lt "$_min" ] || [ "$_val" -gt "$_max" ]; then
    echo "RECUSADO: $_name='$_val' fora do intervalo $_min..$_max ($_label)" >&2; exit 2
  fi
  DL_INT_VALUE="$_val"
}
E2E_DOWNLOAD_SERIES_ID="${E2E_DOWNLOAD_SERIES_ID:-}"
E2E_DOWNLOAD_SEASON="${E2E_DOWNLOAD_SEASON:-3}"
E2E_DOWNLOAD_EPISODE="${E2E_DOWNLOAD_EPISODE:-2}"
E2E_DOWNLOAD_TIMEOUT_SECONDS="${E2E_DOWNLOAD_TIMEOUT_SECONDS:-900}"
E2E_DOWNLOAD_POLL_SECONDS="${E2E_DOWNLOAD_POLL_SECONDS:-30}"
DL_INT_VALUE=""
if [ "$E2E_DOWNLOAD" = "1" ]; then
  if [ -n "$E2E_DOWNLOAD_SERIES_ID" ]; then
    dl_validate_bounded_int E2E_DOWNLOAD_SERIES_ID "$E2E_DOWNLOAD_SERIES_ID" 1 999999999 "override explicito da serie"
    E2E_DOWNLOAD_SERIES_ID="$DL_INT_VALUE"
  fi
  dl_validate_bounded_int E2E_DOWNLOAD_SEASON "$E2E_DOWNLOAD_SEASON" 1 99 "temporada do episodio-alvo"
  E2E_DOWNLOAD_SEASON="$DL_INT_VALUE"
  dl_validate_bounded_int E2E_DOWNLOAD_EPISODE "$E2E_DOWNLOAD_EPISODE" 1 9999 "episodio-alvo"
  E2E_DOWNLOAD_EPISODE="$DL_INT_VALUE"
  dl_validate_bounded_int E2E_DOWNLOAD_TIMEOUT_SECONDS "$E2E_DOWNLOAD_TIMEOUT_SECONDS" 1 86400 "teto operacional da cena"
  E2E_DOWNLOAD_TIMEOUT_SECONDS="$DL_INT_VALUE"
  dl_validate_bounded_int E2E_DOWNLOAD_POLL_SECONDS "$E2E_DOWNLOAD_POLL_SECONDS" 1 60 "polling do torrent (<=60s)"
  E2E_DOWNLOAD_POLL_SECONDS="$DL_INT_VALUE"
fi
# E2E_PROVISIONER=1 (modo gated da rodada completa): a stack efemera vem do
# ENGINE (setup-apply do hub) em vez do up local; exige a cena do mesmo run.
E2E_PROVISIONER="${E2E_PROVISIONER:-0}"
case "$E2E_PROVISIONER" in 0|1) ;; *) echo "RECUSADO: E2E_PROVISIONER='$E2E_PROVISIONER' (use 0 ou 1)" >&2; exit 2 ;; esac
# E2E_DOWNLOAD_SCENE=0: gate-only no modo gated (provisiona, normaliza, afirma
# a saude via nginx e derruba SEM invocar o driver da cena). Default 1.
E2E_DOWNLOAD_SCENE="${E2E_DOWNLOAD_SCENE:-1}"
case "$E2E_DOWNLOAD_SCENE" in 0|1) ;; *) echo "RECUSADO: E2E_DOWNLOAD_SCENE='$E2E_DOWNLOAD_SCENE' (use 0 ou 1)" >&2; exit 2 ;; esac
E2E_PROVISIONER_TIMEOUT_SECONDS="${E2E_PROVISIONER_TIMEOUT_SECONDS:-900}"
if [ "$E2E_PROVISIONER" = "1" ]; then
  if [ "$E2E_DOWNLOAD" != "1" ]; then
    echo "RECUSADO: E2E_PROVISIONER=1 exige E2E_DOWNLOAD=1 (o modo provisioner e' o caminho da cena completa no engine)" >&2; exit 2
  fi
  if [ "$E2E_REAL_UP" != "1" ]; then
    echo "RECUSADO: E2E_PROVISIONER=1 exige E2E_REAL_UP=1 no mesmo run" >&2; exit 2
  fi
  dl_validate_bounded_int E2E_PROVISIONER_TIMEOUT_SECONDS "$E2E_PROVISIONER_TIMEOUT_SECONDS" 1 86400 "teto do provisionamento (disparo+poll)"
  E2E_PROVISIONER_TIMEOUT_SECONDS="$DL_INT_VALUE"
fi
unset DL_INT_VALUE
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
for _bin in docker python3 tar curl; do
  command -v "$_bin" >/dev/null 2>&1 || { echo "FAIL - $_bin nao encontrado no PATH (a lane precisa dele)" >&2; exit 1; }
done
# A cena de download e' dirigida pelo driver Node: sem node o modo nem comeca.
if [ "$E2E_DOWNLOAD" = "1" ]; then
  command -v node >/dev/null 2>&1 || { echo "FAIL - node nao encontrado no PATH (o driver scripts/e2e-download-scene.mjs precisa dele)" >&2; exit 1; }
fi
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
import re, sys, yaml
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
if image:
    if not image.strip() == image or any(c.isspace() for c in image):
        sys.exit(f"perfil '{name}': imagem de producao '{image}' invalida (espaco)")
    # PIN DE PRODUCAO: digest @sha256:... ou tag exata de versao X.Y.Z/vX.Y.Z.
    # Nada de :latest/:local/alias mutavel no provision de producao.
    if image.endswith(":latest") or image.endswith(":local"):
        sys.exit(
            f"perfil '{name}': imagem de producao '{image}' e' mutavel (:latest/:local proibidos); "
            "pine uma versao exata X.Y.Z ou digest @sha256:"
        )
    if "@sha256:" in image:
        repo, _, digest = image.partition("@sha256:")
        if not repo or not re.fullmatch(r"[0-9a-f]{64}", digest):
            sys.exit(f"perfil '{name}': digest @sha256 invalido em '{image}'")
    else:
        last = image.rsplit("/", 1)[-1]
        if ":" not in last:
            sys.exit(
                f"perfil '{name}': imagem de producao '{image}' sem tag/digest (mutavel); "
                "pine versao exata X.Y.Z ou digest @sha256:"
            )
        tag = last.rsplit(":", 1)[1]
        if not re.fullmatch(r"v?[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?", tag):
            sys.exit(
                f"perfil '{name}': imagem de producao '{image}' nao e' pin imutavel "
                "(use versao exata X.Y.Z ou digest @sha256:)"
            )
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
# DL-11: na cena de download a lane configura o modo canonico copiado/renomeado
# (ANIME_INPLACE=0 no env minimo do temp); fora dela o default historico da lane.
ANIME_INPLACE_LANE=1
[ "$E2E_DOWNLOAD" = "1" ] && ANIME_INPLACE_LANE=0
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
# lane injeta uma subnet LIVRE medida no host — papel do engine, que aloca uma
# subnet por run. Sem subnet fixa o Docker sorteia um /20 (run 32:
# 192.168.48.0/20) e o whitelist do transmission, gerado com `172.*`, barra o
# RPC com 403. O assert do config resolvido exige EXATAMENTE esta subnet na
# media_net.
# ---------------------------------------------------------------------------
# Pool primario de teste: as /16 de 172.16 a 172.31 ficam DENTRO do `172.*`
# que o whitelist do transmission usa (fora disso o RPC seria barrado por
# desenho) e fora do pool automatico do Docker quando livre. Esgotadas as /24
# (host onde cada rede Docker ocupa um /16 inteiro), a lane cai para o primeiro
# /16 livre de 10.0.0.0/8 sem overlap com qualquer rede existente (/20, /24
# contam como ocupadas). Exaustao dos dois pools falha nomeando antes do up.
# Override do pool primario: E2E_PROVISION_MEDIA_POOL=<a.b>[,<c.d>].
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
for second in range(256):
    cand = ipaddress.ip_network(f"10.{second}.0.0/16")
    if any(cand.overlaps(u) for u in used):
        continue
    print(f"10.{second}.0.0/16")
    sys.exit(0)
sys.exit(f"nenhuma /24 livre nos pools {sys.argv[1].strip()} nem /16 livre em 10.0.0.0/8")
PY
) || { echo "FAIL - alocacao da subnet de teste nos pools $MEDIA_NET_POOL_LABEL e no fallback 10.0.0.0/8 falhou (motivo acima)" >&2; exit 1; }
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
TEARDOWN_DONE=0
PROV_ACTIVE=0
PROV_WS=""
PROV_RUN_ID=""
EXPECTED_SVCS=""
COMPOSE_ARGS=()

# Teardown unico (trap e caminho normal): down --remove-orphans -v, auditoria
# positiva/negativa de zero containers do projeto e portas alocadas livres.
WG_MOCK_DESTROYED=""
# Destruicao das chaves efemeras do mock com assercao: roda no teardown do
# provisioner e no finally da limpeza (antes do rm do temp). Com E2E_KEEP=1
# o escape preserva tudo de proposito — inclusive as chaves, por conta do operador.
destroy_wg_mock_keys() {
  [ "${E2E_VPN_MOCK:-0}" = "1" ] || return 0
  [ -n "${WG_MOCK_DIR_LANE:-}" ] || return 0
  [ "$WG_MOCK_DESTROYED" = "1" ] && return 0
  if [ ! -e "$WG_MOCK_DIR_LANE" ]; then
    ok "teardown wg-mock: diretorio de chaves ja ausente ($WG_MOCK_DIR_LANE)"
    WG_MOCK_DESTROYED=1
    return 0
  fi
  rm -rf "$WG_MOCK_DIR_LANE" 2>/dev/null || true
  if [ ! -e "$WG_MOCK_DIR_LANE" ]; then
    ok "teardown wg-mock: chaves efemeras destruidas ($WG_MOCK_DIR_LANE removido)"
    WG_MOCK_DESTROYED=1
  else
    fail "teardown wg-mock: diretorio de chaves ainda existe: $WG_MOCK_DIR_LANE"
  fi
}

# E2E_KEEP=1 escapa explicitamente o teardown (nao derruba nada e preserva o
# temp), logando o comando de down manual — inspecao fica por conta do operador.
teardown_project() {
  [ "$TEARDOWN_DONE" = "1" ] && return 0
  if [ "$UP_ATTEMPTED" != "1" ] || [ -z "$STACK_DIR" ] || [ ! -d "$STACK_DIR" ]; then
    TEARDOWN_DONE=1
    return 0
  fi
  if [ "$E2E_KEEP" = "1" ]; then
    if [ "$PROV_ACTIVE" = "1" ]; then
      log "  E2E_KEEP=1 — teardown pulado explicitamente: projeto $PROJECT (provisioner) e temp $RUN_DIR preservados"
      log "  para derrubar depois: remova os containers de $PROJECT, a rede ${PROJECT}_media_net e o workspace $PROV_WS"
    else
      log "  E2E_KEEP=1 — teardown pulado explicitamente: projeto $PROJECT e temp $RUN_DIR preservados"
      log "  para derrubar depois: (cd $STACK_DIR && docker compose -p $PROJECT down -v --remove-orphans)"
    fi
    TEARDOWN_DONE=1
    return 0
  fi
  if [ "$PROV_ACTIVE" = "1" ]; then
    # Modo provisioner: a stack mora no workspace do engine. Evidencia sai
    # do workspace ANTES de remover; containers/rede por nome do projeto,
    # workspace por caminho resolvido do host (utilitario se dono exceder).
    for _f in dl-result.json prov-run.json prov-trigger.json; do
      [ -f "$PROV_WS/$_f" ] && cp "$PROV_WS/$_f" "$RUN_DIR/$_f" 2>/dev/null || true
    done
    unset _f
    destroy_wg_mock_keys || true
    docker ps -aq --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker network rm "${PROJECT}_media_net" >/dev/null 2>&1 || true
    rm -rf "$PROV_WS" 2>/dev/null || true
    if [ -e "$PROV_WS" ]; then
      docker run --rm -v "$(dirname "$PROV_WS"):/runs" --entrypoint rm docker:27-cli -rf "/runs/$(basename "$PROV_WS")" >/dev/null 2>&1 || true
    fi
    if [ ! -e "$PROV_WS" ]; then
      ok "teardown provisioner: workspace removido e evidencia copiada (projeto $PROJECT)"
    else
      fail "teardown provisioner: workspace $PROV_WS ainda existe"
    fi
  elif (cd "$STACK_DIR" && timeout 120 docker compose -p "$PROJECT" "${COMPOSE_ARGS[@]}" down -v --remove-orphans) >"$RUN_DIR/teardown.log" 2>&1; then
    ok "teardown: docker compose down -v --remove-orphans exit 0"
  else
    fail "teardown: docker compose down -v --remove-orphans falhou (log: $RUN_DIR/teardown.log)"
    [ -s "$RUN_DIR/teardown.log" ] && tail -20 "$RUN_DIR/teardown.log" >&2
  fi
  # Rede paralela do mock: o compose down local ja a remove quando ela esta'
  # no fileset; no gated a remocao e' manual por nome (a lane so removia a
  # media_net — gap das G1-G3). Guardada pelo interruptor: com mock desligado
  # o caminho real nem cita a rede.
  if [ "${E2E_VPN_MOCK:-0}" = "1" ]; then
    docker network rm "${PROJECT}_wgmock_net" >/dev/null 2>&1 || true
    _wgnet_left=$(docker network ls --filter "name=${PROJECT}_wgmock_net" -q 2>/dev/null | wc -l)
    if [ "${_wgnet_left:-0}" = "0" ]; then
      ok "teardown wg-mock: rede ${PROJECT}_wgmock_net ausente (zero)"
    else
      fail "teardown wg-mock: rede ${PROJECT}_wgmock_net ainda existe"
    fi
    unset _wgnet_left
  fi
  _vols=$(docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null || true)
  [ -n "$_vols" ] && printf '%s\n' "$_vols" | xargs -r docker volume rm >/dev/null 2>&1 || true
  unset _vols
  _left=$(docker ps -a --format '{{.Names}}' --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null | wc -l)
  if [ "${_left:-0}" = "0" ]; then
    ok "teardown: zero containers do projeto $PROJECT"
  else
    fail "teardown: ${_left:-?} container(s) sobraram do projeto $PROJECT"
    docker ps -a --format '{{.Names}} {{.Status}}' --filter "label=com.docker.compose.project=$PROJECT" >&2 2>/dev/null || true
  fi
  _busy_ports=""
  for _p in "$HTTP_PORT" "$ALT_PORT" "$MEDIA_PORT_LANE"; do
    if ! python3 -c 'import socket,sys; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.close()' "$_p" 2>/dev/null; then
      _busy_ports="$_busy_ports $_p"
    fi
  done
  if [ -z "$_busy_ports" ]; then
    ok "teardown: portas alocadas livres ($HTTP_PORT/$ALT_PORT/$MEDIA_PORT_LANE)"
  else
    fail "teardown: portas ainda ocupadas:$_busy_ports (projeto $PROJECT)"
  fi
  unset _left _busy_ports _p
  TEARDOWN_DONE=1
  return 0
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
    log "  consumo do run antes da limpeza: $(du -sh "$RUN_DIR" 2>/dev/null | cut -f1) em $RUN_DIR"
  fi
  if [ "$TEARDOWN_DONE" != "1" ]; then
    step "teardown ($PROJECT)"
    teardown_project || true
    if [ "$TEARDOWN_DONE" = "1" ] && [ "$E2E_KEEP" != "1" ] && [ "$FAILS" != "0" ] && [ "$rc" = "0" ]; then
      rc=1
    fi
  fi
  if [ "$E2E_PROVISION_KEEP" = "1" ] || [ "$E2E_KEEP" = "1" ]; then
    log "  E2E_KEEP/E2E_PROVISION_KEEP ativo — temp preservado para inspecao: $RUN_DIR"
  elif [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
    destroy_wg_mock_keys || true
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
WG_MOCK_DIR_LANE="$RUN_DIR/wg-mock"
trap cleanup EXIT
trap 'exit 130' INT TERM

log "== E2E provision (dominio media-stack) em $RUN_DIR"
log "  projeto=$PROJECT perfil=$E2E_FLAVOR stack=$STACK_FLAVOR vpn=$VPN_FLAVOR portas: nginx=$HTTP_PORT/$ALT_PORT media=$MEDIA_PORT_LANE"
log "  fileset do manifesto: $PROFILE_FILES + docker-compose.nginx-conf.yml$([ "$VPN_FLAVOR" = "gluetun" ] && echo ' + vpn-gluetun/netns')"
log "  nginx_base: $NGINX_BASE"
log "  media_net: $MEDIA_SUBNET_LANE (subnet livre medida no host, injetada como MEDIA_NET_SUBNET)"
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
# hub-data/backups nasce pre-criado e gravavel: o hub roda como root no
# container (sem `user:` no compose) e o `--backup-dir /data/backups` faria o
# proprio hub criar o diretorio root-owned — com o runner uid 1001 o rm -rf do
# teardown nao conseguiria apagar o temp (visto na 1a execucao real do gate:
# two backup files root-owned sobraram e o exit virou 1 depois do verde).
mkdir -p "$STACK_DIR/config" "$STACK_DIR/transcode" "$STACK_DIR/jellyfin/config" \
  "$STACK_DIR/sonarr/config" "$STACK_DIR/seerr/config" "$STACK_DIR/hub-data" \
  "$STACK_DIR/hub-data/backups" \
  "$STACK_DIR/anime-data" "$STACK_DIR/transmission/config" "$RUN_DIR/bootstrap" \
  || die "mkdir dos diretorios do passo 7 na copia"
chmod 0777 "$STACK_DIR/hub-data/backups" || die "chmod do hub-data/backups na copia"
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
ANIME_INPLACE=$ANIME_INPLACE_LANE
ANIME_INDEXERS=nyaa,tokyotosho
HUB_IMAGE=${HUB_IMAGE:-ghcr.io/ravileal/nervature@sha256:aea280f9fbf03ca418ba3843266edf6a22db6faf42f4730b2721e6783f8211d7}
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
  EXPECTED_SVCS="$_expected_svcs"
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

  # Subnet da media_net: o `config` resolvido tem de carregar EXATAMENTE a
  # subnet que a lane injetou (e nenhuma outra) — e' o que prova que o IPAM le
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

  # DL-10/DL-11 no render (so' na cena, flavor anideck): PLAYER=0 da lane tem de
  # chegar ao tracker como PLAYER_ENABLED=0 e o modo canonico tem de ser
  # ANIME_INPLACE=0 — afirmacao dupla (presente certo, errado ausente) sobre o
  # config resolvido, antes de qualquer container.
  if [ "$E2E_DOWNLOAD" = "1" ] && [ "$ANIME_FLAVOR" = "1" ]; then
    _dl_env_out=$(python3 - "$RENDERED" "$PLAYER_FLAVOR" "$ANIME_INPLACE_LANE" <<'PY'
import json, sys
rendered, want_player, want_inplace = sys.argv[1:4]
data = json.load(open(rendered))
svc = (data.get("services") or {}).get("anideck") or {}
env = svc.get("environment") or {}
def get(key):
    if isinstance(env, dict):
        return str(env.get(key, ""))
    for item in env:
        if isinstance(item, str) and item.startswith(key + "="):
            return item.split("=", 1)[1]
    return ""
pe, ai = get("PLAYER_ENABLED"), get("ANIME_INPLACE")
print(f"PLAYER_ENABLED={pe}")
print(f"ANIME_INPLACE={ai}")
problems = []
if pe != want_player:
    problems.append(f"DIVERGE DL-10 PLAYER_ENABLED esperado {want_player} observado {pe or '?'}")
if ai != want_inplace:
    problems.append(f"DIVERGE DL-11 ANIME_INPLACE esperado {want_inplace} observado {ai or '?'}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
    )
    _dlrc=$?
    if [ "$_dlrc" = "0" ]; then
      ok "DL-10/DL-11 render: PLAYER_ENABLED=$PLAYER_FLAVOR e ANIME_INPLACE=$ANIME_INPLACE_LANE no tracker"
    else
      fail "DL-10/DL-11 render diverge do modo canonico:"
      printf '%s\n' "$_dl_env_out" | grep '^DIVERGE' >&2 || true
    fi
    unset _dl_env_out _dlrc
  fi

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
# Saude nomeada por servico: cada sonda tem deadline proprio (HEALTH_TIMEOUT,
# default 180s) e, em timeout/falha, nomeia o servico e imprime a cauda do log
# dele no stderr da lane — o conserto pode ser no nervature, mas o alarme tem
# de tocar aqui nomeando o servico.
# ---------------------------------------------------------------------------
tail_service_logs() { # <service>
  local svc="$1"
  local cname="${PROJECT}-${svc}"
  printf -- '--- cauda do log de %s (%s) ---\n' "$svc" "$cname" >&2
  docker logs --tail 60 "$cname" 2>&1 | tail -60 >&2 || true
  printf -- '--- fim da cauda do log de %s ---\n' "$svc" >&2
}

wait_docker_health() { # <service> <label>
  local svc="$1" label="$2" deadline=$(( $(date +%s) + HEALTH_TIMEOUT )) st=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${PROJECT}-${svc}" 2>/dev/null || true)
    if [ "$st" = "healthy" ]; then
      ok "saude ${svc}: ${label} healthy (teto ${HEALTH_TIMEOUT}s)"
      return 0
    fi
    sleep 2
  done
  fail "saude ${svc}: ${label} nao ficou healthy em ${HEALTH_TIMEOUT}s (ultimo status '${st:-?}')"
  tail_service_logs "$svc"
  return 1
}

# Normalizacao v2 (diagnostico profundo runs 44-50 + samplers D1-D5): a quebra
# correlaciona com (re)criacao precoce de endpoint na rede efemera; o restart
# que curou foi o do ANIDECK apos o assentamento. Desenho: esperar vpn healthy
# (se existir; ausente = satisfeito nomeado) + anideck healthy por probe interno
# E IP do anideck identico em duas sondas separadas por >=10s, tudo dentro do
# teto HEALTH_TIMEOUT; entao UM restart do anideck, nova espera do healthy
# interno, e o gate de saude via nginx uma vez. Sem assentamento no teto, o
# restart executa assim mesmo uma vez e o gate afirma (FAIL nomeado se nao
# abrir) — sem loop, sem bypass, sem relaxar o 200.
normalize_stack_endpoint() {
  [ "$E2E_FLAVOR" = "anideck" ] || return 0
  local _deadline=$(( $(date +%s) + HEALTH_TIMEOUT )) _probe="" _vpn="" _ip1="" _ip2="" _stable=0 _hc=""
  while [ "$(date +%s)" -lt "$_deadline" ]; do
    _probe=$(docker exec "${PROJECT}-anideck" node -e 'fetch("http://127.0.0.1:8481/health").then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))' 2>/dev/null && echo ok || true)
    if docker inspect -f '{{.Name}}' "${PROJECT}-vpn" >/dev/null 2>&1; then
      _hc=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}nohc{{end}}' "${PROJECT}-vpn" 2>/dev/null || echo "?")
      _vpn="$_hc"
    else
      _vpn="ausente"
    fi
    _ip2=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "${PROJECT}-anideck" 2>/dev/null | tr -d ' \n')
    if [ "$_probe" = "ok" ] && { [ "$_vpn" = "healthy" ] || [ "$_vpn" = "ausente" ]; }; then
      if [ -n "$_ip1" ] && [ "$_ip2" = "$_ip1" ]; then _stable=1; break; fi
      _ip1="$_ip2"
    else
      _ip1=""
    fi
    sleep 10
  done
  log "  normalizacao: assentamento vpn=${_vpn} anideck_probe=${_probe:-nao-ok} ip_estavel=${_stable} ip=${_ip2:-?}"
  if docker restart "${PROJECT}-anideck" >/dev/null 2>&1; then
    log "  normalizacao: restart unico do anideck aplicado apos o assentamento"
  else
    log "  normalizacao: restart do anideck nao confirmou; o gate de saude via nginx afirma em seguida"
  fi
  _probe=""
  while [ "$(date +%s)" -lt "$_deadline" ]; do
    _probe=$(docker exec "${PROJECT}-anideck" node -e 'fetch("http://127.0.0.1:8481/health").then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))' 2>/dev/null && echo ok || true)
    [ "$_probe" = "ok" ] && break
    sleep 2
  done
  log "  normalizacao: anideck pos-restart=${_probe:-nao-ok} (precondicao, fora da assercao de saude)"
  unset _deadline _probe _vpn _ip1 _ip2 _stable _hc
}

# E2E_VPN_MOCK=1 (gated): gera as chaves efemeras do perfil mockado no temp
# (dir 0700, arquivos 0600, so prefixo de chave publica no log) e expoe o
# diretorio p/ os inputs do disparo. Falha aqui aborta antes de disparar.
wg_mock_prepare() {
  python3 "$ROOT/scripts/wg-mock-gen.py" --dir "$WG_MOCK_DIR_LANE" \
    || { fail "DL-00 wg-mock: geracao das chaves efemeras falhou (openssl/scripts/wg-mock-gen.py) — disparo abortado sem mock"; return 1; }
  ok "DL-00 wg-mock: chaves efemeras geradas no temp (segredo fora do log; destruidas no teardown)"
}

# Modo provisioner (E2E_PROVISIONER=1): dispara o setup-apply EFEMERO no
# engine do hub local, espera o terminal por poll, le o .env do workspace
# resolvido do host e expoe PROJECT/ports p/ o fluxo comum (normalizacao,
# gate, driver com RUN_DIR=workspace, teardown explicito). Token so' no
# header, lido do arquivo do operador — nunca em URL/log/argumento visivel.
prov_trigger_and_poll() {
  local _payload="$RUN_DIR/prov-payload.json" _resp="$RUN_DIR/prov-trigger.json" _tok="" _deadline=0 _st="" _mock_arg=""
  if [ "${E2E_VPN_MOCK:-0}" = "1" ]; then
    wg_mock_prepare || return 1
    _mock_arg="$WG_MOCK_DIR_LANE"
  fi
  python3 -c 'import json,sys; cfg=open(sys.argv[1]).read(); inp={"MEDIA_DIR":sys.argv[2],"STACK":"anideck","PLAYER":"0"}; inp.update({"ANIME_IMAGE":sys.argv[4]} if len(sys.argv)>4 and sys.argv[4] else {}); inp.update({"VPN_MOCK":"1","VPN_CONF":sys.argv[5]+"/peer.conf","WG_MOCK_DIR":sys.argv[5],"EXTRA_COMPOSE_FILES":"docker-compose.vpn-mock.yml"} if len(sys.argv)>5 and sys.argv[5] else {}); json.dump({"namespace":"media-stack","config":cfg,"pipeline":"setup-apply","input":{"inputs":inp}}, open(sys.argv[3],"w"))' "${E2E_PROVISION_MANIFEST:-$ROOT/nerv.json}" "$MEDIA_DIR_LANE" "$_payload" "${E2E_ANIME_IMAGE:-}" "$_mock_arg" \
    || { fail "DL-00 provisioner: nao montei o payload do disparo (python3/nerv.json)"; return 1; }
  _tok=$(cat "${NERV_TOKEN_FILE:-$HOME/.config/event-hub/mesh-token}" 2>/dev/null || true)
  if [ -z "$_tok" ]; then
    fail "DL-00 provisioner: token do hub nao legivel (arquivo padrao ou NERV_TOKEN_FILE)"
    return 1
  fi
  step "E2E_PROVISIONER=1: disparo setup-apply no hub (engine)"
  if ! curl -s -m 30 -X POST "${NERV_HUB_URL:-http://127.0.0.1:8097}/nerv/run" -H 'Content-Type: application/json' -H "x-mesh-token: $_tok" --data-binary @"$_payload" -o "$_resp" 2>/dev/null; then
    fail "DL-00 provisioner: disparo POST /nerv/run falhou (hub 8097 fora do ar?)"
    return 1
  fi
  PROV_RUN_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("run_id",""))' "$_resp" 2>/dev/null || true)
  if [ -z "$PROV_RUN_ID" ]; then
    fail "DL-00 provisioner: resposta do disparo sem run_id: $(head -c 200 "$_resp" 2>/dev/null)"
    return 1
  fi
  ok "DL-00 provisioner: setup-apply disparado run_id=$PROV_RUN_ID (poll ate terminal, teto ${E2E_PROVISIONER_TIMEOUT_SECONDS}s)"
  _deadline=$(( $(date +%s) + E2E_PROVISIONER_TIMEOUT_SECONDS ))
  while [ "$(date +%s)" -lt "$_deadline" ]; do
    curl -s -m 15 "${NERV_HUB_URL:-http://127.0.0.1:8097}/pipeline-runs/$PROV_RUN_ID" -o "$RUN_DIR/prov-run.json" 2>/dev/null || true
    _st=$(python3 -c 'import json,sys; print((json.load(open(sys.argv[1])).get("run") or {}).get("status","?"))' "$RUN_DIR/prov-run.json" 2>/dev/null || echo "?")
    case "$_st" in succeeded|failed|interrupted) break ;; esac
    sleep 5
  done
  if [ "$_st" != "succeeded" ]; then
    fail "DL-00 provisioner: run $PROV_RUN_ID terminou '${_st:-?}' (teto ${E2E_PROVISIONER_TIMEOUT_SECONDS}s): $(python3 -c 'import json,sys; print((json.load(open(sys.argv[1])).get("run") or {}).get("error",""))' "$RUN_DIR/prov-run.json" 2>/dev/null)"
    return 1
  fi
  PROV_WS="${NERV_BOOTSTRAP_DIR:-$HOME/.local/state/nervature/executor-bootstrap}/runs/$PROV_RUN_ID-media-stack-$PROV_RUN_ID"
  if [ ! -f "$PROV_WS/.env" ]; then
    fail "DL-00 provisioner: workspace $PROV_WS sem .env apos run succeeded"
    return 1
  fi
  PROJECT=$(grep '^COMPOSE_PROJECT_NAME=' "$PROV_WS/.env" | cut -d= -f2- | tr -d '[:space:]')
  HTTP_PORT=$(grep '^NGINX_HTTP_PORT=' "$PROV_WS/.env" | cut -d= -f2- | tr -d '[:space:]')
  ALT_PORT=$(grep '^NGINX_ALT_PORT=' "$PROV_WS/.env" | cut -d= -f2- | tr -d '[:space:]')
  if [ -z "$PROJECT" ] || [ -z "$ALT_PORT" ]; then
    fail "DL-00 provisioner: .env do workspace sem projeto/porta alt"
    return 1
  fi
  PROV_ACTIVE=1
  ok "DL-00 provisioner: stack efemera $PROJECT de pe (workspace $PROV_WS, alt $ALT_PORT)"
  return 0
}

wait_http_code() { # <service> <label> <host> <path> <want-code>
  local svc="$1" label="$2" host="$3" path="$4" want="$5"
  local deadline=$(( $(date +%s) + HEALTH_TIMEOUT )) code=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: $host" \
      "http://127.0.0.1:${ALT_PORT}${path}" 2>/dev/null || true)
    if [ "$code" = "$want" ]; then
      ok "saude ${svc}: ${label} HTTP ${want} (Host: ${host}, path ${path}, teto ${HEALTH_TIMEOUT}s)"
      return 0
    fi
    sleep 2
  done
  fail "saude ${svc}: ${label} HTTP ${want} nao atingido em ${HEALTH_TIMEOUT}s (Host: ${host}, path ${path}, ultimo status '${code:-?}')"
  tail_service_logs "$svc"
  return 1
}

wait_nginx_port() {
  local deadline=$(( $(date +%s) + HEALTH_TIMEOUT )) code=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${ALT_PORT}/" 2>/dev/null || true)
    case "$code" in
      [1-5][0-9][0-9])
        ok "saude nginx: porta ${ALT_PORT} respondendo (HTTP ${code}, teto ${HEALTH_TIMEOUT}s)"
        return 0 ;;
    esac
    sleep 2
  done
  fail "saude nginx: porta ${ALT_PORT} nao respondeu em ${HEALTH_TIMEOUT}s (ultimo status '${code:-?}')"
  tail_service_logs nginx
  return 1
}

wait_direct_media() { # <service> <url>
  local svc="$1" url="$2" deadline=$(( $(date +%s) + HEALTH_TIMEOUT )) code=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || true)
    if [ "$code" = "200" ]; then
      ok "saude ${svc}: HTTP 200 direto na porta (${url}, teto ${HEALTH_TIMEOUT}s)"
      return 0
    fi
    sleep 2
  done
  fail "saude ${svc}: HTTP 200 nao atingido em ${HEALTH_TIMEOUT}s (${url}, ultimo status '${code:-?}')"
  tail_service_logs "$svc"
  return 1
}

# Cena E2E_DOWNLOAD=1 (DL-01..13): a cena em si mora em
# scripts/e2e-download-scene.mjs (driver Node, mesma sequencia/assercoes);
# nesta lane fica so o ciclo de vida — a invocacao esta no bloco de real-up,
# apos a saude nomeada, com teardown garantido em qualquer exit do driver.
# ---------------------------------------------------------------------------
# Up real descartavel. Sem a flag a lane para AQUI (config-only).
# ---------------------------------------------------------------------------
if [ "$E2E_REAL_UP" = "1" ]; then
  step "guarda de disco pre-up (minimo nomeado)"
  _up_disk_avail_kb=$(df -Pk "$RUN_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
  case "$_up_disk_avail_kb" in ''|*[!0-9]*) _up_disk_avail_kb="" ;; esac
  if [ -z "$_up_disk_avail_kb" ] || [ "$_up_disk_avail_kb" -lt "$UP_MIN_DISK_KB" ]; then
    fail "disco insuficiente para o up real em $RUN_DIR: ${_up_disk_avail_kb:-?} KiB livres < minimo ${UP_MIN_DISK_KB} KiB (piso E2E_PROVISION_UP_MIN_DISK_KB, default 10 GiB) — nenhum container criado"
    teardown_project
    printf '\nRESULTADO provision-e2e: flavor=%s checks=%s failed=%s binds=%s project=%s modo=real-up\n' \
      "$E2E_FLAVOR" "$CHECKS" "$FAILS" "$BINDS" "$PROJECT"
    exit 1
  fi
  ok "disco pre-up: ${_up_disk_avail_kb} KiB livres em $RUN_DIR >= minimo ${UP_MIN_DISK_KB} KiB"
  unset _up_disk_avail_kb

  step "E2E_REAL_UP=1: up descartavel do projeto $PROJECT"
  UP_ATTEMPTED=1
  _up_timeout="${E2E_PROVISION_UP_TIMEOUT:-900}"
  _up_ok=1
  if [ "$E2E_PROVISIONER" = "1" ]; then
    prov_trigger_and_poll || _up_ok=0
  elif timeout "$_up_timeout" docker compose -p "$PROJECT" "${COMPOSE_ARGS[@]}" up -d >"$RUN_DIR/up.log" 2>&1; then
    ok "docker compose up -d exit 0 (teto ${_up_timeout}s)"
  else
    _up_rc=$?
    _up_ok=0
    _bad_svcs=""
    for _svc in $EXPECTED_SVCS; do
      _sstat=$(docker inspect -f '{{.State.Status}}' "${PROJECT}-${_svc}" 2>/dev/null || echo ausente)
      case "$_sstat" in
        running) ;;
        *) _bad_svcs="$_bad_svcs ${_svc}:${_sstat}" ;;
      esac
    done
    fail "docker compose up -d falhou (rc=${_up_rc}, teto ${_up_timeout}s); servicos fora do ar/wait:${_bad_svcs:- nenhum listado} (log: $RUN_DIR/up.log)"
    [ -s "$RUN_DIR/up.log" ] && tail -60 "$RUN_DIR/up.log" >&2
    for _svc in $EXPECTED_SVCS; do
      case " $_bad_svcs " in
        *" ${_svc}:"*) tail_service_logs "$_svc" ;;
      esac
    done
    unset _up_rc _bad_svcs _svc _sstat
  fi

  if [ "$_up_ok" = "1" ]; then
    normalize_stack_endpoint || true
    if [ "$E2E_PROVISIONER" = "1" ]; then
      wait_nginx_port || true
      wait_http_code anideck "raiz via nginx" anime.localhost / 200 || true
    else
      wait_nginx_port || true
      if [ "$VPN_FLAVOR" = "gluetun" ]; then
        wait_docker_health vpn "VPN (gluetun healthcheck)" || true
      fi
      wait_http_code hub "rota do nginx" hub.localhost /health 200 || true
      case "$E2E_FLAVOR" in
        anideck)
          wait_http_code anideck "raiz via nginx" anime.localhost / 200 || true ;;
        plex)
          wait_direct_media plex "http://127.0.0.1:${MEDIA_PORT_LANE}/identity" || true ;;
        jellyfin)
          wait_direct_media jellyfin "http://127.0.0.1:${MEDIA_PORT_LANE}/health" || true ;;
      esac
      wait_http_code transmission "endpoint web via nginx" transmission.localhost /transmission/web/ 200 || true
    fi
  fi
  unset _up_timeout _up_ok

  # Cena de download: so' com up+saude verdes; o teardown abaixo (e o trap) roda
  # em qualquer desfecho — a cena nunca deixa container de pe. A cena em si e'
  # o driver Node scripts/e2e-download-scene.mjs (resolvido da raiz do repo,
  # nao do cwd); esta lane so' invoca com os envs do contrato, soma UMA vez
  # checks/fails da linha RESULTADO final do driver (nunca as linhas humanas)
  # e confere nomeado o dl-result.json da cena (existe e parseia).
  if [ "$E2E_DOWNLOAD" = "1" ]; then
    if [ "$E2E_DOWNLOAD_SCENE" = "0" ]; then
      step "E2E_DOWNLOAD_SCENE=0: gate-only — cena nao invocada (provisionamento, normalizacao, gate e teardown ja afirmados acima)"
    elif [ "$FAILS" = "0" ]; then
      step "E2E_DOWNLOAD=1: driver da cena scripts/e2e-download-scene.mjs"
      _dl_out="$RUN_DIR/dl-scene.out"
      _dl_rundir="$RUN_DIR"
      [ "$PROV_ACTIVE" = "1" ] && _dl_rundir="$PROV_WS"
      _dl_rc=0
      PROJECT="$PROJECT" RUN_DIR="$_dl_rundir" \
        MEDIA_DIR_LANE="$MEDIA_DIR_LANE" DOWNLOAD_DIR_LANE="$DOWNLOAD_DIR_LANE" \
        NERV_HUB_URL="${NERV_HUB_URL:-http://127.0.0.1:8097}" \
        NERV_TOKEN_FILE="${NERV_TOKEN_FILE:-}" \
        E2E_PIPELINE_RUN_ID="${PROV_RUN_ID:-}" \
        E2E_DOWNLOAD_SERIES_ID="$E2E_DOWNLOAD_SERIES_ID" \
        E2E_DOWNLOAD_SEASON="$E2E_DOWNLOAD_SEASON" \
        E2E_DOWNLOAD_EPISODE="$E2E_DOWNLOAD_EPISODE" \
        E2E_DOWNLOAD_TIMEOUT_SECONDS="$E2E_DOWNLOAD_TIMEOUT_SECONDS" \
        E2E_DOWNLOAD_POLL_SECONDS="$E2E_DOWNLOAD_POLL_SECONDS" \
        node "$ROOT/scripts/e2e-download-scene.mjs" > "$_dl_out" 2>&1 || _dl_rc=$?
      cat "$_dl_out"
      _dl_result=$(sed -n 's/^RESULTADO checks=\([0-9][0-9]*\) failed=\([0-9][0-9]*\)$/\1 \2/p' "$_dl_out" 2>/dev/null | tail -n 1)
      if [ -z "${_dl_result:-}" ]; then
        fail "DL-00 driver da cena nao emitiu RESULTADO legivel (exit ${_dl_rc}; log completo em $_dl_out)"
      else
        _dl_rchecks="${_dl_result%% *}"
        _dl_rfailed="${_dl_result##* }"
        CHECKS=$((CHECKS + _dl_rchecks))
        FAILS=$((FAILS + _dl_rfailed))
        if { [ "$_dl_rc" = "0" ] && [ "$_dl_rfailed" != "0" ]; } \
           || { [ "$_dl_rc" != "0" ] && [ "$_dl_rfailed" = "0" ]; }; then
          fail "DL-00 driver inconsistente: exit=${_dl_rc} vs RESULTADO checks=${_dl_rchecks} failed=${_dl_rfailed}"
        fi
        unset _dl_rchecks _dl_rfailed
      fi
      # Evidencia estruturada da cena ($_dl_rundir/dl-result.json: timeline,
      # estados, veredito DL-13): existe e parseia, nomeado em qualquer
      # desfecho do driver; a contagem segue vindo do RESULTADO no stdout.
      # O fail nao pula o teardown (step abaixo, em qualquer desfecho).
      if [ -f "$_dl_rundir/dl-result.json" ] \
         && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$_dl_rundir/dl-result.json" 2>/dev/null; then
        ok "DL-00 dl-result.json da cena existe e parseia ($_dl_rundir/dl-result.json)"
      else
        fail "DL-00 dl-result.json da cena ausente ou nao parseia ($_dl_rundir/dl-result.json; log completo em $_dl_out)"
      fi
      unset _dl_out _dl_rc _dl_result _dl_rundir
    else
      fail "DL-01..13: cena de download nao executada — real-up/saude nao passou (checks failed=$FAILS ate aqui)"
    fi
  fi

  step "teardown ($PROJECT)"
  teardown_project
else
  log ""
  log "== config-only: E2E_REAL_UP nao setado — nenhum container foi criado."
  log "   O up real e' opt-in explicito: E2E_REAL_UP=1 bash scripts/e2e-provision.sh"
  log "   (sobe o projeto descartavel, espera a saude nomeada de cada servico do flavor $E2E_FLAVOR e derruba/asserta no teardown)."
  log "   No gate ci-local: bash scripts/ci-local.sh provision (flavor anideck com real-up por padrao)."
fi

printf '\nRESULTADO provision-e2e: flavor=%s checks=%s failed=%s binds=%s project=%s modo=%s\n' \
  "$E2E_FLAVOR" "$CHECKS" "$FAILS" "$BINDS" "$PROJECT" "$([ "$E2E_REAL_UP" = "1" ] && echo real-up || echo config-only)"
if [ "$FAILS" != "0" ]; then
  exit 1
fi
if [ "$E2E_REAL_UP" = "1" ]; then
  log "== ok: up real, saude nomeada e teardown assertados no temp descartavel =="
else
  log "== ok: artefatos pre-up e config validos no temp descartavel =="
fi
exit 0
