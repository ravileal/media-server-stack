#!/bin/bash
# test-compose-config.sh — contrato de imagem/compose do translator (executor sem estado).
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
    TRANSLATION_JOB_TOKEN=job-token-test \
    docker compose -f "$ROOT/docker-compose.yml" -f "$ROOT/docker-compose.translator.yml" \
      config >"$TMP/config.yml" 2>"$TMP/config.err"; then
    ok "compose config sai 0"
    if python3 - "$TMP/config.yml" >"$TMP/summary" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
svc = (cfg.get("services") or {}).get("translator") or {}
env = svc.get("environment") or {}
if isinstance(env, list):
    parsed = {}
    for item in env:
        if "=" in str(item):
            k, v = str(item).split("=", 1)
            parsed[k] = v
        else:
            parsed[str(item)] = ""
    env = parsed
vols = svc.get("volumes") or []
targets = sorted(v.get("target", "") for v in vols if isinstance(v, dict))
aliases = []
for net in (svc.get("networks") or {}).values():
    if isinstance(net, dict):
        aliases.extend(net.get("aliases") or [])
named_vols = sorted((cfg.get("volumes") or {}).keys())
print("image=" + str(svc.get("image")))
print("pull_policy=" + str(svc.get("pull_policy")))
print("restart=" + str(svc.get("restart")))
print("volume_targets=" + ",".join(targets))
print("env_ANIDECK_CALLBACK_URL=" + str(env.get("ANIDECK_CALLBACK_URL")))
print("env_TRANSLATION_JOB_TOKEN=" + str(env.get("TRANSLATION_JOB_TOKEN")))
print("env_TRANSLATOR_SCRATCH_DIR=" + str(env.get("TRANSLATOR_SCRATCH_DIR")))
print("has_HUB_URL=" + ("yes" if "HUB_URL" in env else "no"))
print("has_HUB_PRODUCER=" + ("yes" if "HUB_PRODUCER" in env else "no"))
print("has_TRANSLATOR_STATE_DB=" + ("yes" if "TRANSLATOR_STATE_DB" in env else "no"))
print("aliases=" + ",".join(sorted(aliases)))
print("named_volumes=" + ",".join(named_vols))
PY
    then
      ok "compose config parseavel"
      S=$(cat "$TMP/summary")
      printf '%s\n' "$S" | grep -qx "image=translator:trace-test" \
        && ok "imagem TRANSLATOR_IMAGE respeitada" || fail "imagem TRANSLATOR_IMAGE ausente"
      printf '%s\n' "$S" | grep -qx "pull_policy=missing" \
        && ok "pull_policy missing" || fail "pull_policy missing ausente"
      printf '%s\n' "$S" | grep -qx "restart=no" \
        && ok "restart no" || fail "restart no ausente"
      printf '%s\n' "$S" | grep -qx "volume_targets=/animes,/work" \
        && ok "volumes /animes e /work (sem /state)" || fail "volumes esperados /animes,/work"
      printf '%s\n' "$S" | grep -qx "env_ANIDECK_CALLBACK_URL=http://anideck:8481/api/v1/events/translation-job" \
        && ok "env ANIDECK_CALLBACK_URL default" || fail "env ANIDECK_CALLBACK_URL default ausente"
      printf '%s\n' "$S" | grep -qx "env_TRANSLATION_JOB_TOKEN=job-token-test" \
        && ok "env TRANSLATION_JOB_TOKEN interpolado" || fail "env TRANSLATION_JOB_TOKEN ausente"
      printf '%s\n' "$S" | grep -qx "env_TRANSLATOR_SCRATCH_DIR=/work" \
        && ok "env TRANSLATOR_SCRATCH_DIR" || fail "env TRANSLATOR_SCRATCH_DIR ausente"
      printf '%s\n' "$S" | grep -qx "has_HUB_URL=no" \
        && ok "env HUB_URL removido" || fail "env HUB_URL ainda presente"
      printf '%s\n' "$S" | grep -qx "has_HUB_PRODUCER=no" \
        && ok "env HUB_PRODUCER removido" || fail "env HUB_PRODUCER ainda presente"
      printf '%s\n' "$S" | grep -qx "has_TRANSLATOR_STATE_DB=no" \
        && ok "env TRANSLATOR_STATE_DB removido" || fail "env TRANSLATOR_STATE_DB ainda presente"
      printf '%s\n' "$S" | grep -q "aliases=.*translator" \
        && ok "alias translator na rede" || fail "alias translator ausente"
      printf '%s\n' "$S" | grep -q "named_volumes=.*translator_work" \
        && ok "volume nomeado translator_work declarado" || fail "volume nomeado translator_work ausente"
      if printf '%s\n' "$S" | grep -q "named_volumes=.*translator_state"; then
        fail "volume nomeado translator_state ainda declarado"
      else
        ok "volume nomeado translator_state removido"
      fi
    else
      fail "nao foi possivel ler o config renderizado"
    fi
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
  printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]*restart:[[:space:]]*"?no"?' \
    && ok "restart no" || fail "restart no ausente"
  printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]*-[[:space:]]+translator_work:/work' \
    && ok "volume /work" || fail "volume /work ausente"
  if printf '%s\n' "$CFG" | grep -q 'translator_state\|/state'; then
    fail "volume /state ou translator_state ainda presente"
  else
    ok "sem volume /state ou translator_state"
  fi
  printf '%s\n' "$CFG" | grep -q 'TRANSLATOR_STATE_DB' \
    && fail "env TRANSLATOR_STATE_DB ainda presente" || ok "env TRANSLATOR_STATE_DB removido"
  printf '%s\n' "$CFG" | grep -q 'HUB_URL' \
    && fail "env HUB_URL ainda presente" || ok "env HUB_URL removido"
  printf '%s\n' "$CFG" | grep -q 'HUB_PRODUCER' \
    && fail "env HUB_PRODUCER ainda presente" || ok "env HUB_PRODUCER removido"
  printf '%s\n' "$CFG" | grep -q 'ANIDECK_CALLBACK_URL=${ANIDECK_CALLBACK_URL:-http://anideck:8481/api/v1/events/translation-job}' \
    && ok "env ANIDECK_CALLBACK_URL default" || fail "env ANIDECK_CALLBACK_URL default ausente"
  printf '%s\n' "$CFG" | grep -q 'TRANSLATION_JOB_TOKEN=${TRANSLATION_JOB_TOKEN:-}' \
    && ok "env TRANSLATION_JOB_TOKEN" || fail "env TRANSLATION_JOB_TOKEN ausente"
  printf '%s\n' "$CFG" | grep -q 'TRANSLATOR_SCRATCH_DIR=/work' \
    && ok "env TRANSLATOR_SCRATCH_DIR" || fail "env TRANSLATOR_SCRATCH_DIR ausente"
  printf '%s\n' "$CFG" | grep -q -- '- translator' \
    && ok "alias translator na rede" || fail "alias translator ausente"
  if printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]+translator_work:' && \
     ! printf '%s\n' "$CFG" | grep -Eq '^[[:space:]]+translator_state:'; then
    ok "volumes nomeados declarados (so translator_work)"
  else
    fail "volumes nomeados ausentes ou translator_state ainda declarado"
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
