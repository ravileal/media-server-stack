# Spec — jornada de download como modo E2E executável da lane

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `origin/develop` atual (branch `feat/provision-e2e-download`, worktree `/home/ravi/projects/.worktrees/media-provision-e2e-download`). A lane atual (`scripts/e2e-provision.sh`) prova renders/binds/config e, com `E2E_REAL_UP=1`, sobe a stack e confere saúde — mas nunca dirige um download. Este modo fecha a jornada: do pedido na API do AniDeck ao arquivo importado no disco.

## Contrato

Novo modo opt-in `E2E_DOWNLOAD=1` da lane `scripts/e2e-provision.sh` (exige o real-up do mesmo run; sem ele, recusa nomeada):

1. Com a stack descartável de pé e saudável (fluxo real-up existente), disparar o download de UM episódio via API do AniDeck executando dentro do container `anideck` (node fetch para loopback): listar releases da série/episódio configuráveis (`E2E_DOWNLOAD_SERIES_ID` default da série Kusuriya S3 já semeada no DB do profile anideck da lane, episódio default 2, season 3) e escolher o release 1080p com mais seeders; `POST /api/v1/queue {releaseId, season, episodes:[n]}` esperando 202.
2. Poll a cada até 60 s (teto nomeado configurável, default 15 min): `torrent-get` no RPC do Transmission do projeto (sessão via handshake 409) até `percentDone == 1`; timeout nomeia o torrent e o último progresso. Nunca baixar para fora do temp da lane: `MEDIA_DIR` da lane é o temp descartável.
3. Asserções de chegada: arquivo completo em `downloads/complete` (ou no `downloadDir` do torrent) com tamanho >0; episódio importado na API do AniDeck (`hasFile == true`, arquivo na biblioteca `<MEDIA_DIR>/<Série>/*.mkv`); o teardown existente continua derrubando tudo ao final.
4. O player está FORA do escopo: não asserir playback (o player é opt-in e não está no fileset); o report nomeia isso como limite conhecido, não como falha oculta.

## Owner paths

- `scripts/e2e-provision.sh`
- `scripts/tests/provision-e2e.test.sh`
- `TODO.md`, `.superpowers/sdd/provision-e2e-download/report.md`

## Ban-list

- Sem push/merge/publish/deploy; não tocar nervature, `setup.sh`, scripts do engine ou `/opt/stacks` real; projeto e portas sempre os descartáveis da lane.
- Download real só dentro do temp da lane, com teto nomeado — nada de mídia para a biblioteca do usuário.
- Não despachar subagents.

## Aceite

- Contrato da lane verde medido incluindo o wiring do novo modo (recusa sem real-up, seleção do release, polling).
- Uma execução real completa medida nesta rodada: grab 202 → torrent 100% → arquivo importado conferido no disco → teardown com zero containers; report com tempos, tamanhos e o nome do release/episódio usados.
