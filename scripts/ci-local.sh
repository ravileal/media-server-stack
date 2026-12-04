#!/usr/bin/env bash
# Roda aqui a MESMA coisa que o CI roda, com o uid do runner (1001) e o grupo do docker.
#
# Por que o uid importa: os dois defeitos que mais custaram rodada eram diferença de dono entre o
# checkout (1000) e o runner (1001) — bind do SQLite sem permissão e cache ilegível na cópia do
# stack. Rodando como 1000 o teste passa e mente; como 1001 ele reproduz o runner.
#
# Uso: scripts/ci-local.sh [journey|cases|anime|all]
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

# O sudo zera o ambiente: as imagens que o job do CI nomeia no `env:` (as duas privadas do GHCR e o
# que mais for sobrescrito) vao explicitas para o uid do runner. Sem isso o compose tentaria buildar
# IMAGE=/checkout que o runner nao tem, e a jornada morreria antes do primeiro hop.
IMAGE_ENV="JOURNEY_API_IMAGE='${JOURNEY_API_IMAGE:-}' ANIME_IMAGE='${ANIME_IMAGE:-}' JOURNEY_PLAYER_IMAGE='${JOURNEY_PLAYER_IMAGE:-}' JOURNEY_PLAYER_VERSION='${JOURNEY_PLAYER_VERSION:-}' HUB_IMAGE='${HUB_IMAGE:-}' HUB_EXECUTOR_IMAGE='${HUB_EXECUTOR_IMAGE:-}'"

run_journey() {
  echo "== journey (uid $CI_UID) =="
  as_ci "$IMAGE_ENV node scripts/journey-run.mjs --fresh"
}

# Os casos negativos: cada falha injetada tem de derrubar o hop certo. Mesmo uid e mesmas imagens,
# uma stack isolada por caso (o driver derruba cada uma no finally).
run_cases() {
  echo "== journey-cases (uid $CI_UID) =="
  as_ci "$IMAGE_ENV node scripts/journey-cases.mjs"
}

run_anime() {
  # O E2E do flavor ANIME=1 agora e' o driver de Testcontainers (scripts/e2e-tc.mjs): ele copia o
  # HEAD, roda o setup e sobe/derruba o stack. `ANIME_DIR` sai do HOME do usuario (o as_ci roda com
  # HOME=/tmp e, com tag local, a imagem e' buildada desse checkout); com ANIME_IMAGE de registro
  # ele nem e' tocado.
  local anime_dir="${ANIME_DIR:-$HOME/projects/anime-tracker}"
  echo "== e2e-tc (uid $CI_UID) =="
  as_ci "ANIME_IMAGE='${ANIME_IMAGE:-}' ANIME_DIR='$anime_dir' node scripts/e2e-tc.mjs"
}

case "$WHAT" in
  journey) run_journey ;;
  cases) run_cases ;;
  anime) run_anime ;;
  all) run_journey; run_cases; run_anime ;;
  *) echo "uso: $0 [journey|cases|anime|all]" >&2; exit 2 ;;
esac

echo "== ok: passou com o uid do runner =="
