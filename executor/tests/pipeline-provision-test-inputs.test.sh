#!/usr/bin/env bash
# pipeline-provision-test-inputs.test.sh — Frente F (run de teste isolado).
#
# O run de teste no hub local precisa de portas e prefixo proprios sem tocar
# nos defaults globais: NGINX_HTTP_PORT, NGINX_ALT_PORT, NAME_PREFIX e
# COMPOSE_PROJECT_NAME viram inputs OPCIONAIS declarados do setup-apply
# (nerv.json) e o loop EVENT_HUB_INPUT_* do provision os mapeia para o env.
# ANTES: o manifesto nao os declarava (o /nerv/run rejeita input nao
# declarado) e o loop ignorava os prefixados.
# DEPOIS: declarados, mapeados, e o .env gerado carrega os valores do run.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"
MANIFEST="$ROOT/nerv.json"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

# --- manifesto declara os quatro inputs opcionais ---
for name in NGINX_HTTP_PORT NGINX_ALT_PORT NAME_PREFIX COMPOSE_PROJECT_NAME; do
  if python3 -c "
import json,sys
d=json.load(open('$MANIFEST'))
p=[x for x in d['pipelines'] if x['slug']=='setup-apply'][0]
f=[i for i in p.get('inputs',[]) if i.get('name')=='$name']
sys.exit(0 if len(f)==1 and not f[0].get('required') else 1)
"; then ok "manifesto: input opcional $name declarado"; else fail "manifesto: input $name ausente ou required"; fi
done

T="$(mktemp -d /tmp/opencode/provision-test-inputs.XXXXXX)"
trap 'rm -rf "$T"' EXIT
WRITABLE="$T/writable-copy"
mkdir -p "$T/bin"
cp -a "$ROOT/." "$WRITABLE/"
rm -f "$WRITABLE/.env" "$WRITABLE/events.json"
rm -rf "$WRITABLE/scripts/journey-lib/node_modules"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$T/bin/docker"
chmod +x "$T/bin/docker"

(
  cd "$WRITABLE" || exit 99
  export PATH="$T/bin:$PATH"
  export STACK_DIR="$WRITABLE"
  export STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0
  export ANIME_IMAGE=ghcr.io/example/anideck-api:local
  export ANIME_DIR="$T/anideck-src"
  export DEPLOY_AUTO=0 MEDIA_DIR="$T/media"
  export EVENT_HUB_INPUT_NGINX_HTTP_PORT=18080 EVENT_HUB_INPUT_NGINX_ALT_PORT=18081
  export EVENT_HUB_INPUT_NAME_PREFIX=provtest- EVENT_HUB_INPUT_COMPOSE_PROJECT_NAME=provtest
  unset DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN DOWNLOAD_DIR EXECUTOR_WRITABLE_ROOT EVENT_HUB_PIPELINE NGINX_HTTP_PORT NGINX_ALT_PORT NAME_PREFIX COMPOSE_PROJECT_NAME
  bash "$PROVISION" --no-up </dev/null
) >"$T/prov.out" 2>&1
rc=$?
OUT="$T/prov.out"

if [ "$rc" -eq 0 ]; then ok "run: provision --no-up rc=0"; else fail "run: rc=$rc ($(tail -3 "$OUT" | tr '\n' ' ' | cut -c1-200))"; fi
for kv in 'NGINX_HTTP_PORT=18080' 'NGINX_ALT_PORT=18081' 'NAME_PREFIX=provtest-' 'COMPOSE_PROJECT_NAME=provtest'; do
  if grep -qxF "$kv" "$WRITABLE/.env" 2>/dev/null; then ok "depois: .env com $kv"; else fail "depois: .env sem $kv ($(grep -E '^(NGINX_HTTP_PORT|NGINX_ALT_PORT|NAME_PREFIX|COMPOSE_PROJECT_NAME)=' "$WRITABLE/.env" 2>/dev/null | tr '\n' ' '))"; fi
done
if grep -q 'unbound variable' "$OUT"; then fail "negativo: variavel unbound na saida"; else ok "negativo: sem unbound variable"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
