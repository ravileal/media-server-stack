# External ffmpeg for player and translator

**Status:** approved by the user on 2026-12-05 (approach A, build-time download, temporary fallback).

## Intent
Player and translator currently embed their own static `ffmpeg`/`ffprobe` (159 MB each).
One small tools image should own the binaries; both consumers read them from a shared
read-only Docker volume, so there is one copy on disk and one version to upgrade.

## Goals
- `FFMPEG_BIN` / `FFPROBE_BIN` env vars override the PATH lookup in both apps.
- A named volume `ffmpeg-bin` is populated once by a one-shot service.
- Player and translator images no longer carry the binaries.
- Standalone/dev runs still work with `ffmpeg`/`ffprobe` on PATH (fallback).

## Non-goals
- No HTTP transcode service: each session still spawns its own process.
- No change to HLS behaviour, codecs, subtitles, or the player contract/version.
- No change to the legacy Plex flavour of the stack.

## Constraints
- Binaries: johnvansickle static amd64 release, same URLs already used by
  `media-stack/translator/Dockerfile` and `torrent-play-poc/app/Dockerfile`.
- Volume mount is `:ro` for consumers; tools service owns the write.
- Compose ordering: `service_completed_successfully`.
- Player release stays in `torrent-play-poc` (VERSION/CONTRACT untouched in this change).
- Translator image is built locally from `media-stack/translator/Dockerfile` by `setup.sh`.

## Approaches considered
- **A — volume de binários (chosen):** tools image copies binaries into a volume;
  consumers call absolute paths from env. One place to upgrade; consumers depend on
  the volume at boot.
- **B — imagem base compartilhada:** would dedupe the layer without a volume, but
  leaves binaries logically inside each image and couples their rebuilds.
- **C — serviço HTTP:** rejected; would rewrite both apps and add latency.

## Design
1. New `media-stack/ffmpeg-tools/Dockerfile` (fetch stage + tiny runtime) producing
   `/opt/tools/ffmpeg` and `/opt/tools/ffprobe`.
2. New `media-stack/docker-compose.ffmpeg.yml` with service `ffmpeg-tools` and volume
   `ffmpeg-bin`; service copies `/opt/tools/*` to `/opt/ffmpeg/` and exits 0.
3. `media-stack/setup.sh` adds the overlay to `COMPOSE_FILE` and the two env vars to
   player and translator: `FFMPEG_BIN=/opt/ffmpeg/ffmpeg`, `FFPROBE_BIN=/opt/ffmpeg/ffprobe`.
4. `torrent-play-poc/app/stream.py`: replace the 7 literal `ffmpeg`/`ffprobe` argv[0]
   values with a helper reading the env vars, default unchanged.
5. `media-stack/translator/app.py`: same for the single `ffprobe` call at line 81.
6. Both Dockerfiles drop the static binary COPY/apt ffmpeg; keep ca-certificates.

## Failure modes
- Volume absent or empty: tools service fails -> compose refuses to start consumers;
  consumers also fail with a clear message when the configured binary is missing.
- Env vars unset: fallback to PATH (dev/standalone), documented.
- Upgrade: rebuild tools image, restart tools service and consumers.
