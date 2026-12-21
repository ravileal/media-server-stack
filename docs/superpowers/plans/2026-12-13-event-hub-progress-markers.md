# event-hub progress markers Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the four `event-hub` stages emit `PROGRESS n/total label` markers on stderr so `nrv pipeline run` shows real intra-stage percentage and section detail.

**Architecture:** A single sourced helper owns the marker format and writes only to stderr (stdout is reserved for each stage's JSON artifact). Each stage emits a small fixed number of markers at section boundaries; the hub's live sink copies stderr into `step.output`, which the CLI already parses. No changes to the CLI, hub, API, manifests, or compose.

**Tech Stack:** Bash (`set -euo pipefail`), `printf >&2`, `bash -n`, shell contract tests.

**Spec:** `docs/superpowers/specs/2026-12-13-event-hub-progress-markers-design.md`

## Global Constraints

- Marker format exactly `PROGRESS <n>/<total> <label>`; `total` constant per script, `n` from 1 to total, monotonic, label non-empty PT-BR.
- Every marker goes to **stderr** (`>&2`); stdout stays reserved for the final JSON artifact. No marker inside `$(...)`, no marker under `>/dev/null`, no marker after the final JSON/`exit`.
- `pipeline-source-github.sh`, `pipeline-cargo-gates.sh`, `pipeline-build.sh`, `pipeline-restart-hub.sh`, the new helper, the contract test, `TODO.md`, and the report are the only files that may change.
- Do not touch nervature, `/opt/stacks`, `.env`, compose, tokens, or images `hub-executor:trace-95538a3` / `hub-executor:local`.
- No push, merge, or deploy from the executor — deploy is the manager's step after review.
- Tests must show RED before GREEN with measured output and exit codes; commit with explicit paths, never `git add -A`.

## Review Focus

- stdout purity: the artifact JSON must remain parseable after markers are added — pinned by a contract assertion that no `PROGRESS` write targets stdout and the final `jq`/`printf`/`exit` line is untouched.
- Fast path in `pipeline-build.sh`: an `image` artifact exits early; markers must not emit stale `n` after it — pinned by a contract assertion on marker placement relative to the fast path.
- Markers inside captured output (`$(...)` or `>/dev/null`) would vanish — pinned by a contract grep for marker calls inside those constructs.
- Monotonic sequence with constant total across all four scripts — pinned by the contract parser.
- Helper missing must fail loudly, not silently proceed — pinned by a sourced-helper test with the helper renamed away.

---

### Task 1: marker helper and contract test

**Files:**
- Create: `executor/scripts/pipeline-progress.sh`
- Create: `executor/tests/pipeline-progress-markers.test.sh`
- Modify: `TODO.md`

**Interfaces:**
- Produces: `progress(n: u32, total: u32, label: str) -> ()` defined in `executor/scripts/pipeline-progress.sh`, writing exactly `PROGRESS {n}/{total} {label}\n` to stderr and nothing to stdout.
- Produces: contract test that resolves the four scripts relative to the repo root and checks marker calls.

- [ ] **Step 1: write the failing contract test**

Create `executor/tests/pipeline-progress-markers.test.sh` with `set -euo pipefail` and:
  - a parser that extracts every `progress N M "label"` call from each of the four stage scripts in this order: source-github, cargo-gates, build, restart-hub;
  - assertions: helper file exists; each script sources it; counts are 5/5/5/4; `n` runs 1..total in order; `total` constant per script; label non-empty; every call writes to stderr through the helper (no local `echo PROGRESS`/`printf PROGRESS` to stdout, no call inside `$(...)`, none under `>/dev/null`); final `jq`/`printf`/`exit` line of each script unchanged;
  - a functional check: with stdout and stderr captured separately, `. pipeline-progress.sh; progress 2/5 "teste"` yields empty stdout and `PROGRESS 2/5 teste` on stderr;
  - a failure-mode check: rename the helper away, source a script in a subshell with stubs, and assert it exits non-zero with a clear message (no silent continuation).

- [ ] **Step 2: run the test and confirm RED**

Run: `bash executor/tests/pipeline-progress-markers.test.sh`
Expected: FAIL — helper missing, zero markers found. Record exit code and first failure line in `TODO.md`.

- [ ] **Step 3: implement the helper**

Create `executor/scripts/pipeline-progress.sh` with the exact `progress()` signature above, writing to stderr with `printf`. Add a short usage comment. No other behavior.

- [ ] **Step 4: run the helper portion of the test and confirm it passes**

Run: `bash executor/tests/pipeline-progress-markers.test.sh`
Expected: still FAIL on the four scripts (helpers now pass); record which assertions fail.

- [ ] **Step 5: add markers to the four stage scripts**

In each script, resolve `SCRIPT_DIR`, source the helper with a loud failure if missing, and call `progress` at the section boundaries listed in the spec (5/5/5/4). Respect the constraints: no marker in `$(...)`, none after the final JSON/`exit`, none inside redirection that discards output. Do not reorder or rewrite the scripts' logic.

- [ ] **Step 6: run the full contract test and confirm GREEN**

Run: `bash executor/tests/pipeline-progress-markers.test.sh`
Expected: PASS, all assertions. Record exit code and count of checked markers.

- [ ] **Step 7: syntax check and self-review**

Run: `bash -n` on the helper and all four scripts; `git diff --check`. Confirm the diff contains only the owner paths.

- [ ] **Step 8: commit**

`git add executor/scripts/pipeline-progress.sh executor/scripts/pipeline-source-github.sh executor/scripts/pipeline-cargo-gates.sh executor/scripts/pipeline-build.sh executor/scripts/pipeline-restart-hub.sh executor/tests/pipeline-progress-markers.test.sh TODO.md .superpowers/sdd/event-hub-progress-markers/report.md`
Message: `feat(executor): emit PROGRESS markers from event-hub stages`.
Report must contain measured RED/GREEN commands, exit codes, marker counts, and scope statement (no deploy).
