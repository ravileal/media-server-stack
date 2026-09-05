#!/usr/bin/env bash
# Setup do media stack reproduzível.
# Detecta o que da (PUID/PGID/whitelist da LAN), pergunta o que nao da
# (paths de midia/downloads, claim do Plex) e sobe o stack ja configurado:
# .env + settings.json do transmission + compose up + Sonarr (download client
# Transmission, indexer Nyaa, custom formats, perfis por fonte e script de
# licenca BR via scripts/sonarr-customize.py).
#
# Uso:
#   ./setup.sh                 # interativo: pergunta e oferece subir o stack
#   ./setup.sh --yes           # aceita defaults, sobe e configura (1 comando)
#   ./setup.sh --no-up         # so gera configs, nao sobe o stack
#   MEDIA_DIR=/x DOWNLOAD_DIR=/y ./setup.sh --yes
set -euo pipefail
cd "$(dirname "$0")"

AUTOYES=0
DO_UP=ask
for a in "$@"; do
  case "$a" in
    --yes) AUTOYES=1 ;;
    --up)  DO_UP=yes ;;
    --no-up) DO_UP=no ;;
    *) echo "opcao desconhecida: $a" >&2; exit 2 ;;
  esac
done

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
ask MEDIA_DIR   "Biblioteca de midia (vira /animes no Plex/Sonarr; default: ./animes)" "${MEDIA_DIR:-./animes}"
ask DOWNLOAD_DIR "Downloads de torrent (vira /downloads no Transmission/Sonarr)" "${DOWNLOAD_DIR:-$HOME/downloads}"

