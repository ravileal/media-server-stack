# Captura multi-fonte Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ter uma pipeline que escolhe a imagem a deployar entre GHCR e daemon local por preferência configurável, com fallback quando a fonte preferida falha.

**Architecture:** Novo comando shell `pipeline-capture-multi` roda os dois coletores existentes (`pipeline-capture.sh`, `pipeline-capture-local.sh`) em subprocessos, valida o JSON de cada um e imprime o artefato escolhido no mesmo contrato já consumido pelo stage `deploy`. Nenhuma mudança no motor Rust do event-hub ou no `deploy.sh`.

**Tech Stack:** bash, jq, testes shell com stubs (padrão `executor/tests/pipeline-capture*.test.sh`).

**Spec:** `docs/superpowers/specs/2026-12-06-capture-multi-design.md`

## Global Constraints

- `CAPTURE_PREFER=local|registry`, default `local`; valor inválido → exit 64, stdout vazio.
- `EVENT_HUB_EVENT_ID` é obrigatório (injetado pelo motor); ausente → exit 64.
- Artefato válido = objeto JSON com `image`, `digest`, `status=="found"`, `kind=="image"`.
- Nenhum segredo em argv, stdout ou stderr; credenciais seguem apenas no ambiente dos subprocessos.
- Pipelines existentes (`anime-tracker`, `anime-tracker-local`, `anime-tracker-source`) não são alteradas.
- Nomes de variáveis, comandos e eventos em inglês; documentação em português.

## Review Focus

- `CAPTURE_PREFER` inválido deve sair 64 **sem invocar nenhum coletor** — testar com log de argv dos stubs vazio.
- Artefato malformado de uma fonte deve ser descartado sem derrubar a outra — testar JSON inválido + fonte válida.
- Nenhuma fonte válida deve dar exit 1 com stdout vazio — testar ambos os stubs falhando.
- Segredo (`DEPLOY_REGISTRY_TOKEN`, etc.) nunca vazar em argv/stdout/stderr — testar com token falso e varrer logs.
- `stage.env` da nova pipeline deve conter a união das variáveis dos dois coletores — verificar com `jq` em `scripts/events.json`.

---

### Task 1: Comando `pipeline-capture-multi` + testes

**Files:**
- Create: `executor/scripts/pipeline-capture-multi.sh`
- Create: `executor/tests/pipeline-capture-multi.test.sh`

**Interfaces:**
- Consumes: artefatos JSON de `executor/scripts/pipeline-capture.sh` e `executor/scripts/pipeline-capture-local.sh` (campos `image`, `digest`, `status`, `kind`, `ref`, `run_id`, `pipeline`, `stage`, `registry`).
- Produces: comando `pipeline-capture-multi` que imprime um objeto JSON no stdout; exit 0/1/64; logs no stderr com `source=` e `reason=preference|fallback`. Pontos de teste: `PIPELINE_CAPTURE_REGISTRY_CMD` e `PIPELINE_CAPTURE_LOCAL_CMD` (caminhos dos coletores, default ao lado do script).

- [ ] **Step 1: Escrever teste que falha — casos de preferência e fallback**

Em `executor/tests/pipeline-capture-multi.test.sh`, seguir o modelo de `executor/tests/pipeline-capture-local.test.sh`: `STATE=$(mktemp -d ...)`, stubs executáveis para os dois coletores que imprimem artefatos e gravam cada argv em `$STATE/argv.log`, runner que limpa variáveis, exporta `EVENT_HUB_EVENT_ID=evt-multi-1`, `PIPELINE_CAPTURE_REGISTRY_CMD`/`PIPELINE_CAPTURE_LOCAL_CMD` apontando para os stubs, e captura stdout/stderr/código em arquivos. Escrever casos com asserção positiva e negativa:
- `both-ok-local`: ambas ok, default → artefato com `image` do stub local; stderr contém `source=local` e `reason=preference`; stdout não contém a imagem do registry.
- `both-ok-registry`: `CAPTURE_PREFER=registry` → artefato do registry; não contém a imagem local.
- `fallback-local`: `CAPTURE_PREFER=registry` com stub registry exit 1 → imagem local, stderr `reason=fallback`.
- `fallback-registry`: default `local` com stub local exit 1 → imagem registry, `reason=fallback`.

- [ ] **Step 2: Rodar teste e confirmar falha**

Run: `bash executor/tests/pipeline-capture-multi.test.sh` (no worktree)
Expected: FAIL — `executor/scripts/pipeline-capture-multi.sh` não existe.

- [ ] **Step 3: Escrever os casos de rejeição no mesmo teste**

Acrescentar, antes da implementação:
- `no-source`: ambos os stubs exit 1 → exit 1, stdout vazio, stderr menciona `no valid image`.
- `malformed`: stub preferido imprime `not-json`, outro válido → escolhe o válido, `reason=fallback`.
- `bad-prefer`: `CAPTURE_PREFER=wat` → exit 64, stdout vazio, `$STATE/argv.log` não existe/vazio (nenhum coletor chamado).
- `no-run-id`: sem `EVENT_HUB_EVENT_ID` → exit 64, stdout vazio.
- `secret-argv`: `DEPLOY_REGISTRY_TOKEN=s3cr3t-multi-token` no ambiente → token ausente em stdout, stderr e argv.log.
- `json-shape`: artefato escolhido tem `kind=="image"`, `status=="found"`, `ref` igual a `image` e `run_id` igual a `evt-multi-1`.

