#!/usr/bin/env bash
# pipeline-sync-local.test.sh — Frente G: sync-stack em contexto LOCAL isolado.
#
# Incidente do run 11: no hub local o sync-stack caiu no default
# STACK_DIR=/opt/stacks/anime2, promoveu arquivos do stack de teste para o
# anime2 e tentou recriar o anime2-hub. O desenho novo:
#   - input opcional STACK_DIR=writable-host resolve para
#     EXECUTOR_WRITABLE_ROOT_HOST (clone do teste no host): modo explicito
#     NUNCA executa o restart-hub (saude por docker inspect do hub de teste);
#   - sem STACK_DIR resolvido (input nem environment): FALHA FECHADO, sem
#     default silencioso para o anime2;
#   - /opt/stacks/anime2 so e destino valido sob EVENT_HUB_ENVIRONMENT=anime2;
#   - comportamento anime2 (environment fornece STACK_DIR) intacto: promove
#     para la e executa o restart script.
# O teste roda em user+mount namespace com o /opt/stacks/anime2 real
# substituido por um dir vazio do sandbox: qualquer escrita nele e' prova.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SYNC="$ROOT/executor/scripts/pipeline-sync-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

command -v unshare >/dev/null || { echo "FAIL - unshare ausente"; exit 1; }

T="$(mktemp -d /tmp/opencode/sync-local.XXXXXX)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/fake-bin" "$T/fake-anime2" "$T/work/nginx" "$T/work/transmission/config" "$T/anime2-stack"
printf 'test-env\nHUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\n' > "$T/work/.env"
printf '{"topics":{}}\n' > "$T/work/events.json"
printf 'test-nginx\n' > "$T/work/nginx/nginx.generated.conf"
printf 'test-settings\n' > "$T/work/transmission/config/settings.json"

cat >"$T/fake-bin/git" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "clone" ]; then
  dest="${!#}"
  mkdir -p "$dest/executor/scripts" "$dest/scripts"
  printf 'synced-script\n' >"$dest/executor/scripts/newcmd.sh"
  printf 'compose-hub\n' >"$dest/docker-compose.hub.yml"
  printf '{"topics":{}}\n' >"$dest/scripts/events.json"
  cat >"$dest/scripts/events-render.py" <<'PY'
import sys
open(sys.argv[2], "w").write('{"rendered":true}\n')
PY
  exit 0
fi
exit 0
EOF

cat >"$T/fake-bin/docker" <<'PYEOF'
#!/usr/bin/env python3
import os, shlex, subprocess, sys
args = sys.argv[1:]
with open(os.environ["FAKE_STATE"] + "/docker-argv.log", "a") as fh:
    fh.write("argv " + " ".join(args) + "\n")
if args and args[0] == "build":
    sys.exit(0)
if args and args[0] == "inspect":
    print("true healthy")
    sys.exit(0)
if args and args[0] == "run":
    binds = []
    rest = []
    i = 1
    while i < len(args):
        if args[i] == "-v" and i + 1 < len(args):
            parts = args[i + 1].split(":")
            binds.append((parts[1], parts[0]))
            i += 2
            continue
        rest.append(args[i]); i += 1
    if "-c" in rest:
        ci = rest.index("-c")
        script = rest[ci + 1]
        for dst, src in sorted(binds, key=lambda p: -len(p[0])):
            script = script.replace(dst, src)
        sys.exit(subprocess.run(["sh", "-c", script] + rest[ci + 2:]).returncode)
    sys.exit(0)
sys.exit(0)
PYEOF

cat >"$T/fake-bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_STATE:?}/curl-argv.log"
cat "${FAKE_STATE:?}/topics-response.json"
EOF
printf '[]\n' >"$T/topics-response.json"

cat >"$T/restart-stub.sh" <<EOF
#!/bin/bash
echo "restart-invocado" >> "$T/restart.log"
exit 0
EOF
chmod +x "$T/fake-bin/git" "$T/fake-bin/docker" "$T/fake-bin/curl" "$T/restart-stub.sh"
export FAKE_STATE="$T"

run_sync() { # run_sync <rotulo> <env-linhas>
  local label="$1" extra="$2"
  local runner="$T/run-$label.sh"
  {
    printf '%s\n' '#!/bin/bash' 'set -e' \
      "mount --bind \"$T/fake-anime2\" /opt/stacks/anime2" \
      "cd \"$T\"" \
      "export PATH=\"$T/fake-bin:\$PATH\"" \
      "export PIPELINE_DOCKER=\"$T/fake-bin/docker\" PIPELINE_GIT=\"$T/fake-bin/git\"" \
      "export PIPELINE_RESTART_SCRIPT=\"$T/restart-stub.sh\"" \
      "export PIPELINE_CURL=\"$T/fake-bin/curl\"" \
      "export PIPELINE_SYNC_TMP=\"$T\"" \
      "export EVENT_HUB_ARTIFACT='{\"kind\":\"source\",\"ref\":\"https://example.invalid/repo.git\",\"commit\":\"abc\"}'" \
      "export EXECUTOR_WRITABLE_ROOT=\"$T/work\" EXECUTOR_WRITABLE_ROOT_HOST=\"$T/work\""
    printf '%s\n' "$extra"
    printf 'exec bash "%s"\n' "$SYNC"
  } >"$runner"
  chmod +x "$runner"
  unshare -Umr bash "$runner" </dev/null >"$T/sync-$label.out" 2>&1
}

