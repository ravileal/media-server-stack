#!/usr/bin/env bash
# pipeline-writable-root.test.sh — Frente C (spec 12): sala gravavel do executor.
#
# A) Provision: com o stack eleito RO (/stack simulado por bind-mount read-only real
#    em user+mount namespace), o provision morre no events-render (EROFS/Errno 30)
#    ANTES do fix. Com EXECUTOR_WRITABLE_ROOT apontando a copia gravavel do repo,
#    a raiz eleita e a copia: events.json/.env sao gerados la, o RO fica intocado
#    e a raiz eleita e logada. Sem a env (setup direto), checkout gravavel segue
#    eleito como antes.
# B) Sync: com EXECUTOR_WRITABLE_ROOT(+_HOST) presentes, promove .env, events.json,
#    nginx confs gerados e transmission/settings.json da copia gravavel p/ a stack
#    real via sibling docker run com binds (padrao restart-hub); sem as envs,
#    comportamento legado (re-render) inalterado.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"
SYNC="$ROOT/executor/scripts/pipeline-sync-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

command -v unshare >/dev/null || { echo "FAIL - unshare ausente (bind RO impossivel)"; exit 1; }

T="$(mktemp -d /tmp/opencode/writable-root.XXXXXX)"
trap 'rm -rf "$T"' EXIT

# --- layout ---------------------------------------------------------------
RO_STACK="$T/ro-stack"
WRITABLE="$T/writable-copy"
SCRIPT_HOME="$T/sbin"
RUN_DIR="$T/run"
mkdir -p "$SCRIPT_HOME" "$RUN_DIR" "$T/bin"
cp -a "$ROOT/." "$RO_STACK/"
cp -a "$ROOT/." "$WRITABLE/"
rm -f "$RO_STACK/.env" "$WRITABLE/.env" "$RO_STACK/events.json" "$WRITABLE/events.json"
rm -rf "$RO_STACK/scripts/journey-lib/node_modules" "$WRITABLE/scripts/journey-lib/node_modules"
cp -a "$ROOT/executor/scripts/." "$SCRIPT_HOME/"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$T/bin/docker"
chmod +x "$T/bin/docker"

ro_hash_before="$(cd "$RO_STACK" && find . -type f | sort | xargs sha256sum 2>/dev/null | sha256sum | cut -d' ' -f1)"

run_provision() { # <rotulo> <EXECUTOR_WRITABLE_ROOT|-> <STACK_DIR> [EVENT_HUB_PIPELINE]
  local label="$1" wroot="$2" stackdir="$3" pipeline="${4:-}"
  local runner="$T/run-$label.sh"
  cat >"$runner" <<EOF
#!/bin/bash
set -e
mount --bind "$RO_STACK" "$RO_STACK"
mount -o remount,ro,bind "$RO_STACK"
mount --bind "$RO_STACK" /opt/stacks/anime2
mount -o remount,ro,bind /opt/stacks/anime2
cd "$RUN_DIR"
export PATH="$T/bin:\$PATH"
export STACK_DIR="$stackdir"
export STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0
export ANIME_IMAGE=ghcr.io/example/anideck-api:local
export ANIME_DIR="$T/anideck-src"
export DEPLOY_AUTO=0 DEPLOY_REGISTRY_USER='' DEPLOY_REGISTRY_TOKEN=''
export MEDIA_DIR="$T/media"
unset DOWNLOAD_DIR EXECUTOR_WRITABLE_ROOT EVENT_HUB_PIPELINE
EOF
  if [ "$wroot" != "-" ]; then
    printf 'export EXECUTOR_WRITABLE_ROOT=%s\n' "$wroot" >>"$runner"
  fi
  if [ -n "$pipeline" ]; then
    printf 'export EVENT_HUB_PIPELINE=%s\n' "$pipeline" >>"$runner"
  fi
  printf 'exec bash "%s/pipeline-provision-stack.sh" --no-up\n' "$SCRIPT_HOME" >>"$runner"
  chmod +x "$runner"
  unshare -Umr bash "$runner" </dev/null >"$T/prov-$label.out" 2>&1
}

