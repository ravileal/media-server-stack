#!/bin/bash
# ============================================================
# transmission-select-files.sh — command do hub-executor (topic download.files-selected)
#
# Aplica no Transmission a selecao de ARQUIVOS de um torrent pack feita pelo
# usuario na web do anime-tracker. O api so publica a decisao; este command e'
# o unico lugar que fala com o cliente, entao uma requisicao da web nunca fica
# presa num Transmission lento.
#
# Input: EVENT_HUB_EVENT (JSON) com download_id, info_hash e files (array de
#        indices 0-based, crescente) — docs/contracts.md: "download.files-selected".
# APIs por env (nunca fixas no codigo):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth)
# Output: stdout/stderr (o hub guarda em attempts.output). Sem log em file.
#   Os log lines vao para stderr de proposito: o corpo do RPC e lido por
#   command substitution, e um log em stdout entraria no JSON.
#
# Exit codes (o hub retenta com != 0):
#   0  selection applied, or the torrent already had exactly that selection
#   2  invalid event (no event JSON, no info_hash, empty files)
#   1  RPC failure (unreachable, HTTP != 200, Transmission refused the set)
#
# Idempotente: compara o `fileStats` atual com a selecao pedida e sai com 0
# (`already-selected`) quando nada mudaria. Torrent fora do cliente tambem
# sai com 0: nao ha o que selecionar e retentar nao resolve.
#
# Time budget: cada curl e' capado em TRANSMISSION_SELECT_FILES_CURL_TIMEOUT
# (20 s) e o script inteiro re-executa sob `timeout 60`, bem dentro do
# timeout_ms (120 s) do subscriber em scripts/events.json. Nao aumente o
# timeout do subscriber sem aumentar este cap.
# ============================================================
set -euo pipefail

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | transmission-select-files | $*" >&2; }

# ---------- hard cap around the whole script ----------
# The guard var keeps the re-exec from looping: only the outer process wraps.
if [ -z "${TRANSMISSION_SELECT_FILES_UNDER_TIMEOUT:-}" ]; then
  export TRANSMISSION_SELECT_FILES_UNDER_TIMEOUT=1
  if command -v timeout >/dev/null 2>&1; then
    rc=0
    timeout --signal=TERM 60 bash "$0" "$@" || rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      log "hard cap of 60s reached — giving up so the hub can retry"
      exit 1
    fi
    exit "$rc"
  fi
fi

TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"
CURL_TIMEOUT="${TRANSMISSION_SELECT_FILES_CURL_TIMEOUT:-20}"

# ---------- event ----------
EVENT_JSON="${EVENT_HUB_EVENT:-}"
if [ -z "$EVENT_JSON" ]; then
  log "invalid event: EVENT_HUB_EVENT is empty — nothing to select"
  exit 2
fi
if ! printf '%s' "$EVENT_JSON" | jq -e . >/dev/null 2>&1; then
  log "invalid event: EVENT_HUB_EVENT is not valid JSON — nothing to select"
  exit 2
fi

jval() { printf '%s' "$EVENT_JSON" | jq -r "$1 // empty" 2>/dev/null; }

DOWNLOAD_ID=$(jval '.download_id')
INFO_HASH=$(jval '.info_hash')
if [ -z "$INFO_HASH" ]; then
  log "invalid event: no info_hash (download_id=${DOWNLOAD_ID:-?})"
  exit 2
fi
INFO_HASH=$(printf '%s' "$INFO_HASH" | tr 'A-Z' 'a-z')

if ! printf '%s' "$EVENT_JSON" | jq -e '
      .files | type == "array" and length > 0
      and all(.[]; type == "number" and . == floor and . >= 0)
    ' >/dev/null 2>&1; then
  log "invalid event: files must be a non-empty array of file indices (download_id=${DOWNLOAD_ID:-?})"
  exit 2
fi

# ---------- RPC (session-id handshake) ----------
TR_AUTH=()
if [ -n "${TRANSMISSION_USER:-}" ] && [ -n "${TRANSMISSION_PASS:-}" ]; then
  TR_AUTH=(-u "${TRANSMISSION_USER}:${TRANSMISSION_PASS}")
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/transmission-select-files.XXXXXX")
trap 'rm -rf "$WORK_DIR"' EXIT

