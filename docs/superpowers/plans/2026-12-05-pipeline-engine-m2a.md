# Pipeline engine M2a — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Um motor de pipelines declarativos no event-hub, com runs/steps duráveis, retry, lock e API, rodando o pipeline `anime-tracker` (capture → deploy) no `anime2`.

**Architecture:** `pipelines` no `events.json` são reconciliados para a tabela `pipelines`; um worker dedicado executa as etapas como commands no executor existente, grava `pipeline_runs`/`pipeline_steps`/`pipeline_step_attempts`, publica eventos de observabilidade e usa um lock por pipeline.

**Tech Stack:** Rust (axum, sqlx/SQLite, bollard, tokio), shell scripts do executor, Python (`events-render.py`), React (M2b).

**Spec:** `docs/superpowers/specs/2026-12-05-pipeline-engine-m2a-design.md` (media-stack)

## Global Constraints

- Não criar um segundo cliente Docker nem um segundo pool; compartilhar `Arc<DeliveryContext>`, `SqlitePool` e `StreamHub`.
- Etapas são sequenciais no M2a; falha de etapa falha o run (sem `continue_on_error`).
- Um run `running` por pipeline; runs concorrentes no máximo 2 (semáforo), além dos 4 workers do dispatcher.
- Nenhum secret novo por etapa: `stage.env` é lista de nomes resolvidos do ambiente do hub.
- Reconcile nunca apaga pipeline: desabilita (`enabled=0`) para preservar runs.
- `DEPLOY_AUTO=0` no media-stack continua byte-idêntico; os testes de render atuais devem continuar verdes.
- Testes de Rust seguem o padrão de `tests/activities_config.rs` e `tests/run_api.rs` (SQLite temporário + `Executor::Local` quando precisar rodar command).
- Commit por tarefa, caminhos explícitos, tipos convencionais.

## Review Focus

- Dois donos: subscriber estático + pipeline executando a mesma etapa (duplicação).
- Recuperação de crash: run/step `running` após restart.
- Lock: dois runs simultâneos no mesmo pipeline.
- Falha de output: stdout não-JSON ou tópico inexistente não pode derrubar o run.
- Timeout de etapa e retry: o container é morto e a tentativa registrada.
- Idempotência do gatilho por slot de activity.

---

### Task 1: Config, schema e reconcile de pipelines

**Files:**
- Modify: `src/routes.rs` (structs, validação, gate), `src/provision.rs` (apply), `src/main.rs` (gate), `src/db/migration.rs` (tabelas)
- Create: `tests/pipelines_config.rs`

**Interfaces:**
- `PipelineConfig { slug, name, description, stages: Vec<StageConfig> }`
- `StageConfig { name, command, timeout_ms: Option<u64>, docker: bool, env: Vec<String>, outputs: Vec<OutputSink>, max_attempts: Option<u32>, backoff_ms: Option<u64> }`
- `EventsConfig.pipelines: Vec<PipelineConfig>`; `provision::aplicar` grava/atualiza por slug e desabilita os ausentes.

- [ ] **Step 1: Teste falhando** (`tests/pipelines_config.rs`): config com um pipeline de 2 etapas reconcilia; rodar de novo é idempotente; pipeline removido vira `enabled=0` com runs preservados; slug/etapa duplicada, command inválido, output em tópico inexistente e `docker` sem… recusam; config só com `pipelines` (sem `topics`) reconcilia.
- [ ] **Step 2: Rodar** `cargo test --test pipelines_config` → falha (structs/tabelas ausentes).
- [ ] **Step 3: Implementar** structs e `validate` (regex do command, nomes de etapa únicos, tópicos de output existentes), `SCHEMA` com as 4 tabelas e índices (incluindo o único parcial de run `running`), `provision::aplicar` com upsert/disable, e o gate do `main.rs` para qualquer seção declarativa.
- [ ] **Step 4: Verde** `cargo test --test pipelines_config` e `cargo test`.
- [ ] **Step 5: Commit** `feat(pipeline): declare and reconcile pipelines`.

---

### Task 2: Camada DB de runs/steps/attempts

**Files:**
- Create: `src/db/pipelines.rs`, `tests/pipelines_db.rs`
- Modify: `src/db/mod.rs`

