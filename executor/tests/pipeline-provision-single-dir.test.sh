#!/usr/bin/env bash
# pipeline-provision-single-dir.test.sh — contrato do diretorio unico (spec 6):
# o manifesto pede SO MEDIA_DIR (default $cwd, resolvido pelo CLI do motor);
# DOWNLOAD_DIR nao e mais input nem env de stage. No provision, DOWNLOAD_DIR e
# derivado de MEDIA_DIR (<dir>/downloads, barra final normalizada) quando nao
# definido; explicito (env direto) e o do .env anterior (re-run) continuam vencendo.
#
# Dinamico no padrao do harness de indexers: copia do checkout em temp, docker
# stub, provision --no-up (nunca contra stack vivo), medindo ANTES (fixture/.env
# anterior), DURANTE (stdout) e DEPOIS (.env gerado), com assercao positiva e
# negativa por caso. Sai 1 se qualquer assert falhar.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"
MANIFEST="$ROOT/nerv.json"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

# --- manifesto: um so input de diretorio, MEDIA_DIR com default $cwd ----------
if python3 - "$MANIFEST" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
inputs = cfg["pipelines"][0]["inputs"]
names = [i["name"] for i in inputs]
media = next(i for i in inputs if i["name"] == "MEDIA_DIR")
assert "DOWNLOAD_DIR" not in names, names
assert media.get("label") == "Directory", media
assert media.get("default") == "$cwd", media
envs = cfg["pipelines"][0]["stages"][0]["env"]
assert "EVENT_HUB_INPUT_DOWNLOAD_DIR" not in envs, envs
assert "EVENT_HUB_INPUT_MEDIA_DIR" in envs, envs
PY
then
  ok "manifesto: so MEDIA_DIR (default \$cwd, label Directory), sem DOWNLOAD_DIR input/env"
else
  fail "manifesto: esperado so MEDIA_DIR com default \$cwd e sem DOWNLOAD_DIR"
fi

# --- dinamico: provision --no-up em copia temporaria ---------------------------
# run_case <desc> <sufixo MEDIA_DIR> <sufixo DOWNLOAD_DIR|UNSET> <sufixo prior .env|nenhuma>
#          <sufixo esperado no .env>
# Os caminhos sao sufixos sobre o tempdir do caso (o provision faz mkdir dos dirs,
# entao /x absoluto nao serve); a barra final e a derivacao sao as mesmas.
run_case() {
  local desc="$1" media_suf="$2" dl_suf="$3" prior_suf="$4" esperado_suf="$5"
  local dir prov_out prov_rc depois media esperado

  dir="$(mktemp -d /tmp/opencode/provision-single-dir.XXXXXX)"
  media="$dir$media_suf"
  esperado="$dir$esperado_suf"
  cp -a "$ROOT/." "$dir/"
  rm -f "$dir/.env"
  rm -rf "$dir/scripts/journey-lib/node_modules"
  if [ "$prior_suf" != nenhuma ]; then
    printf '%s\n' "DOWNLOAD_DIR=$dir$prior_suf" > "$dir/.env"
  fi

  mkdir -p "$dir/bin"
  printf '%s\n' '#!/bin/sh' 'exit 0' > "$dir/bin/docker"
  chmod +x "$dir/bin/docker"

  prov_out="$(
    cd "$dir" || exit 99
    unset DOWNLOAD_DIR
    [ "$dl_suf" != UNSET ] && export DOWNLOAD_DIR="$dir$dl_suf"
    PATH="$dir/bin:$PATH" \
      STACK_DIR="$dir" \
      MEDIA_DIR="$media" \
      STACK=headless VPN=none HUB=1 ANIME=1 PROXY=0 PTBR_SUBS=0 PLAYER=0 \
      ANIME_IMAGE='ghcr.io/example/anideck-api:local' \
      ANIME_DIR="$dir/anideck-src" \
      DEPLOY_AUTO=0 DEPLOY_REGISTRY_USER='' DEPLOY_REGISTRY_TOKEN='' \
      bash executor/scripts/pipeline-provision-stack.sh --no-up </dev/null 2>&1
  )"
  prov_rc=$?
  if [ "$prov_rc" -ne 0 ]; then
    fail "$desc: provision --no-up rc=$prov_rc ($(printf '%s' "$prov_out" | tr '\n' ' ' | cut -c1-200))"
    rm -rf "$dir"
    return
  fi
  ok "$desc: provision --no-up rc=0"

  # DURANTE: stdout resolve o DOWNLOAD_DIR efetivo.
  if printf '%s\n' "$prov_out" | grep -Fq -- "-> DOWNLOAD_DIR=$esperado"; then
    ok "$desc: DURANTE stdout DOWNLOAD_DIR=$esperado"
  else
    fail "$desc: DURANTE stdout sem DOWNLOAD_DIR=$esperado"
  fi

  # DEPOIS: .env gerado com a linha exata uma unica vez.
  depois="$(sed -n 's/^DOWNLOAD_DIR=//p' "$dir/.env" 2>/dev/null | head -1)"
  if [ "$depois" = "$esperado" ]; then
    ok "$desc: DEPOIS .env DOWNLOAD_DIR=$esperado"
  else
    fail "$desc: DEPOIS .env DOWNLOAD_DIR=${depois:-<ausente>} (esperado $esperado)"
  fi
  rm -rf "$dir"
}

run_case "deriva com barra final" "/media/" UNSET nenhuma "/media/downloads"
run_case "deriva sem barra final" "/media" UNSET nenhuma "/media/downloads"
run_case "explicito preservado" "/media" "/dl" nenhuma "/dl"
run_case "restore de .env preservado" "/media" UNSET "/old/dl" "/old/dl"

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
