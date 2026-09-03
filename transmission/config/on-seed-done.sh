#!/bin/sh
# Removes the torrent from Transmission after seeding is done (idle 60min),
# deleting local data so Sonarr's import copy is the only copy.
#
# Env vars provided by Transmission:
#   TR_APP_VERSION, TR_TIME_LOCALTIME, TR_TORRENT_DIR, TR_TORRENT_HASH,
#   TR_TORRENT_ID, TR_TORRENT_NAME

log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') | on-seed-done | $1" >> /config/on-seed-done.log
}

log "Seed done for torrent #$TR_TORRENT_ID: $TR_TORRENT_NAME (hash=$TR_TORRENT_HASH)"
log "Removing torrent and deleting local data from $TR_TORRENT_DIR"

# Remove o torrent e deleta os dados (o Sonarr já copiou pro /animes)
transmission-remote -n transmission:transmission -t "$TR_TORRENT_ID" --remove-and-delete

if [ $? -eq 0 ]; then
  log "SUCCESS: torrent #$TR_TORRENT_ID removed and data deleted"
else
  log "FAILED: could not remove torrent #$TR_TORRENT_ID"
fi
