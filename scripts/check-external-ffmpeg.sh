#!/usr/bin/env bash
# check-external-ffmpeg.sh — contrato estático da Task 1 (ffmpeg externo).
#
# Roda em qualquer checkout, sem Docker: valida que a imagem tools busca os
# binários no BUILD (não no boot), que o compose publica o volume `ffmpeg-bin`
# com mount somente-leitura nos consumers e que o setup.sh gera as variáveis
# de ambiente no .env e inclui o overlay no COMPOSE_FILE.
#
# Imprime ok/FAIL por asserção e sai 1 se qualquer uma falhar.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKERFILE="$ROOT/ffmpeg-tools/Dockerfile"
COMPOSE="$ROOT/docker-compose.ffmpeg.yml"
SETUP="$ROOT/setup.sh"

CHECKS=0
FAILS=0
ok() {
  CHECKS=$((CHECKS + 1))
  printf 'ok - %s\n' "$1"
}
fail() {
  CHECKS=$((CHECKS + 1))
  FAILS=$((FAILS + 1))
  printf 'FAIL - %s\n' "$1"
}

# grep_um <desc> <arquivo> <regex> [quantidade]
grep_um() {
  local desc="$1" file="$2" regex="$3" wanted="${4:-1}" n
  if [ ! -f "$file" ]; then
    fail "$desc (arquivo ausente: $file)"
    return
  fi
  n="$(grep -Ec "$regex" "$file" || true)"
  if [ "$n" -eq "$wanted" ]; then
    ok "$desc"
  else
    fail "$desc (encontrado $n, esperado $wanted)"
  fi
}

# --- imagem tools: download no build, runtime mínimo ------------------------
grep_um 'Dockerfile: estágio fetch' "$DOCKERFILE" '^FROM alpine:3\.20 AS fetch$'
grep_um 'Dockerfile: ARG FFMPEG_URL HTTPS' "$DOCKERFILE" \
  '^ARG FFMPEG_URL=https://johnvansickle\.com/ffmpeg/releases/ffmpeg-release-amd64-static\.tar\.xz$'
grep_um 'Dockerfile: curl usa FFMPEG_URL no build' "$DOCKERFILE" \
  'curl .*\$FFMPEG_URL'
grep_um 'Dockerfile: tar extrai para /out' "$DOCKERFILE" \
  'tar -xJf .* -C /out'
grep_um 'Dockerfile: runtime final alpine:3.20' "$DOCKERFILE" '^FROM alpine:3\.20$'
grep_um 'Dockerfile: COPY --from=fetch /out/ /opt/tools/' "$DOCKERFILE" \
  '^COPY --from=fetch /out/ /opt/tools/$'

# --- compose: produtor once-shot + consumers read-only ----------------------
grep_um 'compose: serviço ffmpeg-tools' "$COMPOSE" '^  ffmpeg-tools:$'
grep_um 'compose: entrypoint copia /opt/tools/* para /opt/ffmpeg/' "$COMPOSE" \
  'cp /opt/tools/\* /opt/ffmpeg/'
grep_um 'compose: volume nomeado ffmpeg-bin' "$COMPOSE" '^  ffmpeg-bin:$'
grep_um 'compose: tools escreve em /opt/ffmpeg (sem :ro)' "$COMPOSE" \
  '^[[:space:]]*- ffmpeg-bin:/opt/ffmpeg$'
grep_um 'compose: consumers montam /opt/ffmpeg:ro (player + translator)' "$COMPOSE" \
  '^[[:space:]]*- ffmpeg-bin:/opt/ffmpeg:ro$' 2
grep_um 'compose: depends_on com service_completed_successfully (player + translator)' \
  "$COMPOSE" 'condition: service_completed_successfully' 2

# --- setup.sh: overlay no COMPOSE_FILE + env no .env gerado -----------------
grep_um 'setup.sh: overlay docker-compose.ffmpeg.yml' "$SETUP" \
  'docker-compose\.ffmpeg\.yml'
# contexto imediato da linha do overlay: tem que ser condicionado aos DOIS consumers
overlay_ctx="$({ [ -f "$SETUP" ] && grep -B4 -A2 'docker-compose\.ffmpeg\.yml' "$SETUP"; } || true)"
if printf '%s\n' "$overlay_ctx" | grep -q 'PTBR_SUBS' \
   && printf '%s\n' "$overlay_ctx" | grep -q 'PLAYER'; then
  ok 'setup.sh: overlay condicionado a PTBR_SUBS ou PLAYER'
else
  fail 'setup.sh: overlay condicionado a PTBR_SUBS ou PLAYER'
fi
grep_um 'compose: player do ffmpeg so com profile ffmpeg-player' "$COMPOSE" \
  '^[[:space:]]*profiles: \[ffmpeg-player\]$'
