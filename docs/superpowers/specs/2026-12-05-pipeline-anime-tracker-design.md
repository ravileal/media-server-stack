# M1 — pipeline de deploy do anime-tracker (imagem externa)

Data: 2026-12-05 · Repo principal: `media-stack` · Alvo: stack `anime2`

## Intenção

O deploy atual só sabe `pull` de um serviço. O objetivo maior é um motor genérico de
continuous delivery no hub (captura → build opcional → deploy), mas o primeiro marco entrega
o funil fixo funcionando já no formato que o motor vai herdar.

Este M1 cobre **só a imagem externa**: captura o que está publicado no GHCR e faz deploy.
Não builda. O build fica para o M2, quando o motor genérico existir.

## Por que agora

- O `anime-tracker` já publica `ghcr.io/ravileal/anime-tracker-api:latest` a cada push na main
  (`image.yml`), e a imagem que roda no `anime2` é exatamente essa.
- O código do hub 1.13.1 já tem tudo o que o funil precisa: subscribers `command` com
  `docker: true`, mount do stack em `/stack`, `outputs` do tipo `event` e encadeamento por
  tópico. A imagem publicada dessa tag, porém, foi buildada antes de `--executor-stack-dir`
  existir (ver Restrições): até um release novo, o funil exige `HUB_IMAGE=event-hub:local`.
- Não é preciso release novo do hub nem tabela nova.

## Objetivos

1. Toda atividade de poll da imagem publicada e, quando o digest muda, recriar **só** o container
   `anime-tracker` do stack `anime2` (sem tocar nos demais).
2. Cada etapa é um command separado, encadeado por evento, com payload já no formato genérico.
3. Desligado (`DEPLOY_AUTO=0`), o `events.json` renderizado continua byte a byte igual ao de hoje.
4. Sem serviço nomeado, o deploy sai 64 sem tocar em nada (comportamento atual preservado).
5. O token nunca aparece em stdout, log de attempt nem em argv. A exposição pelo ambiente do hub
   e dos containers de command é aceita no M1 (ver Riscos); não se monta o `~/.docker` do host.

## Não-objetivos (M1)

- Build de código, `git clone`, Dockerfile, socket para build.
- Motor genérico, múltiplos pipelines, UI/histórico em tabela própria.
- Stack `plex` (fica para depois; o desenho é replicável).
- Webhook de push: o gatilho continua sendo agenda.
- Imagens de outros registries (Docker Hub etc.).

## Anti-objetivos

- Falhar em silêncio: erro de registry, auth ou compose tem que aparecer no log e no retry.
- Dar socket do Docker a uma etapa que não precisa (captura não recebe socket).
- Escrever no diretório do stack.
- Vazar o token em stdout, log de attempt ou linha de comando. O `docker inspect` do hub e do
  container de command vê o env; isso é aceito explicitamente no M1.

## Restrições descobertas

- O pacote GHCR **não é anônimo**: `docker manifest inspect` sem credencial falha; o host tem
  login salvo em `~/.docker/config.json` (usuário `ravileal`). O container descartável não herda
  esse arquivo, então o token precisa ser repassado via `--executor-env`.
- O `--executor-env` do hub é **global**: não existe env por subscriber. Decisão do M1: aceitar o
  token no ambiente do hub e de todos os containers de command, mantendo-o fora de logs e argv.
  O M2 troca isso por secret por etapa.
- O hub **1.13.1 publicado está velho**: a imagem no GHCR foi construída em 2026-11-08 e não
  conhece `--executor-stack-dir`, embora o código/tag já o tenham. O M1 exige
  `HUB_IMAGE=event-hub:local` (build do fonte) até existir um release novo; o fonte obrigatório é
  o repo `event-hub`, commit `d856e52`, branch `feat/front-react`, buildado com
  `HUB_IMAGE=event-hub:local HUB_DIR=/home/ravi/projects/event-hub`. O setup lê `HUB_IMAGE` do
  `.env` só quando o valor é uma tag local (sem `/`), para que um bump de `HUB_VERSION` não fique
  preso a uma referência de registry antiga, e falha cedo se a imagem não suportar a flag. Um
  release publicado futuro deve substituir esse build.
