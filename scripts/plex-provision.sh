#!/usr/bin/env bash
# plex-provision.sh — provisionamento reutilizavel do Plex (host, idempotente).
#
# Um unico caminho para deixar um Plex pronto depois do `up`: aplica o claim
# (quando ha token), cria/reaproveita a biblioteca, aplica as prefs de operacao
# e grava PLEX_URL/PLEX_TOKEN no arquivo de ambiente que o hub/executor leem.
#
# Uso:
#   ./scripts/plex-provision.sh            # provisiona
#   ./scripts/plex-provision.sh --status   # so' reporta (nao escreve nada)
#   ./scripts/plex-provision.sh --help
#
# Contrato por ambiente (todos com default):
#   PLEX_CONTAINER  nome do container            (plex)
#   PLEX_CONFIG_DIR config no host               (./config)
#   PLEX_PORT       porta HTTP publicada no host (32400)
#   PLEX_SECTION    nome da biblioteca           (Animes)
#   PLEX_ROOT       path DENTRO do container     (/animes)
#   PLEX_URL        URL de sonda do server       (http://127.0.0.1:$PLEX_PORT)
#   PLEX_ENV_URL    URL gravada no ENV_FILE      (default: PLEX_URL; use a interna do stack,
#                   ex. http://plex:32400 — 127.0.0.1 nao vale de dentro do container do hub)
#   PLEX_CLAIM      token de https://plex.tv/claim (opcional)
#   PLEX_COMPOSE    compose usado p/ recriar o servico (opcional)
#   PLEX_SERVICE    servico do compose           (plex)
#   ENV_FILE        arquivo onde gravar PLEX_URL/PLEX_TOKEN (opcional)
#
# Saidas: 0 ok; 3 claim pendente (nao e' falha de infra); 1 erro.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PLEX_CONTAINER="${PLEX_CONTAINER:-plex}"
PLEX_CONFIG_DIR="${PLEX_CONFIG_DIR:-./config}"
PLEX_PORT="${PLEX_PORT:-32400}"
PLEX_SECTION="${PLEX_SECTION:-Animes}"
PLEX_ROOT="${PLEX_ROOT:-/animes}"
PLEX_URL="${PLEX_URL:-http://127.0.0.1:$PLEX_PORT}"
PLEX_ENV_URL="${PLEX_ENV_URL:-}"
PLEX_CLAIM="${PLEX_CLAIM:-}"
PLEX_COMPOSE="${PLEX_COMPOSE:-}"
PLEX_SERVICE="${PLEX_SERVICE:-plex}"
ENV_FILE="${ENV_FILE:-}"

PMS_DIR="$PLEX_CONFIG_DIR/Library/Application Support/Plex Media Server"
PREFS_XML="$PMS_DIR/Preferences.xml"
PLEX_DB="$PMS_DIR/Plug-in Support/Databases/com.plexapp.plugins.library.db"

