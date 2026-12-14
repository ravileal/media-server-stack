Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# 24 — `transmission-remove`: delete-local-data só com intenção explícita

## Problema (medido em produção, 2026-12-14)

No modo `remove`, o `transmission-remove.sh` chama o RPC com `delete-local-data: true` (exceto a exceção in-place já existente): deletar **um** episódio de um pack apaga torrent + pasta inteira do pack no disco, inclusive arquivos de episódios futuros. O AniDeck passa a publicar a intenção (`torrent_delete_data`) no evento `file.removed` (spec 50 dele) — episódio único: `false` (só sai a entrada; o unlink do arquivo deletado já é do AniDeck); série deletada (último arquivo): `true` (limpeza total preservada).

## Contrato da mudança

Em `executor/scripts/transmission-remove.sh`, modo `remove`:

- `torrent_delete_data: true` no payload → `delete-local-data: true` (comportamento atual).
- `torrent_delete_data: false` → `delete-local-data: false` (só remove a entrada do cliente; nenhum arquivo do pack é tocado).
- Campo **ausente** → semântica atual preservada, inclusive a exceção in-place já existente no script (eventos legados/queued antes da mudança se comportam como hoje).
- Modo `keep`: intacto (nunca remove o torrent).
- A exceção in-place existente continua valendo por cima: torrent cuja pasta é a biblioteca nunca apaga dados, mesmo com `true`.

## Owner paths (só estes)

- `executor/scripts/transmission-remove.sh`
- `executor/tests/transmission-remove.test.sh` (casos novos; nenhum existente enfraquecido)
- `spec/24-transmission-remove-keep-data.md` (este arquivo), `TODO.md`

## Ban-list (não tocar)

- `transmission-add.sh`, `transmission-select-files.sh`, lib de matching
- AniDeck (repo separado, frente própria spec 50)
- Semântica do modo `keep` e do endpoint nuclear do player (liveplay é outro serviço)

## Critério de aceite (antes/durante/depois, asserção dupla)

- **R1:** payload `remove` + `torrent_delete_data:false` → RPC `torrent-remove` com `delete-local-data:false` (asserido no fake, chamada exata) — RED antes: vira `true`.
- **R2:** `remove` + `true` → `delete-local-data:true` (limpeza total da série preservada).
- **R3:** campo ausente → comportamento atual (incl. exceção in-place quando aplicável).
- **R4:** `keep` intacto (nenhum remove; só deseleção como hoje).
- **R5:** suíte do executor sem regressão (contagens antes/depois reportadas; falha pré-existente conhecida do `transmission-add.test.sh` fora deste escopo não piora).

## Prova exigida no retorno

Comandos exatos + contagens antes/depois, saída RED do R1 contra o script atual, e declaração de desvio se o campo chegar com outro nome/formato do produtor (AniDeck) — nesse caso, parar e reportar em vez de adivinhar.
