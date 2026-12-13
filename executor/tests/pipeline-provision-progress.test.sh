#!/usr/bin/env bash
# pipeline-provision-progress.test.sh — impl 2 (progresso detalhado no follow).
#
# O provision emite "PROGRESS <n>/<total> <rotulo>" na entrada de cada secao
# principal, com total derivado da lista canonica de 17 secoes (§1..§12 com
# 4a/4b/5b/7b/8b; 10b dobrada na 10). Run com --no-up (DO_UP=no): apos a secao
# 8 o script sai com exit 0, entao as restantes (§8b..§12, incl. §9/§10 com
# ANIME=1 e §12 fora de plex/claim) sao emitidas como "(pulada)" ate 17/17.
# ANTES (sem o fix): zero marcadores. DEPOIS: ordem 1..17, total constante 17,
# puladas ate o fim, rotulos SEM valores de env (segredo so fora dos marcadores).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

T="$(mktemp -d /tmp/opencode/provision-progress.XXXXXX)"
trap 'rm -rf "$T"' EXIT

WRITABLE="$T/writable-copy"
mkdir -p "$T/bin"
cp -a "$ROOT/." "$WRITABLE/"
rm -f "$WRITABLE/.env" "$WRITABLE/events.json"
rm -rf "$WRITABLE/scripts/journey-lib/node_modules"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$T/bin/docker"
chmod +x "$T/bin/docker"

SECRET_CLAIM='SEGREDOCLAIM98765'
SECRET_WL='SEGREDO-WL-98765'

(
  cd "$WRITABLE" || exit 99
  export PATH="$T/bin:$PATH"
  export STACK_DIR="$WRITABLE"
  export STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0
  export ANIME_IMAGE=ghcr.io/example/anideck-api:local
  export ANIME_DIR="$T/anideck-src"
  export DEPLOY_AUTO=0 DEPLOY_REGISTRY_USER='' DEPLOY_REGISTRY_TOKEN=''
  export MEDIA_DIR="$T/media"
  export PLEX_CLAIM="$SECRET_CLAIM" WHITELIST="$SECRET_WL"
  unset DOWNLOAD_DIR EXECUTOR_WRITABLE_ROOT EVENT_HUB_PIPELINE
  bash "$PROVISION" --no-up </dev/null
) >"$T/prov.out" 2>&1
rc=$?
OUT="$T/prov.out"
MARKERS="$T/markers.txt"
grep -E '^PROGRESS [0-9]+/[0-9]+ ' "$OUT" >"$MARKERS" || true

if [ "$rc" -eq 0 ]; then ok "run: provision --no-up rc=0"; else fail "run: rc=$rc ($(tail -3 "$OUT" | tr '\n' ' ' | cut -c1-200))"; fi

n_markers="$(wc -l <"$MARKERS" | tr -d ' ')"
if [ "$n_markers" = "17" ]; then ok "marcadores: exatamente 17 linhas PROGRESS"; else fail "marcadores: esperado 17, veio $n_markers ($(tr '\n' '|' <"$MARKERS" | cut -c1-300))"; fi

if awk '{split($2,a,"/"); if (a[1]!=NR || a[2]!="17") bad=1} END{exit bad}' "$MARKERS"; then
  ok "ordem: n sequencial 1..17 com total constante 17"
else
  fail "ordem: sequencia/total divergente ($(tr '\n' '|' <"$MARKERS" | cut -c1-300))"
fi

# §8 e a 12a secao (n=12); DO_UP=no sai ali, entao 13..17 sao as puladas restantes.
puladas_restantes="$(awk '{split($2,a,"/"); if (a[1]>=13 && $0 ~ /\(pulada\)/) c++} END{print c+0}' "$MARKERS")"
if [ "$puladas_restantes" = "5" ]; then ok "early-exit §8: §8b..§12 (13..17) emitidas como (pulada) antes do exit 0"; else fail "early-exit §8: puladas restantes=$puladas_restantes esperado 5"; fi

for n in 14 15 17; do
  if awk -v n="$n" '{split($2,a,"/"); if (a[1]==n && $0 ~ /\(pulada\)/) found=1} END{exit !found}' "$MARKERS"; then
    ok "pulada: secao n=$n (§9/§10 ANIME=1 ou §12 fora de plex/claim) chega a 17/17"
  else
    fail "pulada: marcador n=$n sem sufixo (pulada)"
  fi
done

if grep -q '(pulada)' "$MARKERS" && [ "$(tail -n 1 "$MARKERS" | awk '{split($2,a,"/"); print a[1]}')" = "17" ]; then
  ok "fim: ultimo marcador e 17/17 (pulada)"
else
  fail "fim: ultimo marcador nao e 17/17 pulada"
fi

# Negativo: rotulo nunca carrega valor de env (segredo/paths so aparecem fora dos marcadores).
if grep -qE "$SECRET_CLAIM|$SECRET_WL" "$MARKERS"; then
  fail "negativo: marcador vazou valor de env (PLEX_CLAIM/WHITELIST)"
else
  ok "negativo: nenhum marcador contem PLEX_CLAIM/WHITELIST"
fi
if grep -qF "$T/" "$MARKERS"; then
  fail "negativo: marcador contem path temporario do host"
else
  ok "negativo: nenhum marcador contem path do host"
fi

# Antes/durante: o marcador 1/17 abre a secao 1, antes da 1a linha de trabalho dela (PUID=...).
m1_line="$(grep -n -m1 -E '^PROGRESS 1/17 ' "$OUT" | cut -d: -f1 || true)"
puid_line="$(grep -n -m1 'PUID=' "$OUT" | cut -d: -f1 || true)"
if [ -n "$m1_line" ] && [ -n "$puid_line" ] && [ "$m1_line" -lt "$puid_line" ]; then
  ok "durante: PROGRESS 1/17 precede o trabalho da §1 (PUID)"
else
  fail "durante: marcador 1/17 ausente ou apos a §1 (m1=${m1_line:-} puid=${puid_line:-})"
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
