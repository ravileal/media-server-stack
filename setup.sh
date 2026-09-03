#!/usr/bin/env bash
# Setup do media stack reproduzível.
# Detecta o que da (PUID/PGID/whitelist da LAN), pergunta o que nao da
# (paths de midia/downloads, claim do Plex) e gera .env + settings do transmission.
#
# Uso:
#   ./setup.sh                 # interativo (usa env vars ja exportadas como default)
#   ./setup.sh --yes           # aceita todos os defaults sem perguntar
#   MEDIA_DIR=/x DOWNLOAD_DIR=/y ./setup.sh --yes   # 100% nao-interativo
set -euo pipefail
cd "$(dirname "$0")"

AUTOYES=0
[ "${1:-}" = "--yes" ] && AUTOYES=1

ask() { # ask <varname> <prompt> <default> [--secret]
  local var="$1" prompt="$2" def="${3:-}" val=""
  if [ "$AUTOYES" = "1" ]; then
    printf -v "$var" '%s' "$def"
    echo "  $prompt [$def]"
    return
  fi
  if [ -n "${!var:-}" ]; then
    printf -v "$var" '%s' "${!var}"
    echo "  $prompt [${!var}] (env)"
    return
  fi
  read -rp "  $prompt [$def]: " val || true
  printf -v "$var" '%s' "${val:-$def}"
}

echo "== Media stack setup =="

# --- 1. PUID/PGID/TZ: automáticos, override por env ---
PUID="${PUID:-$(id -u)}"
PGID="${PGID:-$(id -g)}"
TZ="${TZ:-America/Fortaleza}"
echo "PUID=$PUID PGID=$PGID TZ=$TZ (detectado)"

# --- 2. Whitelist do Transmission: subnet da interface da rota default ---
GW_IF="$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' | head -1 || true)"
LAN_IP="$(ip -o -f inet addr show "$GW_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)"
if [ -n "$LAN_IP" ]; then
  LAN_PREFIX="$(echo "$LAN_IP" | cut -d. -f1-3)"
  WHITELIST_DETECTED="127.0.0.1,::1,172.*,${LAN_PREFIX}.*"
else
  WHITELIST_DETECTED="127.0.0.1,::1,172.*"
fi
echo "Interface LAN: ${GW_IF:-?} (${LAN_IP:-nao detectado})"
ask WHITELIST "Whitelist RPC do Transmission" "$WHITELIST_DETECTED"

# --- 3. Paths de armazenamento ---
echo ""
echo "Onde ficam os dados? (diretorios sao criados se nao existirem)"
ask MEDIA_DIR   "Biblioteca de midia (vira /animes no Plex/Sonarr)" "${MEDIA_DIR:-$HOME/media}"
ask DOWNLOAD_DIR "Downloads de torrent (vira /downloads no Transmission/Sonarr)" "${DOWNLOAD_DIR:-$HOME/downloads}"

# --- 4. Plex claim (opcional, so primeiro boot) ---
echo ""
echo "Plex: se ja tem servidor, deixe vazio. Se for novo, gere um codigo em"
echo "https://plex.tv/claim e cole abaixo (expira em ~4 minutos)."
ask PLEX_CLAIM "PLEX_CLAIM" ""

# --- 5. Gera .env ---
cat > .env <<EOF
# Gerado por setup.sh em $(date '+%Y-%m-%d %H:%M') — nao commitar
PUID=$PUID
PGID=$PGID
TZ=$TZ
WHITELIST=$WHITELIST
MEDIA_DIR=$MEDIA_DIR
DOWNLOAD_DIR=$DOWNLOAD_DIR
PLEX_CLAIM=$PLEX_CLAIM
EOF
echo ""
echo ".env gerado:"
sed 's/^PLEX_CLAIM=.*/PLEX_CLAIM=<oculto>/' .env | sed 's/^/  /'

# --- 6. Renderiza settings.json do transmission (whitelist da LAN) ---
mkdir -p transmission/config/custom-cont-init.d
if [ ! -f transmission/config/settings.json ]; then
  sed "s|__LAN_WHITELIST__|$WHITELIST|g" transmission/settings.template.json > transmission/config/settings.json
  echo "transmission/config/settings.json gerado do template"
else
  echo "transmission/config/settings.json ja existe — mantido (confira o rpc-whitelist)"
fi

# --- 7. Diretorios + permissões ---
for d in config transcode sonarr/config "$MEDIA_DIR" "$DOWNLOAD_DIR" "$DOWNLOAD_DIR/incomplete"; do
  mkdir -p "$d"
done
chmod +x transmission/config/on-seed-done.sh transmission/config/custom-cont-init.d/10-wait-warp.sh 2>/dev/null || true

# --- 8. Resumo / proximos passos ---
echo ""
echo "== Pronto =="
echo "  Midia:    $MEDIA_DIR   (pastas romaji por serie, ex: /animes/Bleach)"
echo "  Downloads: $DOWNLOAD_DIR"
echo "  Proximos passos:"
echo "   1) docker compose up -d   (primeiro boot do plex com claim demora alguns minutos)"
if [ -n "$PLEX_CLAIM" ]; then
  echo "   2) apos o plex aparecer em app.plex.tv, rode: sed -i '/^PLEX_CLAIM=/d' .env"
else
  echo "   2) configure o Plex em http://localhost:32400/web (primeiro acesso pede claim)"
fi
echo "   3) UIs pelo navegador: veja a seccao 'Acesso' do README.md (nginx roteia por Host header)"
echo "   4) se a porta 80 estiver ocupada, troque '80:80' por '8080:80' no compose"
