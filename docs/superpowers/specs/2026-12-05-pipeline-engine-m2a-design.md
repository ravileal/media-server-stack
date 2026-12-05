# M2a — motor de pipelines no event-hub

Data: 2026-12-05 · Repos: `event-hub` (motor) + `media-stack` (config/render) · Alvo: stack `anime2`

## Intenção

Transformar o funil fixo do M1 (captura → deploy via cadeia de eventos) em um motor genérico:
pipelines declarativos com etapas nomeadas, estado durável por run/step, retry, lock e API de
leitura. O M1 provou o caminho; o M2a dá a estrutura que recebe build e conectores depois.

O motor vive **no hub** e reaproveita o que já existe: executor descartável, scripts, eventos,
SQLite, scheduler e API. Não é um subsistema paralelo.

## Objetivos (M2a)

1. Config `pipelines` no `events.json`, reconciliada no boot como topics/activities.
2. `pipeline_runs` / `pipeline_steps` / `pipeline_step_attempts` duráveis, com status e evidência.
3. Coordenador worker que executa etapas **sequenciais** como commands, com retry, timeout e lock
   por pipeline.
4. Gatilho por atividade (`action: run_pipeline`) e manual (`POST /pipelines/{slug}/run`).
5. API read-only: listar pipelines, runs e detalhe de run/steps.
6. Migrar o `anime2` para declarar o pipeline `anime-tracker` (capture → deploy), aposentando os
   subscribers estáticos, preservando os tópicos e o contrato observável do M1.
7. Recuperação no boot: run/step que ficaram `running` viram `interrupted` (sem retomar sozinho).

## Não-objetivos (M2a)

- Build de código, conectores GitHub/registry/Docker local (M2c).
- Etapas em paralelo/DAG; por ora a lista é sequencial.
- Secret por etapa (M2d); o motor aceita nomes de env, mas os valores continuam vindo do ambiente
  global do hub (o furo aceito no M1).