# --- A1 RED: sem raiz gravavel, /stack RO eleito mata no events-render -------
run_provision red "-" "$RO_STACK"
rc=$?
if [ "$rc" -ne 0 ] && grep -q "Read-only file system" "$T/prov-red.out"; then
  ok "RED: RO eleito reproduz Errno 30 no provision (rc=$rc)"
else
  fail "RED: esperado rc!=0 com EROFS (rc=$rc: $(tail -3 "$T/prov-red.out" | tr '\n' ' '))"
fi

# --- A2 GREEN: raiz gravavel eleita, RO intocado, raiz logada -----------------
run_provision green "$WRITABLE" "$RO_STACK"
rc=$?
if [ "$rc" -eq 0 ]; then ok "GREEN: provision rc=0 com raiz gravavel"; else fail "GREEN: rc=$rc ($(tail -3 "$T/prov-green.out" | tr '\n' ' ' | cut -c1-200))"; fi
if grep -Fq "stack root: $WRITABLE" "$T/prov-green.out"; then
  ok "GREEN: raiz eleita logada ($WRITABLE)"
else
  fail "GREEN: log sem a raiz eleita (esperado 'stack root: $WRITABLE')"
fi
for f in events.json .env nginx/nginx.generated.conf; do
  if [ -s "$WRITABLE/$f" ]; then ok "GREEN: $f gerado na copia gravavel"; else fail "GREEN: $f ausente na copia gravavel"; fi
done
ro_hash_after="$(cd "$RO_STACK" && find . -type f | sort | xargs sha256sum 2>/dev/null | sha256sum | cut -d' ' -f1)"
if [ "$ro_hash_before" = "$ro_hash_after" ] && [ ! -e "$RO_STACK/events.json" ] && [ ! -e "$RO_STACK/.env" ]; then
  ok "GREEN: stack RO intocado (hash igual, sem events.json/.env novos)"
else
  fail "GREEN: stack RO foi modificado"
fi

# --- A3 regressao: setup direto (checkout gravavel, sem env da interface) -----
run_provision direct "-" "$WRITABLE"
rc=$?
if [ "$rc" -eq 0 ] && [ -s "$WRITABLE/.env" ]; then
  ok "regressao: direto em checkout gravavel segue funcionando"
else
  fail "regressao: direto rc=$rc ($(tail -3 "$T/prov-direct.out" | tr '\n' ' ' | cut -c1-200))"
fi

# --- A4 defesa D2-A: via executor sem raiz gravavel => erro nomeando a env ----
# ANTES do fix: passada any elege a RO e o provision morre tarde no render
# (EROFS). DEPOIS: EVENT_HUB_PIPELINE presente + nada gravavel eleito => exit 1
# antes da passada any, stderr nomeando EXECUTOR_WRITABLE_ROOT, RO intacto.
run_provision a4defense "-" "$RO_STACK" "setup-apply"
rc=$?
if [ "$rc" -ne 0 ]; then ok "A4 defesa: rc!=0 via executor sem raiz gravavel"; else fail "A4 defesa: rc=$rc esperado !=0"; fi
if grep -q "EXECUTOR_WRITABLE_ROOT" "$T/prov-a4defense.out"; then
  ok "A4 defesa: erro nomeia EXECUTOR_WRITABLE_ROOT"
else
  fail "A4 defesa: stderr sem EXECUTOR_WRITABLE_ROOT ($(tail -3 "$T/prov-a4defense.out" | tr '\n' ' ' | cut -c1-200))"
fi
if grep -q "Read-only file system" "$T/prov-a4defense.out"; then
  fail "A4 defesa: morreu tarde no render (EROFS) em vez de falhar na eleicao"
else
  ok "A4 defesa: falha antes do render (sem EROFS)"
fi
if [ ! -e "$RO_STACK/events.json" ] && [ ! -e "$RO_STACK/.env" ]; then
  ok "A4 defesa: stack RO intocada"
