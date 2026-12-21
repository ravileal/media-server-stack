#!/usr/bin/env bash
# ============================================================
# compose-hub-env.test.sh — contract of the hub's --executor-env list.
#
# With DEPLOY_AUTO=1, the global executor env must not forward secrets
# (DEPLOY_REGISTRY_TOKEN) to every command container, while non-secrets such
# as DEPLOY_PROJECT stay global. Credentials reach only the stages that
# declare them in stage.env.
#
# Executor bootstrap: the hub container must receive
# HUB_EXECUTOR_BOOTSTRAP_DIR and a read-write bind volume whose host source
# and container target are the SAME absolute path (identity), because the
# daemon resolves the /scripts bind source on the host while the hub clones
# inside its own container. A path under /data would break that identity.
# Boot precedence is flag > env > derived from --db (<db parent>/executor-bootstrap):
# --db renders /data/nervature.db here, so the derived path would be
# /data/executor-bootstrap — the explicit env above wins over it in a container.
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

# Bootstrap dir reaches the hub with the absolute default path.
if printf '%s\n' "$OUT" | grep -Fq 'HUB_EXECUTOR_BOOTSTRAP_DIR: /var/lib/nervature/executor-bootstrap'; then
  ok "HUB_EXECUTOR_BOOTSTRAP_DIR present with default path"
else
  fail "HUB_EXECUTOR_BOOTSTRAP_DIR missing or without the default path"
fi

# Identity volume: bind source == bind target == the bootstrap dir path.
if printf '%s\n' "$OUT" | python3 -c '
import sys
lines=sys.stdin.read().splitlines()
pairs=[(lines[i].split(":",1)[1].strip(), lines[i+1].split(":",1)[1].strip())
       for i,l in enumerate(lines[:-1])
       if l.strip().startswith("source:") and lines[i+1].strip().startswith("target:")]
ok=("/var/lib/nervature/executor-bootstrap", "/var/lib/nervature/executor-bootstrap") in pairs
raise SystemExit(0 if ok else 1)
'; then
  ok "bootstrap volume is host==container identity at the bootstrap path"
else
  fail "bootstrap volume is not host==container identity at the bootstrap path"
fi

# The --db the env overrides: boot derivation would yield /data/executor-bootstrap,
# whose host path (<stack>/hub-data/...) breaks the identity pinned above.
if printf '%s\n' "$OUT" | python3 -c '
import sys
lines=sys.stdin.read().splitlines()
ok=any(l.strip() in ("--db", "- --db") and i+1<len(lines) and lines[i+1].strip().lstrip("- ")=="/data/nervature.db" for i,l in enumerate(lines))
raise SystemExit(0 if ok else 1)
'; then
  ok "hub command --db is /data/nervature.db (env wins over the /data derivation)"
else
  fail "hub command --db is not /data/nervature.db"
fi

# Producao usa pin imutavel por default: imagem de versao exata (nunca
# :latest/:local) e pull_policy missing; setup.sh troca para always quando o
# override explicito e' uma tag mutavel.
if printf '%s\n' "$OUT" | python3 -c '
import sys, yaml
d = yaml.safe_load(sys.stdin.read())
hub = d["services"]["hub"]
img = str(hub.get("image") or "")
ok = (img == "ghcr.io/ravileal/nervature@sha256:aea280f9fbf03ca418ba3843266edf6a22db6faf42f4730b2721e6783f8211d7"
      and not img.endswith(":latest") and not img.endswith(":local")
      and hub.get("pull_policy") == "missing")
raise SystemExit(0 if ok else 1)
'; then
  ok "hub default image is exact release pin and pull_policy missing"
else
  fail "hub default image/pull_policy is not the immutable production pin (missing)"
fi
if HUB_PULL_POLICY=always docker compose --env-file "$ROOT/.env.example" \
    -f "$ROOT/docker-compose.yml" -f "$ROOT/docker-compose.hub.yml" config 2>/dev/null \
    | python3 -c '
import sys, yaml
d = yaml.safe_load(sys.stdin.read())
raise SystemExit(0 if d["services"]["hub"].get("pull_policy") == "always" else 1)
'; then
  ok "explicit mutable-tag override renders pull_policy always"
