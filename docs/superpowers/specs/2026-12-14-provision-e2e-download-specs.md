Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# Spec — E2E de download da lane guiado pelas regras DL (retomada da frente parada)

Esta spec substitui o rascunho de 2026-12-13 ao lado (`2026-12-13-provision-e2e-download.md`), cuja mecânica permanece: modo opt-in `E2E_DOWNLOAD=1` na lane `scripts/e2e-provision.sh`, exigindo o real-up do mesmo run, dirigindo o download real dentro do temp descartável da lane e derrubando tudo no fim. O que muda é a fonte normativa: cada afirmação do teste cita a regra correspondente em `~/projects/specs/media-stack/download.md` (DL-01..13) e o provisionamento segue `~/projects/specs/media-stack/provision.md` — leia os dois arquivos inteiros antes de codar. Divergência código×spec que o teste expuser é corrigida aqui quando o dono for o media-stack; quando o dono for outro repo, vira divergência nomeada com evidência no relatório, nunca asserção relaxada em silêncio.

## Contrato

Só flavor `anideck`. `E2E_DOWNLOAD=1` sem `E2E_REAL_UP=1` no mesmo run é recusado com nome. Cena: pedido explícito (série/temporada/episódio configuráveis por env, defaults da série S3 já semeada no profile anideck), release escolhido entre os ofertados (1080p com mais seeders, como na jornada manual já executada), `POST /api/v1/queue` de dentro do container `anideck`, polling do torrent no RPC do Transmission do projeto a cada ≤60 s até 100% (teto operacional da lane default 15 min; timeout nomeia torrent e último progresso — o teto é parâmetro do teste, não a lacuna residual da DL-12).

Afirmações nomeadas por regra (cada uma imprime o ID no output da lane):

- DL-01/02/03: aceite 202 com item identificável; GET do item mostra estado nomeado e nunca dois itens ativos para o mesmo pedido.
- DL-04/11: torrent aparece uma única vez no cliente do stack, com payload na área de downloads — a lane configura o modo canônico decidido (cópia e renomeação, `ANIME_INPLACE=0`) no env mínimo do temp.
- DL-05/06: conclusão se dá pelo torrent a 100% seguido de importação, não por amostra isolada de progresso.
- DL-08/09 + transição: arquivo importado existe na biblioteca do temp com layout renomeado e tamanho > 0, episódio com `hasFile` via API e item `imported`; antes do pedido, o episódio não tinha arquivo (asserção negativa inicial) e depois ele não está mais em estado ativo.
- DL-10: com o player opt-in desligado (`PLAYER=0`), a importação completa e o episódio lê `player_disabled`. Para afirmar isso seguindo a spec, corrija no media-stack a propagação `PLAYER=0` → recurso de player desligado no tracker (hoje o compose do anime fixa o recurso ligado) pelo menor caminho que o código permitir — arquivo do anime/setup/env da lane — sem quebrar a lane de provisionamento nem a journey existentes.
- DL-13: registre a linha do tempo de estados amostrada durante o polling e dê veredito nomeado sobre a emissão de `downloading`. O produtor é do AniDeck, fora dos owner paths: divergência vira achado no relatório com a timeline, não correção nem relaxamento aqui.

Fora de escopo nomeado no output: reprodução/playback (domínio player pendente) — DL-10 cobre só o estado com player desligado. Contrato da lane (`scripts/tests/provision-e2e.test.sh`) ganha o wiring do modo: recusa sem real-up, recusa fora do flavor anideck, presença dos rótulos DL nas afirmações.

## Owner paths

- Escrever: `scripts/e2e-provision.sh`, `scripts/tests/provision-e2e.test.sh`, correção mínima de propagação do player em `docker-compose.anime.yml`/`setup.sh` (só o necessário para a DL-10), `TODO.md`, `.superpowers/sdd/provision-e2e-download/report.md`.
- Ler: `~/projects/specs/media-stack/download.md` e `provision.md` inteiros; jornada manual já medida (grab S03E02 → 202, torrent 100%, arquivo de 1,4 GB importado) como caminho a reproduzir, não outro inventado.

## Ban-list

- Sem push/merge/publish/deploy; sem tocar AniDeck, nervature ou `~/projects/specs`; nada em `/opt/stacks`, projeto `anime2`, portas de produção ou mídia real do usuário — download real só no temp da lane (`E2E_PROVISION_TMP=/var/tmp`, disco com ~21 GB livres conferido pelo gestor); teardown garantido em falha/timeout; nunca remover imagens `hub-executor:*`; sem subagents.

## Aceite

- Contrato da lane verde medido, incluindo as recusas e os rótulos DL do wiring novo.
- Uma execução real completa medida: saúde do real-up → grab 202 com ID do item → torrent 100% (com tempo) → arquivo importado no temp conferido (caminho/tamanho) → `hasFile` e estado do episódio → DL-13 com timeline e veredito → teardown com zero containers `pe2e-*`.
- Relatório com a tabela afirmação×DL, tempos, tamanhos, nome do release/episódio e divergências nomeadas com evidência. Se indexer/rede bloquear a execução real, registre o bloqueio com prova — não alegue cobertura que não teve.
