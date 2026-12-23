#!/usr/bin/env bash
# pipeline-writable-root.test.sh — raiz gravavel do executor no sync.
#
# Sync: com EXECUTOR_WRITABLE_ROOT(+_HOST) presentes, promove .env, events.json,
# nginx confs gerados e transmission/settings.json da copia gravavel p/ a stack
# real via sibling docker run com binds (padrao restart-hub); sem as envs,
# comportamento legado (re-render) inalterado.
#
# A cobertura de provision que vivia aqui saiu junto com os shells de
# provision/verify (spec docs/superpowers/specs/2026-12-13-retire-provision-shells.md);
# o caminho de provision agora e o stage builtin `setup-apply` do executor.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SYNC="$ROOT/executor/scripts/pipeline-sync-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/writable-root.XXXXXX)"
trap 'rm -rf "$T"' EXIT

# --- B sync: promocao da copia gravavel p/ a stack real -----------------------
mkdir -p "$T/sync-bin" "$T/host-stack/executor/scripts" "$T/writable-nginx/nginx" "$T/writable-nginx/transmission/config"
printf 'promovido-env\nHUB_IMAGE=ghcr.io/ravileal/nervature:1.1.0\n' > "$T/writable-nginx/.env"
printf '{"_fixture":"promovido-events","topics":{"media.imported":{"subscribers":[{"name":"translator","kind":"webhook","url":"http://translator:8080/events"}]}}}\n' > "$T/writable-nginx/events.json"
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
cat >"$T/sync-bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_STATE:?}/curl-argv.log"
cat "${FAKE_STATE:?}/topics-response.json"
EOF
printf '[{"name":"media.imported","subscribers":[{"name":"translator","kind":"webhook","active":1}]}]\n' > "$T/topics-response.json"
printf '%s\n' '#!/bin/bash' 'exit 0' > "$T/sync-restart-stub.sh"
chmod +x "$T/sync-bin/git" "$T/sync-bin/docker" "$T/sync-bin/curl" "$T/sync-restart-stub.sh"
export FAKE_STATE="$T"

sync_out="$(
  cd "$T" || exit 99
  PATH="$T/sync-bin:$PATH" \
  PIPELINE_DOCKER="$T/sync-bin/docker" PIPELINE_GIT="$T/sync-bin/git" \
  PIPELINE_RESTART_SCRIPT="$T/sync-restart-stub.sh" \
  PIPELINE_CURL="$T/sync-bin/curl" \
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
if grep -Fq '"promovido-events"' "$T/host-stack/events.json" 2>/dev/null; then
  ok "sync: events.json promovido vence o re-render proprio"
else
  fail "sync: events.json nao veio da copia gravavel"
fi
if grep -Fq "http://anime2-hub:8095/topics" "$T/curl-argv.log" 2>/dev/null; then
  ok "sync: pos-boot consultou /topics derivado"
else
  fail "sync: pos-boot /topics nao consultado"
fi
if grep -Fxq "synced-script" "$T/host-stack/executor/scripts/newcmd.sh" 2>/dev/null; then
  ok "sync: scripts do clone seguem sincronizados (legado)"
else
  fail "sync: scripts do clone nao sincronizados"
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
