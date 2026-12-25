# Local Prune Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a configurable post-release cleanup stage that removes unused Docker build cache and old dangling images without touching protected tags, running images or the rollback image.

**Architecture:** New standalone executor command `pipeline-prune-local.sh` (best-effort, one JSON object on stdout, exit 64 only for invalid config) is invoked by a new `local-prune` stage after `prune` (or after `deploy` for `translator-release`). Flags live in the `release` environment of `scripts/events.json`; existing `deploy.sh` retention stays untouched.

**Tech Stack:** Bash, Docker CLI (`builder prune`, `image prune`), event-hub pipeline config (`scripts/events.json`), Python unittest render tests, shell contract tests.

**Spec:** `spec/52-local-prune.md`

## Global Constraints

- Worktree `~/projects/.worktrees/media-stack-local-prune`, branch `feat/local-prune`; one writer; never commit to `main`.
- Start every dispatch reading `/home/ravi/AGENTS-DEVELOPMENT.md` in full; test first (measured RED), then minimal code, GREEN, explicit-path commit.
- Never touch `BACKLOG.md`, `nginx/nginx.conf`, `deploy.sh`, `/opt/stacks`, host containers/images, or run real `docker prune`.
- No push, merge, deploy, sync or pipeline trigger in executor runs.
- Tokens/secrets never in argv/URL/log/artifact.
- Protected tags `hub-executor:local`, `hub-executor:trace-95538a3`, `ffmpeg-tools:local`, `translator:latest` are never targeted; never use `docker image prune -a`, `docker system prune` or `docker rmi`.

## Review Focus

- Invalid flag/`until` values exit 64 before any Docker call and emit empty stdout.
- Disabled master switch makes zero Docker calls and returns `result:"disabled"`.
- Docker failure on one action is a warning, still attempts the other action, exits 0 with `result:"partial"`.
- Dangling prune keeps `--filter until=24h` (preserves recent rollback) and never passes `-a`.
- Stage runs only after green `prune`/`deploy`; common pipelines never get the stage.

---

### Task 1: `pipeline-prune-local` command + contract tests

**Files:**
- Create: `executor/scripts/pipeline-prune-local.sh`
- Test: `executor/tests/pipeline-prune-local.test.sh`

**Interfaces:**
- Consumes: env `PIPELINE_LOCAL_PRUNE`, `PIPELINE_LOCAL_PRUNE_BUILD_CACHE`, `PIPELINE_LOCAL_PRUNE_DANGLING`, `PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL`, `PIPELINE_DOCKER`, `PIPELINE_NAME`, `EVENT_HUB_EVENT_ID`/`EVENT_HUB_RUN_ID`.
- Produces: stdout one JSON line `{"kind":"local_prune","stage":"local-prune","passed":true,"result":"pruned|disabled|noop|partial","build_cache":"pruned|skipped|failed","dangling":"pruned|skipped|failed","warnings":[...],"pipeline":...,"run_id":...}`; exit 0 except 64 invalid config.

- [ ] **Step 1: Write failing contract test** covering all cases in spec section 2 with a fake `docker` script logging argv and failing on marker files.
- [ ] **Step 2: Run test and observe RED** (`missing or not executable`), record count.
- [ ] **Step 3: Implement script** with validation before Docker calls, best-effort actions, JSON output, stderr logs.
- [ ] **Step 4: Run test GREEN**, plus `bash -n` and `git diff --check`.
- [ ] **Step 5: Commit** explicit paths (`executor/scripts/pipeline-prune-local.sh`, `executor/tests/pipeline-prune-local.test.sh`, `spec/52-local-prune.md`, `TODO.md`).

### Task 2: Pipeline config, config tests and docs

**Files:**
- Modify: `scripts/events.json`
- Modify: `scripts/tests/test_events_render.py`
- Modify: `scripts/tests/pipeline-config-pins.test.sh`
- Modify: `README.md`
- Modify: `executor/README.md`
- Modify: `TODO.md`

**Interfaces:**
- Consumes: `pipeline-prune-local` command from Task 1.
- Produces: `local-prune` stage in `anideck-release`, `liveplay-release`, `nervature-release` (depends_on `prune`) and `translator-release` (depends_on `deploy`); release env flags as in spec section 3; updated docs/tests.

- [ ] **Step 1: Update render/pin tests first** to expect the new stage/env/config/docs; run and observe RED.
- [ ] **Step 2: Update `scripts/events.json`** (stage + release env) and docs.
- [ ] **Step 3: Run GREEN:** `python3 -m unittest scripts/tests/test_events_render.py`, `bash scripts/tests/pipeline-config-pins.test.sh`, `jq empty scripts/events.json`, `bash scripts/gate-translator.sh` (`GATE: PASS`), `bash executor/tests/deploy.test.sh`, `bash executor/tests/pipeline-prune-local.test.sh`.
- [ ] **Step 4: Commit** explicit paths (config/tests/docs/TODO/spec).
