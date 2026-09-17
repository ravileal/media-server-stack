#!/bin/sh
# translator-notify.sh — notify do Sonarr (CustomScript) que pede a translation da subtitle
# ao service translator no MOMENTO DO IMPORT (o file ja foi movido para /animes).
#
# Sonarr passa o contexto por variavel de ambiente:
#   sonarr_eventtype=Download (On Import Complete) | Upgrade | Test | ...
#   sonarr_episodefile_path=/animes/<series>/<ep>.mkv
# O service decide sozinho: se ja tem trilha pt, pula; se nao tem subtitle inglesa, pula.
set -u

LOG=/config/scripts/translator.log

case "${sonarr_eventtype:-}" in
  Download|Upgrade)
    # fire-and-forget: nao segura o event de import do Sonarr
    (
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -G \
             --data-urlencode "path=${sonarr_episodefile_path}" \
             "http://translator:8080/translate" 2>/dev/null || echo 000)
      echo "$(date '+%F %T') event=${sonarr_eventtype} http=${code} path=${sonarr_episodefile_path}" >> "$LOG"
    ) &
    ;;
  Test)
    echo "translator-notify: ok (service em http://translator:8080)"
    ;;
esac
exit 0
