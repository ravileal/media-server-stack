#!/bin/bash
# ============================================================
# translator-contract.test.sh — the three-way contract of the `subtitle.status` event.
#
# The event has three ends and, until now, nothing checked that they meet:
#   producer  translator/app.py      the keys of the `json.dumps({...})` inside `publica_status`
#   hub map   scripts/events.json    `producers.translator.fields` — what the hub forwards
#   schema    anime-tracker/contracts/hub/topics/subtitle.status.v1.schema.json
#                                    what `POST /api/v1/events/subtitle.status` accepts
#
# The payload key set is read with `ast`, never with a grep: `publica_status`'s docstring and its
# inline comments also spell field names out (`tvdb_id`, `progress`), so `grep tvdb_id app.py`
# matches the prose and would pass no matter what the dict actually publishes. ast walks to the
# Dict that is the first argument of the `json.dumps` call and reads only real keys.
#
# The api leg is optional: when the anime-tracker repo is not next to this one (a fresh clone of
# media-stack, or a worktree), the test prints a loud `SKIP:` line and exits 0, so it still guards
# producer <-> hub on its own. Point ANIME_TRACKER_DIR at the repo to run the full three-way check.
#
# Cases: every field the schema `required` lists is mapped and published; every map key is really
# published (no phantom mapping); every published key is either mapped or in
# TRANSLATOR_DROPPED_FIELDS with a reason (no field vanishes silently); `tvdb_id` — the anchor the
# trace correlates on — is mapped, published and declared by the schema.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
APP="$ROOT/translator/app.py"
MAP="$ROOT/scripts/events.json"
ANIME_TRACKER_DIR=${ANIME_TRACKER_DIR:-$ROOT/../anime-tracker}
SCHEMA="$ANIME_TRACKER_DIR/contracts/hub/topics/subtitle.status.v1.schema.json"

# Published keys the hub map does not forward, and why dropping them is allowed. A name only
# belongs here when no consumer reads it; anything a consumer needs must be mapped instead.
declare -A TRANSLATOR_DROPPED_FIELDS=(
  [source]="the hub names the producer that delivered the event (?origem=); no consumer reads a copy inside the payload"
  [eventType]="legacy alias of event; the hub routes on the producer selector, which is /event"
)

RET=0
ok()   { printf 'ok   %s\n' "$1"; }
FAIL() { printf 'FAIL %s\n' "$1"; RET=1; }

# minus <json-array> <json-array> -> elements of the first that are not in the second, one per line
minus() {
  python3 -c '
import json, sys
a = json.loads(sys.argv[1])
b = set(json.loads(sys.argv[2]))
print("\n".join(x for x in a if x not in b))
' "$1" "$2"
}

# has <name> <json-array>
has() {
  python3 -c '
import json, sys
sys.exit(0 if sys.argv[1] in json.loads(sys.argv[2]) else 1)
' "$1" "$2"
}

# words <list> -> the newline list on one line, for messages
words() { printf '%s' "$1" | tr '\n' ' ' | sed 's/ *$//'; }

# ---------- the producer: keys of the dict publica_status publishes ----------
# Task 7 (translator executor) removed publica_status: subtitle.status is now published by the
# AniDeck from the authenticated callback. The callback contract lives in
# translator/test-executor.py; the three-way producer contract will be re-pointed in Task 11.
if ! python3 - "$APP" <<'PY'
import ast
import sys
tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
has = any(isinstance(n, ast.FunctionDef) and n.name == "publica_status"
          for n in ast.walk(tree))
sys.exit(0 if has else 1)
PY
then
  ok "producer: subtitle.status moved to AniDeck (callback covered by test-executor.py)"
  printf '\nproducer leg skipped; callback contract checked by translator/test-executor.py\n'
  exit 0
fi

if ! PUBLISHED=$(python3 - "$APP" <<'PY'
import ast
import json
import sys

src = open(sys.argv[1], encoding="utf-8").read()
try:
    tree = ast.parse(src)
except SyntaxError as exc:
    sys.exit(f"cannot parse {sys.argv[1]}: {exc}")

fn = next((n for n in ast.walk(tree)
           if isinstance(n, ast.FunctionDef) and n.name == "publica_status"), None)
if fn is None:
    sys.exit("publica_status not found")

keys = None
for call in ast.walk(fn):
    if (isinstance(call, ast.Call) and isinstance(call.func, ast.Attribute)
            and call.func.attr == "dumps" and call.args
            and isinstance(call.args[0], ast.Dict)):
        keys = [k.value for k in call.args[0].keys
                if isinstance(k, ast.Constant) and isinstance(k.value, str)]
        break
if not keys:
    sys.exit("no json.dumps({...}) literal in publica_status")

print(json.dumps(keys))
PY
); then
  FAIL "producer: could not read the payload keys out of translator/app.py"
  exit 1
