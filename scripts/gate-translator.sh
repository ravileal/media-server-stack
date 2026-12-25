#!/usr/bin/env bash
# Gate do translator (repos sem scripts/gate.sh): roda os testes de unidade,
# de contrato e de compose do tradutor e falha no primeiro erro.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 translator/test-subtitle-source.py
python3 translator/test-qa-fallback.py
python3 translator/test-executor.py
python3 translator/test-cues.py
python3 translator/test-cue-gate.py
python3 translator/test-priority.py
python3 translator/test-ffprobe-env.py
bash translator/test-translate-script.sh
python3 -m unittest scripts/tests/test_events_render.py
bash scripts/tests/setup-translator-wiring.test.sh
bash translator/test-compose-config.sh
bash executor/tests/translator-contract.test.sh

printf 'GATE: PASS\n'
