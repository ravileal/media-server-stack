# TASK — `transmission-add` passa a baixar só o arquivo do episódio

Owner: `executor/` (image `hub-executor`). Nada fora daqui: sem `docker-compose*.yml`, sem `setup.sh`,
sem `transmission/`, sem o repositório do anime-tracker.

## Por que

O anime-tracker grava na fila o que o **parser** leu do título do release. Um pack `… - 01 ~ 12` vira
`episodes = [1..12]`, e `transmission-add` adiciona o torrent inteiro porque nunca olha `episodes`.
Medido no sandbox: um clique no EP1 baixou os 12 arquivos (16,17 GB) de
`[Erai-raws] Slime Taoshite 300-nen … - 01 ~ 12 [1080p][Multiple Subtitle]`.

A partir da T19.3 do anime-tracker o event `download.queued` carrega a intenção do usuário:

```jsonc
{"download_id":"<uuid>","title":"…","magnet":"magnet:?xt=urn:btih:…","torrent_url":null,
 "info_hash":"abc…","series_id":1,"series_title":"…","season":1,
 "episodes":[3],"narrow_to_episodes":true,"indexer":"nyaa","size":123,"quality":"1080p"}
```

- `narrow_to_episodes: false` (ou ausente) → comportamento de hoje: adiciona o torrent inteiro.
- `narrow_to_episodes: true` → o cliente baixa **só** os arquivos que nomeiam os episódios de
  `episodes`.

E `download.files-selected` ganha uma segunda forma, mutuamente exclusiva com `files`:

```jsonc
{"download_id":"<uuid>","info_hash":"abc…","files":[3,4,5]}   // substitui a seleção (modal da fila, T9.20)
{"download_id":"<uuid>","info_hash":"abc…","episodes":[4]}   // soma esses episódios à seleção (T19.3)
```

## Entrega

### 1. `executor/scripts/lib/episode-files.sh` — a regra de matching, em um só lugar

Função pura (jq), sem RPC: recebe a lista de nomes de arquivo do torrent e a lista de episódios, devolve
os índices.

```bash
# episode_file_indices <files-json-array> <episodes-json-array> [season]
#   files:    ["dir/Nome - S01E03.mkv", …]   (índices = posição no array)
#   episodes: [3] ou [3,4]
#   season:   número quando o event traz `season`; vazio = sem contexto de temporada
# stdout: JSON array ordenado de índices; exit 0 mesmo quando vazio.
```

A regra é **espelho exato** de `fileNamesEpisode` em `apps/api/src/scoring/scoring.preview.ts` — copie a
semântica, não invente outra:

1. `S<dd>E<ee>` (case-insensitive, `\bS(\d+)E0*<n>(?![0-9])`): quando `season` foi passado, o `S` tem
   de ser igual; sem `season`, qualquer temporada casa.
2. `E<ee>` isolado (`(^|[^A-Za-z0-9])E0*<n>(?![0-9])`, case-insensitive).
3. ` - <nn>` (`\s-\s0*<n>(?![0-9])`).

Nunca um número solto: `1080p`, `x265`, `[E2E0001]`, CRC e `S01E13` não podem casar com o episódio `1`
nem com `13` por acidente. Quando mais de um arquivo casa o mesmo episódio (batch que repete o número em
várias pastas), **todos** os que casam entram na seleção e o script loga
`ambiguous: <k> files name episode <n>` — um arquivo errado é pior que dois arquivos certos, e o pack
inteiro não é opção.

### 2. `executor/scripts/transmission-add.sh`