else
  fail "explicit HUB_PULL_POLICY=always not honored"
fi

# Release env pass-through replaces legacy PIPELINE_PUBLISH/PIPELINE_PUBLISH_TAG.
if printf '%s\n' "$OUT" | python3 -c '
import sys, yaml
d = yaml.safe_load(sys.stdin.read())
env = d["services"]["hub"].get("environment") or {}
if isinstance(env, list):
    keys = {str(x).split("=", 1)[0] for x in env}
else:
    keys = set(env)
bad = ({"PIPELINE_PUBLISH", "PIPELINE_PUBLISH_TAG",
        "PIPELINE_RELEASE_CHANNEL", "PIPELINE_RELEASE_VERSION",
        "PIPELINE_RELEASE_COMMIT", "PIPELINE_RELEASE_REF"} & keys)
want = {"PIPELINE_IMAGE_REPO", "HUB_DEPLOY_PHASE", "HUB_DEPLOY_INSTANCE"}
inst = str((env.get("HUB_DEPLOY_INSTANCE") if isinstance(env, dict)
            else next((str(x).split("=",1)[1] for x in env
                       if str(x).startswith("HUB_DEPLOY_INSTANCE=")), "")))
raise SystemExit(0 if not bad and want <= keys and inst == "anime2" else 1)
'; then
  ok "legacy PIPELINE_PUBLISH absent; release/self-deploy env passed to hub"
else
  fail "legacy publish env present or release/self-deploy env missing in hub"
fi

# Package signing secrets: pass-through to the hub process environment only,
# never to --executor-env (global for every command container).
OUT_PKG=$(DEPLOY_AUTO=1 \
  PIPELINE_PACKAGE_GPG_KEY_B64=test-gpg-b64 \
  PIPELINE_PACKAGE_GPG_PASSPHRASE=test-gpg-pass \
  PIPELINE_PACKAGE_APK_KEY_B64=test-apk-b64 \
  PIPELINE_PACKAGE_APK_PASSPHRASE=test-apk-pass \
  docker compose --env-file "$ROOT/.env.example" \
  -f "$ROOT/docker-compose.yml" -f "$ROOT/docker-compose.hub.yml" config 2>/dev/null)
if printf '%s\n' "$OUT_PKG" | python3 -c '
import sys, yaml
text = sys.stdin.read()
d = yaml.safe_load(text)
env = d["services"]["hub"].get("environment") or {}
if isinstance(env, list):
    env = dict(str(x).split("=", 1) for x in env if "=" in str(x))
want = {
    "PIPELINE_PACKAGE_GPG_KEY_B64": "test-gpg-b64",
    "PIPELINE_PACKAGE_GPG_PASSPHRASE": "test-gpg-pass",
    "PIPELINE_PACKAGE_APK_KEY_B64": "test-apk-b64",
    "PIPELINE_PACKAGE_APK_PASSPHRASE": "test-apk-pass",
}
ok = all(str(env.get(k)) == v for k, v in want.items())
lines = text.splitlines()
bad = any(l.strip() == "--executor-env" and i + 1 < len(lines)
          and lines[i + 1].strip() in want
          for i, l in enumerate(lines))
raise SystemExit(0 if ok and not bad else 1)
'; then
  ok "package signing secrets reach hub environment only (absent from --executor-env)"
else
  fail "package signing secrets missing from hub environment or leaked into --executor-env"
fi

# OTel opt-in do hub: flags presentes no command renderizado, com sampler default 0.01.
if printf '%s\n' "$OUT" | grep -Fq -- '--otel-enabled'; then
  ok "--otel-enabled present in hub command"
else
  fail "--otel-enabled missing from hub command"
fi
if printf '%s\n' "$OUT" | grep -Fq -- '--otel-sample'; then
  ok "--otel-sample present in hub command"
else
  fail "--otel-sample missing from hub command"
fi
if printf '%s\n' "$OUT" | grep -Fxq '      - "0.01"'; then
  ok "--otel-sample default is 0.01"
else
  fail "--otel-sample default is not 0.01"
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
