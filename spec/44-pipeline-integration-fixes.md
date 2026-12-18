# 44 — Correções de integração da pipeline (auditoria F1/F2 P0/P1)

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar. Contexto:
plano `/home/ravi/projects/specs/media-stack/pipeline-rollout-plan.md` rev.6,
contrato `pipeline-publish-contract.md`, inventário e auditoria de lacunas.
Corrija no repo media-stack (branch `feat/pipeline-integration`), sem publicar
de verdade em GHCR/gh-pages nem tocar `/opt/stacks`, preservando todos os
testes existentes:
1. `anideck` remote/local/gated: `pipeline-capture.sh`/`pipeline-capture-local.sh`
   emitem artefato com `published:false` compatível; `deploy.sh` aceita artefato
   local corretamente com opt-in seguro (`DEPLOY_USE_ARTIFACT=1`/flag) sem
   quebrar produção; `events.json`/compose passam os envs necessários.
2. Sync `media-stack`: `pipeline-sync-stack.sh:265` chama
   `pipeline-restart-hub.sh` sem `EXPECT_IMAGE`; forneça/derive a ref imutável
   esperada no `events.json`/compose ou ajuste o caminho de restart de dev sem
   violar ref guard; teste executando o pipeline de sync.
3. Smoke de release:
   - liveplay: `pipeline-smoke-image.sh` exige ffmpeg/ffprobe externos; o
     `executor/Dockerfile` e o compose/eventos precisam fornecer/instalar os
     binários estáticos ou repassar `PIPELINE_SMOKE_FFMPEG/FFPROBE`/RUN_ARGS de
     forma que o smoke do pipeline funcione (sem depender do daemon local do
     operador); testes/negativo.
   - AniDeck: smoke exige `/health` 200 com `hub=ok`; container limpo usa
     `HUB_URL=http://127.0.0.1:8095` sem hub; garanta que o smoke suba o hub
     fake/sidecar ou use configuração/ARG que permita health real (sem relaxar
     a exigência de db/hub ok), com RUN_ARGS/repasse necessários no
     `events.json`/compose; teste.
4. Adicione estágio `deploy` (artefato remoto/digest, verify/rollback) aos
   pipelines `anideck-release` e `liveplay-release` (e demais release stages
   que o contrato exigir), coerente com `executor/README.md` e sem comandos
   manuais.
5. `hub-deploy`: alinhe `HUB_DEPLOY_EXPECTED_VERSION` (events/compose) com
   `HUB_DEPLOY_EXPECT_VERSION` lido pelo script e derive a versão esperada do
   input/artefato; teste de pipeline self-deploy.
6. `pipeline-package-prune.sh` e compose/events: prune de pacotes deve falhar
   fechado com referências vazias (como prune de imagens) e receber
   `PIPELINE_PACKAGE_REFERENCE*` via compose; adicione testes negativos.
7. `nervature-packages-release`: inclua estágio `gates` (testes/build) antes
   do build/publish, coerente com o contrato.
8. Crie a frente F1.6 de compatibilidade hub × manifesto: matriz fixa
   `{hub prod, latest, candidato} × {media-stack manifest develop, prod}`
   com E2E/smoke por digest pinado, sem rotina automática (gatilho por release
   /comando), bloqueando promoção de `latest` se `latest×develop` falhar;
   implemente script/estágio/testes e documente o dono/gatilho. Sem depender de
   Actions; não alterar `/opt/stacks` — leia manifest prod só se seguro ou use
   fixture/cópia.
9. Rode os testes do escopo (unit/integração + `pipeline-release-runtime`),
   atualize README/executor README/TODO e commite caminhos explícitos na branch.
   BAN-LIST: `git add -A`, push/merge/deploy real, publish real, `/opt/stacks`,
   segredos em argv/URL/log.