- [ ] **Step 4: Implementar `executor/scripts/pipeline-capture-multi.sh`**

Esqueleto obrigatório: `set -euo pipefail`; PATH absoluto; `RUN_ID` de `EVENT_HUB_EVENT_ID`; `PREFER` de `CAPTURE_PREFER` com default `local` e validação `local|registry`; caminhos dos coletores de `PIPELINE_CAPTURE_REGISTRY_CMD`/`PIPELINE_CAPTURE_LOCAL_CMD` com default `$(dirname "$0")/pipeline-capture.sh` e `.../pipeline-capture-local.sh`. Rodar cada coletor com `set +e`, stdout em arquivo temporário (`mktemp`), stderr repassado ao stderr do chamador; validar cada arquivo com `jq -e 'type=="object" and .status=="found" and .kind=="image" and (.image|type=="string" and length>0) and (.digest|type=="string" and length>0)'`. Escolher: preferida válida → `reason=preference`; caso contrário a outra válida → `reason=fallback`; nenhuma → exit 1. Imprimir `jq -c .` do artefato escolhido no stdout e log `capture-multi: source=<...> reason=<...> image=<...> digest=<...>` no stderr. `trap` remove os temporários. Nunca passar segredos em argv (os filhos herdam o ambiente).

- [ ] **Step 5: Rodar o teste e ver verde**

Run: `bash executor/tests/pipeline-capture-multi.test.sh`
Expected: todos os casos `ok - ...`, zero `FAIL`, última linha com placar `N checks, 0 failures`.

- [ ] **Step 6: Sintaxe e commit**

Run: `bash -n executor/scripts/pipeline-capture-multi.sh executor/tests/pipeline-capture-multi.test.sh`
Commit: `git add executor/scripts/pipeline-capture-multi.sh executor/tests/pipeline-capture-multi.test.sh && git commit -m "feat(executor): add multi-source capture command"`

### Task 2: Pipeline `anime-tracker-any` e documentação

**Files:**
- Modify: `scripts/events.json`
- Modify: `executor/README.md`

**Interfaces:**
- Consumes: comando `pipeline-capture-multi` (Task 1) e o formato de `pipelines[]` já usado pelas pipelines `anime-tracker`/`anime-tracker-local`.
- Produces: pipeline `anime-tracker-any` com stage `capture` (command `pipeline-capture-multi`, `timeout_ms` 60000, `docker: false`, `outputs` com evento `pipeline.deployable`) e stage `deploy` idêntico ao de `anime-tracker`.

- [ ] **Step 1: Escrever verificação que falha para o JSON**

Run (antes da edição):
`jq -e '.deploy.pipelines[] | select(.slug == "anime-tracker-any")' scripts/events.json >/dev/null`
Expected: FAIL (sem saída, exit 1).

- [ ] **Step 2: Adicionar a pipeline e a doc**

Em `scripts/events.json`, inserir `anime-tracker-any` depois de `anime-tracker`, com `description` em português. No stage `capture`, declarar em `env` a união: `PIPELINE_IMAGE`, `PIPELINE_NAME`, `DEPLOY_REGISTRY`, `DEPLOY_REGISTRY_USER`, `DEPLOY_REGISTRY_TOKEN`, `DEPLOY_IMAGE`, `LOCAL_IMAGE`, `LOCAL_IMAGE_CANDIDATES`, `PIPELINE_REGISTRY_URL`, `PIPELINE_CURL`, `PIPELINE_DOCKER`, `CAPTURE_PREFER`, `PIPELINE_CAPTURE_REGISTRY_CMD`, `PIPELINE_CAPTURE_LOCAL_CMD`. Em `executor/README.md`, acrescentar linha na tabela de variáveis opcionais e linha na tabela `Commands` para `pipeline-capture-multi` (captura GHCR + local, `CAPTURE_PREFER` e fallback).

- [ ] **Step 3: Validar contrato da pipeline**

Run:
`jq -e '.deploy.pipelines[] | select(.slug=="anime-tracker-any") | .stages[0] | select(.command=="pipeline-capture-multi" and .docker==false and (.outputs|length)==1 and (.outputs[0].topic=="pipeline.deployable"))' scripts/events.json >/dev/null`
E conferir a união de env com:
`jq -e '[.deploy.pipelines[] | select(.slug=="anime-tracker-any") | .stages[0].env[]] | (["PIPELINE_IMAGE","DEPLOY_IMAGE","LOCAL_IMAGE_CANDIDATES","CAPTURE_PREFER"] - .) | length == 0' scripts/events.json`
Expected: ambos exit 0.

- [ ] **Step 4: Rodar suíte e commit**

Run: `jq empty scripts/events.json && bash executor/tests/pipeline-capture-multi.test.sh`
Commit: `git add scripts/events.json executor/README.md && git commit -m "feat(deploy): add anime-tracker-any pipeline"`

### Task 3: Review independente e convergência

**Files:** nenhum (review read-only)

- [ ] **Step 1: Reviewer separado**

Dispatchar subagente read-only com o design + `git diff` da branch, pedindo veredito por item de aceite do design, citando `arquivo:linha`, e rodando os testes por conta própria. Rodadas de correção: executor corrige → re-review.

- [ ] **Step 2: Verificação do gestor e merge**

Run: `git status --short`, `git diff --stat main...HEAD`, `bash executor/tests/pipeline-capture-multi.test.sh`, `jq empty scripts/events.json`. Conferir placar do Review Focus. Fazer merge em `main`, push, remover a worktree temporária.
