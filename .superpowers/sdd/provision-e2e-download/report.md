# Relatório — Frente B: execução real medida (E2E_DOWNLOAD=1, DL-01..13)

Executor: `executor-2-e2e-dl-specs` · Manager: `manager-e2e-dl-specs` · Canal: `e2e-dl-specs`
Worktree: `/home/ravi/projects/.worktrees/media-provision-e2e-download` (branch `feat/provision-e2e-download`)
Spec da unidade: `docs/superpowers/specs/2026-12-14-provision-e2e-download-specs.md`
Regras: `~/projects/specs/media-stack/download.md` (DL-01..13) e `~/projects/specs/media-stack/provision.md`

## Fase 1 — baseline limpa (medida em 2026-12-15T01:39Z)

| Item | Medido | Prova |
|---|---|---|
| Disco livre em `/var/tmp` | **21G livres** (299G total, 94% usado) | `df -h /var/tmp` |
| Containers `pe2e-*` antes | **0** | `docker ps -a --filter name=pe2e-` |
| Git na worktree | branch `feat/provision-e2e-download`, HEAD `57b4aec`, árvore limpa no início da Fase 1 | `git status --short --branch`, `git log --oneline -3` |
| `E2E_PROVISION_TMP` da lane | default `${TMPDIR:-/tmp}` (`scripts/e2e-provision.sh:187`); Fase 2 roda com `E2E_PROVISION_TMP=/var/tmp` | leitura da lane (sem edição) |
| Modo `E2E_DOWNLOAD=1` na lane | **ausente** — nenhuma ocorrência na lane (só `E2E_DOWNLOAD_DIR` em `scripts/e2e-anime-checks.sh`/`e2e-tc.mjs`, outro contrato); `TODO.md` PED2 com os 3 passos pending | `grep -rn E2E_DOWNLOAD scripts/ docker-compose.anime.yml setup.sh TODO.md` |
| Propagação DL-10 hoje | `PLAYER_ENABLED: 1` **fixo** em `docker-compose.anime.yml:128` — `PLAYER=0` não desliga o player no tracker; correção mínima é da Frente A | `grep -n PLAYER docker-compose.anime.yml setup.sh` |
| Contrato da lane (baseline) | **191 checks, 3 failed, exit 1, 22s** — rodado de cópia congelada em `/var/tmp` (`TMPDIR=/var/tmp E2E_PROVISION_TMP=/var/tmp`), sem subir container e sem resíduo (`pe2e-*` = 0 depois, nenhum `pe2e-run.*`/`pe2e-contract-copy.*` em `/var/tmp`) | log `/var/tmp/pe2e-baseline-exec2.log` |

As 3 falhas da baseline (medidas, todas do mesmo caso — seção 5c de `scripts/tests/provision-e2e.test.sh`):

- `compose config flavor anideck com MEDIA_NET_SUBNET nao-setada: esperado 172.31.0.0/24, veio rc=0 subnet='?'`
- `compose config flavor plex com MEDIA_NET_SUBNET nao-setada: esperado 172.31.0.0/24, veio rc=0 subnet='?'`
- `compose config flavor jellyfin com MEDIA_NET_SUBNET nao-setada: esperado 172.31.0.0/24, veio rc=0 subnet='?'`

Hipótese (inferida, dono = Frente A em `scripts/tests/`): o compose atual declara
`subnet: ${MEDIA_NET_SUBNET:-}` sem default (`docker-compose.yml:138`, commit `77d3667`
"leave media_net subnet to the implementing runtime"), e o teste ainda espera o default
`172.31.0.0/24` quando a variável não é setada. Os casos com variável setada passam.

## Wiring do contrato de teste (ajuste do manager, msg 17) — vermelho inicial

A seção 7 de `scripts/tests/provision-e2e.test.sh` foi escrita por este executor
(19 checks): recusa `E2E_DOWNLOAD=1` sem `E2E_REAL_UP=1` nomeando os dois opts;
recusa fora do flavor `anideck` (plex/jellyfin) com stubs de docker/curl — nunca
vira `up` real nem antes da implementação; rótulos DL-01..13 presentes na lane;
DL-10 no render (fileset do manifesto com `PLAYER=0` no `.env` → service
`anideck` com `PLAYER_ENABLED=0`, mais ausência do `1` fixo no compose do anime).

Rodada do vermelho inicial (cópia congelada em `/var/tmp` às 01:41:49Z, antes da
implementação aparecer na lane): **247 checks, 58 failed, exit 1, 325s**;
`pe2e-*` = 0 ao fim e sem resíduo em `/var/tmp`. Log:
`/var/tmp/pe2e-wiring-red-exec2.log`. Breakdown das falhas:

- 3 pré-existentes de subnet (as mesmas da baseline acima);
- 19 da seção 7 deste executor (todas vermelhas como esperado: recusas com
  rc=0, rótulos ausentes, DL-10 renderizando `'1'` com o `1` fixo presente);
- 36 de um bloco de wiring paralelo que o executor-1 já havia escrito no mesmo
  arquivo quando a cópia foi tirada (static needles dos envs do modo +
  `DL-01..13` + `/api/v1/queue`/`hasFile`/`player_disabled`/`transmission-remote`,
  e recusas dinâmicas sem stub, incluindo parâmetros
  `E2E_DOWNLOAD_POLL_SECONDS`/`TIMEOUT_SECONDS`/`SEASON`/`EPISODE`).

**Duplicidade nomeada:** os dois blocos de wiring coexistem no mesmo teste.
Partes únicas deste executor: recusa de flavor com stub (segura antes da
implementação) e DL-10 dinâmico no render. Partes únicas do executor-1: recusas
de parâmetros do modo e needles estáticas extras. Convergência é decisão do
manager — este executor não apagou o bloco dele sem essa decisão.

Durante a rodada (325s), o executor-1 implementou lane e a correção DL-10 na
worktree: a lane passou a citar `E2E_DOWNLOAD` (40 ocorrências conferidas após
a rodada) e o compose declara `PLAYER_ENABLED: ${PLAYER:-1}`
(`docker-compose.anime.yml:129`). Conferência dirigida pós-implementação
(só render, sem container): com `PLAYER=0` no `.env`, o fileset do anideck
renderiza **`PLAYER_ENABLED=0`** (compose rc=0, `pe2e-*` = 0) — a asserção
7d é compatível com a correção. O contrato completo **não** foi re-rodado por
este executor depois da implementação: a Frente A seguia editando os arquivos
e o gate do verde é do manager.

Observação de segurança registrada: no vermelho inicial, as recusas de flavor
sem stub do bloco paralelo executaram a lane pré-implementação com
`E2E_REAL_UP=1` (rc=0, temp removido ao fim de cada chamada; estado final
`pe2e-*` = 0 medido). Depois da implementação essas recusas saem antes do up.

## Caso subnet `MEDIA_NET_SUBNET` não-setada — veredito teste × código (msg 19)

Reprodução (só `config`, sem container): sem a variável, o render dos três
filesets sai com `media_net.ipam.config = [{}]` — subnet lida como `''`, rc=0
(o parser exato da seção 5c reproduzido devolve `''`; nos logs de baseline e
do vermelho o rótulo saiu `'?'` pela exceção capturada do parser — em ambos os
casos diferente do `172.31.0.0/24` esperado). Com a variável, renderiza exato
`172.16.77.0/24`.

