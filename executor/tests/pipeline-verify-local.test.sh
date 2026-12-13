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
sys.exit(1)
PYEOF
chmod +x "$T/fake-bin/docker" "$T/fake-bin/curl"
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

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
