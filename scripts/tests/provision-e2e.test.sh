#!/usr/bin/env bash
# ============================================================
# provision-e2e.test.sh — contrato leve da lane scripts/e2e-provision.sh
#
# A lane prova, numa copia temporaria e descartavel do repo, que os artefatos
# pre-up do flavor pedido (anideck|plex|jellyfin) existem com o tipo certo
# ANTES de qualquer `docker compose up` (events.json regular — nunca diretorio
# criado pelo daemon —, transmission/config/settings.json do template, a cadeia
# do conf do nginx a partir da base do flavor, vpn/warp.conf, binds pinados de
# cada fileset). Este teste pinos o contrato: recusa de producao, recusa de
# flavor invalido nomeada, flags, lista de artefatos, RED nomeado sem um
# artefato/sem um bind e GREEN config-only NOS TRES flavors. Nao sobe container
# nenhum: E2E_NO_VPN=1 nos runs dinamicos (o caminho com warp e' exercitado
# pela lane default, fora daqui). O caminho real-up e' exercitado com stubs de
# docker/curl (sem container real): disco pre-up, saude nomeada, teardown
# assertado, falha nomeada com cauda de log e skip de teardown com E2E_KEEP=1.
# A secao 7 pina o wiring do modo E2E_DOWNLOAD (spec 2026-12-14): recusas
# dinamicas na lane shell (sem E2E_REAL_UP=1 no mesmo run / fora do flavor
# anideck, com stubs), contrato de integracao com o driver Node da cena
# (scripts/e2e-download-scene.mjs: interruptor, rotulos DL-01..13 e ausencia
# da cena no shell) e a regra DL-10 no render do fileset.
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
LANE="$ROOT/scripts/e2e-provision.sh"
PIN_IMAGE="ghcr.io/ravileal/anideck-api@sha256:244a12697ed1529e87824f08d2e7dc11fb0b5a39bd1688742d1f10a4d8f78774"
export PIN_IMAGE
CI_LOCAL="$ROOT/scripts/ci-local.sh"
GUARD_LIB="$ROOT/scripts/e2e-provision-guard.sh"

# Guarda do pai do temp DESTE teste: a MESMA lib da lane, aplicada ao
# ${TMPDIR:-/tmp} sob o qual a copia do caso 4c nasce — antes de qualquer
# mktemp. Com TMPDIR dentro de /opt/stacks o teste sai 2 sem criar nada.
source "$GUARD_LIB"
TEST_TMP_PARENT_RAW="${TMPDIR:-/tmp}"
TEST_TMP_PARENT=$(pe2e_canonical_tmp_parent "$TEST_TMP_PARENT_RAW")
if pe2e_tmp_parent_is_forbidden "$TEST_TMP_PARENT"; then
  printf 'RECUSADO: TMPDIR=%s (resolvido: %s) dentro de /opt/stacks — o teste de contrato nao cria copia em producao.\n' \
    "$TEST_TMP_PARENT_RAW" "$TEST_TMP_PARENT" >&2
  exit 2
fi