- Lê `narrow_to_episodes` e `episodes` do event (já existe o helper `jval`).
- **Sem narrowing**: exatamente o caminho de hoje (`paused: false`, sem `torrent-set`).
- **Com narrowing**:
  1. `torrent-add` com `paused: true` (não comece a baixar o pack inteiro nos segundos antes da seleção);
     o retry sem `labels` mantém `paused: true`.
  2. Espera os metadados: `torrent-get` com `fields: [id, name, metadataPercentComplete, files, fileStats]`
     a cada 2 s até `TRANSMISSION_ADD_METADATA_TIMEOUT` (default 40 s). Magnet sem metadados ainda é
     `files: []`.
  3. Calcula os índices com `episode_file_indices` e aplica `torrent-set`
     (`files-wanted` = índices atuais ∪ novos, `files-unwanted` = o resto, `priority-normal` = todos) —
     **união**, nunca substituição: um segundo grab do mesmo pack soma o EP novo ao que já estava querido.
  4. `torrent-start` (ids `[hash]`) para soltar o torrent que foi adicionado pausado.
  5. Loga `selected: <k> of <n> files (episodes 3)` e sai 0.
  6. Metadados que não chegam: loga `metadata-timeout: <hash> — adding the whole torrent`, faz
     `torrent-start` e sai **0** (o torrent está adicionado; falhar aqui só faria o hub retentar para
     sempre).
  7. Nenhum arquivo casando: loga `no-file: none of <n> files names episode(s) 3 — adding the whole
     torrent`, `torrent-start`, sai 0.
- `already-added` deixa de sair antes da seleção: quando o torrent já está no cliente e há narrowing,
  pula o `torrent-add`, aplica a seleção (passo 3) e sai 0. Sem narrowing, sai 0 como hoje.
- `info_hash` ausente (TokyoTosho) com narrowing: loga `narrow-skipped: no info_hash` e adiciona o
  torrent inteiro — não há como selecionar sem hash.
- Cap do script (`timeout 60`) sobe para `timeout 100` para caber a espera de metadados; o subscriber
  continua em `timeout_ms: 120000` nos dois `events.json` (sandbox e media-stack). Cada curl segue
  capado em `TRANSMISSION_ADD_CURL_TIMEOUT` (20 s).

### 3. `executor/scripts/transmission-select-files.sh`

- Aceita **uma** das duas formas: `files` (substitui, como hoje) ou `episodes` (soma). Presentes as duas
  ou nenhuma → exit 2 `invalid event`.
- Modo `episodes`: lê os arquivos do torrent, calcula os índices com a mesma lib, e aplica
  `wanted = atuais ∪ novos` / `unwanted = resto`; se nada mudaria, loga `already-selected` e sai 0.
- O torrent pode ainda não estar no cliente quando a entrega chega (o add acabou de ser publicado):
  espera até `TRANSMISSION_SELECT_FILES_WAIT` (default 20 s, poll de 2 s). Se não aparecer, loga
  `not-live: <hash>` e sai **0** — exit 1 aqui faria o hub retentar indefinidamente.
- O `files` mode continua idêntico (substituição, validação de índice contra `files | length`).

### 4. `executor/tests/episode-files.test.sh`

Script bash sem framework (o repo não tem runner): monta fixtures de nomes reais, chama
`episode_file_indices` e compara com o esperado, imprimindo `ok`/`FAIL` por caso e saindo 1 no primeiro
erro. Casos mínimos:

| arquivos | episódios | esperado |
|---|---|---|
| `[BD_Subs] Yagate Kimi ni Naru - S01E01 (BD 1080p x265 FLAC) [A1CDD3C3].mkv` … `S01E13` (13 nomes reais) | `[3]`, season 1 | só o índice do `S01E03` |
| idem, season 2 | `[3]` | vazio (o `S01` não casa) |
| `[HorribleSubs] Yagate Kimi ni Naru - 04 [1080p].mkv` | `[4]` | esse índice |
| `BOCCHI THE ROCK S01E07 MULTi 1080p BluRay x265 E-AC-3 -Tsundere-Raws (CUSTOM).mkv` | `[7]` | esse índice |
| `… - S01E13 …` | `[1]` | vazio |
| `… [E2E0001].mkv` | `[1]` | vazio |
| `… - 1080p.mkv` | `[80]` | vazio |
| dois arquivos com ` - 05` em pastas diferentes | `[5]` | os dois índices |
| nenhum arquivo | `[1]` | `[]`, exit 0 |

### 5. Docs

