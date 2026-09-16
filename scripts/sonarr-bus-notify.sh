#!/bin/sh
# sonarr-bus-notify.sh — CustomScript do Sonarr que publica TODOS os eventos no
# hub (webhook-bus), um topico por evento. Substitui o antigo bus-notify.sh
# (que so publicava midia.importada) e o caminho direto ptbr-subs-notify.sh.
#
# Sonarr passa o contexto por variavel de ambiente. Este hook e fire-and-forget:
# nao segura o evento do Sonarr e nunca derruba o hook (roda o POST num subshell
# em background e so loga).
#
#   evento Sonarr      topico                campos
#   Grab               episodio.prioridade   fonte, evento, titulo, series_id, episodios, download_id
#   Download/Upgrade   midia.importada       fonte, evento, titulo, series_id, caminho, temporada
#   SeriesAdd          midia.adicionada      fonte, evento, titulo, series_id, tvdb_id
#   SeriesDelete       serie.removida        fonte, evento, titulo, series_id, tvdb_id
#   EpisodeFileDelete  arquivo.removido      fonte, evento, titulo, caminho, temporada
#   Rename             arquivo.renomeado     fonte, evento, titulo, caminho, temporada
#   Test               (nao publica)         responde "ok (bus em <url>)"
#
# Evento desconhecido: loga e sai 0, sem publicar.
# Variaveis: BUS_URL (default http://bus:8095).
set -u

LOG=/config/scripts/sonarr-bus-notify.log
BUS="${BUS_URL:-http://bus:8095}"

# publica <topico> <corpo-json>: POST fire-and-forget + log do resultado
publica() {
  (
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
           -X POST -H 'Content-Type: application/json' \
           -d "$2" "$BUS/eventos/$1" 2>/dev/null || echo 000)
    echo "$(date '+%F %T') evento=${sonarr_eventtype:-} topico=$1 http=$code serie=${sonarr_series_title:-} caminho=${sonarr_episodefile_path:-}" >> "$LOG"
  ) &
}

case "${sonarr_eventtype:-}" in
  Grab)
    corpo=$(jq -nc \
      --arg fonte "sonarr" \
      --arg evento "${sonarr_eventtype}" \
      --arg titulo "${sonarr_series_title:-}" \
      --argjson series_id "${sonarr_series_id:-0}" \
      --arg episodios "${sonarr_release_episodenumbers:-}" \
      --arg download_id "${sonarr_download_id:-}" \
      '{fonte:$fonte, evento:$evento, titulo:$titulo, series_id:$series_id, episodios:$episodios, download_id:$download_id}')
    publica episodio.prioridade "$corpo"
    ;;
  Download|Upgrade)
    corpo=$(jq -nc \
      --arg fonte "sonarr" \
      --arg evento "${sonarr_eventtype}" \
      --arg titulo "${sonarr_series_title:-}" \
      --argjson series_id "${sonarr_series_id:-0}" \
      --arg caminho "${sonarr_episodefile_path:-}" \
      --argjson temporada "${sonarr_episodefile_seasonnumber:-0}" \
      '{fonte:$fonte, evento:$evento, titulo:$titulo, series_id:$series_id, caminho:$caminho, temporada:$temporada}')
    publica midia.importada "$corpo"
    ;;
  SeriesAdd)
    corpo=$(jq -nc \
      --arg fonte "sonarr" \
      --arg evento "${sonarr_eventtype}" \
      --arg titulo "${sonarr_series_title:-}" \
      --argjson series_id "${sonarr_series_id:-0}" \
      --argjson tvdb_id "${sonarr_series_tvdbid:-0}" \
      '{fonte:$fonte, evento:$evento, titulo:$titulo, series_id:$series_id, tvdb_id:$tvdb_id}')
    publica midia.adicionada "$corpo"
    ;;
  SeriesDelete)
    # tvdb_id e o que o jellyfin-refresh usa pra achar o item no Jellyfin
    corpo=$(jq -nc \
      --arg fonte "sonarr" \
      --arg evento "${sonarr_eventtype}" \
      --arg titulo "${sonarr_series_title:-}" \
      --argjson series_id "${sonarr_series_id:-0}" \
      --argjson tvdb_id "${sonarr_series_tvdbid:-0}" \
      '{fonte:$fonte, evento:$evento, titulo:$titulo, series_id:$series_id, tvdb_id:$tvdb_id}')
    publica serie.removida "$corpo"
    ;;
  EpisodeFileDelete)
    corpo=$(jq -nc \
      --arg fonte "sonarr" \
      --arg evento "${sonarr_eventtype}" \
      --arg titulo "${sonarr_series_title:-}" \
      --arg caminho "${sonarr_episodefile_path:-}" \
      --argjson temporada "${sonarr_episodefile_seasonnumber:-0}" \
      '{fonte:$fonte, evento:$evento, titulo:$titulo, caminho:$caminho, temporada:$temporada}')
    publica arquivo.removido "$corpo"
    ;;
  Rename)
    corpo=$(jq -nc \
      --arg fonte "sonarr" \
      --arg evento "${sonarr_eventtype}" \
      --arg titulo "${sonarr_series_title:-}" \
      --arg caminho "${sonarr_episodefile_path:-}" \
      --argjson temporada "${sonarr_episodefile_seasonnumber:-0}" \
      '{fonte:$fonte, evento:$evento, titulo:$titulo, caminho:$caminho, temporada:$temporada}')
    publica arquivo.renomeado "$corpo"
    ;;
  Test)
    echo "sonarr-bus-notify: ok (bus em $BUS)"
    ;;
  *)
    echo "$(date '+%F %T') evento desconhecido: ${sonarr_eventtype:-vazio} (nada publicado)" >> "$LOG"
    ;;
esac
exit 0
