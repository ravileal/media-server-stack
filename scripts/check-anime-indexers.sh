#!/usr/bin/env bash
# check-anime-indexers.sh — contrato da env ANIME_INDEXERS no setup (frente anideck-indexers).
#
# Cadeia provada: setup.sh -> .env do stack -> docker-compose.anime.yml (environment do
# service anideck) -> env ANIME_INDEXERS do container, que a config do app le.
# ANIME_INDEXERS e' lista separada por virgula de nomes exatamente como no registry do
# AniDeck; o default nyaa,tokyotosho preserva o comportamento atual. A validacao dos
# nomes (desconhecido/research-only) mora no boot do app — aqui o setup so transporta,
# preserva do .env anterior quando unset (padrao ANIME_DB_CLIENT) e aplica o default.
#
# Casos dinamicos no padrao de check-external-ffmpeg.sh: copia do checkout em temp,
# docker stub, setup.sh --yes --no-up (nunca contra o stack vivo), medindo o .env
# ANTES (fixture), DURANTE (execucao do setup) e DEPOIS (arquivo gerado), sempre com
# assercao positiva (o valor certo) e negativa (o default/ausente nao vazou).
# Imprime ok/FAIL por assercao e sai 1 se qualquer uma falhar.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SETUP="$ROOT/setup.sh"
COMPOSE="$ROOT/docker-compose.anime.yml"
DEFAULT_INDEXERS='nyaa,tokyotosho'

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

# --- estatico: as tres pernas da cadeia + nenhuma copia do registry no setup ----
grep_um 'compose: anideck recebe ANIME_INDEXERS com o default atual' "$COMPOSE" \
  'ANIME_INDEXERS: \$\{ANIME_INDEXERS:-nyaa,tokyotosho\}'
grep_um 'setup.sh: preserva ANIME_INDEXERS do .env anterior (padrao ANIME_DB_CLIENT)' "$SETUP" \
  'ANIME_INDEXERS=.*s/\^ANIME_INDEXERS=//p'
grep_um 'setup.sh: default nyaa,tokyotosho quando unset/vazio' "$SETUP" \
  'ANIME_INDEXERS="\$\{ANIME_INDEXERS:-nyaa,tokyotosho\}"'
grep_um 'setup.sh: grava a linha ANIME_INDEXERS no .env do bloco do anime' "$SETUP" \
  '"ANIME_INDEXERS=\$ANIME_INDEXERS"'
grep_um 'setup.sh: nao conhece o registry (validacao so no boot do app)' "$SETUP" \
  'anidex|animetosho' 0