else
  fail "A4 defesa: stack RO foi modificada"
fi

# --- B sync: promocao da copia gravavel p/ a stack real -----------------------
mkdir -p "$T/sync-bin" "$T/host-stack/executor/scripts" "$T/writable-nginx/nginx" "$T/writable-nginx/transmission/config"
printf 'promovido-env\n' > "$T/writable-nginx/.env"
printf 'promovido-events\n' > "$T/writable-nginx/events.json"
printf 'promovido-nginx\n' > "$T/writable-nginx/nginx/nginx.generated.conf"
printf 'promovido-settings\n' > "$T/writable-nginx/transmission/config/settings.json"
cat >"$T/sync-bin/git" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "clone" ]; then
  dest="${!#}"
  mkdir -p "$dest/executor/scripts" "$dest/scripts"
  printf 'synced-script\n' >"$dest/executor/scripts/newcmd.sh"
  printf 'compose-hub\n' >"$dest/docker-compose.hub.yml"
  printf '{"topics":{}}\n' >"$dest/scripts/events.json"
  cat >"$dest/scripts/events-render.py" <<'PY'
import sys
with open(sys.argv[2], "w") as f:
    f.write('{"rendered":true}\n')
PY
  exit 0
fi
exit 0
EOF
cat >"$T/sync-bin/docker" <<'PYEOF'
#!/usr/bin/env python3
import os, shlex, subprocess, sys
args = sys.argv[1:]
with open(os.environ["FAKE_STATE"] + "/docker-argv.log", "a") as fh:
    fh.write("argv " + " ".join(args) + "\n")
if args and args[0] == "build":
    sys.exit(0)
if args and args[0] == "run":
    # substitui alvos de bind (dst) pelas fontes (src) no script -c e executa local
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
    ci = rest.index("-c")
    script = rest[ci + 1]
    for dst, src in sorted(binds, key=lambda p: -len(p[0])):
        script = script.replace(dst, src)
    sys.exit(subprocess.run(["sh", "-c", script] + rest[ci + 2:]).returncode)
sys.exit(0)
PYEOF
printf '%s\n' '#!/bin/bash' 'exit 0' > "$T/sync-restart-stub.sh"
chmod +x "$T/sync-bin/git" "$T/sync-bin/docker" "$T/sync-restart-stub.sh"
export FAKE_STATE="$T"

sync_out="$(
  cd "$T" || exit 99
  PATH="$T/sync-bin:$PATH" \
  PIPELINE_DOCKER="$T/sync-bin/docker" PIPELINE_GIT="$T/sync-bin/git" \
  PIPELINE_RESTART_SCRIPT="$T/sync-restart-stub.sh" \
  STACK_DIR="$T/host-stack" \
  EVENT_HUB_ARTIFACT='{"kind":"source","ref":"https://example.invalid/repo.git","commit":"abc"}' \
  EXECUTOR_WRITABLE_ROOT="$T/writable-nginx" EXECUTOR_WRITABLE_ROOT_HOST="$T/writable-nginx" \
  bash "$SYNC" 2>&1
)"
rc=$?
if [ "$rc" -eq 0 ]; then ok "sync: rc=0 com promocao"; else fail "sync: rc=$rc ($(printf '%s' "$sync_out" | tr '\n' ' ' | cut -c1-200))"; fi
for f in .env events.json nginx/nginx.generated.conf transmission/config/settings.json; do
  if [ -f "$T/host-stack/$f" ]; then
    ok "sync: $f promovido p/ a stack real"
  else
    fail "sync: $f nao promovido"
  fi
done
if grep -Fxq "promovido-events" "$T/host-stack/events.json" 2>/dev/null; then
  ok "sync: events.json promovido vence o re-render proprio"
else
  fail "sync: events.json nao veio da copia gravavel"
fi
if grep -Fxq "synced-script" "$T/host-stack/executor/scripts/newcmd.sh" 2>/dev/null; then
  ok "sync: scripts do clone seguem sincronizados (legado)"
else
  fail "sync: scripts do clone nao sincronizados"
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