- O `deploy` roda `docker compose` com `--project-directory` no caminho do **HOST** e
  `--env-file "$HOST_DIR/.env"`, com os `-f` reescritos de `/stack/...` para o caminho do host
  (o link simbólico criado no executor torna esses caminhos legíveis): com `/stack` como project
  dir, binds relativos (`./anime-data`) resolvem para um diretório vazio dentro do host e o
  tracker quebra (`SQLITE_CANTOPEN`). O hash de config do compose ainda difere entre o setup e o
  executor porque os ambientes de interpolação não são idênticos; por isso o primeiro deploy
  depois de um setup pode recriar o serviço uma vez, e os seguintes ficam estáveis.
- A imagem do executor (`hub-executor:local`) só tem `docker`/`compose` se for buildada do
  `executor/Dockerfile` deste repo; o setup rebuilda a imagem a cada run, então o Dockerfile
  novo precisa estar no diretório do stack.
- O `ANIME_IMAGE` do stack `anime2` está hoje no digest local `sha256:6029…`. Para o deploy por
  tag funcionar, ele passa a ser `ghcr.io/ravileal/anime-tracker-api:latest` (uma vez).
- O repositório local do anime-tracker está 3 commits à frente do `origin/main`; esses commits
  ainda não têm imagem publicada. O primeiro deploy real só os verá depois de um push.

## Desenho

### Cadeia

```
activity pipeline-poll (15 min)
  -> publica pipeline.requested        {"pipeline":"anime-tracker","reason":"schedule"}
  -> pipeline-capture (command, SEM socket)
       consulta o registry (basic auth por stdin), resolve o digest da imagem publicada
       -> publica pipeline.deployable
          {"run_id":"<id do event pipeline.requested>","pipeline":"anime-tracker",
           "stage":"capture","image":"ghcr.io/ravileal/anime-tracker-api:latest",
           "registry":"ghcr.io","digest":"sha256:…","status":"found"}
  -> deploy (command, docker: true)
       docker login efêmero -> compose pull do serviço -> up -d --no-deps
       reata o alias de ingress da instância secundária, quando configurado
       imprime `deploy: unchanged` ou `deploy: recreated <id12>`
```

- `run_id` é o id do evento `pipeline.requested`; todas as etapas o carregam para o M2 agrupar
  sem precisar de tabela nova.
- A captura **não decide** se mudou: ela resolve o artefato e valida a credencial. Quem decide é o
  deploy, comparando o id da imagem do container antes e depois — o `deploy.sh` já faz isso.
- A captura não recebe socket nem `/stack`. Só o deploy recebe, como hoje.
- O deploy continua usando `DEPLOY_PROJECT`, `DEPLOY_SERVICE`, `DEPLOY_DIR`, `DEPLOY_STACK_DIR`,
  `DEPLOY_FILES`.

### Contrato congelado (herdado pelo M2)

- Tópicos: `pipeline.requested`, `pipeline.deployable`.
- `pipeline.requested` carrega só `{"pipeline","reason"}`: a activity não conhece o id do próprio
  evento. O `run_id` é o **id desse evento**, que a captura lê de `EVENT_HUB_EVENT_ID`; o hub já
  carimba `source_event_id` no header do evento de saída.
- Campos de `pipeline.deployable`: `run_id`, `pipeline`, `stage`, `image`, `registry`, `digest`,
  `status`.
- Commands: `pipeline-capture` e `deploy`.
- Env do deploy: `DEPLOY_*` atuais + `DEPLOY_REGISTRY`, `DEPLOY_REGISTRY_USER`,
  `DEPLOY_REGISTRY_TOKEN`, `INGRESS_TRACKER_ALIAS`, `INGRESS_NETWORK`.

