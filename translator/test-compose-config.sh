#!/bin/bash
# test-compose-config.sh — contrato de imagem/compose do translator (estado + rascunho).
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/translator-compose-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# ---------- compose: render real (base + overlay do translator) ----------
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  if MEDIA_DIR=/tmp/animes DOWNLOAD_DIR=/tmp/downloads TRANSLATOR_IMAGE=translator:trace-test \
    docker compose -f "$ROOT/docker-compose.yml" -f "$ROOT/docker-compose.translator.yml" \
      config >"$TMP/config.yml" 2>"$TMP/config.err"; then
    ok "compose config sai 0"
    CFG=$(cat "$TMP/config.yml")
    printf '%s\n' "$CFG" | grep -q "image: translator:trace-test" \
      && ok "imagem TRANSLATOR_IMAGE respeitada" || fail "imagem TRANSLATOR_IMAGE ausente"
    printf '%s\n' "$CFG" | grep -q "pull_policy: missing" \
      && ok "pull_policy missing" || fail "pull_policy missing ausente"
    printf '%s\n' "$CFG" | grep -q "target: /state" \
      && ok "volume /state" || fail "volume /state ausente"
    printf '%s\n' "$CFG" | grep -q "target: /work" \
      && ok "volume /work" || fail "volume /work ausente"
    printf '%s\n' "$CFG" | grep -q "TRANSLATOR_STATE_DB: /state/translator.db" \
      && ok "env TRANSLATOR_STATE_DB" || fail "env TRANSLATOR_STATE_DB ausente"
    printf '%s\n' "$CFG" | grep -q "TRANSLATOR_SCRATCH_DIR: /work" \
      && ok "env TRANSLATOR_SCRATCH_DIR" || fail "env TRANSLATOR_SCRATCH_DIR ausente"
    printf '%s\n' "$CFG" | grep -q -- "- translator" \
      && ok "alias translator na rede" || fail "alias translator ausente"
  else
    fail "compose config falhou: $(head -3 "$TMP/config.err" | tr '\n' ' ')"
  fi
else
  # CI gates container has no docker daemon/binary: validate the compose contract
  # structurally instead of skipping the checks.
  CFG=$(cat "$ROOT/docker-compose.translator.yml")
  printf '%s\n' "$CFG" | grep -q 'image: ${TRANSLATOR_IMAGE:-translator:local}' \
    && ok "imagem TRANSLATOR_IMAGE respeitada" || fail "imagem TRANSLATOR_IMAGE ausente"
  printf '%s\n' "$CFG" | grep -q 'pull_policy: missing' \
    && ok "pull_policy missing" || fail "pull_policy missing ausente"
  printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]*-[[:space:]]+translator_state:/state' \
    && ok "volume /state" || fail "volume /state ausente"
  printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]*-[[:space:]]+translator_work:/work' \
    && ok "volume /work" || fail "volume /work ausente"
  printf '%s\n' "$CFG" | grep -q 'TRANSLATOR_STATE_DB=/state/translator.db' \
    && ok "env TRANSLATOR_STATE_DB" || fail "env TRANSLATOR_STATE_DB ausente"
  printf '%s\n' "$CFG" | grep -q 'TRANSLATOR_SCRATCH_DIR=/work' \
    && ok "env TRANSLATOR_SCRATCH_DIR" || fail "env TRANSLATOR_SCRATCH_DIR ausente"
  printf '%s\n' "$CFG" | grep -q -- '- translator' \
    && ok "alias translator na rede" || fail "alias translator ausente"
  if printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]+translator_state:' && \
     printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]+translator_work:'; then
    ok "volumes nomeados declarados"
  else
    fail "volumes nomeados ausentes"
  fi
fi

# ---------- compose: sem IP fixo ----------
if grep -v '^[[:space:]]*#' "$ROOT/docker-compose.translator.yml" | grep -q "ipv4_address"; then
  fail "compose contem ipv4_address"
else
  ok "compose sem ipv4_address"
fi

# ---------- Dockerfile ----------
DF="$ROOT/translator/Dockerfile"
grep -Eq '^COPY[[:space:]]+translator/subtitle_source\.py[[:space:]]+/app/subtitle_source\.py' "$DF" \
  && ok "Dockerfile copia subtitle_source.py" || fail "Dockerfile nao copia subtitle_source.py"
grep -Eq '^COPY[[:space:]]+translator/cue_gate\.py[[:space:]]+/app/cue_gate\.py' "$DF" \
  && ok "Dockerfile copia cue_gate.py" || fail "Dockerfile nao copia cue_gate.py"
grep -Eq 'mkdir -p /work' "$DF" \
  && ok "Dockerfile cria /work" || fail "Dockerfile nao cria /work"
grep -Eq 'chmod 0755 /app/translate-episode\.sh /app/subtitle_source\.py /app/cue_gate\.py' "$DF" \
  && ok "Dockerfile chmod script+helper" || fail "Dockerfile sem chmod do script+helper"
grep -Eq 'TRANSLATE_SCRIPT=/app/translate-episode\.sh' "$DF" \
  && ok "Dockerfile ENV TRANSLATE_SCRIPT" || fail "Dockerfile sem ENV TRANSLATE_SCRIPT"
grep -Eq 'TRANSLATOR_SCRATCH_DIR=/work' "$DF" \
  && ok "Dockerfile ENV TRANSLATOR_SCRATCH_DIR" || fail "Dockerfile sem ENV TRANSLATOR_SCRATCH_DIR"
grep -Eq 'ANIDECK_CALLBACK_URL=' "$DF" \
  && ok "Dockerfile ENV ANIDECK_CALLBACK_URL" || fail "Dockerfile sem ENV ANIDECK_CALLBACK_URL"

echo
if [ "$FAILS" -ne 0 ]; then
  echo "FALHOU: $FAILS/$CHECKS checks falharam"
  exit 1
fi
echo "OK: $CHECKS/$CHECKS checks passaram"
