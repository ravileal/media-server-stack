#!/usr/bin/env bash
# e2e-anime.sh — ponto de entrada (compatibilidade) do E2E do flavor ANIME=1.
#
# A orquestracao saiu deste arquivo. Quem copia o repo (HEAD) para /tmp/e2e-<id>, roda o setup nas
# duas fases, sobe o stack por Testcontainers (DockerComposeEnvironment) e garante o teardown —
# inclusive no caminho de falha — e' `scripts/e2e-tc.mjs`. A bateria de checagens (32 asserts, as
# mesmas mensagens) mora em `scripts/e2e-anime-checks.sh` e recebe o stack por env.
#
# Este script fica so' como atalho de quem ja' chama `scripts/e2e-anime.sh` (README, lanes locais):
# nao sobe nem derruba nada, so' delega.
#
#   scripts/e2e-anime.sh                 # roda o E2E (sobe, mede, derruba)
#   E2E_KEEP=1 scripts/e2e-anime.sh      # deixa o stack de pe' para inspecao
#   scripts/e2e-anime.sh --down          # derruba o que sobrou de um run morto
set -euo pipefail
exec node "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/e2e-tc.mjs" "$@"
