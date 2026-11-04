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

check() {  # check <descrição> <files-json> <episodes-json> <season> <expected-json>
  local desc="$1" files="$2" episodes="$3" season="$4" expected="$5"
  local actual
  actual=$(episode_file_indices "$files" "$episodes" "$season")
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

if [ "$FAILS" -ne 0 ]; then
  exit 1
fi
printf 'all %d cases ok\n' 9
