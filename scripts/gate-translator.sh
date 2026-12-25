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
bash translator/test-compose-config.sh
bash executor/tests/translator-contract.test.sh

printf 'GATE: PASS\n'
