#!/usr/bin/env bash
# jellyfin-refresh.sh — mantém o Jellyfin sincronizado com o Sonarr (flavor
# STACK=jellyfin, notification CustomScript 'Jellyfin Refresh').
#
# O Jellyfin NAO watcheia o filesystem e NAO remove item cujo arquivo sumiu
# (scan so adiciona/atualiza — item orfao vira fantasma). Este script cobre
# os dois sentidos da sincronizacao:
#   Download/Upgrade   -> arquivo importado/movido p/ /animes: refresh da lib
#   SeriesDelete       -> serie removida do Sonarr (com arquivos): apaga o
#                         item no Jellyfin (match por TVDB id, sem depender
#                         de nome)
#   EpisodeFileDelete  -> episodio removido: apaga o item (match por Path)
#
# Instalado por scripts/jellyfin-setup.py, que substitui __JELLYFIN_API_KEY__
# pela API key real. Roda DENTRO do container do Sonarr (user abc = PUID);
# por isso o log vive em /config/scripts e o Jellyfin e resolvido pelo nome
# do servico na media_net.
set -u

API_KEY="__JELLYFIN_API_KEY__"
JELLYFIN_HOST="${JELLYFIN_HOST:-jellyfin}"
JELLYFIN_PORT="${JELLYFIN_PORT:-8096}"
LOG="/config/scripts/jellyfin-refresh.log"
AUTH="X-Emby-Token: ${API_KEY}"
BASE="http://${JELLYFIN_HOST}:${JELLYFIN_PORT}"

jf_get() { # jf_get <path>
  curl -s --max-time 30 -H "$AUTH" "$BASE$1"
}

jf_delete() { # jf_delete <itemId> -> http code
  curl -s -o /dev/null -w '%{http_code}' --max-time 30 \
    -X DELETE -H "$AUTH" "$BASE/Items/$1?deleteFromFileSystem=false"
}

log() {
  echo "$(date '+%F %T') $*" >> "$LOG" 2>/dev/null || true
}

case "${sonarr_eventtype:-}" in
  Download|Upgrade)
    # import concluido (arquivo ja movido pra /animes) -> refresh na hora;
    # atraso curto garante que o rename/move terminou no disco
    sleep 2
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 \
      -X POST -H "$AUTH" "$BASE/Library/Refresh" 2>/dev/null || echo 000)"
    log "event=${sonarr_eventtype} series=${sonarr_series_title:-?} refresh_http=${code}"
    ;;
  SeriesDelete)
    tvdb="${sonarr_series_tvdbid:-}"
    if [ -n "$tvdb" ]; then
      id="$(jf_get "/Items?Recursive=true&IncludeItemTypes=Series&AnyProviderIdEquals=tvdb%3A${tvdb}" \
        | jq -r '.Items[0].Id // empty' 2>/dev/null)"
      if [ -n "$id" ]; then
        code="$(jf_delete "$id")"
        log "event=SeriesDelete series=${sonarr_series_title:-?} tvdb=${tvdb} deleted=${id} http=${code}"
      else
        log "event=SeriesDelete series=${sonarr_series_title:-?} tvdb=${tvdb} nao_encontrado_no_jellyfin"
      fi
    else
      log "event=SeriesDelete series=${sonarr_series_title:-?} sem_tvdbid"
    fi
    ;;
  EpisodeFileDelete)
    path="${sonarr_episodefile_path:-}"
    if [ -n "$path" ]; then
      ids="$(jf_get "/Items?Recursive=true&IncludeItemTypes=Episode&Fields=Path&Limit=1000" \
        | jq -r --arg p "$path" '.Items[] | select(.Path == $p) | .Id' 2>/dev/null)"
      if [ -n "$ids" ]; then
        for id in $ids; do
          code="$(jf_delete "$id")"
          log "event=EpisodeFileDelete series=${sonarr_series_title:-?} deleted=${id} http=${code}"
        done
      else
        log "event=EpisodeFileDelete series=${sonarr_series_title:-?} nao_encontrado: ${path}"
      fi
    else
      log "event=EpisodeFileDelete sem_path"
    fi
    ;;
  Test)
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 \
      -X POST -H "$AUTH" "$BASE/Library/Refresh" 2>/dev/null || echo 000)"
    log "event=Test refresh_http=${code}"
    ;;
  *) exit 0 ;;
esac
exit 0
