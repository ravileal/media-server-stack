# hub-executor

Image disposable que o [event-hub] usa para run **um** script por event.
O container nasce, roda e morre — sem estado e com **um** mount: o directory de commands, que
o hub monta read-only em `/scripts`. A network e definida pelo hub (`--executor-network`); a
image traz `bash`, `python3`, `node`, `curl`, `jq`, `docker` e o plugin `compose` — os dois
ultimos existem para o command `deploy` falar com o daemon do host — e **nenhum script**: escrever
um command e' escrever um file no directory montado, nao reconstruir a image.

## Env e segredos

Credenciais (ex.: `DEPLOY_REGISTRY_USER`/`DEPLOY_REGISTRY_TOKEN`) nao sao mais repassadas a todo command container pelo `--executor-env` global do hub: chegam apenas as etapas que as declaram em `stage.env` (resolvidas do ambiente do proprio hub). As variaveis nao-secretas (`DEPLOY_PROJECT`/`SERVICE`/`DIR`/`FILES`/`STACK_DIR`, `PIPELINE_IMAGE`, `DEPLOY_REGISTRY`) continuam globais.

## Como o hub chama

- `argv[1]` (input do `ENTRYPOINT`) = **name do command**, que e o **name do file**
  em `/scripts` **sem a extensao**. `argv[2:]` vai como argumentos do script.
- O interpretador vem da extensao: `.sh`/`.bash` → `bash`, `.py` → `python3`,
  `.js`/`.cjs`/`.mjs` → `node`. Um file com outra extensao roda direto (vale o shebang
  dele); se nao for executavel, e' recusado. Uma so' image para as tres linguagens: o
  command novo nao pede image nova.
- O event chega por variavel de ambiente:
  - `EVENT_HUB_EVENT` — event em JSON
  - `EVENT_HUB_EVENT_ID` — id do event
  - `EVENT_HUB_ATTEMPT` — numero da tentativa
- `stdout`/`stderr` passam direto (o hub guarda em `tentativas.output`).
- **exit code 0 = success**; diferente de 0 = failure e o hub retenta pelo backoff do
  subscriber. Name missing imprime `unknown command: <name>` + a lista e sai com **64**.
- `runner.py --list` imprime, um por linha, os commands que a image despacha: e' o que o
  pre-flight do sandbox consulta em vez de adivinhar extensao.

## Variaveis de ambiente esperadas

Contexto do hub (sempre):

| variavel | descricao |
|----------|-----------|
| `EVENT_HUB_EVENT` | event em JSON |
| `EVENT_HUB_EVENT_ID` | id do event |
| `EVENT_HUB_ATTEMPT` | numero da tentativa |

Fields do event (JSON) que os commands usam: `event`, `title`, `series_id`,
`episodes`, `download_id`, `path`, `season`, `tvdb_id` (depende do topic).

APIs do stack (por env, **nunca fixas no codigo**; vem do hub/`.env`):

| variavel | obrigatoria | descricao |
|----------|-------------|-----------|
| `SONARR_URL` | sim | ex.: `http://sonarr:8989` |
| `SONARR_API_KEY` | sim | key da API do Sonarr (nao entra no repo) |
| `JELLYFIN_URL` | sim* | ex.: `http://jellyfin:8096` (default `http://jellyfin:8096`) |
| `JELLYFIN_API_KEY` | sim* | key da API do Jellyfin (nao entra no repo) |
| `PLEX_URL` | sim* | ex.: `http://plex:32400` (default `http://plex:32400`) |
| `PLEX_TOKEN` | sim* | token de API do Plex (nao entra no repo; o setup o le do `PlexOnlineToken` do `Preferences.xml`) |
| `TRANSMISSION_URL` | sim* | ex.: `http://transmission:9091/transmission/rpc` |
| `TRANSMISSION_USER` | nao | empty = sem auth |
| `TRANSMISSION_PASS` | nao | empty = sem auth |
| `HUB_URL` | sim* | endereco do proprio hub na rede do stack (`http://hub:8095`), repassado ao executor por `--executor-env`: e' por ele que um command devolve dado (`POST /events/<topico>`) |
| `JUSTWATCH_URL` | nao | default `https://apis.justwatch.com/graphql` |

\* usada pelos commands que falam com o Transmission.

Variaveis opcionais de cada command:

