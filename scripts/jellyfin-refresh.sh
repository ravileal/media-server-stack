#!/usr/bin/env bash
# jellyfin-refresh.sh — dispara refresh da biblioteca do Jellyfin quando o Sonarr
# importa/move um arquivo baixado (notification CustomScript onDownload/Upgrade).
#
# O Jellyfin NAO watcheia o filesystem (diferente do Plex): sem este script, um
# episodio novo so aparece no scan agendado (JELLYFIN_SCAN_MIN, default 5 min).
# Com ele, o import do Sonarr (arquivo ja movido pra /animes) refresca na hora.
#
# Instalado por scripts/jellyfin-setup.py (flavor STACK=jellyfin), que substitui
# __JELLYFIN_API_KEY__ pela API key real criada no Jellyfin. Roda DENTRO do
# container do Sonarr (user abc = PUID) — por isso o log vive em /config/scripts
# e o host do Jellyfin e o nome do servico na media_net.
set -u

API_KEY="__JELLYFIN_API_KEY__"
JELLYFIN_HOST="${JELLYFIN_HOST:-jellyfin}"
JELLYFIN_PORT="${JELLYFIN_PORT:-8096}"
LOG="/config/scripts/jellyfin-refresh.log"

# Eventos que interessam: Download (import do que foi baixado) e Upgrade
# (substituiu arquivo existente). Test = botao Test da notification.
# Grab/Rename/SeriesAdd/etc. saem sem fazer nada.
case "${sonarr_eventtype:-}" in
  Download|Upgrade|Test) ;;
  *) exit 0 ;;
esac

# O evento dispara depois do import, mas um atraso curto garante que o
# rename/move terminou no disco antes de o Jellyfin escanear.
sleep 2

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 \
  -X POST "http://${JELLYFIN_HOST}:${JELLYFIN_PORT}/Library/Refresh" \
  -H "X-Emby-Token: ${API_KEY}" 2>/dev/null || echo 000)"

echo "$(date '+%F %T') event=${sonarr_eventtype:-?} series=${sonarr_series_title:-?} http=${code}" \
  >> "$LOG" 2>/dev/null || true
exit 0
