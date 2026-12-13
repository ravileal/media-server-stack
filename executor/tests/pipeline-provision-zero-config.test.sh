#!/usr/bin/env bash
# pipeline-provision-zero-config.test.sh — Frente H: nome e portas automaticos.
#
# Sem inputs manuais (so MEDIA_DIR/STACK/LAN_DOMAIN, como o run base), em modo
# pipeline (EVENT_HUB_PIPELINE) o provision gera sozinho:
#   - COMPOSE_PROJECT_NAME=media-stack-<sufixo> (EVENT_HUB_RUN_ID ou openssl
#     rand -hex 3) com PROJECT_NAMED=1 => NAME_PREFIX=media-stack-<sufixo>-
#   - NGINX_HTTP_PORT/NGINX_ALT_PORT sondando o daemon: porta ocupada cai
#     para a proxima livre e e' gravada no .env; livre mantem 80/32560.
# Override explicito (env/input ou .env anterior) sempre vence; fora do modo
# pipeline (setup direto no host) o comportamento legado fica intacto.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/provision-zero-config.XXXXXX)"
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
sys.exit(0)
PYEOF
chmod +x "$T/fake-bin/docker"

run_prov() { # run_prov <rotulo> <occupied-csv> <env-linhas>
  local label="$1" occ="$2" extra="$3"
  local dest="$T/w-$label"
  mkdir -p "$dest"
  cp -a "$ROOT/." "$dest/"
  rm -f "$dest/.env" "$dest/events.json"
  rm -rf "$dest/scripts/journey-lib/node_modules"
  (
    cd "$dest" || exit 99
    export PATH="$T/fake-bin:$PATH"
    export STACK_DIR="$dest"
    export STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0
    export ANIME_IMAGE=ghcr.io/example/anideck-api:local
    export ANIME_DIR="$T/anideck-src"
    export DEPLOY_AUTO=0 MEDIA_DIR="$T/media" FAKE_OCCUPIED_PORTS="$occ"
    unset DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN DOWNLOAD_DIR EXECUTOR_WRITABLE_ROOT \
      EVENT_HUB_RUN_ID NGINX_HTTP_PORT NGINX_ALT_PORT NAME_PREFIX COMPOSE_PROJECT_NAME \
      EVENT_HUB_INPUT_NGINX_HTTP_PORT EVENT_HUB_INPUT_NGINX_ALT_PORT \
      EVENT_HUB_INPUT_NAME_PREFIX EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME
    eval "$extra"
    bash "$PROVISION" --no-up </dev/null
  ) >"$T/prov-$label.out" 2>&1
  echo "$dest"
}

env_val() { sed -n "s/^$1=//p" "$2/.env" 2>/dev/null | head -1; }

# --- A: nome automatico pelo run id + portas ocupadas caem para livres ---
D="$(run_prov runid "80,32560" 'export EVENT_HUB_PIPELINE=setup-apply EVENT_HUB_RUN_ID=4242')"
rc_out="$T/prov-runid.out"
if grep -qx 'COMPOSE_PROJECT_NAME=media-stack-4242' "$D/.env" 2>/dev/null; then ok "nome: projeto media-stack-4242 pelo EVENT_HUB_RUN_ID"; else fail "nome: projeto diverge ($(env_val COMPOSE_PROJECT_NAME "$D"))"; fi
if grep -qx 'NAME_PREFIX=media-stack-4242-' "$D/.env" 2>/dev/null; then ok "nome: prefixo media-stack-4242- derivado (PROJECT_NAMED=1)"; else fail "nome: prefixo diverge ($(env_val NAME_PREFIX "$D"))"; fi
if grep -qx 'NGINX_HTTP_PORT=81' "$D/.env" 2>/dev/null; then ok "portas: 80 ocupada -> 81 gravada"; else fail "portas: NGINX_HTTP_PORT diverge ($(env_val NGINX_HTTP_PORT "$D"))"; fi
if grep -qx 'NGINX_ALT_PORT=32561' "$D/.env" 2>/dev/null; then ok "portas: 32560 ocupada -> 32561 gravada"; else fail "portas: NGINX_ALT_PORT diverge ($(env_val NGINX_ALT_PORT "$D"))"; fi

# --- B: nome automatico por openssl (sem run id) + portas livres mantem 80/32560 ---
D="$(run_prov openssl "" 'export EVENT_HUB_PIPELINE=setup-apply')"
proj="$(env_val COMPOSE_PROJECT_NAME "$D")"
if printf '%s' "$proj" | grep -qE '^media-stack-[0-9a-f]{6}$'; then ok "nome: sufixo openssl rand -hex 3 ($proj)"; else fail "nome: sufixo inesperado ($proj)"; fi
if grep -qx 'NGINX_HTTP_PORT=80' "$D/.env" 2>/dev/null; then ok "portas: 80 livre mantem 80"; else fail "portas: livre deveria manter 80 ($(env_val NGINX_HTTP_PORT "$D"))"; fi
if grep -qx 'NGINX_ALT_PORT=32560' "$D/.env" 2>/dev/null; then ok "portas: 32560 livre mantem 32560"; else fail "portas: livre deveria manter 32560 ($(env_val NGINX_ALT_PORT "$D"))"; fi

# --- C: override explicito vence o automatico ---
D="$(run_prov explicit "80,81,32560" 'export EVENT_HUB_PIPELINE=setup-apply EVENT_HUB_RUN_ID=4242 EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME=provtest EVENT_HUB_INPUT_NAME_PREFIX=provtest- EVENT_HUB_INPUT_NGINX_HTTP_PORT=18080 EVENT_HUB_INPUT_NGINX_ALT_PORT=18081')"
if grep -qx 'COMPOSE_PROJECT_NAME=provtest' "$D/.env" 2>/dev/null; then ok "override: projeto explicito preservado"; else fail "override: projeto diverge ($(env_val COMPOSE_PROJECT_NAME "$D"))"; fi
if grep -qx 'NGINX_HTTP_PORT=18080' "$D/.env" 2>/dev/null; then ok "override: porta explicita preservada"; else fail "override: NGINX_HTTP_PORT diverge ($(env_val NGINX_HTTP_PORT "$D"))"; fi

# --- D: fora do pipeline (setup direto) o legado fica intacto ---
D="$(run_prov standalone "" 'unset EVENT_HUB_PIPELINE')"
proj="$(env_val COMPOSE_PROJECT_NAME "$D")"
if [ "$proj" = "w-standalone" ]; then ok "legado: fora do pipeline deriva do diretorio ($proj)"; else fail "legado: projeto inesperado ($proj)"; fi
if grep -qx 'NGINX_HTTP_PORT=' "$D/.env" 2>/dev/null; then ok "legado: porta vazia fora do pipeline (default do compose)"; else fail "legado: NGINX_HTTP_PORT nao deveria ser sondada ($(env_val NGINX_HTTP_PORT "$D"))"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
