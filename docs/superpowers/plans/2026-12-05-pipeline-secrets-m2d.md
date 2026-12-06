# M2d — env por subscriber/etapa — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: subagent-driven-development. Checkboxes for tracking.

**Goal:** Fechar o vazamento de segredos entre command containers: cada subscriber/etapa declara quais nomes quer, e o hub injeta só esses.

**Architecture:** `env: Vec<String>` no subscriber config, reconciliado e persistido; `command::deliver` mescla esses nomes (resolvidos do ambiente do hub) ao env da entrega. media-stack retira segredos do `--executor-env` global.

**Tech Stack:** Rust (axum, sqlx), shell, YAML, Python renderer tests.

**Spec:** `docs/superpowers/specs/2026-12-05-pipeline-secrets-m2d-design.md`

## Global Constraints

- `env` é lista de nomes (strings), default `[]`, normalizada (trim, dedupe).
- Reconcile nunca apaga subscriber: divergência atualiza campos.
- `command::deliver` env = `montar_env` + `env_do_executor(config, subscriber.env)`; names ausentes viram aviso.
- Sem segundo cliente Docker/pool; sem mudança de `deliver()` semantics além da mescla.
- `DEPLOY_AUTO=0` e render byte-idênticos.
- Testes: TDD com RED/GREEN, caminhos explícitos, sem subagents.

## Review Focus

- Segredo em container não-pipeline (inspeção do env).
- Reconcile não divergindo em boot estável.
- Compatibilidade de configs antigas sem `env`.
- API read-only de `env`.

---

### Task 1: env por subscriber no hub

**Files:** event-hub `src/routes.rs`, `src/models.rs`, `src/cache.rs`, `src/db/migration.rs`, `src/db/subscribers.rs`, `src/provision.rs`, `src/destinations/command.rs`, `tests/subscriber_env.rs`

**Interfaces:** `SubscriberConfig.env`, `CachedSubscriber.env`, `NewSubscriberRequest.env`, `SubscriberSummary.env`; DB `env TEXT NOT NULL DEFAULT '[]'`; `env_do_executor(config, subscriber_env) -> Vec`.

- [ ] Step 1: testes falhando: env persistido/reconciliado, divergência atualiza, config sem env defaulta, command container recebe env do subscriber e os nomes globais, subscriber sem env não recebe os globais, env ausente → aviso e não falha.
- [ ] Step 2: RED `cargo test --test subscriber_env`.
- [ ] Step 3: implementar coluna/migration, structs, provision, cache, routes, command::deliver.
- [ ] Step 4: GREEN `cargo test --test subscriber_env` e `cargo test`.
- [ ] Step 5: commit `feat(pipeline): env per subscriber command`.

---

### Task 2: segredos fora do env global no media-stack

**Files:** media-stack `docker-compose.hub.yml`, `executor/README.md`, `scripts/events-render.py` (se necessário), testes

- [ ] Step 1: testes falhando: compose config com `DEPLOY_AUTO=1` não lista `DEPLOY_REGISTRY_TOKEN` em `--executor-env`; `DEPLOY_PROJECT/SERVICE/DIR/FILES/STACK_DIR` continuam globais; env das etapas capture/deploy mantém os segredos.
- [ ] Step 2: RED. Step 3: remover segredos do global; ajustar comments/README; garantir que o hub env ainda carrega o token para o worker resolver.
- [ ] Step 4: GREEN `DEPLOY_AUTO=1 docker compose ... config` e suítes render/deploy/capture.
- [ ] Step 5: commit `chore(pipeline): stop forwarding secrets to every command container`.

---

### Task 3: rollout e prova

**Files:** host `/opt/stacks/anime2`, `TODO.md`

- [ ] Step 1: sync arquivos, rerun setup, confirmar `docker inspect` de um container não-pipeline sem `DEPLOY_REGISTRY_TOKEN`.
- [ ] Step 2: disparar pipeline; confirmar run `succeeded` e URL 200.
- [ ] Step 3: atualizar `TODO.md` e commitar a prova.

## Self-Review

Cobertura: structs/migration/reconcile (1), compose/env (2), prova (3). M2d-b (secret store em arquivo) fica fora.
