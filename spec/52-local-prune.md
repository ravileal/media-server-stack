# Spec 52 — limpeza local pós-release: build cache e imagens dangling

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

## Contexto
As pipelines de release já limpam versões antigas no GHCR (`prune`) e o `deploy.sh` mantém no
máximo uma imagem anterior por serviço para rollback. O resíduo recorrente no daemon local é
outro: cache de build do Docker (chegou a ~16 GB) e imagens dangling de builds/tags antigas.
A limpeza precisa rodar só depois do release verde, ser configurável no `scripts/events.json`
e nunca usar `docker image prune -a` (que apagaria bases e imagens de outros stacks) nem tocar
nas tags protegidas (`hub-executor:local`, `hub-executor:trace-95538a3`, `ffmpeg-tools:local`,
`translator:latest`).

## Contrato
1. `executor/scripts/pipeline-prune-local.sh` (novo, executável):
   - Env:
     - `PIPELINE_LOCAL_PRUNE` (0|1, default `1`): chave mestra; `0` desliga tudo.
     - `PIPELINE_LOCAL_PRUNE_BUILD_CACHE` (0|1, default `1`).
     - `PIPELINE_LOCAL_PRUNE_DANGLING` (0|1, default `1`).
     - `PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL` (default `24h`; aceitar `^[0-9]+(s|m|h)$`).
     - `PIPELINE_DOCKER` (default `docker`), `PIPELINE_NAME`,
       `EVENT_HUB_EVENT_ID`/`EVENT_HUB_RUN_ID`.
   - Validação antes de qualquer chamada ao Docker: valor fora do contrato → stderr nomeado e
     exit 64, sem stdout e sem invocar Docker.
   - `PIPELINE_LOCAL_PRUNE=0`: nenhuma chamada ao Docker; um JSON no stdout com
     `kind:"local_prune"`, `stage:"local-prune"`, `passed:true`, `result:"disabled"`,
     `build_cache:"skipped"`, `dangling:"skipped"`, `warnings:[]`.
   - Build cache habilitado: `"$DOCKER" builder prune -af` (stdout do Docker capturado, nunca
     vaza no stdout do script; resumo no stderr). Sucesso → `build_cache:"pruned"`; falha →
     `build_cache:"failed"` + warning no JSON/stderr, sem abortar.
   - Dangling habilitado: `"$DOCKER" image prune -f --filter "until=$PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL"`
     (nunca `-a`, nunca `system prune`, nunca `rmi`). Sucesso → `dangling:"pruned"`; falha →
     `dangling:"failed"` + warning, sem abortar.
   - Saída: exatamente uma linha JSON no stdout com `kind`, `stage`, `passed:true`, `result`
     (`pruned` se ao menos uma ação habilitada rodou sem falha; `noop` se mestra ligada e ambas
     desabilitadas; `partial` se alguma ação habilitada falhou), `build_cache`, `dangling`,
     `warnings` (array), `pipeline`, `run_id`. Exit 0 para disabled/pruned/noop/partial.
   - Falha de limpeza é aviso: não derruba o release já verde.
2. `executor/tests/pipeline-prune-local.test.sh` (novo): Docker falso registra argv e simula
   falha por ação. Cobrir: default (argv exato `builder prune -af` e
   `image prune -f --filter until=24h`, um JSON no stdout, exit 0); mestra 0 (zero chamadas);
   build cache 0; dangling 0; `until` customizado; flags inválidas e `until` inválido (exit 64,
   zero chamadas, stdout vazio); falha do builder (warning, dangling ainda roda, exit 0,
   `result:"partial"`); falha do image prune (warning, exit 0); nenhuma invocação de `-a`,
   `system prune` ou `rmi`; `PIPELINE_NAME`/run id no JSON.
3. `scripts/events.json`: adicionar stage `local-prune` (`command:"pipeline-prune-local"`,
   `timeout_ms:300000`, `max_attempts:1`, `docker:true`) nas pipelines `anideck-release`,
   `liveplay-release`, `nervature-release` (depends_on `["prune"]`) e `translator-release`
   (depends_on `["deploy"]`). O `env` do stage declara `PIPELINE_LOCAL_PRUNE`,
   `PIPELINE_LOCAL_PRUNE_BUILD_CACHE`, `PIPELINE_LOCAL_PRUNE_DANGLING`,
   `PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL`, `PIPELINE_DOCKER`, `PIPELINE_NAME`. O ambiente
   `release` das quatro pipelines define `PIPELINE_LOCAL_PRUNE="1"`,
   `PIPELINE_LOCAL_PRUNE_BUILD_CACHE="1"`, `PIPELINE_LOCAL_PRUNE_DANGLING="1"`,
   `PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL="24h"`.
4. Testes de config/render atualizados: `scripts/tests/test_events_render.py` (listas de stages
   e envs) e `scripts/tests/pipeline-config-pins.test.sh` (presença do stage/config nas releases,
   ausência em pipelines comuns, docs).
5. Docs: `README.md` (seção de pipelines de release) e `executor/README.md` (tabela de commands
   e env do `pipeline-prune-local`) explicam a etapa, as flags, o `24h` para preservar rollback
   recente e a proibição de `prune -a`/tags protegidas.

## Owner paths
- `executor/scripts/pipeline-prune-local.sh`
- `executor/tests/pipeline-prune-local.test.sh`
- `scripts/events.json`
- `scripts/tests/test_events_render.py`
- `scripts/tests/pipeline-config-pins.test.sh`
- `README.md`
- `executor/README.md`
- `spec/52-local-prune.md`
- `TODO.md`

## Ban-list
- Não alterar `executor/scripts/deploy.sh`, `pipeline-prune-images.sh`, compose, `.env`,
  `BACKLOG.md` nem `nginx/nginx.conf`.
- Não tocar em `/opt/stacks`, containers/imagens do host, nem rodar `docker prune` real.
- Não fazer push, merge, deploy, sync nem acionar pipeline.
- Não usar `git add -A`.

## Critério de aceite
- TDD: `executor/tests/pipeline-prune-local.test.sh` escrito antes do script e medido RED
  (falha por script ausente) antes da implementação; depois GREEN com contagem medida.
- `bash executor/tests/pipeline-prune-local.test.sh`, `bash executor/tests/deploy.test.sh`,
  `bash scripts/tests/pipeline-config-pins.test.sh`,
  `python3 -m unittest scripts/tests/test_events_render.py` e
  `bash scripts/gate-translator.sh` verdes (este último imprime `GATE: PASS`).
- `bash -n` nos scripts novos, `jq empty scripts/events.json` e `git diff --check` limpos.
- Commits na branch `feat/local-prune` apenas com os owner paths (Task 1: script+teste;
  Task 2: events.json+testes de config/docs/TODO).