FAILS=0
CHECKS=0
ok()   { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

check_contains() { # <file> <literal> <label>
  if grep -Fq -- "$2" "$1" 2>/dev/null; then ok "$3"; else fail "$3 (ausente em $1: $2)"; fi
}
check_absent() { # <file> <literal> <label>
  if grep -Fq -- "$2" "$1" 2>/dev/null; then fail "$3 (nao deveria citar $2 em $1)"; else ok "$3"; fi
}

# --- 1. a lane existe, e' executavel e sintaticamente valida -----------------
if [ -x "$LANE" ]; then ok "lane $LANE existe e e' executavel"; else fail "lane $LANE existe e e' executavel"; fi
if bash -n "$LANE" 2>/dev/null; then ok "bash -n na lane"; else fail "bash -n na lane"; fi

# --- 2. contrato estatico: renders do proprio setup, artefatos, flags --------
for needle in \
  'events-render.py' 'lan-domain-render.py' \
  'headless-render-conf.py' 'warp-register.py' 'settings.template.json' \
  'nginx/nginx.generated.conf' 'transmission/config/settings.json' \
  'events.json' 'proxy.json' 'vpn/warp.conf' 'hub-data' 'anime-data' \
  'E2E_FLAVOR' 'E2E_REAL_UP' 'E2E_NO_VPN' 'E2E_PROVISION_SIMULATE_MISSING' \
  'E2E_WARP_CONF_FIXTURE' \
  'provision.yaml' 'compose_files' 'stack_flavor' 'nginx_base' \
  'PROFILE_IMAGE' 'ANIME_SRC_HOST' 'imagem do anideck' 'checkout do host' 'anime-src' \
  'MEDIA_NET_SUBNET' 'MEDIA_SUBNET_LANE' 'E2E_PROVISION_MEDIA_POOL' \
  'media_net com a subnet injetada' 'DIVERGE media_net' \
  '--stack "$STACK_FLAVOR"' 'RECUSADO: E2E_FLAVOR' \
  'config -q' 'trap' 'down' 'anime2' '/opt/stacks' \
  'LAN_DOMAIN_SUFFIX=""' 'DIVERGE' '"stack/proxy.json"' \
  'services do flavor == lista pinada' 'DIVERGE servico a mais' \
  'e2e-provision-guard.sh' 'pe2e_canonical_tmp_parent' 'multiplicidade maior' \
  'E2E_PROVISION_UP_MIN_DISK_KB' 'disco insuficiente para o up real' \
  'E2E_PROVISION_HEALTH_TIMEOUT' 'acima do teto de 180s' 'E2E_KEEP' \
  'teardown: zero containers do projeto' 'teardown: portas alocadas livres' \
  'cauda do log de' 'wait_http_code hub' 'transmission/web' \
  'E2E_KEEP=1 — teardown pulado explicitamente'; do
  check_contains "$LANE" "$needle" "lane cita: $needle"
done
# O fileset/--stack/conf base vem do manifesto: a lane nao pode redigitar a
# lista antiga (nem o render do player, que nao esta no fileset declarado).
# Image-only: ANIME_IMAGE vem do manifesto e o checkout do host nunca entra.
for absent in 'docker-compose.translator.yml' 'docker-compose.player.yml' \
  'docker-compose.ffmpeg.yml' 'player-render-conf.py' \
  'ANIME_DIR=${ANIME_DIR:-' 'projects/AniDeck' 'anideck-api:local'; do
  check_absent "$LANE" "$absent" "lane nao depende do checkout/fonte do AniDeck: $absent"
done
check_contains "$GUARD_LIB" 'realpath -m' "lib da guarda canonicaliza com realpath -m"

# --- 2b. flavor invalido e' recusado pelo nome, antes de qualquer temp -------
for bad in emby headless; do
  _before=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
  OUT=$(E2E_FLAVOR="$bad" bash "$LANE" 2>&1); RC=$?
  _after=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
  if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q "E2E_FLAVOR" && printf '%s' "$OUT" | grep -q -- "$bad" \
     && printf '%s' "$OUT" | grep -q 'anideck.*plex.*jellyfin' && [ "$_before" = "$_after" ]; then
    ok "recusa E2E_FLAVOR=$bad (exit 2 nomeando o valor e os tres flavors, nada criado)"
  else
    fail "recusa E2E_FLAVOR=$bad (esperado exit 2 nomeando '$bad'; veio rc=$RC, antes=$_before depois=$_after)"
  fi
done
unset _before _after

# --- 2d. teto do timeout de saude: >180 recusado nomeado ANTES de qualquer temp
# Inclui valor gigante (overflow do inteiro do Bash) e zeros a esquerda
# (normalizacao obrigatoria: 000181 reprova, 000180 aceita).
for _bad_to in 181 9999999999999999999999 000181; do
  _before=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
  OUT=$(E2E_NO_VPN=1 E2E_PROVISION_HEALTH_TIMEOUT="$_bad_to" bash "$LANE" 2>&1); RC=$?
  _after=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
  if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'RECUSADO' \
     && printf '%s' "$OUT" | grep -q 'E2E_PROVISION_HEALTH_TIMEOUT' \
     && printf '%s' "$OUT" | grep -qF -- "$_bad_to" \
     && printf '%s' "$OUT" | grep -q 'teto de 180s' \
     && ! printf '%s' "$OUT" | grep -q 'integer expected' \
     && ! printf '%s' "$OUT" | grep -q 'RESULTADO provision-e2e' \
     && [ "$_before" = "$_after" ]; then
    ok "timeout de saude $_bad_to: recusa exit 2 nomeando o teto de 180s antes de criar temp/container"
  else
    fail "timeout de saude $_bad_to: esperado exit 2 nomeando teto de 180s sem erro de inteiro (rc=$RC, antes=$_before depois=$_after)"
  fi
done
unset _before _after _bad_to
for _ok_to in 180 000180; do
  OUT=$(E2E_NO_VPN=1 E2E_PROVISION_HEALTH_TIMEOUT="$_ok_to" bash "$LANE" 2>&1); RC=$?
  if [ "$RC" = "0" ] && printf '%s' "$OUT" | grep -q 'modo=config-only'; then
    ok "timeout de saude $_ok_to: valor aceito (exit 0 config-only)"
  else
    fail "timeout de saude $_ok_to: tinha de ser aceito (rc=$RC)"
  fi
done
unset _ok_to

# Fixture de vpn/warp.conf: material dummy sintaticamente plausivel (o
# warp-register e' idempotente e preserva o arquivo, sem rede). O modo
# config-only nao sobe gluetun, entao isto basta para exercitar o flavor+VPN.
WARP_FIXTURE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-warpfix.XXXXXX")
cat > "$WARP_FIXTURE_DIR/warp.conf" <<'WARPCONF'
[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
Address = 172.16.0.2/32
DNS = 1.1.1.1
MTU = 1280

[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
AllowedIPs = 0.0.0.0/0
Endpoint = 162.159.192.1:2408
WARPCONF
WARP_FIXTURE="$WARP_FIXTURE_DIR/warp.conf"

# --- 2c. fixture inexistente falha nomeadamente antes de qualquer render -----
_before=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
OUT=$(E2E_WARP_CONF_FIXTURE="$WARP_FIXTURE_DIR/nao-existe.conf" bash "$LANE" 2>&1); RC=$?
_after=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'E2E_WARP_CONF_FIXTURE' \
   && printf '%s' "$OUT" | grep -q 'nao existe' && [ "$_before" = "$_after" ]; then
  ok "fixture de warp inexistente: falha nomeando ANTES de qualquer render (rc=$RC, nada criado)"
else
  fail "fixture de warp inexistente: esperado FAIL nomeando antes do render (rc=$RC, antes=$_before depois=$_after)"
fi
unset _before _after

# --- 3. recusa de producao (dinamico, antes de criar qualquer temp) ----------
OUT=$(COMPOSE_PROJECT_NAME=anime2 bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'anime2'; then
  ok "recusa projeto anime2 (exit 2 nomeando)"
else
  fail "recusa projeto anime2 (esperado exit 2 nomeando anime2; veio rc=$RC)"
fi

OUT=$(MEDIA_DIR=/opt/stacks/anime2 bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q '/opt/stacks'; then
  ok "recusa MEDIA_DIR em /opt/stacks (exit 2 nomeando)"
else
  fail "recusa MEDIA_DIR em /opt/stacks (esperado exit 2 nomeando /opt/stacks; veio rc=$RC)"
fi

# --- 3b. guarda do pai do temp: /opt/stacks recusado antes de qualquer mktemp
_before=$(ls -d /opt/stacks/anime2/pe2e-run.* 2>/dev/null | wc -l)
OUT=$(E2E_PROVISION_TMP=/opt/stacks/anime2 bash "$LANE" 2>&1); RC=$?
_after=$(ls -d /opt/stacks/anime2/pe2e-run.* 2>/dev/null | wc -l)
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'RECUSADO' && printf '%s' "$OUT" | grep -q '/opt/stacks/anime2' && [ "$_before" = "$_after" ]; then
  ok "recusa pai do temp em /opt/stacks/anime2 (exit 2, nada criado la')"
else
  fail "recusa pai do temp em /opt/stacks/anime2 (rc=$RC, antes=$_before depois=$_after)"
fi

OUT=$(E2E_PROVISION_TMP=/opt/stacks/../stacks/anime2 bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q '/opt/stacks'; then
  ok "recusa pai do temp via '..' para /opt/stacks (exit 2 nomeando)"
else
  fail "recusa pai do temp via '..' para /opt/stacks (rc=$RC)"
fi

OUT=$(env -u E2E_PROVISION_TMP TMPDIR=/opt/stacks/anime2 bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q '/opt/stacks/anime2'; then
  ok "recusa TMPDIR em /opt/stacks/anime2 (exit 2 nomeando)"
else
  fail "recusa TMPDIR em /opt/stacks/anime2 (rc=$RC)"
fi

# Pai via symlink: componente existente linkando para dentro de /opt/stacks.
LINK_CASE_PARENT=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-linkcase.XXXXXX")
ln -s /opt/stacks/anime2 "$LINK_CASE_PARENT/link"
_before=$(ls -d /opt/stacks/anime2/pe2e-run.* 2>/dev/null | wc -l)
OUT=$(E2E_PROVISION_TMP="$LINK_CASE_PARENT/link/sub" bash "$LANE" 2>&1); RC=$?
_after=$(ls -d /opt/stacks/anime2/pe2e-run.* 2>/dev/null | wc -l)
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'RECUSADO' && printf '%s' "$OUT" | grep -q '/opt/stacks/anime2' && [ "$_before" = "$_after" ]; then
  ok "recusa pai via symlink para /opt/stacks/anime2 (exit 2, nada criado la')"
else
  fail "recusa pai via symlink para /opt/stacks/anime2 (rc=$RC, antes=$_before depois=$_after)"
fi
rm -rf "$LINK_CASE_PARENT"

# Pai inexistente sob /opt/stacks: a recusa vem antes de existir qualquer coisa.
NONEXIST_PARENT=/opt/stacks/anime2/pe2e-does-not-exist
OUT=$(E2E_PROVISION_TMP="$NONEXIST_PARENT/sub" bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'RECUSADO' && printf '%s' "$OUT" | grep -q '/opt/stacks/anime2' && [ ! -e "$NONEXIST_PARENT" ]; then
  ok "recusa pai inexistente sob /opt/stacks/anime2 (exit 2, nada criado)"
else
  fail "recusa pai inexistente sob /opt/stacks/anime2 (rc=$RC, existe=$([ -e "$NONEXIST_PARENT" ] && echo sim || echo nao))"
fi
unset NONEXIST_PARENT

# O proprio teste: com TMPDIR proibido, sai 2 na guarda antes de qualquer copia.
_before=$(ls -d /opt/stacks/anime2/pe2e-contract-copy.* 2>/dev/null | wc -l)
OUT=$(TMPDIR=/opt/stacks/anime2 bash "$HERE/provision-e2e.test.sh" 2>&1); RC=$?
_after=$(ls -d /opt/stacks/anime2/pe2e-contract-copy.* 2>/dev/null | wc -l)
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'RECUSADO' && [ "$_before" = "$_after" ]; then
  ok "o proprio teste recusa TMPDIR em /opt/stacks/anime2 (exit 2, nenhuma copia la')"
else
  fail "o proprio teste recusa TMPDIR em /opt/stacks/anime2 (rc=$RC, antes=$_before depois=$_after)"
fi
unset _before _after

# --- 4. RED nomeado: um artefato removido derruba a lane nomeando o path -----
OUT=$(E2E_NO_VPN=1 E2E_PROVISION_SIMULATE_MISSING=events.json bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'events.json'; then
  ok "RED sem events.json: exit !=0 nomeando events.json (rc=$RC)"
else
  fail "RED sem events.json: lane tinha de falhar nomeando events.json (rc=$RC)"
fi

# --- 4b. bind pinado: remover um bind do fileset reprova nomeando a divergencia
OUT=$(E2E_NO_VPN=1 E2E_PROVISION_SIMULATE_MISSING=proxy.json bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE' && printf '%s' "$OUT" | grep -q 'stack/proxy.json'; then
  ok "bind pinado: sem stack/proxy.json a lane reprova nomeando DIVERGE (rc=$RC)"
else
  fail "bind pinado: sem stack/proxy.json a lane tinha de reprovar com DIVERGE stack/proxy.json (rc=$RC)"
fi

# --- 4c/4d/4e. binds do FILESET mutados numa copia de teste reprovam nomeando --
make_copy() {
  COPY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-contract-copy.XXXXXX")
  trap 'rm -rf "$COPY_DIR"' EXIT
  (cd "$ROOT" && tar -cf - --exclude='./.git' --exclude='*/node_modules' --exclude='*/__pycache__' .) \
    | tar -xf - -C "$COPY_DIR"
}
drop_copy() { rm -rf "$COPY_DIR"; trap - EXIT; unset COPY_DIR; }

make_copy
sed -i '/\/data\/proxy\.json:ro/d' "$COPY_DIR/docker-compose.hub.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE faltando stack/proxy.json'; then
  ok "fileset sem o bind proxy.json: lane da copia reprova nomeando DIVERGE faltando stack/proxy.json (rc=$RC)"
else
  fail "fileset sem o bind proxy.json: lane da copia tinha de reprovar nomeando DIVERGE faltando stack/proxy.json (rc=$RC)"
fi
drop_copy

make_copy
# bind do anime fora (anideck): o path some do multiconjunto e a lane nomeia.
sed -i '\|on-torrent-done\.sh:/config/on-torrent-done\.sh:ro|d' "$COPY_DIR/docker-compose.anime.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE faltando stack/transmission/on-torrent-done.sh (file)'; then
  ok "fileset sem o bind on-torrent-done.sh: lane reprova nomeando DIVERGE faltando (rc=$RC)"
else
  fail "fileset sem o bind on-torrent-done.sh: lane tinha de reprovar nomeando DIVERGE faltando stack/transmission/on-torrent-done.sh (rc=$RC)"
fi
drop_copy

make_copy
# media 3x em vez de 2 (anideck): multiplicidade MAIOR do mesmo path+tipo.
sed -i '\|on-torrent-done\.sh:/config/on-torrent-done\.sh:ro|a\      - ${MEDIA_DIR}:/animes-extra' "$COPY_DIR/docker-compose.anime.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE multiplicidade maior media (dir) esperado x2 observado x3'; then
  ok "fileset com media x3: lane da copia reprova nomeando DIVERGE multiplicidade maior media (rc=$RC)"
else
  fail "fileset com media x3: lane da copia tinha de reprovar com DIVERGE multiplicidade maior media esperado x2 observado x3 (rc=$RC)"
fi
drop_copy

make_copy
# media 1x em vez de 2 (mount do anideck fora): multiplicidade MENOR — a
# segunda ocorrencia exata de `${MEDIA_DIR}:/animes` (a do anideck) sai.
awk '/^      - \$\{MEDIA_DIR\}:\/animes$/ { n++; if (n == 2) next } { print }' \
  "$COPY_DIR/docker-compose.anime.yml" > "$COPY_DIR/.anime.tmp"
mv "$COPY_DIR/.anime.tmp" "$COPY_DIR/docker-compose.anime.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE multiplicidade menor media (dir) esperado x2 observado x1'; then
  ok "fileset com media x1: lane da copia reprova nomeando DIVERGE multiplicidade menor media (rc=$RC)"
else
  fail "fileset com media x1: lane da copia tinha de reprovar com DIVERGE multiplicidade menor media esperado x2 observado x1 (rc=$RC)"
fi
drop_copy

# --- 4f. RED por flavor: o bind pinado de cada fileset e' cobrado pelo nome ---
OUT=$(E2E_FLAVOR=plex E2E_NO_VPN=1 E2E_PROVISION_SIMULATE_MISSING=config bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE faltando stack/config (dir)'; then
  ok "plex sem stack/config: reprova nomeando o bind do flavor (rc=$RC)"
else
  fail "plex sem stack/config: lane tinha de reprovar nomeando DIVERGE faltando stack/config (rc=$RC)"
fi

OUT=$(E2E_FLAVOR=jellyfin E2E_NO_VPN=1 E2E_PROVISION_SIMULATE_MISSING=jellyfin/config bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE faltando stack/jellyfin/config (dir)'; then
  ok "jellyfin sem jellyfin/config: reprova nomeando o bind do flavor (rc=$RC)"
else
  fail "jellyfin sem jellyfin/config: lane tinha de reprovar nomeando DIVERGE faltando stack/jellyfin/config (rc=$RC)"
fi

# --- 4g. RED do conjunto exato: devolver docker-compose.yml (base Plex) ao
# fileset do jellyfin vira servico A MAIS e reprova nomeando esperado x observado.
make_copy
python3 - "$COPY_DIR/provision.yaml" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
old = ("      - docker-compose.jellyfin.yml\n"
       "      - docker-compose.hub.yml\n")
if old not in text:
    sys.exit("manifesto da copia sem o fileset do jellyfin na forma esperada")
open(path, "w", encoding="utf-8").write(text.replace(old, "      - docker-compose.yml\n" + old))
PY
OUT=$(E2E_FLAVOR=jellyfin E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'services do flavor divergem: esperado ' \
   && printf '%s' "$OUT" | grep -q 'DIVERGE servico a mais: plex'; then
  ok "jellyfin com docker-compose.yml de volta: reprova nomeando servico a mais plex (rc=$RC)"
else
  fail "jellyfin com docker-compose.yml de volta: lane tinha de reprovar nomeando servico a mais plex (rc=$RC)"
fi
drop_copy

# --- 4h. RED de servico extra injetado no fileset de teste --------------------
make_copy
sed -i '/^services:$/a\  extra-e2e:\n    image: nginx:latest\n    networks:\n      - media_net' \
  "$COPY_DIR/docker-compose.hub.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'services do flavor divergem: esperado .anideck hub nginx transmission' \
   && printf '%s' "$OUT" | grep -q 'DIVERGE servico a mais: extra-e2e'; then
  ok "servico extra no fileset: lane reprova nomeando esperado x observado (rc=$RC)"
else
  fail "servico extra no fileset: lane tinha de reprovar nomeando esperado x observado (rc=$RC)"
fi
drop_copy
# --- 4i/4j. RED do contrato image-only do anideck -----------------------------
# Manifesto sem o campo `image`: a lane nao pode cair no checkout/build de fonte.
make_copy
python3 - "$COPY_DIR/provision.yaml" <<'PY'
import sys
path = sys.argv[1]
import os
want = "image: " + os.environ["PIN_IMAGE"]
lines = [l for l in open(path, encoding="utf-8")
         if not l.lstrip().startswith(want)]
open(path, "w", encoding="utf-8").writelines(lines)
PY
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q "perfil 'anideck' sem o campo 'image'"; then
  ok "manifesto sem image do anideck: lane reprova nomeando o campo (rc=$RC)"
else
  fail "manifesto sem image do anideck: lane tinha de reprovar nomeando 'image' (rc=$RC)"
fi
drop_copy

# Compose com tag local fixa em vez da variavel: o render diverge do manifesto
# e a lane reprova nomeando esperado x observado (a assertiva nao e' tautologica).
make_copy
python3 - "$COPY_DIR/docker-compose.anime.yml" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
lines = text.splitlines(keepends=True)
replaced = False
for i, line in enumerate(lines):
    if line.lstrip().startswith("image:") and "ANIME_IMAGE:" in line:
        indent = line[:len(line) - len(line.lstrip())]
        lines[i] = indent + "image: anideck-api:local\n"
        replaced = True
        break
if not replaced:
    sys.exit("compose da copia sem a imagem do anideck na forma esperada")
open(path, "w", encoding="utf-8").write("".join(lines))
PY
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -qF "DIVERGE imagem do anideck esperado $PIN_IMAGE observado anideck-api:local"; then
  ok "compose com tag local: lane reprova nomeando a imagem esperada x observada (rc=$RC)"
else
  fail "compose com tag local: lane tinha de reprovar nomeando DIVERGE imagem do anideck (rc=$RC)"
fi
drop_copy

# 4j2. RED do provision de producao com tag mutavel: :local e :latest sao
# rejeitados pelo nome antes de qualquer compose/temp.
for _bad_tag in local latest; do
  make_copy
  python3 - "$COPY_DIR/provision.yaml" "$_bad_tag" <<'PY'
import os, sys
path, tag = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read()
want = "image: " + os.environ["PIN_IMAGE"]
if want not in text:
    sys.exit("manifesto da copia sem o pin esperado")
open(path, "w", encoding="utf-8").write(
    text.replace(want, f"image: ghcr.io/ravileal/anideck-api:{tag}", 1))
PY
  OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
  if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'imagem de producao' \
     && printf '%s' "$OUT" | grep -q 'mutavel' \
     && printf '%s' "$OUT" | grep -q ":$_bad_tag"; then
    ok "provision de producao com :$_bad_tag: lane reprova nomeando imagem mutavel (rc=$RC)"
  else
    fail "provision de producao com :$_bad_tag: lane tinha de reprovar nomeando imagem mutavel (rc=$RC)"
  fi
  drop_copy
done
unset _bad_tag

# 4j3. Positivo: tag exata de versao X.Y.Z e' aceita como pin imutavel.
make_copy
python3 - "$COPY_DIR/provision.yaml" <<'PY'
import os, sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
want = "image: " + os.environ["PIN_IMAGE"]
if want not in text:
    sys.exit("manifesto da copia sem o pin esperado")
open(path, "w", encoding="utf-8").write(
    text.replace(want, "image: ghcr.io/ravileal/anideck-api:1.2.3", 1))
PY
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" = "0" ] && printf '%s' "$OUT" | grep -qF 'imagem do anideck == manifesto (ghcr.io/ravileal/anideck-api:1.2.3)'; then
  ok "provision de producao com versao exata X.Y.Z: aceito como pin imutavel (rc=0)"
else
  fail "provision de producao com versao exata X.Y.Z tinha de passar (rc=$RC)"
fi
drop_copy

# --- 4k. context do anideck: residuo plantado na copia e' esvaziado, nao herdado
# A lane copia o working tree; um `anime-src/` pre-existente com conteudo nao
# pode virar o context do build (image-only promete context vazio). Semantica
# escolhida: esvazia SEMPRE — o run preservado tem de terminar com o diretorio
# vazio, e o caminho feliz (sem residuo) nao muda binds/contagens.
make_copy
mkdir -p "$COPY_DIR/anime-src"
printf 'residuo\n' > "$COPY_DIR/anime-src/lixo.txt"
OUT=$(E2E_NO_VPN=1 E2E_PROVISION_KEEP=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
RUN_PATH=$(printf '%s\n' "$OUT" | sed -n 's/.*temp preservado para inspecao: //p' | tail -1)
if [ "$RC" = "0" ]; then ok "context do anideck: lane passa com residuo plantado na copia (rc=0)"
else fail "context do anideck: lane com residuo plantado tinha de passar (rc=$RC)"; fi
if printf '%s' "$OUT" | grep -qF 'context do anideck vazio na copia (residuo: 1 entrada(s) removida(s))'; then
  ok "context do anideck: residuo contado e removido (1 entrada)"
else
  fail "context do anideck: esperado 'context do anideck vazio na copia (residuo: 1 entrada(s) removida(s))' (veio: $(printf '%s' "$OUT" | grep 'context do anideck' || echo nenhum))"
fi
if [ -n "$RUN_PATH" ] && [ -d "$RUN_PATH/stack/anime-src" ] && [ -z "$(ls -A "$RUN_PATH/stack/anime-src" 2>/dev/null)" ]; then
  ok "context do anideck: stack/anime-src do run preservado vazio (lixo.txt nao herdado)"
else
  fail "context do anideck: stack/anime-src do run nao ficou vazio (path='${RUN_PATH:-?}')"
fi
[ -n "$RUN_PATH" ] && rm -rf "$RUN_PATH"
drop_copy

# --- 4l/4m. RED do contrato da subnet da media_net ---------------------------
# Sem IPAM no compose base (o estado da falha real do run 32: o Docker sorteia
# um /20) a lane reprova nomeando a ausencia da subnet.
make_copy
python3 - "$COPY_DIR/docker-compose.yml" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
new = re.sub(r"\n    ipam:\n      config:\n        - subnet: [^\n]*\n", "\n", text, count=1)
if new == text:
    sys.exit("compose da copia sem o bloco ipam da media_net na forma esperada")
open(path, "w", encoding="utf-8").write(new)
PY
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE media_net sem subnet no render'; then
  ok "media_net sem IPAM: lane reprova nomeando a subnet ausente (rc=$RC)"
else
  fail "media_net sem IPAM: lane tinha de reprovar nomeando 'DIVERGE media_net sem subnet no render' (rc=$RC)"
fi
drop_copy

# IPAM fixo ignorando a variavel: a subnet injetada nao chega ao render e a lane
# reprova com esperado x observado (a assertiva nao e' tautologica).
make_copy
python3 - "$COPY_DIR/docker-compose.yml" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
new = re.sub(r"- subnet: \$\{MEDIA_NET_SUBNET:-[^}]*\}",
             "- subnet: 10.55.0.0/24", text, count=1)
if new == text:
    sys.exit("compose da copia sem o subnet parametrizavel na forma esperada")
open(path, "w", encoding="utf-8").write(new)
PY
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -qE 'DIVERGE media_net subnet esperado [0-9.]+/[0-9]+ observado 10\.55\.0\.0/24'; then
  ok "media_net com subnet fixa: lane reprova nomeando esperado x observado (rc=$RC)"
else
  fail "media_net com subnet fixa: lane tinha de reprovar nomeando DIVERGE media_net subnet esperado x observado (rc=$RC)"
fi
drop_copy

unset -f make_copy drop_copy

# --- 4n. fail-closed no alocador de subnet da media_net -----------------------
# Sem a lista/inspeção das redes do host a lane nao consegue medir ocupacao:
# tratar como "nada ocupado" alocaria uma /24 em uso. Stub de `docker` no PATH
# reproduz o daemon fora e a lane tem de abortar nomeando — e ANTES de qualquer
# compose config (o stub responderia 0 a ele e a lane imprimiria o resumo).
STUB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-docker-stub.XXXXXX")
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"network ls"*) echo "stub: Cannot connect to the Docker daemon at unix:///var/run/docker.sock" >&2; exit 1 ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
OUT=$(E2E_NO_VPN=1 PATH="$STUB_DIR:$PATH" bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -qF "FAIL - alocacao da subnet da media_net: 'docker network ls -q' falhou"; then
  ok "docker network ls falhando: lane aborta nomeando a alocacao da subnet (rc=$RC)"
else
  fail "docker network ls falhando: lane tinha de abortar nomeando a falha de alocacao (rc=$RC)"
fi
if printf '%s' "$OUT" | grep -qF 'docker compose config -q exit 0' \
   || printf '%s' "$OUT" | grep -qF 'RESULTADO provision-e2e'; then
  fail "docker network ls falhando: lane seguiu para o compose config em vez de abortar"
else
  ok "docker network ls falhando: nenhum compose config nem resumo do run (abortou antes)"
fi

# Mesma trava para o inspect: a lista sai, a medicao das subnets nao.
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"network inspect"*) echo "stub: boom no inspect" >&2; exit 1 ;;
  *"network ls"*) echo "stubnet1" ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
OUT=$(E2E_NO_VPN=1 PATH="$STUB_DIR:$PATH" bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -qF "FAIL - alocacao da subnet da media_net: 'docker network inspect' falhou"; then
  ok "docker network inspect falhando: lane aborta nomeando a medicao das subnets (rc=$RC)"
else
  fail "docker network inspect falhando: lane tinha de abortar nomeando a falha do inspect (rc=$RC)"
fi
if printf '%s' "$OUT" | grep -qF 'docker compose config -q exit 0' \
   || printf '%s' "$OUT" | grep -qF 'RESULTADO provision-e2e'; then
  fail "docker network inspect falhando: lane seguiu para o compose config em vez de abortar"
else
  ok "docker network inspect falhando: nenhum compose config nem resumo do run (abortou antes)"
fi
rm -rf "$STUB_DIR"

# --- 4n-bis. pool expandido: fallback /16 de 10.0.0.0/8 ----------------------
# Host onde cada rede Docker ocupa um /16 inteiro esgota 172.16..172.31: a
# lane tem de cair para o primeiro /16 livre de 10.0.0.0/8 e o config
# resolvido tem de carregar essa subnet. Overlap parcial (/20, /24) conta como
# ocupada; exaustao dos dois pools aborta nomeada antes do run/up.
FALLBACK_STUB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-fallback-stub.XXXXXX")
cat > "$FALLBACK_STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "network ls -q") echo stubnet1 ;;
  *"network inspect"*) cat "$STUB_SUBNETS_FILE" ;;
  *) exec /usr/bin/docker "$@" ;;
esac
STUB
chmod +x "$FALLBACK_STUB_DIR/docker"
FULL172_FILE="$FALLBACK_STUB_DIR/full172.txt"
: > "$FULL172_FILE"
for _o in $(seq 16 31); do printf '172.%s.0.0/16\n' "$_o" >> "$FULL172_FILE"; done
unset _o

OUT=$(E2E_NO_VPN=1 STUB_SUBNETS_FILE="$FULL172_FILE" PATH="$FALLBACK_STUB_DIR:$PATH" bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "0" ] \
   && printf '%s' "$OUT" | grep -qF 'media_net com a subnet injetada (10.0.0.0/16) e sem subnet extra' \
   && printf '%s' "$OUT" | grep -qF 'media_net: 10.0.0.0/16'; then
  ok "172.16..31 ocupados: lane cai para 10.0.0.0/16 livre e o config resolve essa subnet (rc=0)"
else
  fail "172.16..31 ocupados: esperado fallback 10.0.0.0/16 no config (rc=$RC; media=$(printf '%s' "$OUT" | grep 'media_net' | tr '\n' ' '))"
fi
if printf '%s' "$OUT" | grep -qE 'media_net com a subnet injetada \(172\.'; then
  fail "172.16..31 ocupados: lane ainda alocou /24 em 172 (nao podia)"
else
  ok "172.16..31 ocupados: nenhuma /24 em 172 alocada"
fi

PARTIAL_FILE="$FALLBACK_STUB_DIR/partial.txt"
{ cat "$FULL172_FILE"; printf '10.0.0.0/20\n10.1.2.0/24\n'; } > "$PARTIAL_FILE"
OUT=$(E2E_NO_VPN=1 STUB_SUBNETS_FILE="$PARTIAL_FILE" PATH="$FALLBACK_STUB_DIR:$PATH" bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "0" ] \
   && printf '%s' "$OUT" | grep -qF 'media_net com a subnet injetada (10.2.0.0/16) e sem subnet extra'; then
  ok "overlap parcial em 10.0.0.0/16 e 10.1.0.0/16: lane pula para 10.2.0.0/16 (rc=0)"
else
  fail "overlap parcial em 10.*: esperado 10.2.0.0/16 (rc=$RC; media=$(printf '%s' "$OUT" | grep 'media_net' | tr '\n' ' '))"
fi
if printf '%s' "$OUT" | grep -qE 'media_net com a subnet injetada \(10\.(0|1)\.'; then
  fail "overlap parcial em 10.*: lane alocou /16 sobreposto a rede existente"
else
  ok "overlap parcial em 10.*: nenhum /16 sobreposto alocado"
fi

EXHAUST_FILE="$FALLBACK_STUB_DIR/exhaust.txt"
{ cat "$FULL172_FILE"; printf '10.0.0.0/8\n'; } > "$EXHAUST_FILE"
OUT=$(E2E_NO_VPN=1 STUB_SUBNETS_FILE="$EXHAUST_FILE" PATH="$FALLBACK_STUB_DIR:$PATH" bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] \
   && printf '%s' "$OUT" | grep -qF 'FAIL - alocacao da subnet de teste' \
   && printf '%s' "$OUT" | grep -q 'nenhuma /24 livre' \
   && printf '%s' "$OUT" | grep -qF '10.0.0.0/8'; then
  ok "exaustao total de 172/16 e 10/8: lane aborta nomeada (rc=$RC)"
else
  fail "exaustao total: esperado FAIL nomeado dos dois pools (rc=$RC)"
fi
if printf '%s' "$OUT" | grep -q '== E2E provision' \
   || printf '%s' "$OUT" | grep -q 'RESULTADO provision-e2e'; then
  fail "exaustao total: lane seguiu para o run em vez de abortar antes"
else
  ok "exaustao total: abortou antes de criar run/copia"
fi

PARTIAL172_FILE="$FALLBACK_STUB_DIR/partial172.txt"
printf '172.16.0.0/20\n' > "$PARTIAL172_FILE"
OUT=$(E2E_NO_VPN=1 E2E_PROVISION_MEDIA_POOL=172.16 STUB_SUBNETS_FILE="$PARTIAL172_FILE" PATH="$FALLBACK_STUB_DIR:$PATH" bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "0" ] \
   && printf '%s' "$OUT" | grep -qF 'media_net com a subnet injetada (172.16.16.0/24) e sem subnet extra'; then
  ok "overlap parcial em 172.16.0.0/20: primeira /24 livre e 172.16.16.0/24 (rc=0)"
else
  fail "overlap parcial em 172.16.0.0/20: esperado 172.16.16.0/24 (rc=$RC; media=$(printf '%s' "$OUT" | grep 'media_net' | tr '\n' ' '))"
fi
rm -rf "$FALLBACK_STUB_DIR"

# --- 4o. guarda de disco pre-up: abaixo do piso aborta nomeada sem container --
# Sem tocar em container: o teto absurdo reprova ANTES do `up`; o output tem de
# nomear o piso e o resumo nao pode ter passado por `up -d`.
OUT=$(E2E_NO_VPN=1 E2E_REAL_UP=1 E2E_PROVISION_UP_MIN_DISK_KB=999999999999 bash "$LANE" 2>&1); RC=$?
_PROJ=$(printf '%s\n' "$OUT" | sed -n 's/^  projeto=\([^ ]*\) .*/\1/p' | head -1)
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'disco insuficiente para o up real' \
   && printf '%s' "$OUT" | grep -q '999999999999 KiB' \
   && printf '%s' "$OUT" | grep -q 'nenhum container criado' \
   && ! printf '%s' "$OUT" | grep -q 'docker compose up -d exit 0' \
   && [ "${_PROJ:-}" != "" ]; then
  _left_up=$(docker ps -a --format '{{.Names}}' --filter "label=com.docker.compose.project=$_PROJ" 2>/dev/null | wc -l)
  if [ "${_left_up:-0}" = "0" ]; then
    ok "disco insuficiente pre-up: aborta nomeado sem criar container (rc=$RC, projeto $_PROJ)"
  else
    fail "disco insuficiente pre-up: criou ${_left_up} container(s) do projeto $_PROJ"
  fi
else
  fail "disco insuficiente pre-up: esperado FAIL nomeando o piso e nenhum up (rc=$RC)"
fi
unset _PROJ _left_up

# --- 4p/4q/4r. real-up com stubs de docker/curl (sem container real): --------
# O docker stub delega tudo ao /usr/bin/docker EXCETO `compose up/down`,
# `volume ls`, `ps -a`, `inspect` de container e `logs`; o curl stub responde
# 200. Assim a lane roda renders/config reais e exercita o caminho real-up
# (disco, saude nomeada, teardown assertado, falha nomeada, E2E_KEEP) sem
# subir container nenhum.
REAL_STUB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-realup-stub.XXXXXX")
REAL_STUB_LOG="$REAL_STUB_DIR/docker.calls"
cat > "$REAL_STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
case "$1" in
  compose)
    case " $* " in
      *" up -d "*)
        if [ "${STUB_UP_FAIL:-0}" = "1" ]; then
          echo "Error response from daemon: pull access denied for ghcr.io/ravileal/nervature:local" >&2
          exit 1
        fi
        exit 0 ;;
      *" down "*)
        exit 0 ;;
    esac
    exec /usr/bin/docker "$@" ;;
  volume) exit 0 ;;
  ps) exit 0 ;;
  inspect)
    case "${@: -1}" in
      *-hub) [ "${STUB_UP_FAIL:-0}" = "1" ] && echo restarting || echo running ;;
      *) echo running ;;
    esac
    exit 0 ;;
  logs)
    echo "stub log line for ${@: -1}"
    exit 0 ;;
  *) exec /usr/bin/docker "$@" ;;
esac
STUB
cat > "$REAL_STUB_DIR/curl" <<'STUB'
#!/usr/bin/env bash
echo 200
exit 0
STUB
chmod +x "$REAL_STUB_DIR/docker" "$REAL_STUB_DIR/curl"

# 4p. GREEN do caminho real-up: disco pre-up, saude nomeada por servico (hub na
# rota do nginx, anideck 200 na raiz via nginx, transmission no endpoint web,
# nginx na porta) e teardown assertado (zero containers, portas livres).
: > "$REAL_STUB_LOG"
OUT=$(PATH="$REAL_STUB_DIR:$PATH" STUB_LOG="$REAL_STUB_LOG" E2E_NO_VPN=1 E2E_REAL_UP=1 E2E_PROVISION_HEALTH_TIMEOUT=5 bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "0" ]; then ok "real-up stub: exit 0 (rc=0)"; else fail "real-up stub: esperado exit 0 (rc=$RC)"; fi
if printf '%s' "$OUT" | grep -q 'disco pre-up:' && printf '%s' "$OUT" | grep -q 'KiB livres em'; then
  ok "real-up stub: guarda de disco pre-up medida e logada"
else fail "real-up stub: sem linha 'disco pre-up: ... KiB livres em'"; fi
if printf '%s' "$OUT" | grep -q 'docker compose up -d exit 0'; then
  ok "real-up stub: up -d registrado"
else fail "real-up stub: sem 'docker compose up -d exit 0'"; fi
for _svcprobe in \
  'saude nginx: porta .* respondendo' \
  'saude hub: rota do nginx HTTP 200' \
  'saude anideck: raiz via nginx HTTP 200' \
  'saude transmission: endpoint web via nginx HTTP 200'; do
  if printf '%s' "$OUT" | grep -qE "$_svcprobe"; then ok "real-up stub: saude nomeada ($_svcprobe)"
  else fail "real-up stub: saude nomeada ausente ($_svcprobe)"; fi
done
unset _svcprobe
if printf '%s' "$OUT" | grep -qF 'teardown: zero containers do projeto' \
   && printf '%s' "$OUT" | grep -qF 'teardown: portas alocadas livres'; then
  ok "real-up stub: teardown assertou zero containers e portas livres"
else fail "real-up stub: asserts de teardown ausentes"; fi
if grep -qE 'compose .* down -v --remove-orphans' "$REAL_STUB_LOG"; then
  ok "real-up stub: teardown chamou down -v --remove-orphans"
else fail "real-up stub: nao chamou down -v --remove-orphans (chamadas: $(tr '\n' ';' < "$REAL_STUB_LOG"))"; fi
if printf '%s' "$OUT" | grep -qF 'ok: temp removido'; then
  ok "real-up stub: temp removido no fim"
else fail "real-up stub: temp nao removido no fim"; fi

# 4q. FAIL nomeado + cauda de log: up falha com hub em restarting -> a lane
# reprova nomeando hub, imprime a cauda do log dele no stderr e ainda derruba o
# projeto no teardown (down chamado + audit de zero containers).
: > "$REAL_STUB_LOG"
OUT=$(PATH="$REAL_STUB_DIR:$PATH" STUB_LOG="$REAL_STUB_LOG" STUB_UP_FAIL=1 E2E_NO_VPN=1 E2E_REAL_UP=1 E2E_PROVISION_HEALTH_TIMEOUT=5 bash "$LANE" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'docker compose up -d falhou' \
   && printf '%s' "$OUT" | grep -q 'hub:restarting'; then
  ok "real-up stub falha: reprova nomeando o servico hub (rc=$RC)"
else fail "real-up stub falha: esperado exit!=0 nomeando hub:restarting (rc=$RC)"; fi
if printf '%s' "$OUT" | grep -qF -- '--- cauda do log de hub' \
   && printf '%s' "$OUT" | grep -qF 'stub log line for'; then
  ok "real-up stub falha: imprime cauda do log do hub no stderr"
else fail "real-up stub falha: sem cauda do log do hub"; fi
if grep -qE 'compose .* down -v --remove-orphans' "$REAL_STUB_LOG" \
   && printf '%s' "$OUT" | grep -qF 'teardown: zero containers do projeto'; then
  ok "real-up stub falha: teardown roda mesmo em falha"
else fail "real-up stub falha: teardown nao rodou em falha"; fi

# 4r. E2E_KEEP=1 escapa explicitamente o teardown: nao chama down, nao asserta
# zero containers, loga o comando manual e preserva o temp para inspecao.
: > "$REAL_STUB_LOG"
OUT=$(PATH="$REAL_STUB_DIR:$PATH" STUB_LOG="$REAL_STUB_LOG" E2E_NO_VPN=1 E2E_REAL_UP=1 E2E_KEEP=1 E2E_PROVISION_HEALTH_TIMEOUT=5 bash "$LANE" 2>&1); RC=$?
_KEEP_TMP=$(printf '%s\n' "$OUT" | sed -n 's/.*temp preservado para inspecao: //p' | tail -1)
if [ "$RC" = "0" ] && printf '%s' "$OUT" | grep -qF 'E2E_KEEP=1 — teardown pulado explicitamente'; then
  ok "E2E_KEEP=1: pula teardown explicitamente (rc=0)"
else fail "E2E_KEEP=1: esperado skip explicitamente com rc=0 (rc=$RC)"; fi
if ! grep -qE 'compose .* down' "$REAL_STUB_LOG" \
   && ! printf '%s' "$OUT" | grep -qF 'teardown: zero containers do projeto'; then
  ok "E2E_KEEP=1: nao chama down nem asserta zero containers (negativa)"
else fail "E2E_KEEP=1: chamou down/assertou teardown indevidamente"; fi
if [ -n "$_KEEP_TMP" ] && [ -d "$_KEEP_TMP" ]; then
  ok "E2E_KEEP=1: temp preservado para inspecao ($_KEEP_TMP)"
else fail "E2E_KEEP=1: temp nao preservado (path='${_KEEP_TMP:-?}')"; fi
_BACKUP_DIR="$_KEEP_TMP/stack/hub-data/backups"
if [ -d "$_BACKUP_DIR" ] && [ "$(stat -c %a "$_BACKUP_DIR" 2>/dev/null || echo ?)" = "777" ]; then
  ok "temp: hub-data/backups nasce pre-criado 0777 (hub root nao bloqueia o rm do runner 1001)"
else
  fail "temp: hub-data/backups ausente ou sem modo 777 (path=$_BACKUP_DIR modo=$(stat -c %a "$_BACKUP_DIR" 2>/dev/null || echo ?))"
fi
unset _BACKUP_DIR
[ -n "$_KEEP_TMP" ] && rm -rf "$_KEEP_TMP"
unset _KEEP_TMP
rm -rf "$REAL_STUB_DIR"

# --- 5. GREEN config-only NOS TRES flavors (sem E2E_REAL_UP) ----------------
green_flavor() { # <flavor> <binds> <stack do events> <nome LAN> <services exatos> [<imagem do anideck>]
  local f="$1" exp="$2" stack="$3" lan="$4" svcs="$5" img="${6:-}" out rc
  out=$(E2E_FLAVOR="$f" E2E_NO_VPN=1 bash "$LANE" 2>&1); rc=$?
  if [ "$rc" = "0" ]; then ok "GREEN config-only exit 0 (flavor $f)"
  else fail "GREEN config-only exit 0 (flavor $f, veio rc=$rc)"; fi
  if [ -n "$img" ]; then
    if printf '%s' "$out" | grep -qF "imagem do anideck == manifesto ($img) e render sem o checkout do host"; then
      ok "GREEN flavor $f: imagem do anideck == manifesto ($img), render sem o checkout do host"
    else
      fail "GREEN flavor $f: esperado 'imagem do anideck == manifesto ($img)' (veio: $(printf '%s' "$out" | grep 'imagem do anideck' || echo nenhum))"
    fi
  else
    if printf '%s' "$out" | grep -qF "flavor $f sem service anideck e render sem o checkout do host"; then
      ok "GREEN flavor $f: sem service anideck e render sem o checkout do host"
    else
      fail "GREEN flavor $f: esperado 'sem service anideck e render sem o checkout do host' (veio: $(printf '%s' "$out" | grep 'sem service anideck' || echo nenhum))"
    fi
  fi
  if printf '%s' "$out" | grep -q "binds do fileset $f == lista pinada (esperado x$exp"; then
    ok "GREEN flavor $f: binds do fileset == lista pinada (x$exp)"
  else
    fail "GREEN flavor $f: esperado 'binds do fileset $f == lista pinada (esperado x$exp' (veio: $(printf '%s' "$out" | grep 'binds do fileset' || echo nenhum))"
  fi
  if printf '%s' "$out" | grep -qF "services do flavor == lista pinada ($svcs)"; then
    ok "GREEN flavor $f: services do flavor == lista pinada ($svcs)"
  else
    fail "GREEN flavor $f: esperado 'services do flavor == lista pinada ($svcs)' (veio: $(printf '%s' "$out" | grep 'services do flavor' || echo nenhum))"
  fi
  if printf '%s' "$out" | grep -qE "media_net com a subnet injetada \((172\.[0-9.]+/24|10\.[0-9.]+/16)\)"; then
    ok "GREEN flavor $f: media_net com a subnet injetada e sem subnet extra"
  else
    fail "GREEN flavor $f: esperado 'media_net com a subnet injetada (172.*/24 ou 10.*/16)' (veio: $(printf '%s' "$out" | grep 'media_net' || echo nenhum))"
  fi
  if printf '%s' "$out" | grep -q "events: ./events.json gerado (stack=$stack"; then
    ok "GREEN flavor $f: events renderizado com --stack $stack (do manifesto)"
  else
    fail "GREEN flavor $f: events nao renderizou com --stack $stack"
  fi
  if printf '%s' "$out" | grep -q "default_server no bloco do flavor: $lan.localhost"; then
    ok "GREEN flavor $f: default_server no bloco do flavor ($lan.localhost)"
  else
    fail "GREEN flavor $f: default_server nao esta no bloco $lan.localhost"
  fi
  if printf '%s' "$out" | grep -q "$lan.e2e.local"; then
    ok "GREEN flavor $f: nome LAN sem sufixo ($lan.e2e.local, LAN_DOMAIN_SUFFIX vazio)"
  else
    fail "GREEN flavor $f: esperado $lan.e2e.local no output (sufixo LAN deveria ser vazio)"
  fi
  if printf '%s' "$out" | grep -q "RESULTADO provision-e2e: flavor=$f .*modo=config-only"; then
    ok "GREEN flavor $f: resumo declara flavor e modo config-only"
  else
    fail "GREEN flavor $f: resumo sem 'flavor=$f ... modo=config-only'"
  fi
}
green_flavor anideck 13 headless anime "anideck hub nginx transmission" "$PIN_IMAGE"
green_flavor plex 15 plex plex "hub nginx plex seerr sonarr transmission" ""
green_flavor jellyfin 14 jellyfin jellyfin "hub jellyfin nginx seerr sonarr transmission" ""
unset -f green_flavor

# --- 5c. compose aceita MEDIA_NET_SUBNET setada E nao setada (sem default) ---
# Os tres filesets do manifesto renderizam nos dois modos: com a variavel no
# ambiente a media_net carrega a subnet injetada; sem ela o render nao carrega
# subnet nenhuma (ipam.config [{}], lido aqui como ''). Correcao nomeada da
# expectativa (nao relaxamento): o commit 77d3667 removeu deliberadamente o
# default 172.31.0.0/24 do compose ("leave media_net subnet to the
# implementing runtime") — quem aloca e injeta e' o runtime (lane em
# scripts/e2e-provision.sh, engine via MEDIA_NET_SUBNET em docker_adapter.rs),
# logo esperar 172.31.0.0/24 sem a variavel ficou stale desde esse commit.
# Nada sobe: e' `config`.
SUBNET_COPY=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-subnet.XXXXXX")
trap 'rm -rf "$SUBNET_COPY"' EXIT
(cd "$ROOT" && tar -cf - --exclude='./.git' --exclude='*/node_modules' --exclude='*/__pycache__' .) \
  | tar -xf - -C "$SUBNET_COPY"
mkdir -p "$SUBNET_COPY/media" "$SUBNET_COPY/downloads" "$SUBNET_COPY/hub-data"
printf '%s\n' \
  "MEDIA_DIR=$SUBNET_COPY/media" \
  "DOWNLOAD_DIR=$SUBNET_COPY/downloads" \
  "STACK=headless" "ANIME=1" "HUB=1" "PTBR_SUBS=0" "PLAYER=0" "VPN=none" \
  "NAME_PREFIX=e2e-subnet-" "COMPOSE_PROJECT_NAME=e2e-subnet" \
  "ANIME_DATA=$SUBNET_COPY/media" "HUB_DATA=$SUBNET_COPY/hub-data" \
  "ANIME_IMAGE=$PIN_IMAGE" \
  "HUB_EVENTS=$SUBNET_COPY/events.json" "HUB_PROXY_FILE=$SUBNET_COPY/proxy.json" \
  "HUB_SCRIPTS_DIR=$SUBNET_COPY/executor/scripts" \
  "MEDIA_NET_SUBNET=" > "$SUBNET_COPY/.env"
_SUBNET_ROWS=$(python3 - "$SUBNET_COPY" <<'PY'
import json, os, subprocess, sys, yaml
root = sys.argv[1]
spec = yaml.safe_load(open(os.path.join(root, "provision.yaml"), encoding="utf-8"))
for flavor, prof in (spec.get("profiles") or {}).items():
    files = list(prof.get("compose_files") or []) + ["docker-compose.nginx-conf.yml"]
    args = ["docker", "compose", "--project-directory", root]
    for f in files:
        args += ["-f", os.path.join(root, f)]
    for mode, want in (("setada", "172.16.77.0/24"), ("nao-setada", "")):
        env = {k: v for k, v in os.environ.items() if k != "MEDIA_NET_SUBNET"}
        if mode == "setada":
            env["MEDIA_NET_SUBNET"] = want
        p = subprocess.run(args + ["config", "--format", "json"], cwd=root, env=env,
                           capture_output=True, text=True)
        subnet = ""
        if p.returncode == 0:
            try:
                data = json.loads(p.stdout)
                net = (data.get("networks") or {}).get("media_net") or {}
                cfg = (net.get("ipam") or {}).get("config") or []
                subnet = " ".join(c.get("subnet") or "" for c in cfg if isinstance(c, dict))
            except Exception:  # noqa: BLE001 - report como divergencia, nunca traceback
                subnet = "?"
        print(f"{flavor}|{mode}|{p.returncode}|{subnet}|{want}")
PY
)
while IFS='|' read -r _f _m _rc _sub _want; do
  [ -n "$_f" ] || continue
  _want_show="$_want"
  [ -n "$_want_show" ] || _want_show='<vazia: sem subnet no render, runtime injeta>'
  if [ "$_rc" = "0" ] && [ "$_sub" = "$_want" ]; then
    ok "compose config flavor $_f com MEDIA_NET_SUBNET $_m: media_net=$_want_show (rc=0)"
  else
    fail "compose config flavor $_f com MEDIA_NET_SUBNET $_m: esperado $_want_show, veio rc=$_rc subnet='${_sub:-?}'"
  fi
done <<< "$_SUBNET_ROWS"
unset _SUBNET_ROWS _f _m _rc _sub _want _want_show
rm -rf "$SUBNET_COPY"
trap - EXIT

# --- 5b. VPN com fixture (sem rede): conjunto pinado inclui o service vpn -----
# Caminho real de registo do WARP (sem fixture): exercitado historicamente pelo
# default anideck, NAO entra no contrato — os casos daqui nao dependem de rede.
vpn_flavor() { # <flavor> <binds brutos> <services exatos>
  local f="$1" exp="$2" svcs="$3" out rc
  out=$(E2E_FLAVOR="$f" E2E_WARP_CONF_FIXTURE="$WARP_FIXTURE" bash "$LANE" 2>&1); rc=$?
  if [ "$rc" = "0" ]; then ok "GREEN VPN+fixture exit 0 (flavor $f)"
  else fail "GREEN VPN+fixture exit 0 (flavor $f, veio rc=$rc)"; fi
  if printf '%s' "$out" | grep -qF "services do flavor == lista pinada ($svcs vpn)"; then
    ok "GREEN VPN+fixture flavor $f: services incluem vpn ($svcs vpn)"
  else
    fail "GREEN VPN+fixture flavor $f: esperado 'services do flavor == lista pinada ($svcs vpn)' (veio: $(printf '%s' "$out" | grep 'services do flavor' || echo nenhum))"
  fi
  if printf '%s' "$out" | grep -q "binds do fileset $f == lista pinada (esperado x$exp"; then
    ok "GREEN VPN+fixture flavor $f: binds com stack/vpn (x$exp)"
  else
    fail "GREEN VPN+fixture flavor $f: esperado binds x$exp (veio: $(printf '%s' "$out" | grep 'binds do fileset' || echo nenhum))"
  fi
  if printf '%s' "$out" | grep -q 'semeado da fixture' \
     && ! printf '%s' "$out" | grep -q 'warp.conf written'; then
    ok "GREEN VPN+fixture flavor $f: warp.conf veio da fixture (sem registo real)"
  else
    fail "GREEN VPN+fixture flavor $f: esperado seed da fixture e nenhum 'warp.conf written'"
  fi
}
vpn_flavor anideck 14 "anideck hub nginx transmission"
vpn_flavor plex 16 "hub nginx plex seerr sonarr transmission"
vpn_flavor jellyfin 15 "hub jellyfin nginx seerr sonarr transmission"
unset -f vpn_flavor
rm -rf "$WARP_FIXTURE_DIR"

OUT=$(E2E_NO_VPN=1 bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "0" ]; then ok "GREEN config-only exit 0 (default anideck)"; else fail "GREEN config-only exit 0 (veio rc=$RC)"; fi
if printf '%s' "$OUT" | grep -qi 'config-only'; then
  ok "output declara o modo config-only"
else
  fail "output declara o modo config-only"
fi
if printf '%s' "$OUT" | grep -q 'E2E_REAL_UP'; then
  ok "output nomeia E2E_REAL_UP como o opt-in do up real"
else
  fail "output nomeia E2E_REAL_UP como o opt-in do up real"
fi

# --- 6. ci-local: modo novo sem quebrar os existentes ------------------------
check_contains "$CI_LOCAL" 'run_provision' "ci-local define run_provision"
check_contains "$CI_LOCAL" 'provision)' "ci-local tem o modo provision"
check_contains "$CI_LOCAL" 'anideck) real_up=1 ;;' "ci-local provision: anideck roda real-up por padrao"
check_contains "$CI_LOCAL" 'plex|jellyfin) real_up=0 ;;' "ci-local provision: plex/jellyfin seguem opt-in"
check_contains "$CI_LOCAL" "E2E_REAL_UP='\$real_up'" "ci-local provision passa o real-up decidido por flavor"
check_contains "$CI_LOCAL" "E2E_FLAVOR='\$flavor'" "ci-local provision repassa o flavor escolhido"
check_contains "$CI_LOCAL" "E2E_KEEP='\${E2E_KEEP:-}'" "ci-local provision repassa E2E_KEEP"
for mode in 'journey)' 'cases)' 'anime)' 'run_journey' 'run_cases' 'run_anime'; do
  check_contains "$CI_LOCAL" "$mode" "ci-local mantem: $mode"
done
if bash -n "$CI_LOCAL" 2>/dev/null; then ok "bash -n no ci-local"; else fail "bash -n no ci-local"; fi

# --- 7. wiring E2E_DOWNLOAD (DL-01..13): recusas, cena Node e DL-10 ----------
# Contrato do modo novo (spec 2026-12-14 + extracao Node decidida pelo
# operador): a lane shell mante'm validacao/recusas e ciclo de vida e chama o
# driver scripts/e2e-download-scene.mjs apos a saude; E2E_DOWNLOAD=1 exige
# E2E_REAL_UP=1 no mesmo run e so' vale no flavor anideck; as afirmacoes da
# cena imprimem o rotulo DL-xx da regra; e PLAYER=0 propaga PLAYER_ENABLED=0
# ao tracker (DL-10). As recusas rodam com stubs de docker/curl (mesmo padrao
# de 4p): antes da implementacao da lane elas nunca viram `up` real.
DL_STUB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-download-stub.XXXXXX")
DL_STUB_LOG="$DL_STUB_DIR/docker.calls"
cat > "$DL_STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
case "$1" in
  compose)
    case " $* " in
      *" up -d "*) exit 0 ;;
      *" down "*) exit 0 ;;
    esac
    exec /usr/bin/docker "$@" ;;
  volume) exit 0 ;;
  ps) exit 0 ;;
  inspect) echo running; exit 0 ;;
  logs) echo "stub log line"; exit 0 ;;
  *) exec /usr/bin/docker "$@" ;;
