#!/usr/bin/env bash
# pipeline-verify-local.test.sh — Frente G: verify em contexto local de teste.
#
# Com os inputs COMPOSE_PROJECT_NAME/NAME_PREFIX do run de teste, o verify
# confere os containers provtest-* por docker inspect e nao consulta nenhuma
# URL do anime2 (DNS entre redes nao resolve a partir do stage local).
# Sem esses inputs, o comportamento anime2 padrao fica intacto.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
VERIFY="$ROOT/executor/scripts/pipeline-verify-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/verify-local.XXXXXX)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/fake-bin"

cat >"$T/fake-bin/docker" <<'PYEOF'
#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_STATE"] + "/argv.log", "a") as fh:
    fh.write("docker " + " ".join(args) + "\n")
if args and args[0] == "inspect":
    print("true")
    sys.exit(0)
sys.exit(0)
PYEOF
cat >"$T/fake-bin/curl" <<'PYEOF'
#!/usr/bin/env python3
import os, sys
with open(os.environ["FAKE_STATE"] + "/argv.log", "a") as fh:
    fh.write("curl " + " ".join(sys.argv[1:]) + "\n")
joined = " ".join(sys.argv[1:])
sys.exit(0 if (":81/" in joined or ":32561/" in joined) else 1)
PYEOF
cat >"$T/fake-bin/ip" <<'EOF'
#!/bin/sh
# A imagem real do executor nao tem iproute2 (verify exit 127 no run 14):
# simular o comando presente-mas-falho exercita o fallback /proc/net/route.
exit 127
EOF
chmod +x "$T/fake-bin/docker" "$T/fake-bin/curl" "$T/fake-bin/ip"
export FAKE_STATE="$T"

run_verify() { # run_verify <rotulo> <env-linhas>
  local label="$1" extra="$2"
  local runner="$T/run-$label.sh"
  {
    printf '%s\n' '#!/bin/bash' 'set -e' "cd \"$T\"" \
      "export PATH=\"$T/fake-bin:\$PATH\"" \
      "export PIPELINE_DOCKER=\"$T/fake-bin/docker\" PIPELINE_CURL=\"$T/fake-bin/curl\" VERIFY_DELAY=0 VERIFY_TRIES=1"
    printf '%s\n' "$extra"
    printf 'exec bash "%s"\n' "$VERIFY"
  } >"$runner"
  chmod +x "$runner"
  bash "$runner" </dev/null >"$T/verify-$label.out" 2>&1
}

# --- A: contexto local provtest ---
rm -f "$T/argv.log"
run_verify local 'export EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME=provtest EVENT_HUB_INPUT_NAME_PREFIX=provtest- EVENT_HUB_INPUT_STACK=headless; unset DEPLOY_PROJECT VERIFY_CONTAINERS VERIFY_HUB_HEALTH_URL VERIFY_ANIDECK_HEALTH_URL VERIFY_PLAYER_HEALTH_URL VERIFY_INGRESS_URL VERIFY_INGRESS_ALT_URL'
rc=$?
if [ "$rc" -eq 0 ]; then ok "local: verify rc=0"; else fail "local: rc=$rc ($(tail -3 "$T/verify-local.out" | tr '\n' ' '))"; fi
for c in provtest-hub provtest-anideck provtest-nginx provtest-transmission; do
  if grep -q "inspect .*$c" "$T/argv.log" 2>/dev/null; then ok "local: confere $c"; else fail "local: nao conferiu $c"; fi
done
if grep -q 'anime2' "$T/argv.log" 2>/dev/null; then fail "local: nenhuma consulta ao anime2"; else ok "local: nenhuma consulta ao anime2"; fi

# --- B: legado anime2 (sem inputs locais) ---
rm -f "$T/argv.log"
run_verify anime2 'unset EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME EVENT_HUB_INPUT_NAME_PREFIX DEPLOY_PROJECT VERIFY_CONTAINERS VERIFY_HUB_HEALTH_URL VERIFY_ANIDECK_HEALTH_URL VERIFY_PLAYER_HEALTH_URL VERIFY_INGRESS_URL VERIFY_INGRESS_ALT_URL'
if grep -q 'inspect .*anime2-hub' "$T/argv.log" 2>/dev/null; then ok "anime2: legado confere anime2-hub"; else fail "anime2: legado nao conferiu anime2-hub ($(head -2 "$T/argv.log" 2>/dev/null))"; fi

# --- C: zero-config (sem inputs de projeto; nome/portas vem do .env gerado na raiz gravavel) ---
mkdir -p "$T/writable"
printf '%s\n' 'COMPOSE_PROJECT_NAME=media-stack-4242' 'NAME_PREFIX=media-stack-4242-' 'NGINX_HTTP_PORT=81' 'NGINX_ALT_PORT=32561' > "$T/writable/.env"
rm -f "$T/argv.log"
run_verify zerocfg 'export EXECUTOR_WRITABLE_ROOT="'"$T"'/writable"; unset EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME EVENT_HUB_INPUT_NAME_PREFIX DEPLOY_PROJECT VERIFY_CONTAINERS VERIFY_HUB_HEALTH_URL VERIFY_ANIDECK_HEALTH_URL VERIFY_PLAYER_HEALTH_URL VERIFY_INGRESS_URL VERIFY_INGRESS_ALT_URL'
rc=$?
if [ "$rc" -eq 0 ]; then ok "zerocfg: verify rc=0"; else fail "zerocfg: rc=$rc ($(tail -3 "$T/verify-zerocfg.out" | tr '\n' ' '))"; fi
if grep -q 'inspect .*media-stack-4242-hub' "$T/argv.log" 2>/dev/null; then ok "zerocfg: confere o hub automatico pelo .env"; else fail "zerocfg: nao conferiu media-stack-4242-hub"; fi
if grep -qE 'curl .*http://[^ ]*:81/' "$T/argv.log" 2>/dev/null; then ok "zerocfg: ingress pela porta resolvida (81) via gateway"; else fail "zerocfg: ingress nao usou a porta resolvida ($(grep -oE 'curl .*' "$T/argv.log" 2>/dev/null | head -1 | cut -c1-120))"; fi
if grep -qE 'curl .*:(8090|32562)([/ ]|$)' "$T/argv.log" 2>/dev/null; then fail "zerocfg: portas fixas do anime2 nunca usadas"; else ok "zerocfg: portas fixas do anime2 nao usadas"; fi
if grep -q 'anime2-hub\|anime2-anideck' "$T/argv.log" 2>/dev/null; then fail "zerocfg: nada do anime2 consultado"; else ok "zerocfg: nada do anime2 consultado"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
