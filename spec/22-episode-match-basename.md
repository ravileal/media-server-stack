Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# 22 — Matcher de episódio por basename (pack folder não vaza número)

## Problema (medido em produção, 2026-12-13)

Grab de episódio único casado num pack do InuYasha (167 arquivos): o `transmission-add` logou `ambiguous: 167 files name episode 1` e `selected: 167 of 167 files` — a seleção inteira. Causa: `episode_file_indices` (`executor/scripts/lib/episode-files.sh`) roda as regexes sobre o **caminho relativo completo** do arquivo, e a pasta do pack (`[Erai-raws] InuYasha - 001 ~ 167 [...]`) contém número de episódio que casa para **todos** os arquivos. Idem Fullmetal (`01 ~ 64`). Resultado: narrowing por episódio nunca estreita packs com intervalo no nome da pasta.

## Contrato da mudança

Em `episode_file_indices`, o matching roda sobre o **basename** (trecho após o último `/`) de cada caminho. Nada mais muda: ordem das regras (SxxExx com checagem de season → E isolado → ` - nn`), semântica de ambiguidade (log por episódio com >1 match), entrada malformada → `[]` exit 0. Atualizar o comentário de cabeçalho da lib para dizer que o match é no nome do arquivo, não no caminho.

## Owner paths (só estes)

- `executor/scripts/lib/episode-files.sh`
- `executor/tests/episode-files.test.sh` (casos novos de regressão; nenhum caso existente enfraquecido)

## Ban-list (não tocar)

- `transmission-add.sh`, `transmission-select-files.sh` e demais scripts do executor
- Regexes/ordem das regras de matching (só muda o alvo: basename)
- O espelho `fileNamesEpisode` do AniDeck (opera sobre nomes de arquivo da página do indexer, sem diretório — fora de escopo; se achar uso com caminho completo, reportar sem corrigir)

## Critério de aceite (antes/depois, asserção dupla)

- **M1 regressão pack:** arquivos `["[Erai-raws] InuYasha - 001 ~ 167 [1080p]/[Erai-raws] InuYasha - 001 [x].mkv", ".../InuYasha - 002 [x].mkv", ".../InuYasha - 003 [x].mkv"]`, episodes `[1]` → índices `[0]` somente, **sem** linha `ambiguous` para o ep. 1. (Antes do fix: `[0,1,2]` + ambiguous — RED obrigatório.)
- **M2:** episodes `[2]` → `[1]`; `[1,3]` → `[0,2]`; nenhum índice fora do esperado.
- **M3 vazamento de season na pasta:** `["Series (Season 01)/Series - S02E01.mkv", "Series (Season 01)/Series - S01E01.mkv"]`, episodes `[1]`: com season `2` → `[0]`; com season `1` → `[1]`; sem season → ambos (semântica atual preservada).
- **M4 suíte existente:** `episode-files.test.sh` inteiro verde, nenhum caso removido ou afrouxado; rodar também os testes de executor que existirem para `transmission-add`/`transmission-select-files` se houverem.
- **M5:** `jq` puro continua (sem RPC, sem dependência nova); função segue exit 0 com entrada malformada.

## Prova exigida no retorno

Comando exato do runner de testes do executor + contagens (pass/fail) antes (RED no M1) e depois (GREEN), e a lista de arquivos tocados.
