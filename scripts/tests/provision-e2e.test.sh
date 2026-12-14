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
  'LAN_DOMAIN_SUFFIX=""' 'realpath -m' 'DIVERGE' '"stack/proxy.json"'; do
  check_contains "$LANE" "$needle" "lane cita: $needle"
done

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

# --- 4c. bind removido do FILESET numa copia de teste reprova nomeando-o ------
COPY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pe2e-contract-copy.XXXXXX")
trap 'rm -rf "$COPY_DIR"' EXIT
(cd "$ROOT" && tar -cf - --exclude='./.git' --exclude='*/node_modules' --exclude='*/__pycache__' .) \
  | tar -xf - -C "$COPY_DIR"
sed -i '/\/data\/proxy\.json:ro/d' "$COPY_DIR/docker-compose.hub.yml"
OUT=$(E2E_NO_VPN=1 bash "$COPY_DIR/scripts/e2e-provision.sh" 2>&1); RC=$?
if [ "$RC" != "0" ] && printf '%s' "$OUT" | grep -q 'DIVERGE faltando stack/proxy.json'; then
  ok "fileset sem o bind proxy.json: lane da copia reprova nomeando DIVERGE faltando stack/proxy.json (rc=$RC)"
else
  fail "fileset sem o bind proxy.json: lane da copia tinha de reprovar nomeando DIVERGE faltando stack/proxy.json (rc=$RC)"
fi
rm -rf "$COPY_DIR"
trap - EXIT
unset COPY_DIR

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
