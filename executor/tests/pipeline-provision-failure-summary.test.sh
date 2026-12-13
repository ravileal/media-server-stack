#!/usr/bin/env bash
# pipeline-provision-failure-summary.test.sh — Frente J: visibilidade + colisoes.
#
# O hub trunca a saida do stage em ~2013 chars do INICIO: toda morte apos o
# §6 (runs 16/18) ficava invisivel. Contrato novo:
#   - falha deixa <raiz gravavel>/.provision-failure.txt com timestamp, rc,
#     secao PROGRESS atual e ultimo comando (trap ERR), e uma linha
#     PROVISION-FAILURE fecha o stderr; sucesso nao deixa artefato;
#   - porta EXPLICITA ocupada no host (modo pipeline) cai para a proxima
#     livre com AVISO (run 18: 80/81 ocupadas motivaram a investigacao);
#   - nome de container alvo ja' existente de OUTRO projeto compose falha
#     nomeado no preflight do §8 (run 18: testhub do stack manual).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/provision-failure-summary.XXXXXX)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/fake-bin"

cat >"$T/fake-bin/docker" <<'PYEOF'
#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
if args and args[0] == "ps":
    for p in os.environ.get("FAKE_OCCUPIED_PORTS", "").split(","):
        p = p.strip()
        if p:
            print(f"0.0.0.0:{p}->80/tcp")
    sys.exit(0)
if args and args[0] == "inspect" and any("com.docker.compose.project" in a for a in args):
    if os.environ.get("FAKE_COLLIDE"):
        print(os.environ["FAKE_COLLIDE"])
    sys.exit(0)
sys.exit(0)
PYEOF
chmod +x "$T/fake-bin/docker"

run_prov() { # run_prov <rotulo> <env-linhas> [extra-args]
  local label="$1" extra="$2"
  local dest="$T/w-$label"
  mkdir -p "$dest"
  cp -a "$ROOT/." "$dest/"
  rm -f "$dest/.env" "$dest/events.json" "$dest/.provision-failure.txt"
  rm -rf "$dest/scripts/journey-lib/node_modules"
  (
    cd "$dest" || exit 99
    export PATH="$T/fake-bin:$PATH"
    export STACK_DIR="$dest"
    export EVENT_HUB_PIPELINE=setup-apply EVENT_HUB_RUN_ID=99
    export STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0
    export ANIME_IMAGE=ghcr.io/example/anideck-api:local
    export ANIME_DIR="$T/anideck-src"
    export DEPLOY_AUTO=0 MEDIA_DIR="$T/media"
    unset DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN DOWNLOAD_DIR EXECUTOR_WRITABLE_ROOT \
      NGINX_HTTP_PORT NGINX_ALT_PORT NAME_PREFIX COMPOSE_PROJECT_NAME VPN_CONF VPN_CRED \
      EVENT_HUB_INPUT_NGINX_HTTP_PORT EVENT_HUB_INPUT_NGINX_ALT_PORT \
      EVENT_HUB_INPUT_NAME_PREFIX EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME FAKE_COLLIDE
    eval "$extra"
    timeout 60 bash "$PROVISION" ${3:---no-up} </dev/null
  ) >"$T/prov-$label.out" 2>&1
  echo $? > "$T/rc-$label"
  echo "$dest"
}

