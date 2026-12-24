#!/bin/bash
# ============================================================
# transmission-select-files.sh — command do hub-executor (topic download.files-selected)
#
# Aplica no Transmission a selecao de ARQUIVOS de um torrent pack feita pelo
# usuario na web do AniDeck. O api so publica a decisao; este command e'
# o unico lugar que fala com o cliente, entao uma requisicao da web nunca fica
# presa num Transmission lento.
#
# Input: EVENT_HUB_EVENT (JSON) com download_id, info_hash e UMA das formas:
#   files:    [3,4,5]  indices 0-based; SUBSTITUI a selecao (modal da fila)
#   episodes: [1,4]    o CONJUNTO ATIVO CHEIO do hash publicado pelo api (S71);
#                      SUBSTITUI a selecao pelos arquivos desses episodios
#        docs/contracts.md: "download.files-selected". As duas juntas (ou
#        nenhuma) -> event invalido, exit 2.
# APIs por env (nunca fixas no codigo):
#   TRANSMISSION_URL  (default http://transmission:9091/transmission/rpc)
#   TRANSMISSION_USER / TRANSMISSION_PASS (vazios = sem auth)
# Output: stdout/stderr (o hub guarda em attempts.output). Sem log em file.
#   Os log lines vao para stderr de proposito: o corpo do RPC e lido por
#   command substitution, e um log em stdout entraria no JSON.
#
# Exit codes (o hub retenta com != 0):
#   0  selection applied, already selected, not live yet, or no file matches
#   2  invalid event (no event JSON, no info_hash, both/neither modes, empty list)
#   1  RPC failure (unreachable, HTTP != 200, Transmission refused the set)
#
# Idempotente: compara o `fileStats` atual com a selecao pedida e sai com 0
# (`already-selected`) quando nada mudaria. Torrent fora do cliente tambem
# sai com 0 (`not-live`): nao ha o que selecionar e retentar nao resolve.
#
# Time budget: cada curl e' capado em TRANSMISSION_SELECT_FILES_CURL_TIMEOUT
# (20 s), espera ate TRANSMISSION_SELECT_FILES_WAIT (60 s) o torrent aparecer
# COM metadados (presente-sem-files ou ausente sondam ate o teto, spec 25), e
# o script inteiro re-executa sob `timeout 100`, bem dentro do timeout_ms
# (120 s) do subscriber em scripts/events.json. O intervalo entre sondagens e'
# TRANSMISSION_SELECT_FILES_POLL_INTERVAL (2 s; override so' de teste).
# ============================================================
set -euo pipefail

# O hub pode entregar um ambiente com PATH reduzido (o runner herda o env do
# container) — sem isto, curl/jq/awk somem e o command "passa" fazendo nada.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | transmission-select-files | $*" >&2; }

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/episode-files.sh
. "$SCRIPT_DIR/lib/episode-files.sh"

# ---------- hard cap around the whole script ----------
# The guard var keeps the re-exec from looping: only the outer process wraps.
if [ -z "${TRANSMISSION_SELECT_FILES_UNDER_TIMEOUT:-}" ]; then
  export TRANSMISSION_SELECT_FILES_UNDER_TIMEOUT=1
  if command -v timeout >/dev/null 2>&1; then
    rc=0
    timeout --signal=TERM 100 bash "$0" "$@" || rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      log "hard cap of 100s reached — giving up so the hub can retry"
      exit 1
    fi
    exit "$rc"
  fi
fi

TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"
CURL_TIMEOUT="${TRANSMISSION_SELECT_FILES_CURL_TIMEOUT:-20}"
WAIT="${TRANSMISSION_SELECT_FILES_WAIT:-60}"
case "$WAIT" in
  ''|*[!0-9]*) WAIT=60 ;;
