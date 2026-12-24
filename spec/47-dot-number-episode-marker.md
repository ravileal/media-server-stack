Leia /home/ravi/AGENTS-DEVELOPMENT.md inteiro antes de comecar.

# 47 — Marcador `.NNN.` em `episode_file_indices` (pack DBZ 1145)

## Problema (medido em produção, 2026-12-24)

O pack `1145` de Dragon Ball Z tem 39 arquivos nomeados
`Dragon Ball Z.001.LEVELS.1080p.x264-iKaos [v4] [CRC].mkv` (001..039). O executor roda
`episode_file_indices` sobre o basename e não reconhece `.NNN.`: o narrowing falha
(`narrow-failed: no-file` / `no-file: none of 39 files names episode(s) ...`) e o episódio não é
selecionado. O matcher do AniDeck (`fileNamesEpisode`) recebe o mesmo marcador na spec 65; este
repo espelha a semântica no `jq`.

## Contrato da mudança

- Em `executor/scripts/lib/episode-files.sh`, `episode_file_indices` ganha a regra do token de
  exatamente 3 dígitos delimitado por pontos dos dois lados, com valor > 0:
  `(?<=\.)(\d{3})(?=\.)` descartando `000`. É season-agnóstico (não compara com `season`), como
  `E03` e ` - nn`.
- Ordem das regras preservada: `S<dd>E<ee>` (com checagem de season/agnostic) → `E<ee>` isolado →
  ` - <nn>` → `.NNN.`. O primeiro marcador que casa decide. O matching continua sobre o basename
  (pasta do pack nunca vaza número).
- Negativos obrigatórios: `.05.` (2 dígitos), `.0005.`/`.1080p.`/`.2024.` (4 dígitos), `.000.`
  (zero), `x264` sem pontos, CRC entre colchetes e pasta do pack não casam.
- Atualizar o comentário de cabeçalho da lib com a regra nova. `jq` puro, sem RPC nem dependência
  nova; entrada malformada continua `[]` exit 0.

## Owner paths (só estes)

- `spec/47-dot-number-episode-marker.md` (este arquivo)
- `TODO.md`
- `executor/scripts/lib/episode-files.sh`
- `executor/tests/episode-files.test.sh`

## Ban-list

- Proibido tocar `executor/scripts/transmission-add.sh`, `transmission-select-files.sh` ou
  qualquer outro script do executor (eles consomem `episode_file_indices`).
- Proibido tocar `BACKLOG.md` ou `nginx/nginx.conf` (sujos pré-existentes no repo principal).
- Proibido tocar o AniDeck neste worktree (spec 65 é lá).
- Proibido remover/afrouxar casos existentes, inclusive os de Approach 2 (`season_agnostic`) e os
  de basename/season.
- Proibido `git add -A`; commits locais só com caminhos explícitos; proibido commitar na `main`,
  push, merge ou deploy.

## Critérios de aceite

- [x] Casos novos em `episode-files.test.sh`: pack DBZ de 39 arquivos `.001..039`, episodes `[5]`
      → índice `[4]`; episodes `[5,6,11]` → `[4,5,10]`; `[1]` → `[0]`; `[39]` → `[38]`; season
      `2` não bloqueia (season-agnóstico); sem linha `ambiguous`.
- [x] Negativos: `.05.` com episodes `[5]` → `[]`; `.0005.`/`.1080p.`/`.2024.` não casam;
      `.000.` não casa; `x264`/CRC não casam; pasta com `.001.` não vaza (basename continua valendo).
- [x] Casos existentes (SxxExx, ` - nn`, E isolado, `第03話`, basename, Approach 2, mixed seasons,
      entrada malformada) todos verdes sem alteração de expectativa.
- [x] RED observado e registrado antes do fix (casos novos falham), GREEN depois; suíte
      `bash executor/tests/episode-files.test.sh` inteira verde e `bash -n` limpo; diff restrito
      aos owner paths; commit local na branch com caminhos explícitos.

## Resultado medido

- RED: `bash executor/tests/episode-files.test.sh` rc 1, para em
  `FAIL - dot pack DBZ .001..039: ep. 5 -> indice 4: esperado [4], obtido []`.
  Probe dos casos novos antes do fix: `RED_FAILURES=6` (pack DBZ ep. 5, [5,6,11],
  [1], [39], season 2 + basename `.002.` com pasta `.001.`); 8 negativos já em `[]`.
- GREEN: `bash executor/tests/episode-files.test.sh` rc 0, **41 ok, 0 FAIL**
  (`all episode-files tests passed (including Approach 2 cases)`).
- `bash -n executor/scripts/lib/episode-files.sh` rc 0; `bash -n
  executor/tests/episode-files.test.sh` rc 0.
- Entrada malformada `episode_file_indices "not-json" "[1]" "" ""` → `[]`, rc 0,
  stderr 0 bytes.
- Arquivos alterados: `spec/47-dot-number-episode-marker.md`, `TODO.md`,
  `executor/scripts/lib/episode-files.sh`, `executor/tests/episode-files.test.sh`.
- Commit local na branch `fix/dot-number-episode-marker` com caminhos explícitos;
  sem push/merge/deploy.
- Review R1 (todos os tokens `.NNN.`): RED em `Show.001.002.mkv` ep. 2 → `[]`
  (esperado `[0]`) e `Show.000.005.mkv` ep. 5 → `[]` (esperado `[0]`); fix com
  `match(..., "g")` + `any(.[]; . == ($n | tonumber))` sobre tokens > 0; GREEN
  **43 ok, 0 FAIL** rc 0; `bash -n` lib/teste rc 0.
- Reviewer read-only separado: **PASS final** com medição **43 ok, 0 FAIL**,
  `bash -n` limpo e diff restrito aos owner paths; sem findings pendentes.
