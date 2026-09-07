#!/usr/bin/env bash
# reset.sh — volta o diretorio ao estado pos-clone: derruba os containers e
# apaga TUDO que o setup.sh/stack gerou (configs dos apps, .env, biblioteca e
# torrents). Os arquivos do repo (compose, templates nginx/transmission,
# sonarr/*.json, scripts, setup.sh) ficam INTACTOS.
#
# Uso:
#   ./reset.sh           lista o que vai apagar e pede confirmacao
#   ./reset.sh --yes     apaga direto (p/ scripts/E2E)
#
# Depois: ./setup.sh provisiona do zero (as perguntas voltam, .env regenerado).
set -uo pipefail

cd "$(dirname "$0")"
[ -f setup.sh ] || { echo "ERRO: rode de dentro do diretorio do stack (o mesmo do ./setup.sh)"; exit 1; }
YES=0
REINSTALL=0
case "${1:-}" in
  --yes) YES=1 ;;
  --reinstall) YES=1; REINSTALL=1 ;;
esac

# flavor + media dirs: .env atual manda (biblioteca/torrents podem viver FORA
# do stack); sem .env, preserva envs externos (setup absolutiza ./animes etc.)
STACK="${STACK:-}"
MEDIA_DIR="${MEDIA_DIR:-}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-}"
if [ -f .env ]; then
  # shellcheck disable=SC1091
  . ./.env 2>/dev/null || true
fi

echo "== Reset do media-stack (STACK=${STACK:-desconhecido}) =="

# --- 1. derruba containers/volumes/rede — os DOIS flavors: o STACK pode ter
#        mudado entre provisionamentos e sobra container do flavor anterior
for f in docker-compose.yml docker-compose.jellyfin.yml; do
  if [ -f "$f" ]; then
    echo "== docker compose -f $f down -v =="
    docker compose -f "$f" down -v --remove-orphans 2>&1 \
      | grep -viE "stopping|stopped|removing|removed|network .* (created|deleted)|volume .* (created|deleted)|^#|^$" || true
  fi
done

# --- 2. monta a lista do que apagar (mesmo conjunto do .gitignore) ---
ROOT="$(pwd)"
RM_FILES=(
  "$ROOT/.env"
  "$ROOT/transmission/config/settings.json"
  "$ROOT/transmission/config/dht.dat"
  "$ROOT/transmission/config/stats.json"
  "$ROOT/transmission/config/queue.json"
  "$ROOT/transmission/config/bandwidth-groups.json"
)
RM_DIRS=(
  "$ROOT/config"        # plex
  "$ROOT/transcode"     # plex
  "$ROOT/jellyfin"      # jellyfin (config/ do container)
  "$ROOT/sonarr/config" # db + logs + scripts com keys
  "$ROOT/transmission/config/torrents"
  "$ROOT/transmission/config/resume"
  "$ROOT/transmission/config/blocklists"
)
[ -d "$ROOT/animes" ]    && RM_DIRS+=("$ROOT/animes")
[ -d "$ROOT/downloads" ] && RM_DIRS+=("$ROOT/downloads")
for d in "$MEDIA_DIR" "$DOWNLOAD_DIR"; do
  [ -n "$d" ] && [ "$d" != "/" ] && RM_DIRS+=("$d")
done
# shellcheck disable=SC2211
RM_GLOBS=("$ROOT"/transmission/config/*.log)

# --- 3. confirmacao ---
if [ "$YES" != "1" ]; then
  echo ""
  echo "Vai APAGAR (sem volta):"
  printf '  - %s\n' "${RM_DIRS[@]}" "${RM_FILES[@]}" "${RM_GLOBS[@]}" 2>/dev/null
  echo ""
  read -r -p "Confirmar reset completo? [s/N] " ans
  case "$ans" in
    s|S|y|Y) ;;
    *) echo "cancelado — nada foi apagado"; exit 0 ;;
  esac
fi

# --- 4. apaga (cd / antes: rm do cwd quebra o shell) ---
cd /
rm -rf "${RM_DIRS[@]}" 2>/dev/null || true
rm -f "${RM_FILES[@]}" "${RM_GLOBS[@]}" 2>/dev/null || true

# --- 5. reinstala? (reset de verdade = limpar + voltar a ficar de pe) ---
#    Repassa pro setup.sh as MESMAS configs do .env apagado (variaveis nao
#    vazias; PLEX_CLAIM vazio nao e exportado — claim expira e o setup pede)
REINSTALL_ASK=0
if [ "$REINSTALL" != "1" ] && [ "$YES" != "1" ]; then
  read -r -p "Reinstalar agora (mesmas configs do .env)? [s/N] " ans2
  case "$ans2" in
    s|S|y|Y) REINSTALL=1 ;;
  esac
fi
if [ "$REINSTALL" = "1" ]; then
  echo ""
  echo "== Reinstalando (setup.sh --yes, configs do .env anterior) =="
  # repassa so variaveis nao vazias (vazias deixam o setup detectar/perguntar)
  E=()
  for v in PUID PGID TZ WHITELIST STACK MEDIA_DIR DOWNLOAD_DIR \
           JELLYFIN_PASSWORD PLEX_CLAIM; do
    if [ -n "${!v:-}" ]; then E+=("$v=${!v}"); fi
  done
  (cd "$ROOT" && env "${E[@]}" ./setup.sh --yes)
  RC=$?
  if [ "$RC" -ne 0 ]; then
    echo "ERRO: reinstall falhou (setup.sh exit $RC) — confira o log acima" >&2
    exit "$RC"
  fi
  echo ""
  echo "== Reset completo — stack reinstalado =="
else
  echo ""
  echo "== Ambiente limpo. Rode ./setup.sh pra provisionar (ou: ./reset.sh --reinstall) =="
fi