# --- dinamico: setup.sh --yes --no-up em copia temporaria ------------------------
# run_case <desc> <ANIME> <modo valor|unset|empty> <valor> <prior nenhuma|valor> <esperado valor|AUSENTE>
run_case() {
  local desc="$1" anime="$2" modo="$3" valor="$4" prior="$5" esperado="$6"
  local dir setup_out setup_rc antes depois nlines

  dir="$(mktemp -d /tmp/opencode/anime-indexers.XXXXXX)"
  cp -a "$ROOT/." "$dir/"

  # ANTES: fixture do .env anterior, medida antes de rodar o setup.
  if [ "$prior" != nenhuma ]; then
    printf '%s\n' "ANIME_INDEXERS=$prior" > "$dir/.env"
  fi
  antes="$(sed -n 's/^ANIME_INDEXERS=//p' "$dir/.env" 2>/dev/null | head -1)"
  if [ "$prior" != nenhuma ] && [ "$antes" != "$prior" ]; then
    fail "$desc: fixture ANTES errada (esperado $prior, lido ${antes:-<ausente>})"
  fi

  mkdir -p "$dir/bin"
  printf '%s\n' '#!/bin/sh' 'exit 0' > "$dir/bin/docker"
  chmod +x "$dir/bin/docker"

  # STACK pelo flavor: headless IMPLICA ANIME=1 no setup (setup.sh:225), entao o caso
  # ANIME=1 roda headless e o caso ANIME=0 roda plex (sem media server nao ha ANIME=0).
  local stack=plex
  [ "$anime" = 1 ] && stack=headless

  # DURANTE: o setup roda (copia em temp; ANIME_IMAGE de registro pula checkout/clone).
  setup_out="$(
    cd "$dir" || exit 99
    case "$modo" in
      unset) unset ANIME_INDEXERS ;;
      empty) ANIME_INDEXERS=''; export ANIME_INDEXERS ;;
      valor) ANIME_INDEXERS="$valor"; export ANIME_INDEXERS ;;
    esac
    PATH="$dir/bin:$PATH" \
      MEDIA_DIR="$dir/animes" DOWNLOAD_DIR="$dir/downloads" \
      STACK="$stack" VPN=none HUB=1 ANIME="$anime" PROXY=0 PTBR_SUBS=0 PLAYER=0 \
      ANIME_IMAGE='ghcr.io/example/anideck-api:local' \
      DEPLOY_AUTO=0 DEPLOY_REGISTRY_USER='' DEPLOY_REGISTRY_TOKEN='' \
      ./setup.sh --yes --no-up 2>&1
  )"
  setup_rc=$?
  if [ "$setup_rc" -ne 0 ]; then
    fail "$desc: setup --yes --no-up (rc=$setup_rc: $(printf '%s' "$setup_out" | tr '\n' ' ' | cut -c1-160))"
    rm -rf "$dir"
    return
  fi
  ok "$desc: setup --yes --no-up (rc=0)"

  # DEPOIS: o .env gerado, com assercao positiva e negativa.
  depois="$(sed -n 's/^ANIME_INDEXERS=//p' "$dir/.env" 2>/dev/null | head -1)"
  nlines="$(grep -c '^ANIME_INDEXERS=' "$dir/.env" 2>/dev/null || true)"
  if [ "$esperado" = AUSENTE ]; then
    if [ "$nlines" = 0 ]; then
      ok "$desc: ANIME_INDEXERS ausente do .env gerado (antes: ${antes:-nenhum})"
    else
      fail "$desc: ANIME_INDEXERS vazou para o .env com ANIME=0 (valor: $depois)"
    fi
    if grep -q '^ANIME=0$' "$dir/.env"; then
      ok "$desc: .env gerado marca ANIME=0"
    else
      fail "$desc: .env gerado sem ANIME=0"
    fi
  else
    if [ "$depois" = "$esperado" ]; then
      ok "$desc: .env ANIME_INDEXERS=$esperado (antes: ${antes:-nenhum})"
    else
      fail "$desc: esperado ANIME_INDEXERS=$esperado, gerado ${depois:-<ausente>} (antes: ${antes:-nenhum})"
    fi
    if [ "$nlines" = 1 ]; then
      ok "$desc: exatamente uma linha ANIME_INDEXERS no .env gerado"
    else
      fail "$desc: $nlines linhas ANIME_INDEXERS no .env gerado (esperado 1)"
    fi
  fi

  # Perna final da cadeia com docker real, quando disponivel: o compose renderizado
  # do service anideck carrega o valor configurado (nao o default) no environment.
  if [ "$anime" = 1 ] && [ "$esperado" != AUSENTE ] && [ "$esperado" != "$DEFAULT_INDEXERS" ]; then
    if command -v docker >/dev/null 2>&1; then
      local cfg_out cfg_rc
      cfg_out="$(
        cd "$dir" || exit 99
        set -a
        . ./.env
        set +a
        /usr/bin/docker compose config 2>&1
      )"
      cfg_rc=$?
      if [ "$cfg_rc" -eq 0 ] \
        && printf '%s\n' "$cfg_out" | grep -q "ANIME_INDEXERS: $esperado"; then
        ok "$desc: docker compose config renderiza ANIME_INDEXERS=$esperado no anideck"
      else
        fail "$desc: compose config sem ANIME_INDEXERS=$esperado no anideck (rc=$cfg_rc)"
      fi
      if printf '%s\n' "$cfg_out" | grep -q "ANIME_INDEXERS: $DEFAULT_INDEXERS"; then
        fail "$desc: compose config vazou o default $DEFAULT_INDEXERS"
      else
        ok "$desc: compose config sem o default nao configurado"
      fi
    else
      printf 'skip - %s: docker indisponivel, compose config nao exercitado\n' "$desc"
    fi
  fi

  rm -rf "$dir"
}

run_case 'explicito ANIME=1' 1 valor tokyotosho nenhuma tokyotosho
run_case 'default ANIME=1 sem .env anterior' 1 unset '' nenhuma "$DEFAULT_INDEXERS"
run_case 'preserva .env anterior ANIME=1' 1 unset '' nyaa nyaa
run_case 'vazio como unset preserva ANIME=1' 1 empty '' tokyotosho tokyotosho
run_case 'ANIME=0 nao grava linha' 0 valor tokyotosho nenhuma AUSENTE

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