- UI de pipelines (M2b); o M2a entrega API + SQL para inspeção.
- Cancelamento de run em andamento, retry manual pela API, agendamento próprio (usa activities).
- Blue/green (backlog P2 #18).

## Decisões de arquitetura

### Configuração

`EventsConfig` ganha `pipelines: Vec<PipelineConfig>` (`#[serde(default)]`). O gate do boot
(`provision::aplicar` só roda se `topics` não estiver vazio) passa a rodar se qualquer seção
declarativa existir.

```json
{
  "slug": "anime-tracker",
  "name": "Anime tracker",
  "description": "Captura a imagem publicada e atualiza um serviço",
  "stages": [
    {
      "name": "capture",
      "command": "pipeline-capture",
      "timeout_ms": 60000,
      "docker": false,
      "env": ["PIPELINE_IMAGE", "PIPELINE_NAME", "DEPLOY_REGISTRY",
              "DEPLOY_REGISTRY_USER", "DEPLOY_REGISTRY_TOKEN"],
      "outputs": [{"kind": "event", "topic": "pipeline.deployable"}]
    },
    {
      "name": "deploy",
      "command": "deploy",
      "timeout_ms": 900000,
      "docker": true,
      "env": ["DEPLOY_PROJECT", "DEPLOY_SERVICE", "DEPLOY_DIR", "DEPLOY_FILES",
              "DEPLOY_STACK_DIR", "DEPLOY_REGISTRY", "DEPLOY_REGISTRY_USER",
              "DEPLOY_REGISTRY_TOKEN", "INGRESS_TRACKER_ALIAS", "INGRESS_NETWORK"]
    }
  ]
}
```

- `name` é único no pipeline; `command` segue a mesma regex do `/run`; `timeout_ms` default do
  executor; `docker` decide socket+`/stack`; `env` é lista de **nomes** resolvidos do ambiente do
  hub (valores globais nesta fase); `outputs` é a lista de sinks do stdout (event/stream), com a
  mesma validação de tópico do `outputs.rs`. `EVENT_HUB_EVENT_ID` não entra em `env`: o worker o
  fornece com o `run_id` (o script `pipeline-capture.sh` usa esse valor como idempotency key).
  A captura precisa declarar `PIPELINE_IMAGE` e as credenciais do registry — no M1 esses nomes
  chegavam ao command pelos `--executor-env` do subscriber; no motor só o `env` da etapa é repassado.
- `max_attempts` (default 5) e `backoff_ms` (default 30000) por etapa; `continue_on_error` fica
  fora do M2a (falha para o run).
- Reconcile: upsert por slug; pipeline ausente do config vira `enabled=0` (nunca DELETE, para não
  quebrar o FK do histórico). `--config-prune` desabilita em vez de apagar.

### Tabelas

```sql
pipelines(id PK, slug UNIQUE, name, description, stages TEXT, enabled INT, created_at, updated_at)
pipeline_runs(id PK, pipeline_id FK, trigger TEXT, trigger_key UNIQUE, status TEXT,
              input TEXT, error TEXT, created_at, started_at, finished_at)
pipeline_steps(id PK, run_id FK, idx INT, name, command, status TEXT, attempts INT,
               exit_code INT, output TEXT, error TEXT, created_at, started_at, finished_at,
               UNIQUE(run_id, idx))
pipeline_step_attempts(id PK, step_id FK, attempt INT, exit_code INT, output TEXT, error TEXT,
                       ms INT, created_at)
```

Status: run `queued|running|succeeded|failed|interrupted`; step `pending|running|succeeded|failed|interrupted`.
`trigger_key`: `activity:<slug>:<scheduled_for>` (idempotência do slot) ou `manual:<uuid>`.
Índice único parcial para um run `running` por pipeline (`WHERE status='running'`).

### Coordenador

- Worker dedicado (não inline no scheduler), com `Semaphore` de runs concorrentes (default 2) e no
  máximo 1 run `running` por pipeline; runs `queued` são drenados por aviso (`FilaAviso`) + poll
  de fallback.
- Compartilha o `SqlitePool`, o `Arc<DeliveryContext>`/`Executor` e o `StreamHub` existentes; não
  cria um segundo cliente Docker.
- Execução de etapa: `command::execute_with_access(...)` (nova função que aceita `docker_access`;
  `execute` continua como wrapper `false`), com env:
  `EVENT_HUB_PIPELINE`, `EVENT_HUB_RUN_ID`, `EVENT_HUB_STAGE`, `EVENT_HUB_STAGE_INDEX`,
  `EVENT_HUB_ATTEMPT`, `EVENT_HUB_EVENT` (payload de input do run) + nomes de `stage.env`.
- Retry: até `max_attempts`; grava cada tentativa em `pipeline_step_attempts`; espera
  `backoff_ms` entre tentativas (sleep do worker, sem scheduler).
- Outputs: stdout JSON → `service::ingest_event` direto, com chave
  `pipeline:<run_id>:<stage_idx>:<topic>:<index>`; `stream` usa `StreamHub::publish_batch`.
  Tópicos precisam existir no config (validação no boot).
- Eventos observáveis: no início do run publica `pipeline.requested` (input + run_id); ao terminar
  publica `pipeline.run.finished` (status/erro). Esses eventos não têm subscriber; existem para o
  `/flow` e para a UI futura.
- Recuperação no boot: `running` → `interrupted`, steps `running` → `interrupted`; runs `queued`
  continuam na fila. Runs interrompidos não retomam sozinhos; o operador dispara de novo.
- Timeout: o da etapa; timeout mata o container e marca a tentativa como falha (retry).

### Gatilhos

- Activity nova ação `run_pipeline` (campo `pipeline`), `topic` opcional/vazio. O scheduler
  dispatcha por ação: `publish_event` (atual) ou `run_pipeline` (cria/entra na fila). A
  idempotência do slot usa `trigger_key = activity:<slug>:<scheduled_for>`.
- `POST /pipelines/{slug}/run` com body opcional (input JSON) → run manual `trigger_key=manual:<uuid>`.
- `GET /pipelines`, `GET /pipelines/{slug}`, `GET /pipelines/{slug}/runs`,
  `GET /pipeline-runs/{id}` (run + steps + últimas tentativas).

### Migração do media-stack

- O bloco opt-in `deploy` deixa de declarar topics/subscribers da cadeia e passa a declarar:
  - `pipelines.anime-tracker` com as etapas `capture` e `deploy` (commands e env do M1);
  - topics `pipeline.requested`/`pipeline.deployable`/`pipeline.run.finished` (observabilidade,
    sem subscribers);
  - activity `pipeline-poll` com `action: run_pipeline`, `pipeline: anime-tracker`, intervalo 15 min.
- `events-render.py` funde a seção `pipelines` e mantém `DEPLOY_AUTO=0` byte-idêntico; a regra de
  prune de atividade passa a considerar `action: run_pipeline` sem tópico.
- Setup/compose não mudam além de remover os subscribers estáticos do render; `DEPLOY_*`,
  `PIPELINE_IMAGE`, credenciais e aliases continuam iguais.

## Riscos

- **Dois donos por engano**: se os subscribers estáticos ficarem junto do pipeline, capture/deploy
  rodam duas vezes. A migração remove os subscribers do render e o teste do render pina isso.
- **SQLite**: pool de 5 conexões; o coordenador soma ao dispatcher. Limitar workers (2) e medir.
- **Crash no meio**: run vira `interrupted`; o deploy é idempotente, mas capture/build futuros
  podem não ser — M2c define retomada.
- **Activity sem tópico**: `topic` passa a ser opcional só para `run_pipeline`; validação e render
  precisam cobrir os dois formatos sem regredir o `publish_event`.
- **Prune**: pipelines nunca são apagados; só desabilitados, para preservar runs.

## Marcos seguintes

- **M2c**: etapa de build e conectores (GitHub, registry, Docker local), workspace e timeouts.
- **M2d**: secret/env por etapa, eliminando o env global.
- **M2b (por último)**: aba Pipelines no front (lista/detalhe, reusando padrões do `Schedules`/`ListView`),
  consumindo a API nova.
