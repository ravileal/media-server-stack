#!/usr/bin/env bash
# pipeline-provision-env-unbound.test.sh — run 6 do hub (stage provision).
#
# Bug: em clone limpo (sem .env) o provision morria no heredoc `cat > .env.tmp`
# com `DEPLOY_REGISTRY_USER: unbound variable` (set -u): as duas variaveis so
# eram atribuidas quando existia .env para le-las, e o env do stage do pipeline
# nao as exporta. Os testes irmãos exportavam as duas vazias e mascaravam o bug.
#
# ANTES (sem o fix): rc=1, `.env.tmp` com 0 byte, nenhum `.env`.
# DEPOIS: rc=0, `.env` gerado com DEPLOY_REGISTRY_USER=/TOKEN= vazios, sem
# `unbound variable` na saida; e um `.env` anterior com credenciais e' preservado.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/provision-env-unbound.XXXXXX)"
trap 'rm -rf "$T"' EXIT

run_clean() { # run_clean <destino> <out> — provision --no-up sem as duas variaveis de registry
  local dest="$1" out="$2"
  mkdir -p "$T/bin"
  printf '%s\n' '#!/bin/sh' 'exit 0' > "$T/bin/docker"
  chmod +x "$T/bin/docker"
  (
    cd "$dest" || exit 99
    export PATH="$T/bin:$PATH"
    export STACK_DIR="$dest"
    export STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0
    export ANIME_IMAGE=ghcr.io/example/anideck-api:local
    export ANIME_DIR="$T/anideck-src"
    export DEPLOY_AUTO=0
    export MEDIA_DIR="$T/media"
    unset DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN DOWNLOAD_DIR EXECUTOR_WRITABLE_ROOT EVENT_HUB_PIPELINE
    bash "$PROVISION" --no-up </dev/null
  ) >"$out" 2>&1
}

# --- Cenario 1: clone limpo, sem .env, sem as variaveis no ambiente (o run 6) ---
CLEAN="$T/clean"
mkdir -p "$CLEAN"
cp -a "$ROOT/." "$CLEAN/"
rm -f "$CLEAN/.env" "$CLEAN/events.json"
rm -rf "$CLEAN/scripts/journey-lib/node_modules"

run_clean "$CLEAN" "$T/clean.out"
rc=$?
OUT="$T/clean.out"

if [ "$rc" -eq 0 ]; then ok "limpo: provision --no-up rc=0"; else fail "limpo: rc=$rc ($(tail -3 "$OUT" | tr '\n' ' ' | cut -c1-200))"; fi
if grep -q 'unbound variable' "$OUT"; then fail "limpo: saida contem 'unbound variable'"; else ok "limpo: nenhuma variavel unbound na saida"; fi
if grep -q '^PROGRESS 7/17 gera .env$' "$OUT"; then ok "durante: PROGRESS 7/17 gera .env emitido"; else fail "durante: PROGRESS 7/17 ausente"; fi
if [ -f "$CLEAN/.env" ]; then ok "depois: .env gerado"; else fail "depois: .env ausente"; fi
if [ -e "$CLEAN/.env.tmp" ]; then fail "depois: .env.tmp nao foi promovido"; else ok "depois: .env.tmp promovido (some)"; fi
if grep -q '^DEPLOY_REGISTRY_USER=$' "$CLEAN/.env" 2>/dev/null; then ok "depois: DEPLOY_REGISTRY_USER= vazio no .env"; else fail "depois: DEPLOY_REGISTRY_USER= ausente/nao vazio ($(grep '^DEPLOY_REGISTRY_USER=' "$CLEAN/.env" 2>/dev/null | cut -c1-80))"; fi
if grep -q '^DEPLOY_REGISTRY_TOKEN=$' "$CLEAN/.env" 2>/dev/null; then ok "depois: DEPLOY_REGISTRY_TOKEN= vazio no .env"; else fail "depois: DEPLOY_REGISTRY_TOKEN= ausente/nao vazio"; fi
if [ -s "$CLEAN/events.json" ]; then ok "depois: events.json gerado"; else fail "depois: events.json ausente/vazio"; fi

# --- Cenario 2: .env anterior com credenciais e' preservado ---
KEEP="$T/keep"
mkdir -p "$KEEP"
cp -a "$ROOT/." "$KEEP/"
rm -f "$KEEP/events.json"
rm -rf "$KEEP/scripts/journey-lib/node_modules"
printf '%s\n' 'DEPLOY_REGISTRY_USER=alguem' 'DEPLOY_REGISTRY_TOKEN=segredo-registrado' > "$KEEP/.env"

run_clean "$KEEP" "$T/keep.out"
rc=$?
OUT="$T/keep.out"

if [ "$rc" -eq 0 ]; then ok "keep: provision --no-up rc=0"; else fail "keep: rc=$rc ($(tail -3 "$OUT" | tr '\n' ' ' | cut -c1-200))"; fi
if grep -q '^DEPLOY_REGISTRY_USER=alguem$' "$KEEP/.env" 2>/dev/null; then ok "keep: usuario do .env anterior preservado"; else fail "keep: DEPLOY_REGISTRY_USER nao preservado"; fi
if grep -q '^DEPLOY_REGISTRY_TOKEN=segredo-registrado$' "$KEEP/.env" 2>/dev/null; then ok "keep: token do .env anterior preservado"; else fail "keep: DEPLOY_REGISTRY_TOKEN nao preservado"; fi
if grep -q 'segredo-registrado' "$OUT"; then fail "keep: token vazou para a saida"; else ok "keep: token fora da saida"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