O M2 substitui apenas quem monta a cadeia (expansão declarativa) e adiciona tabelas/UI; os nomes
acima não mudam.

### Scripts

**`executor/scripts/pipeline-capture.sh`** (novo)

- Env: `PIPELINE_IMAGE` (obrigatória), `PIPELINE_REGISTRY` (default `ghcr.io`) ou derivado da
  imagem, `DEPLOY_REGISTRY_USER`, `DEPLOY_REGISTRY_TOKEN`.
- Fluxo: token do registry via `curl --config -` (credencial básica no stdin, nunca em argv) no
  endpoint de token com escopo `repository:<owner>/<repo>:pull`; `HEAD` do manifest com `Accept`
  de index/manifest, também via `--config -`; lê `docker-content-digest`.
- stdout: **um único objeto JSON** (vira um event `pipeline.deployable`). Logs vão para stderr.
- Sem `PIPELINE_IMAGE` ou sem credencial: sai ≠ 0 com mensagem clara, sem publicar evento.
- `PIPELINE_REGISTRY_URL` (default `https://<registry>`) permite apontar para um servidor falso
  nos testes; `PIPELINE_CURL` permite stub.

**`executor/scripts/deploy.sh`** (alteração pequena)

- Antes do `pull`, se `DEPLOY_REGISTRY_USER` e `DEPLOY_REGISTRY_TOKEN` existirem, faz
  `docker login "$DEPLOY_REGISTRY" --password-stdin` (token via stdin, nunca em argv).
- O resto do script não muda além dos dois pontos acima: `pull` nomeado, `up -d --no-deps`,
  comparação de image id, 64 sem serviço, 1 em falha.
- Depois do `up`, quando `INGRESS_TRACKER_ALIAS` está definido, reata o alias na rede
  `${INGRESS_NETWORK:-ingress}` de forma idempotente (inspect dos aliases; disconnect do que
  sobrou, quando houver; `network connect --alias`), com log só em stderr. Falha do connect é
  fatal (1); a falha esperada do disconnect em container recém-criado é silenciosa.

### Setup e render (media-stack)

- `DEPLOY_AUTO=1` passa a renderizar a cadeia acima em vez do `deploy.poll` direto.
- Novas chaves no `.env`: `PIPELINE_IMAGE` (default = `ANIME_IMAGE`), `DEPLOY_REGISTRY`,
  `DEPLOY_REGISTRY_USER`, `DEPLOY_REGISTRY_TOKEN` (mascarado no print do setup, como
  `PLAYER_TOKEN`).
- `docker-compose.hub.yml`: repassar `PIPELINE_IMAGE` e `DEPLOY_REGISTRY*` via `--executor-env`
  (global, como todas as outras) e manter `--executor-stack-dir`.
- `scripts/events-render.py`: bloco `deploy` ganha os dois tópicos, a activity `pipeline-poll`,
  o subscriber `pipeline-capture` (`docker: false`) e o `deploy` (`docker: true`) no
  `pipeline.deployable`.
- `executor/README.md`: tabela de commands e variáveis atualizada.
- **Um `docker pull` único no setup não é necessário** para o pipeline; o setup mantém o
  comportamento atual de preparar a imagem quando `ANIME=1`.

### Operação no anime2 (uma vez)

1. `.env`: `ANIME_IMAGE=ghcr.io/ravileal/anime-tracker-api:latest`,
   `DEPLOY_AUTO=1`, `DEPLOY_SERVICE=anime-tracker`,
   `DEPLOY_REGISTRY=ghcr.io`, `DEPLOY_REGISTRY_USER=ravileal`,
   `DEPLOY_REGISTRY_TOKEN=<PAT read:packages>`.
2. Rodar `setup.sh` (ele reescreve o `.env`, renderiza os eventos e recria o hub).
3. Rodar a activity uma vez pela API do hub para validar sem esperar os 15 min.

## Provas de aceite

