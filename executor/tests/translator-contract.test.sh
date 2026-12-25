#!/bin/bash
# ============================================================
# translator-contract.test.sh — executor contract of the translator service.
#
# The translator is no longer a hub event producer: AniDeck owns the queue/state
# and the authenticated callback (`POST /api/v1/events/translation-job` with
# `X-Translation-Token`). This test pins the new contract at the three points
# that can drift apart:
#   app     translator/app.py            POST /jobs, callback header/env, /health busy,
#                                        no legacy /events or /translate routes
#   hub map scripts/events.json          no translator producer/subscriber, subtitle.status
#                                        kept only for observability, ephemeral service declared
#   smoke   executor/scripts/pipeline-smoke-image.sh
#                                        fake AniDeck sidecar on 8481, POST /jobs 202,
#                                        callback wait, /health busy=false, PT-BR track,
#                                        legacy routes 404
#
# The hub-map checks always run; only the old `publica_status` producer leg was
# removed with the move to the AniDeck control plane.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
APP="$ROOT/translator/app.py"
MAP="$ROOT/scripts/events.json"
SMOKE="$ROOT/executor/scripts/pipeline-smoke-image.sh"
GATE="$ROOT/scripts/gate-translator.sh"

RET=0
ok()   { printf 'ok   %s\n' "$1"; }
FAIL() { printf 'FAIL %s\n' "$1"; RET=1; }

# ---------- app: executor endpoints, callback auth and /health busy ----------
if python3 - "$APP" <<'PY'
import ast
import sys

src = open(sys.argv[1], encoding="utf-8").read()
try:
    tree = ast.parse(src)
except SyntaxError as exc:
    sys.exit(f"cannot parse {sys.argv[1]}: {exc}")

strings = {n.value for n in ast.walk(tree)
           if isinstance(n, ast.Constant) and isinstance(n.value, str)}
funcs = {n.name for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)}

missing = []
for needle in ("/jobs", "/cues", "/health", "X-Translation-Token",
               "ANIDECK_CALLBACK_URL", "TRANSLATION_JOB_TOKEN", "busy"):
    if needle not in strings:
        missing.append(needle)
if not any("api/v1/events/translation-job" in s for s in strings):
    missing.append("api/v1/events/translation-job")
if missing:
    sys.exit("app contract missing: " + ", ".join(missing))

obsolete = [s for s in ("/events", "/translate") if s in strings]
if obsolete:
    sys.exit("obsolete route string(s) still in app: " + ", ".join(obsolete))
if "publica_status" in funcs:
    sys.exit("legacy publica_status producer still defined")

fn = next((n for n in ast.walk(tree)
           if isinstance(n, ast.FunctionDef) and n.name == "callback_payload"), None)
if fn is None:
    sys.exit("callback_payload not found")
keys = None
for node in ast.walk(fn):
    if isinstance(node, ast.Return) and isinstance(node.value, ast.Dict):
        keys = [k.value for k in node.value.keys
                if isinstance(k, ast.Constant) and isinstance(k.value, str)]
        break
if not keys or not {"job_id", "lease_token", "status"} <= set(keys):
    sys.exit("callback_payload does not return job_id/lease_token/status")
PY
then
  ok "app: POST /jobs, authenticated callback and /health busy contract present"
else
  FAIL "app: executor contract missing or obsolete routes still present"
fi

# ---------- hub map: translator removed from producers/subscribers ----------
if python3 - "$MAP" <<'PY'
import json
import sys

cfg = json.load(open(sys.argv[1], encoding="utf-8"))
errors = []

producers = cfg.get("producers") or {}
if "translator" in producers:
    errors.append("producers.translator still present (callback moved to AniDeck)")

media = (cfg.get("topics") or {}).get("media.imported") or {}
for sub in media.get("subscribers") or []:
    url = str(sub.get("url") or "")
    if sub.get("name") == "translator" or "translator" in url or url.rstrip("/").endswith("/events"):
        errors.append("media.imported still routes to translator: " + url)

subtitle = (cfg.get("topics") or {}).get("subtitle.status")
if subtitle is None:
    errors.append("topics.subtitle.status missing")
else:
    if subtitle.get("subscribers"):
        errors.append("subtitle.status still declares static subscribers")
    if "anideck" not in str(subtitle.get("description") or "").lower():
        errors.append("subtitle.status description does not name AniDeck as publisher")

services = (cfg.get("translator") or {}).get("ephemeral_services") or []
if not any(s.get("name") == "translator" and s.get("health_path") == "/health"
           for s in services):
    errors.append("translator ephemeral_services entry missing/health_path != /health")

