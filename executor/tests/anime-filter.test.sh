#!/bin/bash
# ============================================================
# anime-filter.test.sh — testes do FILTRO do retrato de progresso (sem framework, sem docker).
#
# Chama `scripts/lib/anime-filter.jq` com a resposta literal de um `torrent-get` e compara os
# hashes que sobram. O caso que originou o teste: `/downloads/anime-alt` NAO e' filho de
# `/downloads/anime`, entao um torrent em anime-alt so' entra quando o diretorio configurado
# e' o anime-alt (ou quando o label casa).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FILTER="$HERE/../scripts/lib/anime-filter.jq"
FAILS=0

torrent() {  # torrent <hash> <name> <labels-json> <dir> <status> <left>
  jq -nc --arg h "$1" --arg n "$2" --argjson l "$3" --arg d "$4" \
        --argjson st "$5" --argjson left "$6" \
    '{id: ($st + 0), hashString: $h, name: $n, labels: $l, downloadDir: $d,
      percentDone: 0.5, rateDownload: 1000000, rateUpload: 1000, eta: 900,
      status: $st, leftUntilDone: $left, totalSize: 1000000000,
      downloadedEver: (1000000000 - $left), uploadRatio: 0.1, error: 0, errorString: ""}'
}

# Quatro torrents, cada um exercitando uma metade do filtro:
#   A  label anime-tracker, /downloads/anime,      baixando    -> entra com o default do fluxo
#   B  label movies,        /downloads/anime-alt,  baixando    -> so' com dir anime-alt
#   C  label anime-tracker, /downloads/anime,      semeando    -> nunca (nada em andamento)
#   D  sem label,           /downloads/anime-alt,  baixando    -> so' com dir anime-alt
FIXTURE=$(jq -nc --argjson a "$(torrent "$(printf 'a%.0s' {1..40})" 'Anime A - 01 [1080p]' '["anime-tracker"]' /downloads/anime 4 600000000)" \
               --argjson b "$(torrent "$(printf 'b%.0s' {1..40})" 'Film B 2020 1080p' '["movies"]' /downloads/anime-alt 4 800000000)" \
               --argjson c "$(torrent "$(printf 'c%.0s' {1..40})" 'Anime C - 07 [1080p]' '["anime-tracker"]' /downloads/anime 6 0)" \
               --argjson d "$(torrent "$(printf 'd%.0s' {1..40})" 'Anime D - 03 [1080p]' '[]' /downloads/anime-alt 4 900000000)" \
          '{result: "success", arguments: {torrents: [$a, $b, $c, $d]}}')

check() {  # check <descrição> <dir> <label> <expected-csv-de-letras>
  local desc="$1" dir="$2" label="$3" want="$4"
  local got
  got=$(printf '%s' "$FIXTURE" \
    | jq -r -c --arg label "$label" --arg dir "$dir" --argjson hashes '[]' -f "$FILTER" \
    | jq -r 'map(.info_hash[0:1]) | sort | join(",")')
  if [ "$got" = "$want" ]; then
    printf 'ok - %s -> [%s]\n' "$desc" "$got"
  else
    printf 'FAIL - %s: esperado [%s], obtido [%s]\n' "$desc" "$want" "$got"
    FAILS=$((FAILS + 1))
  fi
}

check_hashes() {  # check_hashes <descrição> <dir> <label> <hashes-json> <expected-csv-de-letras>
  local desc="$1" dir="$2" label="$3" hashes="$4" want="$5"
  local got
  got=$(printf '%s' "$FIXTURE" \
    | jq -r -c --arg label "$label" --arg dir "$dir" --argjson hashes "$hashes" -f "$FILTER" \
    | jq -r 'map(.info_hash[0:1]) | sort | join(",")')
  if [ "$got" = "$want" ]; then
    printf 'ok - %s -> [%s]\n' "$desc" "$got"
  else
    printf 'FAIL - %s: esperado [%s], obtido [%s]\n' "$desc" "$want" "$got"
    FAILS=$((FAILS + 1))
  fi
}

[ -f "$FILTER" ] || { echo "FAIL - filtro nao encontrado em $FILTER"; exit 1; }

# default do fluxo: label E diretorio do anime. B fica de fora porque anime-alt nao e' filho
# de anime (o bug que o teste guarda: startswith puro devolvia A,B,D).
check "default do fluxo (label + dir do anime)" /downloads/anime anime-tracker "a"
# diretorio alternativo: B e D entram pelo DIR, A entra pelo LABEL.
check "diretorio alternativo" /downloads/anime-alt anime-tracker "a,b,d"
# label sozinho: A casa pelo label, nada de anime-alt no retrato.
check "so' o label (dir vazio desliga o criterio)" "" anime-tracker "a"
# diretorio sozinho: A e' o unico em /downloads/anime.
check "so' o diretorio (label vazio desliga o criterio)" /downloads/anime "" "a"
# os dois vazios: nenhum criterio identifica o anime, entao o retrato sai vazio (o sampler
# trata como idle e nao publica) — desligar os dois NAO vira "manda a fila inteira".
check "os dois vazios: nada e' anime" "" "" ""
# subdiretorio do anime conta como dentro dele.
FIXTURE_SUB=$(jq -nc --argjson a "$(torrent "$(printf 'a%.0s' {1..40})" 'Anime A - 01 [1080p]' '[]' /downloads/anime/S01 4 600000000)" \
                   '{result: "success", arguments: {torrents: [$a]}}')
FIXTURE_BACKUP=$FIXTURE
FIXTURE=$FIXTURE_SUB
check "subdiretorio do anime casa (sem label)" /downloads/anime "" "a"
FIXTURE=$FIXTURE_BACKUP

# Hash da fila do tracker (terceiro criterio): o torrent adotado — add manual, linha de um
# deploy anterior — esta' no diretorio default do cliente e sem label, entao label e dir nao o
# enxergam; so' o hash que a fila publica o identifica. E' o caso medido no anime2 (episodio 6
# baixando em /downloads, labels [], retrato vazio).
FIXTURE_ADOPTED=$(jq -nc --argjson e "$(torrent "$(printf 'e%.0s' {1..40})" 'Anime E - 06 [1080p]' '[]' /downloads 4 300000000)" \
                        '{result: "success", arguments: {torrents: [$e]}}')
FIXTURE_BACKUP=$FIXTURE
FIXTURE=$FIXTURE_ADOPTED
check "torrent adotado sem hash da fila: continua fora" /downloads/anime anime-tracker ""
check_hashes "torrent adotado entra pelo hash da fila" /downloads/anime anime-tracker \
  "[\"$(printf 'e%.0s' {1..40})\"]" "e"
check_hashes "hash que nao casa nao entra" /downloads/anime anime-tracker \
  "[\"$(printf 'f%.0s' {1..40})\"]" ""
FIXTURE=$FIXTURE_BACKUP
# O hash e' criterio A MAIS: nao pode encolher o que label/dir ja' selecionavam.
check_hashes "hash da fila soma ao label/dir" /downloads/anime anime-tracker \
  "[\"$(printf 'b%.0s' {1..40})\"]" "a,b"

if [ "$FAILS" -eq 0 ]; then
  echo "== todos os casos passaram"
else
  echo "== $FAILS caso(s) falharam"
fi
[ "$FAILS" -eq 0 ]
