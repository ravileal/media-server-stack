#!/bin/sh
# ptbr-subs-notify.sh — notify do Sonarr (CustomScript) que pede a traducao da legenda
# ao servico ptbr-subs no MOMENTO DO IMPORT (o arquivo ja foi movido para /animes).
#
# Sonarr passa o contexto por variavel de ambiente:
#   sonarr_eventtype=Download (On Import Complete) | Upgrade | Test | ...
#   sonarr_episodefile_path=/animes/<serie>/<ep>.mkv
# O servico decide sozinho: se ja tem trilha pt, pula; se nao tem legenda inglesa, pula.
set -u

LOG=/config/scripts/ptbr-subs.log

case "${sonarr_eventtype:-}" in
  Download|Upgrade)
    # fire-and-forget: nao segura o evento de import do Sonarr
    (
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -G \
             --data-urlencode "path=${sonarr_episodefile_path}" \
             "http://ptbr-subs:8080/translate" 2>/dev/null || echo 000)
      echo "$(date '+%F %T') event=${sonarr_eventtype} http=${code} path=${sonarr_episodefile_path}" >> "$LOG"
    ) &
    ;;
  Test)
    echo "ptbr-subs-notify: ok (servico em http://ptbr-subs:8080)"
    ;;
esac
exit 0
