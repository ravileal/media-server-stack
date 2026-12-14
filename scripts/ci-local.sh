#!/usr/bin/env bash
# Roda aqui a MESMA coisa que o CI roda, com o uid do runner (1001) e o grupo do docker.
#
# Por que o uid importa: os dois defeitos que mais custaram rodada eram diferença de dono entre o
# checkout (1000) e o runner (1001) — bind do SQLite sem permissão e cache ilegível na cópia do
# stack. Rodando como 1000 o teste passa e mente; como 1001 ele reproduz o runner.
#
# Uso: scripts/ci-local.sh [journey|cases|anime|provision|all]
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
# `JOURNEY_API_IMAGE` fica fora daqui: a lane do journey resolve o fallback e sempre a passa.
IMAGE_ENV="ANIME_IMAGE='${ANIME_IMAGE:-}' JOURNEY_PLAYER_IMAGE='${JOURNEY_PLAYER_IMAGE:-}' JOURNEY_PLAYER_VERSION='${JOURNEY_PLAYER_VERSION:-}' HUB_IMAGE='${HUB_IMAGE:-}' HUB_EXECUTOR_IMAGE='${HUB_EXECUTOR_IMAGE:-}'"

run_journey() {
  # As imagens que este repo NAO constroi (api do tracker, hub, player) vem do ambiente, como na
  # lane do CI, que as fixa no `env:` do job. JOURNEY_BROWSER vazio deixa o driver medir (`auto`).
  echo "== journey (uid $CI_UID) =="
  as_ci "JOURNEY_API_IMAGE='$(resolve_journey_image)' $IMAGE_ENV JOURNEY_BROWSER='${JOURNEY_BROWSER:-}' node scripts/journey-run.mjs --fresh"
}

# Sem JOURNEY_API_IMAGE o default do driver e' uma tag LOCAL, que builda `../AniDeck` — num
# clone sem o repo vizinho isso falha antes de subir nada. Nesse caso as lanes usam a imagem
# publicada, a MESMA que o CI fixa, e o comando funciona sem env nenhum.
resolve_journey_image() {
  local image="${JOURNEY_API_IMAGE:-}"
  if [ -z "$image" ] && [ ! -d "$REPO/../AniDeck" ]; then
    image="ghcr.io/ravileal/anideck-api:latest"
  fi
  printf '%s' "$image"
}

# Os casos negativos: cada falha injetada tem de derrubar o hop certo. Mesmo uid e mesmas imagens,
# uma stack isolada por caso (o driver derruba cada uma no finally).
run_cases() {
  echo "== journey-cases (uid $CI_UID) =="
  as_ci "JOURNEY_API_IMAGE='$(resolve_journey_image)' $IMAGE_ENV JOURNEY_BROWSER='${JOURNEY_BROWSER:-}' node scripts/journey-cases.mjs"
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
  local anime_dir="${ANIME_DIR:-$HOME/projects/AniDeck}"
  echo "== e2e-tc (uid $CI_UID) =="
  as_ci "ANIME_IMAGE='${ANIME_IMAGE:-}' ANIME_DIR='$anime_dir' E2E_NO_VPN='${E2E_NO_VPN:-}' E2E_KEEP='${E2E_KEEP:-}' node scripts/e2e-tc.mjs"
}

# A lane de provision (scripts/e2e-provision.sh): renders pre-up + binds +
# `docker compose config` em temp descartavel. No modo `provision` e' GATE:
# o flavor anideck (default) roda com E2E_REAL_UP=1 por padrao (up real do
# projeto descartavel: hub+anideck+nginx+vpn+transmission, guarda de disco,
# saude nomeada por servico e teardown assertado); plex/jellyfin seguem
# config-only por padrao (custo de imagem), com real-up opt-in explicito via
# E2E_REAL_UP=1. E2E_FLAVOR escolhe o perfil; E2E_KEEP=1 escapa o teardown;
# E2E_NO_VPN=1 desliga gluetun/warp; E2E_WARP_CONF_FIXTURE semeia o warp.conf;
# E2E_PROVISION_TMP/MinDisk/HealthTimeout seguem para a lane.
run_provision() {
  local flavor="${E2E_FLAVOR:-anideck}"
  local real_up="${E2E_REAL_UP:-}"
  if [ -z "$real_up" ]; then
    case "$flavor" in
      anideck) real_up=1 ;;
      plex|jellyfin) real_up=0 ;;
      *) real_up=0 ;;
    esac
  fi
  echo "== e2e-provision (uid $CI_UID, flavor $flavor, real-up $real_up) =="
  as_ci "E2E_FLAVOR='$flavor' E2E_NO_VPN='${E2E_NO_VPN:-}' E2E_REAL_UP='$real_up' E2E_KEEP='${E2E_KEEP:-}' E2E_PROVISION_KEEP='${E2E_PROVISION_KEEP:-}' E2E_WARP_CONF_FIXTURE='${E2E_WARP_CONF_FIXTURE:-}' E2E_PROVISION_TMP='${E2E_PROVISION_TMP:-}' E2E_PROVISION_UP_MIN_DISK_KB='${E2E_PROVISION_UP_MIN_DISK_KB:-}' E2E_PROVISION_HEALTH_TIMEOUT='${E2E_PROVISION_HEALTH_TIMEOUT:-}' bash scripts/e2e-provision.sh"
}

case "$WHAT" in
  journey) run_journey ;;
  cases) run_cases ;;
  anime) run_anime ;;
  provision) run_provision ;;
  all) run_journey; run_cases; run_anime ;;
  *) echo "uso: $0 [journey|cases|anime|provision|all]" >&2; exit 2 ;;
esac

echo "== ok: passou com o uid do runner =="
