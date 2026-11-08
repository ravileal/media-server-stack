# T31.2-A — A cancelled queue row never gets its torrent back (executor command)

Repo: `~/projects/media-stack`. Branch `feat/executor-cancelled-gate`, worktree
`~/projects/media-stack-wt/executor-cancelled-gate`.

Owner path: `executor/scripts/transmission-add.sh` — that file only. Do not touch
`transmission-select-files.sh`, `transmission-remove.sh`, `lib/`, the compose files, `setup.sh` or
`BACKLOG.md`.

## Measured starting point (sandbox, 2026-11-07 23:43–23:53 UTC)

T31.1 made `POST /api/v1/queue/:id/cancel` remove the torrent **and its payload**
(`transmission.removeTorrent(hash, true)` then `markDownloadRemoved`). The hole it left is the hub's
delivery retry: delivery 1174 (`transmission-add`, queue row `f57f4d6b…`) added the magnet at 23:43:21,
the cancel removed it at 23:43:27, this command kept polling for metadata until 23:44:01, logged
`narrow-failed: metadata-unavailable … leaving it PAUSED so the pack is not pulled` and exited 3, so the
hub retried at 23:44:32 and the torrent came back — and every retry re-added it (5 attempts,
`permanent_failure` at 23:53:34). The resurrect window is therefore ~10 minutes, not the 40 s metadata
budget. Row `3babd736…` shows the same shape: cancelled at 23:37:06, re-added 20 s later.

While that happens `download_removed_at` keeps saying the payload is gone. Neither side can fix it
alone: the api does not own the delivery, and the hub is a generic fan-out that must keep retrying a
command that exits non-zero. **The command that adds a torrent has to ask the api whether the row is
still wanted.**

`GET /api/v1/queue/:id` (`apps/api/src/queue/queue.controller.ts`, documented in the api repo's
`docs/contracts.md` §Endpoints) answers `200` with a `QueueItemDTO`: `state` is one of
`queued|published|downloading|importing|imported|failed|cancelled`, and `cancelled` is terminal.
`failed` is **not** terminal for this command: `POST /api/v1/queue/:id/retry` republishes
`download.queued` on purpose, so a `failed` row must still download.

## Requirements

1. **New env `ANIME_API_URL`, no default, gate off when empty.** The header today documents
   `TRANSMISSION_URL`, `TRANSMISSION_USER/PASS`; add `ANIME_API_URL` (the api base URL, e.g.
   `http://api:8481`) and `ANIME_API_CURL_TIMEOUT` (default `5`, seconds). Empty `ANIME_API_URL` — the
   prod stack, where this command is not wired to an api — must behave exactly as today. Never bake a
   host name into the script.

2. **`queue_gate <when>`**, defined before the `# ---------- already there? ----------` section and called
   twice (see 4). Behaviour, in this order:

   - empty `ANIME_API_URL` → return 0 silently: no log line and no HTTP call. The prod stack has no api
     wired to this command, so a line per delivery would be permanent noise in the hub's attempts output;
   - `ANIME_API_URL` set but empty `DOWNLOAD_ID` → log one line
     (`queue-gate: skipped (no download_id in the event)`) and return 0 without any HTTP call — a real
     misconfiguration that must stay visible;
   - `GET ${ANIME_API_URL%/}/api/v1/queue/${DOWNLOAD_ID}` capped at `ANIME_API_CURL_TIMEOUT`;
   - `200` with `.state == "cancelled"` → the download is over: when `DRY_RUN` is `false` send
     `torrent-remove` with `delete-local-data: true` for `INFO_HASH` through the existing `rpc`
     helper (idempotent: Transmission answers `success` for a hash it does not hold, and the api's own
     cancel already removed it), log
     `skipped: queue row ${DOWNLOAD_ID} is cancelled — not adding (${when})`, then **exit 0**. Exiting 0
     is the whole point: a non-zero exit is what makes the hub retry the delivery.
   - `200` with any other state (`queued`, `published`, `downloading`, `importing`, `imported`,
     `failed`) → return 0 and let the run continue untouched;
   - anything else (connection refused, timeout, `404`, `5xx`, body without a usable `.state`) → log
     `queue-gate: api unavailable (<code or reason>) — adding as before` and return 0. **Fail-open**: an
     api that is down or restarting must never keep a real download from starting.
   - under `DRY_RUN` the cancellation path logs `dry-run: would torrent-remove <hash>` and exits 0
     without any state-changing RPC, like every other dry-run branch.