`executor/README.md`: a tabela de env ganha `TRANSMISSION_ADD_METADATA_TIMEOUT` e
`TRANSMISSION_SELECT_FILES_WAIT`, e a seção do `transmission-add` explica o narrowing e a união.
`executor/TASK.md` só se precisar de uma linha sobre `lib/` (o runner não resolve subdiretório como
command — `lib/` não é command, é sourced).

## Gate

```bash
bash -n executor/scripts/transmission-add.sh
bash -n executor/scripts/transmission-select-files.sh
bash -n executor/scripts/lib/episode-files.sh
bash executor/tests/episode-files.test.sh            # todos os casos ok
docker build -t hub-executor:local executor          # ou: MEDIA_STACK_DIR=<worktree> bash ../anime-tracker/scripts/sandbox-executor.sh
docker run --rm --entrypoint python3 -e EVENT_HUB_SCRIPTS_DIR=/scripts hub-executor:local /runner.py __list__
```

## Aceitação live (depois do build, contra o Transmission do sandbox em `127.0.0.1:8491`)

Fixture real já no cliente: torrent `59788cf2…` — `BOCCHI THE ROCK S01 MULTi 1080p BluRay x265` — 12
arquivos `S01E01` … `S01E12`, todos `wanted: true`, 100 % baixado.

1. `docker run --rm -e EVENT_HUB_EVENT='{"download_id":"probe-narrow","info_hash":"59788cf2…","title":"…","episodes":[3],"narrow_to_episodes":true,"season":1,"magnet":"magnet:?xt=urn:btih:59788cf2…"}' hub-executor:local transmission-add`
   → exit 0 e log `already-added` seguido de `selected: 1 of 12 files (episodes 3)`.
2. `torrent-get` (ids `[hash]`, fields `files`,`fileStats`) → exatamente **um** `wanted: true`, o
   `S01E03`.
3. Repetir com `"episodes":[4]` → dois `wanted` (`S01E03` e `S01E04`), log
   `selected: 2 of 12 files (episodes 4)` — a união, não a substituição.
4. `transmission-select-files` com `{"episodes":[6]}` → três `wanted`; com `{"files":[0]}` → volta a um
   único `wanted` (o modo substituição continua funcionando).
5. Restaurar: `torrent-set files-wanted [0..11]` e registrar no relatório que o fixture voltou ao estado
   inicial.

## Medido (4 Nov 2026, mergeado em `main`)

- `bash executor/tests/episode-files.test.sh` → **9 de 9 casos ok** (S01E03 com season 1 e com season 2,
  ` - 04`, `S01E07`, `S01E13` contra o episódio 1, `[E2E0001]` contra 1, `1080p` contra 80, dois ` - 05`
  ambíguos, lista vazia).
- `docker build -t hub-executor:local executor` a partir de `main` → imagem nova; `__list__` responde
  `disponiveis: echo, jellyfin-refresh, license-br, plex-refresh, prioritize-episodes, progressive-import,
  transmission-add, transmission-select-files`.
- Prova live contra o Transmission do sandbox (`127.0.0.1:8491`), torrent `59788cf2…`
  (BOCCHI THE ROCK S01, 12 arquivos `S01E01`…`S01E12`, 100 % baixado, todos queridos):
  - `episodes:[3]` + `narrow_to_episodes:true` → exit 0, log `selected: 1 of 12 files (episodes 3)`,
    `fileStats` com **um** querido (índice 2, `S01E03`);
  - `episodes:[4]` → `selected: 2 of 12 files (episodes 4)`, queridos `[2,3]` — união, não substituição;
  - evento **sem** `narrow_to_episodes` → `already-added` e nenhuma mudança de seleção;
  - `transmission-select-files` com `episodes:[6]` → 1 de 12 (`S01E06`); com `files:[0]` → 1 de 12
    (modo substituição intacto); sem `files` nem `episodes` → exit 2
    `invalid event: send exactly one of files or episodes`.
  - Fixture restaurado no fim: 12 de 12 arquivos queridos.