grep_um 'setup.sh: profile ffmpeg-player ligado com PLAYER=1' "$SETUP" \
  'ffmpeg-player' 2
grep_um 'setup.sh: COMPOSE_PROFILES no .env gerado' "$SETUP" \
  '^COMPOSE_PROFILES=\$COMPOSE_PROFILES$'
if [ -f "$SETUP" ]; then
  if bash -n "$SETUP"; then
    ok 'setup.sh: sintaxe válida (bash -n)'
  else
    fail 'setup.sh: sintaxe inválida (bash -n)'
  fi
else
  fail 'setup.sh: sintaxe (arquivo ausente)'
fi
grep_um 'setup.sh: FFMPEG_BIN no .env gerado' "$SETUP" \
  '^FFMPEG_BIN=/opt/ffmpeg/ffmpeg$'
grep_um 'setup.sh: FFPROBE_BIN no .env gerado' "$SETUP" \
  '^FFPROBE_BIN=/opt/ffmpeg/ffprobe$'

# --- regressão: o overlay nao pode declarar `player` sem imagem --------------
# PTBR_SUBS=1/PLAYER=0 e' um deploy valido (translator sem player). Antes do fix o
# overlay declarava `player` sem image/build e o compose recusava o projeto.
compose_config_check() { # compose_config_check <desc> <rc esperado> <COMPOSE_PROFILES> <files...>
  local desc="$1" expected="$2" profiles="$3"
  shift 3
  local out rc
  if ! command -v docker >/dev/null 2>&1; then
    fail "$desc (docker indisponivel)"
    return
  fi
  # NAO usar `env`: neste host /home/ravi/.local/bin/env e' um wrapper que engole os
  # argumentos e sai 0 — o compose nunca roda e o teste passaria por acidente.
  if out="$(
    cd "$ROOT"
    MEDIA_DIR=/tmp/opencode/ff-media DOWNLOAD_DIR=/tmp/opencode/ff-downloads \
      NAME_PREFIX='' FFMPEG_BIN=/opt/ffmpeg/ffmpeg FFPROBE_BIN=/opt/ffmpeg/ffprobe \
      PLAYER_IMAGE=ghcr.io/ravileal/liveplay PLAYER_VERSION=v0.6.3 \
      COMPOSE_PROFILES="$profiles" \
      docker compose --env-file /dev/null "$@" config --quiet 2>&1
  )"; then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -eq "$expected" ]; then
    ok "$desc (rc=$rc)"
  else
    fail "$desc (rc=$rc, esperado $expected: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160))"
  fi
}

compose_config_check 'compose: translator-only (PTBR_SUBS=1, PLAYER=0) valido' 0 '' \
  -f docker-compose.yml -f docker-compose.translator.yml -f docker-compose.ffmpeg.yml
compose_config_check 'compose: player junto (PTBR_SUBS=1, PLAYER=1) valido' 0 ffmpeg-player \
  -f docker-compose.yml -f docker-compose.translator.yml -f docker-compose.ffmpeg.yml \
  -f docker-compose.player.yml

# presenca/ausencia: sem profile o player NAO entra no projeto; com profile ele entra com imagem
compose_profile_state() { # compose_profile_state <desc> <profile> <espera player: sim|nao> <files...>
  local desc="$1" profile="$2" want="$3"
  shift 3
  local json got
  if ! command -v docker >/dev/null 2>&1; then
    fail "$desc (docker indisponivel)"
    return
  fi
  json="$(
    cd "$ROOT"
    MEDIA_DIR=/tmp/opencode/ff-media DOWNLOAD_DIR=/tmp/opencode/ff-downloads \
      NAME_PREFIX='' FFMPEG_BIN=/opt/ffmpeg/ffmpeg FFPROBE_BIN=/opt/ffmpeg/ffprobe \
      PLAYER_IMAGE=ghcr.io/ravileal/liveplay PLAYER_VERSION=v0.6.3 \
      COMPOSE_PROFILES="$profile" \
      docker compose --env-file /dev/null "$@" config --format json 2>/dev/null
  )"
  got="$(printf '%s' "$json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("erro-json"); raise SystemExit(0)
p = d["services"].get("player")
if p is None:
    print("ausente")
else:
    print("presente" if p.get("image") else "sem-imagem")
' 2>/dev/null || true)"
  if [ "$got" = "$want" ]; then
    ok "$desc (player=$got)"
  else
    fail "$desc (player=$got, esperado $want)"
  fi
}

compose_profile_state 'compose: PLAYER=0 nao declara player ativo' '' ausente \
  -f docker-compose.yml -f docker-compose.translator.yml -f docker-compose.ffmpeg.yml
compose_profile_state 'compose: PLAYER=1 declara player com imagem' ffmpeg-player presente \
  -f docker-compose.yml -f docker-compose.translator.yml -f docker-compose.ffmpeg.yml \
  -f docker-compose.player.yml

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