3. **The gate runs before the client is asked anything.** No `torrent-get`, no `torrent-add`, no
   narrowing and no session handshake may happen for a cancelled row.

4. **Two call sites, both mandatory:**

   - first statement of the `# ---------- already there? ----------` section: `queue_gate pre-add`;
   - immediately after `log "added: …"` on the fresh-add path: `queue_gate post-add`. This closes the
     race where the user cancels between the pre-add read and the `torrent-add` — the add lands, the
     second read sees `cancelled`, the torrent is removed again and the delivery exits 0 instead of
     narrowing a download nobody wants. A re-read before `apply_narrow` is also what keeps a cancelled
     row from selecting files.

5. **Exit codes and logs.** The cancelled path is exit `0`; every other exit code keeps its documented
   meaning (`1` RPC failure, `2` invalid event, `3` narrowing not applied). Log lines go to stderr like
   the rest of the script. Budget: the two reads add at most `2 × ANIME_API_CURL_TIMEOUT` s to a run
   that already re-execs under `timeout 100`; say so in the header.

6. **Nothing else moves.** No compose change here (the api URL is forwarded by the anime-tracker repo's
   sandbox compose, task T31.2-B), no new file, no new dependency: `curl` and `jq` are already required.

7. **Header comment updated** with the new env, the two new exit-0 paths and the reason (a hub retry must
   not resurrect a cancelled download). Keep the existing prose style: the header is the documentation.

## Acceptance

```bash
cd ~/projects/media-stack-wt/executor-cancelled-gate
bash -n executor/scripts/transmission-add.sh          # syntax
MEDIA_DIR=/mnt/hdd DOWNLOAD_DIR=/mnt/hdd/downloads ANIME=0 docker compose config >/tmp/ms-render.yml \
  && echo COMPOSE_UNTOUCHED                       # no .env in the repo: render needs those two
git status --porcelain                               # only the script is modified
```

Live proof, against the running sandbox (api on `http://api:8481`, transmission on
`http://transmission:9091/transmission/rpc`, both on the `anime-sandbox-net` network). The command runs
from the same image the hub uses, with this worktree's scripts mounted read-only:

```bash
WT=~/projects/media-stack-wt/executor-cancelled-gate
run_add() {  # run_add <event-json> [extra docker env args...]
  docker run --rm --network anime-sandbox-net \
    -v "$WT/executor/scripts:/scripts:ro" \
    -e TRANSMISSION_URL=http://transmission:9091/transmission/rpc \
    -e ANIME_DOWNLOAD_DIR=/downloads/anime -e ANIME_DOWNLOAD_LABEL=anime-tracker \
    -e EVENT_HUB_EVENT="$1" "${@:2}" \
    --entrypoint /scripts/transmission-add.sh hub-executor:local; echo "exit=$?"
}
```

1. **Cancelled row** — take a real `cancelled` row from
   `sqlite3 ~/projects/anime-tracker/infra/sandbox/data/api/anime-tracker.db "select id,state,info_hash
   from queue_items where state='cancelled' order by created_at desc limit 3;"` and build its event with
   `ANIME_API_URL=http://api:8481`. Expect: `skipped: queue row <id> is cancelled`, `exit=0`, and
   `torrent-get` does not list the hash afterwards.
2. **Published row** — the same event shape for a `published` row with a real accepted release magnet:
   expect the normal `added:` / `already-added:` line and `exit=0` — the gate must not block a live
   download.
3. **Gate off** — the same cancelled-row event **without** `ANIME_API_URL`: expect the pre-T31.2A
   behaviour (`added:` or `narrow-*` lines) and **no `queue-gate` line at all** (not even a
   `skipped (ANIME_API_URL empty)` one) — proof that prod is untouched and stays quiet.
4. **Fail-open** — `ANIME_API_URL=http://127.0.0.1:1` with a `published` row: expect
   `queue-gate: api unavailable` and the torrent still added.
5. **Race** — `ANIME_API_URL` pointing at the api while the row is cancelled *after* the pre-add read:
   reproduce by cancelling the row between the two calls (the post-add read must remove the torrent and
   exit 0). If reproducing it by hand is impractical, prove the path with the log line from a run whose
   row was cancelled in the api between the gate and the add, or state plainly in the report that call
   site 2 is only covered by the code path, not by a run.

Commit per milestone with conventional messages (`feat(executor): …`). Report at the end with the
command output of every acceptance step, and end with `STATUS: DONE|CONTINUE|BLOCKED <reason>`.