esac
STUB
cat > "$DL_STUB_DIR/curl" <<'STUB'
#!/usr/bin/env bash
echo 200
exit 0
STUB
chmod +x "$DL_STUB_DIR/docker" "$DL_STUB_DIR/curl"
: > "$DL_STUB_LOG"

# 7a. E2E_DOWNLOAD sem E2E_REAL_UP no mesmo run: recusa exit 2 nomeando os dois
# opts, antes de criar temp/container.
_before=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
OUT=$(env -u E2E_REAL_UP PATH="$DL_STUB_DIR:$PATH" STUB_LOG="$DL_STUB_LOG" E2E_NO_VPN=1 E2E_DOWNLOAD=1 bash "$LANE" 2>&1); RC=$?
_after=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'E2E_DOWNLOAD' && printf '%s' "$OUT" | grep -q 'E2E_REAL_UP' && [ "$_before" = "$_after" ]; then
  ok "DL wiring: E2E_DOWNLOAD=1 sem E2E_REAL_UP=1 recusado (exit 2 nomeando os dois opts, nada criado)"
else
  fail "DL wiring: E2E_DOWNLOAD=1 sem E2E_REAL_UP=1 tinha de recusar exit 2 nomeando os dois opts (rc=$RC)"
fi
unset _before _after