if errors:
    sys.exit("; ".join(errors))
PY
then
  ok "hub map: translator producer/subscriber removed; subtitle.status owned by AniDeck"
else
  FAIL "hub map: scripts/events.json still carries the old translator topology"
fi

# ---------- pipeline: translator-release gates before build + deploy health ----------
if python3 - "$MAP" <<'PY'
import json
import sys

cfg = json.load(open(sys.argv[1], encoding="utf-8"))
all_pipelines = list(cfg.get("pipelines", []))
for section in cfg.values():
    if isinstance(section, dict):
        all_pipelines.extend(section.get("pipelines", []))
pipe = next((p for p in all_pipelines if p.get("slug") == "translator-release"), None)
if pipe is None:
    sys.exit("translator-release pipeline not found")
rel = (pipe.get("environments") or {}).get("release") or {}
expected = {
    "PIPELINE_SMOKE_PROFILE": "translator",
    "PIPELINE_SMOKE_LOCAL_ARTIFACT": "1",
    "DEPLOY_HEALTH_URL": "http://translator:8080/health",
    "DEPLOY_HEALTH_REQUIRE": "status=ok",
}
errors = [f"{k}={rel.get(k)!r} (want {v!r})"
          for k, v in expected.items() if rel.get(k) != v]
stages = pipe.get("stages") or []
names = [s.get("name") for s in stages]
if names != ["checkout", "gates", "build", "smoke", "deploy", "local-prune"]:
    errors.append(f"stage order {names!r}")
by_name = {s.get("name"): s for s in stages}
if (by_name.get("build") or {}).get("depends_on") != ["gates"]:
    errors.append("build does not depend on gates")
if (by_name.get("smoke") or {}).get("command") != "pipeline-smoke-image":
    errors.append("smoke command is not pipeline-smoke-image")
if (by_name.get("local-prune") or {}).get("depends_on") != ["deploy"]:
    errors.append("local-prune does not depend on deploy")
if errors:
    sys.exit("; ".join(errors))
PY
then
  ok "pipeline: translator-release runs gates before build and keeps deploy health contract"
else
  FAIL "pipeline: translator-release gates/smoke/deploy contract drifted"
fi

# ---------- gate: every translator suite runs ----------
if python3 - "$GATE" <<'PY'
import sys

src = open(sys.argv[1], encoding="utf-8").read()
required = [
    "test-executor.py", "test-priority.py", "test-cue-gate.py", "test-cues.py",
    "test-qa-fallback.py", "test-subtitle-source.py", "test-ffprobe-env.py",
    "test-compose-config.sh", "test-translate-script.sh", "translator-contract.test.sh",
]
missing = [name for name in required if name not in src]
if missing:
    sys.exit("gate missing: " + ", ".join(missing))
PY
then
  ok "gate: scripts/gate-translator.sh runs all translator suites"
else
  FAIL "gate: scripts/gate-translator.sh is missing required translator suites"
fi

# ---------- smoke: fake AniDeck sidecar, POST /jobs, callback, legacy routes 404 ----------
if python3 - "$SMOKE" <<'PY'
import sys

src = open(sys.argv[1], encoding="utf-8").read()
required = [
    "ANIDECK_CALLBACK_URL=http://127.0.0.1:8481/api/v1/events/translation-job",
    "TRANSLATION_JOB_TOKEN=smoke-token",
    "TRANSLATOR_SCRATCH_DIR=/work",
    "127.0.0.1:8481",
    "/tmp/anideck-callbacks.jsonl",
    "X-Translation-Token",
    "/jobs",
    "job_id",
    "lease_token",
    "smoke-lease",
    "fingerprint",
    ".status == \"ok\"",
    ".busy == false",
    "/events",
    "/translate",
    "404",
    "anideck_sidecar",
    "translator_job",
    "translator_callback",
    "translator_events_404",
    "translator_translate_404",
]
missing = [needle for needle in required if needle not in src]
if missing:
    sys.exit("smoke contract missing: " + ", ".join(missing))
for obsolete in ("translate?path", "subtitle.status"):
    if obsolete in src:
        sys.exit(f"smoke still contains obsolete contract: {obsolete}")
PY
then
  ok "smoke: translator profile exercises /jobs, callback and legacy 404 routes"
else
  FAIL "smoke: translator profile still uses the old /translate + hub event contract"
fi

if [ "$RET" -ne 0 ]; then
  printf '\ntranslator executor contract is broken\n'
else
  printf '\ntranslator app, hub map, gate and smoke agree on the executor contract\n'
fi
exit "$RET"
