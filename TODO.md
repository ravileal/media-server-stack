# TODO — progress feed (branch `progress-feed`)

| # | step | proof | status |
|---|------|-------|--------|
| 1 | Reproduce the empty sample outside the hub (same image/network/env) | script stderr: `gate: subscribers=0 stream_listeners=1` then `idle: no anime torrent in progress` | done |
| 2 | Root cause: sampler identifies anime torrents only by label/dir; adopted torrents carry neither | RPC dump: `82899241…` has `labels: []`, `downloadDir: /downloads` | done |
| 3 | Filter: accept the tracker's in-flight hashes as a third criterion (jq + env) | `executor/tests/anime-filter.test.sh` 10/10 | done |
| 4 | `transmission-add`: label a torrent found already present (heal adopted rows) | `executor/tests/transmission-add.test.sh` 45/45; live run logged `labelled:` | done |
| 5 | Document the third criterion (executor README / root README) | both READMEs mention the hash rule | done |
| 6 | Deploy scripts to `/opt/stacks/anime2` and prove non-empty sample with the hash | hub log `item publicado como event … topic=download.progress` + event payload with `82899241…` | done |
| 7 | Live `progress` frame for episode 6 (the page joins it by `download.infoHash`) | SSE `event: progress` with `infoHash=82899241…, percent=19.2` | done |
| 8 | `setup.sh --yes --no-up` twice: no duplicate service, network or env var | second run changes only the timestamp header; 0 duplicate env keys | done |
| 9 | Commit on `progress-feed` | git show --stat | done |