**Interfaces:**
- `create_run(pool, pipeline_id, trigger, trigger_key, input) -> Result<Run>` (respeita UNIQUE de `trigger_key`; devolve o existente em replay).
- `claim_next_run(pool) -> Result<Option<Run>>` (atômico, `queued` → `running`, respeita 1 por pipeline).
- `finish_run(pool, run_id, status, error)`.
- `start_step(pool, run_id, idx) -> Step`; `finish_step(pool, step_id, status, exit_code, output, error)`.
- `add_step_attempt(pool, step_id, attempt, exit_code, output, error, ms)`.
- `recover_running(pool) -> usize` (`running` → `interrupted`).
- `list_runs(pool, pipeline_slug, limit)`, `get_run_detail(pool, run_id)` (run + steps + attempts).

- [ ] **Step 1: Teste falhando** cobrindo: criação idempotente por `trigger_key`; claim não pega dois runs do mesmo pipeline; claim não pega segundo run global acima do semáforo (a camada só garante 1/pipeline); transições e timestamps; attempt rows; recovery; detalhe ordenado.
- [ ] **Step 2: Rodar** `cargo test --test pipelines_db` → falha.
- [ ] **Step 3: Implementar** as funções com `BEGIN IMMEDIATE` no claim e as datas no padrão `db::formatar`.
- [ ] **Step 4: Verde** `cargo test --test pipelines_db` e `cargo test`.
- [ ] **Step 5: Commit** `feat(pipeline): persist runs, steps and attempts`.

---

### Task 3: Worker do motor (etapas, retry, outputs, recovery)

**Files:**
- Create: `src/pipelines.rs`, `tests/pipeline_worker.rs`
- Modify: `src/destinations/command.rs` (expor `execute_with_access`), `src/main.rs` (spawn + recovery), `src/db/pipelines.rs` se precisar

**Interfaces:**
- `pub struct PipelineWorker { pool, ctx: Arc<DeliveryContext>, fila: FilaAviso, max_runs: usize }`
- `PipelineWorker::spawn(...)`, `notify()` (acorda), `recover_on_boot()`.
- Execução: `command::execute_with_access(&ctx.executor, &ctx.config, command, env, timeout, capture, docker_access)`.
- Env: `EVENT_HUB_PIPELINE`, `EVENT_HUB_RUN_ID`, `EVENT_HUB_STAGE`, `EVENT_HUB_STAGE_INDEX`, `EVENT_HUB_ATTEMPT`, `EVENT_HUB_EVENT` + nomes de `stage.env`.
- Outputs: `service::ingest_event` com chave `pipeline:<run_id>:<idx>:<topic>:<index>`; stream via `StreamHub`.

- [ ] **Step 1: Teste falhando** com `Executor::Local` e scripts temporários: pipeline de 2 etapas roda em ordem e grava steps; etapa falha 2x e passa na 3ª (attempts=3, backoff configurado curto); etapa falha até `max_attempts` → run `failed` e step `failed`; stdout JSON vira event no tópico declarado (e uma segunda execução do mesmo run não duplica); stdout inválido não derruba o run (só registra erro); timeout mata a etapa e marca falha; dois runs no mesmo pipeline não rodam juntos.
- [ ] **Step 2: Rodar** `cargo test --test pipeline_worker` → falha.
- [ ] **Step 3: Implementar** o loop: claim → step a step → attempt/retry → finish; semáforo global 2; lock implícito do claim; recovery no boot; publica `pipeline.requested` no início e `pipeline.run.finished` no fim (sem subscribers).
- [ ] **Step 4: Verde** `cargo test --test pipeline_worker` e `cargo test`.
- [ ] **Step 5: Commit** `feat(pipeline): run stages with retry and outputs`.

---

### Task 4: Gatilho por activity e API manual

**Files:**
- Modify: `src/routes.rs`/`src/models.rs` (ActivityConfig: `pipeline`, `topic` opcional), `src/db/migration.rs` (coluna), `src/api_activities.rs` (validação/create/patch), `src/scheduler.rs` (dispatch por ação), `src/api.rs` ou novo router
- Create: `src/api_pipelines.rs`, `tests/pipelines_trigger.rs`

**Interfaces:**
- `action: "run_pipeline"` com `pipeline: "<slug>"`; `topic` vazio permitido só nessa ação.
- `POST /pipelines/{slug}/run` body opcional (input JSON) → 202 `{run_id}`.
- Scheduler: `publish_event` mantém; `run_pipeline` chama `PipelineWorker::request`.

- [ ] **Step 1: Teste falhando**: activity `run_pipeline` dispara um run com `trigger_key=activity:<slug>:<scheduled_for>`; replay do slot não duplica; `publish_event` continua funcionando; activity sem tópico só é aceita em `run_pipeline`; `POST /pipelines/{slug}/run` cria run manual; pipeline inexistente → 404.
- [ ] **Step 2: Rodar** `cargo test --test pipelines_trigger` → falha.
- [ ] **Step 3: Implementar** a ação, a coluna/validação, o dispatch do scheduler e o endpoint.
- [ ] **Step 4: Verde** `cargo test --test pipelines_trigger` e `cargo test`.
- [ ] **Step 5: Commit** `feat(pipeline): trigger runs from activities and the API`.

