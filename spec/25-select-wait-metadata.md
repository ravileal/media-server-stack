Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# 25 — Select de pack espera metadados e encolhe o wanted no already-added

## Problema (medido em produção, 2026-12-15)

Duas perdas silenciosas no narrowing de packs já presentes no cliente: (1) `transmission-select-files` sai **0 `not-live`** quando o torrent ainda não tem metadados (ou não existe) — a reseleção some sem retry, e o episódio pedido nunca entra no `wanted` (medido: ep. 25 do item ativo fora do wanted); (2) a janela de espera atual (20 s) é menor que a do add (40 s), então um select que chega logo após o grab perde a corrida contra os metadados. Somado ao fato de que transições terminais no AniDeck não republitam o conjunto ativo (spec 53 dele), o wanted diverge da fila e não há gatilho posterior que o reconverta.

## Contrato da mudança

Em `executor/scripts/transmission-select-files.sh`:

- Poll de metadados com teto próprio de 60 s via `TRANSMISSION_SELECT_FILES_WAIT` (override por env preservado; acima dos 40 s do add, abaixo do teto de 100 s do script e dos 120 s do subscriber): enquanto o torrent existir sem lista de arquivos utilizável, continuar sondando até o teto; com metadados, aplicar a seleção na hora.
- Teto esgotado → comportamento atual documentado (exit 0 `not-live`, nenhuma mutação) — a reconvergência fica a cargo da próxima publicação de conjunto ativo do AniDeck (spec 53 dele), nunca de uma seleção parcial aplicada.
- Nenhuma mudança de semântica replace/union, de contrato ou de saída além do tempo de espera.

## Owner paths (só estes)

- `executor/scripts/transmission-select-files.sh`
- `executor/tests/transmission-add-journey.test.sh` (cenário novo de already-added + espera) e/ou `executor/tests/transmission-select-files.test.sh` se existir sessão própria para o select
- `spec/25-select-wait-metadata.md` (este arquivo), `TODO.md`

## Ban-list (não tocar)

- Lógica de narrowing do `transmission-add.sh` além do já entregue (specs 22/23)
- Matcher `episode-files.sh`, semântica dos modos `files`/`episodes` do select
- AniDeck (repo separado, frente própria spec 53)

## Critério de aceite (antes/durante/depois, asserção dupla)

- **V1 espera e aplica:** cenário already-added com metadados atrasados dentro do teto (fake com delay de metadados) → o select aguarda, aplica o conjunto do payload (replace exato) e só então sai 0; antes do fix, sai `not-live` sem aplicar (RED).
- **V2 teto esgotado:** metadados nunca chegam dentro do teto → exit 0 `not-live`, zero mutação no fake (nenhum `torrent-set`), comportamento documentado preservado.
- **V3 caminho feliz intacto:** metadados imediatos → seleção aplicada sem espera extra mensurável (mesmas asserções de wanted do select atual).
- **V4 regressão:** suítes do executor verdes com contagens antes/depois reportadas (add 50/51 com a falha pré-existente conhecida não piora; journey 30/30 e select 14/14+ mantidos).

## Prova exigida no retorno

Comandos exatos + contagens, RED do V1 contra o script atual (select perdido sem metadados), e declaração de como o fake simula o atraso de metadados sem sleep real na suíte.
