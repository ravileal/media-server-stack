# External ffmpeg Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** make the anime2 player and translator call one shared, externally mounted ffmpeg/ffprobe instead of embedding their own copies.

**Architecture:** a tiny one-shot `ffmpeg-tools` service downloads the static binaries at build time and copies them into a named read-only volume. Consumers resolve `FFMPEG_BIN`/`FFPROBE_BIN` from env, falling back to PATH. Each session still spawns its own process; only the binary file is shared.

**Tech Stack:** Docker/Compose, Python 3.12, johnvansickle static ffmpeg, pytest.

**Spec:** `docs/superpowers/specs/2026-12-05-external-ffmpeg-design.md`

## Global Constraints
- Env names are exactly `FFMPEG_BIN` and `FFPROBE_BIN`; absolute paths `/opt/ffmpeg/ffmpeg`, `/opt/ffmpeg/ffprobe`.
- Volume name is exactly `ffmpeg-bin`; consumer mount is `/opt/ffmpeg:ro`.
- Tools service must exit 0 and use `service_completed_successfully`.
- Fallback when env unset: literal `ffmpeg` / `ffprobe` on PATH.
- No VERSION, CONTRACT, HLS behaviour, subtitle logic or legacy Plex flavour changes.
- One worktree per repo in `~/projects/.worktrees/<repo>-<lane>`; one writer per worktree; reviewer separate.

## Review Focus
- Env set to missing path -> clear failure, never silent fallback to a different binary.
- Env unset -> PATH fallback still works for standalone/dev runs.
- Tools service failure -> consumers never start.
- Volume populated twice -> idempotent copy, no corruption.
- Player's 7 argv sites and translator's single ffprobe site -> no literal left behind.

---

### Task 1: tools image and compose overlay (media-stack)

**Files:**
- Create: `ffmpeg-tools/Dockerfile`
- Create: `docker-compose.ffmpeg.yml`
- Modify: `setup.sh` (COMPOSE_FILE overlay + env for player/translator)
- Test: `scripts/check-external-ffmpeg.sh` (new)

**Interfaces:**
- Produces: volume `ffmpeg-bin` with `/opt/ffmpeg/ffmpeg` and `/opt/ffmpeg/ffprobe`; env vars consumed by Tasks 2 and 3.

- [ ] **Step 1: write failing check script** asserting Dockerfile has fetch stage with HTTPS `FFMPEG_URL`, compose declares `ffmpeg-bin` and `service_completed_successfully`, setup.sh sets both env vars and mounts `:ro`.
- [ ] **Step 2: run it and verify it fails against HEAD**
- [ ] **Step 3: create `ffmpeg-tools/Dockerfile`** with `FROM alpine:3.20 AS fetch`, `ARG FFMPEG_URL`, curl+tar into `/out`, final `FROM alpine:3.20` with `COPY --from=fetch /out/ /opt/tools/`.
- [ ] **Step 4: create `docker-compose.ffmpeg.yml`** with one-shot `ffmpeg-tools` service, `ffmpeg-bin` volume, entrypoint copying `/opt/tools/*` to `/opt/ffmpeg/`.
- [ ] **Step 5: edit `setup.sh`** to add the overlay and the two env vars; keep generated `.env` as source of truth.
- [ ] **Step 6: run check script and `./setup.sh --yes` dry validation; verify PASS**
- [ ] **Step 7: commit with explicit paths**

### Task 2: player env override and image slimming (torrent-play-poc)

**Files:**
- Modify: `app/stream.py` (7 argv sites at lines 1337, 1401, 2034, 2268, 2391, 2898, 3097)
- Modify: `app/Dockerfile` (remove static binary COPY)
- Test: `test/test_external_ffmpeg.py` (new)

**Interfaces:**
- Consumes: `FFMPEG_BIN`, `FFPROBE_BIN` from Task 1.
- Produces: helper `ffmpeg_bin()` / `ffprobe_bin()` used at every argv site.

- [ ] **Step 1: write failing tests** for env override and PATH fallback, asserting argv[0] for one ffmpeg site and one ffprobe site.
- [ ] **Step 2: run them and verify they fail**
- [ ] **Step 3: add the two helpers and replace all 7 literal argv[0] values**
- [ ] **Step 4: run tests and verify PASS; assert no literal `"ffmpeg"`/`"ffprobe"` argv remains**
- [ ] **Step 5: remove the static COPY from `app/Dockerfile`, keep `ca-certificates`**
- [ ] **Step 6: build image, run health + one local HLS playlist with the volume mount, verify 200**
- [ ] **Step 7: commit with explicit paths**

### Task 3: translator env override and image slimming (media-stack)

**Files:**
- Modify: `translator/app.py:81`
- Modify: `translator/Dockerfile` (remove `COPY --from=fetch` binaries)
- Test: `translator/test-ffprobe-env.py` (new)

**Interfaces:**
- Consumes: `FFPROBE_BIN` from Task 1; same helper naming as Task 2.

- [ ] **Step 1: write failing test** with a fake executable at `FFPROBE_BIN`, asserting the probe uses it; and fallback test with env unset.
- [ ] **Step 2: run and verify FAIL**
- [ ] **Step 3: add `ffprobe_bin()` helper and use it at line 81**
- [ ] **Step 4: run both tests and verify PASS**
- [ ] **Step 5: remove the static ffmpeg/ffprobe COPY from `translator/Dockerfile`**
- [ ] **Step 6: rebuild via `./setup.sh --yes`; verify translator health and a PT-BR subtitle probe still work**
- [ ] **Step 7: commit with explicit paths**

### Task 4: gate and cleanup (manager)

- [ ] Verify `git status` in all three worktrees has only owner paths changed.
- [ ] Separate reviewer per task with verdict by acceptance item.
- [ ] Measure image sizes: player ~224 MB, translator ~632 MB, tools ~168 MB.
- [ ] Decide merge order and remove worktrees after merge.
