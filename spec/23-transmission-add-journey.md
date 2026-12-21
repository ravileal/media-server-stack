Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# 23 — Teste de jornada do narrowing no `transmission-add`

## Problema (medido em produção, 2026-12-13)

O estreitamento de pack para um episódio depende de uma cadeia: payload `download.queued` com `narrow_to_episodes=true` + `episodes` → `transmission-add` adiciona **pausado**, espera metadados, aplica `torrent-set` com só os arquivos dos episódios pedidos e **só então inicia**. O matcher isolado está pinado (spec 22) e o payload do AniDeck está pinado do lado dele, mas **nenhum teste exercita o `transmission-add` de ponta a ponta** com lista de arquivos em formato de pack — foi assim que o vazamento de matching pelo caminho completo chegou em produção (log: `selected: 167 of 167 files`) sem nenhum teste vermelho.

## Contrato da mudança

Teste de jornada novo em `executor/tests/` (estenda `transmission-add.test.sh` ou crie `transmission-add-journey.test.sh`, usando o harness `fake-transmission` existente), dirigindo o `transmission-add.sh` real com payload `download.queued` de pack e RPC fake roteirizado:

- **J1 (pack, ep. 1):** payload com `narrow_to_episodes=true`, `episodes:[1]`, infohash fictício e metadados fake de 64 arquivos sob pasta `… - 01 ~ 64 […]/… - NN […].mkv`. Asserções: o torrent é adicionado **sem iniciar antes da seleção**; o `torrent-set` chama `files-wanted` exatamente `[0]`; o start acontece **depois** do set. Negativas: nenhum `files-wanted` com todos os índices; nenhum start antes do set.
- **J2 (pack, ep. 2):** `episodes:[2]` → `files-wanted` exatamente `[1]`.
- **J3 (sem narrowing):** `narrow_to_episodes` ausente/false → nenhum `torrent-set` de estreitamento e o torrent inicia com o conjunto completo (contrato atual pinado).
- **RED obrigatório:** o mesmo cenário J1 rodando contra a lib pré-fix (base `f60967c`, via `git show`) seleciona os 64 arquivos — registrar a saída no relatório/TODO como prova de que o teste morde o bug original.

Se a jornada revelar bug real de sequência no `transmission-add.sh` (ex.: start antes do set no caminho already-added), corrija só o mínimo nesse arquivo com RED→GREEN pinado e declare o desvio no relatório; fora isso, este é um front **só de teste**.

## Owner paths (só estes)

- `executor/tests/transmission-add.test.sh` e/ou novo `executor/tests/transmission-add-journey.test.sh`
- `executor/scripts/transmission-add.sh` **somente se** J1–J3 provarem bug de sequência (mínimo, declarado)
- `TODO.md` (status das items JT)

## Ban-list (não tocar)

- `executor/scripts/lib/episode-files.sh` (fix da spec 22 já mergeado; tocar só se a jornada provar outro bug de matching, declarando)
- AniDeck (repo inteiro), configs de hub/stack, `transmission-select-files.sh`

## Critério de aceite (antes/depois, asserção dupla)

- **JT1:** J1 verde no código atual (wanted `[0]`, ordem add-pausado→set→start asserida) e RED registrado contra a lib `f60967c` (seleciona 64).
- **JT2:** J2 verde (`[2]`→`[1]`).
- **JT3:** J3 verde (sem narrowing, nada de `torrent-set`).
- **JT4:** suítes existentes intactas — `episode-files.test.sh` verde; `transmission-add.test.sh` sem piora (a falha pré-existente `already-added: torrent-set carries the flow label and the hash`, 44/45 na base `f60967c`, permanece documentada e não aumenta).
- **JT5:** determinístico (fake síncrono, sem sleep/rede real) — rodar 2× seguidas com o mesmo resultado.

## Prova exigida no retorno

Comandos exatos + contagens antes/depois, saída RED do J1 contra a lib antiga, e declaração explícita se houve ou não correção de produção além de teste.