# --- A: falha no §6 (VPN_CONF explicito ausente) deixa resumo persistido ---
D="$(run_prov visfail 'unset VPN; export VPN_CONF="$T/inexistente.conf"')"
rc="$(cat "$T/rc-visfail")"
if [ "$rc" -ne 0 ]; then ok "visibilidade: falha rc!=0"; else fail "visibilidade: rc=0 indevido"; fi
F="$D/.provision-failure.txt"
if [ -s "$F" ]; then ok "visibilidade: artefato .provision-failure.txt persistido na raiz"; else fail "visibilidade: artefato ausente"; fi
if grep -q 'exit_code=1' "$F" 2>/dev/null; then ok "visibilidade: artefato com exit_code=1"; else fail "visibilidade: exit_code ausente ($(cat "$F" 2>/dev/null | tr '\n' ' '))"; fi
if grep -q 'section=6/17 VPN' "$F" 2>/dev/null; then ok "visibilidade: artefato com a secao 6/17 VPN"; else fail "visibilidade: secao diverge ($(grep '^section=' "$F" 2>/dev/null))"; fi
if grep -q 'last_command=.*VPN_CONF' "$F" 2>/dev/null; then ok "visibilidade: artefato com o ultimo comando"; else fail "visibilidade: last_command diverge ($(grep '^last_command=' "$F" 2>/dev/null | cut -c1-120))"; fi
if grep -q 'PROVISION-FAILURE' "$T/prov-visfail.out"; then ok "visibilidade: linha final PROVISION-FAILURE no stderr"; else fail "visibilidade: linha final ausente"; fi
head -c 2013 "$T/prov-visfail.out" >/dev/null
if [ -s "$F" ]; then ok "visibilidade: artefato legivel apos truncamento estilo hub (head -c 2013)"; else fail "visibilidade: artefato ilegivel pos-truncamento"; fi

# --- B: sucesso nao deixa artefato ---
D="$(run_prov visok '')"
rc="$(cat "$T/rc-visok")"
if [ "$rc" -eq 0 ] && [ ! -e "$D/.provision-failure.txt" ]; then ok "sucesso: rc=0 sem artefato de falha"; else fail "sucesso: rc=$rc artefato=$([ -e "$D/.provision-failure.txt" ] && echo presente || echo ausente)"; fi

# --- C: porta explicita ocupada cai para a proxima livre (pipeline) ---
D="$(run_prov portfb 'export FAKE_OCCUPIED_PORTS=81,32560 EVENT_HUB_INPUT_NGINX_HTTP_PORT=81 EVENT_HUB_INPUT_NGINX_ALT_PORT=32560')"
if grep -qx 'NGINX_HTTP_PORT=82' "$D/.env" 2>/dev/null; then ok "portas: HTTP explicita ocupada 81 -> 82"; else fail "portas: NGINX_HTTP_PORT diverge ($(sed -n 's/^NGINX_HTTP_PORT=//p' "$D/.env" 2>/dev/null))"; fi
if grep -qx 'NGINX_ALT_PORT=32561' "$D/.env" 2>/dev/null; then ok "portas: ALT explicita ocupada 32560 -> 32561"; else fail "portas: NGINX_ALT_PORT diverge ($(sed -n 's/^NGINX_ALT_PORT=//p' "$D/.env" 2>/dev/null))"; fi
if grep -q 'porta explicita ocupada' "$T/prov-portfb.out"; then ok "portas: AVISO nomeia o fallback"; else fail "portas: AVISO ausente"; fi

# --- D: colisao de nome com projeto estranho falha nomeado no §8 ---
D="$(run_prov collide 'export FAKE_COLLIDE=test EVENT_HUB_INPUT_NAME_PREFIX=test- EVENT_HUB_INPUT_NGINX_HTTP_PORT=18080 EVENT_HUB_INPUT_NGINX_ALT_PORT=18081' --up)"
rc="$(cat "$T/rc-collide")"
if [ "$rc" -ne 0 ] && grep -q 'colisao de nome' "$T/prov-collide.out"; then ok "colisao: preflight nomeia a colisao rc=$rc"; else fail "colisao: rc=$rc ($(grep -E 'colisao|ERRO' "$T/prov-collide.out" | tail -1 | cut -c1-160))"; fi
if grep -q 'section=12/17' "$D/.provision-failure.txt" 2>/dev/null; then ok "colisao: artefato registra a secao 12/17"; else fail "colisao: artefato sem 12/17 ($(grep '^section=' "$D/.provision-failure.txt" 2>/dev/null))"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