# absolutiza (compose e .env precisam de path absoluto; ./animes = pasta do stack)
case "$MEDIA_DIR" in
  /*) ;;
  ./*) MEDIA_DIR="$(pwd)/${MEDIA_DIR#./}" ;;
  *)   MEDIA_DIR="$(pwd)/$MEDIA_DIR" ;;
esac
case "$DOWNLOAD_DIR" in
  /*) ;;
  ./*) DOWNLOAD_DIR="$(pwd)/${DOWNLOAD_DIR#./}" ;;
  *)   DOWNLOAD_DIR="$(pwd)/$DOWNLOAD_DIR" ;;
esac
echo "  -> MEDIA_DIR=$MEDIA_DIR"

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

# --- 8. Sobe o stack? ---
if [ "$DO_UP" = "ask" ]; then
  if [ "$AUTOYES" = "1" ]; then DO_UP=yes; else
    read -rp "Subir o stack agora (docker compose up -d) e configurar o Sonarr? [S/n]: " r || true
    case "${r:-s}" in s|S|"") DO_UP=yes ;; *) DO_UP=no ;; esac
  fi
fi

if [ "$DO_UP" = "no" ]; then
  echo ""
  echo "== Configs prontas. Suba com: docker compose up -d =="
  echo "  (pos-up manual: configure o Sonarr em http://localhost:32560 — Host: sonarr.localhost)"
  exit 0
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "ERRO: docker nao encontrado. Instale Docker + compose plugin e rode 'docker compose up -d'." >&2
  exit 1
fi

echo ""
echo "== Subindo o stack =="
docker compose up -d

# --- 9. Pós-up: Sonarr apontando pro Transmission + indexer Nyaa ---
API="http://127.0.0.1:32560/api/v3"
HOST_H="Host: sonarr.localhost"

echo "== Aguardando Sonarr subir (config.xml com ApiKey) =="
CFG=""
for i in $(seq 1 60); do
  CFG="$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' sonarr/config/config.xml 2>/dev/null || true)"
  [ -n "$CFG" ] && break
  sleep 3
done
if [ -z "$CFG" ]; then
  echo "ERRO: Sonarr nao gerou a config em 3min — confira 'docker compose ps' e o README." >&2
  exit 1
fi
echo "  ApiKey ok. Aguardando API responder..."
UP=0
for i in $(seq 1 60); do
  CODE="$(curl -s -o /dev/null -w '%{http_code}' -H "$HOST_H" -H "X-Api-Key: $CFG" "$API/system/status" || true)"
  [ "$CODE" = "200" ] && UP=1 && break
  sleep 2
done
if [ "$UP" != "1" ]; then
  echo "ERRO: Sonarr nao respondeu a API em 2min — configure o download client manualmente (README)." >&2
  exit 1
fi
echo "  Sonarr no ar."

# Download client: Transmission (mesma config do stack de origem)
CLIENT_JSON='{"enable":true,"priority":1,"name":"Transmission","implementation":"Transmission","implementationName":"Transmission","configContract":"TransmissionSettings","fields":[{"name":"host","value":"transmission"},{"name":"port","value":9091},{"name":"useSsl","value":false},{"name":"urlBase","value":"/transmission"},{"name":"username","value":"transmission"},{"name":"password","value":"transmission"},{"name":"tvCategory","value":"tv-sonarr"},{"name":"addPaused","value":false},{"name":"recentTvPriority","value":0},{"name":"olderTvPriority","value":0}]}'
if curl -s -H "$HOST_H" -H "X-Api-Key: $CFG" "$API/downloadclient" | grep -q '"implementation":"Transmission"'; then
  echo "  Download client Transmission: ja existe"
else
  RESP="$(mktemp)"
  CODE="$(curl -s -o "$RESP" -w '%{http_code}' -X POST -H "$HOST_H" -H "X-Api-Key: $CFG" -H 'Content-Type: application/json' --data "$CLIENT_JSON" "$API/downloadclient")"
  if [ "$CODE" = "201" ]; then
    echo "  Download client Transmission: criado"
  else
    echo "  Download client Transmission: FALHOU (HTTP $CODE): $(head -c 300 "$RESP")"
  fi
  rm -f "$RESP"
fi

# Indexer: Nyaa (categoria anime, sem filtro)
IDX_JSON='{"enable":true,"name":"Nyaa","implementation":"Nyaa","implementationName":"Nyaa","configContract":"NyaaSettings","fields":[{"name":"baseUrl","value":"https://nyaa.si"},{"name":"animeStandardFormatSearch","value":true},{"name":"additionalParameters","value":"&c=1_2&f=0"},{"name":"minimumSeeders","value":1},{"name":"rejectBlocklistedTorrentHashesWhileGrabbing","value":true},{"name":"multiLanguages","value":[0]},{"name":"failDownloads","value":[0]}]}'
if curl -s -H "$HOST_H" -H "X-Api-Key: $CFG" "$API/indexer" | grep -q '"implementation":"Nyaa"'; then
  echo "  Indexer Nyaa: ja existe"
else
  RESP="$(mktemp)"
  CODE="$(curl -s -o "$RESP" -w '%{http_code}' -X POST -H "$HOST_H" -H "X-Api-Key: $CFG" -H 'Content-Type: application/json' --data "$IDX_JSON" "$API/indexer")"
  if [ "$CODE" = "201" ]; then
    echo "  Indexer Nyaa: criado"
  else
    echo "  Indexer Nyaa: FALHOU (HTTP $CODE): $(head -c 300 "$RESP")"
  fi
  rm -f "$RESP"
fi

# Testes (nao persistem nada)
echo "== Testando conexoes =="
RESP="$(mktemp)"
CODE="$(curl -s -o "$RESP" -w '%{http_code}' -X POST -H "$HOST_H" -H "X-Api-Key: $CFG" -H 'Content-Type: application/json' --data "$CLIENT_JSON" "$API/downloadclient/test")"
echo "  Transmission (download client): $([ "$CODE" = "200" ] && echo OK || echo "FALHOU HTTP $CODE: $(head -c 200 "$RESP")")"
rm -f "$RESP"
RESP="$(mktemp)"
CODE="$(curl -s -o "$RESP" -w '%{http_code}' -X POST -H "$HOST_H" -H "X-Api-Key: $CFG" -H 'Content-Type: application/json' --data "$IDX_JSON" "$API/indexer/test")"
echo "  Nyaa (indexer): $([ "$CODE" = "200" ] && echo OK || echo "FALHOU HTTP $CODE: $(head -c 200 "$RESP")")"
rm -f "$RESP"

# --- 10. Arquitetura de perfis por fonte (formats + perfis + licenca BR) ---
if command -v python3 >/dev/null 2>&1; then
  echo ""
  echo "== Customizando Sonarr (formats, perfis CR/DSNP/AMZ/Genérico, licenca BR) =="
  python3 scripts/sonarr-customize.py || echo "  customize falhou — rode manualmente: python3 scripts/sonarr-customize.py"
else
  echo ""
  echo "AVISO: python3 nao instalado — pulei a customizacao de perfis/formats."
  echo "  Instale python3 e rode: python3 scripts/sonarr-customize.py"
fi

# --- 11. Biblioteca 'Animes' no Plex (SQLite — a API do Plex recusa criar secao) ---
if command -v python3 >/dev/null 2>&1; then
  echo ""
  echo "== Criando biblioteca 'Animes' no Plex (se o plex ja tiver subido) =="
  PLEX_LAN_IP="${LAN_IP:-}" python3 scripts/plex-library.py \
    || echo "  plex ainda subindo? rode depois: PLEX_LAN_IP=${LAN_IP:-} python3 scripts/plex-library.py"
fi

echo ""
# --- 12. Verifica o claim do Plex (codigo expira ~4min e o 1o boot precisa de plex.tv) ---
PLEX_PREFS="config/Library/Application Support/Plex Media Server/Preferences.xml"
if [ -n "$PLEX_CLAIM" ]; then
  echo "== Verificando claim do Plex =="
  PLEXTOK=""
  for i in $(seq 1 40); do  # ate ~2min
    PLEXTOK="$(sed -n 's/.*PlexOnlineToken="\([^"]*\)".*/\1/p' "$PLEX_PREFS" 2>/dev/null || true)"
    [ -n "$PLEXTOK" ] && break
    sleep 3
  done
  if [ -n "$PLEXTOK" ]; then
    echo "  Plex claimado (token presente)."
    echo "  Depois que aparecer em app.plex.tv: sed -i '/^PLEX_CLAIM=/d' .env"
  else
    echo "  AVISO: Plex NAO claimado (sem PlexOnlineToken em Preferences.xml)."
    echo "  Causas comuns: codigo PLEX_CLAIM expirou (~4min de validade) antes do"
    echo "  1o boot, ou sem acesso a plex.tv na rede. Fix: gere codigo novo em"
    echo "  https://www.plex.tv/claim/ e rode no host:"
    echo "    curl -X PUT 'http://localhost:32400/:/claim?token=CODIGO_NOVO'"
    echo "  (validade ~4min; alternativamente recrie o plex com PLEX_CLAIM novo)"
  fi
fi

echo ""
echo "== Pronto =="
echo "  Midia:     $MEDIA_DIR   (pastas romaji por serie, ex: /animes/Bleach)"
echo "  Downloads: $DOWNLOAD_DIR"
if [ -n "$PLEX_CLAIM" ]; then
  echo "  Plex: ver status do claim na secao acima"
else
  echo "  Plex: configure em http://localhost:32400/web (primeiro acesso pede claim)"
fi
echo "  Plex: biblioteca 'Animes' criada automaticamente (se o plex estava no ar);"
echo "        senao: python3 scripts/plex-library.py quando o plex subir"
echo "  UIs: http://localhost:32560 (Host: sonarr.localhost / transmission.localhost) — ver README"
