#!/usr/bin/env bash
# Liga os hooks versionados deste repo (`scripts/hooks`) no clone atual.
#
#   scripts/install-hooks.sh
#
# Efeito: todo `git push` roda `scripts/ci-local.sh journey` antes de sair da maquina, com o uid do
# runner. `git config core.hooksPath` e' por clone, por isso este instalador existe em vez de um
# passo magico no setup.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

chmod +x scripts/hooks/* scripts/ci-local.sh
git config core.hooksPath scripts/hooks
echo "hooks instalados: core.hooksPath=$(git config core.hooksPath)"