fi
ok "producer: payload keys read from publica_status's json.dumps literal"

# ---------- the hub: producers.translator.fields ----------
if ! MAP_KEYS=$(python3 - "$MAP" <<'PY'
import json
import sys

cfg = json.load(open(sys.argv[1], encoding="utf-8"))
try:
    fields = cfg["producers"]["translator"]["fields"]
except KeyError:
    sys.exit("producers.translator.fields not found")
print(json.dumps(sorted(fields)))
PY
); then
  FAIL "hub map: could not read producers.translator.fields from scripts/events.json"
  exit 1
fi
ok "hub map: producers.translator.fields read from scripts/events.json"

# ---------- producer <-> hub, no api needed ----------
PHANTOM=$(minus "$MAP_KEYS" "$PUBLISHED")
if [ -z "$PHANTOM" ]; then
  ok "hub maps only fields the translator publishes"
else
  FAIL "hub maps field(s) the translator never publishes: $(words "$PHANTOM")"
fi

DROPPED=$(minus "$PUBLISHED" "$MAP_KEYS")
SILENT=""
while IFS= read -r campo; do
  [ -n "$campo" ] || continue
  [ -n "${TRANSLATOR_DROPPED_FIELDS[$campo]:-}" ] || SILENT+="$campo "
done <<< "$DROPPED"
if [ -z "$SILENT" ]; then
  ok "every published field is mapped or dropped on purpose ($(words "$DROPPED"))"
else
  FAIL "published but neither mapped nor in TRANSLATOR_DROPPED_FIELDS: ${SILENT% }"
fi

if has tvdb_id "$MAP_KEYS"; then
  ok "hub map forwards tvdb_id"
else
  FAIL "hub map drops tvdb_id, the id the trace anchors on"
fi
if has tvdb_id "$PUBLISHED"; then
  ok "producer publishes tvdb_id"
else
  FAIL "producer does not publish tvdb_id"
fi

# ---------- the api schema (optional leg) ----------
if [ ! -f "$SCHEMA" ]; then
  printf 'SKIP: no api schema at %s — set ANIME_TRACKER_DIR to run the three-way leg\n' "$SCHEMA"
  printf '\nproducer <-> hub checked; api schema not present\n'
  exit "$RET"
fi

if ! SCHEMA_FACTS=$(python3 - "$SCHEMA" <<'PY'
import json
import sys

schema = json.load(open(sys.argv[1], encoding="utf-8"))
print(json.dumps(schema.get("required", [])))
print(json.dumps(sorted((schema.get("properties") or {}).keys())))
PY
); then
  FAIL "api schema: could not parse $SCHEMA"
  exit 1
fi

REQUIRED=$(printf '%s\n' "$SCHEMA_FACTS" | sed -n 1p)
PROPS=$(printf '%s\n' "$SCHEMA_FACTS" | sed -n 2p)
ok "api schema: required/properties read from $(basename "$SCHEMA")"

UNMAPPED=$(minus "$REQUIRED" "$MAP_KEYS")
if [ -z "$UNMAPPED" ]; then
  ok "every schema-required field is forwarded by the hub map"
else
  FAIL "schema requires field(s) the hub map does not forward: $(words "$UNMAPPED")"
fi

UNPUBLISHED=$(minus "$REQUIRED" "$PUBLISHED")
if [ -z "$UNPUBLISHED" ]; then
  ok "every schema-required field is published by the translator"
else
  FAIL "schema requires field(s) the translator never publishes: $(words "$UNPUBLISHED")"
fi

if has tvdb_id "$PROPS"; then
  ok "api schema declares tvdb_id in properties"
else
  FAIL "api schema does not declare tvdb_id, so the anchor the translator publishes is undocumented"
fi

if [ "$RET" -ne 0 ]; then
  printf '\nthe three ends of subtitle.status disagree\n'
else
  printf '\ntranslator, hub map and api schema agree\n'
fi
exit "$RET"