# --- A: contexto local explicito (writable-host + provtest) ---
rm -f "$T/restart.log" "$T/docker-argv.log"
grep -v '^' /dev/null >/dev/null 2>&1 || true
run_sync local 'export EVENT_HUB_INPUT_STACK_DIR=writable-host EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME=provtest EVENT_HUB_INPUT_NAME_PREFIX=provtest-; unset STACK_DIR EVENT_HUB_ENVIRONMENT'
rc=$?
if [ "$rc" -eq 0 ]; then ok "local: sync rc=0"; else fail "local: rc=$rc ($(tail -3 "$T/sync-local.out" | tr '\n' ' ' | cut -c1-200))"; fi
if [ -f "$T/work/.env" ] && grep -qx 'test-env' "$T/work/.env"; then ok "local: destino = clone do teste no host (writable-host)"; else fail "local: .env nao promovido p/ o work"; fi
if [ -n "$(ls -A "$T/fake-anime2" 2>/dev/null)" ]; then fail "local: NUNCA pode escrever no anime2 (fake-anime2 nao vazio)"; else ok "local: anime2 intocado (fake vazio)"; fi
if [ -e "$T/restart.log" ]; then fail "local: restart-hub padrao NUNCA e invocado"; else ok "local: restart-hub padrao nao invocado"; fi
if grep -q 'inspect .*provtest-hub' "$T/docker-argv.log" 2>/dev/null; then ok "local: saude conferida no provtest-hub por inspect"; else fail "local: inspect nao mirou o provtest-hub"; fi

# --- C: fail-closed (sem input, sem environment) ---
rm -f "$T/restart.log" "$T/docker-argv.log"
run_sync closed 'unset STACK_DIR EVENT_HUB_ENVIRONMENT EVENT_HUB_INPUT_STACK_DIR EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME EVENT_HUB_INPUT_NAME_PREFIX EXECUTOR_WRITABLE_ROOT_HOST'
rc=$?
if [ "$rc" -ne 0 ]; then ok "closed: sem destino resolvido rc!=0 (fail-closed)"; else fail "closed: rc=0 indevido"; fi
if grep -q 'STACK_DIR' "$T/sync-closed.out"; then ok "closed: erro nomeia STACK_DIR"; else fail "closed: erro nao nomeia STACK_DIR ($(tail -2 "$T/sync-closed.out" | tr '\n' ' '))"; fi
if [ -n "$(ls -A "$T/fake-anime2" 2>/dev/null)" ]; then fail "closed: anime2 continua intocado"; else ok "closed: anime2 intocado"; fi
if [ -e "$T/restart.log" ]; then fail "closed: restart nao invocado"; else ok "closed: restart nao invocado"; fi

# --- B: legado anime2 (environment fornece STACK_DIR) ---
rm -f "$T/restart.log" "$T/docker-argv.log"
run_sync anime2 'export STACK_DIR="'"$T"'/anime2-stack" EVENT_HUB_ENVIRONMENT=anime2; unset EVENT_HUB_INPUT_STACK_DIR'
rc=$?
if [ "$rc" -eq 0 ]; then ok "anime2: sync legado rc=0"; else fail "anime2: rc=$rc ($(tail -3 "$T/sync-anime2.out" | tr '\n' ' ' | cut -c1-200))"; fi
if [ -f "$T/anime2-stack/.env" ]; then ok "anime2: promocao para o STACK_DIR do environment"; else fail "anime2: promocao nao chegou ao destino"; fi
if [ -e "$T/restart.log" ]; then ok "anime2: restart padrao invocado (comportamento preservado)"; else fail "anime2: restart padrao nao invocado"; fi
if grep -Fq "http://anime2-hub:8095/topics" "$T/curl-argv.log" 2>/dev/null; then ok "anime2: pos-boot consultou /topics derivado"; else fail "anime2: pos-boot /topics nao consultado"; fi

# --- D: zero-config (run 13): sem input STACK_DIR e sem environment, resolve pelo writable-host injetado ---
printf 'NAME_PREFIX=media-stack-4242-\nCOMPOSE_PROJECT_NAME=media-stack-4242\n' >> "$T/work/.env"
rm -f "$T/restart.log" "$T/docker-argv.log"
run_sync zerocfg 'unset STACK_DIR EVENT_HUB_ENVIRONMENT EVENT_HUB_INPUT_STACK_DIR EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME EVENT_HUB_INPUT_NAME_PREFIX'
rc=$?
if [ "$rc" -eq 0 ]; then ok "zerocfg: resolve pelo writable-host injetado rc=0"; else fail "zerocfg: rc=$rc ($(tail -3 "$T/sync-zerocfg.out" | tr '\n' ' ' | cut -c1-200))"; fi
if [ -n "$(ls -A "$T/fake-anime2" 2>/dev/null)" ]; then fail "zerocfg: anime2 intocado"; else ok "zerocfg: anime2 intocado"; fi
if [ -e "$T/restart.log" ]; then fail "zerocfg: restart do anime2 nunca invocado"; else ok "zerocfg: restart do anime2 nao invocado"; fi
if grep -q 'inspect .*media-stack-4242-hub' "$T/docker-argv.log" 2>/dev/null; then ok "zerocfg: saude do hub resolvida pelo .env gerado (media-stack-4242-hub)"; else fail "zerocfg: inspect nao mirou o hub automatico ($(grep -oE 'inspect [^ ]+' "$T/docker-argv.log" 2>/dev/null | head -1))"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
