#!/bin/bash
# ============================================================
# episode-files.test.sh — testes da regra de matching (sem framework).
#
# O repo não tem runner: monta fixtures de nomes reais, chama
# `episode_file_indices` e compara com o esperado, imprimindo ok/FAIL por caso
# e saindo 1 no primeiro erro.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../scripts/lib/episode-files.sh
. "$HERE/../scripts/lib/episode-files.sh"

FAILS=0

check() {  # check <descrição> <files-json> <episodes-json> <season> <expected-json> [season_agnostic]
  local desc="$1" files="$2" episodes="$3" season="$4" expected="$5" season_agnostic="${6:-}"
  if [ "$#" -eq 6 ]; then
    # 5th is season_agnostic, 6th is expected
    season_agnostic="$5"
    expected="$6"
  fi
  local actual
  actual=$(episode_file_indices "$files" "$episodes" "$season" "$season_agnostic")
  if [ "$actual" = "$expected" ]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'FAIL - %s: esperado %s, obtido %s\n' "$desc" "$expected" "$actual"
    FAILS=$((FAILS + 1))
    exit 1
  fi
}

# 13 nomes reais de um pack S01E01..S01E13 (índice do E03 = 2).
YAGATE=$(jq -nc '[
  "[BD_Subs] Yagate Kimi ni Naru - S01E01 (BD 1080p x265 FLAC) [A1CDD3C3].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E02 (BD 1080p x265 FLAC) [B2D4E4D4].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E03 (BD 1080p x265 FLAC) [C3E5F5E5].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E04 (BD 1080p x265 FLAC) [D4F6A6F6].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E05 (BD 1080p x265 FLAC) [E5A7B7A7].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E06 (BD 1080p x265 FLAC) [F6B8C8B8].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E07 (BD 1080p x265 FLAC) [A7C9D9C9].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E08 (BD 1080p x265 FLAC) [B8DAEADA].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E09 (BD 1080p x265 FLAC) [C9EBFBEB].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E10 (BD 1080p x265 FLAC) [DAFCACFC].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E11 (BD 1080p x265 FLAC) [EBDADBDD].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E12 (BD 1080p x265 FLAC) [FCBEACEE].mkv",
  "[BD_Subs] Yagate Kimi ni Naru - S01E13 (BD 1080p x265 FLAC) [ADCFBDFF].mkv"
]')

check "S01E03 do pack Yagate, season 1" \
  "$YAGATE" '[3]' '1' '[2]'

check "S01E03 do pack Yagate, season 2 (S01 nao casa)" \
  "$YAGATE" '[3]' '2' '[]'

check "HorribleSubs - 04 (regra - nn)" \
  '["[HorribleSubs] Yagate Kimi ni Naru - 04 [1080p].mkv"]' '[4]' '' '[0]'

check "BOCCHI S01E07" \
  '["BOCCHI THE ROCK S01E07 MULTi 1080p BluRay x265 E-AC-3 -Tsundere-Raws (CUSTOM).mkv"]' '[7]' '' '[0]'

check "S01E13 nao casa com o episodio 1" \
  '["[BD_Subs] Yagate Kimi ni Naru - S01E13 (BD 1080p x265 FLAC) [ADCFBDFF].mkv"]' '[1]' '' '[]'

check "CRC [E2E0001] nao casa com o episodio 1" \
  '["[SubsPlease] Show [E2E0001].mkv"]' '[1]' '' '[]'

check "1080p nao casa com o episodio 80" \
  '["[SubsPlease] Show - 1080p.mkv"]' '[80]' '' '[]'

check "dois arquivos - 05 em pastas diferentes entram os dois" \
  '[
    "Pack/Disc1/Show - 01 [1080p].mkv",
    "Pack/Disc1/Show - 02 [1080p].mkv",
    "Pack/Disc1/Show - 05 [1080p].mkv",
    "Pack/Disc2/Show - 03 [1080p].mkv",
    "Pack/Disc2/Show - 04 [1080p].mkv",
    "Pack/Disc2/Show - 06 [1080p].mkv",
    "Pack/Disc2/Show - 07 [1080p].mkv",
    "Pack/Disc2/Show - 05 [1080p].mkv"
  ]' '[5]' '' '[2,7]'