usage() {
  sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

xml_attr() { # xml_attr <attr> <xml>
  printf '%s' "$2" | sed -n "s/.*$1=\"\([^\"]*\)\".*/\1/p" | head -1
}

fetch_identity() {
  curl -fsS --max-time 5 "$PLEX_URL/identity" 2>/dev/null || true
}

wait_for_identity() { # wait_for_identity <timeout_seconds>
  local deadline=$(( $(date +%s) + $1 ))
  IDENTITY=""
  while :; do
    IDENTITY="$(fetch_identity)"
    [ -n "$IDENTITY" ] && return 0
    if [ "$(date +%s)" -ge "$deadline" ]; then
      return 1
    fi
    sleep 3
  done
}

wait_for_claim() { # wait_for_claim <timeout_seconds>
  local deadline=$(( $(date +%s) + $1 ))
  while :; do
    IDENTITY="$(fetch_identity)"
    CLAIMED="$(xml_attr claimed "$IDENTITY")"
    [ "$CLAIMED" = "1" ] && return 0
    if [ "$(date +%s)" -ge "$deadline" ]; then
      return 1
    fi
    sleep 3
  done
}

read_token() {
  TOKEN="$(sed -n 's/.*PlexOnlineToken="\([^"]*\)".*/\1/p' "$PREFS_XML" 2>/dev/null | head -1 || true)"
}

set_env_file() { # set_env_file <CHAVE> <VALOR> — idempotente, sem duplicar linha
  local k="$1" v="$2"
  touch "$ENV_FILE"
  if grep -q "^${k}=" "$ENV_FILE" 2>/dev/null; then
    sed -i "s|^${k}=.*|${k}=${v}|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$k" "$v" >> "$ENV_FILE"
  fi
}

compose_recreate() {
  # PLEX_COMPOSE aceita tanto um arquivo (docker-compose.yml) quanto a cadeia de
  # -f que o setup ja' monta ("-f a.yml -f b.yml").
  if printf '%s' "$PLEX_COMPOSE" | grep -q ' -f '; then
    docker compose $PLEX_COMPOSE up -d --force-recreate "$PLEX_SERVICE"
  else
    docker compose -f "$PLEX_COMPOSE" up -d --force-recreate "$PLEX_SERVICE"
  fi
}

status() {
  echo "== Status do Plex =="
  IDENTITY="$(fetch_identity)"
  if [ -n "$IDENTITY" ]; then
    echo "  server:  $PLEX_URL responde (claimed=$(xml_attr claimed "$IDENTITY"))"
  else
    echo "  server:  $PLEX_URL nao respondeu"
  fi
  echo "  config:  $PLEX_CONFIG_DIR"
  if [ -f "$PLEX_DB" ]; then
    if ! python3 - "$PLEX_DB" 2>/dev/null <<'PY'
import sqlite3, sys

con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
rows = con.execute(
    "SELECT id, name, section_type FROM library_sections ORDER BY id").fetchall()
if not rows:
    print("  secoes:  nenhuma")
for sid, name, stype in rows:
    loc = con.execute(
        "SELECT root_path FROM section_locations"
        " WHERE library_section_id=? ORDER BY id LIMIT 1", (sid,)).fetchone()
    root = (loc[0] if loc else "") or "-"
    print(f"  secao:   name={name} section_type={stype} root_path={root}")
PY
    then
      echo "  secoes:  nao consegui ler o SQLite"
    fi
  else
    echo "  secoes:  sem SQLite ($PLEX_DB) — Plex ainda nao subiu"
  fi
  read_token
  if [ -n "$TOKEN" ]; then
    echo "  token:   presente no Preferences.xml"
  else
    echo "  token:   ausente no Preferences.xml"
  fi
}

provision() {
  echo "== Provisionando Plex ($PLEX_URL) =="
  if ! wait_for_identity 180; then
    echo "ERRO: $PLEX_URL/identity nao respondeu em 180s." >&2
    echo "  Confira o container e a porta (docker ps --filter name=$PLEX_CONTAINER)." >&2
    exit 1
  fi
  CLAIMED="$(xml_attr claimed "$IDENTITY")"
  MACHINE_ID="$(xml_attr machineIdentifier "$IDENTITY")"
  echo "  server no ar (claimed=${CLAIMED:-?})."

  if [ "$CLAIMED" != "1" ]; then
    if [ -n "$PLEX_CLAIM" ]; then
      export PLEX_CLAIM
      if [ -n "$PLEX_COMPOSE" ]; then
        echo "  aplicando PLEX_CLAIM (recriando o servico $PLEX_SERVICE)..."
        compose_recreate \
          || { echo "ERRO: docker compose falhou ao recriar o Plex." >&2; exit 1; }
      else
        echo "  PLEX_CLAIM definido; PLEX_COMPOSE ausente — esperando o server aplicar."
      fi
      if ! wait_for_claim 120; then
        echo "ERRO: o claim nao foi aplicado em 120s." >&2
        echo "  O token de https://plex.tv/claim expira em ~4 minutos — gere outro e rode:" >&2
        echo "    PLEX_CLAIM=claim-... $0" >&2
        exit 1
      fi
      echo "  claim aplicado."
    else
      echo "  Plex ainda nao claimado."
      echo "  Abra https://plex.tv/claim, cole o token e rode: PLEX_CLAIM=claim-... $0"
      echo "  wizard: $PLEX_URL/web/index.html#!/setup/${MACHINE_ID:-}"
      exit 3
    fi
  fi

  # Biblioteca + prefs: o provisionamento segue mesmo se um deles falhar (o
  # token do passo 5 e' o que destrava o command plex-refresh).
  echo ""
  echo "== Biblioteca ($PLEX_SECTION -> $PLEX_ROOT) =="
  PLEX_CONFIG_DIR="$PLEX_CONFIG_DIR" PLEX_CONTAINER="$PLEX_CONTAINER" \
  PLEX_PORT="$PLEX_PORT" PLEX_SECTION="$PLEX_SECTION" PLEX_ROOT="$PLEX_ROOT" \
  PLEX_LAN_IP="${PLEX_LAN_IP:-}" \
    python3 "$SCRIPT_DIR/plex-library.py" \
    || echo "  AVISO: plex-library.py nao concluiu — rode de novo quando o Plex responder."

  echo ""
  echo "== Prefs de operacao =="
  PLEX_CONFIG_DIR="$PLEX_CONFIG_DIR" PLEX_PORT="$PLEX_PORT" \
    python3 "$SCRIPT_DIR/plex-prefs.py" \
    || echo "  AVISO: plex-prefs.py nao concluiu — rode de novo quando o Plex responder."

  echo ""
  echo "== Token do Plex =="
  read_token
  for _ in $(seq 1 20); do  # ate ~60s
    [ -n "$TOKEN" ] && break
    sleep 3
    read_token
  done
  TOKEN_GRAVADO=0
  if [ -n "$TOKEN" ]; then
    if [ -n "$ENV_FILE" ]; then
      set_env_file PLEX_URL "${PLEX_ENV_URL:-$PLEX_URL}"
      set_env_file PLEX_TOKEN "$TOKEN"
      TOKEN_GRAVADO=1
      echo "PLEX_TOKEN gravado em $ENV_FILE"
    else
      echo "  PlexOnlineToken presente (ENV_FILE nao informado — nada gravado)."
    fi
  else
    echo "  AVISO: sem PlexOnlineToken no Preferences.xml (claim em andamento?)."
  fi

  echo ""
  echo "== Resumo =="
  echo "  claimed: ${CLAIMED:-desconhecido}"
  echo "  secao:   $PLEX_SECTION ($PLEX_ROOT)"
  if [ "$TOKEN_GRAVADO" = "1" ]; then
    echo "  token:   gravado em $ENV_FILE"
  elif [ -n "$TOKEN" ]; then
    echo "  token:   presente no Preferences.xml (nao gravado)"
  else
    echo "  token:   ainda ausente"
  fi
}

MODE=provision
for a in "$@"; do
  case "$a" in
    --status) MODE=status ;;
    --help|-h) usage; exit 0 ;;
    *) echo "opcao desconhecida: $a" >&2; usage >&2; exit 2 ;;
  esac
done

if [ "$MODE" = "status" ]; then
  status
  exit 0
fi

provision
