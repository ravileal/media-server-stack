#!/usr/bin/env bash
# pipeline-provision-vpn-notty.test.sh — Frente I: §6 VPN sem TTY.
#
# Medicao do run 16: o provision em modo pipeline ja fecha o §6 sem ler stdin
# (AUTOYES=1; warp.conf existente mantido, tentativas de ~10s exit 1 por
# outra camada) — mas o setup.sh standalone, sem --yes e sem TTY, TRAVA no
# primeiro ask() com stdin de pipe aberto (reproduzido: timeout 15 kill).
# Correcao: ask() (e as leituras irmaas DO_UP/NOVO_CLAIM) nunca leem stdin
# quando ele nao e' um TTY — default direto. Com TTY, interativo intacto;
# dep_wait_manual (resposta via pipe do setup-deps-flow) NAO e' tocado.
# Credencial explicita (VPN_CONF/VPN_CRED por env) continua valendo.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"
SETUP="$ROOT/setup.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/provision-vpn-notty.XXXXXX)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/fake-bin"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$T/fake-bin/docker"
chmod +x "$T/fake-bin/docker"

mkcopy() { # mkcopy <dest>
  mkdir -p "$1"
  cp -a "$ROOT/." "$1/"
  rm -f "$1/.env" "$1/events.json"
  rm -rf "$1/scripts/journey-lib/node_modules"
}

prov_env() { # prov_env <dest> — env base dos cenarios de provision
  export PATH="$T/fake-bin:$PATH"
  export STACK_DIR="$1"
  export EVENT_HUB_PIPELINE=setup-apply
  export EVENT_HUB_INPUT_MEDIA_DIR="$T/media" EVENT_HUB_INPUT_STACK=headless EVENT_HUB_INPUT_LAN_DOMAIN=test
  export HUB=1 ANIME=1 ANIME_IMAGE=ghcr.io/example/anideck-api:local DEPLOY_AUTO=0
  unset VPN VPN_CRED VPN_CONF DOWNLOAD_DIR EXECUTOR_WRITABLE_ROOT
  unset DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN
}

# --- A: provision pipeline, warp.conf existente, stdin pipe aberto (sleep) ---
D="$T/a"; mkcopy "$D"; mkdir -p "$D/vpn"; printf '[Interface]\nPrivateKey = dummy\n' > "$D/vpn/warp.conf"
S=$(date +%s)
(
  cd "$D" || exit 99
  prov_env "$D"
  timeout 30 bash "$PROVISION" --no-up < <(sleep 20)
) >"$T/a.out" 2>&1
rc=$?
el=$(( $(date +%s) - S ))
if [ "$rc" -eq 0 ] && [ "$el" -lt 20 ]; then ok "A: pipeline sem TTY com warp.conf conclui §6 sem hang (${el}s)"; else fail "A: rc=$rc apos ${el}s ($(grep -E 'Credencial|warp.conf' "$T/a.out" | tail -1))"; fi
if grep -q 'warp.conf already exists' "$T/a.out"; then ok "A: warp.conf existente preservado"; else fail "A: warp.conf nao mantido"; fi

# --- B: provision pipeline, sem warp.conf (register stub) -> default warp ---
D="$T/b"; mkcopy "$D"
cat >"$D/scripts/warp-register.py" <<'PY'
import pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index("--out") + 1])
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text("[Interface]\nPrivateKey = stub\n")
print(f"   {out} written (mode 600) | peer stub")
PY
(
  cd "$D" || exit 99
  prov_env "$D"
  timeout 30 bash "$PROVISION" --no-up < <(sleep 20)
) >"$T/b.out" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then ok "B: sem warp.conf conclui com default warp"; else fail "B: rc=$rc ($(tail -2 "$T/b.out" | tr '\n' ' '))"; fi
if grep -q '^VPN=gluetun$' "$D/.env" 2>/dev/null; then ok "B: .env com VPN=gluetun"; else fail "B: VPN diverge ($(grep '^VPN=' "$D/.env" 2>/dev/null))"; fi

# --- C: caminho explicito presente vale; ausente falha nomeado ---
D="$T/c"; mkcopy "$D"; printf '[Interface]\nPrivateKey = custom\n' > "$T/custom.conf"
(
  cd "$D" || exit 99
  prov_env "$D"
  export VPN_CONF="$T/custom.conf"
  timeout 30 bash "$PROVISION" --no-up </dev/null
) >"$T/c.out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'VPN_CONF_FILE=/vpn/custom.conf' "$D/.env" 2>/dev/null; then ok "C: VPN_CONF explicito presente vale (/vpn/custom.conf)"; else fail "C: rc=$rc ($(grep -E '^VPN_CONF' "$D/.env" 2>/dev/null))"; fi
D="$T/c2"; mkcopy "$D"
(
  cd "$D" || exit 99
  prov_env "$D"
  export VPN_CONF="$T/inexistente.conf"
  timeout 30 bash "$PROVISION" --no-up </dev/null
) >"$T/c2.out" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'inexistente.conf' "$T/c2.out"; then ok "C2: VPN_CONF explicito ausente falha nomeado rc=$rc"; else fail "C2: rc=$rc esperado !=0 nomeando o caminho"; fi

# --- E: setup.sh em contexto pipeline sem TTY e sem --yes nao trava no primeiro ask ---
# (standalone fora do pipeline mantem respostas via pipe: setup-deps-flow)
D="$T/e"; mkcopy "$D"
S=$(date +%s)
(
  cd "$D" || exit 99
  export PATH="$T/fake-bin:$PATH"
  export MEDIA_DIR="$T/media" STACK=headless VPN=none HOME="$T" EVENT_HUB_PIPELINE=setup-apply
  timeout 30 bash "$SETUP" --no-up < <(sleep 20)
) >"$T/e.out" 2>&1
rc=$?
el=$(( $(date +%s) - S ))
if [ "$rc" -eq 0 ] && [ "$el" -lt 20 ]; then ok "E: setup.sh sem TTY conclui sem hang (${el}s)"; else fail "E: rc=$rc apos ${el}s (esperado 0 rapido; 124 = hang)"; fi
if grep -q 'Configs prontas' "$T/e.out"; then ok "E: chegou ao fim do --no-up"; else fail "E: nao chegou ao fim ($(tail -2 "$T/e.out" | tr '\n' ' ' | cut -c1-160))"; fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
