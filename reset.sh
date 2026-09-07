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
[ "${1:-}" = "--yes" ] && YES=1

# flavor + media dirs do .env atual: a biblioteca/torrents podem viver FORA do
# stack (setup absolutiza ./animes etc.); o STACK escolhe o compose do down
STACK=""
MEDIA_DIR=""
DOWNLOAD_DIR=""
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

# --- 5. avisos finais ---
if [ -d "$ROOT/.git" ]; then
  DIRTY="$(git -C "$ROOT" status --porcelain | head -5)"
  if [ -n "$DIRTY" ]; then
    echo ""
    echo "Nota: arquivos TRACKED modificados (ex: transform E2E):"
    echo "$DIRTY" | sed 's/^/  /'
    echo "  para o estado vanilla: git -C \"$ROOT\" restore ."
  fi
fi
echo ""
echo "== Ambiente limpo. Rode ./setup.sh pra provisionar do zero =="
