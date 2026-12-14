#!/usr/bin/env bash
# ============================================================
# provision-e2e.test.sh — contrato leve da lane scripts/e2e-provision.sh
#
# A lane prova, numa copia temporaria e descartavel do repo, que os artefatos
# pre-up do flavor AniDeck/headless existem com o tipo certo ANTES de qualquer
# `docker compose up` (events.json regular — nunca diretorio criado pelo
# daemon —, transmission/config/settings.json do template, a cadeia do conf
# do nginx, vpn/warp.conf, binds de diretorio). Este teste pinos o contrato:
# recusa de producao, flags, lista de artefatos, RED nomeado sem um artefato
# e GREEN config-only. Nao sobe container nenhum: E2E_NO_VPN=1 nos runs
# dinamicos (o caminho com warp e' exercitado pela lane default, fora daqui).
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
LANE="$ROOT/scripts/e2e-provision.sh"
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

# --- 1. a lane existe, e' executavel e sintaticamente valida -----------------
if [ -x "$LANE" ]; then ok "lane $LANE existe e e' executavel"; else fail "lane $LANE existe e e' executavel"; fi
if bash -n "$LANE" 2>/dev/null; then ok "bash -n na lane"; else fail "bash -n na lane"; fi

# --- 2. contrato estatico: renders do proprio setup, artefatos, flags --------
for needle in \
  'events-render.py' 'player-render-conf.py' 'lan-domain-render.py' \
  'headless-render-conf.py' 'warp-register.py' 'settings.template.json' \
  'nginx/nginx.generated.conf' 'transmission/config/settings.json' \
  'events.json' 'proxy.json' 'vpn/warp.conf' 'hub-data' 'anime-data' \
  'E2E_REAL_UP' 'E2E_NO_VPN' 'E2E_PROVISION_SIMULATE_MISSING' \
  'config -q' 'trap' 'down' 'anime2' '/opt/stacks' \
  'LAN_DOMAIN_SUFFIX=""' 'DIVERGE' '"stack/proxy.json"' \
  'e2e-provision-guard.sh' 'pe2e_canonical_tmp_parent' 'multiplicidade maior'; do
  check_contains "$LANE" "$needle" "lane cita: $needle"
done
check_contains "$GUARD_LIB" 'realpath -m' "lib da guarda canonicaliza com realpath -m"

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
# media 5x em vez de 4 (mount extra no hub): multiplicidade MAIOR do mesmo path+tipo.
sed -i '/\/data\/proxy\.json:ro/a\      - ${MEDIA_DIR}:/animes' "$COPY_DIR/docker-compose.hub.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE multiplicidade maior media (dir) esperado x4 observado x5'; then
  ok "fileset com media x5: lane da copia reprova nomeando DIVERGE multiplicidade maior media (rc=$RC)"
else
  fail "fileset com media x5: lane da copia tinha de reprovar com DIVERGE multiplicidade maior media esperado x4 observado x5 (rc=$RC)"
fi
drop_copy

make_copy
# media 3x em vez de 4 (mount do translator fora): multiplicidade MENOR.
grep -vF -- '${MEDIA_DIR}:/animes' "$COPY_DIR/docker-compose.translator.yml" > "$COPY_DIR/.translator.tmp"
mv "$COPY_DIR/.translator.tmp" "$COPY_DIR/docker-compose.translator.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE multiplicidade menor media (dir) esperado x4 observado x3'; then
  ok "fileset com media x3: lane da copia reprova nomeando DIVERGE multiplicidade menor media (rc=$RC)"
else
  fail "fileset com media x3: lane da copia tinha de reprovar com DIVERGE multiplicidade menor media esperado x4 observado x3 (rc=$RC)"
fi
drop_copy
unset -f make_copy drop_copy

# --- 5. GREEN config-only (sem E2E_REAL_UP a lane para no config) ------------
OUT=$(E2E_NO_VPN=1 bash "$LANE" 2>&1); RC=$?
if [ "$RC" = "0" ]; then ok "GREEN config-only exit 0"; else fail "GREEN config-only exit 0 (veio rc=$RC)"; fi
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
if printf '%s' "$OUT" | grep -q 'anime.e2e.local'; then
  ok "nomes LAN sem sufixo no GREEN (LAN_DOMAIN_SUFFIX vazio)"
else
  fail "nomes LAN sem sufixo no GREEN (esperado anime.e2e.local no output)"
fi

# --- 6. ci-local: modo novo sem quebrar os existentes ------------------------
check_contains "$CI_LOCAL" 'run_provision' "ci-local define run_provision"
check_contains "$CI_LOCAL" 'provision)' "ci-local tem o modo provision"
for mode in 'journey)' 'cases)' 'anime)' 'run_journey' 'run_cases' 'run_anime'; do
  check_contains "$CI_LOCAL" "$mode" "ci-local mantem: $mode"
done
if bash -n "$CI_LOCAL" 2>/dev/null; then ok "bash -n no ci-local"; else fail "bash -n no ci-local"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