# 7b. E2E_DOWNLOAD fora do flavor anideck (mesmo com real-up): recusa exit 2
# nomeando o modo e o flavor valido, antes de qualquer `up`.
for _dl_bad_flavor in plex jellyfin; do
  _before=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
  : > "$DL_STUB_LOG"
  OUT=$(PATH="$DL_STUB_DIR:$PATH" STUB_LOG="$DL_STUB_LOG" E2E_FLAVOR="$_dl_bad_flavor" E2E_NO_VPN=1 E2E_REAL_UP=1 E2E_DOWNLOAD=1 bash "$LANE" 2>&1); RC=$?
  _after=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
  if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'E2E_DOWNLOAD' && printf '%s' "$OUT" | grep -q 'anideck' && [ "$_before" = "$_after" ] && ! grep -qE 'compose .* up -d' "$DL_STUB_LOG"; then
    ok "DL wiring: E2E_DOWNLOAD=1 no flavor $_dl_bad_flavor recusado (exit 2 nomeando anideck, nenhum up, nada criado)"
  else
    fail "DL wiring: E2E_DOWNLOAD=1 no flavor $_dl_bad_flavor tinha de recusar exit 2 nomeando anideck (rc=$RC)"
  fi
done
unset _before _after _dl_bad_flavor

# 7b2. E2E_PROVISIONER=1 sem E2E_DOWNLOAD=1: recusa exit 2 nomeando os dois
# opts, antes de criar temp/container (o modo gated exige a cena do run).
_before=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
OUT=$(env -u E2E_DOWNLOAD -u E2E_REAL_UP E2E_PROVISIONER=1 bash "$LANE" 2>&1); RC=$?
_after=$(ls -d "${TMPDIR:-/tmp}"/pe2e-run.* 2>/dev/null | wc -l)
if [ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q 'E2E_PROVISIONER' && printf '%s' "$OUT" | grep -q 'E2E_DOWNLOAD' && [ "$_before" = "$_after" ]; then
  ok "DL wiring: E2E_PROVISIONER=1 sem E2E_DOWNLOAD=1 recusado (exit 2 nomeando os dois, nada criado)"
else
  fail "DL wiring: E2E_PROVISIONER=1 sem E2E_DOWNLOAD=1 tinha de recusar exit 2 nomeando os dois (rc=$RC)"
fi
unset _before _after

# 7c. interruptor, rotulos DL-01..13 e o RESULTADO final moram no driver Node
# da cena; a lane o chama (contrato de integracao refinado: envs PROJECT,
# RUN_DIR, MEDIA_DIR_LANE, DOWNLOAD_DIR_LANE e E2E_DOWNLOAD_*; driver fecha
# com RESULTADO + JSON em $RUN_DIR/dl-result.json, exit != 0 se fails > 0; a
# lane soma o RESULTADO uma vez e falha nomeada se ele nao vier/parsear) e a
# cena nao existe mais no shell. Pos-freeze do SDK piloto (nervature), as
# needles do consumo DL-04 (entrega ao hub) e DL-13 (timeline/trace) entram
# neste bloco com os nomes congelados anunciados pelo manager.
SCENE="$ROOT/scripts/e2e-download-scene.mjs"
check_contains "$LANE" 'e2e-download-scene.mjs' "DL wiring: lane chama o driver Node e2e-download-scene.mjs (contrato de integracao)"
check_contains "$SCENE" 'E2E_DOWNLOAD' "DL wiring: cena Node cita o interruptor E2E_DOWNLOAD"
for _dl in DL-01 DL-02 DL-03 DL-04 DL-05 DL-06 DL-07 DL-08 DL-09 DL-10 DL-11 DL-12 DL-13; do
  check_contains "$SCENE" "$_dl" "DL wiring: rotulo $_dl nas afirmacoes da cena Node"
done
check_contains "$SCENE" 'RESULTADO' "DL wiring: cena Node fecha com RESULTADO (checks/fails do driver)"
check_contains "$SCENE" 'dl-result.json' "DL wiring: cena Node grava o JSON do resultado em dl-result.json"
check_contains "$SCENE" 'MEDIA_DIR_LANE' "DL wiring: cena Node recebe MEDIA_DIR_LANE no env"
check_contains "$SCENE" 'DOWNLOAD_DIR_LANE' "DL wiring: cena Node recebe DOWNLOAD_DIR_LANE no env"
check_contains "$LANE" 'E2E_PROVISIONER' "DL wiring: lane tem o modo gated E2E_PROVISIONER"
check_contains "$LANE" '/nerv/run' "DL wiring: orquestracao dispara o setup-apply via POST /nerv/run"
check_contains "$LANE" 'E2E_PIPELINE_RUN_ID' "DL wiring: lane passa E2E_PIPELINE_RUN_ID ao driver"
check_contains "$LANE" 'normalize_stack_endpoint' "DL wiring: normalizacao v2 espera assentamento (vpn+app healthy, IP estavel) antes do restart"
check_contains "$LANE" 'ip_estavel' "DL wiring: normalizacao exige IP estavel do anideck entre sondas antes do restart"
check_contains "$LANE" 'docker restart' "DL wiring: normalizacao reinicia so' o nginx uma vez"
check_contains "$LANE" 'E2E_PROVISION_MANIFEST' "DL wiring: disparo gated aceita manifesto alternativo por env (copia temporaria do dual)"
check_absent "$ROOT/nerv.json" '"ANIME_IMAGE"' "DL wiring: manifesto nao expoe input ANIME_IMAGE (imagem vem do perfil provision.yaml)"
# --- wiring do perfil VPN mockado (templates/lane; selecao gated pelo
# mecanismo generico EXTRA_COMPOSE_FILES do engine — o overlay entra no
# fileset so quando a lane o declara no disparo mock; o profile real nunca
# o referencia, e a ausencia abaixo pina o caminho real intocado).
check_contains "$ROOT/docker-compose.vpn-mock.yml" 'nervature/wg-mock:local' "mock wiring: overlay define o servico wg-mock com a imagem derivada local"
check_contains "$ROOT/docker-compose.vpn-mock.yml" '10.255.255.0/24' "mock wiring: rede paralela efemera wgmock_net no overlay"
check_contains "$ROOT/docker-compose.vpn-mock.yml" '10.255.255.2' "mock wiring: servidor wg-mock com IP estatico interno .2 (sem porta no host)"
check_contains "$ROOT/docker-compose.vpn-mock.yml" 'gw_priority: 100' "mock wiring: gluetun com wgmock_net como gateway primario (gw_priority; override de ordem nao sobrevive ao append do engine — provado no render)"
check_contains "$ROOT/docker-compose.vpn-mock.yml" 'WG_MOCK_DIR' "mock wiring: conf do servidor montado de WG_MOCK_DIR (diretorio efemero da lane)"
check_contains "$ROOT/docker-compose.vpn-mock.yml" 'service_healthy' "mock wiring: vpn so sobe apos wg-mock healthy"
check_contains "$ROOT/wg-mock/Dockerfile" 'FROM alpine' "mock wiring: imagem derivada do alpine presente (nenhum pull de imagem dedicada)"
check_contains "$ROOT/wg-mock/Dockerfile" 'wireguard-tools' "mock wiring: imagem instala wireguard-tools via apk"
check_contains "$ROOT/wg-mock/Dockerfile" 'dnsmasq' "mock wiring: imagem instala dnsmasq (DNS local do tunel)"
check_contains "$ROOT/wg-mock/entrypoint.sh" 'wg setconf' "mock wiring: entrypoint programa a interface wg via wg setconf"
check_contains "$ROOT/wg-mock/entrypoint.sh" 'MASQUERADE' "mock wiring: entrypoint instala NAT de saida do tunel p/ egress da bridge"
check_contains "$ROOT/wg-mock/entrypoint.sh" 'dnsmasq' "mock wiring: entrypoint sobe dnsmasq local na iface do tunel"
check_contains "$ROOT/scripts/wg-mock-gen.py" 'X25519' "mock wiring: gerador de chaves efemeras X25519 da lane"
check_contains "$ROOT/scripts/wg-mock-gen.py" 'ListenPort = 51820' "mock wiring: conf do servidor escuta na porta interna do tunel"
check_contains "$ROOT/scripts/wg-mock-gen.py" 'Endpoint = ' "mock wiring: conf do peer nasce com Endpoint interno campo a campo"
check_contains "$LANE" 'E2E_VPN_MOCK' "mock wiring: lane tem o interruptor E2E_VPN_MOCK (default desligado)"
check_contains "$LANE" 'E2E_DOWNLOAD_SCENE' "gate-only wiring: lane tem o interruptor E2E_DOWNLOAD_SCENE (0=gate sem cena no gated)"
check_contains "$LANE" 'wg-mock-gen.py' "mock wiring: lane gated gera chaves efemeras via wg-mock-gen.py"
check_contains "$LANE" 'destroy_wg_mock_keys' "mock wiring: lane destroi as chaves do mock no teardown com assercao"
check_contains "$LANE" '"VPN_CONF"' "mock wiring: disparo gated declara VPN_CONF (ramo custom do ensure)"
check_contains "$LANE" '"WG_MOCK_DIR"' "mock wiring: disparo gated declara WG_MOCK_DIR (bind do servidor)"
check_contains "$ROOT/nerv.json" '"VPN_MOCK"' "mock wiring: manifesto declara o input VPN_MOCK"
check_contains "$ROOT/nerv.json" '"name": "VPN"' "vpn wiring: manifesto declara o input VPN (opt-in)"
check_contains "$ROOT/nerv.json" '"label": "VPN (opt-in)"' "vpn wiring: VPN rotulado opt-in no manifesto"
check_contains "$ROOT/nerv.json" '"value": "none", "label": "Off (default)"' "vpn wiring: VPN desligada e o default declarado"
check_contains "$ROOT/nerv.json" '"VPN_CONF"' "mock wiring: manifesto declara o input VPN_CONF"
check_contains "$ROOT/nerv.json" '"WG_MOCK_DIR"' "mock wiring: manifesto declara o input WG_MOCK_DIR"
check_contains "$LANE" '"EXTRA_COMPOSE_FILES":"docker-compose.vpn-mock.yml"' "mock wiring: disparo gated anexa o overlay mock via EXTRA_COMPOSE_FILES generico"
check_contains "$ROOT/nerv.json" '"EXTRA_COMPOSE_FILES"' "mock wiring: manifesto declara o input EXTRA_COMPOSE_FILES"
check_absent "$ROOT/provision.yaml" 'vpn-mock' "mock wiring: profile real NAO referencia o overlay mock (selecao so via EXTRA_COMPOSE_FILES generico; caminho real intocado)"
check_contains "$LANE" 'docker network rm "${PROJECT}_wgmock_net"' "mock teardown: lane remove a rede wgmock_net do projeto no teardown (gap G1-G3 fechado)"
check_contains "$LANE" 'teardown wg-mock: rede' "mock teardown: lane assevera a ausencia da wgmock_net (zero) com o mock ligado"
check_contains "$ROOT/wg-mock/entrypoint.sh" 'wg setconf wg0 /tmp/wg0-setconf.conf' "mock wiring: entrypoint passa o conf FILTRADO (sem chaves wg-quick-only) ao wg setconf"
# Regressao de formato do setconf (bug G1): o wg setconf rejeita Address/DNS/
# MTU/Table (chaves wg-quick-only). O teste extrai a linha de filtro REAL do
# entrypoint, aplica num fixture com essas linhas e assevera a entrada do
# setconf sem elas (negativa) com ListenPort/PrivateKey/PublicKey/AllowedIPs
# presentes (positiva); o Address original segue no conf p/ o ip addr add.
_WG_ENTRY="$ROOT/wg-mock/entrypoint.sh"
_WG_FIX=$(mktemp -d "${TEST_TMP_PARENT}/pe2e-wgmock-fix.XXXXXX")
if python3 "$ROOT/scripts/wg-mock-gen.py" --dir "$_WG_FIX" >/dev/null 2>&1; then
  sed -i '/^Address =/a DNS = 10.255.254.1\nMTU = 1280\nTable = off' "$_WG_FIX/server.conf"
  _WG_LINE=$(grep -F 'wg0-setconf.conf' "$_WG_ENTRY" | grep -v '^[[:space:]]*#' | head -1)
  _WG_LINE=${_WG_LINE//\$CONF/$_WG_FIX/server.conf}
  _WG_LINE=${_WG_LINE//\/tmp\/wg0-setconf.conf/$_WG_FIX/filtered.conf}
  eval "$_WG_LINE"
  _WG_BAD=$(grep -cE '^(Address|DNS|MTU|Table)[[:space:]]*=' "$_WG_FIX/filtered.conf" || true)
  _WG_GOOD=$(grep -cE '^(ListenPort|PrivateKey|PublicKey|AllowedIPs)[[:space:]]*=' "$_WG_FIX/filtered.conf" || true)
  if [ "$_WG_BAD" = "0" ] && [ "$_WG_GOOD" = "4" ] && grep -q '^Address = 10.255.254.1/24' "$_WG_FIX/server.conf"; then
    ok "mock wiring: filtro do entrypoint remove Address/DNS/MTU/Table do setconf e mantem as chaves validas (Address original preservado p/ ip addr)"
  else
    fail "mock wiring: filtro do entrypoint quebrou o formato do setconf (bad=$_WG_BAD good=$_WG_GOOD)"
  fi
else
  fail "mock wiring: wg-mock-gen.py nao gerou o fixture da regressao de formato"
fi
rm -rf "$_WG_FIX"
unset _WG_ENTRY _WG_FIX _WG_LINE _WG_BAD _WG_GOOD
check_contains "$SCENE" 'nerv-test-sdk/dist/index.js' "DL wiring: cena importa a dist vendored nerv-test-sdk por caminho relativo"
check_contains "$SCENE" 'waitForDelivery' "DL wiring: cena consome SDK waitForDelivery (DL-04 entrega ao hub)"
check_contains "$SCENE" 'traces.get' "DL wiring: cena consome SDK traces.get (DL-13 timeline/trace)"
check_contains "$SCENE" 'waitRun' "DL wiring: cena consome SDK waitRun (setup-apply do provisioner)"
check_contains "$SCENE" 'scope(' "DL wiring: cena abre scope do SDK (teardown idempotente no fim)"
check_contains "$ROOT/scripts/lib/nerv-test-sdk/dist/types.d.ts" 'waitForDelivery' "SDK vendored: tipos congelados expoem waitForDelivery (commit 26d6e44)"
check_contains "$ROOT/scripts/lib/nerv-test-sdk/PROVENANCE.md" '26d6e44' "SDK vendored: proveniencia registra o commit da dist"
unset _dl SCENE
check_contains "$LANE" 'dl-result.json' "DL wiring: lane le o dl-result.json da cena (soma o RESULTADO uma vez, falha nomeada se nao vier)"
check_absent "$LANE" 'run_download_scene' "DL wiring: cena fora do shell (run_download_scene nao existe mais na lane)"
check_absent "$LANE" 'dl_episode_field' "DL wiring: cena fora do shell (dl_episode_field nao existe mais na lane)"
rm -rf "$DL_STUB_DIR"
unset DL_STUB_DIR DL_STUB_LOG

# 7d. DL-10: com PLAYER=0 no .env, o service anideck renderiza PLAYER_ENABLED=0
# (nunca o 1 fixo). Renderiza o fileset do manifesto como na secao 5c, sem subir
# container; PLAYER_ENABLED sai do ambiente do subprocesso para o valor ter de
# vir da propagacao PLAYER -> tracker, nao de vazamento do ambiente do teste.
DL10_COPY=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-dl10.XXXXXX")
trap 'rm -rf "$DL10_COPY"' EXIT
(cd "$ROOT" && tar -cf - --exclude='./.git' --exclude='*/node_modules' --exclude='*/__pycache__' .) \
  | tar -xf - -C "$DL10_COPY"
mkdir -p "$DL10_COPY/media" "$DL10_COPY/downloads" "$DL10_COPY/hub-data"
printf '%s\n' \
  "MEDIA_DIR=$DL10_COPY/media" \
  "DOWNLOAD_DIR=$DL10_COPY/downloads" \
  "STACK=headless" "ANIME=1" "HUB=1" "PTBR_SUBS=0" "PLAYER=0" "VPN=none" \
  "NAME_PREFIX=e2e-dl10-" "COMPOSE_PROJECT_NAME=e2e-dl10" \
  "ANIME_DATA=$DL10_COPY/media" "HUB_DATA=$DL10_COPY/hub-data" \
  "ANIME_IMAGE=$PIN_IMAGE" \
  "HUB_EVENTS=$DL10_COPY/events.json" "HUB_PROXY_FILE=$DL10_COPY/proxy.json" \
  "HUB_SCRIPTS_DIR=$DL10_COPY/executor/scripts" \
  "MEDIA_NET_SUBNET=" > "$DL10_COPY/.env"
_DL10_GOT=$(python3 - "$DL10_COPY" <<'PY'
import json, os, subprocess, sys, yaml
root = sys.argv[1]
spec = yaml.safe_load(open(os.path.join(root, "provision.yaml"), encoding="utf-8"))
files = list((spec.get("profiles") or {}).get("anideck", {}).get("compose_files") or []) \
    + ["docker-compose.nginx-conf.yml"]
args = ["docker", "compose", "--project-directory", root]
for f in files:
    args += ["-f", os.path.join(root, f)]
args += ["config", "--format", "json"]
env = {k: v for k, v in os.environ.items() if k not in ("MEDIA_NET_SUBNET", "PLAYER_ENABLED")}
p = subprocess.run(args, cwd=root, env=env, capture_output=True, text=True)
got = "?"
if p.returncode == 0:
    try:
        data = json.loads(p.stdout)
        svc = ((data.get("services") or {}).get("anideck") or {})
        e = svc.get("environment")
        if isinstance(e, dict):
            got = str(e.get("PLAYER_ENABLED"))
        elif isinstance(e, list):
            got = "?"
            for item in e:
                if isinstance(item, str) and item.startswith("PLAYER_ENABLED="):
                    got = item.split("=", 1)[1]
    except Exception:  # noqa: BLE001 - report como divergencia, nunca traceback
        got = "?"
else:
    got = "rc=%s" % p.returncode
print(got)
PY
)
if [ "$_DL10_GOT" = "0" ]; then
  ok "DL-10: PLAYER=0 renderiza PLAYER_ENABLED=0 no tracker"
else
  fail "DL-10: PLAYER=0 tinha de renderizar PLAYER_ENABLED=0 no tracker (veio '${_DL10_GOT:-?}')"
fi
check_absent "$ROOT/docker-compose.anime.yml" 'PLAYER_ENABLED: 1' "DL-10: compose do anime sem o 1 fixo de PLAYER_ENABLED"
rm -rf "$DL10_COPY"
trap - EXIT
unset _DL10_GOT

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
