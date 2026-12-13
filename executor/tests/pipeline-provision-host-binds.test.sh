#!/usr/bin/env bash
# pipeline-provision-host-binds.test.sh — run 8 do hub local (Frente E).
#
# Bug: no container do executor do pipeline (raiz gravavel em /work), o §8 do
# provision montava binds com caminhos DE CONTAINER (HUB_SCRIPTS_DIR=
# /work/executor/scripts) no `docker run` do check de declaracao. Quem resolve
# bind e o daemon no HOST: la /work nao existe, o daemon criou um diretorio
# vazio, o runner listou um /scripts vazio e o provision morreu exit 1.
# O hub expoe EXECUTOR_WRITABLE_ROOT_HOST (o mesmo clone no host) justamente
# para traduzir; pipeline-sync-stack.sh ja usa esse padrao.
#
# O fake docker deste teste simula o daemon: fonte de bind sob a arvore de
# CONTAINER e' invisivel para ele (lista vazia / nada montado); fonte sob a
# arvore do HOST resolve de verdade. ANTES (sem o fix): rc!=0, check de
# declaracao falha e o argv log mostra bind com caminho de container.
# DEPOIS: rc=0, declaracao lista os commands do events.json, todos os binds
# de `docker run` apontam para a arvore do host.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/provision-host-binds.XXXXXX)"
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
    fh.write("argv " + " ".join(args) + "\n")
if not args:
    sys.exit(0)
cmd = args[0]
if cmd == "compose" and "version" in args:
    print("Docker Compose version v2.fake")
    sys.exit(0)
if cmd == "image" and len(args) > 1 and args[1] == "inspect":
    sys.exit(0)
if cmd == "inspect":
    sys.exit(1)  # container ausente: ramos de recreate sao pulados
if cmd == "run":
    # --help da imagem do hub: anuncia as flags que o preflight procura
    if "--help" in args:
        print("--executor-scripts <EXECUTOR_SCRIPTS>")
        print("--executor-stack-dir <EXECUTOR_STACK_DIR>")
        sys.exit(0)
    if "/runner.py" in args and "--list" in args:
        src = None
        for i, a in enumerate(args):
            if a == "-v" and i + 1 < len(args):
                src = args[i + 1].split(":")[0]
        cont = os.environ.get("FAKE_CONTAINER_ROOT", "")
        host = os.environ.get("FAKE_HOST_ROOT", "")
        # daemon no host: caminho sob a arvore do container nao existe la
        if src is None or (cont and src.startswith(cont)):
            sys.exit(0)
        eff = src
        if host and src.startswith(host):
            eff = src
        if os.path.isdir(eff):
            for name in sorted(os.listdir(eff)):
                for ext in (".sh", ".bash", ".py", ".js", ".cjs"):
                    if name.endswith(ext):
                        print(name[: -len(ext)])
                        break
        sys.exit(0)
    sys.exit(0)  # chowns e afins: so registra o argv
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
  unset DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN DOWNLOAD_DIR HUB_IMAGE HUB_VERSION HUB_SCRIPTS_DIR
  bash "$PROVISION" </dev/null
) >"$T/prov.out" 2>&1
rc=$?
OUT="$T/prov.out"
ARGV="$T/docker-argv.log"

if [ "$rc" -eq 0 ]; then ok "run: provision (DO_UP=yes, docker fake) rc=0"; else fail "run: rc=$rc ($(tail -3 "$OUT" | tr '\n' ' ' | cut -c1-200))"; fi
if grep -qE 'executor: [0-9]+ command\(s\) do events\.json presentes em' "$OUT"; then ok "depois: check de declaracao passou (commands listados)"; else fail "depois: check de declaracao nao passou ($(grep -oE 'ERRO: command.*' "$OUT" | head -1 | cut -c1-160))"; fi
if grep -q 'esta no events.json e nao em' "$OUT"; then fail "negativo: ERRO de command ausente no /scripts"; else ok "negativo: nenhum command declarado ausente"; fi
if grep -qE '^PROGRESS 17/17 ' "$OUT"; then ok "depois: PROGRESS 17/17 alcancado"; else fail "depois: PROGRESS 17/17 ausente ($(grep -E '^PROGRESS' "$OUT" | tail -1))"; fi
if grep -q 'unbound variable' "$OUT"; then fail "negativo: variavel unbound na saida"; else ok "negativo: sem unbound variable"; fi
if grep -qE '^HUB_IMAGE=ghcr\.io/ravileal/nervature:local$' "$CONTAINER_WORK/.env" 2>/dev/null; then ok "depois: .env com HUB_IMAGE default publicada"; else fail "depois: HUB_IMAGE no .env diverge ($(grep '^HUB_IMAGE=' "$CONTAINER_WORK/.env" 2>/dev/null))"; fi
if grep -qF -- "-v $HOST_WORK/executor/scripts:/scripts:ro" "$ARGV" 2>/dev/null; then ok "bind: declaracao usa caminho do HOST"; else fail "bind: declaracao sem bind do host ($(grep -oE '\-v [^ ]*:/scripts:ro' "$ARGV" 2>/dev/null | head -1))"; fi
if grep -qF -- "-v $CONTAINER_WORK" "$ARGV" 2>/dev/null; then fail "bind: ainda ha bind com caminho de container"; else ok "bind: nenhum bind com caminho de container"; fi
if grep -qF -- "-v $HOST_WORK/anime-data:/d" "$ARGV" 2>/dev/null; then ok "bind: chown do anime usa caminho do HOST"; else fail "bind: chown do anime sem traducao ($(grep -oE '\-v [^ ]*:/d ' "$ARGV" 2>/dev/null | head -1))"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