check "nenhum arquivo -> [] e exit 0" \
  '[]' '[1]' '' '[]'

# Nomes REAIS do pack que baixou inteiro (Vanilla / Bloom Into You, 15 files:
# 2 extras + S01E01..S01E13). Os extras vem PRIMEIRO no torrent de proposito:
# se o matcher aceitasse o CRC ou o "OP/ED" como episodio, o indice errado seria
# justamente o 0/1 e a selecao baixaria extra em vez do episodio.
BLOOM=$(jq -nc '[
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/Extras/[Vanilla] Bloom Into You (2018) - Creditless ED (BD 1080p HEVC FLAC) [01722B09].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/Extras/[Vanilla] Bloom Into You (2018) - Creditless OP (BD 1080p HEVC FLAC) [7D645D4B].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E01 - (BD 1080p HEVC FLAC) [Dual-Audio] [E767FFBE].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E02 - (BD 1080p HEVC FLAC) [Dual-Audio] [3ECF1EBB].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E03 - (BD 1080p HEVC FLAC) [Dual-Audio] [2AE0D056].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E04 - (BD 1080p HEVC FLAC) [Dual-Audio] [F53BBCE7].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E05 - (BD 1080p HEVC FLAC) [Dual-Audio] [F653F69F].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E06 - (BD 1080p HEVC FLAC) [Dual-Audio] [92557FFD].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E07 - (BD 1080p HEVC FLAC) [Dual-Audio] [D00788C1].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E08 - (BD 1080p HEVC FLAC) [Dual-Audio] [BA1DFC25].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E09 - (BD 1080p HEVC FLAC) [Dual-Audio] [E457BDAB].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E10 - (BD 1080p HEVC FLAC) [Dual-Audio] [563E722B].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E11 - (BD 1080p HEVC FLAC) [Dual-Audio] [3908FA5A].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E12 - (BD 1080p HEVC FLAC) [Dual-Audio] [B03583B3].mkv",
  "Bloom Into You (2018) (BD 1080p HEVC FLAC) [Dual-Audio] [Vanilla]/[Vanilla] Bloom Into You (2018) - S01E13 - (BD 1080p HEVC FLAC) [Dual-Audio] [45416AD0].mkv"
]')

check "S01E01 do pack Bloom Into You (15 files, extras na frente) -> so o indice 2" \
  "$BLOOM" '[1]' '1' '[2]'

check "S01E13 do pack Bloom Into You -> indice 14" \
  "$BLOOM" '[13]' '1' '[14]'

check "extras do pack (Creditless OP/ED) nunca casam com o episodio 1" \
  "$(printf '%s' "$BLOOM" | jq -c '.[0:2]')" '[1]' '1' '[]'

check "episodio 1 e 2 do mesmo pack nao casam com o 11 nem com o 12" \
  "$BLOOM" '[1,2]' '1' '[2,3]'

# Spec 22 (M1-M3): o matching roda sobre o basename, nao sobre o caminho —
# o numero da pasta do pack ("001 ~ 167", "Season 01") nao pode vazar
# para todos os arquivos dentro dela.
PACK=$(jq -nc '[
  "[Erai-raws] InuYasha - 001 ~ 167 [1080p]/[Erai-raws] InuYasha - 001 [x].mkv",
  "[Erai-raws] InuYasha - 001 ~ 167 [1080p]/[Erai-raws] InuYasha - 002 [x].mkv",
  "[Erai-raws] InuYasha - 001 ~ 167 [1080p]/[Erai-raws] InuYasha - 003 [x].mkv"
]')

check "M1 pasta do pack 001 ~ 167 nao casa o ep. 1 para todos -> so [0]" \
  "$PACK" '[1]' '' '[0]'

