#!/usr/bin/env bash
# Roda aqui a MESMA coisa que o CI roda, com o uid do runner (1001) e o grupo do docker.
#
# Por que o uid importa: os dois defeitos que mais custaram rodada eram diferença de dono entre o
# checkout (1000) e o runner (1001) — bind do SQLite sem permissão e cache ilegível na cópia do
# stack. Rodando como 1000 o teste passa e mente; como 1001 ele reproduz o runner.
#
# Uso: scripts/ci-local.sh [journey|anime|all]
set -euo pipefail

CI_UID="${CI_UID:-1001}"
CI_GID="${CI_GID:-$(getent passwd "$CI_UID" | cut -d: -f4)}"
WHAT="${1:-journey}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE_BIN="$(dirname "$(command -v node)")"
DOCKER_GID="$(getent group docker | cut -d: -f3)"

if ! getent passwd "$CI_UID" >/dev/null; then
  echo "uid $CI_UID nao existe aqui; o runner tem ('runner'). Crie um equivalente sem home:" >&2
  echo "  sudo useradd -u $CI_UID -M -s /bin/bash ci" >&2
  exit 2
fi

as_ci() {
  sudo setpriv --reuid="$CI_UID" --regid="$CI_GID" --groups "$CI_UID,$DOCKER_GID" \
    env HOME=/tmp USER="$(getent passwd "$CI_UID" | cut -d: -f1)" PATH="$NODE_BIN:/usr/bin:/bin" \
    bash -c "cd $(printf '%q' "$REPO") && $*"
}

run_journey() {
  echo "== journey (uid $CI_UID) =="
  as_ci "node scripts/journey-run.mjs --fresh"
}

run_anime() {
  echo "== e2e-anime (uid $CI_UID, imagem publicada) =="
  as_ci "./scripts/e2e-anime.sh"
}

case "$WHAT" in
  journey) run_journey ;;
  anime) run_anime ;;
  all) run_journey; run_anime ;;
  *) echo "uso: $0 [journey|anime|all]" >&2; exit 2 ;;
esac

echo "== ok: passou com o uid do runner =="
