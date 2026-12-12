# Preflight de dependências no setup — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans. Steps use checkbox (`- [ ]`) syntax.

**Goal:** `setup.sh` detecta Docker+Compose/jq/curl, pede aceite, instala com `sudo -n` quando mapeado e instrui/espera quando não há instalador.

**Architecture:** tabela `DEPS` + função `ensure_dependencies` no próprio `setup.sh`, chamada após a detecção/flavor e antes de gravar `.env`, com recheck mínimo antes do `up`.

**Tech Stack:** Bash, `ask()` existente, `command -v`, `sudo -n`, gerenciadores por distro.

**Spec:** `docs/superpowers/specs/2026-12-12-setup-dependencies-design.md`

## Global Constraints

- Não tocar em `executor/scripts/pipeline-build.sh` nem `pipeline-sync-stack.sh` (modificados por outra frente).
- Não mexer na bandeja nem no `setup-apply`.
- `ask()` para aceite; instalação só com `sudo -n` e instalador mapeado; sem mapeamento = instruir e `read -rp` confirmando.
- Fail-closed: falta após instalação → `exit 1` com nome e comando sugerido.
- Nenhum segredo em log; token fora do preflight.
- Testes no padrão `scripts/tests/*.test.sh` (`ok`/`fail`, CHECKS/FAILS).
- Sem merge/push sem autorização.

## Review Focus

- INSTALAÇÃO SEM ACEITE → nunca chamar `sudo` antes do `ask()` (T1).
- Instalador ausente → instrução + espera, nunca "verde" silencioso (T1).
- Falha na instalação → `exit 1`, não seguir para `.env`/`up` (T2).
- `AUTOYES=1` → não pode instalar sem aceite explícito (T1).
- Ordem: depois de `:163`, antes de `:1338`; recheck antes de `:1933` (T2).

---

### Task 1: tabela e `ensure_dependencies`

**Files:** Modify `setup.sh` (após `ask()`, ~:46); Test: `scripts/tests/setup-deps.test.sh` (novo).

**Interfaces:** Produces `ensure_dependencies()` e a tabela `DEPS` (docker, docker compose plugin, jq, curl) com `{bin, rótulo, pacote, check}`.

- [ ] **Step 1: teste RED** — stub de `command -v`/`sudo`/gerenciador; medir ANTES (falta detectada), DURANTE (aceite e chamada de instalação), DEPOIS (recheque); casos: aceita, recusa, instalador ausente, instalação falha, `AUTOYES=1`.
- [ ] **Step 2: medir RED** — `bash scripts/tests/setup-deps.test.sh` → FAIL.
- [ ] **Step 3: implementar** tabela + `ensure_dependencies` com `ask()`, `os-release` → pacman/apt/dnf/brew, fallback manual e fail-closed.
- [ ] **Step 4: medir GREEN** — teste novo + `bash -n setup.sh`.
- [ ] **Step 5: commit** com paths explíticos.

### Task 2: integração no fluxo do setup

**Files:** Modify `setup.sh` (~:163 e ~:1933); Test: `scripts/tests/setup-deps-flow.test.sh` (novo).

**Interfaces:** Consumes T1.

- [ ] **Step 1: teste RED** — com stub, provar que a checagem roda antes de gravar `.env` e que o recheck roda antes do `up`; simular dependência faltando após instalação e provar que o fluxo para.
- [ ] **Step 2: medir RED** — teste falha.
- [ ] **Step 3: implementar** chamadas na ordem; remover/substituir o `exit 1` esparso de Docker em `:1781` pela função (mantendo fail-closed).
- [ ] **Step 4: medir GREEN** — testes novos + `bash -n setup.sh` + testes existentes em `scripts/tests/`.
- [ ] **Step 5: commit**.

### Task 3: gate final

- [ ] **Step 1: rodar** todos os testes de `scripts/tests/` e `bash -n setup.sh`.
- [ ] **Step 2: `git diff --check`** e revisão separada do diff.
- [ ] **Step 3: registro** com comandos/contagens medidos; sem merge/push.

## Self-review

- Spec coverage: tabela/instalação (T1), ordem/fail-closed (T2), gate (T3).
- Review Focus pinado em T1–T2.
- Escopo exclui bandeja, pipeline e scripts de outra frente.
