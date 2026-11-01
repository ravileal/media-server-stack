#!/bin/bash

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, curl/jq somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
# ============================================================
# plex-refresh.sh — command do hub-executor (flavor STACK=plex)
#
# Mantem o Plex sincronizado com o Sonarr. O Plex NAO watcheia o filesystem:
# file importado so' aparece depois de um scan. Este command cobre os dois
# sentidos com o MESMO scan da biblioteca:
#   Download/Upgrade   -> file importado/movido p/ /animes: refresh da lib
#   SeriesDelete       -> series removida do Sonarr: o scan pruna o que ficou
#   EpisodeFileDelete  -> episode removido: o scan pruna o item
#
# Por que aqui NAO existe o caminho de delete por tvdb_id/path que o
# jellyfin-refresh tem: o scan do Plex remove/unavailable o item cujo file
# sumiu (o Jellyfin so' adiciona/atualiza e deixa fantasma — por isso la' o
# delete e' necessario). E o DELETE /library/metadata/{key} do Plex apaga os
# ARQUIVOS do item, igual ao DELETE /Items do Jellyfin; o event do Sonarr nao
# diz se o usuario apagou os files, entao apagar daqui e' aposta.
#
# Antes era o CustomScript do Jellyfin direto no Sonarr; agora o hub delivery
# o event e este command decide pelo campo `event`. O MESMO command assina os
# tres topics (media.imported, series.removed e file.removed) e o render do
# events.json mantem, por flavor, UM dos dois (jellyfin-refresh ou este).
#
# Endpoint: GET {PLEX_URL}/library/sections/all/refresh. A doc nova do Plex
# lista `POST /library/sections/refresh`, que responde 404 neste PMS; o form
# que funciona (medido 01/11/2026 no plex de prod: HTTP 200, e 401 com token
# errado/ausente) e' o GET em .../all/refresh. O token vai no header
# X-Plex-Token (na query ele pararia no log de acesso do Plex).
#
# Input: EVENT_HUB_EVENT (JSON) com event e title.
# Env: PLEX_URL (default http://plex:32400), PLEX_TOKEN (obrigatoria; o
#      setup.sh a grava no .env lendo o PlexOnlineToken do Preferences.xml).
# Output: stdout/stderr (o hub guarda em tentativas.output). Sem background:
#      o refresh volta na hora e o Plex escaneia por dentro.
# Exit 0 em success E no no-op (event que nao pede scan); != 0 so em error
# real (HTTP nao-2xx, env faltando, event ausente).
# ============================================================
set -u

PLEX_URL="${PLEX_URL:-http://plex:32400}"
BASE="${PLEX_URL%/}"
PLEX_TOKEN="${PLEX_TOKEN:?PLEX_TOKEN nao definido — sem ele o refresh volta 401; grave PLEX_TOKEN no .env (setup.sh le o PlexOnlineToken do Preferences.xml) e recrie o hub}"

# builtin do bash para o timestamp: sem subprocess e sem depender de `date`.
log() { printf '%(%F %T)T %s\n' -1 "$*"; }

ok_code() {
  case "$1" in
    2[0-9][0-9]) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- event ----------
EVENT_JSON="${EVENT_HUB_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "sem EVENT_HUB_EVENT — nada a fazer"
  exit 2
fi
EVENT=$(printf '%s' "$EVENT_JSON" | jq -r '.event // empty' 2>/dev/null)
TITLE=$(printf '%s' "$EVENT_JSON" | jq -r '.title // "?"' 2>/dev/null)

# ---------- scan da biblioteca ----------
# px_refresh: codigo HTTP em PX_CODE. O 200 vem sem corpo (Content-Length: 0);
# fora do 2xx o corpo costuma dizer o motivo, entao ele vai pro log.
PX_CODE=""
PX_BODY=""
px_refresh() {
  local out code
  out=$(curl -s -w $'\n%{http_code}' --max-time 30 \
        -H "X-Plex-Token: $PLEX_TOKEN" \
        "$BASE/library/sections/all/refresh" 2>/dev/null || printf '\n000')
  code="${out##*$'\n'}"   # ultima linha, sem depender de `tail`
  [ -n "$code" ] || code=000
  PX_CODE="$code"
  PX_BODY="${out%$'\n'*}"   # tudo menos a ultima linha, sem depender de `sed`
  case "$code" in
    2*) ;;
    *) log "  px_refresh GET /library/sections/all/refresh -> HTTP $code: $(printf '%s' "$PX_BODY" | tr '\n' ' ' | cut -c1-200)" ;;
  esac
}

case "$EVENT" in
  Download|Upgrade)
    # import concluido (file ja' movido pra /animes) -> scan na hora; o atraso
    # curto garante que o rename/move do Sonarr terminou no disco
    sleep 2
    px_refresh
    if ok_code "$PX_CODE"; then
      log "event=$EVENT series=$TITLE refresh_http=$PX_CODE"
      exit 0
    fi
    log "event=$EVENT series=$TITLE refresh_http=$PX_CODE (error)"
    exit 1
    ;;
  SeriesDelete|EpisodeFileDelete)
    # o scan pruna o item cujo file sumiu (ver o cabecalho: nao apagamos item
    # pela API — ela apaga os arquivos)
    px_refresh
    if ok_code "$PX_CODE"; then
      log "event=$EVENT series=$TITLE refresh_http=$PX_CODE"
      exit 0
    fi
    log "event=$EVENT series=$TITLE refresh_http=$PX_CODE (error)"
    exit 1
    ;;
  Test)
    px_refresh
    if ok_code "$PX_CODE"; then
      log "event=Test refresh_http=$PX_CODE"
      exit 0
    fi
    log "event=Test refresh_http=$PX_CODE (error)"
    exit 1
    ;;
  *)
    log "event unknown: ${EVENT:-empty} (nada a fazer)"
    exit 0
    ;;
esac
