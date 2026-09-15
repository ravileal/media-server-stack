#!/usr/bin/env bash
# e2e-sablier.sh — E2E do Sablier no ambiente e2e.
#
# Prova o ciclo completo de um servico com escala para zero:
#   1. alvo dormindo (container parado)
#   2. request pelo nginx -> pagina de espera do Sablier + container subindo
#   3. depois do cold start -> a aplicacao REAL respondendo pelo proxy
#   4. sessao expira -> volta a dormir sozinho
#
# Uso:  scripts/e2e-sablier.sh
# Env:  ALVO (container, default e2e-jellyseerr) / HOST_HDR / PORT / SESSAO (informativo)
set -uo pipefail

ALVO="${ALVO:-e2e-jellyseerr}"
HOST_HDR="${HOST_HDR:-jellyseerr.localhost}"
PORT="${PORT:-32561}"
SESSAO="${SESSAO:-1m}"
API="http://127.0.0.1:${PORT}/"
RESP="$(mktemp -d)"
trap 'rm -rf "$RESP"' EXIT

estado() { docker inspect "$ALVO" --format '{{.State.Status}}' 2>/dev/null || echo ausente; }
saude()  { docker inspect "$ALVO" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}sem-healthcheck{{end}}' 2>/dev/null || echo '-'; }
linha()  { printf '  %-42s %s\n' "$1" "$2"; }
falha()  { echo "  !! FALHOU: $1"; FALHAS=$((FALHAS+1)); }
FALHAS=0

echo "== E2E Sablier — alvo=$ALVO via http://127.0.0.1:$PORT (Host: $HOST_HDR)"
echo

# ---------- 1. garantir o estado dormindo ----------
docker stop "$ALVO" >/dev/null 2>&1
for _ in $(seq 1 20); do [ "$(estado)" = "exited" ] && break; sleep 1; done
linha "1) dormindo (scale-to-zero)" "$(estado) [esperado exited]"
[ "$(estado)" = "exited" ] || falha "o container nao parou"

# ---------- 2. primeiro request: deve acordar ----------
T0=$(date +%s%N)
COD=$(curl -s -o "$RESP/espera.html" -w '%{http_code}' -H "Host: $HOST_HDR" --max-time 30 "$API")
MS=$(( ($(date +%s%N)-T0)/1000000 ))
linha "2) request no 1o toque" "HTTP $COD em ${MS}ms [esperado 200]"
[ "$COD" = "200" ] || falha "nginx nao respondeu (HTTP $COD)"
if grep -qiE 'sablier|loading|hacker|starting' "$RESP/espera.html"; then
  linha "   pagina de espera do Sablier" "OK"
else
  linha "   pagina de espera do Sablier" "$(head -c 70 "$RESP/espera.html" | tr -d '\n')"
  falha "o corpo nao parece a pagina de espera"
fi
sleep 2
EST=$(estado); SAU=$(saude)
linha "   container apos o request" "$EST / saude=$SAU [esperado running]"
[ "$EST" = "running" ] || falha "o Sablier nao subiu o container"

# ---------- 3. cold start -> aplicacao servida ----------
INICIO=$(date +%s%N)
OK=0
for _ in $(seq 1 90); do
  COD=$(curl -s -o "$RESP/app.txt" -w '%{http_code}' -H "Host: $HOST_HDR" --max-time 20 "${API}api/v1/status")
  if [ "$COD" = "200" ] && grep -q '"version"' "$RESP/app.txt"; then OK=1; break; fi
  sleep 2
done
COLD=$(( ($(date +%s%N)-INICIO)/1000000 ))
linha "3) cold start ate servir o app" "HTTP $COD em $((COLD/1000))s [esperado 200]"
if [ "$OK" = "1" ]; then
  linha "   identidade (api/v1/status)" "$(head -c 88 "$RESP/app.txt")"
  linha "   healthcheck do alvo" "$(saude)"
else
  falha "o app nao respondeu pelo proxy depois do cold start"
fi

# ---------- 3b. a rota do shim (Litefin) tambem precisa estar protegida ----------
COD_SHIM=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: litefin-seerr' --max-time 20 \
            "${API}api/v1/discover/tv?genre=16")
case "$COD_SHIM" in
  200) linha "3b) rota do Litefin (litefin-seerr)" "HTTP 200 (app acordado e servindo)" ;;
  401|403) linha "3b) rota do Litefin (litefin-seerr)" "HTTP $COD_SHIM (app respondendo; API pede chave)" ;;
  *)      linha "3b) rota do Litefin (litefin-seerr)" "HTTP $COD_SHIM"
          falha "rota litefin-seerr nao chegou no app (502 = diretiva proxy_wasm faltando nesse server)" ;;
esac
# ---------- 4. sessao expira -> dorme de novo ----------
linha "4) aguardando a sessao ($SESSAO) expirar" "..."
T1=$(date +%s)
for _ in $(seq 1 90); do [ "$(estado)" = "exited" ] && break; sleep 5; done
DEITOU=$(( $(date +%s)-T1 ))
linha "   voltou a dormir sozinho" "$(estado) apos ${DEITOU}s [esperado exited]"
[ "$(estado)" = "exited" ] || falha "nao voltou a dormir (sessao nao expirou?)"

echo
if [ "$FALHAS" = "0" ]; then echo "== E2E SABLIER: PASSOU"; else echo "== E2E SABLIER: $FALHAS FALHA(S)"; fi
exit "$FALHAS"