| command | variaveis (default) |
|---------|---------------------|
| `prioritize-episodes` | `PRIORIZA_EPS_PRIMEIROS` (3), `PRIORIZA_EPS_BAIXOS` (0), `PRIORIZA_EPS_SEQUENCIAL` (1), `PRIORIZA_EPS_POR_ARQUIVO` (1), `PRIORIZA_EPS_PRIMEIROS_PACK` (2), `PRIORIZA_EPS_TENTATIVAS` (20) |
| `license-br` | `LICENCA_BR_ESPERA` (90) — seconds antes do `MissingEpisodeSearch`; `0` pula a espera |
| `progressive-import` | `IMPORT_PASS_DEADLINE` (45 s: teto de cada passada), `IMPORT_FILE_WAIT` (20 s: teto da espera conjunta pelo `episodeFileId`) |
| `transmission-add` | `ANIME_DOWNLOAD_DIR` (`/downloads/anime` — o mesmo diretorio que o sampler filtra; o `dir` do event tem prioridade), `ANIME_DOWNLOAD_LABEL` (`anime-tracker`), `ANIME_INPLACE` (`0`; `1` = o `dir` e' a pasta final e o queue-gate remove sem apagar dado), `TRANSMISSION_ADD_CURL_TIMEOUT` (20 s por chamada; o script inteiro roda sob `timeout 100`), `TRANSMISSION_ADD_METADATA_TIMEOUT` (40 s esperando a lista de arquivos antes de declarar `metadata-unavailable`), `NARROW_DRY_RUN` (`1` = read-only, nenhum RPC que muda o cliente), `TRANSMISSION_ADD_CURL` (binario do curl; default `curl`, existe para os testes stubarem o RPC) |
| `transmission-select-files` | `TRANSMISSION_SELECT_FILES_CURL_TIMEOUT` (20 s por chamada), `TRANSMISSION_SELECT_FILES_WAIT` (60 s esperando os metadados do torrent no cliente) |
| `transmission-remove` | `ANIME_INPLACE` (`0`; `1` mantem o dado no `remove` — o payload e' o arquivo da biblioteca), `TRANSMISSION_REMOVE_CURL_TIMEOUT` (20 s por chamada; o script inteiro roda sob `timeout 100`) |
| `anime-download-progress` | `ANIME_DOWNLOAD_PROGRESS_TOPIC` (`download.progress`), `ANIME_DOWNLOAD_LABEL` (`anime-tracker`), `ANIME_DOWNLOAD_DIR` (`/downloads/anime`), `ANIME_API_URL` (vazio = sem o criterio de hash da fila), `ANIME_DOWNLOAD_CURL_TIMEOUT` (10 s; o script inteiro roda sob `timeout 25`) |
| `torrent-health` | `TORRENT_HEALTH_MIN_AGE` (120 s), `TORRENT_HEALTH_IDLE_SECONDS` (600 s), `TORRENT_HEALTH_MAX_HASHES` (100), `TORRENT_HEALTH_CURL_TIMEOUT` (10 s por chamada; o script inteiro roda sob `timeout 20`) |
| `deploy` | `DEPLOY_PROJECT` (obrigatoria), `DEPLOY_SERVICE` (obrigatoria), `DEPLOY_STACK_DIR` (obrigatoria: caminho do stack NO HOST, usado no `--project-directory` para resolver binds relativos e no `--env-file`), `DEPLOY_DIR` (`/stack`), `DEPLOY_FILES` (`/stack/docker-compose.yml`; lista `:`-separada dos `-f` do compose, na ordem do setup), `DEPLOY_REGISTRY`/`DEPLOY_REGISTRY_USER`/`DEPLOY_REGISTRY_TOKEN` (opcionais: login efêmero no registry antes do `pull`; vazio = registry público), `INGRESS_TRACKER_ALIAS` (opcional: alias reconectado à rede ingress depois do `up`, em stacks secundárias; vazio = não mexe), `INGRESS_NETWORK` (`ingress`: rede onde o alias é reconectado), `DEPLOY_PRUNE_OLD_IMAGES` (`1`: após deploy bem-sucedido remove as imagens antigas do repositório do serviço além das retidas; `0` desliga), `DEPLOY_KEEP_PREVIOUS_IMAGES` (`1`: quantas imagens anteriores manter além da atual, para rollback manual), `DEPLOY_USE_ARTIFACT` (`1`: aplica `EVENT_HUB_ARTIFACT` mapeando por serviço `anideck`→`ANIME_IMAGE`, `player`→`PLAYER_IMAGE`+`PLAYER_VERSION`, `hub`→`HUB_IMAGE`; `DEPLOY_ARTIFACT_ENV` sobrescreve o mapa; artefato publicado exige `remote_digest`/ref imutável e o container é conferido por `RepoDigests`; artefato comum `published:false` é aceito com o opt-in `DEPLOY_USE_ARTIFACT=1`: local por `local_image_id`, remote capture por `remote_digest`/`repo@digest`; `DEPLOY_ARTIFACT_ALLOW_LOCAL=1` legado). Artefatos `promote`/`smoke` com `image_artifact` são desembrulhados. Artefato local com `local_image_id` não roda `compose pull` (loga `deploy: local artifact; skipping pull`) e exige que o image id do container seja igual ao `local_image_id`. `DEPLOY_HEALTH_REQUIRE` (`path=value,...` no JSON de health; HTTP 200 não basta), `DEPLOY_HEALTH_EXPECT_VERSION` e `DEPLOY_HEALTH_VERSION_FROM_ARTIFACT=1` (a checagem de versão normaliza um prefixo `v` inicial em ambos os lados: `v0.6.18` equivale a `0.6.18`, `v0.6.18` continua diferente de `v0.6.17`/`0.6.17`; a mensagem de divergência mantém os valores originais). Saídas nomeadas: `64` inválido/artefato recusado, `20` identidade divergente, `21` health vermelho, `22` rollback falho; prune só após verde |
| `pipeline-capture` | `PIPELINE_IMAGE` (obrigatoria: `registry/owner/repo[:tag]`), `EVENT_HUB_EVENT_ID` (obrigatoria: id do `pipeline.requested`, vira `run_id`), `PIPELINE_NAME` (`anime-tracker`), `DEPLOY_REGISTRY` (default: primeiro segmento de `PIPELINE_IMAGE`), `DEPLOY_REGISTRY_USER`/`DEPLOY_REGISTRY_TOKEN` (login opcional; o token só vai no stdin do `curl`) |
| `pipeline-capture-multi` | `CAPTURE_PREFER` (`local`; `registry` prefere o registry), `EVENT_HUB_EVENT_ID` (obrigatoria), `PIPELINE_CAPTURE_REGISTRY_CMD`/`PIPELINE_CAPTURE_LOCAL_CMD` (default: os coletores ao lado do script) — se a fonte preferida falhar, usa a outra (`reason=fallback`) |
| `pipeline-gates` | `PIPELINE_GATES_IMAGE` (`node:26-slim`), `PIPELINE_GATES_GIT_IMAGE` (`alpine/git:latest`), `PIPELINE_GATES_VOLUME` (`event-hub-gates-work`) |
| `pipeline-prune-local` | `PIPELINE_LOCAL_PRUNE` (`1`: chave mestra; `0` desliga tudo), `PIPELINE_LOCAL_PRUNE_BUILD_CACHE` (`1`), `PIPELINE_LOCAL_PRUNE_DANGLING` (`1`), `PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL` (`24h`; `^[0-9]+(s\|m\|h)$`), `PIPELINE_DOCKER` (`docker`), `PIPELINE_NAME`, `EVENT_HUB_EVENT_ID`/`EVENT_HUB_RUN_ID` |

`ANIME_DOWNLOAD_DIR` e `ANIME_DOWNLOAD_LABEL` sao o **filtro** do fluxo de anime: `transmission-add`
grava o torrent com esses dois e `anime-download-progress` seleciona a fila por eles (label OU
diretorio, OU o hash que a fila do tracker declara em voo; variavel vazia desliga o criterio em vez de
casar com tudo). Os dois chegam ao executor
pelo `--executor-env` do `docker-compose.hub.yml`, que le do `.env` — mudar o destino do download e'
uma variavel so, nunca um `sed` no script. A regra do filtro mora em `scripts/lib/anime-filter.jq`
(rodada pelo `jq -f`), entao `tests/anime-filter.test.sh` a exercita sem hub nem Transmission.

Os commands sao **sincronos** (sem background): quem espera e o `timeout_ms` do
subscriber. Os tetos de tempo (`LICENCA_BR_ESPERA`, `IMPORT_PASS_DEADLINE`, `IMPORT_FILE_WAIT`)
existem pra sair 0 antes do timeout do hub. Sao **idempotentes**: se a acao ja
foi feita, sai 0 com uma line explicando.

## Commands

| command | topic | o que faz |
|---------|--------|-----------|
| `prioritize-episodes` | `episode.grabbed` | reordena a queue do Transmission da series por season/episode |
| `license-br` | `media.added` | detecta a license BR no JustWatch e applies o Quality Profile |
| `progressive-import` | `import.tick` (atividade `progressive-import-tick`, 20 s sempre ativa) | importa os files de um pack conforme terminam de baixar: **uma passada por tick**, sem laco; sem pack em voo a passada e' ociosa e sai 0. Devolve um event por ep no stdout (outputs declarativos em `media.imported`), sem nenhuma chamada HTTP de controle ao hub. Prova sem docker: `tests/progressive-import.test.sh` (Sonarr/Transmission falsos e um sink de hub que precisa ficar sem POSTs) |
| `jellyfin-refresh` | `media.imported`, `series.removed`, `file.removed` | sincroniza o Jellyfin: refresh no import; apaga o item (series por tvdb_id, ep por path) e restarts o Sonarr no SeriesDelete |
| `plex-refresh` | `media.imported`, `series.removed`, `file.removed` | flavor plex: scan da biblioteca (`GET /library/sections/all/refresh`) no import e na remoção — o scan do Plex pruna o item cujo file sumiu; o render do `events.json` mantém só um dos dois refresh por deploy |
| `transmission-add` | `download.queued` (anime-tracker) | adds o torrent do event no Transmission (`download-dir` = `dir` do event ou `ANIME_DOWNLOAD_DIR`, `paused=false`, label `anime-tracker`), sem duplicar; com `narrow_to_episodes` baixa só os arquivos dos episódios pedidos |
| `transmission-select-files` | `download.files-selected` (anime-tracker) | aplica a seleção de arquivos do pack: `files` e `episodes` (conjunto ativo cheio) substituem |
| `transmission-remove` | `file.removed` (anime-tracker e Sonarr) | aplica o `torrent_action` do event: `keep` só tira o arquivo excluído do wanted set do torrent (os outros episódios ficam), `remove` tira o torrent com os dados (com `ANIME_INPLACE=1` mantém o dado, que é o arquivo da biblioteca); campo ausente = `remove`; sem `info_hash` não faz nada |
| `anime-download-progress` | `download.progress.tick` (atividade `download-progress-tick`, 15 s) | sample o retrato do Transmission e republica em `download.progress` — **so' quando esse topico tem consumidor** |
| `torrent-health` | — (probe **sincrono** via `POST /run`) | responde, num JSON com uma entrada por hash, por que os torrents pedidos estao parados: peers conectados, trackers, ociosidade e veredito — um unico `torrent-get` para o lote inteiro |
| `deploy` | `pipeline.deployable` (pipeline comum sob comando; sem rotina periodica) | faz `docker compose pull` da imagem publicada de **um** servico e `up -d --no-deps` so' dele; termina com `deploy: unchanged` ou `deploy: recreated <id>`. Env: `DEPLOY_PROJECT` e `DEPLOY_SERVICE` (obrigatorias), `DEPLOY_STACK_DIR` (obrigatoria: caminho do stack NO HOST, passado de `--project-directory` para resolver binds relativos e de `--env-file`), `DEPLOY_DIR` (`/stack`), `DEPLOY_FILES` (lista `:`-separada dos `-f` do compose, na ordem do setup; default `/stack/docker-compose.yml`), `DEPLOY_REGISTRY`/`DEPLOY_REGISTRY_USER`/`DEPLOY_REGISTRY_TOKEN` (opcionais: login efêmero antes do `pull`), `INGRESS_TRACKER_ALIAS` (opcional: alias reconectado à rede ingress depois do `up`, em stacks secundárias; vazio = não mexe), `INGRESS_NETWORK` (`ingress`). O health gate opcional (`DEPLOY_HEALTH_URL`/`DEPLOY_HEALTH_REQUIRE`/`DEPLOY_HEALTH_EXPECT_VERSION`/`DEPLOY_HEALTH_VERSION_FROM_ARTIFACT=1`) aceita prefixo `v` equivalente na versão (`v0.6.18` == `0.6.18`) |
| `pipeline-capture` | `pipeline.requested` (modo `remote` da pipeline comum `anideck`, sob comando) | resolve no registry o digest da imagem e publica `pipeline.deployable` — **sem** o socket do Docker; emite o artefato canonico com `published:false`, `remote_digest`/`digest` e campos de release vazios (`local_image_id`, `version`, `commit`, `source_ref`, `channel`, `tags:[]`). Env: `PIPELINE_IMAGE` (obrigatoria), `PIPELINE_NAME` (`anime-tracker`), `DEPLOY_REGISTRY*` (login opcional) |
| `pipeline-capture-local` | manual (pipeline `anime-tracker`, modo `local`) | resolve uma imagem **ja' presente no daemon Docker local** (sem pull, sem login) e publica `pipeline.deployable` com `published:false` e `local_image_id` = id local (tambem em `digest`). Env: `DEPLOY_IMAGE` (ref exata, prioridade), `LOCAL_IMAGE`/`LOCAL_IMAGE_CANDIDATES` (lista alternativa), `PIPELINE_NAME` |
| `pipeline-capture-multi` | — (sem pipeline atribuida; substituido pelos modos `remote`/`local` da pipeline `anideck`) | roda os dois coletores (GHCR + daemon local), valida o JSON de cada um e publica `pipeline.deployable` com a imagem escolhida; `CAPTURE_PREFER=local\|registry` (default `local`) define a preferida e, se ela falhar, usa a outra (`reason=fallback`). Env: união de `PIPELINE_IMAGE`, `PIPELINE_NAME`, `DEPLOY_REGISTRY*`, `DEPLOY_IMAGE`/`LOCAL_IMAGE`/`LOCAL_IMAGE_CANDIDATES`, `CAPTURE_PREFER`, `PIPELINE_REGISTRY_URL`/`PIPELINE_CURL`/`PIPELINE_DOCKER`, `PIPELINE_CAPTURE_REGISTRY_CMD`/`PIPELINE_CAPTURE_LOCAL_CMD` |
| `pipeline-source-github` | modo `gated` da pipeline `anime-tracker` (stage `checkout`; ref pelo `SOURCE_REF` ou pelo `input.ref` do run) | resolve um commit no GitHub (`git ls-remote`) e, com `SOURCE_CHECKOUT=1`, clona em temp; publica `pipeline.deployable` como artefato `source`. Env: `REPO_URL`/`SOURCE_URL`, `SOURCE_REF`, `SOURCE_CHECKOUT`, `GITHUB_TOKEN`, `PIPELINE_NAME` |
| `pipeline-gates` | modo `gated` (stage `gates`, apos `checkout`) | clona a fonte num volume Docker compartilhado e roda `node scripts/gate.sh` (a mesma lane do CI) num container node; publica o artefato `source` recebido. Env: `PIPELINE_GATES_IMAGE` (`node:26-slim`), `PIPELINE_GATES_GIT_IMAGE` (`alpine/git:latest`), `PIPELINE_GATES_VOLUME` (`event-hub-gates-work`), `GITHUB_TOKEN` |
| `pipeline-build` | modo `gated` (stage `build`, apos `gates`) | consome o artefato `source`, roda `docker build` com `BUILD_CONTEXT`/`BUILD_DOCKERFILE`/`BUILD_TAG` e publica o artefato `image` em `pipeline.deployable`. Env: `BUILD_CONTEXT`, `BUILD_DOCKERFILE`, `BUILD_TAG`, `PIPELINE_NAME` |
| `pipeline-package-build` | stage `build` da pipeline de release de pacotes | checkout de uma tag/commit pinado do `nervature` em temp, aplica a versao na copia temporaria, roda `cargo build --release --locked --target x86_64-unknown-linux-musl` e copia os 3 binarios estaticos musl para `target/release/`, gera tarball + `SHA256SUMS-linux-x86_64.txt`, os 4 pacotes via `nfpm` (`VERSION=<versao>`) e smoke local de instalacao em container limpo (Alpine musl incluso); escreve `packages.json` em `PIPELINE_PACKAGE_DIR`. Env: `PIPELINE_RELEASE_VERSION`, `PIPELINE_RELEASE_CHANNEL` (`stable\|prerelease`), `PIPELINE_PACKAGE_DIR`, `PIPELINE_RELEASE_REF`/`PIPELINE_RELEASE_COMMIT` (pin), `PIPELINE_PACKAGE_REPO_URL`, `GITHUB_TOKEN` (opcional no clone, so via `GIT_CONFIG_*`), `PIPELINE_NFPM`/`PIPELINE_CARGO`/`PIPELINE_PACKAGE_DOCKER` |
| `pipeline-package-publish` | stage `publish` da pipeline de release de pacotes | monta o tree `apt/`/`rpm/`/`apk/`/`pacman/` + `index.html`, exige SHA256 dos 4 artefatos + indices e validacao local; registra o commit anterior do `gh-pages` como backup, faz commit normal e `git push` com `GITHUB_TOKEN` via env `GIT_CONFIG_*` (header escopado ao host, nunca URL/argv/log), smoke pos-push pela URL (download + SHA256 + instalacao) e rollback `--force-with-lease` ao commit anterior em falha. `prerelease` so publica subtree versionado sem tocar o estavel; `stable` empurra artefatos, roda smoke e so entao promove os indices estaveis num commit separado. Env: `PIPELINE_PACKAGE_DIR`, `GITHUB_TOKEN`, `PIPELINE_PACKAGE_PAGES_URL`/`PIPELINE_PACKAGE_PAGES_BRANCH`, `PIPELINE_PACKAGE_URL_BASE`, `PIPELINE_CURL`/`PIPELINE_PACKAGE_DOCKER` e overrides de ferramentas |
| `pipeline-package-prune` | stage `prune` pos-verde (F2.4) | mantem so a versao publicada mais recente (default: ultimo estavel; `PIPELINE_RELEASE_VERSION` explicito; `PIPELINE_PACKAGE_KEEP_PREVIOUS=1` guarda o anterior a pedido do operador), remove artefatos antigos dos 4 formatos e diretorios de pre-release, exige ao menos uma fonte de referencia nao vazia (fail closed como prune de imagens; `PIPELINE_PACKAGE_REFERENCES_FILE`/`PIPELINE_PACKAGE_REFERENCE_FILES`/`PIPELINE_PACKAGE_REFERENCES_CMD`) e bloqueia se versao removida aparecer em referencia em uso, regenera indices/SHA256SUMS e faz commit/push normal listando removidos. Env: `GITHUB_TOKEN`, `PIPELINE_PACKAGE_PAGES_URL`/`PIPELINE_PACKAGE_PAGES_BRANCH` |
| `pipeline-hub-manifest-compat` | stage `compat` da release do hub (F1.6; sob comando/release) | roda a matriz fixa `{hub prod, latest, candidato} x {manifest develop, prod}` (6 celulas) com cada hub pinado por digest: pull + create + `docker cp` do events.json renderizado + start e prova `/health`/`/ready`/`/status`; devolve o artefato de entrada (smoke) com `compat.matrix`/`passed`/`promotion_blocked`; `latest x develop` vermelho marca `blocking_cell=latestxdevelop` e bloqueia `promote`. Env: `HUB_COMPAT_PROD_REF`/`HUB_COMPAT_LATEST_REF`, `HUB_COMPAT_PROD_MANIFEST_DIR`/`HUB_COMPAT_MANIFEST_DEVELOP_DIR` (ou clone develop), `PIPELINE_IMAGE_REPO`, `PIPELINE_DOCKER`/`PIPELINE_CURL`, `HUB_COMPAT_WAIT_SECS`. Sem activity/cron/actions; manifest prod e' copia/fixture read-only (`/stack` nunca /opt/stacks) |
| `pipeline-prune-local` | stage `local-prune` das releases (depois de `prune`; depois de `deploy` no `translator-release`) | limpeza best-effort do daemon local depois do release verde: `docker builder prune -af` e `docker image prune -f --filter until=24h` (a janela de 24h preserva a imagem de rollback recente). Nunca usa `image prune -a`, `system prune` ou `rmi`, então bases, imagens em uso e stacks vizinhos ficam intactos, e as tags protegidas (`hub-executor:local`, `hub-executor:trace-95538a3`, `ffmpeg-tools:local`, `translator:latest`) nunca são alvo. Emite uma linha JSON no stdout (`kind:"local_prune"`, `result:"pruned\|disabled\|noop\|partial"`, `build_cache`, `dangling`, `warnings`, `pipeline`, `run_id`); falha de cada ação vira warning no JSON/stderr e não aborta a outra nem o release verde (exit 0), e config inválida sai 64 sem chamar o Docker. Env: `PIPELINE_LOCAL_PRUNE` (mestra, `1`), `PIPELINE_LOCAL_PRUNE_BUILD_CACHE` (`1`), `PIPELINE_LOCAL_PRUNE_DANGLING` (`1`), `PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL` (`24h`), `PIPELINE_DOCKER` (`docker`), `PIPELINE_NAME`, `EVENT_HUB_EVENT_ID`/`EVENT_HUB_RUN_ID` |

Os commands que declaram `docker: true` (como `deploy`, `pipeline-prune-images` e
`pipeline-prune-local`) recebem do hub o socket (rw) e o directory do stack (ro, em `/stack`)
**so'** no container descartavel do subscriber. Por isso a image carrega `docker` + `compose`,
e nenhum outro command herda esses mounts.

### `transmission-add`

Ponta de download do anime-tracker: recebe o event `download.queued`
(contrato em `anime-tracker/docs/contracts.md`) e entrega o torrent ao Transmission.

| field do event | uso |
|---|---|
| `download_id` | so aparece no log (liga o log ao row da queue) |
| `magnet` / `torrent_url` | uma das duas; `magnet` tem prioridade; nenhuma das duas → **exit 2** |
| `info_hash` | usado no `torrent-get` de dedupe; ausente → extraido do `xt=urn:btih:` do magnet; sem hash o narrowing e pulado |
| `title` / `series_title` | so log |
| `season` / `episodes` | contexto do narrowing: quais arquivos do pack nomeiam esses episódios |
| `narrow_to_episodes` | `true` baixa **só** os arquivos de `episodes`; `false`/ausente baixa o torrent inteiro |
| `dir` | opcional: destino do torrent dentro do cliente. Tem prioridade sobre `ANIME_DOWNLOAD_DIR`; com `ANIME_INPLACE=1` e' a pasta final da serie (`/animes/<Serie>`) e o log diz `dir=... (event)` |

- **Idempotente**: `torrent-get` by hash antes do add; se o torrent ja existe, loga
  `already-added` e **ainda aplica o narrowing** nesse caminho (um retry do hub nao pode pular a
  selecao). O `duplicate torrent` do proprio Transmission tambem conta como `already-added`
  (disco nunca recebe duas copias).
- **Sessao RPC**: o `X-Transmission-Session-Id` e obtido **uma vez** e guardado em file dentro do
  `WORK_DIR` do run. A variavel de shell nao servia: o `rpc` e chamado por command substitution
  (`resp=$(rpc ...)`), entao a atribuicao morria com o subshell e **toda** chamada refazia o
  handshake 409 — o que enchia o `attempts.output` e gastava o tempo dos metadados em
  handshakes.
- **Narrowing** (`narrow_to_episodes: true`): o add e feito `paused: true`; o command **inicia** o
  torrent so' para receber a lista de arquivos (torrent parado nao anuncia e nunca recebe os
  metadados de um magnet — medido: parado 36 s = 0 peers/0 files; o mesmo torrent iniciado =
  metadados em 6 s), espera a lista (`torrent-get` a cada 1 s ate
  `TRANSMISSION_ADD_METADATA_TIMEOUT`, 40 s), calcula os índices com
  `scripts/lib/episode-files.sh` e aplica `torrent-set` com `files-wanted` = os arquivos que
  nomeiam o conjunto alvo, `files-unwanted` = o resto e `priority-normal` = todos. A janela
  entre o start e o `torrent-set` e' de um poll (~1 s) e e' o unico preco de descobrir a lista
  sem baixar o pack. O conjunto alvo e' o **conjunto ativo cheio do hash** publicado pelo api
  em `active_episodes` (S71; sem o campo, `episodes` da row) e a selecao **substitui** o wanted
  atual — nunca une com ele: um episodio ja importado nao pode continuar querido so porque o
  cliente ja o trazia assim (f708547e). Log de sucesso:
  `selected: <k> of <n> files (episodes 3) name="<torrent>"`.
- **Contrato do narrowing: aplica ou falha alto.** Se a selecao nao pode ser aplicada — metadados
  que nao chegam (`narrow-failed: metadata-unavailable`), nenhum arquivo nomeando o episodio
  (`narrow-failed: no-file`, seguido da lista de arquivos que ele viu) ou `torrent-set` recusado
  (`narrow-failed: rpc-error`) — o torrent fica **PAUSADO** (`left-paused: <hash>`) e o exit e' !=
  0, para o hub retentar. Nunca "exit 0 com o pack inteiro". O unico caminho que adiciona o
  torrent inteiro e' o evento sem intencao de narrowing (`narrow_to_episodes` false/ausente) ou
  sem `info_hash`/`episodes` (`narrow-skipped:`).
- **Exit codes**: `0` added ou ja presente com o narrowing aplicado; `2` event invalido (sem
  `EVENT_HUB_EVENT`, JSON quebrado, sem magnet e sem url); `1` failure de RPC (rede, HTTP != 200,
  add/set recusado); `3` narrowing **nao aplicado** (metadados, nenhum arquivo, set recusado) —
  retentavel, torrent deixado pausado.
- **Trap de saida**: se o processo morrer (kill do `timeout`, erro de RPC, `set -e`) depois de
  ter iniciado o torrent para os metadados e antes de aplicar a selecao, o `EXIT` trap para o
  torrent (`guard: <hash> left paused`) — um kill no meio da espera nao deixa o pack baixando.
- **`NARROW_DRY_RUN=1`**: modo read-only para diagnostico ao vivo contra um cliente real. Faz os
  mesmos `torrent-get`, loga `dry-run: would set files-wanted=…` / `would torrent-start/stop` e
  **nao** envia `torrent-add`, `torrent-set`, `torrent-start` nem `torrent-stop`.
- **`labels`**: Transmission < 3 nao conhece o argumento. Quando o add e recusado, o command loga
  e retenta **uma** vez sem `labels` (mantendo o `paused` do narrowing), pra o download comecar
  mesmo assim.
- **Tempo**: cada `curl` tem `--max-time 20` e o script roda inteiro sob `timeout 100`. O
  `timeout_ms` do subscriber em `scripts/events.json` e 120 s (folga de 20 s); mexer no teto do
  script exige mexer no subscriber. A cadeia e' `METADATA_TIMEOUT (40) < hard cap (100) <
  timeout_ms (120)`. Com exit 3 o hub retenta pelo backoff do subscriber — o pack que nao casa
  com nenhum arquivo retenta para sempre (de proposito: o delivery fica **falhando**, nao
  "sucesso com o pack inteiro"), e cada retry reconcilia a selecao no caminho `already-added`.

*Prova*: `tests/transmission-add.test.sh` (curl/RPC falsos) cobre handshake unico,
selecao no caminho `already-added`, timeout de metadados deixando o torrent pausado com exit 3,
`no-file` com a lista de arquivos no log, extras nunca casando, conjunto ativo como replace do segundo episodio,
`narrow_to_episodes=false`, o modo dry-run e o destino do `dir` do event (in-place). O mesmo teste
rodado contra o script anterior **falha em 14 dos 37 checks originais** — ele fixa exatamente o
comportamento que deixou o pack passar.

### `transmission-select-files`

Aplica a selecao de arquivos de um pack publicada pelo anime-tracker
(`download.files-selected`). O event traz **uma** das duas formas:

| forma | efeito |
|---|---|
| `files: [3,4,5]` | **substitui** a selecao (modal da fila) |
| `episodes: [1,4]` | **substitui** a selecao pelos arquivos que nomeiam esses episodios (conjunto ativo cheio do hash, S71) |

As duas juntas (ou nenhuma) → **exit 2**. No modo `episodes` o torrent pode ainda nao estar no
cliente (o add acabou de ser publicado): o command espera ate
`TRANSMISSION_SELECT_FILES_WAIT` (60 s, poll de 2 s) e, se nao aparecer, loga `not-live: <hash>`
e sai **0** — retentar nao resolveria. Se nada mudaria, loga `already-selected` e sai 0; se
nenhum arquivo casa, loga `no-file` e sai 0. O modo `files` continua sendo substituicao e valida
os índices contra `files | length`.


### `transmission-remove`

Tira do Transmission o torrent que produziu o arquivo excluído pelo usuário (topic `file.removed`
do anime-tracker). O event traz `info_hash` (lower-case, 40 hex) e `torrent_action`, que diz quanta
coisa daquele torrent ainda está na biblioteca:

| `torrent_action` | o que o command faz |
|---|---|
| `keep` | ainda sobrou episódio do pack na biblioteca: o torrent **fica** no cliente e só o arquivo excluído sai do wanted set (`torrent-set` com `files-unwanted: [índice]`), então o Transmission não baixa de novo nem reporta dado faltando |
| `remove` | nenhum arquivo daquele torrent sobrou na biblioteca: `torrent-remove` com `delete-local-data: true`, levando o diretório do payload junto (com `ANIME_INPLACE=1` o payload **é** o arquivo da biblioteca, então o dado fica: `delete-local-data: false`) |
| ausente | event enfileirado antes do campo existir: vale `remove`, exatamente o comportamento anterior |

- **Como o `keep` acha o arquivo**: `path` é o caminho na biblioteca (pós-import) e o torrent nomeia
  seus arquivos relativo ao `downloadDir`, então `basename(path)` quase nunca é um nome que o cliente
  conhece — o importador renomeia para `<Série> - S01E02 - <Título>.mkv`. A chave exata é
  `torrent_path`, o nome que o próprio torrent carrega para aquele arquivo e que o api gravou no
  import: quando o event traz o campo, a comparação é `files[].name == torrent_path` (caminho
  completo). Sem o campo — event enfileirado antes dele existir — sobra o basename de `path` contra o
  basename de cada `files[].name`. O campo `files` só é pedido nesse modo, porque a lista de um pack é
  a maior parte do payload; o mesmo predicado vale para achar o índice e para ler o `wanted` em
  `fileStats`, então o índice conferido e o índice enviado não podem divergir.
- **`keep` nunca remove o torrent**: sem arquivo casando (`keep: no file matched (torrent_path|basename) ...`), torrent com um
  único arquivo (desmarcar o único arquivo deixaria o wanted set vazio) ou `path` ausente no event,
  o command loga e sai **0** sem nenhum RPC que muda o cliente.
- **`delete-local-data: true` é o contrato do `remove`**: o api do anime-tracker só manda `remove`
  quando o último episódio do pack saiu da biblioteca, então não há mais arquivo daquele torrent a
  preservar. O `keep` existe justamente para o caso em que ainda há. Com `ANIME_INPLACE=1` o valor
  vira `false` (o log diz `in-place: keeping data`): o torrent baixou direto na pasta final, então o
  payload é o próprio arquivo da biblioteca e removê-lo apagaria a série.
- **Sem hash, sem erro**: o mesmo tópico recebe o `EpisodeFileDelete` do Sonarr, cujo payload não
  tem `info_hash` (o contrato manda `null`). Hash ausente, `null`, vazio ou fora do formato (40 hex)
  loga `skip: no usable info_hash` e sai **0**, sem nenhum RPC; retentar para sempre não resolveria.
- **`torrent_action` desconhecido**: valor fora de `keep`/`remove` é bug do produtor; o command loga
  `skip: unknown torrent_action` e sai **0** sem tocar no cliente — um typo não pode apagar dados nem
  virar retry infinito.
- **Idempotente**: torrent já fora do cliente loga `already-absent: <hash>` e sai 0; arquivo que já
  está fora do wanted set loga `already-unwanted: ...` e sai 0, sem `torrent-set`. Sucesso loga
  `removed: "<nome>" (<hash>) dir=<downloadDir>` ou
  `kept: "<nome>" (<hash>) unselected index <i> of <n> file(s) file="<basename>"`.
- **Exit codes**: `0` removido, arquivo desmarcado, já ausente, já fora do wanted set ou sem hash;
  `2` event inválido (sem `EVENT_HUB_EVENT`, JSON quebrado); `1` failure de RPC (rede, HTTP != 200,
  remove ou set recusado) — o único caso que vale retry do hub.
- **Tempo**: cada `curl` tem `--max-time` de `TRANSMISSION_REMOVE_CURL_TIMEOUT` (20 s) e o script
  roda inteiro sob `timeout 100`; o `timeout_ms` do subscriber em `scripts/events.json` é 120 s.
- **Prova sem docker**: `executor/tests/transmission-remove.test.sh` sobe um RPC falso em loopback
  (handshake 409, `torrent-get` com um pack de 4 arquivos, `torrent-remove`/`torrent-set` com
  resultado configurável) e roda o script real contra ele: 86 asserções cobrem os exits 0/1/2, os
  skips, o hash normalizado no `ids`, `keep` desmarcando exatamente o índice achado por `torrent_path`
  (arquivo renomeado na biblioteca) e por basename (event antigo, sem o campo), sem nenhum
  `torrent-remove`, `keep` sem match / torrent de um arquivo / sem lista de arquivos / já ausente /
  já fora do wanted set, basename repetido em dois diretórios, `remove` e campo ausente com
  `delete-local-data: true`, `remove` in-place com `delete-local-data: false`, ação desconhecida e o
  `Authorization`.


### `anime-download-progress`

Adaptador do relogio para o progresso do download. O Transmission nao avisa progresso (o unico
gancho nativo, `script-torrent-done`, so' fala no fim), entao a atividade `download-progress-tick`
publica um tick a cada 15 s em `download.progress.tick`, este command pergunta o retrato ao cliente
e **devolve o dado no stdout**. Quem publica e' o hub, nos destinos que o subscriber declara em
`outputs` (no `events.json`): `{"kind":"event","topic":"download.progress"}` — entrega duravel, com
retry, o mesmo fan-out de qualquer event — e `{"kind":"stream","topic":"download.progress"}` — o
canal ao vivo (SSE). Um retrato, dois planos, e o script nao tem caminho HTTP de escrita: onde
escrever e' contrato declarado no hub, nao codigo repetido em cada command.

**Gate — quem decide se a amostragem existe e' o consumidor.** Antes de falar com o Transmission o
command pergunta duas coisas ao hub: `GET /topics` (existe subscriber `active` em
`download.progress`?) e `GET /stream/stats` (tem conexao SSE viva nesse topico?). Sem nenhum dos
dois ele sai **0** sem consultar o cliente e sem publicar — a atividade fica agendada para sempre,
mas o custo real (RPC + linha no banco + delivery) so' existe enquanto alguem consome. Publicar
para ninguem nao e' erro; amostrar para ninguem e' desperdicio.

| field do event publicado | origem no Transmission |
|---|---|
| `info_hash` | `hashString`, minusculo — **chave do join** com a fila do anime-tracker |
| `name`, `download_dir` | `name`, `downloadDir` |
| `percent` | `percentDone` em 0..100 com 1 decimal |
| `rate_download` / `rate_upload` | `rateDownload` / `rateUpload` (bytes/s) |
| `eta_seconds` | `eta` (-1/-2 quando o cliente nao sabe) |
| `status` | `status` do Transmission (1 check-wait, 2 checking, 3 download-wait, 4 downloading, 5/6 seed) |
| `left_bytes` / `total_bytes` / `downloaded_bytes` | `leftUntilDone` / `totalSize` / `downloadedEver` |
| `error` / `error_string` | `error` / `errorString` |

So' entra torrent **do anime** (label `anime-tracker` do `transmission-add`, ou `downloadDir` sob
`/downloads/anime`, ou o hash que a fila do anime-tracker declara em voo) **em andamento** (falta de
bytes e status 1..4). O hash e' o criterio que cobre o torrent ja' presente no cliente antes do
`transmission-add` — add manual, linha de outro deploy — que nao tem label nem diretorio do anime e
sumiria do retrato mesmo baixando. Terminado, parado ou de outro diretorio fica fora: o fim quem
anuncia e' o `download.completed` do gancho do Transmission, e um torrent abandonado nao pode
publicar a cada 15 s. Sem nenhum torrent em andamento o script nao publica nada (sai 0).

Prova medida (`/tmp/e2e-progress/run.sh`, hub + Transmission falso descartaveis, 20/20 PASS): gate
fechado = 0 consultas ao RPC e 0 events; SSE conectado = event publicado e recebido com o torrent
certo; subscriber declarado = delivery `delivered`; e o intervalo disparou sozinho, 1 consulta por
event publicado.

### `torrent-health`

Sonda **síncrona** e **em lote**: o tracker aprende a porcentagem (`download.progress`) mas não
**por quê** o torrent parou; este command é o porquê. O hub o roda num container descartável
(`POST /run`) e devolve o JSON para o anime-tracker decidir a troca do torrent. Nada é publicado,
nada é agendado e nenhum tópico é criado.

O lote é o ponto: um evento carrega todos os hashes da passada e o script faz **um** `torrent-get`
com todos os ids. O custo dominante é o spawn do container, então N torrents custam o mesmo que um —
a passada inteira do vigia cabe em um container.

**Input** (`EVENT_HUB_EVENT`):

```json
{ "info_hashes": ["0123456789abcdef0123456789abcdef01234567", "456789abcdef0123456789abcdef0123456789ab"] }
```

`info_hashes` é obrigatório (array, 1..`TORRENT_HEALTH_MAX_HASHES` = 100); cada item é normalizado
por `scripts/lib/info-hash.sh` (trim + lower-case, só 40 hex) e os duplicados são colapsados
preservando a ordem. Um hash inutilizável, um array vazio ou um lote acima do teto → **exit 2**.

**Output** — exatamente um objeto JSON no stdout, nada mais (os logs vão para stderr), com **uma
entrada por hash pedido, na ordem pedida**:

```json
{
  "event": "torrent.health.batch",
  "checked_at": "2026-10-31T18:04:22Z",
  "count": 1,
  "torrents": [
    {
      "info_hash": "0123...",
      "found": true,
      "name": "Show S01 1080p",
      "status": 4,
      "status_name": "downloading",
      "percent": 3.2,
      "rate_download": 0,
      "eta_seconds": null,
      "peers_connected": 0,
      "peers_sending": 0,
      "trackers": [
        { "host": "tracker.example", "announce": "success", "seeds": 3, "leechers": 12,
          "last_announce_at": "2026-10-31T17:59:00Z" }
      ],
      "age_seconds": 540,
      "idle_seconds": 515,
      "error": 0,
      "error_string": "",
      "verdict": "no_peers",
      "reason": "0 peers connected, incomplete, idle 515s, tracker announced 3 seeds"
    }
  ]
}
```

O pareamento com o cliente é por `hashString` normalizado (o Transmission devolve UPPER case), então
um hash ausente no cliente não contamina os outros: ele vira `missing` no próprio slot.

| verdict | regra (a primeira que casa vence) |
|---|---|
| `missing` | o cliente não tem o hash (`found:false`, demais campos no default, `status_name:"missing"`) |
| `complete` | `percentDone >= 1` (100 %) |
| `stopped` | `status_name` em `stopped`/`seeding`/`seed-wait`/`checking`/`check-wait` — não é assunto da sonda |
| `no_peers` | incompleto, `peers_connected == 0`, `age_seconds >= TORRENT_HEALTH_MIN_AGE` (120) |
| `idle` | incompleto, `peers_connected > 0`, `rate_download == 0`, `idle_seconds >= TORRENT_HEALTH_IDLE_SECONDS` (600) |
| `healthy` | o resto |

- `status` é o código do Transmission (0 stopped, 1 check-wait, 2 checking, 3 download-wait,
  4 downloading, 5 seed-wait, 6 seeding) e `status_name` a tradução.
- `percent` é `percentDone` em 0..100 com uma decimal; `eta_seconds` é `eta` ou `null` quando o
  cliente não sabe (-1/-2).
- `age_seconds` = agora − `addedDate`; `idle_seconds` = agora − `activityDate`. Quando o cliente reporta
  `activityDate` 0 (nunca ativo), a ociosidade é medida desde `addedDate` — meio século de "idle" não
  é resposta para ninguém.
- `trackers[]` vem de `trackerStats`: `host`, o desfecho do último announce
  (`success`/`failure`/`pending`), `seeds`/`leechers` e `last_announce_at` em ISO-8601 UTC.
  `seeds`/`leechers` **-1** significa "o tracker nunca respondeu" e atravessa intacto — não é
  achatado para 0.
- `reason` é uma frase curta, as mesmas palavras que a UI mostra.

**Exit codes**: `0` um veredito foi produzido — **inclusive `missing`** (o veredito fala do
torrent, o exit code fala da sonda); `1` falha de RPC (inalcançável, HTTP != 200, `torrent-get`
recusado ou resposta ilegível) — o único caso que vale retry; `2` input inválido (sem
`EVENT_HUB_EVENT`, JSON quebrado, sem `info_hash` usável).

**Um RPC só, read-only**: `torrent-get` com `ids:["<hash>"]` e os campos fixos — nunca
`recently-active`, nunca uma segunda chamada, nada é adicionado/iniciado/parado/removido.
O handshake `409`/`X-Transmission-Session-Id` é o mesmo dos scripts vizinhos.

**Tempo**: cada `curl` tem `--max-time 10` e o script inteiro roda sob `timeout 20`, dentro do
`timeout_ms` de 30 s do caller.

*Prova*: `tests/torrent-health.test.sh` sobe um RPC falso em loopback (handshake, modos
`no-peers`/`healthy`/`one-peer`/`complete`/`stopped`/`idle`/`young`/`never-active`/`unknown-tracker`/
`pair`/`upper`/`absent`/`http-500`/`refused`/`no-torrents`) e roda o script real: 141 asserções cobrem
os seis vereditos, a ordem das regras, os dois limiares por env, o `-1` do tracker preservado, os
exits 0/1/2, o hash normalizado, **um RPC para N hashes** (ordem, duplicados, hash ausente no próprio
slot, teto do lote), o evento antigo de hash único recusado, a pureza do stdout e o Basic auth.

### `telegram-monitor`

Roda a cada 10 min pela activity `telegram-monitor-poll` (pipeline `telegram-monitor`,
stage unico com `data_dir` e `max_attempts: 1`). A fonte da verdade e' este diretorio:
`telegram-monitor.py` (+ `dedupe.py`/`notify.py` irmaos), `channels.txt` e `produtos.json`.
A copia antiga no host (`~/projects/telegram-monitor`, timer systemd desligado no cutover)
e' arquivo morto — regra nova entra aqui, nunca la'.

Estado em `$EVENT_HUB_DATA_DIR` (`/data` RW do stage; no host,
`/opt/stacks/anime2/telegram-monitor/data`): `seen.json`, `keys.json`, `links.json`,
`matches.jsonl`. A persistencia do dedupe e' adiada para o fim da rodada (`salvar()`,
depois do `seen.json`) — timeout no meio nao deixa o disco meio-avancado.
Tokens via env do hub (`TELEGRAM_BOT_TOKEN`/`TELEGRAM_ALLOWED_USER_ID` e o par
`TELEGRAM_ALERT_*`), nunca hardcoded. Prova: `executor/tests/telegram-dedupe.test.sh`.

## Pipelines de release explicitas (config/eventos)

O build comum (`anideck`, `media-stack`, `event-hub`) fica **somente local**: sem
`PIPELINE_PUBLISH`/`PIPELINE_PUBLISH_TAG`, sem login/push e sem alvo `:local` em registry.
Publicacao existe apenas nas pipelines explicitas `anideck-release`, `liveplay-release`,
`nervature-release` e `nervature-packages-release`, declaradas em `scripts/events.json` com
inputs `PIPELINE_RELEASE_CHANNEL` (`stable|prerelease`), `PIPELINE_RELEASE_VERSION`,
`PIPELINE_RELEASE_COMMIT` e `PIPELINE_RELEASE_REF`.

- Imagens: `build` (`pipeline-build` local) → `publish` (`pipeline-publish-image`: tags imutaveis
  `vX.Y.Z`, nunca `latest`) → `smoke` (`pipeline-smoke-image`: tag exata/digest em daemon limpo)
  → `promote` (`pipeline-promote-image`: somente `stable`, move `latest` apos smoke verde;
  `prerelease` nunca move `latest`) → `deploy` (`deploy` com `DEPLOY_USE_ARTIFACT=1`, artefato
  remoto/digest do promote, health/verify e rollback do `deploy.sh`; `anideck-release` e
  `liveplay-release`; no hub o self-deploy e' `hub-deploy`) → `prune` (`pipeline-prune-images`).
  Sem activity periodica de publish/promote/prune. No prune de imagens, referencia por tag so
  bloqueia a tag nua ou o ref exato do pacote (`$REPO:$tag`); a mesma tag em outro repositorio
  (ex.: `liveplay:v1.2.0` local) nao bloqueia, e referencia por digest continua bloqueando
  independentemente do prefixo.
- Smoke: o `executor/Dockerfile` traz `ffmpeg`/`ffprobe` estaticos (multi-stage
  `mwader/static-ffmpeg`) para o smoke do liveplay; `FFMPEG_BIN`/`FFPROBE_BIN` vindos do `.env`
  do host que nao existam no executor caem para o `ffmpeg`/`ffprobe` do PATH, e
  `PIPELINE_SMOKE_FFMPEG`/`PIPELINE_SMOKE_FFPROBE`/`PIPELINE_SMOKE_RUN_ARGS` sao repassados por
  `docker-compose.hub.yml`. Os probes HTTP rodam DENTRO do container alvo via `docker exec`
  (`lib/container-probe.sh`: detecta curl/node/python3/wget, corpo por `docker cp`; sem `-p
  127.0.0.1` e sem curl no loopback do executor, que vive em `media_net`), falhando fechado sem
  ferramenta. Para `anideck`, o smoke sobe por padrao um sidecar de hub fake a partir da propria
  imagem puxada (node HTTP `/health` 200 em `127.0.0.1:8095`, mesma netns) — sem relaxar
  `status/db/hub=ok`; `PIPELINE_SMOKE_RUN_ARGS` com `HUB_URL=...` desliga o sidecar.
- Pacotes: `checkout` (`pipeline-source-github` pinado) → `gates` (`pipeline-cargo-gates`:
  `cargo test`) → `build` (`pipeline-package-build`) → `publish`
  (`pipeline-package-publish`, smoke pos-push e rollback; `prerelease` nao altera estavel) →
  `prune` (`pipeline-package-prune`, fail-closed sem referencias nao vazias).
- Os inputs de release (`PIPELINE_RELEASE_VERSION/CHANNEL/COMMIT/REF`) sao declarados
  como `inputs` das pipelines; o motor entrega o run input aninhado (`input.inputs`) como
  `EVENT_HUB_INPUT_<NOME>` (o mesmo `stage_env` do hub). Os scripts das etapas leem esse
  contrato pelo helper unico `lib/release-inputs.sh` (precedencia
  `EVENT_HUB_INPUT_*` > `PIPELINE_RELEASE_*` de execucao manual). Nao existe `when` sobre
  input aninhado: o motor compara chaves de topo e tais condicoes seriam sempre puladas.
  O ambiente `release` fixa repo/perfil de smoke; `PIPELINE_PROMOTE_PRERELEASE_POLICY=skip`
  faz `promote` de prerelease emitir `passed:true/result:skipped` (nunca move `latest`).
- Checkout/build pinados: `pipeline-source-github.sh` usa `PIPELINE_RELEASE_REF/COMMIT` (nao
  `SOURCE_REF`/main) e valida o commit resolvido/clonado; `pipeline-build.sh` valida o commit
  efetivamente clonado contra o pin e, quando ha versao de release, injeta
  `APP_VERSION`/`APP_REVISION`/`APP_SOURCE` + labels OCI `org.opencontainers.image.*`,
  ajustando `VERSION`/Cargo version apenas na copia temporaria do build.
- Cadeia de artefatos no unico `EVENT_HUB_ARTIFACT` do motor: `publish` emite o artefato
  publicado; `smoke` o devolve em `image_artifact`; `promote` aceita `smoke` e carrega
  `image_artifact`+`smoke_artifact` (stable promovido ou prerelease skipped); `prune` consome
  esses campos sem depender de env de artefato externo. Pacotes usam o mesmo `data_dir`
  (`/var/lib/nervature/release-packages` host -> `/data` no executor) em build/publish/prune.
- Tokens (`GITHUB_TOKEN`, `GHCR_TOKEN`/`PIPELINE_PUBLISH_TOKEN`) chegam somente por ambiente do
  hub/stage (`docker-compose.hub.yml`), nunca no repo/argv/URL/log.
- Self-deploy do hub: a pipeline `nervature-release` chama `hub-deploy` (script real
  `hub-deploy.sh`) nas fases `hub-gate` → `hub-snapshot` → `hub-apply` (sem `pipeline-restart-hub.sh` em producao). O script aceita
  invocacao do pipeline sem argv: fase por `HUB_DEPLOY_PHASE` ou derivada de `EVENT_HUB_STAGE`
  (`hub-gate`→`gate`, `hub-snapshot`→`snapshot`, `hub-apply`→`apply`), instancia por
  `HUB_DEPLOY_INSTANCE` (default `anime2` no hub), `HUB_DEPLOY_EXPECT_IMAGE` derivado do
  `image_artifact.ref` (`repo@digest`) quando ausente e `HUB_DEPLOY_EXPECT_VERSION` derivado do
  input de release (`EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION`/`PIPELINE_RELEASE_VERSION`) ou do
  `.image_artifact.version`/`.version` quando ausente (o alias legado
  `HUB_DEPLOY_EXPECTED_VERSION` continua aceito pelo script, mas events/compose usam so
  `HUB_DEPLOY_EXPECT_VERSION`); com `HUB_DEPLOY_SKIP_PRERELEASE=1` e canal prerelease a fase
  sai 0 sem tocar em nada.
- Sync `media-stack`: `pipeline-sync-stack.sh` deriva `EXPECT_IMAGE` de `EXPECT_IMAGE`/
  `HUB_DEPLOY_EXPECT_IMAGE` ou do `HUB_IMAGE` em `<STACK_DIR>/.env`, valida com `ref-guard.sh`
  (digest ou tag exata; `:local`/`:latest` recusados) e deriva `HUB_EXPECT_VERSION` da tag exata
  antes de chamar `pipeline-restart-hub.sh`; sem ref imutavel falha fechado (64) sem restart.
  `EXPECT_IMAGE`/`HUB_EXPECT_VERSION` chegam pelo `scripts/events.json` e pelo compose.
- Compatibilidade hub × manifesto (F1.6): a release `nervature-release` roda o estagio `compat`
  (`pipeline-hub-manifest-compat.sh`) depois do `smoke` e antes do `promote`, com a matriz fixa
  `{hub prod, latest, candidato} x {media-stack manifest develop, prod}` (6 celulas, cada hub
  pinado por digest). O resultado viaja no proprio artefato smoke em `.compat`; `promote` recusa
  matriz vermelha (em especial `latest x develop`, `promotion_blocked=true`) e exige a evidencia
  com `PIPELINE_REQUIRE_COMPAT=1`. Dono = pipeline de release do hub; gatilho = release
  explicita ou `nrv pipeline run`/comando do operador; **nenhuma activity/cron/rotina automatica**
  e nenhuma dependencia de GitHub Actions. Manifest prod e' lido por copia/fixture read-only
  (`HUB_COMPAT_PROD_MANIFEST_DIR` ou copia de `/stack`); `/opt/stacks` nunca e' escrito.
- `nerv.json` continua dono apenas do `setup-apply`; as pipelines de release moram so em
  `scripts/events.json` (sem duplicacao).

## Imagens locais/dev-only e pins de producao

- Producao usa pins imutaveis: `provision.yaml` referencia o digest publicado da
  `ghcr.io/ravileal/anideck-api@sha256:...`; o hub default e' a versao exata `1.18.5`; o player
  default e' `ghcr.io/ravileal/liveplay:v0.6.21`. `:latest`/`:local` sao rejeitados no provision
  de producao (e aceitos so como override dev explicito). `HUB_PULL_POLICY` acompanha o pin:
  `missing` para digest/tag exata, `always` para tag mutavel.
- `ffmpeg-tools:local` e `hub-executor:local` sao imagens locais, nunca publicadas. Smoke de
  `ffmpeg-tools:local`: geracao de fixture/saida no volume `/opt/ffmpeg` consumido pelo
  player/translator (a ausencia do overlay nao impede o player). Smoke de `hub-executor:local`:
  dispatch de um command no container executor; a tag fixada `hub-executor:trace-95538a3` e'
  preservada e nunca removida por cleanup/prune (o capture gated do anime2 depende dela).
- `translator` e' dev-only local (`translator:local`, `pull_policy: missing`, build/smoke no
  `up --build`; sem `translator:latest`/registry). Deploy em producao e' so pela pipeline
  `translator-release` do hub, disparada manualmente: `checkout` (`pipeline-source-github`) →
  `gates` (`scripts/gate-translator.sh`) → `build` (`translator/Dockerfile`, tag unica
  `translator:trace-<run>` com `{run_id}` validado) → `smoke` perfil `translator` com artefato
  local (`PIPELINE_SMOKE_LOCAL_ARTIFACT=1`, fixture MKV copiada para `/tmp/smoke-ep.mkv` e
  `chown 1000:1000` via `docker exec -u 0` para o `mv` atomico do uid 1000 funcionar, `/health`
  `status=ok`, evento `subtitle.status ok` e faixa PT-BR sem temporario orfao) → `deploy` por artefato local sem pull
  (`DEPLOY_ARTIFACT_ALLOW_LOCAL=1`, health `http://translator:8080/health` exigindo `status=ok`,
  identidade pelo `local_image_id` e rollback automatico em falha); sem publish/promote/tag/prune.
  O estado/fila vivem no AniDeck (`translation_jobs`/lease); o translator e' executor efemero sem
  fila propria, com rascunho no volume nomeado `translator_work` (`/work`), `restart: "no"`,
  callback `ANIDECK_CALLBACK_URL` + `TRANSLATION_JOB_TOKEN` e sem IP fixo. O hub gerencia o ciclo
  de vida efemero (wake/gate, idle 300 s) e o AniDeck publica `subtitle.status`.
  `wg-mock`, `liveplay:source` e `anideck-api:local` ficam fora do provision de producao (so
  overlays/opt-in dev).