esac
POLL_INTERVAL="${TRANSMISSION_SELECT_FILES_POLL_INTERVAL:-2}"
if ! [[ "$POLL_INTERVAL" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  POLL_INTERVAL=2
fi
TORRENT_FIELDS='["id","name","metadataPercentComplete","files","fileStats"]'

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

HAS_FILES=false
HAS_EPISODES=false
if printf '%s' "$EVENT_JSON" | jq -e 'has("files")' >/dev/null 2>&1; then HAS_FILES=true; fi
if printf '%s' "$EVENT_JSON" | jq -e 'has("episodes")' >/dev/null 2>&1; then HAS_EPISODES=true; fi

if [ "$HAS_FILES" = "$HAS_EPISODES" ]; then
  log "invalid event: send exactly one of files or episodes (download_id=${DOWNLOAD_ID:-?})"
  exit 2
fi

MODE=files
EPISODES_JSON='[]'
EPISODES_LABEL=''
SEASON=''
if [ "$HAS_EPISODES" = true ]; then
  MODE=episodes
  EPISODES_JSON=$(printf '%s' "$EVENT_JSON" | jq -c '
    (.episodes // [])
    | if type == "array"
      then map(select(type == "number" and . == floor and . >= 0))
      else []
      end
  ' 2>/dev/null || echo '[]')
  EPISODES_LABEL=$(printf '%s' "$EPISODES_JSON" | jq -r 'join(",")')
  SEASON=$(jval '.season')
SEASON_AGNOSTIC=$(jval '.season_agnostic')
  if [ "$(printf '%s' "$EPISODES_JSON" | jq -r 'length')" -eq 0 ]; then
    log "invalid event: episodes must be a non-empty array of episode numbers (download_id=${DOWNLOAD_ID:-?})"
    exit 2
  fi
else
  if ! printf '%s' "$EVENT_JSON" | jq -e '
        .files | type == "array" and length > 0
        and all(.[]; type == "number" and . == floor and . >= 0)
      ' >/dev/null 2>&1; then
    log "invalid event: files must be a non-empty array of file indices (download_id=${DOWNLOAD_ID:-?})"
    exit 2
  fi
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

# ---------- wait for the torrent to be live, with metadata ----------
# The add may have been published seconds ago; a torrent that has not appeared
# yet is not an error (exit 1 would make the hub retry forever). The same holds
# for a torrent that IS present but whose metadata has not landed yet (empty
# file list): keep polling until the same WAIT ceiling instead of giving up
# not-live at once (spec 25). The last seen state picks the not-live wording
# at the ceiling: absent (no torrent entry) vs no-metadata (entry, no files).
deadline=$((SECONDS + WAIT))
live_state=absent
while :; do
  files_json=$(rpc "{\"method\":\"torrent-get\",\"arguments\":{\"ids\":[\"$INFO_HASH\"],\"fields\":$TORRENT_FIELDS}}") || exit 1
  result=$(printf '%s' "$files_json" | jq -r '.result // empty' 2>/dev/null || true)
  if [ "$result" != "success" ]; then
    log "rpc failed: torrent-get answered result=$result"
    exit 1
  fi
  count=$(printf '%s' "$files_json" | jq -r '.arguments.torrents | length' 2>/dev/null || echo 0)
  if [ "${count:-0}" -gt 0 ]; then
    total=$(printf '%s' "$files_json" | jq -r '.arguments.torrents[0].files | length' 2>/dev/null || echo 0)
    if [ "${total:-0}" -gt 0 ]; then
      break
    fi
    live_state=no-metadata
  else
    live_state=absent
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    if [ "$live_state" = "no-metadata" ]; then
      log "not-live: $INFO_HASH — metadata is not available yet (download_id=${DOWNLOAD_ID:-?})"
    else
      log "not-live: $INFO_HASH — torrent is not in Transmission yet (download_id=${DOWNLOAD_ID:-?})"
    fi
    exit 0
  fi
  sleep "$POLL_INTERVAL"
done

name=$(printf '%s' "$files_json" | jq -r '.arguments.torrents[0].name // "?"')
total=$(printf '%s' "$files_json" | jq -r '.arguments.torrents[0].files | length')

current=$(printf '%s' "$files_json" | jq -c \
  '[.arguments.torrents[0].fileStats // [] | to_entries[] | select(.value.wanted == true) | .key] | sort | unique')

if [ "$MODE" = "files" ]; then
  wanted=$(printf '%s' "$EVENT_JSON" | jq -c --argjson total "$total" \
    '[.files[] | select(. < $total)] | unique')
  if [ "$(printf '%s' "$wanted" | jq -r 'length')" -eq 0 ]; then
    log "invalid event: none of the requested indices exist in \"$name\" ($total files, download_id=${DOWNLOAD_ID:-?})"
    exit 2
  fi
  wanted_sorted=$(printf '%s' "$wanted" | jq -c 'sort')
  log_suffix=""
else
  # Replace (S71): `episodes` is the hash full active set published by the api,
  # so the wanted set becomes exactly the files naming it — never a union with
  # whatever the client already wanted (an imported episode's file used to
  # stay wanted forever that way, f708547e).
  names=$(printf '%s' "$files_json" | jq -c '[.arguments.torrents[0].files[]?.name]')
  matched=$(episode_file_indices "$names" "$EPISODES_JSON" "$SEASON" "$SEASON_AGNOSTIC")
  if [ "$(printf '%s' "$matched" | jq -r 'length')" -eq 0 ]; then
    log "no-file: none of $total files names episode(s) $EPISODES_LABEL — nothing to select (download_id=${DOWNLOAD_ID:-?})"
    exit 0
  fi
  wanted=$(printf '%s' "$matched" | jq -c 'unique | sort')
  wanted_sorted=$(printf '%s' "$wanted" | jq -c '.')
  log_suffix=" (episodes $EPISODES_LABEL)"
fi

if [ "$wanted_sorted" = "$current" ]; then
  log "already-selected: \"$name\" ($INFO_HASH) already downloads $(printf '%s' "$wanted" | jq -r 'length') of $total files (download_id=${DOWNLOAD_ID:-?})"
  exit 0
fi

unwanted=$(jq -nc --argjson wanted "$wanted_sorted" --argjson total "$total" \
  '[range(0; $total)] - $wanted')
all=$(jq -nc --argjson total "$total" '[range(0; $total)]')

set_body=$(jq -nc --arg hash "$INFO_HASH" \
  --argjson wanted "$wanted_sorted" --argjson unwanted "$unwanted" --argjson all "$all" \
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

selected=$(printf '%s' "$wanted_sorted" | jq -r 'length')
log "selected: $selected of $total files$log_suffix (download_id=${DOWNLOAD_ID:-?}) name=\"$name\""
exit 0
