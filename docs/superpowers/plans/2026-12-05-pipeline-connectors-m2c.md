# M2c conectores/build — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: subagent-driven-development. Checkboxes for tracking.

**Goal:** Captura por registry/Docker local/GitHub e etapa de build opcional, com artefato passado entre etapas e consumo pelo deploy.

**Architecture:** Conectores e build são commands do executor; o hub apenas guarda o artefato JSON de cada step e expõe `EVENT_HUB_ARTIFACT` aos seguintes. Nenhum novo tipo de etapa no Rust.

**Tech Stack:** Rust (sqlx/serde), Bash + jq + curl + git, Docker CLI no executor, Python renderer.

**Spec:** `docs/superpowers/specs/2026-12-05-pipeline-connectors-m2c-design.md`

## Global Constraints

- Artefato é um objeto JSON único na stdout; stdout inválido não falha a etapa (regra M2a).
- `EVENT_HUB_ARTIFACT` é publicado para etapas posteriores e gravado em `pipeline_steps.artifact`.
- Tokens continuam no env global (M2d); nunca em argv/stdout/stderr.
- Build só com opt-in explícito na declaração da etapa; socket rw é risco assumido.
- `DEPLOY_AUTO=0` no render continua byte-idêntico; pipelines alternativos são opt-in.
- Testes: TDD com RED/GREEN, suítes do hub e do media-stack verdes, commits com paths explícitos.

## Review Focus

- Artefato de uma etapa vazando para outra quando a etapa falhou.
- Deploy usando `ANIME_IMAGE` errado quando o artefato é de outra origem.
- `git clone`/`docker build` com credenciais em argv.
- Conector local escolhendo tag diferente da que o daemon tem.

---

### Task 1: contrato de artefato no hub

**Files:** event-hub `src/db/migration.rs`, `src/db/pipelines.rs`, `src/pipelines.rs`, `src/api_pipelines.rs`, `tests/pipelines_artifact.rs`

**Interfaces:** `pipeline_steps.artifact TEXT`; worker grava a stdout JSON do step e passa `EVENT_HUB_ARTIFACT` (string JSON) às etapas seguintes; `GET /pipeline-runs/{id}` inclui `artifact` por step.

- [ ] Step 1: teste falhando — pipeline de 3 etapas: etapa 1 imprime `{"kind":"image","ref":"img:a"}`, etapa 2 imprime o valor recebido em `EVENT_HUB_ARTIFACT` e termina; etapa 3 recebe o artefato da etapa 2. Negativo: etapa falha não passa artefato; stdout inválido → `artifact=null` e etapa segura segue.
- [ ] Step 2: RED `cargo test --test pipelines_artifact`.
- [ ] Step 3: implementar coluna/DDL migrate, gravação no worker, env e serialização na API.
- [ ] Step 4: GREEN `cargo test --test pipelines_artifact` + `cargo test`.
- [ ] Step 5: commit `feat(pipeline): pass artifacts between stages`.

---

### Task 2: conectores registry e Docker local

**Files:** media-stack `executor/scripts/pipeline-capture.sh` (normalizar saída), `executor/scripts/pipeline-capture-local.sh` (novo), `executor/tests/pipeline-capture*.test.sh`

- [ ] Step 1: testes falhando com registry falso e docker falso: saída com `kind/ref/digest/status`; local escolhe `DEPLOY_IMAGE` ou a tag mais recente; sem imagem local → exit 1; token fora de argv/stdout/stderr (mantido).
- [ ] Step 2: RED.
- [ ] Step 3: implementar.
- [ ] Step 4: GREEN + `bash executor/tests/deploy.test.sh`.
- [ ] Step 5: commit `feat(pipeline): capture images from registry and local docker`.

---

### Task 3: conector de código no GitHub

**Files:** media-stack `executor/scripts/pipeline-source-github.sh`, `executor/tests/pipeline-source-github.test.sh`

- [ ] Step 1: teste com `git` falso: `ls-remote` → `commit`; `SOURCE_CHECKOUT=1` clona em temp; saída `kind=source` com `ref/commit/path`; ref inválida → exit 1; token nunca em argv.
- [ ] Step 2: RED. Step 3: implementar. Step 4: GREEN. Step 5: commit `feat(pipeline): resolve GitHub source artifacts`.

---

### Task 4: etapa de build e consumo pelo deploy

**Files:** media-stack `executor/scripts/pipeline-build.sh`, `executor/scripts/deploy.sh`, testes

- [ ] Step 1: teste com docker/git falsos: artefato `source` → `docker build` com contexto/Dockerfile/tag configuráveis → artefato `image`; artefato `image` passa-through (build opcional); build falha → exit 1; deploy com `DEPLOY_USE_ARTIFACT=1` injeta `ANIME_IMAGE=<artifact.ref>` no compose e mantém `unchanged/recreated`.
- [ ] Step 2: RED. Step 3: implementar. Step 4: GREEN + suítes atuais. Step 5: commit `feat(pipeline): build from source and deploy the artifact image`.

---

### Task 5: declaração no render e prova

**Files:** media-stack `scripts/events.json`, `scripts/events-render.py`, `scripts/tests/test_events_render.py`, `README.md`

- [ ] Step 1: teste falhando: `--deploy` com `PIPELINE_FLAVORS` (ou chave equivalente) declara `anime-tracker-source` (github→build→deploy) e `anime-tracker-local` (local→deploy), sem mudar o default; `DEPLOY_AUTO=0` byte-idêntico.
- [ ] Step 2: RED. Step 3: implementar. Step 4: GREEN. Step 5: commit `feat(pipeline): declare source and local pipelines in the render`.
- [ ] Step 6: prova opcional no anime2 com pipeline `anime-tracker-local` (imagem já no daemon), confirmando run `succeeded` e nenhum pull desnecessário.

## Self-Review

Cobertura: contrato (1), registry/local (2), GitHub (3), build/deploy (4), declaração (5). Fora de escopo: M2d secret, M2b UI, blue/green.
