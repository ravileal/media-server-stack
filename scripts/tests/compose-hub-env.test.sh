#!/usr/bin/env bash
# ============================================================
# compose-hub-env.test.sh — contract of the hub's --executor-env list.
#
# With DEPLOY_AUTO=1, the global executor env must not forward secrets
# (DEPLOY_REGISTRY_TOKEN) to every command container, while non-secrets such
# as DEPLOY_PROJECT stay global. Credentials reach only the stages that
# declare them in stage.env.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

OUT=$(DEPLOY_AUTO=1 docker compose --env-file "$ROOT/.env.example" \
  -f "$ROOT/docker-compose.yml" -f "$ROOT/docker-compose.hub.yml" config 2>/dev/null)

# DEPLOY_REGISTRY_TOKEN must not appear as an --executor-env entry.
if printf '%s\n' "$OUT" | python3 -c '
import sys
lines=sys.stdin.read().splitlines()
bad=any(l.strip()=="--executor-env" and i+1<len(lines) and lines[i+1].strip()=="DEPLOY_REGISTRY_TOKEN" for i,l in enumerate(lines))
raise SystemExit(0 if bad else 1)
'; then
  fail "DEPLOY_REGISTRY_TOKEN is still in --executor-env"
else
  ok "DEPLOY_REGISTRY_TOKEN absent from --executor-env"
fi

# A non-secret stays global.
if printf '%s\n' "$OUT" | grep -Fxq '      - DEPLOY_PROJECT'; then
  ok "DEPLOY_PROJECT present in --executor-env"
else
  fail "DEPLOY_PROJECT missing from --executor-env"
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