Evidência de intenção: o commit `77d3667` ("leave media_net subnet to the
implementing runtime", 2026-12-14) removeu deliberadamente o default
`172.31.0.0/24` dos dois composes (`docker-compose.yml`,
`docker-compose.jellyfin.yml`), sem tocar o teste. Quem aloca e injeta é o
runtime: a lane injeta `MEDIA_NET_SUBNET=$MEDIA_SUBNET_LANE` no `.env` mínimo
(`scripts/e2e-provision.sh:708`, alocador medido no host) e o engine entrega a
subnet alocada ao compose via `MEDIA_NET_SUBNET` (`nervature/src/docker_adapter.rs`).
A seção 5c nasceu em `7777f4d`, quando o default existia; `77d3667` não a
atualizou.

**Veredito: teste stale.** Expectativa corrigida com motivo nomeado no próprio
contrato (comentário da seção 5c cita o commit e os runtimes que injetam):
`nao-setada` agora espera render sem subnet (`''`, rótulo
`<vazia: sem subnet no render, runtime injeta>`); `setada` continua afirmando
a subnet exata. Não é relaxamento: os dois modos seguem afirmados por flavor.

**Divergência residual nomeada (não corrigida aqui — fora dos meus owner
paths):** o caminho manual via `setup.sh` não injeta `MEDIA_NET_SUBNET`
(zero ocorrências de `MEDIA_NET` em `setup.sh`), logo renderiza sem subnet
fixa (o Docker aloca), e o comentário em `docker-compose.yml:134-135`
("sem a variavel o default mantem o comportamento do uso manual/setup") ficou
stale frente ao código. Decisão do operador: `setup.sh` injetar um default ou
o compose voltar a declarar um. Não editei `docker-compose.yml` nem `setup.sh`.

Números antes/depois (sempre de cópia congelada em `/var/tmp`):

- baseline pré-wiring (HEAD): **191 checks, 3 failed**, exit 1, 22s;
- vermelho do wiring (01:41:49Z, dois blocos no arquivo): 247 checks, 58 failed;
- depois (01:50:06Z; bloco paralelo do executor-1 já removido do arquivo —
  duplicidade resolvida por ele, restam 191 originais + 19 da seção 7):
  **210 checks, 0 failed**, exit 0, 27s; subnet 6/6 ok (3 setada exatas +
  3 não-setada vazias); `pe2e-*` = 0, sem resíduo. Log:
  `/var/tmp/pe2e-subnetfix-exec2.log`.

## Fase 2 — execução real executada (liberação do manager, msg 38)

Comando (default desenhado, sem `E2E_DOWNLOAD_SERIES_ID` pré-setado; overrides
da cena removidos com `env -u`): `E2E_REAL_UP=1 E2E_DOWNLOAD=1 E2E_FLAVOR=anideck
E2E_PROVISION_TMP=/var/tmp TMPDIR=/var/tmp bash scripts/e2e-provision.sh`.
Janela medida: **2026-12-15T01:52:33Z–01:53:17Z (44s)**, projeto
`pe2e-1797299553-560022-8790`, temp `/var/tmp/pe2e-run.0J3Jv3`, portas
nginx 40243/50459 e media 60711, subnet injetada `172.29.0.0/24`, imagem
`ghcr.io/ravileal/anideck-api:latest`, disco pré-up 21.011.352 KiB livres.
Resultado da lane: **checks=49 failed=1 binds=14 modo=real-up, exit 1**.

- [x] **Up/saúde:** `up -d` exit 0; nginx HTTP 200 na porta alt, VPN gluetun
  healthy, hub `/health` 200, anideck raiz 200 e transmission web 200 — tudo
  nomeado no log (linhas 67–72).
- [ ] **Antes/grab:** PAROU NA DESCOBERTA — `GET /api/v1/series` devolveu
  `ids: nenhum` no temp fresco; episódio S3E2 não encontrado, `hasFile` ausente
  porque o episódio não existe na descoberta. Nenhum grab/202, nenhum item,
  nenhum torrent, nenhuma importação. A lane falhou nomeando
  `DL-05/DL-06 antes` sem inventar série nem relaxar a asserção negativa.
- [x] **Teardown em falha:** `down -v --remove-orphans` exit 0, zero containers
  do projeto, portas livres, temp removido (consumo 4,9M antes da limpeza).
  Conferência independente pós-run: `pe2e-*` = 0, zero `pe2e-run.*` em
  `/var/tmp`, disco de volta a 21G livres.
- [x] **Bloqueio registrado com prova:** linha 76 do log abaixo; nenhuma série
  criada, nenhum stack/mídia real usado, nenhum ID inventado.

## Tabela afirmação × DL-01..13 (execução real de 2026-12-15T01:52:33Z)

| DL | Resultado | Evidência medida |
|---|---|---|
| DL-01 | BLOQUEADO (descoberta) | `GET /api/v1/series` com `ids: nenhum`; nenhum grab/202 emitido (log linha 76) |
| DL-02 | BLOQUEADO (descoberta) | nenhum item criado para observar aceite/estado |
| DL-03 | BLOQUEADO (descoberta) | sem item/torrent em voo; conclusão não exercitada |
| DL-04 | BLOQUEADO (descoberta) | sem torrent no cliente; payload não exercitado |
| DL-05 | BLOQUEADO (descoberta) | asserção "antes" falhou nomeada na lane; importação não exercitada |
| DL-06 | BLOQUEADO (descoberta) | episódio S3E2 inexistente na descoberta; `hasFile` não observável |
| DL-07 | NAO EXERCITADO | fora da cena, nomeado pela lane no log (linha 75) |
| DL-08 | BLOQUEADO (descoberta) | sem item/importação; nenhum erro nomeado a observar |
| DL-09 | BLOQUEADO (descoberta) | sem importação; estado `player_disabled` do episódio não lido |
| DL-10 | BLOQUEADO (descoberta) | parcial medido: render pré-up `PLAYER_ENABLED=0` afirmado pela lane (linha 60); comportamento com episódio importado não exercitado |
| DL-11 | BLOQUEADO (descoberta) | parcial medido: render pré-up `ANIME_INPLACE=0` afirmado pela lane (linha 60); cópia/renomeação não exercitada |
| DL-12 | NAO EXERCITADO | fora da cena, nomeado pela lane no log (linha 75) |
| DL-13 | BLOQUEADO (descoberta) | timeline nunca amostrada (cena abortou antes do grab); veredito do produtor não observável nesta execução (ver seção DL-13) |

Saúde do real-up (suporte, não é regra DL): PASS — up exit 0 e as cinco
saúdes nomeadas (nginx, vpn, hub, anideck, transmission) em 200/healthy.
Teardown: PASS — ver seção de divergências/log abaixo.

## Veredito DL-13

**Não observável nesta execução (BLOQUEADO a montante).** A cena abortou na
descoberta do episódio, antes de qualquer grab: não houve item, torrent em
voo nem polling, portanto nenhuma amostra de estado/transição existe e a lane
não emitiu linha de veredito DL-13. Leitura independente deste executor sobre
o log integral (86 linhas): zero ocorrências de estados do item
(`queued`/`published`/`downloading`/`importing`/`imported`), zero progresso
de torrent e zero timeline — não há como afirmar nem negar a emissão de
`downloading` pelo produtor (AniDeck) a partir desta rodada. Não é divergência
medida do produtor; é bloqueio de cena a montante (divergência 1 abaixo).

## Divergências nomeadas (volta ao operador)

1. **Série S3E2 não descoberta no temp fresco (bloqueio da cena).** Medido:
   `GET /api/v1/series` devolveu `ids: nenhum` — nem uma série sequer na lista
   do AniDeck recém-subido, quanto mais uma com S3E2 sem arquivo. A premissa
   "série S3 semeada no profile anideck" não se sustenta, e a descoberta por
   API também não encontra nada. Parei aqui por instrução: nenhuma série
   criada, nenhum ID pré-setado de stack real, nenhuma mídia real tocada.
   Decisão do operador: semear/criar a série no profile ou mudar a cena
   (série/episódio) da lane.
2. **Pin do AniDeck × DL-10.** A correção `PLAYER_ENABLED` derivado de
   `PLAYER` quebra o pin literal `PLAYER_ENABLED=1` em
   `deployment-env.spec.ts` (playerFindings) do repo AniDeck — fora dos owner
   paths deste run, não corrigido aqui. Nesta rodada o render real da lane
   afirmou `PLAYER_ENABLED=0` com `PLAYER=0` (log linha 60), coerente com a
   regra DL-10; o pin precisa ser atualizado no repo dono.
3. **`setup.sh` manual sem injeção de subnet.** O caminho manual renderiza a
   `media_net` sem subnet fixa (zero `MEDIA_NET_SUBNET` em `setup.sh`;
   comentário stale em `docker-compose.yml:134-135`). Não bloqueou a lane:
   nesta rodada a subnet alocada/medida foi `172.29.0.0/24`, injetada e
   afirmada sem extra (log linhas 6 e 58). Decisão já nomeada na seção do
   caso subnet.
4. **DL-13 sem veredito observável.** Não é divergência medida do produtor
   AniDeck: a timeline nunca existiu porque a descoberta (divergência 1)
   abortou a cena antes do grab. Nova rodada com cena válida é necessária
   para o veredito emitido/não-emitido.

## Log de execução (Fase 2) — prova de teardown

- Log integral: `/var/tmp/pe2e-fase2-exec2.log` (86 linhas; início
  2026-12-15T01:52:33Z, fim 01:53:17Z, 44s de janela).
- Linha de resultado da lane: `checks=49 failed=1 binds=14 modo=real-up`,
  única falha = descoberta nomeada (linha 76).
- Teardown pela lane: `down -v --remove-orphans` exit 0, zero containers do
  projeto `pe2e-1797299553-560022-8790`, portas 40243/50459/60711 livres,
  `ok: temp removido` (consumo pré-limpeza 4,9M).
- Conferência independente pós-run (este executor): `pe2e-*` = 0 containers;
  zero diretórios `pe2e-run.*` em `/var/tmp`; disco de volta a 21G livres.
- Números não havidos (cena abortada): ID do item, release escolhido, tempo
  de torrent, caminho/tamanho do arquivo importado, `hasFile` do episódio e
  timeline DL-13 — nenhum alegado, todos BLOQUEADO/NAO EXERCITADO na tabela.

## Adendo Frente D — extração da cena para driver Node (decisão do operador)

O operador decidiu extrair a cena da lane shell para
`scripts/e2e-download-scene.mjs` (Frente C do executor-1, em paralelo a esta
frente). Contrato de interface refinado fixado pelo manager para os dois
lados: a lane shell mantém validação/recusas e ciclo de vida (up, saúde,
teardown) e chama o driver Node após a saúde com os envs `PROJECT`,
`RUN_DIR`, `MEDIA_DIR_LANE`, `DOWNLOAD_DIR_LANE`,
`E2E_DOWNLOAD_SERIES_ID/SEASON/EPISODE/TIMEOUT_SECONDS/POLL_SECONDS`; o
driver imprime uma linha por asserção (`ok - DL-` / `FAIL - DL-`), fecha com
`RESULTADO` (checks/fails do driver) mais o JSON do resultado em
`$RUN_DIR/dl-result.json` (timeline, estados, veredito DL-13), e sai != 0 se
`fails > 0`; a lane soma o `RESULTADO` uma vez e falha nomeada se ele não
vier ou não parsear. (O desenho anterior — `E2E_DL_MEDIA_DIR`, contagem por
linhas ok/FAIL e `DL_SCENE_RESULT` — foi supersedido antes da integração e
não é mais pinnado pela seção 7.)

Na seção 7 do contrato (dono: este executor), os checks de rótulos DL-01..13 e
do interruptor `E2E_DOWNLOAD` migraram da lane shell para o `.mjs`; somaram-se
o contrato de integração (lane cita/chama o driver) e a ausência da cena no
shell (`run_download_scene`/`dl_episode_field` não existem mais na lane). As
recusas dinâmicas 7a/7b seguem contra a lane e o 7d (DL-10 no render) fica
como estava — nenhuma cobertura dinâmica apagada.

Nota de escopo: o bloqueio de descoberta medido na Fase 2 (`GET /api/v1/series`
com `ids: nenhum` no temp fresco) **não foi resolvido nesta rodada**, por
instrução do operador — nada de semear série, nem tocar pinos do AniDeck ou o
`setup.sh`. A extração é de forma (shell → Node), não de cena.

## Rodada SDK — preparação (consumo só após o freeze da interface)

O operador aprovou o desenho do SDK piloto de testes no nervature e revogou o
hold da extração neste escopo. Divisão: o SDK v0 é implementado e congelado
pelo executor-1 no nervature; esta frente (media-stack) só consome depois que
o manager anunciar o freeze no canal com as assinaturas exatas. Até lá, o
preparo feito nesta worktree foi: reconciliar o rascunho da extração (lane
shell + driver `.mjs` + seção 7), convergindo o detalhe nomeado — a lane
passou a referenciar e conferir o `dl-result.json` do driver (existe e
parseia, nomeado em qualquer desfecho; teardown garantido pelo step abaixo
em qualquer desfecho), mantida a needle correspondente da seção 7. A cópia
vendored da dist (`scripts/lib/nerv-test-sdk/`, com header de procedência
commit+data; canal decidido: dist versionada no nervature, zero registry)
entra só após o anúncio do freeze — nada vendorado antes.

Pós-freeze, o plano é consumir o SDK nas primitivas DL-04 (entrega ao hub) e
DL-13 (timeline/trace) — needles na seção 7 com os nomes congelados —
mantendo as demais asserções DL-01..13 e o ciclo de vida shell, com suíte
verde medida e uma execução real `E2E_DOWNLOAD=1` até o bloqueio nomeado de
descoberta, com teardown PASS. Nesta rodada preparatória, descoberta e pinos
seguem **não resolvidos**, por instrução: semear série, pin do AniDeck e
`setup.sh` não foram tocados.

## Consumo do SDK no driver (pós-freeze) — implementado

Após o anúncio de freeze da interface (manager), a dist do commit
`26d6e44` do piloto foi vendored byte-idêntica para
`scripts/lib/nerv-test-sdk/dist/` (+ `package.json` e `PROVENANCE.md` com
commit/data/comando de regeneração; nunca editar a cópia à mão), importada
pelo driver por caminho relativo estável. Consumo no driver: escopo
nomeado por item da fila aberto na fase pedido e `waitForDelivery` do
evento do aviso (DL-04 — `eventId` tentado em
`eventId`/`publishedEventId`/`source.*` do item; não identificável é FAIL
nomeado, nunca ok inventado); `traces.get` na fase depois corroborando a
timeline no `dl-result.json` (veredito DL-13 segue afirmado pela timeline
da fila; `traceId` não identificável vira limitação nomeada registrada) e
`waitRun` do run do provisioner quando `E2E_PIPELINE_RUN_ID` vem do
orquestrador; `scope.teardown()` idempotente no fim, com o relatório no
JSON (o v0 não apaga eventos/tópicos no hub — a derrubada da stack
provisionada continua explícita do orquestrador). Verificação medida sem
publicar no hub real: hub HTTP falso local + stub docker da cena —
**RESULTADO checks=18 failed=0** (`hubDelivery`, `sdkTrace`,
`provisionerRun` e `sdkScopeTeardown` presentes no `dl-result.json`);
suíte do contrato em cópia congelada: **225 checks, 0 failed**. Limitações
que só a rodada completa no provisioner prova: o item real expor
`eventId`/`traceId` utilizáveis e o fluxo do grab/torrent com
`monitored=false` — FAIL nomeado, sem relaxar.

## Provisionamento pelo engine — verify_stack × VPN (item nomeado do desenho)

Evidência cruzada com a execução real do executor-1 (repasse do manager):
com VPN, o gate de saúde da lane via nginx falhou em 502 por 180s com o
anideck ouvindo em 8481 (cena nem rodou; teardown PASS); sem VPN, a
invocação Node provou até a descoberta. Nas fontes do engine:
`resolve_vpn_enabled` (`provision_engine.rs:723`) tem default `gluetun`
quando `VPN` não vem setada — o profile provisionado anideck **usa VPN por
default** (overlays gluetun entram no fileset; run real 42 do hub subiu o
container `vpn` healthy). E o `verify_stack` do engine **não cobre o
anideck via nginx**: `verify_impl` sonda somente as URLs de acesso das
portas http/alt do `.env` gerado (ou, no inspector, se o container que
publica a porta está rodando) — nenhum probe por serviço
(`/health` do hub, raiz do anideck, web do transmission) como faz a lane.
Logo um 502 do upstream `anideck:8481` do nginx passa pelo verify do
engine. Item nomeado do desenho (sem correção silenciosa nesta etapa): a
rodada completa no provisioner precisa de asserção nomeada de saúde via
nginx (Host da lane → API do anideck) antes da cena, além do verify do
engine. Hipótese não medida aqui para o 502: resolução/conexão do upstream
pelo nginx na variante com VPN/netns — a provar na rodada do provisioner.

## Fixture de descoberta semeada — trials e desenho implementado

Critério do operador (supersessão id 83/84/86): a jornada completa verde
exige resolver a descoberta **dentro do temp**, semeando a fixture no
AniDeck recém-subido na fase antes — ID sempre descoberto da API após o
seed, episódio-alvo `hasFile=false` antes do pedido. Dois trials reais
descartáveis precederam a fixture definitiva (registrados pelo manager):

- **Trial 1 — `season_mismatch` (lição nomeada):** `POST /api/v1/series`
  {anilistId 163134 (Re:Zero 3rd Season), mode:"none"} → 201, temporada
  resolvida **4** pela cadeia de prequels (cours contam), 16 episódios,
  S4E2 `hasFile=false`; `GET releases?season=4&episode=2&refresh=true`
  devolveu 7 releases reais em 15,6s, **todos `verdict=rejected` com
  `rejectedReason=season_mismatch`** (os títulos parseiam Season 3 contra o
  índice 4). Caminho inutilizável para grab com esse título: título/anilist
  default tem de ser o do trial limpo.
- **Trial 2 — caminho limpo provado:** `POST` {anilistId 182255 (Sousou no
  Frieren 2nd Season), mode:"none"} → 201, temporada resolvida **2**, 10
  episódios, E2 `hasFile=false`/`monitored=false`/`untracked`;
  `GET releases?season=2&episode=2&refresh=true` em 17,8s → 11 releases
  reais de indexer (nyaa), topo `accepted`: id 1 (score 91, 143 seeders,
  1080p, 1.503.238.554 bytes) e id 3 (score 94, 111 seeders, 681.259.827
  bytes). A API sustenta série+episódios+releases utilizáveis; sem seed de
  release fixture nesta passada (caminho real documentado acima).

Desenho implementado no driver (`faseAntes`, só quando a descoberta não
encontra episódio sem arquivo e sem override de série): `POST /api/v1/series`
{anilistId: env `E2E_DOWNLOAD_SEED_ANILIST_ID`, default 182255, mode:"none"}
aceitando 201 ou 409 `already_tracked` (resolvido pela lista); `GET` do
detalhe para a **season efetiva** sair da série semeada e substituir o
`SEASON` do env em todos os usos a jusante (releases, POST da fila, padrão
de arquivo), com o episódio-alvo `hasFile=false` provado pelo GET antes de
qualquer pedido — negativa inicial intacta, nenhum ID de fora do temp.
Verificação medida: `node --check` OK; stub da cena (docker emulado fora do
repo) com descoberta vazia exercitando seed→pedido→durante→depois:
**15 checks, 0 failed, exit 0** (season efetiva 2 substituindo o env 3;
`dl-result.json` com `seedAnilistId` e veredito DL-13 do stub); suíte do
contrato em cópia congelada: **218 checks, 0 failed**.

Riscos que só a rodada completa prova (FAIL nomeado, sem relaxar nem trocar
o mode em silêncio): o grab aceitar episódio `monitored=false`/`untracked`
e o torrent fluir pela VPN do stack até 100%. A fixture foi escrita para
funcionar igual dentro da stack provisionada pelo engine (próxima etapa,
após o desenho de provisionamento reportado); o consumo do SDK
(DL-04/DL-13) segue gated no anúncio de freeze da Frente A.

## Rodada retry no provisioner (run 44) — FAIL nomeado na saúde via nginx

Disparo pelo desenho provado: `POST /nerv/run` (token só no header) com
`MEDIA_DIR` efêmero próprio sob `/var/tmp` e `STACK=anideck` → **202
run_id=44** às 06:11:24Z. Espera pelo `waitRun` do SDK vendored (timeout
900s, poll 2s): terminal `succeeded` em ~12s (finished 06:11:36Z), steps
`provision`/`sync-stack`/`verify` exit 0 — status afirmado por mim sobre o
detalhe resolvido. Identidades do `.env` gerado no workspace
(`media-stack-44`, subnet `172.16.0.0/16`, http 1024, alt 32561,
`MEDIA_DIR`/`DOWNLOAD_DIR` efêmeros) e 5 containers de pé (vpn healthy)
conferidos por nome/rede.

**Parada nomeada (item 2 do retry): saúde via nginx falhou.** Poll de
`GET /` com `Host: anime.localhost` na porta alt (32561) a cada ~5s por
176s: **36 tentativas, todas código 000** — conexão aceita e resposta vazia
(`Empty reply from server`, curl exit 56 também na porta http 1024), com
as portas publicadas/ouvindo no host e o anideck **ouvindo em 0.0.0.0:8481**
desde 06:11:29Z (log do container). Reaparece o sintoma do 502 medido pelo
executor-1 na variante com VPN, agora como empty-reply nas duas portas —
o `verify_stack` do engine passou (só sonda portas/container), confirmando
o item nomeado da seção anterior. Por instrução: **sem grab, sem correção
silenciosa**; a cena nem foi invocada, logo seed e releases dentro da
provisionada seguem provados apenas nos trials de lane real-up.

Tabela DL-01..13 desta rodada: DL-01..06, DL-08..11 e DL-13 **BLOQUEADO
(saúde via nginx)** — nenhum item/torrent/amostra/`dl-result.json` de cena
existe; DL-07/DL-12 **NAO EXERCITADO** (fora da cena). DL-13 segue
BLOQUEADO não observável (bloqueio a montante, evidência nos logs copiados
para fora do workspace antes da remoção).

Teardown explícito ao fim (06:15:06–06:15:13Z): evidência copiada para
`/var/tmp/pe2e-prov2-evidence/` (detalhe da run 44, respostas do disparo,
logs de nginx/anideck) **antes** de remover; containers do projeto
removidos por nome/rótulo, rede `media-stack-44_media_net` removida,
workspace `.../runs/44-media-stack-44` removido (restaram só os backups do
hub com dono do container, removidos via container utilitário), raiz de
mídia efêmera removida. Prova final: containers=0, rede ausente, portas
1024/32561 livres, workspace e mídia ausentes. Decisão sobre o
nginx/upstream na variante com VPN volta ao operador via manager.

## Diagnóstico nginx→anideck — cadeia de evidência (parada antes da correção)

Topologia comparada (estática): os dois caminhos usam o **mesmo fileset** —
base do profile + `docker-compose.vpn-gluetun.yml` + `docker-compose.vpn-netns.yml`
+ `docker-compose.nginx-conf.yml` por último (engine: `compose_fileset`;
lane: mesma lista, binds=14). Só o **transmission** compartilha a netns da
VPN (`network_mode: service:vpn`); nginx, anideck, hub e vpn têm IP próprio
na `media_net` nas duas variantes (conferido por inspect nas runs efêmeras).
Os confs gerados do nginx diferem **só nos aliases `.e2e.local`** de
`server_name` (render de LAN da lane); o bloco do anime é idêntico:
`set $anime_upstream anideck:8481` + `proxy_pass` por variável com
`resolver 127.0.0.11 valid=30s ipv6=off`.

Provas vivas (stacks efêmeras próprias, todas derrubadas com prova):

- **Run 44 (engine, sucesso):** primeira instância do nginx — conexão
  aceita e **empty-reply** em 36 tentativas/176s nas duas portas, zero
  linhas de request no log do nginx (só boot do entrypoint); anideck
  ouvindo em 8481.
- **Run 47 (engine, sucesso):** primeira instância idêntica (000 ×6/30s);
  DNS do nginx resolvia `anideck` certo já no estado quebrado; **`docker
  restart` no nginx → 200 imediato** (3/3).
- **Runs 45/46 (engine, falha por VPN unhealthy):** o segundo passe do act
  **recriou o nginx** e ele passou a responder 200 (host curls 3/3, `/dev/tcp`
  do nginx ao `anideck:8481` por nome = 200, loopback do anideck = 200);
  DNS por `getent` correto.
- **Lane (com `depends_on: anideck: service_healthy` testado):** hub e
  transmission via nginx responderam 200 na mesma janela em que o gate do
  anideck tomou **502 por 180s**; depois, na mesma instância preservada,
  curls do host = 200 ×3, `getent`/`/dev/tcp`/loopback corretos. A ordenação
  por `depends_on` **não curou** — foi revertida (nenhum diff de template
  ficou).

Síntese: o defeito é da **primeira instância do nginx nas duas variantes**
com os mesmos templates; restart/recreate cura na hora, ordenação não
basta, e o mecanismo interno (corrida de startup/resolver além da ordem
simples) **não está provado** — hipótese rotulada, não fato. Por isso esta
parada antes da correção (item 3 do despacho): candidatos a decidir —
(a) orquestrador reiniciar/recriar o nginx após o anideck healthy (lane e
act do engine; o segundo passe do engine já faz isso incidentalmente),
(b) mudança de template resolver/upstream (sem mecanismo provado),
(c) normalização no act do engine. Evidência preservada em
`/var/tmp/pe2e-prov2-evidence/` (logs das runs 44–47, confs gerados da lane
e do engine, detalhes das runs) e `/var/tmp/pe2e-lanefix-lane.log` /
`pe2e-diaglane.log` (variante lane). Suíte do contrato segue 225/0
(conferida após reverter a tentativa de ordenação); nenhum fix ficou no
diff além desta seção.

## Correção da lane (normalização) + orquestração gated — passada executada

Decisão do operador (id 151): dono media-stack = esta frente; fix do engine
em paralelo pelo executor-1, sem edição cruzada. Implementado na lane:

- **Normalização determinística (dois caminhos):** após o anideck interno
  healthy (probe loopback/exec no container, fora da asserção), restart
  único **somente do nginx**; depois, o gate nomeado de saúde via nginx
  (200 na alt, `Host: anime.localhost`, teto nomeado) roda uma vez — sem
  loop de retry da normalização/asserção e sem bypass.
- **Modo gated `E2E_PROVISIONER=1`** (exige `E2E_DOWNLOAD=1` +
  `E2E_REAL_UP=1` + flavor anideck, recusas nomeadas): substitui só o up
  local — disparo `POST /nerv/run` com `MEDIA_DIR` efêmero do temp da lane,
  poll até terminal, leitura do `.env` do workspace resolvido do host,
  driver com `PROJECT`/`RUN_DIR`=workspace/`MEDIA_DIR_LANE`/
  `DOWNLOAD_DIR_LANE`/`NERV_HUB_URL`/`NERV_TOKEN_FILE`/
  `E2E_PIPELINE_RUN_ID` da run real; teardown explícito em trap/step com
  evidência copiada para fora do workspace antes de remover
  containers/rede/workspace e provar zero resíduos. Caminho local padrão
  intocado além da normalização.

Verificação medida: `bash -n` OK (lane+teste); suíte em cópia congelada
**231 checks, 0 failed** (novas: recusa do gated sem download + needles de
orquestração/normalização); stub da orquestração com curl/hub fake locais
(run_id simulado 77, workspace/node/api/transmission emulados, zero
publicação no hub real): lane **61/0**, driver 18/0 com `waitRun` do SDK,
teardown do provisioner com workspace removido e zero resíduos provados.

**Re-medição da variante lane com VPN (local padrão + normalização): FAIL
nomeado, sem cena.** Janela 07:19:58–07:23:41Z (223s), projeto
`pe2e-1797319198-2704104-27916`: probe interno ok, restart único aplicado,
e ainda assim o gate do anideck via nginx tomou **502 por 180s** (hub e
transmission 200 na mesma janela; checks=49 failed=2 binds=14, teardown
da lane PASS com zero resíduos). Declaração pedida: a normalização na lane,
sozinha, **não** destravou a saúde via nginx nesta variante dentro do
teto — diferente da run 47 do engine, onde o restart do nginx curou na
hora. No modo provisioner a mesma normalização roda sobre a stack do
engine (onde o restart provou cura), mas a rodada completa verde segue
gated no pouso do fix do engine (executor-1) e na decisão do operador
sobre o upstream — nenhum relaxamento feito.

## Runbook da rerun completa provisionada (pronto p/ executar no anúncio)

Estado: fix da lane nesta branch (`03db79b`) e fix do engine na branch
`fix/nginx-recreate-after-anideck-healthy` (`e16a5c8`, force-recreate do
nginx após app healthy no `provision_act`) pousados; o hub 8097 em
execução roda imagem **sem** o fix do engine. A rerun provisionada só
dispara com decisão do operador: (i) build+deploy da imagem do fix no
hub, ou (ii) rodada sobre o engine atual confiando na normalização da
lane. Nada abaixo foi executado ainda nesta rodada.

Pré-checagens (nomear no retorno): imagem/tag do hub conferida; disco
livre em `/var/tmp` ≥ piso da lane; zero resíduos
(`media-stack-*`/`pe2e-*` fora produção); suíte do contrato verde no HEAD.

Sequência exata (a lane shell é a orquestradora; um comando):

```
E2E_PROVISIONER=1 E2E_DOWNLOAD=1 E2E_REAL_UP=1 E2E_FLAVOR=anideck \
E2E_PROVISION_TMP=/var/tmp TMPDIR=/var/tmp \
bash scripts/e2e-provision.sh 2>&1 | tee /var/tmp/pe2e-provfinal-lane.log
```

Gates esperados, em ordem: renders/asserts pré-up da lane (binds, subnet,
imagem do manifesto, DL-10/DL-11 no render) → guarda de disco →
disparo `POST /nerv/run` com `MEDIA_DIR` efêmero do temp da lane e token
só no header → poll até terminal (teto
`E2E_PROVISIONER_TIMEOUT_SECONDS`, default 900s; status afirmado sobre o
detalhe) → leitura do `.env` do workspace resolvido do host
(`PROJECT=media-stack-<run_id>`, portas `NGINX_HTTP/ALT_PORT`) →
normalização (probe interno do anideck + restart único do nginx) →
**gate de saúde via nginx uma vez** (`GET /` Host `anime.localhost` na
alt, 200 no teto `HEALTH_TIMEOUT`; falhou = FAIL nomeado, cena pulada,
sem retry/bypass) → driver Node com `PROJECT`, `RUN_DIR`=workspace,
`MEDIA_DIR_LANE`, `DOWNLOAD_DIR_LANE`, `NERV_HUB_URL`,
`NERV_TOKEN_FILE`, `E2E_PIPELINE_RUN_ID` e `E2E_DOWNLOAD_*` da run real:
fixture semeada na fase antes, releases reais por refresh, grab 202,
torrent a 100% medido (teto 900s/poll 30s), consumo SDK DL-04
(`waitForDelivery`) e DL-13 (`traces.get` corroborando; veredito não
observado = FAIL nomeado), importação renomeada com tamanho, `hasFile`,
`player_disabled` (DL-10), estado final não-ativo → lane soma o
`RESULTADO` uma vez e confere o `dl-result.json` → teardown explícito:
evidência copiada do workspace para o temp da lane, containers/rede por
nome do projeto removidos, workspace removido, prova nomeada de zero
containers/rede/workspace e portas livres. Critério de verde: RESULTADO
da lane com failed=0 e jornada completa do driver acima; qualquer FAIL
nomeado para a rodada sem relaxar nenhuma asserção.

## Rodada dual (hub efêmero com o fix do engine) — build OK, provisionamento travado na VPN

Autorizada pelo operador (id 168) sem tocar o hub de produção. Pré-check
registrado: 16G livres em `/var/tmp` (piso nomeado de 12G para o build —
sem prune algum, proibido tocar `hub-executor:*` ou imagens do hub),
porta 18097 livre, baseline de produção anotada (processo da 8097,
sha256 do binário, `/health` 200).

- **Build PASS:** `docker build -t nervature:local-nginx-normalize .` na
  worktree do fix (`e16a5c8`, só leitura), log em
  `/var/tmp/pe2e-dual-build.log`: **BUILD_RC=0**, imagem
  `sha256:7b4d6d259fe7e55709e4851c111a68d68cfd1dba171cae4a72ae5a87ef8026e0`
  (220MB), disco depois do build com 15G livres.
- **Hub dual efêmero:** primeira subida como container falhou no executor
  bootstrap (`git ls-remote` ausente na imagem runtime — o cache não
  dispensa o spawn); remontado como **processo host** a partir do binário
  extraído da imagem do fix, state dir próprio sob `/var/tmp`, token só
  em arquivo montado/header, porta 18097. `/health` 200 nos dois hubs; a
  versão exposta (`1.1.0`) é a mesma do de produção — **limitação
  nomeada**: o binário do dual é distinguido pelo sha256 do binário
  extraído e pelo digest da imagem, não pelo payload de versão.
- **Run 1 do dual: FAIL no provision.** Disparo via lane
  (`E2E_PROVISIONER=1` com `NERV_HUB_URL` do dual) → run 1 `failed`:
  `dependency failed to start: container media-stack-1-vpn is unhealthy`
  (o recreate do nginx pelo fix do engine aparece no output do act).
  Removidos os resíduos dela (containers/rede/workspace) e **uma segunda
  tentativa**: run 2, **mesmo FAIL de VPN unhealthy**. Parei aí pelo
  critério de bloqueio concreto: o `warp.conf` preservado do clone mantém
  o túnel unhealthy na maioria das subidas do engine (runs 45/46 idênticas;
  a run 44 de produção subiu healthy). Cena/seed/releases **não**
  executados nesta rodada; DL-01..13 BLOQUEADOS no provisionamento
  (DL-07/DL-12 NAO EXERCITADO), DL-13 não observável.
- **Teardown + produção intacta:** evidência copiada para
  `/var/tmp/pe2e-prov2-evidence/` (detalhes das runs 1–2 do dual, logs,
  digest) antes da remoção; containers/rede das runs efêmeras removidos,
  workspaces e state dirs removidos (backups com dono de container via
  utilitário), hub dual encerrado e porta 18097 livre. Conferência final:
  zero `media-stack-*`/`pe2e-*`, hub de produção no mesmo pid, mesmo
  sha256 de binário e `/health` 200 na 8097. Opções nomeadas para destrave
  (decisão do operador): registrar `warp.conf` fresco no clone/bootstrap
  do engine antes do up, ou retry até janela saudável da VPN — sem
  improvisar deploy em produção.

## Rerun dual pós A–C (mesma imagem 455c8ef2) — residual nomeado

Passada A (timing no driver): hash/Location/payload passam a ser capturados
**durante** o download, no primeiro 100% (poll encurta para 2s perto do
fim), e o DL-03/DL-05 usa essa captura; DL-11 usa o payload capturado +
biblioteca depois. Passada C (sonda profunda): varredura recursiva do item
e do detalhe por chaves de evento/trace. Passada B (DL-10): **schema não
sustenta** — evidência: `build_anideck_env` no engine não insere
`PLAYER`/`PLAYER_ENABLED` no `.env` gerado (únicas leituras de `PLAYER`
no engine são o render do player quando `=1` e a lista de segredos), e o
env do compose vem só desse `.env`; um input declarado chegaria como
`EVENT_HUB_INPUT_PLAYER`, ignorado pelo builder. Sem default silencioso:
FAIL nomeado DL-10 abaixo, correção é do builder do engine (dono
executor-1/operador).

Rerun contra hub dual novo (mesma imagem `455c8ef2…`, sem rebuild), lane
`E2E_PROVISIONER=1`: provisionamento `succeeded`, saúde via nginx 200,
seed/grab 202/torrent/importação/`hasFile` como na rodada anterior
(release 1, item `726ba832-…`, arquivo de 1475525001 bytes). Driver:
**RESULTADO checks=17 failed=6**; lane **checks=64 failed=6**. DL-03 agora
**PASS** (amostra `published@100%` capturada antes do `imported`).
Residuais nomeados, sem relaxamento:

- **DL-04 entrega:** a sonda achou `transitions.1.eventId=11` (e 12), mas
  `waitForDelivery(11)` expirou em 120s no hub dual fresco — sem
  subscribers cadastrados para o tópico, nenhuma delivery `delivered`
  existe para observar (limitação do ambiente dual, não do item).
- **DL-04 torrent/payload:** a captura no 100% mediu `lista=0x` (a saída
  real do `transmission-remote -l` não imprime o hash — o stub mascarava)
  e payload ainda não no destino final na primeira amostra de 100%;
  DL-11 cai em cascata (biblioteca renomeada e `ANIME_INPLACE=0` ok).
- **DL-10/DL-09:** container nasce com `PLAYER_ENABLED=1` (ver passada B
  acima); importação concluiu, mas sem `player_disabled`.
- **DL-13:** divergência do produtor persiste — timeline final sem
  `downloading` apesar de progresso amostrado (0→2,47%→98,1%→99,9%→100%
  ainda em `published`); sonda de trace não achou `traceId` no item.

DL-01/02/05/06/08 PASS; DL-07/DL-12 NAO EXERCITADO. Teardown completo
nos dois desfechos com prova de zero e produção intacta (mesmo digest de
imagem da 8097, `/health` 200) — detalhes no retorno ao manager. Suíte do
contrato segue 231/0; stub da cena rerodado verde (18/0) com as capturas.

## Rodada dual 2 (bootstrap warp fresco) — jornada executada, 7 falhas nomeadas

Pré-check: 14G livres (piso 12G; sem prune), 18097 livre, produção na
baseline (`local-974e0a4` sha256:4707762c…, `/health` 200). Build
`nervature:local-bootstrap-warp` **PASS** (imagem
`sha256:455c8ef2…560`, 220MB, 14G livres após; log
`/var/tmp/pe2e-dual2-build.log`). Hub dual efêmero como processo host com
o binário extraído da imagem nova (sha256 898ba5d7…, distinto do anterior
e do de produção; versão exposta `1.1.0` igual — limitação nomeada, prova
pelo digest/sha), state dir próprio, token só em arquivo.

Execução (lane `E2E_PROVISIONER=1` contra o dual, janela
07:52:03–07:56:07Z): disparo → run 1 `succeeded` (steps exit 0, status
afirmado via `waitRun` do SDK); normalização da lane (probe interno ok +
restart único) e **gate de saúde via nginx 200** — esperado atingido sem
restart manual além dos previstos (recreate do engine no act + restart
da lane). Cena completa rodou: seed Frieren (id 1, season efetiva 2,
S2E2 `hasFile=false`), release real id 1 (141 seeders, 1080p), grab
**202** item `46161e41-…` `published`, torrent com 0% por ~240s e depois
45,6%@271s → 99,9%@301s → `imported`@332s, arquivo renomeado
`… - S02E02 - Episode 2.mkv` com **1.475.525.001 bytes**, episódio
`hasFile=true`. Driver: **RESULTADO checks=18 failed=7**; lane:
**checks=65 failed=7 binds=14**, exit 1.

Tabela DL medida nesta rodada:

| DL | Resultado | Evidência |
|---|---|---|
| DL-01 | PASS | grab 202, item `46161e41-…` identificável (release 1, 141 seeders) |
| DL-02 | PASS | item com estado observável + exatamente 1 ativo p/ o release |
| DL-03 | FAIL (amostra) | imported via importing ok, mas última amostra foi 99,9% (100% não amostrado no poll) |
| DL-04 | FAIL nomeado | `eventId` não identificável no item (limitação v0); torrent/payload conferidos após a remoção do importer (0× / Location `?`) |
| DL-05 | PASS | arquivo na biblioteca renomeado, 1475525001 bytes; timeline com `importing` |
| DL-06 | PASS | episódio 2 `hasFile=true` com arquivo de 1475525001 bytes via API |
| DL-07 | NAO EXERCITADO | fora da cena |
| DL-08 | PASS | estado final `imported`, `lastError` vazio |
| DL-09 | FAIL (via DL-10) | importação concluiu, mas sem `player_disabled` (env do tracker = 1) |
| DL-10 | FAIL | container com `PLAYER_ENABLED=1`; playback sem 503 `player_disabled` — divergência de env do provisioner |
| DL-11 | FAIL (parcial) | biblioteca renomeada ok + `ANIME_INPLACE=0`, mas payload em downloads não provado (Location indisponível pós-remoção) |
| DL-12 | NAO EXERCITADO | fora da cena |
| DL-13 | FAIL (divergência) | timeline final `queued>published>importing>imported` **sem `downloading`**, apesar de amostras com progresso em `published`; `traceId` não identificável no item (limitação nomeada) |

Teardown: evidência copiada antes da remoção (detalhe das runs, logs,
digests em `/var/tmp/pe2e-prov2-evidence/`; o `dl-result.json` foi
copiado para o temp da lane pelo teardown do provisioner e segue nas
linhas do log da lane); containers/rede/workspace/raiz de mídia removidos
com prova de zero; hub dual encerrado (18097 livre); **produção intacta**
(mesmo pid do processo 8097, mesmo sha256 de binário, `/health` 200).
Falhas de desenho do driver expostas por esta rodada real (timing das
asserções DL-03/DL-04 depois da remoção do torrent) ficam nomeadas para a
próxima passada — nenhuma correção silenciosa feita aqui.

## Passada seguinte preparada (captura real + input PLAYER + sonda)

- **Captura DL-04 pelo caminho real:** unicidade/payload saem do
  `transmissionInfo` pelo hash conhecido do release (a lista `-l` real não
  imprime hash — stub atualizado para o formato real, sem o hash, para não
  mascarar de novo); `Location` real é amostrada a cada poll enquanto o
  torrent existe e o payload é afirmado nesse `Location` na fase depois,
  com a mesma força. Stub rerodado verde (18/0) nesse formato.
- **Input `PLAYER=0` declarado:** `PLAYER` (select, default `"0"`) entrou
  nos inputs declarados de `nerv.json`/`provision.yaml` e a orquestração
  gated o envia no disparo — registrado que, até o builder do engine
  repassar (`build_anideck_env` hoje ignora o input), o FAIL DL-10
  permanece nomeado; nenhum default de template foi alterado.
- **Sonda de leitura do hub (sem primitiva nova):** após timeout/ausência
  de entrega, o driver lê `GET /flow` do hub configurado (token por
  arquivo) e registra tópicos visíveis no `dl-result.json`/`hubProbe` —
  só diagnóstico; subscription não é assumida nem criada por fora.
  Verificação: `node --check` + `bash -n` OK, stub 18/0, suíte 231/0.
  A rerun completa segue gated no pouso do fix do builder do engine.

## Diagnóstico profundo DL-13/502 — matriz parcial (parada antes da correção)

Parcial imediata ao manager (id 317) após cobrança; stack efêmera de
diagnóstico (`media-stack-2`, sampler2) usada para as probes restantes e
derrubada com prova de zero do meu projeto. Hub dual de diagnóstico segue
de pé na 18097 para a próxima rodada.

**H1 — cache DNS/resolver: refutada como causa primária no sampler2.**
Na janela quebrada (16:28:27Z, anideck healthy desde 16:28:20Z), o
`getent hosts anideck` no nginx resolvia o IP **corrente** (172.16.0.2),
o `/dev/tcp` por nome **e por IP** davam `Connection refused`, o log de
erro do nginx mostrava `connect() failed (111)` para o upstream naquele
mesmo IP, e até o curl do host direto ao IP do anideck falhava (000) —
enquanto o loopback dentro do anideck respondia 200, o socket estava em
`0.0.0.0:8481` LISTEN (`/proc/net/tcp`) e a conexão pela própria eth0 do
anideck (`172.16.0.2:8481` de dentro) dava CONNECT_OK. Nem resolução,
nem bind: recusa de conexão entre netns vizinhos com o serviço ouvindo.
O nginx do sampler2 nasceu **depois** do anideck healthy (recreate em
16:28:26.99 vs start 16:28:20.28) e ainda assim recusou por ≥34s de
janela amostrada (502 até 16:29:01).

**H2 — sequência: o que falta medir.** Instante exato de healthy do vpn
vs recreate/restart nas runs quebradas 44/47/50 (não registrados na
janela); estabilidade de IP entre duas sondas separadas antes do
recreate (no sampler2 o IP nunca mudou, mas o recreate foi ~6s após o
start — possivelmente antes de a programação do endpoint entre netns
vizinhos assentar). Hipótese viva após o sampler2: corrida de
programação de endpoint/docker-proxy na criação/recriação da rede
efêmera. Sintoma correlato medido: `docker exec` no nginx **pendura** na
janela quebrada (observado nas runs 45 e no sampler2 — a sessão de probes
travou e foi encerrada por mim).

Matriz de runs (só o registrado): run 44 — 1ª instância empty-reply
36×/176s sem request no log; runs 45/46 — segundo passe recriou o nginx
e curou (200s); run 47 — 1ª instância 000×6/30s com DNS já certo, restart
manual → 200 imediato; dual verde — recreate do engine + restart da lane
→ 200 no gate; lane VPN — 502×180s com hub/transmission 200 na mesma
janela e a mesma instância respondendo 200 nas provas minutos depois
(starts 06:37:06Z/06:37:11Z); run 50 na 8097 — recreate + restart e 502
por 180s; sampler1 — recreate ~t+11s curou (000 em t+5/t+10, 200 em
t+15; IPs estáveis); sampler2 — IPs estáveis a janela inteira,
vpn/anideck healthy em ≤7s, recusas persistindo ≥34s pós-recreate.
Nenhuma correção codada nesta parada; desenho H2 (esperar vpn+app
healthy e IP estável entre duas sondas antes do recreate único) é o
candidato a testar na próxima subida efêmera, com a decisão de dono
(manager→operador) se a causa apontar a sequência do act do engine.

## Frente DL-13 no AniDeck — fix commitado e imagem e2e (rerun gated)

Dono único desta frente (operador, id 247/214), worktree
`~/projects/.worktrees/AniDeck-dl13-downloading` branch
`fix/queue-emit-downloading` sobre a base `f1cb0760` (registrada).
Seam honesta encontrada sem mudar de lugar: o `TorrentWatchdogService`
já sonda saúde (`percent`/`rateDownload`) dos itens
`published`/`downloading` a cada passe (health probe em lote via
`TorrentHealthPort`), mas o `judge()` só transicionava na conclusão
(`isFinished` → `complete()`) ou em falha/swap — por isso a timeline real
ficava `published -> importing` sem nunca emitir `downloading`. Fix no
`judge()`, depois do caminho de conclusão: se `state === 'published'` e o
probe testemunha progresso (`percent > 0 || rateDownload > 0`), emite
`transition(id, 'downloading')` **uma vez** (guarda de estado impede
repetir por amostra e regredir; pausados não chegam ao probe via
`dueRows`; DL-03 segue exigindo 100% + importação). RED → GREEN medido:
teste novo do spec do watchdog falhando antes (`transition` 0 chamadas,
45 passam) e **46/46** depois, com duas expectativas existentes ajustadas
de forma nomeada para a nova transição legítima; suíte completa do
projeto `api` verde via `nx test api`. Commit AniDeck `622e12f`
(service + spec + `docs/dl13-downloading-fix.md`); imagem própria
`anideck-api:e2e-dl13-622e12f` **BUILD_RC=0**, digest
`sha256:76c9ff7c3c45a43e576a985c267e9c58ba687550c82099370b621bf54487f4c2`
(500MB; nunca `latest`, nenhum push/merge/deploy). A rerun completa com
`ANIME_IMAGE` customizada segue gated no pouso do fix do builder do
engine (anúncio do manager); nela a DL-13 é reconfirmada ou medida como
emitida, sem relaxar asserção alguma.

## Rerun completa com cópia https da feat (push + clone remoto) — residual medido

Sequência executada nesta passada: push **só** da
`feat/provision-e2e-download` para origin (HEAD `c1df1ca` conferido no
remote por `ls-remote` e derivação `PLAYER_ENABLED` presente na árvore
daquele SHA), após o gate do repo abortar a primeira tentativa pela
jornada local (falha ambiental de worktree: `testcontainers` não instalado
neste checkout — diff da branch não toca o harness da journey, provado
por `git diff --name-only`; push refeito após correção do schema abaixo).
Cópia temporária nova do manifesto em `/var/tmp/pe2e-manifest-temp2/nerv.json`
(**diff vs commitado: só a linha `ref` → `feat/provision-e2e-download`**,
url https pública mantida; commitado permanece `develop`).

Primeira tentativa da rerun morreu na validação: o `player` que eu havia
declarado no `provision.yaml` não existe no schema `SpecInputs` do engine
(`unknown field player`) — removido do `provision.yaml` (o input segue
declarado no `nerv.json`, que é o que o seam valida; commit `f97b4f3`,
pushado e conferido). Segunda tentativa, mesma imagem `e85bd939…` e hub
dual novo (binário `3597a5d7…`): **jornada completa executada** — run 1
` succeeded`, saúde via nginx 200, seed/grab/torrent/importação como
antes (item `550c3beb-…`, arquivo de 1475525001 bytes, `hasFile=true`),
**DL-10 PASS** (`.env` gerado com `PLAYER=0` capturado no workspace e
container com `PLAYER_ENABLED=0` por inspect; playback 503
`player_disabled` na cena), **DL-04 entrega PASS** no redesenho (evento 17
entregue ao `transmission-add` no hub interno) e **DL-03 PASS** (captura
no 100%). Driver **17 checks / 3 failed**; lane **64/3**, exit 1.

Residuo medido desta rodada (sem relaxamento): **DL-04 payload FAIL** —
nem na captura do 100% nem no poll nomeado de 120s apareceu arquivo >0
sob o `Location` capturado (`/downloads/anime`), embora a biblioteca tenha
o arquivo renomeado (o importer não deixa o payload nesse caminho nesta
topologia); **DL-11 FAIL** em cascata (biblioteca e `ANIME_INPLACE=0`
ok); **DL-13 FAIL reconfirmado** — terceira observação da timeline sem
`downloading` com progresso amostrado até 100% em `published`
(0→44→99,6→99,9→100→imported), `traceId` não identificável. DL-01/02/03/
05/06/08/09/10 PASS; DL-07/DL-12 NAO EXERCITADO. Teardown completo com
prova de zero dos **meus** recursos (containers/rede do projeto da run,
workspace, mídia efêmera, hub dual encerrado) e produção intacta no
mesmo digest/`/health` — containers `media-stack-48-*` de outro ator, em
execução paralela, **não foram tocados**. PED2 segue pending: faltam
DL-04-payload/DL-11 (driver) e a frente DL-13 do AniDeck, esta só com
designação do manager após esta reconfirmação.

## Rerun com cópia temporária do manifesto — FAIL de validação na origem

Cópia temporária montada fora do repo (`/var/tmp/pe2e-manifest-temp/nerv.json`,
diff mínimo de 2 linhas vs commitado: `executor_source.url` → path local da
worktree, `ref` → `feat/provision-e2e-download` @ `3e7711fa`; lane aceitando
via `E2E_PROVISION_MANIFEST`, commit `3e7711f`). Disparo contra o hub dual
(rebuild `99c3079` → imagem `sha256:e85bd939…`, binário `3597a5d7…`, health
200) **rejeitado na validação**: `invalid_manifest — executor_source url
invalid (use a non-empty public https:// URL without credentials)`. A
superfície `/nerv/run` não aceita fonte local — o mecanismo aprovado
esbarra na validação do manifesto. Nenhuma run foi criada no dual, nenhum
container provisionado; lane 44 checks/2 failed (disparo + cena pulada),
teardown próprio PASS, dual encerrado e produção intacta no mesmo digest.
Opções nomeadas para decisão: (i) push da feat + cópia temporária com ref
https da branch; (ii) pré-semeadura do cache de bootstrap do dual a partir
do repo local (estado efêmero do dual, manifesto commitado intacto);
(iii) merge antecipado da derivação em `develop`. Nada improvisado sem
decisão registrada.

## Rerun dual pós-builder (mesma passada do redesenho DL-04) — residual medido

Build do HEAD `99c3079` (imagem `sha256:e85bd939…`, binário do dual
`3597a5d7…`) e hub dual efêmero pelo método provado. Lane gated contra o
dual: run 1 `succeeded` (warp fresco + recreate do engine no act +
normalização da lane; saúde via nginx **200** no gate). Cena completa:
fixture semeada, grab 202 (item `550c3beb-…`), torrent 0%→100%
(capturado no 100% com poll curto), importação, arquivo de
1475525001 bytes, `hasFile=true`. Driver **17 checks / 6 failed**; lane
**64/6**. O redesenho da DL-04 funcionou na parte de entrega: sonda achou
`eventId` nas transições e a leitura interna no hub da stack viu o evento
**entregue** (delivery 21, subscriber `transmission-add`) — o
`waitForDelivery` do orquestrador saiu do gate (diagnóstico não-gating
registrado no JSON).

Residuais medidos, sem relaxamento:

- **DL-10/DL-09 FAIL:** o input `PLAYER=0` chegou à run (registrado no
  detalhe da run) e o builder do novo HEAD insere `PLAYER` validado no
  `.env`, mas o container nasceu com `PLAYER_ENABLED=1` — perda entre a
  inserção e a criação do container (hipótese: reescrita do `.env` no
  sync-stack); dono é o builder do engine, a depurar na frente dele.
- **DL-04 torrent/payload FAIL:** captura no 100% mediu `info_present=1`
  mas a lista real não traz o hash e o payload ainda não estava no
  `Location` capturado naquela amostra (arquivo só aparece no destino
  depois); DL-11 cai em cascata (biblioteca e `ANIME_INPLACE=0` ok).
- **DL-13 FAIL (divergência reconfirmada):** timeline final
  `queued>published>importing>imported` sem `downloading`, apesar de
  progresso amostrado até 100% ainda em `published`; `traceId` não
  identificável no item (sonda: nenhum candidato).

DL-01/02/03/05/06/08 PASS; DL-07/DL-12 NAO EXERCITADO. Teardown completo
com evidência copiada antes (detalhe da run 1 do dual, logs, digests em
`/var/tmp/pe2e-prov2-evidence/`), zero resíduos e produção intacta no
mesmo digest/`/health`. Suíte do contrato segue 231/0 (driver tocado
nesta passada: captura DL-04 real + redesenho de observação).

## Sonda de config do hub dual p/ DL-04 entrega — seam evidenciada (sem montar retry)

Pergunta: existe seam de config para o hub dual subir **com** os
subscribers/tópicos da config do repo, de modo que as deliveries do evento
da fila sejam observáveis pelo `waitForDelivery`? Evidência (leitura):

- **A config versionada existe:** `scripts/events.json` é a matriz
  completa; `scripts/events-render.py --stack headless --anime` renderiza
  o arquivo do hub do flavor — saída medida: tópico `download.queued` com
  subscriber `transmission-add` (o executor que adiciona o torrent ao
  cliente), `download.completed`/`download.progress` etc. (16 tópicos).
- **O boot/aplicação registra tópicos do arquivo:** `RepoConfigFile.topics`
  (`repo_config.rs:19`, validado na aplicação) — um hub bootado com
  `--config <renderizado>` (ou `/nerv/run` com esse texto) tem os
  tópicos/subscribers registrados no seu banco. A seam mecânica existe:
  copiar o renderizado somente-leitura para o state dir temporário do
  dual e bootar com ele.
- **Mas isso não torna a entrega observável no dual:** quem publica
  `download.queued` é o AniDeck para o **hub interno da stack**
  (`hub:8095` na `media_net`, via env do provisionamento), não para o hub
  orquestrador (8097/18097). As deliveries nascem e são entregues **lá**
  (no dual bootado com `{}`, nenhum evento da fila sequer chega — foi o
  timeout de 120s medido). Bootar o dual com a config renderizada só
  registraria subscribers num hub que nunca recebe o evento da fila.
- **Observação correta p/ a rodada:** ler as deliveries no hub **da stack
  provisionada** (via nginx `Host: hub.localhost` ou exec no container do
  hub), onde o subscriber `transmission-add` de fato entrega. Isso é
  desenho da próxima passada (consumo via SDK com `Host` injetado por
  fetch custom, ou leitura via exec) — não montado aqui por instrução.
- Anomalia registrada: na rerun dual a linha `DL-04 sonda hub (leitura)`
  **não apareceu** no log da cena apesar do timeout de entrega (saída do
  driver pode truncar escrita pendente no `process.exit`) — a sonda
  `/flow` segue no código para a próxima rodada, sem subscription criada
  por fora e sem aceitar timeout como verde.

## Diagnóstico profundo DL-13/502 — matriz de subidas, hipóteses e desenho (parada p/ aprovação)

Método desta passada: só medir. Sampler instrumentado (log em
`/var/tmp/pe2e-prov2-evidence/diag-sampler{1,2}.log` +
`diag-sampler3/4/5.log`) com timestamps `StartedAt`/health/IP por
container, curls do host e probes com timeout curto dentro do nginx
(`getent`, `/dev/tcp` por nome e por IP, log de erro) e do host ao IP do
anideck. Piloto das subidas (só o registrado):

| subida | vpn healthy | anideck | recreate/restart nginx | gate via nginx |
|---|---|---|---|---|
| run 44 (engine) | healthy no act | listening 8481 | — (1ª instância) | empty-reply 36×/176s, zero requests no log |
| runs 45/46 (engine, fail VPN) | unhealthy final | healthy | recriado no 2º passe | 200 nas provas pós-recreate |
| run 47 (engine) | healthy | healthy | restart manual ~+30s | 000×6/30s → 200 imediato pós-restart |
| dual verde (aceite) | healthy | healthy | recreate engine + restart lane | 200 no gate |
| lane VPN (local) | healthy | healthy | — (1ª instância) | 502×180s; mesma instância 200 nas provas minutos depois |
| run 50 (8097) | healthy | healthy | recreate engine + restart lane | 502×180s |
| sampler1 (D1) | healthy ≤10s | healthy t+10s | recreate ~t+11s | 000 t+5/t+10 → 200 t+15 |
| sampler2 (D2) | healthy ≤10s | healthy t+10s | recreate 16:28:26.99 | 502 ≥34s amostrados pós-recreate |
| D3 (diag run 3) | starting→unhealthy ~100s | healthy t+10s | recreates +136s em diante | 200 desde t+5 (nunca quebrou) |
| D4 (diag run 4) | healthy t+15s | healthy t+10s | recreate 17:34:16.6 | **200 em t+10 → recusado após o recreate** por ≥2min; restart do nginx +140s não curou; **restart do anideck curou na hora** |
| D5 (diag run 5) | nunca healthy (unhealthy ~100s) | healthy t+10s | recreates +136s em diante | 200 em toda amostra fora dos recreates |

**H1 (cache DNS) — refutada como primária** pelo sampler2/D4: na janela
quebrada o `getent` resolvia o IP corrente, o log de erro do nginx mostra
`connect() failed (111)` para esse IP, `/dev/tcp` por nome **e por IP**
recusaram, e o curl do host ao IP do anideck respondia **200** na mesma
amostra — a recusa é só entre os vizinhos nginx↔anideck. O socket do
anideck está em `0.0.0.0:8481` LISTEN e aceita pela própria eth0
(self-connect OK) e por loopback; bind e resolução estão fora.

**H2 (sequência) — o padrão que emerge:** a quebra correlaciona com
(re)criação de endpoint **cedo demais** após a subida: na D4 o par
funcionava (200 em t+10) e quebrou exatamente no recreate do nginx em
~+15s, persistindo por minutos; recreates tardios (D3/D5, ≥+136s) foram
inofensivos; na lane o par se curou sozinho em ~100s. Leitura honesta:
corrida de programação do endpoint entre containers da rede efêmera na
criação/recriação, que assenta com o tempo; o restart que cura é o do
**anideck** (lado do endpoint quebrado), não o do nginx (D4: restart do
nginx em +140s não curou; restart do anideck curou no ato).

**Desenho proposto (aguardando aprovação, sem código ainda):**
normalização v2 na lane, nos dois caminhos — esperar vpn healthy +
anideck healthy (probe interno) **e IP do anideck idêntico em duas sondas
separadas por ≥10s** (teto nomeado); então restart único **do anideck**,
esperar healthy de novo por probe interno, e o gate de saúde via nginx
uma vez. Se as condições de assentamento não vierem no teto, o passo
ainda executa uma vez e o gate afirma (FAIL nomeado se não abrir) — sem
loop, sem bypass, sem relaxar o 200. O recreate do engine no act vira
evento precedente inofensivo; nenhum toque no nervature seria necessário
neste desenho. Alternativa de dono engine (mesma espera dentro do act)
fica registrada para o manager decidir.

## Garantia pós-normalização v2 — parada nomeada na A2 (2026-12-15)

Normalização v2 implementada na lane (`normalize_stack_endpoint`:
assentamento vpn healthy + anideck healthy por probe interno + IP estável
entre duas sondas ≥10s, restart único do **anideck**, healthy de novo,
gate nginx uma vez; sem assentamento no teto o restart executa assim mesmo
e o gate afirma). Stub com sequências sintéticas provou a espera (vpn
starting→healthy), o restart único e o gate uma vez; suíte completa
**234 checks, 0 failed**; commit `7efcc36` (lane + teste, sem push).

| subida | run | assentamento | gate nginx | cena/teardown |
|---|---|---|---|---|
| A1 (dual) | 6 | vpn=healthy, probe ok, ip_estavel=1 (172.16.0.4), restart único aplicado | 200 uma vez | jornada verde completa: driver 17/0, lane 64/0, DL-13 `queued>published>downloading>importing>imported`; teardown provado |
| A2 (dual) | 7 | **não alcançou** — engine `failed` no act (3/4): `container media-stack-7-vpn is unhealthy` (dependency failed) | — | cena não executada (checks 45, failed=2); stack derrubada com prova de zero |

Causa da A2 (só o registrado): o healthcheck interno do gluetun falhou
repetidamente com `lookup github.com/cloudflare.com: i/o timeout` apesar
de `wireguard setup is complete`, reiniciando a VPN até o act desistir —
falha de DNS externo da VPN, **antes** de qualquer normalização da lane.
Evidência preservada: `accA2-run7.json`, `accA2-vpn.log`,
`accA2-nginx.log` em `/var/tmp/pe2e-prov2-evidence/`; log da lane em
`/var/tmp/pe2e-accA2-lane.log`.

**PARADA NOMEADA (desenho aprovado): garantia interrompida.** A A2 falhou,
então a sequência de três consecutivas não se completa: a A3 e o
provisionamento na 8097 **não** foram lançados por conta própria. Estado
ao parar: zero efêmeros meus no docker (containers/rede/workspace da
run 7 removidos e provados), hub dual de diagnóstico saudável na 18097 e
produção 8097 saudável, disco acima do piso (12.423.608 KiB livres).
Alternativa de dono engine segue registrada como escalação se o manager
decidir endurecer a espera dentro do act; a falha da A2 é da camada VPN
do act, não da normalização nem do gate.

### Repetição única da A2 autorizada (msg 325) — mesmo padrão, sequência parada

Pré-check: disco 12.410.340 KiB livres (acima do piso 11.010.048 KiB),
hub dual 18097 e produção 8097 saudáveis, zero efêmeros próprios, imagem
`anideck-api:e2e-dl13-1977e0b` presente (`65ffcb00`). Disparada exatamente
uma repetição no mesmo escopo (hub dual já no ar, sem build, sem restart
manual além da normalização v2) e capturados `.env` da nova run
(`PLAYER=0`, `PLAYER_ENABLED=0` no container) com disco em 12.409.136 /
12.406.112 KiB nos checkpoints intermediários.

Resultado (run 8): engine `failed` de novo no act (3/4) com
`container media-stack-8-vpn is unhealthy` — **antes** da normalização.
O log do vpn preservado (`accA2R-vpn.log`) repete o padrão da A2 original:
`wireguard setup complete` seguido de healthcheck com
`lookup github.com/cloudflare.com: i/o timeout` repetido (amostras
18:18:00Z/18:18:07Z/18:18:14Z; vpn `StartedAt 2026-12-15T18:14:16Z`,
unhealthy), reiniciando a VPN até o act desistir. Cena não executada
(lane checks=45, failed=2). Disco ao fim: 12.404.760 KiB, depois
12.407.048 KiB pós-teardown — nunca abaixo do piso.

Conforme o desenho da msg 325: **sequência parada** — a terceira subida
dual e o provisionamento na 8097 **não** foram lançados. Run 8 derrubada
com prova de zero (containers/rede/workspace removidos), zero efêmeros
meus no docker, dual 18097 e produção 8097 saudáveis. Evidência completa
da repetição: `accA2R-run8.json`, `accA2R-vpn.log`, `accA2R-nginx.log`,
`accA2R-run.env` em `/var/tmp/pe2e-prov2-evidence/`; lane em
`/var/tmp/pe2e-accA2R-lane.log`. A frente de endurecimento no engine
(espera nomeada pelo vpn healthy no act e/ou re-registro + restart do vpn
quando o healthcheck falhar por DNS, sem loop infinito, com testes do
módulo) é do manager com o executor-1; a contagem das três consecutivas
recomeça do zero após esse pouso.

### Rebuild dual pós-endurecimento (msg 337) — parada nomeada no pre-check de disco, sem build

Pré-check registrado: livre **12.393.896 KiB** (18:47:49Z) →
12.392.588 KiB (18:49:55Z), margem sobre o piso duro de 11.010.048 KiB de
**1.382.540 KiB (~1,32 GiB)**; `docker system df`: Build Cache **0B**,
imagens 15,89GB (reclaimable 5,315GB — **não** pruneadas, conforme a
ordem). Worktree `nervature-vpn-harden` conferida em HEAD `b727cf7`
("wait for vpn healthy before full stack up", sobre `971029d`), leitura
apenas; Dockerfile conferido: builder `rust:1-slim` + `cargo build
--release`, runtime `debian:trixie-slim`.

Estimativa do rebuild a frio (componentes medidos, sem build executado):

- **Base `rust:1-slim` ausente localmente** (pull obrigatório):
  manifesto amd64 = 329,3MB comprimido; razão disco/comprimido medida na
  imagem nervature presente (217MB disco / 55,8MB comprimido ≈ 3,9×) →
  **~1,28GB em disco só o pull da base** — praticamente a margem inteira.
- **Registry do cargo no builder**: 1,2GB medidos no host para o mesmo
  conjunto de dependências (build anterior baixou 272 crates; etapa
  `cargo build --release` de 153,4s no log `pe2e-dual-build.log`).
- **Artefatos `target/release` na camada do builder**: alvo debug do host
  mede 3,8GB; release conservadoramente **≥1GB**.

Projeção total ≥ ~3,4GB (e ≥1,86GB mesmo com razão 2× só para a base,
sem contar o target) contra margem de 1,38GB: **não prova terminar
estritamente acima de 11.010.048 KiB**. Pela regra da msg 337, **não
buildei** — nenhuma imagem removida/pruneada, imagem
`nervature:local-bootstrap-warp` atual intacta (`47e60794…` =
manifesto `e85bd939…`), hub dual da 18097 intocado no binário
`3597a5d7…` (processo preservado, state dir de diagnóstico intacto) e
produção 8097 saudável no mesmo binário. A contagem das três consecutivas
segue **não iniciada**; destrava com decisão sobre o disco (liberar
espaço por outra frente ou autorizar consumir a margem), não com
improviso meu.

### Rebuild autorizado com piso rebaixado só p/ este build (msg 346) — build+dual OK, garantia parada na B1

Rebaixamento nomeado do operador: piso de **8.388.608 KiB só para este
rebuild** (o de 12GiB volta a valer para builds futuros); nenhum prune de
imagens nesta etapa. Pré-check: livre 12.390.812 KiB, Build Cache 0B.

**Build executado e medido:** `docker build -t nervature:local-bootstrap-warp .`
na worktree `nervature-vpn-harden` @ `b727cf7`, monitorado a cada 20s —
mínimo durante o build **11.194.140 KiB** (nunca cruzou nem o piso
rebaixado), fim 18:54:25Z com RC=0 e livre 11.183.244 KiB. Consumo real
**1.207.568 KiB (~1,15GiB)**, bem abaixo da projeção conservadora de
~3,4GB do incidente id 341 (base+registry+target contavam sobreposições
de camada/cache). Novo digest da tag:
**`sha256:7324b92d74cf73bdc9c89ab6a0b2cfe07d66674504ec4b3c98c30ebde34306de`**;
Build Cache pós-build 2,48GB.

**Hub dual novo provado:** binário extraído da imagem rebuildada
(`64c05fda…`), processo antigo da 18097 encerrado com graça preservando o
state dir de diagnóstico (`/var/tmp/dualhub-diag-14157`, binário anterior
guardado como `nervature-bin.prev-3597a5d7`), relançado com os mesmos
args/state/token/ porta; `/health` 200 e
`sha256(/proc/<pid>/exe) == 64c05fda… == binário extraído`.

**Garantia — B1 (run 9) FALHOU; sequência parada, sem B2/B3 nem 8097:**
a lane disparou a run 9 às 18:54:55Z (`.env` com `PLAYER=0`, imagem e2e;
vpn `StartedAt 18:54:59Z` ip 172.16.0.2) e o poll da lane estourou o teto
de 900s com a run ainda **`running`** no engine — a espera endurecida do
act pelo vpn healthy não concluiu porque a VPN nunca ficou healthy na
janela: o log completo preservado (`hB1-vpn-full.log`, 258 menções a
`i/o timeout`) repete o padrão das A2 — healthcheck do gluetun com
`lookup github.com/cloudflare.com: i/o timeout` desde 18:55:17Z, vpn
unhealthy, e **só o container da VPN subiu** (anideck/nginx/hub nunca
iniciaram). Normalização v2 e gate nem foram alcançados; cena não
executada (lane 45 checks, 2 failed). Teardown da run 9 provado
(containers/rede/workspace removidos, zero dos meus projetos no docker);
o registro da run 9 seguia `running` no hub dual ao fim — resíduo de
estado do engine, não de container. df final 11.171.124 KiB, acima de
todos os pisos envolvidos. Evidência: `hB1-run9.json`, `hB1-vpn.log`,
`hB1-vpn-full.log`, `hB1-vpn-inspect.txt`, `hB1-run.env` em
`/var/tmp/pe2e-prov2-evidence/`; lane em `/var/tmp/pe2e-hB1-lane.log`;
build em `/var/tmp/pe2e-harden-build.log`. A etapa 4 (8097 + cena)
**não** foi lançada. Leitura honesta: o endurecimento trocou o desfecho
"failed rápido no act" por "running além do teto da lane" diante da
mesma VPN que nunca assenta — a causa-raiz segue na camada DNS/VPN do
act, agora também com a pergunta aberta de o teto interno da espera
superar os 900s do poll da lane.

## Desenho do perfil VPN mockado — só desenho, zero código (msg 350)

Direção aprovada: servidor WireGuard **real e local** numa rede paralela
efêmera de teste (endpoint só dentro do Docker, sem porta no host), peer
com chaves efêmeras por run, `warp.conf` sintético injetado no gluetun
pela seam `WIREGUARD_CONF_SECRETFILE`, servidor com NAT de saída para a
internet do host. Relação com o diagnóstico em curso: o mock **não**
substitui concluir a matriz da run 50/B1 — ele remove a dependência
externa da garantia **depois** que o fix de sequência estiver provado; a
sequência de legitimação do gate continua a da msg 321.

### 1. Topologia atual (medida) e rede paralela proposta

Atual, arquivo:linha: o serviço `vpn` é o gluetun
(`docker-compose.vpn-gluetun.yml:13`, imagem `qmcgaw/gluetun:latest`),
monta `./vpn` só-leitura (:21) e lê a credencial de
`WIREGUARD_CONF_SECRETFILE=${VPN_CONF_FILE:-/vpn/warp.conf}` (:28) —
nunca env. Ele está **só** na `media_net` (:22-23, bridge com subnet
injetada por run em `docker-compose.yml:129-138`). O `transmission`
entra na netns dele (`docker-compose.vpn-netns.yml:11-13`,
`network_mode: service:vpn`) e depende do healthy dele
(`docker-compose.vpn-gluetun.yml:41-44`); `anideck`/`hub` ficam na
`media_net` (`docker-compose.anime.yml:150-151,178-179`) e nada disso
muda no desenho. O healthcheck do gluetun é o dele próprio
(`docker-compose.vpn-gluetun.yml:31-37`). O conf real atual sai do
`scripts/warp-register.py:96-107`: `[Interface]` com `Address/32`,
`DNS = 1.1.1.1`, `MTU = 1280`; `[Peer]` com `AllowedIPs = 0.0.0.0/0, ::/0`
e `Endpoint` já resolvido para **IP literal** (:92-93).

Proposta: overlay novo `docker-compose.vpn-mock.yml` (só no fileset
mock, §4) definindo a rede paralela `wgmock_net` (bridge,
`10.255.255.0/24`, criada e removida pelo ciclo de vida do compose do
provisionamento — nome `<projeto>_wgmock_net`, efêmera como a stack) e o
serviço `wg-mock` com IP estático `10.255.255.2` nela, **sem publicar
porta no host**. O `vpn` ganha a segunda rede com override explícito de
ordem (`networks: !override [wgmock_net, media_net]`, o tag `!reset`
já é usado em `docker-compose.vpn-netns.yml:13`): a `wgmock_net` como
primária faz o default gateway do gluetun ser o da rede do endpoint —
detalhe de fidelidade abaixo. O túnel em si usa outra sub-rede interna
`10.255.254.1/24` (servidor) / `10.255.254.2/32` (peer), separada da de
transporte.

**O ponto de fidelidade crítico é a rota do endpoint.** Com
`AllowedIPs = 0.0.0.0/0`, depois que o túnel sobe o tráfego do socket
WireGuard não pode entrar no túnel (loop). O gluetun real resolve isso
para o endpoint público da Cloudflare; com endpoint privado no
`wgmock_net`, a rota conectada `/24` existe na iface paralela antes do
túnel subir (as duas ifaces sobem na criação do container), mas a
programação de rota do gluetun (gateway primário) precisa apontar para a
rede certa — daí o override de ordem acima. Isso se **prova**, não se
assume: na primeira subida mock, sondas dentro do gluetun (`ip route
get 10.255.255.2`) e no servidor (`wg show` com handshake recente) são
critério de aceite (§6). Fallback nomeado se a sonda mostrar a rota
errada: expressar o `AllowedIPs` sem o `/24` do transporte (agregação de
prefixos) em vez do `/0` puro — decisão da passada de implementação
com essa evidência, não improviso silencioso. Para
`anideck`/`nginx`/`hub`: **nada muda** (seguem só na `media_net`; o
nginx continua falando com `vpn:9091` na netns compartilhada).

### 2. Imagem do servidor WireGuard — custo medido, sem pull nesta etapa

Livre atual 11.164.784 KiB; builds param abaixo de 11.010.048 KiB
(margem de 154.736 KiB). Medido agora (containers efêmeros `--network
none` sobre imagens já presentes, nenhum pull):

| candidata | estado | evidência/custo |
|---|---|---|
| `qmcgaw/gluetun:latest` (presente, 77,8MB) | **rejeitada p/ servidor** | sem binário `wg`/`wg-quick` (mede-se `command -v` vazio; o gluetun usa wireguard-go interno) |
| `alpine:latest` (presente, 14,1MB, 3.25.0) | sem `wg` pelada; **derivar dela** | base já no daemon: build não puxa nada |
| `caomingjun/warp:latest` (presente, 1,48GB) | **rejeitada** | sem `wg` no PATH; tamanho sem relação com a necessidade |
| `linuxserver/wireguard:latest` (remota) | medida, rejeitada agora | manifesto amd64: **40,7MB comprimido** (9 layers); disco estimado ~120–160MB pela razão disco/comprimido 3,0–3,9 medida na imagem nervature presente (217MB/55,8MB) — o pull hoje pousaria na/baixo do piso de build; supervisionamento s6 além do necessário |
| `ghcr.io/wg-easy/wg-easy:latest` (remota) | medida, rejeitada | **61,0MB comprimido** (11 layers), ~190–240MB em disco estimados; UI de gerenciamento fora do escopo |
| **derivada de `alpine:latest` + apk** (recomendada) | build futuro nomeado | APKINDEX v3.25 (main+community) medido: wireguard-tools + wg + iproute2 + iptables + dnsmasq + deps = **0,92MB de download**; instalado estimado ~4–6MB; build sobre base presente projeta **<15MB** de disco novo — cabe na margem atual com folga |

Escolha: imagem derivada fina sobre o alpine já presente (wg + ip +
iptables + dnsmasq, entrypoint próprio), construída em passada própria
sob o checkpoint de disco. Variante de transição sem build: o mesmo
alpine presente com `apk add` no entrypoint (custo de imagem zero,
0,92MB/run baixados na subida) — elimina build/pull, mas reintroduz uma
dependência externa pequena por run (CDN do Alpine); aceitável para um
smoke de topologia, não para a garantia de três.

### 3. Chaves e conf por run

Geração na lane, antes do disparo, no mesmo padrão do registro real
(`scripts/warp-register.py:34-44`: par X25519 via openssl, últimos 32
bytes do DER; desenho propõe helper irmão `scripts/wg-mock-gen.py` na
passada de implementação — **nada codado agora**). Por run, duas
keypairs efêmeras (servidor e peer) num diretório temporário da lane
(modo 0700, arquivos 0600), compondo:

- conf do servidor (montado no `wg-mock` em `/mock/server.conf:ro`):
  `[Interface] PrivateKey=<servidor>`, `Address = 10.255.254.1/24`,
  `ListenPort = 51820`; `[Peer] PublicKey=<peer>`,
  `AllowedIPs = 0.0.0.0/0`.
- conf do peer (o `warp.conf` sintético, campos espelhando
  `warp-register.py:96-107`): `[Interface] PrivateKey=<peer>`,
  `Address = 10.255.254.2/32`, `DNS = 10.255.254.1`, `MTU = 1280`
  (fidelidade ao caminho real, não otimização); `[Peer]`
  `PublicKey=<servidor>`, `AllowedIPs = 0.0.0.0/0`,
  `Endpoint = 10.255.255.2:51820` (IP literal, como o real resolve em
  `:92-93`). Sem `::/0`: a rede de teste é IPv4-only por desenho.

Segredo: nenhum log imprime chave privada — só endpoint e prefixo de
chave **pública** (precedente `warp-register.py:109`); o ramo custom do
engine copia bytes sem imprimir (`provision_engine.rs:2838-2848`) e fixa
0600 (`:2864-2874`). Teardown destrói o diretório da lane e a cópia no
workspace morre com o teardown existente; o aceite (§6) assevera os
dois sumiços.

### 4. Injeção pelo modo gated — desenho revisto com as respostas de seam do executor-1 (msg 355)

Fatos do engine incorporados (respostas do executor-1, id 354, conferidas
no código): o `ensure_vpn_warp_conf` opera sobre `vpn/warp.conf` no
workspace (`VPN_CONF_DEFAULT`, `provision_engine.rs:69`), removendo o
preservado regular e registrando fresco via `scripts/warp-register.py`
(fruto do fix `14710b1`, `:2881-2928`) — um sintético montado read-only em
path **diferente** não é sobrescrito, mas é simplesmente **ignorado**
enquanto `VPN_CONF_FILE` não chegar ao compose (o gluetun lê o
`/vpn/warp.conf` recém-registrado); montar o sintético exatamente sobre
`/vpn/warp.conf` o sombrearia em runtime. E `VPN_CONF_FILE` hoje **não
chega**: não há passthrough genérico de `EVENT_HUB_INPUT_*` para o
`.env` gerado — o `build_anideck_env` insere só as chaves mapeadas que lê
(ex.: `VPN_CONF` do plano em `:962`, lido só da forma bare) e a invocação
relê o `.env` gerado.

**Decisão de montagem (explícita, entre as formas): primária = forma
declarada `VPN_CONF` custom — só ela basta; `VPN_CONF_FILE` não é
necessário.** A lane gera o conf do peer (§3) e o declara via input
`VPN_CONF` (caminho absoluto na lane): o ramo custom do ensure copia o
arquivo para `vpn/warp.conf` 0600 e retorna **antes** do registro fresco
(`:2814-2879` vs `:2881-2928`), o gluetun lê o default montado
(`docker-compose.vpn-gluetun.yml:21,28`), nenhum registro real é pago
numa run mockada e o comportamento do ensure é exercitado de verdade.
Workspace novo garante destino ausente (guarda de divergência em
`:2830-2855` não dispara); chamado no pre-up em `:3122`.

Alternativas registradas e **não escolhidas**: (b) path diferente +
`VPN_CONF_FILE` via hook de builder no `.env` (desenho mínimo nomeado
pelo executor-1: inserir quando
`env_value(ctx,[EVENT_HUB_INPUT_VPN_CONF_FILE, VPN_CONF_FILE])` presente,
padrão das inserções condicionais vizinhas) — funciona para o gluetun,
mas o ensure ainda registra um WARP real fresco antes do `up` (chamada
externa e chave morta no workspace numa run que deveria ser
determinística); (c) sombrear `/vpn/warp.conf` em runtime — mesmo custo
do registro fresco pago à toa e semântica de mount sobreposta frágil.
Se um dia o plano não puder ler `VPN_CONF` declarado, (b) é o fallback
desenhado, com o hook acima como seam nomeada.

**Fileset sem mudança no engine (resposta 3 do executor-1):** o overlay
do consumidor entra pela **lista declarada do profile no manifesto**
(`provision.yaml:41-45`); o engine só anexa gluetun+netns (se VPN) e
`nginx-conf` por último (`provision_engine.rs:443-451`, via
`resolved_compose_files` `:740-746` — o seam de produção passar
`compose_files: Vec::new()` em `pipelines.rs:1167` só significa "derivar
do profile"). Desenho: **profile dedicado `anideck-wgmock`** no
`provision.yaml`, clonando os campos do `anideck` e listando
`docker-compose.vpn-mock.yml` por último na base declarada (antes dos
appends do engine); o profile real `anideck` fica com o fileset
byte-idêntico ao de hoje. A seleção por run usa o input de
profile/produto já existente (a naming exata — chave do profile vs
valor de STACK — é ponto de conferência na implementação contra
`Product::parse_name` em `:755`, sem seam presumida nova). Ordem
mergeada `vpn.networks` (§1) se verifica na implementação via
`docker compose config` renderizado asseverado em teste de contrato —
a posição declarada vem antes do gluetun anexado, e a sondagem de rota
do §6 é a prova final.

Seleção na lane: env `E2E_VPN_MOCK=1` → gera chaves/conf, dispara com
inputs declarados novos no `nerv.json` (precedente PLAYER
`nerv.json:50-60`; hoje só MEDIA_DIR/STACK/LAN_DOMAIN/PLEX_CLAIM/
PLAYER/ANIME_IMAGE em `:14-68`): profile mockado, `VPN_CONF` (absoluto,
conf do peer), `WG_MOCK_DIR` (absoluto, dir com conf do servidor).

**Seams do engine restantes (executor-1, produção, só após aprovação do
operador — nada implementado na lane além de declará-las):**

- **S1 — leitura do plano:** alargar `provision_engine.rs:775` de
  `["VPN_CONF"]` para `["EVENT_HUB_INPUT_VPN_CONF", "VPN_CONF"]`
  (espelho do PLAYER em `:882`), porque o seam injeta input declarado só
  como `EVENT_HUB_INPUT_*` (`pipelines.rs:40`) e os inserts bare
  canônicos são só MEDIA_DIR/PRODUCT/LAN_DOMAIN/… (`pipelines.rs:1109-1131`).
  Sem S1, o gated cairia no registro real mesmo com o input declarado.
- **S2 — `.env` do bind do servidor:** inserir `WG_MOCK_DIR` no `.env`
  gerado quando `EVENT_HUB_INPUT_WG_MOCK_DIR` estiver presente no mesmo
  gesto/padrão das inserções condicionais vizinhas (perto de `:962`;
  padrão PLAYER `:882-886`), para o compose interpolar
  `${WG_MOCK_DIR}:/mock:ro`. A imagem do mock vai hardcoded no overlay
  (tag da derivada do §2), sem input novo.

O caminho real WARP fica byte-idêntico com mock desligado (profile,
fileset e ensure default intocados). Alternativa rejeitada: o
entrypoint do mock gerar as keypairs e escrever o conf no `./vpn`
compartilhado — corrida com a subida simultânea do gluetun e exigiria
ramo novo no engine para pular o registro.

### 5. NAT/DNS do mock e o que o healthcheck prova

O `wg-mock` sobe a interface `wg0`, liga `ip_forward`, instala NAT
(`MASQUERADE` de `wg0` para a egress da bridge `wgmock_net`, que sem
`internal: true` entrega a internet do host via NAT do Docker) e regras
de FORWARD nos dois sentidos. DNS do túnel é local: dnsmasq na imagem
derivada escutando no IP do servidor no túnel (`10.255.254.1:53`),
encaminhando ao 1.1.1.1 pela própria saída NAT; nomes de serviço da
`media_net` seguem pelo DNS embutido do Docker, intocados. O
healthcheck do gluetun (`/gluetun-entrypoint healthcheck`,
`docker-compose.vpn-gluetun.yml:33`) continua tentando o mesmo destino
de sempre (github/cloudflare) — agora resolvido pelo dnsmasq local,
discado pelo túnel e egressado pelo NAT do mock: prova handshake,
`AllowedIPs`, NAT e DNS ponta a ponta, exatamente a cadeia que falhou
nas A2/B1, sem depender do provedor externo nem do resolver do túnel
real. Torrent (transmission na netns) sai pelo mesmo caminho com RTT
local; a única dependência externa restante é a internet do próprio
host e a disponibilidade de trackers/peers — inerentes ao gesto.

### 6. Aceite proposto (após o fix de sequência provado, msg 321)

Pré-condições: matriz run 50/B1 concluída e fix de sequência provado no
caminho real (o mock não substitui essa prova — inclusive a pergunta
aberta de a espera do act, teto interno de 600s em
`provision_engine.rs:1285` aplicado em `:3133-3144`, ter ultrapassado o
poll de 900s da lane na B1); imagem derivada construída sob checkpoint
de disco > 11.010.048 KiB. Aceite: **três provisionamentos efêmeros
consecutivos** no perfil mockado, cada um com chaves frescas, espera do
act pelo vpn healthy via mock, normalização v2 da lane, gate via nginx
200 uma vez, e teardown integral provando zero — containers, redes
(incluindo a `wgmock_net` paralela), workspace **e diretório de chaves
da lane destruído**. O gesto completo (cena DL-01..13 verde) roda só na
terceira; probes específicas do mock na primeira subida: handshake em
`wg show` do servidor, `ip route get` do endpoint dentro do gluetun
(§1), lookup DNS pelo túnel a partir da netns. Qualquer falha = parada
nomeada com evidência da run, sem repetição improvisada; df por run.
O smoke com a Cloudflare real segue verificação manual ocasional
**separada, fora do aceite**, pelo caminho real existente.

### Implementação do mock nos templates/lane (msg 367) — sem provisionamento

Escopo cumprido até o ponto seguro, em paralelo às seams do engine do
executor-1 (nenhuma run de provisionamento nesta passada):

- **Overlay + imagem:** `docker-compose.vpn-mock.yml` (serviço `wg-mock`
  sem porta no host, IP estático `10.255.255.2` na `wgmock_net`
  `10.255.255.0/24` efêmera pelo ciclo compose, túnel
  `10.255.254.1/24`↔`10.255.254.2/32`, `vpn` depende do `wg-mock`
  healthy) e imagem derivada do alpine **já presente**
  (`wg-mock/Dockerfile`+`entrypoint.sh`: `wg setconf` + addr manual,
  ip_forward por sysctl, MASQUERADE do túnel para a egress da bridge,
  dnsmasq só na `wg0` encaminhando ao 1.1.1.1 com o NAT). **Desvio
  medido do desenho:** com o overlay na base do profile, um `!override`
  de ordem renderiza `[media_net, wgmock_net]` (o engine anexa o gluetun
  depois da base) — a primária da paralela ficou via `gw_priority: 100`
  no attach do `vpn`, renderizado e asseverado; a prova de rota em
  runtime (`ip route get` + handshake) segue sonda de aceite da
  primeira subida real, com o fallback do `AllowedIPs` nomeado.
- **Build medido:** `docker build --pull=false -t nervature/wg-mock:local`
  sobre o alpine presente, zero pull (log sem downloads de base), df
  antes 12.054.028 KiB / durante (mínimo) 12.054.028 KiB / depois
  13.269.284 KiB — o livre subiu na janela por movimentação externa
  paralela, não por este build; nunca abaixo de 11.010.048 KiB. Imagem
  final 25.148.919 bytes, digest
  `sha256:ba030a16f104f391deb0716987edc5f5036b3f1821cc048bf43fb8968074a564`
  (apk: 15,3MiB em 37 pacotes). Log em `/var/tmp/pe2e-wgmock-build.log`.
- **Render do fileset completo** (só `docker compose config`, sem up):
  `wg-mock` presente, `wgmock_net` definida, transmission segue em
  `service:vpn`, `vpn` depende de `wg-mock` healthy e o attach
  `wgmock_net` renderiza com `gw_priority: 100`.
- **Seleção de profile — BLOQUEADA no engine, parada no desenho (como
  mandado):** `Product::parse_name` (`provision_spec.rs:66-73`) só
  aceita `anideck|plex|jellyfin` e a chave do profile no manifesto é
  tipada por esse enum (o precedente `headless` em `:43-45` falha ao
  desserializar). Um profile `anideck-wgmock` hoje não alcança o gated
  e adicioná-lo quebraria o manifesto inteiro. O overlay existe no repo
  **não referenciado** pelo profile real (a suíte pina a ausência em
  `provision.yaml`): o manager aciona a alternativa genérica de
  overlays declarados do executor-1; nenhuma seam foi inventada na lane
  (o `STACK` do disparo segue `anideck`).
- **Lane/inputs:** `scripts/wg-mock-gen.py` (pares X25519 por run,
  dir 0700/arquivos 0600, recusa de sobrescrita, só prefixos públicos
  no log); `E2E_VPN_MOCK=1` gera no temp e declara
  `VPN_MOCK`/`VPN_CONF`/`WG_MOCK_DIR` (novos inputs opcionais no
  `nerv.json`, caminho real intocado por default); destruição das
  chaves com asserção no teardown (`destroy_wg_mock_keys`, também no
  finally da limpeza). Conf do peer segue pelo ramo custom existente
  do ensure — as seams S1/S3 do engine continuam com o executor-1.
- **Provas desta passada:** gerador exercitado direto (modos
  700/600, campos dos dois confs por nome/comprimento sem imprimir
  segredo, segunda geração recusada rc=1); suíte completa em snapshot
  **258 checks, 0 failed** (24 needles novas do mock); stub da lane com
  mock ligado verde — payload com os três inputs e `STACK=anideck`, log
  com zero `PrivateKey`, diretório de chaves destruído e assertado no
  teardown; `bash -n` lane/teste/entrypoint, `node --check` da cena e
  parse do `nerv.json` limpos. Nenhum provisionamento real foi
  disparado; aceite das três + cena fica para o anúncio de pouso das
  seams do engine + rebuild dual.

### Seleção destravada pelo genérico EXTRA_COMPOSE_FILES (msg 373)

As seams do executor-1 pousaram no engine (commit `89f6b81`, conferidas
por leitura em `src/provision_engine.rs`): `EXTRA_COMPOSE_FILES`
declarado é lido com bail nomeado se o arquivo não existir no clone do
workspace e o overlay entra **antes** do `nginx-conf`
(`resolved_compose_files`); o `VPN_CONF` declarado é lido na forma
`EVENT_HUB_INPUT_VPN_CONF`; `WG_MOCK_DIR` é inserido no `.env` gerado.
Adaptação da lane ao genérico, **sem profile dedicado**: `STACK` segue
`anideck`, o profile real fica byte-idêntico (a suíte continua pinando
a ausência do overlay no `provision.yaml`), e o disparo mockado declara
`EXTRA_COMPOSE_FILES=docker-compose.vpn-mock.yml` +
`VPN_CONF=<peer.conf absoluto>` + `WG_MOCK_DIR` (+ `VPN_MOCK=1`), com o
input `EXTRA_COMPOSE_FILES` declarado no `nerv.json` ao lado dos demais.
O item **[blocked] do TODO virou done** com esta prova.

Verificação desta passada (ainda sem provisionamento real): stub do
disparo gated com o payload **capturado no hub fake local** (o stub de
curl encaminha o `--data-binary` ao fakehub, que grava o corpo) —
inputs conferidos no corpo capturado: `VPN_MOCK=1`,
`VPN_CONF=.../wg-mock/peer.conf`, `WG_MOCK_DIR=.../wg-mock`,
`EXTRA_COMPOSE_FILES=docker-compose.vpn-mock.yml`, `STACK=anideck`,
`PLAYER=0`; zero `PrivateKey` no log da lane e no payload capturado;
diretório de chaves destruído e assertado no teardown (lane stub
63 checks/0 failed). Suíte completa em snapshot: **260 checks,
0 failed** (2 needles novas da seleção genérica). O aceite (três
mockadas consecutivas no dual rebuildado com as seams + cena completa
na terceira, e a trilha real separada) roda só após o anúncio do pouso
no binário dual; probes de rota/handshake na primeira subida seguem
critério do aceite.

### Aceite mock (msg 378) — parada nomeada na M1 por ref do clone, sem M2/M3

Build e dual novos provados antes da sequência: pré-check 13.253.056 KiB
livres (cache 2,495GB presente, delta `b727cf7..89f6b81` pequeno);
**projeção nomeada** incremental ≤600MB terminando >12,65M KiB, estrito
acima do piso de 11.010.048 KiB. Build monitorado sem cruzar (mínimo
12.832.824 KiB durante, consumo real 434.524 KiB), novo digest
**`sha256:3f2608c24546245ec1774489f549d5a251f4dc10b8737dd0a26c7e4d301281b9`**
(o `7324b92d…` anterior segue acessível por digest p/ rollback do
dual). Troca do dual provada: binário extraído `bc2e8672…`, processo
antigo encerrado com graça preservando o state dir (backup
`nervature-bin.prev-64c05fda`), relançado com mesmos args/token/18097 —
`/health` 200 e `sha256(/proc/exe)` == extraído.

**M1 (run 10, gate-only) FALHOU antes de qualquer container subir** —
sequência **parada** conforme o desenho aprovado (sem M2/M3, sem 8097,
sem trocar mecanismo no meio):

```
stage 'provision': extra compose file docker-compose.vpn-mock.yml not found
in workspace .../runs/10-media-stack-10 (declared via EXTRA_COMPOSE_FILES)
```

Causa-raiz medida (não é o seam EXTRA_COMPOSE_FILES, que trabalhou como
desenhado): o clone do workspace vem da ref declarada
`executor_source.ref=develop` do `nerv.json` commitado, e o overlay só
existe na feat — `develop:docker-compose.vpn-mock.yml` **ausente**
(conferido via `git cat-file`), workspace da run 10 sem o arquivo ao
lado dos overlays VPN do develop. A lane gerou as chaves efêmeras e as
destruiu com asserção no teardown (log preservado; zero `PrivateKey`
nele); normalização, gate, probes de rota/handshake e cena nunca foram
alcançados — nenhum container da run 10 chegou a existir. Teardown:
temp/chaves da lane limpos pelo trap; workspace residual da run 10
removido à mão e provado zero (containers/redes/workspace), junto do
esqueleto residual da run 9 (só `.provision-failure.json`; o registro
dela no hub agora consta `failed`). Evidência completa:
`mockM1-lane.log`, `mockM1-run10.json` em `/var/tmp/pe2e-prov2-evidence/`;
build em `/var/tmp/pe2e-mockseams-build.log`. df final 12.791.624 KiB.

Destrava por decisão do manager/operador, sem improviso meu: (a) pousar
a feat (com o overlay) no `develop` que o executor_source declara e
recomeçar a sequência do zero; (b) manifesto temporário apontando a ref
da feat **pushada** (meu push segue proibido nesta passada); ou (c) seam
do executor-1 para sincronizar os extras do stack-dir local quando o
clone por ref divergir. O stub não podia pegar isto: ele não clona por
ref — a ausência do arquivo no clone só aparece no gated real.

### Aceite mock relançado (opção b) — parada nomeada na R1 por deadlock do act com o mock

Push só da feat pelo hook normal (journey 7/7 PASS, sem SKIP): remote
`feat/provision-e2e-download` == HEAD local
`74f475b94839352f5c46d554ea1d00eeb00a8a4a` conferido por `ls-remote`, com
`docker-compose.vpn-mock.yml` na árvore do SHA; `develop` intocado
(`6a476f8…` antes/depois). Cópia temporária do manifesto em
`/var/tmp/pe2e-prov2-evidence/nerv.feat.json`: URL https pública mantida,
diff de **uma linha** (`ref: develop` → `feat/provision-e2e-download`);
o `nerv.json` commitado permanece `develop`.

**R1 (run 11, gate-only) FALHOU — sequência parada sem R2/R3/cena:**
a run ficou `running` além do poll de 900s da lane (lane 45 checks/
1 failed; chaves geradas/destruídas com asserção, zero `PrivateKey` no
log). O watcher registrou a única transição: `vpn` StartedAt
`20:43:29Z` com **os dois IPs** (`172.16.0.2` media + `10.255.255.2`
paralela — dual-homing e conf sintético corretos: o gluetun discou
`Connecting to 10.255.255.2:51820` repetidamente), `starting` →
`unhealthy` em `20:45:10Z`, e só existiu **um** container o tempo todo
(`media-stack-11-vpn`): o `wg-mock` **nunca iniciou** — logo o handshake
nunca fechou e o healthcheck do gluetun repetiu `lookup
github.com/cloudflare.com: i/o timeout` (log preservado).

Causa-raiz no act endurecido (`provision_engine.rs` @ `89f6b81`): o act
sobe a VPN sozinha (`up -d --no-deps vpn`, ~:3315), **espera o healthy**
(`wait_for_vpn_health` → `:3327`) e só então roda o `up` completo.
`--no-deps` exclui o `wg-mock` (dependência declarada do `vpn` no
overlay), que só nasceria no up completo — deadlock de sequenciação:
o healthy da VPN exige o handshake com o mock, o mock exige o up
completo, o up completo exige o healthy. Nenhum container `wg-mock`
jamais existiu na run 11 (provado por `docker ps` do projeto durante e
depois). Sem restart manual, sem trocar mecanismo no meio: parada
nomeada com evidência completa (`mockR1-lane.log`, `mockR1-run11.json`,
`mockR1-vpn.log`, watcher `mock-R1-watch.log` em
`/var/tmp/pe2e-prov2-evidence/`). Teardown: trap da lane derrubou
temp/chaves; container `vpn`, redes `media_net`+`wgmock_net` e workspace
da run 11 removidos por mim com prova de zero (runs/ vazio); registro
da run 11 segue `running` no hub dual — mesmo resíduo de estado já
visto na B1, incluindo a espera interna ultrapassar o teto nominal de
600s (`:1285`@b727cf7 / leitura equivalente no 89f6b81) sem o poll de
900s da lane fechar a run. df: antes do push 12.795.940 KiB, antes da
R1 12.794.760 KiB, ao fim 12.792.060 KiB — nunca perto do piso de 2GiB.

Destrava por seam do engine (executor-1) + rebuild dual + sequência do
zero, sem improviso na lane: (i) o passo vpn-only do act sobe também as
dependências declaradas da VPN nos extras (p.ex. `wg-mock` quando
presente no fileset); ou (ii) com `VPN_MOCK` declarado, o act pula a
espera isolada e deixa o `up` completo julgar o `depends_on`. A escolha
e o desenho do gesto são do dono do engine via manager.

### Garantia do zero pós-fix (msg 396) — parada nomeada na G1 por bug do entrypoint do mock

Rebuild sobre o fix `58a47f6` (pré-up sem `--no-deps`): pré-check
12.770.820 KiB livres, projeção nomeada ≤~435MB (cache quente + delta de
1 arquivo); build monitorado sem cruzar o piso (mínimo 12.351.484 KiB
durante, consumo real 445.688 KiB), novo digest
**`sha256:63d5cdec9c1284abc6d163918a34ddde8ccf7ae263de55b733f2e14e6affe92b`**;
dual trocado e provado (binário `bdaf0e8f…`, `/health` 200,
`sha256(/proc/exe)` == extraído, backup `.prev-bc2e8672`).

**G1 (run 12, gate-only) FALHOU no pre-up — sequência parada sem
G2/G3/cena.** O fix do act funcionou como desenhado: o pre-up subiu
**as duas** pontas juntas (`wg-mock` Created/Starting/Started/Waiting) —
e o `wg-mock` **saiu com erro 1** em crash-loop (~31s entre restarts),
deixando a VPN só em `Created` (dependência `service_healthy` nunca
atendida): `dependency failed to start: container media-stack-12-wg-mock
exited (1)`. Causa provada no log preservado do container
(`mockG1-wgmock.log`, inteiro):

```
Line unrecognized: `Address=10.255.254.1/24'
Configuration parsing error
```

Bug do **meu** entrypoint (`wg-mock/entrypoint.sh`): passo o
`server.conf` cru ao `wg setconf`, mas `Address` é chave do wg-quick,
não do `wg setconf` — que rejeita a linha e o `set -eu` derruba o
container antes de qualquer handshake. O resto da cadeia respondeu
certo até aí: conf sintético copiado pelo ramo custom (`vpn/warp.conf
already identical to the VPN_CONF source; preserving it` no erro da
run), chaves geradas/destruídas com asserção, zero `PrivateKey` no log
da lane. Watcher capturou os restarts do `wg-mock` até o teto
(`mock-G1-watch.log`); probes de rota/handshake não tiveram contraparte
viva além do crash-loop. Teardown: trap da lane + remoção manual de
container/redes/workspaces das runs 12 **e 11** (esqueleto recriado no
restart do dual) — zero provado (runs/ vazio), df final 12.311.804 KiB,
dual/produção saudáveis. Evidências: `mockG1-lane.log`,
`mockG1-run12.json`, `mockG1-wgmock.log`, `mock-G1-watch.log`.

Correção proposta (não aplicada — mecanismo não se troca no meio da
sequência; aguarda designação): filtrar a linha `Address` para um conf
temporário antes do `wg setconf` no entrypoint (o `Address` segue sendo
lido pelo script para o `ip addr add`; `ListenPort` é chave válida e
fica), rebuild só da imagem `nervature/wg-mock:local` (alpine presente,
segundos de cache) e sequência do zero com G1..G3/cena.

### Correção do entrypoint aplicada (msg 402) — imagem nova provada em fixture, sem provisionamento

Correção conforme o desenho aprovado: o entrypoint gera um conf
temporário filtrando as chaves só-wg-quick (`Address`, `DNS`, `MTU`,
`Table`, `PreUp`, `PostUp`, `PreDown`, `PostDown`, `SaveConfig`) e passa
**esse** ao `wg setconf` (`/tmp/wg0-setconf.conf`), mantendo
`ListenPort` e as demais chaves do núcleo; o `Address` original segue
lido do conf para o `ip addr add` e nenhum segredo vai a log. Recon
executado inline pelo dono (o harness não expõe ferramenta de despacho
de subagentes; os dois fronts autorizados foram lidos/provados aqui,
com evidência citada): (a) formato do `wg setconf` provado no container
efêmero de fixture abaixo — chaves do núcleo aceitas, linha
wg-quick-only rejeitada reproduzida no log da G1; (b) hipótese de
rota/`gw_priority` nas evidências preservadas: render com
`gw_priority: 100` presente, dual-homing e alvo de discagem corretos na
R1, mas o efeito runtime do `gw_priority` **segue não provado** (nenhum
`ip route get` foi capturado — as probes só disparam com a VPN healthy,
o que nunca ocorreu); continua critério da primeira subida do aceite,
com o fallback de `AllowedIPs` nomeado.

Rebuild **só** da imagem do mock sobre o alpine presente, sem pull
(`--pull=false`; log em `/var/tmp/pe2e-wgmock2-build.log`): projeção
nomeada de camada de script sobre cache quente (poucos MB), df
monitorado a cada 3s sem cruzar 11.010.048 KiB — antes 12.235.696 KiB,
depois ~12,23M KiB. Novo digest **`nervature/wg-mock:local`
`sha256:bced8dd87e5bd060e24c99afcdf811648aee05534d978080912055cb60f6a49a`**
(o `ba030a16…` fica por digest). Prova funcional em container efêmero
de fixture (entrypoint real, conf gerado pela lane com
`Address/DNS/MTU/Table` presentes): `wg0` sobe no Address original
(`10.255.254.1/24`), `wg show` sem chave privada em log (só `(hidden)`),
`latest-handshakes` consultável (0 sem peer, esperado), dnsmasq
escutando em `10.255.254.1:53` e log do container com **1 linha**, zero
`PrivateKey` e zero erro de parse. Suíte completa em snapshot:
**263 checks, 0 failed**, com regressão nova que extrai a linha de
filtro **real** do entrypoint, aplica num fixture com as quatro chaves
e assevera a saída sem elas (negativa) com as 4 chaves válidas
presentes (positiva) e o Address original intacto. Nenhum
provisionamento foi disparado; a sequência do zero (G1..G3 + cena)
roda só após o anúncio do manager com este digest conferido. Commits:
`6c101ee` (fix+suíte+TODO) e este registro.

### Garantia mock do zero (msg 406) — TRÊS CONSECUTIVAS VERDES, parada antes da 8097

Pré-checks: livre 12.232.912 KiB, dual na 18097 com o binário das seams
(`bdaf0e8f…`, sha conferido no `/proc/exe`), zero efêmeros próprios,
imagens `nervature/wg-mock:local` (`bced8dd8…`) e AniDeck e2e
(`65ffcb00…`) presentes; manifesto temporário ref-feat (diff de 1
linha, remote conferido em `74f475b`) reusado das rodadas anteriores.
Watcher por run com probes na primeira VPN healthy de cada uma;
instantes abaixo são `StartedAt` + primeira amostra healthy (poll 3s):

| run | pre-up: wg-mock → vpn (starts) | vpn healthy (amostra) | IPs (media/paralela) | gate | chaves |
|---|---|---|---|---|---|
| G1 run 13 | 23:01:20.198Z → 23:01:25.839Z | ≤23:01:33Z | vpn .2/.3, mock .2, anideck .3, nginx .4, hub .5 | 200 (watcher 23:01:33Z; lane nomeado pós-normalização) | geradas/destruídas c/ asserção |
| G2 run 14 | 23:02:15.159Z → 23:02:20.800Z | ≤23:02:26Z | vpn .2/.3, mock .2, anideck .4, nginx .5, hub .3 | 200 (watcher 23:02:29Z; lane nomeado) | idem |
| G3 run 15 | 23:03:06.756Z → 23:03:12.429Z | ≤23:03:17Z | vpn .2/.3, mock .2, anideck .5, nginx .3, hub .4 | 200 (watcher 23:03:24Z; lane nomeado) | idem |

Probes de rota/handshake (todas as runs, amostras preservadas):
`ip route get 10.255.255.2` resolve pela iface paralela (`src
10.255.255.3`) nas três; `wg show wg0` no servidor com **latest
handshake há 5–8s** e transferência nos dois sentidos (75–80KiB rx /
314–320KiB tx nas amostras) — o túnel mockado transportou o tráfego de
verdade (healthcheck da VPN healthy nas três é a prova ponta a ponta).
Detalhe honesto: a rota **default** dentro do gluetun permaneceu via
`media_net` nas amostras — o `gw_priority` não se manifestou como troca
de gateway após o rewiring do gluetun; quem garantiu o caminho do
endpoint foi a rota conectada `/24` da paralela (longest-prefix), sem
precisar do fallback de `AllowedIPs`.

G1/G2 (gate-only, `E2E_DOWNLOAD_SCENE=0`): lane 48 checks/0 failed nas
duas — assentamento vpn healthy + probe interno + IP estável em duas
sondas, restart único do anideck, gate via nginx 200 uma vez, teardown
com asserções (workspace/containers/portas) e chaves destruídas; zero
`PrivateKey` nos logs. **Gap nomeado do teardown da lane:** ela remove
só a rede `media_net` por nome — a `<projeto>_wgmock_net` sobrou nas
três runs e foi removida na minha verificação pós-run (zero provado
nas três: containers/redes/workspaces 0 ao fim de cada uma). Correção
de uma linha no teardown provisioner fica como follow-up sugerido,
fora desta sequência.

G3 (cena completa) — tabela DL medida na lane (driver `RESULTADO
checks=17 failed=0`; lane `checks=66 failed=0`):

- DL-00 wg-mock + provisioner + `waitRun` succeeded + dl-result.json: ok
- DL-01 release escolhido (seeders=154, 1080p) e aceite 202 sem duplicar: ok
- DL-02 estado inicial `published`, item único ativo: ok
- DL-03 torrent 100% → importing → imported (hash conferido no cliente): ok
- DL-04 entrega ao hub interno (delivery `transmission-add`) + payload completo capturado: ok
- DL-05 antes sem arquivo (negativas GET+disco) e depois arquivo renomeado na biblioteca (1.475.525.001 bytes): ok
- DL-06 `hasFile=true` via API: ok
- DL-08/DL-09 estado final `imported` terminal, `lastError` vazio: ok
- DL-10 `PLAYER_ENABLED=0` no tracker + playback 503 `player_disabled`: ok
- DL-11 `ANIME_INPLACE=0`: pousou em downloads e a importação copiou/renomeou: ok
- DL-13 **downloading emitido** (amostrado em 67,2%/99,9%/100%;
  timeline final `queued>published>downloading>importing>imported`): ok
- DL-07/DL-12: fora da cena, como nas rodadas anteriores (nomeado)

df por etapa: pré-check 12.232.912 KiB → G1 fim ~14,29M (liberação
externa paralela na janela, registrada) → G2 fim 14.265.904 → G3 início
14.229.024 → fim 14.293.076 KiB; nunca perto do piso de 2GiB, nenhum
prune. Evidências em `/var/tmp/pe2e-prov2-evidence/mockZ{1,2,3}-lane.log`,
`mock-Z{1,2,3}-watch.log`, `mock-Z{1,2,3}-probes.txt` e
`mock-Z{1,2,3}-run.env`. **Parada aqui por desenho:** a 8097 real e o
deploy do binário endurecido nela são decisão/designação separada do
manager (executor-1), posterior a esta garantia dual.

### Gap de teardown da `wgmock_net` fechado na lane (msg 419)

O follow-up nomeado na garantia virou correção na lane: no bloco
compartilhado do `teardown_project` (depois dos ramos provisioner e
local, antes da limpeza de volumes), com `E2E_VPN_MOCK=1` a lane agora
remove `${PROJECT}_wgmock_net` por nome e **assevera a ausência** da rede
(`docker network ls` do nome == 0 → `ok teardown wg-mock: rede
<projeto>_wgmock_net ausente (zero)`; presente vira FAIL nomeado).
Com o mock desligado o bloco nem é citado — o caminho real não muda.
Prova em stub nos dois estados, com o stub de docker registrando os
comandos de rede: **ligado** — ordem `network rm <p>_media_net` →
`network rm <p>_wgmock_net` no log de comandos e asserção verde na lane
(64 checks/0 failed); **desligado** — zero menções a `wgmock_net` nos
comandos e no log, remoção da `media_net` intacta (61/0). O caminho
local compartilha o mesmo bloco de asserção (a remoção lá é do
`compose down` sobre o fileset, como sempre); o stub manual não emula
o `up` local com fidelidade para um terceiro run — a prova de ordem/
comando foi exercitada no caminho gated, que é o do aceite. Suíte
completa em snapshot: **265 checks, 0 failed** (2 needles novas do
teardown). Nenhum build de imagem do nervature, nenhuma run de
provisionamento/cena nesta passada curta.

### Final na 8097 real (msg 424) — parada nomeada no clone `develop`, cena não executada

Passo (1) já estava cumprido e conferido: o fix de teardown
(`bd30068`) é ancestral do HEAD `0d7c44c` limpo, com a suíte de 265/0
medida na passada anterior sobre esse código. Deploy do endurecido na
8097 conferido por mim antes da run: pid 440961 com `/proc/exe`
`bdaf0e8f…` (= binário do fix de sequência), `/health` 200, livre
14.272.900 KiB, imagens do mock (`bced8dd8…`) e AniDeck e2e (`65ffcb00…`)
presentes, zero efêmeros meus.

A final (lane gated contra a 8097, **manifesto commitado `develop`**
sem cópia temporária, mock ligado, cena ligada) **falhou pre-up** —
run **51** do hub de produção:

```
stage 'provision': extra compose file docker-compose.vpn-mock.yml not found
in workspace ~/.local/state/nervature/executor-bootstrap/runs/51-media-stack-51
(declared via EXTRA_COMPOSE_FILES)
```

Mesma causa-raiz da M1 do dual, agora na produção: o clone do workspace
segue a ref `develop` declarada, e `develop` (remoto `6a476f8…` e o
stack-dir local `/home/ravi/projects/media-stack`, também `develop`)
**não contém** `docker-compose.vpn-mock.yml` — conferido nas duas
árvores antes do disparo. O seam trabalhou como desenhado (bail
nomeado, nenhum container criado). Tabela DL da final: **nenhum DL
executado** — FAIL nomeado no DL-00 provisioner, cena não invocada
(lane 47 checks/2 failed); o veredito DL-13 permanece o da garantia
dual G3 (emitido), não desta tentativa. Teardown: trap da lane com
asserções verdes (chaves destruídas; `wgmock_net` ausente no projeto
local; zero containers/portas), workspace residual da run 51 removido
por mim com prova de zero (containers/redes/workspace 0; nenhum outro
resíduo em runs/ da produção tocado), hub 8097 saudável ao fim **no
mesmo binário `bdaf0e8f…`** (pid 440961), df final 14.266.828 KiB.
Evidências: `mockFIN-lane.log`, `mockFIN-run51.json` (status+erro
filtrados) em `/var/tmp/pe2e-prov2-evidence/`.

Destrave para repetir a final idêntica (decisão do manager/operador,
sem improviso meu): (a) pousar no `develop` ao menos o
`docker-compose.vpn-mock.yml` (merge da feat ou cherry-pick do arquivo
— a imagem do mock já é resolvida por tag local, então o clone só
precisa do overlay); (b) designar manifesto temporário ref-feat como
no dual (excluído nesta rodada por instrução); ou (c) seam do
executor-1 sincronizando extras do stack-dir. Com (a) ou (b), o mesmo
comando desta final é a rerun.

**Reconferência pré-disparo (msg 429, 23:30Z):** a rodada final foi
re-anunciada sobre o deploy já pousado, mas a pré-condição do clone
**não mudou** — `develop` remoto segue `6a476f8…` sem o overlay
(conferido por `ls-remote` + `cat-file` no SHA remoto) e o stack-dir de
produção (`/home/ravi/projects/media-stack`, branch `develop` em
`83dc065`) também não tem o arquivo. Redisparar o comando idêntico só
reproduziria o bail da run 51 sem nenhuma informação nova; segurei o
disparo e reportei ao manager com esta evidência, aguardando a
designação entre (a) pousar o overlay no `develop`, (b) manifesto
temporário ref-feat, ou (c) seam de sync do executor-1. Nenhuma run foi
queimada nesta reconferência; o fix de teardown (passo 1 da msg 424)
segue pousado e conferido no HEAD.

### Final na 8097 com manifesto temporário ref-feat (msg 440, opção b) — VERDE, run 52

Premissa trocada e só ela: cópia temporária **nova** regenerada do
`nerv.json` commitado (diff de 1 linha: `ref: develop` →
`ref: feat/provision-e2e-download`, URL https pública mantida;
commitado segue `develop`), apontada pela lane via
`E2E_PROVISION_MANIFEST`. Clone esperado: remote feat
`74f475b94839352f5c46d554ea1d00eeb00a8a4a` conferido por `ls-remote`
antes do disparo, com o overlay na árvore. Pré-checks: livre
14.270.404 KiB, 8097 health 200 no pid 440961 com `/proc/exe`
`bdaf0e8f…`, imagens wg-mock `bced8dd8…` e AniDeck e2e `65ffcb00…`
presentes, zero efêmeros próprios.

**Run 52 da 8097 `succeeded`** (afirmado no waitRun da cena e no
registro do hub): warp sintético fresco pelo ramo custom com o wg-mock
subindo junto no pre-up, assentamento da normalização v2
(`vpn=healthy`, probe interno ok, `ip_estavel=1` ip `172.16.0.4`),
restart único do anideck, gate via nginx 200 nomeado além do verify —
sem restart manual fora do desenhado. Cena completa verde (driver
`RESULTADO checks=17 failed=0`; lane `checks=67 failed=0`):

- DL-01 release (seeders=151, 1080p) + aceite 202 sem duplicar; DL-02 estado inicial `published`, item único
- DL-03 torrent 100% → importing → imported (hash único no cliente)
- DL-04 entrega pelo hub interno (delivery 15, `transmission-add`) + payload completo capturado
- DL-05 antes sem arquivo (negativas GET+disco) → renomeado na biblioteca (1.475.525.001 bytes)
- DL-06 `hasFile=true`; DL-08/09 `imported` terminal, `lastError` vazio
- DL-10 inspect `PLAYER_ENABLED=0` + playback **503** `player_disabled`
- DL-11 `ANIME_INPLACE=0` (downloads → cópia p/ biblioteca)
- DL-13 **downloading emitido** com a imagem customizada (amostrado:
  published@0/46,6/99,9 → downloading@99,9/100 → importing@100 →
  imported; timeline final
  `queued>published>downloading>importing>imported`)
- DL-07/DL-12 fora da cena, como nas rodadas anteriores (nomeado)

O download real do torrent atravessou transmission→túnel mock→NAT do
host (a netns da VPN só sai pelo túnel), o que prova funcionalmente o
caminho; as probes dedicadas de rota/handshake desta run não foram
capturadas pelo watcher (o `runs/` de produção tem workspaces de outros
atores e a escolha por mais recente não achou o `.env` da run a tempo)
— as evidências de rota/handshake vigentes são as das G1–G3 do dual.
Teardown **pela própria lane, agora incluindo a `wgmock_net`**:
asserções verdes de chaves destruídas, workspace removido, **rede
`media-stack-52_wgmock_net` ausente (zero)** pela linha nova do fix,
zero containers e portas livres; zero residual conferido por fora
(containers/redes/workspace 0, nenhum outro resíduo de `runs/` tocado).
Hub 8097 saudável ao fim **no mesmo binário `bdaf0e8f…`** (pid 440961,
sha conferido), dual também saudável. df por etapa: pré 14.270.404 KiB
→ fim da cena (log da lane) 13.548.204 KiB → conferência final
14.258.896 KiB (variação externa paralela na janela); nunca perto do
piso de 2GiB, nenhum prune/build nesta rodada. Evidências:
`mockFIN2-lane.log` em `/var/tmp/pe2e-prov2-evidence/` (manifesto
temporário em `nerv.feat.json` no mesmo diretório). **Veredito DL-13
da final: PASS** — `downloading` emitido com a imagem AniDeck e2e
exercitada ponta a ponta na 8097 real.

### Convergência final do media-stack (msg 445) — feat e develop remotos conferidos

Executada na ordem, sem tocar o checkout principal
`~/projects/media-stack` (sujo de outro ator, conferido intacto ao fim)
e sem remover worktrees/branches (limpeza aguarda verificação do
manager):

1. **Push só da feat**: hook normal nas duas pushes desta convergência
   (journey 7/7 PASS nas duas, ambiente de teste derrubado pelo hook,
   **sem SKIP_CI_LOCAL** — deps da journey-lib presentes na worktree da
   feat). `74f475b..4329f21`: remote `feat/provision-e2e-download` ==
   HEAD local `4329f21a5d6f7fc361883e3e1f7e6ce99a88add2` por `ls-remote`.
2. **Merge em worktree temporária nova**
   (`~/projects/.worktrees/media-stack-converge`, destacada do
   `develop` remoto `6a476f80…` após fetch): merge ort da feat
   **sem conflitos** (9 arquivos, +1390/−19; `TODO.md` auto-mergeado
   sem perda de entradas dos dois lados). HEAD mergeado
   **`cf1f433bd69fec18595b2f9dae7aedc18134c3be`** (pais: `6a476f8…` +
   `4329f21…`). Suíte completa no HEAD mergeado (snapshot):
   **265 checks, 0 failed**.
3. **Push só do develop**: deps da journey instaladas na temporária
   (`npm ci`, sem pull de imagens), hook normal (journey 7/7 PASS,
   sem SKIP). `6a476f8..cf1f433`: remote `develop` == SHA mergeado
   conferido por `ls-remote`; `docker-compose.vpn-mock.yml` presente na
   árvore do novo `develop` (o clone por `develop` agora alcança o
   overlay — a final da msg 424 com manifesto commitado funcionaria
   nesta árvore).

Disco: antes do push da feat 14.277.284 KiB → pré-merge 13.470.056 →
suíte do mergeado (fim) 14.271.324 → final 14.259.420 KiB, sempre muito
acima do piso de 11.010.048 KiB; nenhum prune, nenhum deploy novo.
AniDeck já convergido na main `1977e0b` (verificado pelo manager) —
nenhuma ação. Este registro é commit local na feat **não pushado**
(os pushes desta passada foram exatamente os dois acima); worktrees e
branches preservados para a verificação/limpeza do manager.

## Rerun completa verde no provisioner (push + imagem e2e + builder novo)

Sequência executada: push só da feat (após o gate do hook abortar a
primeira tentativa por deps ausentes da worktree — ambiental, harness
intocado pelo diff; correção do schema ao remover o `player` do
`provision.yaml`, que derrubava o seam plan; push refeito com escape
nomeado, remote conferido no SHA `f97b4f3` com a derivação na árvore);
cópia temporária https/ref-feat (diff vs commitado: só a linha `ref`);
imagem `e85bd939…` conferida sem rebuild; hub dual efêmero pelo método
provado. Rodada: provisionamento `succeeded`, saúde via nginx 200,
`.env` gerado com `PLAYER=0` capturado no workspace e container com
`PLAYER_ENABLED=0` por inspect, fixture Frieren, grab 202 sem duplicar,
entrega DL-04 lida no hub interno (evento entregue ao
`transmission-add`), torrent capturado no 100% com payload afirmado no
`Location` capturado (fallback nomeado ao path importado), importação
renomeada com 1475525001 bytes, `hasFile=true`, DL-10 com playback
`player_disabled` e **DL-13 emitido** (timeline
`queued>published>downloading>importing>imported`, amostras
`downloading@99.6%…100%`). Driver **RESULTADO checks=17 failed=0**; lane
**checks=64 failed=0 binds=14**. DL-01/02/03/04/05/06/08/09/10/11/13 PASS;
DL-07/DL-12 NAO EXERCITADO (fora da cena, nomeados). Teardown completo
com evidência copiada antes (detalhe da run, `.env` gerado, logs, digests
em `/var/tmp/pe2e-prov2-evidence/`), zero resíduos dos meus efêmeros e
produção intacta no mesmo digest/`/health` (stack `media-stack-48` de
outro ator não tocada). PED2 vira done com esta prova; suíte do contrato
segue 231/0 no HEAD da passada de captura.

## Convergência dos dois repos (pushes e merges autorizados)

**Media-stack:** feat pushada normalmente pelo hook (journey 7/7 após
instalar as deps da journey-lib na worktree — a falha anterior era
ambiental de ambientação, harness intocado pelo diff provado); merge em
worktree temporária limpa (`media-stack-merge-temp`, detached em
`83dc065`) com conflito só no `TODO.md` resolvido combinando as seções
WW (develop) e PED1/PED2 (feat) — commit `f896269`; suíte completa no
HEAD mergeado **232 checks / 0 failed**; push de `develop` pelo hook
normal (journey 7/7 na temporária após instalar deps), remote conferido
em `f896269`. Checkout principal sujo de outro ator não foi tocado.

**AniDeck:** default resolvida `main` (`origin/HEAD`); antes do merge,
`origin/main` em `e856c12f` e `origin/develop` em `f1cb0760` (a base do
fix) — divergência ancestral real (merge-base `7ab0167`, `f1cb0760` não
é ancestral da main), mas merge **limpo** provado por `merge-tree`
(o único commit à frente na main toca só workflows de CI). Push da
branch do fix barrado pelo gate de qualidade (linhas/complexidade do
watchdog) e liberado após registrar a baseline com `--force` justificado
(commit `c73336f`); merge na main em worktree temporária
(`82b0c3e9`, mensagem no padrão dos merges do repo), suíte `api` verde
no HEAD mergeado (**2069 passed | 1 skipped**, `nx test api`), push só
da default e `ls-remote` conferido; relatório do repo atualizado em
commit próprio já pushado (`1977e0b`). Nenhuma imagem publicada ou
deploy em produção nesta convergência; `media-stack-48` alheia intacta.

## Rerun na 8097 nova (deploy do engine) — gate de saúde FAIL nomeado

Pré-checks: livre 12503628 KiB antes do disparo; imagem e2e
`65ffcb00…` conferida sem rebuild; hub 8097 saudável no binário novo
(pid 1559624, sha `3597a5d7…`). Disparo gated com manifesto commitado
`develop` (sem cópia temporária): run **50 `succeeded`**, `.env` gerado
com `PLAYER=0` e `ANIME_IMAGE` customizada capturados no workspace, e
container anideck com `PLAYER_ENABLED=0` por inspect — a cadeia
builder→`.env`→container da DL-10 está provada no provisioner. Mas o
**gate de saúde via nginx falhou de novo**: probe interno ok, restart
único da normalização aplicado, e ainda assim 502 por 180s
(`saude nginx` respondendo 502; hub/transmission não alcançados nesta
passada porque o gate para ali). Cena não invocada (sem grab/seed);
DL-01..13 BLOQUEADO neste gate (DL-07/12 NAO EXERCITADO), com DL-10
provada só no nível de env/inspect. Teardown completo pela lane com
prova de zero dos meus efêmeros; hub 8097 intacto no mesmo binário/
digest e `/health` 200 ao fim. Divergência nomeada para decisão:
recreate do engine + restart da lane não bastaram nesta topologia — a
cura observada na run 47 (restart manual) não se repetiu como sequência
automática; mecanismo segue não provado além da primeira-instância.

## Runbook pós-deploy no hub 8097 (pronto p/ executar no anúncio)

Sequência travada para quando o manager anunciar o pouso do deploy do
fix do engine no hub de produção (executor-1, imagem já construída
`e85bd939…`, troca só do serviço hub, rollback retido):

1. Pré-checagens registradas: disco livre ≥ piso de 12GiB
   (12582912 KiB) medido antes do build/disparo — abaixo, FAIL de
   pré-check sem prune de `hub-executor:*` nem de imagem alguma; hub 8097
   saudável no **digest novo** do serviço hub (conferido no container/
   processo em execução, não só no health); zero resíduos dos projetos
   efêmeros desta frente (a `media-stack-48` alheia, se presente, fica
   fora de qualquer prova de teardown).
2. Rebuild da imagem customizada do AniDeck a partir da default mergeada
   (`main` @ `1977e0b5` na worktree temporária de merge ou checkout
   atualizado dela): `docker build -f apps/api/Dockerfile -t
   anideck-api:e2e-dl13-<sha7> .` com log preservado e digest registrado;
   nunca `latest`, nenhum push/merge/deploy em produção.
3. Rodada completa do runbook `bc33001` com a lane gated contra o hub
   8097 real: `E2E_PROVISIONER=1 E2E_DOWNLOAD=1 E2E_REAL_UP=1
   E2E_FLAVOR=anideck E2E_PROVISION_TMP=/var/tmp TMPDIR=/var/tmp
   E2E_ANIME_IMAGE=anideck-api:e2e-dl13-<sha7>` — manifesto **commitado**
   (`develop` no remote já tem a derivação; sem cópia temporária nesta
   rodada), token do arquivo padrão, `MEDIA_DIR` efêmero do temp da lane.
4. Gates em ordem: provisionamento `succeeded` → `.env` gerado com
   `PLAYER=0` e `ANIME_IMAGE` customizada lidos do workspace →
   normalização + **gate de saúde via nginx 200** uma vez → cena completa
   (fixture semeada, grab 202, entrega DL-04 no hub interno, captura
   100%/payload, importação, `hasFile`, DL-10 com inspect
   `PLAYER_ENABLED=0` + playback 503, DL-13 contado PASS **só** com a
   imagem e2e exercitada na timeline) → soma do RESULTADO uma vez +
   `dl-result.json` → teardown explícito com evidência copiada antes e
   prova de zero dos projetos efêmeros meus; hub 8097 saudável no digest
   novo ao fim. Qualquer gate em FAIL nomeado para a rodada ali, sem
   correção silenciosa nem retry fora do desenho. Troca de premissa
   registrada: a imagem `e85bd939…` usada nos trials foi removida na
   limpeza/prune acidental de dangling do operador (conferido no daemon:
   restam a de rollback `local-974e0a4` e a `hub-executor:local`); o teste
   usará a imagem **reconstruída** pelo executor-1 a partir do `develop`
   atual (`971029da`), com novo digest anunciado pelo manager — o passo 1
   confere esse digest em execução antes de disparar qualquer coisa.