# M1 (asseveracao negativa): sem linha `ambiguous` para o ep. 1 no pack.
ERR_FILE=$(mktemp "${TMPDIR:-/tmp}/episode-files-test.XXXXXX")
M1_ACTUAL=$(episode_file_indices "$PACK" '[1]' '' 2>"$ERR_FILE")
M1_STDERR=$(cat "$ERR_FILE")
rm -f "$ERR_FILE"
if [ "$M1_ACTUAL" = '[0]' ] && ! printf '%s' "$M1_STDERR" | grep -q 'ambiguous'; then
  printf 'ok - %s\n' "M1 pack: sem linha ambiguous para o ep. 1"
else
  printf 'FAIL - %s: esperado [0] sem ambiguous, obtido %s (stderr: %s)\n' \
    "M1 pack: sem linha ambiguous para o ep. 1" "$M1_ACTUAL" "$M1_STDERR"
  FAILS=$((FAILS + 1))
  exit 1
fi

check "M2 pasta do pack 001 ~ 167: ep. 2 -> [1]" \
  "$PACK" '[2]' '' '[1]'

check "M2 pasta do pack 001 ~ 167: eps. 1 e 3 -> [0,2]" \
  "$PACK" '[1,3]' '' '[0,2]'

SEASON_FOLDER='["Series (Season 01)/Series - S02E01.mkv", "Series (Season 01)/Series - S01E01.mkv"]'

check "M3 season 2 com pasta Season 01: o S02E01 da pasta nao vaza -> [0]" \
  "$SEASON_FOLDER" '[1]' '2' '[0]'

check "M3 season 1 com pasta Season 01: so o S01E01 do arquivo -> [1]" \
  "$SEASON_FOLDER" '[1]' '1' '[1]'

check "M3 sem season: os dois SxxE01 casam (semantica atual) -> [0,1]" \
  "$SEASON_FOLDER" '[1]' '' '[0,1]'

if [ "$FAILS" -ne 0 ]; then
  exit 1
fi
# Approach 2: unlabeled whole-series batch. A release may declare no season while its
# real files carry one Sxx label (e.g. DBZ season-2 row, S01E.. files). The executor may
# relax Sxx season matching ONLY when season_agnostic is true AND the file list carries at
# most one distinct Sxx label. Mixed S01/S02 lists stay strict.

DBZ_S01=$(jq -nc '[
  "[King Cold] Dragon Ball Z 1-291 [BD 1080p]/[King Cold] Dragon Ball Z S01E01.mkv",
  "[King Cold] Dragon Ball Z 1-291 [BD 1080p]/[King Cold] Dragon Ball Z S01E02.mkv",
  "[King Cold] Dragon Ball Z 1-291 [BD 1080p]/[King Cold] Dragon Ball Z S01E07.mkv",
  "[King Cold] Dragon Ball Z 1-291 [BD 1080p]/[King Cold] Dragon Ball Z S01E09.mkv"
]')

check "DBZ unlabeled batch: season 2 row matches S01 file when season_agnostic true" \
  "$DBZ_S01" '[1]' '2' 'true' '[0]'

check "DBZ unlabeled batch: season 2 row still strict when season_agnostic absent" \
  "$DBZ_S01" '[1]' '2' '' '[]'

check "DBZ unlabeled batch: season 2 row still strict when season_agnostic false" \
  "$DBZ_S01" '[1]' '2' 'false' '[]'

check "unlabeled batch picks only requested present episodes (no absent episode invented)" \
  "$DBZ_S01" '[1,2,7,9,8]' '2' 'true' '[0,1,2,3]'

MIXED=$(jq -nc '[
  "Show/Season 01/Show - S01E01.mkv",
  "Show/Season 01/Show - S01E02.mkv",
  "Show/Season 02/Show - S02E01.mkv"
]')

check "mixed S01/S02 list stays strict: season 2 episode 1 matches S02E01 only" \
  "$MIXED" '[1]' '2' 'true' '[2]'

check "mixed S01/S02 list stays strict: season 2 episode 2 must not match S01E02" \
  "$MIXED" '[2]' '2' 'true' '[]'

printf 'all episode-files tests passed (including Approach 2 cases)\n'
