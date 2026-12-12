#!/usr/bin/env bash
# pipeline-provision-anime-indexers.test.sh — contrato do transporte de ANIME_INDEXERS
# no pipeline-provision-stack.sh (stage provision), mesmo padrao de ANIME_DB_CLIENT
# e de setup.sh pos-merge 539df2e.
#
# Cadeia provada: pipeline-provision-stack.sh --no-up -> .env do stack -> bloco
# ANIME=1 -> docker-compose.anime.yml (environment do service anideck). Resolucao:
# ambiente > .env anterior > default nyaa,tokyotosho (vazio=unset). Sem validar
# nomes: quem valida contra o registry e' o boot do app; aqui a string so' e'
# transportada, nunca cai silenciosamente para o default.
#
# Casos dinamicos no padrao de scripts/check-anime-indexers.sh: copia do checkout
# em temp, docker stub, provision --no-up (nunca contra o stack vivo), medindo o
# .env ANTES (fixture), DURANTE (stdout do provision) e DEPOIS (arquivo gerado),
# sempre com assercao positiva (o valor certo) e negativa (default/ausencia nao
# vazou). Imprime ok/FAIL por assercao e sai 1 se qualquer uma falhar.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROVISION="$ROOT/executor/scripts/pipeline-provision-stack.sh"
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

# --- estatico: resolucao, default, gravacao, export, nenhuma copia do registry ----
grep_um 'provision: preserva ANIME_INDEXERS do .env anterior (padrao ANIME_DB_CLIENT)' "$PROVISION" \
  'ANIME_INDEXERS=.*s/\^ANIME_INDEXERS=//p'
grep_um 'provision: default nyaa,tokyotosho quando unset/vazio' "$PROVISION" \
  'ANIME_INDEXERS="\$\{ANIME_INDEXERS:-nyaa,tokyotosho\}"'
grep_um 'provision: grava a linha ANIME_INDEXERS no .env do bloco do anime' "$PROVISION" \
  '"ANIME_INDEXERS=\$ANIME_INDEXERS"'
grep_um 'provision: exporta ANIME_INDEXERS' "$PROVISION" \
  '^export .*ANIME_INDEXERS'
grep_um 'provision: nao conhece o registry (validacao so no boot do app)' "$PROVISION" \
  'anidex|animetosho' 0

# --- dinamico: pipeline-provision-stack.sh --no-up em copia temporaria -------------
# run_case <desc> <ANIME> <modo valor|unset|empty> <valor> <prior nenhuma|valor> <esperado valor|AUSENTE>
run_case() {
  local desc="$1" anime="$2" modo="$3" valor="$4" prior="$5" esperado="$6"
  local dir prov_out prov_rc antes depois nlines stdout_esperado

  dir="$(mktemp -d /tmp/opencode/provision-indexers.XXXXXX)"
  cp -a "$ROOT/." "$dir/"
  rm -f "$dir/.env"

  # ANTES: fixture do .env anterior, medida antes de rodar o provision.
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

  # STACK pelo flavor: headless IMPLICA ANIME=1 no provision, entao o caso ANIME=1
  # roda headless e o caso ANIME=0 roda plex (sem media server nao ha ANIME=0).
  local stack=plex
  [ "$anime" = 1 ] && stack=headless

  # DURANTE: o provision gera so' configs (--no-up) na copia temporaria;
  # ANIME_IMAGE de registro pula checkout/clone do anideck.
  if [ "$esperado" = AUSENTE ]; then
    stdout_esperado="$valor"
  else
    stdout_esperado="$esperado"
  fi
  prov_out="$(
    cd "$dir" || exit 99
    case "$modo" in
      unset) unset ANIME_INDEXERS ;;
      empty) ANIME_INDEXERS=''; export ANIME_INDEXERS ;;
      valor) ANIME_INDEXERS="$valor"; export ANIME_INDEXERS ;;
    esac
    PATH="$dir/bin:$PATH" \
      STACK_DIR="$dir" \
      MEDIA_DIR="$dir/animes" DOWNLOAD_DIR="$dir/downloads" \
      STACK="$stack" VPN=none HUB=1 ANIME="$anime" PROXY=0 PTBR_SUBS=0 PLAYER=0 \
      ANIME_IMAGE='ghcr.io/example/anideck-api:local' \
      ANIME_DIR="$dir/anideck-src" \
      DEPLOY_AUTO=0 DEPLOY_REGISTRY_USER='' DEPLOY_REGISTRY_TOKEN='' \
      bash executor/scripts/pipeline-provision-stack.sh --no-up </dev/null 2>&1
  )"
  prov_rc=$?
  if [ "$prov_rc" -ne 0 ]; then
    fail "$desc: provision --no-up (rc=$prov_rc: $(printf '%s' "$prov_out" | tr '\n' ' ' | cut -c1-160))"
    rm -rf "$dir"
    return
  fi
  ok "$desc: provision --no-up (rc=0)"
  if printf '%s\n' "$prov_out" | grep -q "indexers=$stdout_esperado"; then
    ok "$desc: DURANTE stdout resolve indexers=$stdout_esperado"
  else
    fail "$desc: DURANTE stdout sem indexers=$stdout_esperado"
  fi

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
    if grep -q 'ANIME_INDEXERS' "$dir/.env"; then
      fail "$desc: substring ANIME_INDEXERS presente no .env com ANIME=0 (byte-identico violado)"
    else
      ok "$desc: nenhuma substring ANIME_INDEXERS no .env com ANIME=0"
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
    if [ "$esperado" != "$DEFAULT_INDEXERS" ]; then
      if grep -q "^ANIME_INDEXERS=$DEFAULT_INDEXERS\$" "$dir/.env"; then
        fail "$desc: default nao configurado vazou para a linha ANIME_INDEXERS"
      else
        ok "$desc: default nao configurado nao vazou"
      fi
    fi
  fi

  # Perna final da cadeia com docker real, quando disponivel: o compose renderizado
  # do service anideck carrega o valor configurado (nao o default) no environment.
  if [ "$anime" = 1 ] && [ "$esperado" != AUSENTE ] && [ "$esperado" != "$DEFAULT_INDEXERS" ]; then
    if command -v docker >/dev/null 2>&1; then
      local cfg_out cfg_rc
      cfg_out="$(
        cd "$dir" || exit 99
        unset ANIME_INDEXERS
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