TR_SID=""
rpc() {  # rpc '<json with method+arguments>' -> response body on stdout
  local body="$1" attempt code
  for attempt in 1 2; do
    code=$(curl -sS --max-time "$CURL_TIMEOUT" \
               -o "$WORK_DIR/body" -D "$WORK_DIR/headers" -w '%{http_code}' \
               ${TR_AUTH[@]+"${TR_AUTH[@]}"} \
               -H "X-Transmission-Session-Id: $TR_SID" \
               -H 'Content-Type: application/json' \
               --data "$body" "$TRANSMISSION_URL" 2>"$WORK_DIR/err") || {
      log "rpc failed: cannot reach $TRANSMISSION_URL ($(tr -d '\n' < "$WORK_DIR/err"))"
      return 1
    }
    if [ "$code" = "409" ]; then
      # Debian ships mawk, which has no IGNORECASE: compare the lowercased field.
      # awk exits on the first hit, so nothing downstream sees SIGPIPE.
      TR_SID=$(awk 'tolower($1) == "x-transmission-session-id:" { print $2; exit }' "$WORK_DIR/headers" \
               | tr -d '\r')
      if [ -z "$TR_SID" ]; then
        log "rpc failed: HTTP 409 without an X-Transmission-Session-Id header"
        return 1
      fi
      log "handshake: got session id on 409, retrying (attempt $((attempt + 1)))"
      continue
    fi
    if [ "$code" != "200" ]; then
      log "rpc failed: HTTP $code from $TRANSMISSION_URL"
      head -c 400 "$WORK_DIR/body" >&2 || true
      echo >&2
      return 1
    fi
    cat "$WORK_DIR/body"
    return 0
  done
  log "rpc failed: still HTTP 409 after the session-id retry"
  return 1
}

# ---------- files of the torrent ----------
files_json=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":[\"id\",\"name\",\"files\",\"fileStats\"]}}") || exit 1
result=$(printf '%s' "$files_json" | jq -r '.result // empty' 2>/dev/null || true)
if [ "$result" != "success" ]; then
  log "rpc failed: torrent-get answered result=$result"
  exit 1
fi

count=$(printf '%s' "$files_json" | jq -r '.arguments.torrents | length' 2>/dev/null || echo 0)
if [ "${count:-0}" -eq 0 ]; then
  log "torrent not in Transmission ($INFO_HASH) — nothing to select (download_id=${DOWNLOAD_ID:-?})"
  exit 0
fi

name=$(printf '%s' "$files_json" | jq -r '.arguments.torrents[0].name // "?"')
total=$(printf '%s' "$files_json" | jq -r '.arguments.torrents[0].files | length')

wanted=$(printf '%s' "$EVENT_JSON" | jq -c --argjson total "$total" \
  '[.files[] | select(. < $total)] | unique')
if [ "$(printf '%s' "$wanted" | jq -r 'length')" -eq 0 ]; then
  log "invalid event: none of the requested indices exist in \"$name\" ($total files, download_id=${DOWNLOAD_ID:-?})"
  exit 2
fi

current=$(printf '%s' "$files_json" | jq -c \
  '[.arguments.torrents[0].fileStats // [] | to_entries[] | select(.value.wanted == true) | .key] | sort | unique')
wanted_sorted=$(printf '%s' "$wanted" | jq -c 'sort')

if [ "$wanted_sorted" = "$current" ]; then
  log "already-selected: \"$name\" ($INFO_HASH) already downloads $(printf '%s' "$wanted" | jq -r 'length') of $total files (download_id=${DOWNLOAD_ID:-?})"
  exit 0
fi

unwanted=$(jq -nc --argjson wanted "$wanted" --argjson total "$total" \
  '[range(0; $total)] - $wanted')
all=$(jq -nc --argjson total "$total" '[range(0; $total)]')

set_body=$(jq -nc --arg hash "$INFO_HASH" \
  --argjson wanted "$wanted" --argjson unwanted "$unwanted" --argjson all "$all" \
  '{"method":"torrent-set","arguments":{
      ids: [$hash],
      "files-wanted": $wanted,
      "files-unwanted": $unwanted,
      "priority-normal": $all
    }}')

set_json=$(rpc "$set_body") || exit 1
set_result=$(printf '%s' "$set_json" | jq -r '.result // empty' 2>/dev/null || true)
if [ "$set_result" != "success" ]; then
  log "rpc failed: torrent-set answered result=$set_result"
  printf '%s' "$set_json" | head -c 400 >&2 || true
  echo >&2
  exit 1
fi

selected=$(printf '%s' "$wanted" | jq -r 'length')
log "selected: $selected of $total files (download_id=${DOWNLOAD_ID:-?}) name=\"$name\""
exit 0
