#!/bin/sh
# bus-notify.sh — CustomScript do Sonarr que publica o evento `midia.importada` no
# webhook-bus NO MOMENTO DO IMPORT (mesmo gancho do ptbr-subs-notify.sh).
#
# Sonarr passa o contexto por variavel de ambiente:
#   sonarr_eventtype=Download (On Import Complete) | Upgrade | Test | ...
#   sonarr_episodefile_path=/animes/<serie>/<ep>.mkv
#   sonarr_series_title=<serie>
#
# O bus faz o fan-out: quem quiser saber que a midia foi importada assina o topico.
# Variaveis: BUS_URL (default http://webhook-bus:8095), BUS_TOPICO (midia.importada).
set -u

LOG=/config/scripts/bus-notify.log
BUS="${BUS_URL:-http://bus:8095}"
TOPICO="${BUS_TOPICO:-midia.importada}"

case "${sonarr_eventtype:-}" in
  Download|Upgrade)
    # fire-and-forget: nao segura o evento de import do Sonarr
    (
      corpo=$(jq -nc \
        --arg fonte "sonarr" \
        --arg evento "${sonarr_eventtype}" \
        --arg serie "${sonarr_series_title:-}" \
        --arg caminho "${sonarr_episodefile_path:-}" \
        --argjson temporada "${sonarr_episodefile_seasonnumber:-0}" \
        '{fonte:$fonte, evento:$evento, titulo:$serie, caminho:$caminho, temporada:$temporada}')
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
             -X POST -H 'Content-Type: application/json' \
             -d "$corpo" "$BUS/eventos/$TOPICO" 2>/dev/null || echo 000)
      echo "$(date '+%F %T') evento=${sonarr_eventtype} http=${code} serie=${sonarr_series_title:-} caminho=${sonarr_episodefile_path:-}" >> "$LOG"
    ) &
    ;;
  Test)
    echo "bus-notify: ok (bus em $BUS, topico $TOPICO)"
    ;;
esac
exit 0
