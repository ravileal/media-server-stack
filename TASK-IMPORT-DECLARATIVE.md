# T — progressive-import fully declarative (executor command)

Repo: `~/projects/media-stack`. Branch `main`.

Owner path: `executor/scripts/progressive-import.sh` (plus its topology in
`scripts/events.json` and its test `executor/tests/progressive-import.test.sh`). No compose change:
`--executor-env HUB_URL` stays because another command still uses it. `scripts/events-render.py`
stays untouched: it passes subscriber fields through and already prunes activity webhooks.

## Measured starting point

The command runs as a `command` subscriber of `import.tick`; the clock is the activity
`progressive-import-tick` declared in `scripts/events.json`. Today it deviates from the hub's
declarative model in two places:

1. **It writes to the clock.** When the Sonarr queue has no multi-episode pack it does
   `POST /activities/progressive-import-tick/pause` (10 s curl, no retry) and exits 0. A
   `progressive-import-arm` webhook on `episode.grabbed` did the matching
   `POST /activities/progressive-import-tick/resume`. The clock is therefore state that two HTTP
   callers have to keep in sync with reality.
2. **It publishes its own events.** For every episode imported by `ManualImport` it does
   `POST /events/media.imported` (20 s curl, no retry, HTTP status only logged). A timeout or a
   restart between the import and the POST loses the event: the episode is in the library and never
   reaches the translator.

The hub already has both declarative replacements. A command subscriber may declare
`outputs: [{"kind":"event","topic":"<t>"}]`; the hub reads stdout, publishes one event per item,
stores it durably and retries through the normal delivery path. Activities support
`schedule.kind=interval` with `interval_seconds` (>= 1.9.0). Both are documented and in use in
`~/projects/event-hub` (`docs/OUTPUTS.md`, `docs/ACTIVITIES.md`).

Stdout contract: a single JSON object is one item, a JSON array is N items, anything non-JSON is a
`WARN` and publishes nothing. Empty stdout publishes nothing.

## New design

- **Clock always active, every 20 s.** `schedule` becomes
  `{"kind": "interval", "interval_seconds": 20}`. There is no pause and no resume: the
  `progressive-import-arm` webhook is deleted from `episode.grabbed`. An idle pass logs
  `no pack in flight — idle pass` on stderr and exits 0.
- **Events only through stdout.** `publica_evento` builds the same payload as before
  (`source`, `event`, `title`, `series_id`, `tvdb_id`, `path`, `season`, `episodes`,
  `download_id`) but appends it as one line to a per-run buffer. At the end the script prints
  exactly one JSON array (`jq -cs .`); an empty buffer prints nothing. The subscriber declares
  `outputs: [{"kind":"event","topic":"media.imported"}]`.
- **Zero control HTTP.** `HUB_URL`, `ACTIVITY_SLUG` and `IMPORT_ACTIVITY_SLUG` are gone from the
  script. Sonarr and Transmission calls stay. All logs go to stderr with the script tag, as in
  `transmission-add` / `anime-download-progress` / `torrent-health`.

## What is gained

- The event is **durable**: it enters the same `events` table and fan-out as a native Sonarr
  event, not a best-effort curl from a short-lived container.
- **Idempotency** `cmd:<subscriber_id>:<event_id>:<topic>:<index>`: retrying or replaying the same
  delivery (retry, manual replay, two workers on the same row) inserts the same event zero times.
- **Retry by the delivery path** instead of an unretried 20 s POST.
- **No clock state to keep in sync**: no pause, no resume, no boot reconciliation based on the
  Sonarr queue.
- The command cannot publish on a broken run: a Sonarr queue error still exits 3 and stdout stays
  empty.

## Measured cost already known from the hub docs

The dominant cost of a tick is the container spawn, not the publication: a warm no-op spawn costs
**330–357 ms** (cold first spawn 974 ms). At 20 s that is **3 passes per minute** (~1 s of container
per minute), most of them idle. That is the price of removing the pause/resume state machine; it is
bounded and constant instead of dependent on the queue.

## Measured acceptance on the pinned image (1.12.0)

- **Topology boot.** Rendered `events.json` for plex, jellyfin and jellyfin+anime; each booted on
  `ghcr.io/ravileal/event-hub:1.12.0` with the subscriber `outputs` accepted (no `400`) and 8
  subscribers loaded into the cache.
- **Scheduler.** `GET /activities/progressive-import-tick` returned `status: active`,
  `schedule.interval_seconds: 20` and `next_run_at` 20 s ahead; the first slot fired 20 s later with
  `status: published`.
- **Declarative outputs, end to end.** A throwaway subscriber declaring
  `outputs: [{"kind":"event","topic":"media.imported"}]` ran a script that printed one JSON array:
  the delivery ended `delivered` (exit 0) and the derived event showed up on `media.imported` — its
  own fan-out delivery row is the proof.

## Acceptance pending

What is still to run against the real stack:

1. **Topology boot.** Render `events.json` for the target flavor and boot the pinned hub
   `HUB_VERSION 1.12.0`: the create must accept `outputs` (no `400`), and
   `GET /activities/progressive-import-tick` must show `interval_seconds: 20` with the schedule
   accepted.
2. **Idle cadence.** Leave the stack with no pack in flight for several minutes: the command logs
   `idle pass`, exits 0, the activity stays `active`, and the hub log shows no
   `POST /activities/.../pause` and no `POST /events/media.imported` from the executor.
3. **Real pack.** With a multi-episode pack downloading, verify one `media.imported` delivery per
   imported episode in `GET /deliveries`, with `origin: "command"` and the same field shape as the
   old POST body.
4. **Retry/idempotency.** Replay one of those deliveries (`POST /deliveries/{id}/retry`) and confirm
   the same event is not duplicated (`duplicado: true` on the idempotency key).
5. **Upgrade path.** Start from a hub whose activity is `paused` under the old topology: the boot
   reconciliation in `setup.sh` resumes it once and it stays active with no pack in flight.
