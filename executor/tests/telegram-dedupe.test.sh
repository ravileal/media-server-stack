#!/bin/bash
# ============================================================
# telegram-dedupe.test.sh — dedupe persistence is deferred (no framework).
#
# classificar() must NOT write keys.json during the run: salvar() at the
# end of the rodada is the only writer. A timeout mid-loop then leaves
# the disk state untouched (next run reprocesses), instead of advancing
# keys/links and silently suppressing the offer as "repetido".
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS="$HERE/../scripts"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAILS=0
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then
    printf 'ok - %s\n' "$1"
  else
    printf 'FAIL - %s: expected %s, got %s\n' "$1" "$2" "$3"
    FAILS=$((FAILS + 1))
  fi
}

OUT=$(EVENT_HUB_DATA_DIR="$TMP" python3 - "$SCRIPTS" "$TMP" <<'PY'
import json
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
tmp = Path(sys.argv[2])
import dedupe

results = []
results.append(dedupe.classificar("k1", 100.0))          # novo, so em memoria
results.append("exists" if (tmp / "keys.json").exists() else "absent")
dedupe.salvar()
saved = json.loads((tmp / "keys.json").read_text())
results.append(str(saved["k1"]["preco_min"]))
results.append(dedupe.classificar("k1", 50.0))           # queda, so em memoria
saved = json.loads((tmp / "keys.json").read_text())
results.append(str(saved["k1"]["preco_min"]))            # disco ainda com 100
dedupe.salvar()
saved = json.loads((tmp / "keys.json").read_text())
results.append(str(saved["k1"]["preco_min"]))            # agora 50
print("|".join(results))
PY
)

check "primeiro classificar e novo" "novo" "$(echo "$OUT" | cut -d'|' -f1)"
check "nada gravado antes do salvar" "absent" "$(echo "$OUT" | cut -d'|' -f2)"
check "salvar grava preco_min 100" "100.0" "$(echo "$OUT" | cut -d'|' -f3)"
check "preco menor e queda" "queda" "$(echo "$OUT" | cut -d'|' -f4)"
check "queda nao vaza pro disco antes do salvar" "100.0" "$(echo "$OUT" | cut -d'|' -f5)"
check "segundo salvar grava 50" "50.0" "$(echo "$OUT" | cut -d'|' -f6)"

if [ "$FAILS" -ne 0 ]; then
  echo "$FAILS case(s) failed"
  exit 1
fi
echo "all ok"
