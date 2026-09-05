#!/usr/bin/env bash
# e2e-rerun.sh — E2E seguro do fluxo completo (com WARP) em ambiente isolado.
#
# Sobe o stack NUM CLONE TEMPORARIO com nomes/portas/rede renomeados
# (e2e-*, 32401/32561) — NADA toca um stack vivo na mesma maquina — e roda o
# setup.sh DUAS vezes (RUN 1 do zero + RUN 2 re-run, o cenario de quem ja
# provisionou) + RUN 3 funcional (scripts/e2e-functional.py: health, auth da
# UI, script de licenca com mock do AniList, regression da corrida do
# monitor=future e plex claimado se E2E_PLEX_CLAIM). Falha se algo falhar.
#
# Inclui o warp de verdade (transmission espera warp healthy + wait-warp) —
# cobre o atraso real de startup que o customize resolve com retry.
#
# Uso: scripts/e2e-rerun.sh          (commite suas mudancas antes — testa o HEAD)
#      E2E_KEEP=1 scripts/e2e-rerun.sh   (preserva o stack no fim p/ inspecao)
# Env: E2E_TIMEOUT (default 1200s p/ cada run)
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/e2e-rerun.XXXXXX)"
COMPOSE_PROJECT_NAME=e2e
export COMPOSE_PROJECT_NAME SONARR_BASE=http://127.0.0.1:32561 \
       PLEX_PORT=32401 PLEX_CONTAINER=e2e-plex \
       MEDIA_DIR="$WORK/animes" DOWNLOAD_DIR="$WORK/dl"
RUN_TIMEOUT="${E2E_TIMEOUT:-1200}"
KEEP="${E2E_KEEP:-0}"
export E2E_NO_WARP="${E2E_NO_WARP:-0}"
PASS=0
FAIL=0