---

### Task 5: API de leitura de pipelines e runs

**Files:**
- Modify: `src/api_pipelines.rs`, `src/api.rs` (merge do router), `src/dashboard.rs` só se necessário
- Create: `tests/pipelines_api.rs`

**Interfaces:**
- `GET /pipelines` → `[{slug,name,description,stages,enabled}]`
- `GET /pipelines/{slug}` → pipeline ou 404
- `GET /pipelines/{slug}/runs?limite=50` → runs (sem steps)
- `GET /pipeline-runs/{id}` → run + steps + últimas tentativas por step
- Erros `{"error":"snake_code"}` no padrão das outras rotas.

- [ ] **Step 1: Teste falhando** para list/get/runs/detalhe, 404 e limite.
- [ ] **Step 2: Rodar** `cargo test --test pipelines_api` → falha.
- [ ] **Step 3: Implementar** handlers e merge; serialização estável (ordem de runs desc, steps por idx).
- [ ] **Step 4: Verde** `cargo test --test pipelines_api` e `cargo test`.
- [ ] **Step 5: Commit** `feat(pipeline): expose pipelines and run history`.

---

### Task 6: Migrar o render do media-stack

**Files:**
- Modify: `scripts/events.json` (bloco `deploy`), `scripts/events-render.py` (merge `pipelines` + prune de activity), `scripts/tests/test_events_render.py`, `setup.sh` (comentários)
- Create: `tests` adjustments only

**Interfaces:**
- Bloco `deploy` passa a conter `topics` (`pipeline.requested`, `pipeline.deployable`, `pipeline.run.finished`, sem subscribers), `pipelines.anime-tracker` e activity `pipeline-poll` com `action: run_pipeline`.
- Render funde `pipelines`; `prune_activities` não derruba activity `run_pipeline` sem tópico; `DEPLOY_AUTO=0` segue idêntico.

- [ ] **Step 1: Teste falhando**: sem `--deploy` idêntico ao arquivo sem o bloco; com `--deploy`, 13 tópicos no plex, `pipelines.anime-tracker` com 2 etapas, activity `run_pipeline` sem tópico sobrevive ao prune, e **nenhum** subscriber `pipeline-capture`/`deploy` na cadeia.
- [ ] **Step 2: Rodar** `python3 -m unittest scripts/tests/test_events_render.py` → falha.
- [ ] **Step 3: Implementar** bloco, merge e prune.
- [ ] **Step 4: Verde** o teste e `bash executor/tests/deploy.test.sh` (inalterado).
- [ ] **Step 5: Commit** `feat(pipeline): declare the anime-tracker pipeline in the render`.

---

### Task 7: Rollout no anime2 e prova

**Files:**
- Host: `/opt/stacks/anime2` (sync dos arquivos), event-hub merge + build local

- [ ] **Step 1**: merge do branch do engine no checkout do `event-hub` que o setup usa (`HUB_DIR`), rodar `cargo test`, buildar `event-hub:local`.
- [ ] **Step 2**: sincronizar `events.json`/`events-render.py`/`setup.sh` para `/opt/stacks/anime2`, rodar setup (`HUB_IMAGE=event-hub:local`, `DEPLOY_AUTO=1`).
- [ ] **Step 3**: disparar `POST /activities/pipeline-poll/run`; provar run `succeeded`, steps `capture`/`deploy` com output, `deploy: unchanged`, URL `anime2.*` 200 e nenhum subscriber executando a cadeia (sem duplicação).
- [ ] **Step 4**: provar idempotência: segundo disparo não cria run duplicado no mesmo slot; `POST /pipelines/anime-tracker/run` manual cria run novo e termina `unchanged`.
- [ ] **Step 5**: atualizar `TODO.md` e commitar a prova.

---

## Self-Review

- Cobertura da spec: config/tabelas (1–2), execução/retry/outputs/recovery (3), gatilhos (4), leitura (5), migração (6), prova (7). M2b/c/d ficam fora.
- Contrato congelado do M1: tópicos/commands mantidos; subscribers estáticos removidos; scripts `pipeline-capture.sh`/`deploy.sh` intactos.
- Riscos: dois donos (teste do render), crash recovery (task 3), lock (task 2/3), output inválido (task 3), timeout/retry (task 3).