1. **Render**: `events-render.py` sem `--deploy` gera saída byte a byte igual à atual;
   com `--deploy`, 11 → 13 tópicos, uma activity e dois subscribers na cadeia certa.
2. **Captura (teste com registry falso)**: digest parseado do header, JSON de saída válido;
   falha de auth sai ≠ 0 e não publica; token não aparece em stdout, stderr nem no argv do curl.
3. **Deploy (teste com `docker` stubado)**: ordem login → pull → up; `unchanged` na segunda
   passada; `recreated` quando o id muda; 64 sem `DEPLOY_SERVICE`; nenhum comando sem
   `--no-deps` e sem serviço nomeado. Com `INGRESS_TRACKER_ALIAS`: connect com o alias depois do
   `up`, nenhuma chamada quando o alias já está lá, rc 1 sem linha de estado quando o connect
   falha.
4. **Smoke real no anime2**: primeira execução → `deploy: unchanged`; depois de um push novo no
   anime-tracker (CI publica), o poll seguinte → `deploy: recreated <id>` e os outros containers
   do stack continuam com o mesmo `CreatedAt`.
5. **Negativo**: com `DEPLOY_SERVICE` vazio, a execução sai 64 e o `CreatedAt` do container não
   muda.

## Riscos

- **Token**: expira/rotaciona → captura e deploy falham com erro explícito e retry; o operador
  renova o PAT. Não há fallback para credencial do host.
- **Exposição do token**: aceita no M1 porque o `--executor-env` é global; qualquer container de
  command (e o `docker inspect` do hub) vê a variável. Mitigação: PAT `read:packages` só desse
  pacote, sem escrita; M2 troca por secret por etapa.
- **`:latest`**: o serviço deixa de ser pinado por digest; um `docker compose up -d` manual usa a
  tag local corrente. É a escolha do M1.
- **Socket rw no deploy**: o container só executa `deploy.sh` montado read-only; não há código
  arbitrário. O build (que exigiria mais confiança) fica fora do M1.
- **Concorrência**: duas execuções sobrepostas (poll de 15 min + execução manual) podem correr
  juntas; o `compose up` é idempotente e o `pull` é serializado pelo daemon. O M2 resolve com
  lock por pipeline.
- **Instância secundária**: o deploy reata o alias `<prefixo>-tracker` na rede
  `${INGRESS_NETWORK:-ingress}` depois do
  `up`, quando `INGRESS_TRACKER_ALIAS` está definido. Sem ele (ou se um `compose up` manual
  recriar o container), a URL `anime2.<LAN_DOMAIN>` responde 502 até o próximo deploy ou setup.
- **Primeiro deploy após um setup recria o serviço uma vez**: setup e executor não interpolam o
  compose no mesmo ambiente, e os dois configs resultantes têm hashes diferentes. O rewrite dos
  `-f` para caminhos do host **não** mudou o hash medido, então ele não é a causa; a causa exata
  não foi isolada. O que se sabe é que a imagem não muda e os deploys seguintes ficam estáveis.
  Custo: um restart curto por setup.
- **Hub local**: até existir um release publicado com `--executor-stack-dir`, o stack roda
  `HUB_IMAGE=event-hub:local`; o setup preserva essa tag local do `.env`, ignora referências de
  registry (para seguir `HUB_VERSION`) e falha cedo se a imagem não suportar a flag. Com
  `DEPLOY_AUTO=1`, um checkout do `HUB_DIR` com mudanças não commitadas gera aviso (a imagem não
  corresponde a um commit).

## Migração para o M2

- O M2 lê os mesmos eventos (`pipeline.requested`/`pipeline.deployable`) para popular
  `pipeline_runs`/`pipeline_steps`; o histórico do M1 não se perde.
- A cadeia fixa do `events.json` é substituída pela expansão declarativa; `pipeline-capture` e
  `deploy` viram executores de etapa, com o mesmo contrato de env.
- O build entra como terceira etapa (`pipeline.buildable` → `pipeline-built`), com fonte montada
  e limites próprios; nada da captura/deploy muda.