## Pacotes das distros assinados (GPG/RSA)

A pipeline `nervature-packages-release` gera e publica pacotes e indices **assinados** para APT,
RPM, APK e pacman no `gh-pages` (layout `apt/`, `rpm/`, `apk/`, `pacman/`, `keys/`, `index.html`,
`SHA256SUMS`). As chaves publicas versionadas ficam em `keys/`:
`keys/nervature-<keyid>.asc` (GPG) e `keys/nervature-apk-<16hex>.rsa.pub` (RSA do APK). Este
diretorio e' **append-only**: rotacao adiciona a chave nova ao lado das antigas e `prune` nunca
apaga `keys/`.

- **Segredos (somente env do hub/stages, nunca repo/argv/log/artefato):**
  `PIPELINE_PACKAGE_GPG_KEY_B64` (chave privada GPG em base64 ASCII armor),
  `PIPELINE_PACKAGE_GPG_PASSPHRASE`, `PIPELINE_PACKAGE_APK_KEY_B64` (PEM RSA PKCS#1 cifrado) e
  `PIPELINE_PACKAGE_APK_PASSPHRASE`. O `docker-compose.hub.yml` repassa as quatro ao ambiente do
  hub (nao ao `--executor-env` global); `scripts/events.json` as declara apenas em `build`,
  `publish` e `prune`. O `setup.sh` preserva/grava no `.env` e o dump mascara como `<oculto>`.
  A biblioteca unica `pipeline-package-signing.sh` materializa em arquivo 600 / GNUPGHOME 700 e
  limpa em `trap EXIT`.
- **Build:** o `nfpm` assina `.deb`/`.rpm`/`.apk` via `NFPM_SIGN_KEY_FILE`/`NFPM_APK_KEY_FILE`
  (passados so no env do `nfpm`), o build gera `.pkg.tar.zst.sig` do pacman, verifica as
  assinaturas e faz o smoke local em container limpo com as publicas (`keys_dir` obrigatorio).
  `packages.json` registra `signature` do artefato pacman.
- **Publish:** assina os indices APT (`InRelease` clearsign + `Release.gpg` armored, topo e
  arch), RPM (`repomd.xml.asc`), APK (`APKINDEX.tar.gz` com prefixo RSA/SHA1 `.SIGN.RSA.<key>`)
  e pacman (`nervature.db.tar.gz.sig`, `nervature.files.tar.gz.sig` e cópias regulares
  `.db`/`.files`/`.db.sig`/`.files.sig`, nunca symlinks — Git/raw devolve o texto do target);
  publica as chaves ativas em `keys/`; gera `index.html` com comandos
  assinados (`signed-by=`, `gpgcheck=1`, `repo_gpgcheck=1`, `SigLevel = Required DatabaseOptional`)
  e `SHA256SUMS` cobrindo todos os arquivos regulares, incluindo chaves e assinaturas. O layout
  APK e' `apk/x86_64/<arquivo>` no estavel e `apk/prerelease/<versao>/x86_64/<arquivo>` no
  prerelease; o `<arquivo>` e' o nome canonico `<pkgname>-<pkgver>.apk` lido do `.PKGINFO` do APK
  do nfpm (`nervature_<pkgver>_x86_64.apk`) por `pkg_apk_canonical_name` no build (o cliente
  Alpine busca esse nome; sem `.PKGINFO` valido o build falha nomeado), e a promocao estavel
  remove o APK plano legado. O estavel publica em 2 fases (fase 1:
  artefatos + `.sig` pacman + `keys/` + `SHA256SUMS`; fase 2: indices assinados + `index.html`);
  prerelease preserva a arvore estavel byte-identica. O smoke pos-push deriva a base raw pinada
  no commit recem-empurrado (`https://raw.githubusercontent.com/<owner>/<repo>/<commit>/...`) a
  partir de `PIPELINE_PACKAGE_URL_BASE`, baixa as publicas em `${base_pinada}/keys/...` via
  `PIPELINE_PACKAGE_CURL`, confere SHA256 e instala os 4 formatos pelo repositorio publicado em
  container limpo (`pkg_smoke_signed_repo`), nunca pela branch mutavel `gh-pages` (cache de CDN);
  qualquer falha pos-push faz rollback `--force-with-lease` ao commit anterior.
- **Prune:** mantem a versao mais recente (ou `PIPELINE_RELEASE_VERSION`), remove artefatos
  antigos e o `.sig` pacman correspondente, remove o APK plano legado e re-assina os indices
  regenerados com validacao (`pkg_validate_tree` + `pkg_sign_verify_tree` + `SHA256SUMS`); preserva
  `keys/` e faz o smoke pos-push baixando as publicas por `PIPELINE_PACKAGE_CURL` na base raw
  pinada no commit empurrado (ou no commit atual remoto quando nada mudou) e verificando
  `pkg_smoke_signed_repo`, com rollback em falha.
- **Instalacao dos clientes:** sempre com verificacao ligada — APT `[signed-by=...]`, RPM
  `gpgcheck=1` + `repo_gpgcheck=1` + `gpgkey=.../keys/nervature-<keyid>.asc`, APK com a publica em
  `/etc/apk/keys/` e pacman `pacman-key --add`/`--lsign-key` com
  `SigLevel = Required DatabaseOptional`; o smoke nao relaxa a confianca.
- **Rotação de chaves:** gere o par novo, atualize `packaging/nfpm.yaml` (literal
  `apk.signature.key_name`), fingerprints e docs no release do `nervature`, publique a publica
  nova ao lado da antiga via release estavel em `keys/`, atualize os clientes e so remova a chave
  antiga quando nenhum artefato/indice assinado por ela existir mais.
- **Ferramentas e rebuild do executor:** a imagem precisa de `libarchive-tools` (`bsdtar` para o
  `repo-add`), `binutils` (`ar`), `gnupg` e `openssl` (mesma camada apt; ver `executor/Dockerfile`).
  Depois de mudar o Dockerfile, faca o rebuild do `hub-executor:local` (pipeline de sync/local
  build) antes do deploy do hub; nunca reconstrua/retague `hub-executor:trace-95538a3`. A carga
  dos quatro segredos no `.env` do hub de producao e o deploy real so com ok explicito do operador.

## Adicionar um script

1. Crie `executor/scripts/<name>.py` (roda com `python3`), `<name>.sh` (roda com `bash`)
   ou `<name>.js` (roda com `node`). A allowlist e o proprio directory: **so o que existe
   ali roda**.
2. Leia o event de `EVENT_HUB_EVENT` e as APIs das variaveis de ambiente;
   escreva tudo em stdout/stderr e termine com 0 (success) ou != 0 (failure).
3. No subscriber do hub, use `command: <name>` — o name do file **sem extensao**.
4. Deploy com hub: **acabou**. O file esta no directory que o hub monta em `/scripts` e a
   proxima entrega ja o despacha (o hub loga o directory no boot). Sem rebuild, sem restart.
   Rebuild (`docker build -t hub-executor:local executor/`) so' serve pra *assar* um command na
   image — o caso de quem roda o executor sem mount (`HUB_EXECUTOR_SCRIPTS` vazio).
   O pre-flight do `setup.sh` (HUB=1) confere, antes do `up`, que todo `command`
   declarado no `events.json` renderizado existe no diretório montado — um subscriber
   apontando para script ausente falharia em exit 64 na primeira entrega.

### Example minimo

```python
# executor/scripts/echo.py  ->  command: echo
import os
print(os.environ.get("EVENT_HUB_EVENT_ID"), os.environ.get("EVENT_HUB_EVENT"))
```

## Testar localmente

Sem Docker, simulando as variaveis e passando o name do command:

```sh
EVENT_HUB_SCRIPTS_DIR=executor/scripts \
EVENT_HUB_EVENT='{"source":"test"}' EVENT_HUB_EVENT_ID=42 EVENT_HUB_ATTEMPT=1 \
  python3 executor/runner.py echo
```

Os commands que falam com as APIs podem ser testados apontando `SONARR_URL`,
`TRANSMISSION_URL` e `JUSTWATCH_URL` para um mock local, com um
`EVENT_HUB_EVENT` falso:

```sh
EVENT_HUB_SCRIPTS_DIR=executor/scripts \
SONARR_URL=http://127.0.0.1:8899 SONARR_API_KEY=test \
TRANSMISSION_URL=http://127.0.0.1:8899/transmission/rpc \
JUSTWATCH_URL=http://127.0.0.1:8899/graphql \
LICENCA_BR_ESPERA=0 \
EVENT_HUB_EVENT='{"title":"Anime X","series_id":1}' \
  python3 executor/runner.py license-br
```

Em produção `EVENT_HUB_SCRIPTS_DIR` não é definida e o `runner.py` usa `/scripts` — que é
exatamente o mount que o hub cria. O hub recebe o directory de origem por
`HUB_EXECUTOR_SCRIPTS` (env do `docker-compose.hub.yml`, vindo de `HUB_SCRIPTS_DIR` no `.env`)
ou pela flag `--executor-scripts`; vazio = sem mount e so' roda o que estiver assado na image.
O caminho tem de ser **do HOST**: quem resolve o bind mount e' o daemon do Docker, nao o
container do hub.

## Testar a image

Os commands de pacotes das distros (`pipeline-package-build/publish/prune`) tem testes de
contrato com `git` real em repo bare local (sem rede) e ferramentas de indice falsas, sem
publicar de verdade:

```sh
bash executor/tests/pipeline-package-signing.test.sh  # 157/157
bash executor/tests/pipeline-package-build.test.sh    # 138/138
bash executor/tests/pipeline-package-publish.test.sh  # 133/133
bash executor/tests/pipeline-package-prune.test.sh    # 104/104
bash executor/tests/pipeline-hub-manifest-compat.test.sh # 20/20
bash executor/tests/pipeline-release-runtime.test.sh  # 54/54
bash executor/tests/pipeline-prune-local.test.sh      # 66/66
```

Contrato local deles: `pipeline-package-build` consome o `nervature` pinado e gera os 4
pacotes + tarball/SHA; `pipeline-package-publish` so empurra para `gh-pages` via HTTPS com
`GITHUB_TOKEN` (nunca em URL/argv/log), valida SHA256 e faz smoke/rollback; `prune` so roda
apos verde e bloqueia versao ainda referenciada. O executor ja traz as ferramentas reais
`cargo`, `nfpm`, `dpkg-scanpackages`, `gzip`, `createrepo_c`, `apk`, `repo-add`, `ffmpeg`/`ffprobe`
estaticos, `git`, `jq` e Docker para o smoke em container limpo (ou sobrescrever via `PIPELINE_NFPM`,
`PIPELINE_CARGO`, `PIPELINE_DPKG_SCANPACKAGES`, `PIPELINE_CREATEREPO`, `PIPELINE_APK`,
`PIPELINE_REPO_ADD`, `PIPELINE_PACKAGE_DOCKER`). O self-deploy do hub na release usa
`hub-deploy` em 3 fases (`hub-gate -> hub-snapshot -> hub-apply`, script `hub-deploy.sh`);
`pipeline-restart-hub.sh` delega a esse mesmo caminho no modo producao e o modo
`PIPELINE_RESTART_LEGACY=1` fica apenas para contexto local/teste. No sync, o
`pipeline-sync-stack.sh` deriva/valida `EXPECT_IMAGE`/`HUB_EXPECT_VERSION` antes do restart. O `pipeline-sync-stack.sh`
sincroniza scripts/pacote, `Dockerfile`/`runner.py` e compose do hub sem tocar a tag fixada
`hub-executor:trace-95538a3` (e recusa `PIPELINE_EXECUTOR_IMAGE` apontando para ela).

`executor/tests/runner.test.sh` roda a imagem de verdade com um directory temporário montado
em `/scripts` — o mesmo caminho do hub — e cobre o dispatch (bash, python, node), o shebang de
extensão desconhecida, a recusa de symlink que sai do directory, a propagação do exit code e o
`--list` (que lista o **mount**, nao a image):

```sh
bash executor/tests/runner.test.sh     # 11 de 11 casos ok
```

[event-hub]: ../README.md
