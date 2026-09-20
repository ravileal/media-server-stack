#!/usr/bin/env bash
# e2e-sablier.sh — E2E do Sablier no ambiente e2e.
#
# Prova o ciclo completo de um service com escala para zero:
#   1. target dormindo (container parado)
#   2. request pelo nginx -> pagina de espera do Sablier + container subindo
#   3. depois do cold start -> a aplicacao REAL respondendo pelo proxy
#   4. session expira -> volta a dormir sozinho
#
# Uso:  scripts/e2e-sablier.sh
# Env:  ALVO (container, default e2e-seerr) / HOST_HDR / PORT / SESSAO (informativo)
set -uo pipefail

# Parametrizado: o default antigo era o stack "de casa" (e2e-seerr em 32561). O harness
# roda com projeto proprio, entao os nomes vem do NAME_PREFIX.
PRE="${NAME_PREFIX:-e2e-}"
ALVO="${ALVO:-${PRE}seerr}"
HOST_HDR="${HOST_HDR:-seerr.localhost}"
PORT="${PORT:-${NGINX_ALT_PORT:-32561}}"
SESSAO="${SESSAO:-1m}"
API="http://127.0.0.1:${PORT}/"
RESP="$(mktemp -d)"
trap 'rm -rf "$RESP"' EXIT

estado() { docker inspect "$ALVO" --format '{{.State.Status}}' 2>/dev/null || echo missing; }
saude()  { docker inspect "$ALVO" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}sem-healthcheck{{end}}' 2>/dev/null || echo '-'; }
line()  { printf '  %-42s %s\n' "$1" "$2"; }
failure()  { echo "  !! FALHOU: $1"; FAILURES=$((FAILURES+1)); }
FAILURES=0

echo "== E2E Sablier — target=$ALVO via http://127.0.0.1:$PORT (Host: $HOST_HDR)"
echo

# ---------- 1. garantir o estado dormindo ----------
docker stop "$ALVO" >/dev/null 2>&1
for _ in $(seq 1 20); do [ "$(estado)" = "exited" ] && break; sleep 1; done
line "1) dormindo (scale-to-zero)" "$(estado) [esperado exited]"
[ "$(estado)" = "exited" ] || failure "o container nao parou"

# ---------- 2. primeiro request: deve acordar ----------
T0=$(date +%s%N)
COD=$(curl -s -o "$RESP/espera.html" -w '%{http_code}' -H "Host: $HOST_HDR" --max-time 30 "$API")
MS=$(( ($(date +%s%N)-T0)/1000000 ))
line "2) request no 1o toque" "HTTP $COD em ${MS}ms [esperado 200]"
[ "$COD" = "200" ] || failure "nginx nao respondeu (HTTP $COD)"
if grep -qiE 'sablier|loading|hacker|starting' "$RESP/espera.html"; then
  line "   pagina de espera do Sablier" "OK"
else
  line "   pagina de espera do Sablier" "$(head -c 70 "$RESP/espera.html" | tr -d '\n')"
  failure "o corpo nao parece a pagina de espera"
fi
sleep 2
EST=$(estado); SAU=$(saude)

# A assercao original exigia `running` depois de um `sleep 2` fixo e falhava: o app leva ~14s
# para subir (medido no passo 3), entao 2s depois do request ele ainda esta' iniciando — e o
# healthcheck reporta `unhealthy` enquanto o `start_period` nao termina. O que o passo 2 tem que
# provar e' que o SABLIER REAGIU ao request (saiu de `exited`), nao que o app ja' esta' pronto —
# isso e' o passo 3. Esperar um pouco evita o falso negativo sem esconder o caso real de falha:
# se o Sablier nao subir, o container continua `exited` e a assercao ainda falha.
for _ in $(seq 1 15); do
  [ "$(estado)" != "exited" ] && break
  sleep 1
done
EST=$(estado); SAU=$(saude)
line "   container apos o request" "$EST / saude=$SAU [esperado running]"
[ "$EST" = "running" ] || failure "o Sablier nao subiu o container"

# ---------- 3. cold start -> aplicacao servida ----------
START=$(date +%s%N)
OK=0
for _ in $(seq 1 90); do
  COD=$(curl -s -o "$RESP/app.txt" -w '%{http_code}' -H "Host: $HOST_HDR" --max-time 20 "${API}api/v1/status")
  if [ "$COD" = "200" ] && grep -q '"version"' "$RESP/app.txt"; then OK=1; break; fi
  sleep 2
done
COLD=$(( ($(date +%s%N)-START)/1000000 ))
line "3) cold start ate servir o app" "HTTP $COD em $((COLD/1000))s [esperado 200]"
if [ "$OK" = "1" ]; then
  line "   identidade (api/v1/status)" "$(head -c 88 "$RESP/app.txt")"
  line "   healthcheck do target" "$(saude)"
else
  failure "o app nao respondeu pelo proxy depois do cold start"
fi

# ---------- 3b. a route do shim (Litefin) tambem precisa estar protegida ----------
COD_SHIM=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: litefin-seerr' --max-time 20 \
            "${API}api/v1/discover/tv?genre=16")
case "$COD_SHIM" in
  200) line "3b) route do Litefin (litefin-seerr)" "HTTP 200 (app acordado e servindo)" ;;
  401|403) line "3b) route do Litefin (litefin-seerr)" "HTTP $COD_SHIM (app respondendo; API pede key)" ;;
  *)      line "3b) route do Litefin (litefin-seerr)" "HTTP $COD_SHIM"
          failure "route litefin-seerr nao chegou no app (502 = diretiva proxy_wasm faltando nesse server)" ;;
esac
# ---------- 4. session expira -> dorme de new ----------
line "4) aguardando a session ($SESSAO) expirar" "..."
T1=$(date +%s)
for _ in $(seq 1 90); do [ "$(estado)" = "exited" ] && break; sleep 5; done
DEITOU=$(( $(date +%s)-T1 ))
line "   voltou a dormir sozinho" "$(estado) apos ${DEITOU}s [esperado exited]"
[ "$(estado)" = "exited" ] || failure "nao voltou a dormir (session nao expirou?)"

echo
if [ "$FAILURES" = "0" ]; then echo "== E2E SABLIER: PASSOU"; else echo "== E2E SABLIER: $FAILURES FALHA(S)"; fi
exit "$FAILURES"
