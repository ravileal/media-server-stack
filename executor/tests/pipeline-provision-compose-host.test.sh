#!/usr/bin/env bash
# pipeline-provision-compose-host.test.sh — Frente F, camada compose up (run 10).
#
# No container do executor o project dir do compose e' /work (caminho de
# container); binds relativos (events.json, vpn/, hub-data...) sao resolvidos
# pelo daemon NO HOST, que criou diretorios vazios em /work — provtest-hub em
# crashloop "Is a directory" e gluetun sem endpoint no run 10.
# Fix: quando o hub expoe EXECUTOR_WRITABLE_ROOT_HOST, o provision roda as
# operacoes de compose que CRIAM containers (up/rm/recreate/ps) num sibling
# docker:27-cli com bind identity HOST:HOST (-w no caminho do host), o mesmo
# desenho do pipeline-restart-hub.sh. Builds seguem diretos (o CLI faz stream
# do contexto, inclusive o clone do anideck que so existe neste container).
#
# O fake docker simula o daemon: `compose up` direto com cwd na arvore do
# container FALHA (bind errado no host); via sibling com -w na arvore do host
# e bind identity, passa. ANTES: rc!=0 no compose up. DEPOIS: rc=0, 17/17.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/provision-compose-host.XXXXXX)"
trap 'rm -rf "$T"' EXIT

CONTAINER_WORK="$T/container-work"
HOST_WORK="$T/host-work"
mkdir -p "$T/fake-bin" "$T/run"
cp -a "$ROOT/." "$CONTAINER_WORK/"
cp -a "$ROOT/." "$HOST_WORK/"
rm -f "$CONTAINER_WORK/.env" "$CONTAINER_WORK/events.json" "$HOST_WORK/.env" "$HOST_WORK/events.json"
rm -rf "$CONTAINER_WORK/scripts/journey-lib/node_modules" "$HOST_WORK/scripts/journey-lib/node_modules"

cat >"$T/fake-bin/docker" <<'PYEOF'
#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_STATE"] + "/docker-argv.log", "a") as fh:
    fh.write("argv cwd=" + os.getcwd() + " " + " ".join(args) + "\n")
if not args:
    sys.exit(0)
cmd = args[0]
cont = os.environ.get("FAKE_CONTAINER_ROOT", "")
host = os.environ.get("FAKE_HOST_ROOT", "")
if cmd == "compose" and "version" in args:
    print("Docker Compose version v2.fake"); sys.exit(0)
if cmd == "image" and len(args) > 1 and args[1] == "inspect":
    sys.exit(0)
if cmd == "inspect":
    sys.exit(1)
if cmd == "run":
    if "--help" in args:
        print("--executor-scripts <EXECUTOR_SCRIPTS>"); print("--executor-stack-dir <EXECUTOR_STACK_DIR>"); sys.exit(0)
    if "/runner.py" in args and "--list" in args:
        src = None
        for i, a in enumerate(args):
            if a == "-v" and i + 1 < len(args):
                src = args[i + 1].split(":")[0]
        if src is None or (cont and src.startswith(cont)):
            sys.exit(0)
        if os.path.isdir(src):
            for name in sorted(os.listdir(src)):
                for ext in (".sh", ".bash", ".py", ".js", ".cjs"):
                    if name.endswith(ext):
                        print(name[: -len(ext)]); break
        sys.exit(0)
    # sibling do compose: exige bind identity do HOST e -w na arvore do host
    if "docker:27-cli" in args and "compose" in args:
        ident = any(a == f"{host}:{host}" for a in args)
        w = args[args.index("-w") + 1] if "-w" in args else ""
        if ident and host and w.startswith(host):
            sys.exit(0)
        print("sibling sem identity bind: binds cairiam no host errado", file=sys.stderr)
        sys.exit(1)
    sys.exit(0)
if cmd == "compose":
    # daemon simulado: up/recreate DIRETO da arvore do container resolve os
    # binds relativos no host errado e falha; build faz stream e passa.
    if "build" in args:
        sys.exit(0)
    if ("up" in args or "rm" in args) and cont and os.getcwd().startswith(cont):
        print("daemon: bind source /work/events.json virou diretorio no host (simulado)", file=sys.stderr)
        sys.exit(1)
    sys.exit(0)
sys.exit(0)
PYEOF
chmod +x "$T/fake-bin/docker"
export FAKE_STATE="$T" FAKE_CONTAINER_ROOT="$CONTAINER_WORK" FAKE_HOST_ROOT="$HOST_WORK"

(
  cd "$T/run" || exit 99
  export PATH="$T/fake-bin:$PATH"
  export STACK_DIR="$CONTAINER_WORK"
  export EXECUTOR_WRITABLE_ROOT="$CONTAINER_WORK"
  export EXECUTOR_WRITABLE_ROOT_HOST="$HOST_WORK"
  export EVENT_HUB_PIPELINE=setup-apply
  export STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0
  export ANIME_IMAGE=ghcr.io/example/anideck-api:local
  export ANIME_DIR="$T/anideck-src"
  export DEPLOY_AUTO=0 MEDIA_DIR="$T/media" PUID=0 PGID=0
  export NGINX_HTTP_PORT=18080 NGINX_ALT_PORT=18081 NAME_PREFIX=provtest- COMPOSE_PROJECT_NAME=provtest
  unset DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN DOWNLOAD_DIR HUB_IMAGE HUB_VERSION HUB_SCRIPTS_DIR
  bash "$PROVISION" </dev/null
) >"$T/prov.out" 2>&1
rc=$?
OUT="$T/prov.out"
ARGV="$T/docker-argv.log"

if [ "$rc" -eq 0 ]; then ok "run: provision com-up rc=0"; else fail "run: rc=$rc ($(tail -3 "$OUT" | tr '\n' ' ' | cut -c1-200))"; fi
if grep -qE '^PROGRESS 17/17 ' "$OUT"; then ok "depois: PROGRESS 17/17 alcancado"; else fail "depois: PROGRESS 17/17 ausente ($(grep -E '^PROGRESS' "$OUT" | tail -1))"; fi
if grep -qF -- "docker:27-cli compose" "$ARGV" 2>/dev/null && grep -qF -- "-v $HOST_WORK:$HOST_WORK" "$ARGV" 2>/dev/null; then ok "compose: up via sibling com bind identity do host"; else fail "compose: sibling sem identity bind ($(grep -oE 'docker:27-cli.*' "$ARGV" 2>/dev/null | head -1 | cut -c1-160))"; fi
if grep -qE 'argv cwd=[^ ]*container-work compose .* (up|rm) ' "$ARGV" 2>/dev/null; then fail "negativo: compose up/rm direto da arvore do container ainda aparece"; else ok "negativo: nenhum compose up/rm direto da arvore do container"; fi
if grep -q 'daemon: bind source' "$OUT"; then fail "negativo: daemon simulado rejeitou bind"; else ok "negativo: daemon simulado aceitou os binds"; fi
if grep -qE '^COMPOSE_PROJECT_NAME=provtest$' "$CONTAINER_WORK/.env" 2>/dev/null; then ok "depois: projeto isolado no .env"; else fail "depois: COMPOSE_PROJECT_NAME diverge"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