cleanup() {
  if [ "$KEEP" = "1" ]; then
    echo ""
    echo "== E2E_KEEP=1 — stack PRESERVADO p/ inspecao =="
    echo "  stack dir: $WORK/stack"
    echo "  UIs (nginx :32561, Host header): sonarr.localhost / transmission.localhost"
    echo "  Plex: http://localhost:32401/web (primeiro acesso pede claim)"
    echo "  logs: cd $WORK/stack && docker compose logs -f"
    echo "  limpar depois: cd $WORK/stack && docker compose down -v && rm -rf $WORK"
    return
  fi
  (cd "$WORK/stack" 2>/dev/null && docker compose down -v >/dev/null 2>&1) || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "== E2E re-run (warp incluso) em $WORK =="
git clone -q "$ROOT" "$WORK/stack" || { echo "ERRO: git clone"; exit 1; }
mkdir -p "$WORK/animes" "$WORK/dl"

# isola o compose: so nomes de container + portas do host mudam (warp FICA);
# E2E_NO_WARP=1 remove o warp (registro na Cloudflare pode falhar em CI/IP de
# datacenter) + depends_on + wait-warp + proxy_url do transmission
python3 - "$WORK/stack/docker-compose.yml" <<'PY'
import os
import sys
p = sys.argv[1]
src = open(p).read()
def rep(old, new, label):
    global src
    assert old in src, f"anchor: {label}"
    src = src.replace(old, new, 1)
rep("    container_name: plex\n", "    container_name: e2e-plex\n", "plex")
rep('      - "32400:32400"\n', '      - "32401:32400"\n', "plex port")
rep("    container_name: transmission\n", "    container_name: e2e-transmission\n", "transmission")
rep("    container_name: nginx\n", "    container_name: e2e-nginx\n", "nginx")
rep('      - "80:80"          # se a porta 80 estiver ocupada, troque para 8080:80\n', '', "porta 80")
rep('      - "32560:80"\n', '      - "32561:80"\n', "nginx port")
rep("    container_name: sonarr\n", "    container_name: e2e-sonarr\n", "sonarr")
if os.environ.get("E2E_NO_WARP") == "1":
    lines = src.splitlines(keepends=True)
    start = next(i for i, l in enumerate(lines) if l.startswith("  # Proxy SOCKS5 interno"))
    end = next(i for i, l in enumerate(lines) if "start_period: 30s" in l)
    del lines[start:end + 1]
    if lines[start].strip() == "":
        del lines[start]
    src = "".join(lines)
    rep("    depends_on:\n      warp:\n        condition: service_healthy\n", "", "depends_on warp")
    rep("      - ./transmission/config/custom-cont-init.d:/custom-cont-init.d:ro\n", "", "cont-init warp")
    print("E2E_NO_WARP=1: warp removido do compose")
else:
    rep("    container_name: warp\n", "    container_name: e2e-warp\n", "warp")
open(p, "w").write(src)
PY
if [ "$E2E_NO_WARP" = "1" ]; then
  sed -i '/proxy_url/d' "$WORK/stack/transmission/settings.template.json"
fi

run_setup() { # run_setup <label>
  local label="$1"
  local log="$WORK/run$label.log"
  echo ""
  echo "########## RUN $label ##########"
  (cd "$WORK/stack" && timeout "$RUN_TIMEOUT" ./setup.sh --yes > "$log" 2>&1)
  local code=$?
  echo "RUN${label}_EXIT=$code"
  if [ "$code" -ne 0 ]; then
    echo "  RUN $label falhou (exit $code) — ultimas linhas:"
    tail -15 "$log"
    return 1
  fi
  local bad
  bad="$(grep -nE "FALHOU|ERRO|Traceback|Error" "$log" | grep -v "PLEX_CLAIM=<oculto>" || true)"
  if [ -n "$bad" ]; then
    echo "  RUN $label tem falhas:"
    echo "$bad" | head -15
    return 1
  fi
  echo "  RUN $label: sem FALHOU/ERRO/Traceback ✓"
}

# RUN 1: setup do zero — espera-se "criado" + "teste de conexao OK"
echo ""
echo "== verificando warp (registro na Cloudflare pode demorar) =="
if run_setup 1; then
  grep -q "Download client Transmission: criado" "$WORK/run1.log" \
    && grep -q "teste de conexao OK" "$WORK/run1.log" \
    && PASS=$((PASS+1)) || { echo "  RUN 1 sem criacao/teste OK esperados"; FAIL=$((FAIL+1)); }
else
  FAIL=$((FAIL+1))
fi

# RUN 2: re-run — espera-se tudo "ja existe", zero falhas (cenario do user)
if run_setup 2; then
  grep -q "Download client Transmission: ja existe" "$WORK/run2.log" \
    && grep -q "Indexer Nyaa: ja existe" "$WORK/run2.log" \
    && grep -q "ja existe (id=1)" "$WORK/run2.log" \
    && PASS=$((PASS+1)) || { echo "  RUN 2 sem os 'ja existe' esperados"; FAIL=$((FAIL+1)); }
else
  FAIL=$((FAIL+1))
fi

# RUN 3: validacoes funcionais (health, auth UI, script de licenca com mock,
# regression da corrida do monitor=future, plex claimado se E2E_PLEX_CLAIM)
echo ""
echo "########## RUN 3 (funcional) ##########"
(cd "$WORK/stack" && timeout "$RUN_TIMEOUT" python3 scripts/e2e-functional.py > "$WORK/run3.log" 2>&1)
rc=$?
echo "RUN3_EXIT=$rc"
if [ "$rc" -eq 0 ]; then
  echo "  RUN 3: funcional OK ✓"
  PASS=$((PASS+1))
else
  echo "  RUN 3 falhou — log:"
  tail -25 "$WORK/run3.log"
  FAIL=$((FAIL+1))
fi

echo ""
echo "== RESULTADO E2E: $PASS passaram, $FAIL falharam =="
[ "$FAIL" -eq 0 ]
