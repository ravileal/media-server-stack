#!/bin/bash
# ============================================================
# episode-files.sh — regra de matching de arquivo -> episódio, em um só lugar.
#
# Função pura (jq, sem RPC) usada por transmission-add e
# transmission-select-files. Espelha `fileNamesEpisode` de
# apps/api/src/scoring/scoring.preview.ts (anime-tracker): copie a semântica,
# não invente outra.
#
# Uso:
#   episode_file_indices <files-json-array> <episodes-json-array> [season]
#     files:    ["dir/Nome - S01E03.mkv", …]   (índices = posição no array)
#     episodes: [3] ou [3,4]
#     season:   número quando o event traz `season`; vazio = sem contexto
#   stdout: JSON array ordenado de índices; exit 0 mesmo quando vazio.
#
# O matching roda sobre o basename de cada caminho (o nome do arquivo, apos
# o ultimo `/`), nunca sobre o caminho completo: um numero na pasta do pack
# ("001 ~ 167", "Season 01") nao pode casar como episodio de todos os arquivos.
#
# Regras (nesta ordem, a primeira que casa decide):
#   1. S<dd>E<ee>  (\bS(\d+)E0*<n>(?![0-9]), case-insensitive). Com `season`,
#      o S tem de ser igual; sem `season`, qualquer temporada casa.
#   2. E<ee> isolado ((^|[^A-Za-z0-9])E0*<n>(?![0-9]), case-insensitive).
#   3. " - <nn>"   (\s-\s0*<n>(?![0-9])).
#   4. ".NNN."     ((?<=\.)(\d{3})(?=\.), valor > 0; season-agnostico).
#      Token de exatamente 3 digitos delimitado por pontos dos dois lados;
#      descarta 000. Todos os tokens `.NNN.` do basename sao considerados
#      (qualquer um igual ao episodio casa). A ordem das regras decide o
#      primeiro tipo de marcador, nao o primeiro token.
# Nunca um número solto: 1080p, x265, [E2E0001], CRC e S01E13 não podem casar
# com o episódio 1 nem com 13 por acidente; .05., .0005., .1080p., .2024.
# e .000. também ficam fora.
#
# Quando mais de um arquivo casa o mesmo episódio (batch que repete o número em
# várias pastas), TODOS entram na seleção e a função loga
# `ambiguous: <k> files name episode <n>` em stderr (usa a função `log` do
# caller quando ela existe).
# ============================================================

episode_file_indices() {
  local files="${1:-[]}"
  local episodes="${2:-[]}"
  local season="${3:-}"
  local season_agnostic="${4:-}"
  local result

  # jq puro: monta os índices por episódio e as ambiguidades numa passada.
  if ! result=$(printf '%s' "$files" | jq -c \
        --argjson episodes "$episodes" \
        --arg season "$season" \
        --arg season_agnostic "$season_agnostic" '
      def basename: (split("/") | last);
      def season_labels:
        [ .[] | basename | [match("\\bS(\\d+)E\\d+"; "ig") | .captures[0].string | tonumber] | .[] ] | unique;
      def allow_agnostic($files):
        (($season_agnostic | ascii_downcase) == "1" or ($season_agnostic | ascii_downcase) == "true" or ($season_agnostic | ascii_downcase) == "yes")
        and (($files | season_labels | length) <= 1);

      ($episodes | if type == "array" then . else [] end) as $eps
      | . as $files
      | allow_agnostic($files) as $agnostic
      | def matches($name; $ep):
        ($ep | tostring) as $n
        | ($name | basename) as $base
        | ([ $base | match("\\bS(\\d+)E0*" + $n + "(?![0-9])"; "i") ] | first) as $m
        | if $m != null then
            if (($season | length) > 0 and ($agnostic | not))
            then (($m.captures[0].string | tonumber) == ($season | tonumber))
            else true
            end
          else
            ($base | test("(^|[^A-Za-z0-9])E0*" + $n + "(?![0-9])"; "i"))
            or ($base | test("\\s-\\s0*" + $n + "(?![0-9])"))
            or ([ $base | match("(?<=\\.)(\\d{3})(?=\\.)"; "g")
                  | .captures[0].string | tonumber | select(. > 0) ]
                | any(.[]; . == ($n | tonumber)))
          end;

      [ range(0; ($eps | length)) as $i
          | [ range(0; ($files | length)) as $idx
              | select(matches($files[$idx]; $eps[$i]))
              | $idx ]
        ] as $perEpisode
      | {
          indices: ($perEpisode | add // [] | unique | sort),
          ambiguous: [
            range(0; ($eps | length)) as $i
            | select(($perEpisode[$i] | length) > 1)
            | {episode: $eps[$i], count: ($perEpisode[$i] | length)}
          ]
        }
    ' 2>/dev/null); then
    # Entrada malformada não derruba o command: sem match é uma resposta válida.
    printf '[]\n'
    return 0
  fi

  local episode count
  while IFS=$'\t' read -r episode count; do
    [ -n "$episode" ] || continue
    if declare -F log >/dev/null 2>&1; then
      log "ambiguous: $count files name episode $episode"
    else
      printf 'ambiguous: %s files name episode %s\n' "$count" "$episode" >&2
    fi
  done < <(printf '%s' "$result" | jq -r '.ambiguous[] | "\(.episode)\t\(.count)"')

  printf '%s' "$result" | jq -c '.indices'
}
