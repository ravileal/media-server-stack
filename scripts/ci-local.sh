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
  # As imagens que este repo NAO constroi (api do tracker, hub, player) vem do ambiente, como na
  # lane do CI, que as fixa no `env:` do job. JOURNEY_BROWSER vazio deixa o driver medir (`auto`).
  #
  # Sem JOURNEY_API_IMAGE o default do driver e' uma tag LOCAL, que builda `../anime-tracker` — num
  # clone sem o repo vizinho isso falha antes de subir nada. Nesse caso a lane usa a imagem publicada,
  # a MESMA que o CI fixa, e o comando funciona sem env nenhum.
  local journey_image="${JOURNEY_API_IMAGE:-}"
  if [ -z "$journey_image" ] && [ ! -d "$REPO/../anime-tracker" ]; then
    journey_image="ghcr.io/ravileal/anime-tracker-api:latest"
  fi
  echo "== journey (uid $CI_UID) =="
  as_ci "JOURNEY_API_IMAGE='$journey_image' HUB_IMAGE='${HUB_IMAGE:-}' JOURNEY_PLAYER_IMAGE='${JOURNEY_PLAYER_IMAGE:-}' JOURNEY_BROWSER='${JOURNEY_BROWSER:-}' node scripts/journey-run.mjs --fresh"
}

run_anime() {
  # O E2E do flavor ANIME=1 agora e' o driver de Testcontainers (scripts/e2e-tc.mjs): ele copia o
  # HEAD, roda o setup e sobe/derruba o stack. `ANIME_DIR` sai do HOME do usuario (o as_ci roda com
  # HOME=/tmp e, com tag local, a imagem e' buildada desse checkout); com ANIME_IMAGE de registro
  # ele nem e' tocado.
  #
  # E2E_NO_VPN/E2E_KEEP tambem passam: o primeiro tira a dependencia de um gluetun com wireguard no
  # runner, o segundo deixa o stack de pe' (inspecao e a prova de que o assert de ingress denuncia
  # vhost quebrado).
  local anime_dir="${ANIME_DIR:-$HOME/projects/anime-tracker}"
  echo "== e2e-tc (uid $CI_UID) =="
  as_ci "ANIME_IMAGE='${ANIME_IMAGE:-}' ANIME_DIR='$anime_dir' E2E_NO_VPN='${E2E_NO_VPN:-}' E2E_KEEP='${E2E_KEEP:-}' node scripts/e2e-tc.mjs"
}

case "$WHAT" in
  journey) run_journey ;;
  anime) run_anime ;;
  all) run_journey; run_anime ;;
  *) echo "uso: $0 [journey|anime|all]" >&2; exit 2 ;;
esac

echo "== ok: passou com o uid do runner =="
