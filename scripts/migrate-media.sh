#!/usr/bin/env bash
# migrate-media.sh - move the media library (and torrent downloads) from one disk to
# another, then repoint the stack .env at the new location.
#
# The apps keep their CONTAINER paths (/animes, /downloads) in their databases, so
# copying data + changing MEDIA_DIR/DOWNLOAD_DIR on the host is the whole migration:
# no Sonarr/Plex DB surgery.
#
# usage: scripts/migrate-media.sh [--check|--copy|--verify|--apply] [--all]
#   --check   (default) read-only preflight: mounts, source size, free space, delta
#   --copy    rsync source trees into the destination (resumable, idempotent)
#   --verify  second rsync pass + file/byte comparison; fails on any drift
#   --apply   rewrite MEDIA_DIR/DOWNLOAD_DIR in $STACK_DIR/.env (backup first)
#             and, with RESTART=1, recreate the containers
#   --all     check, copy, verify, apply in one run
#
# env:
#   SRC_MEDIA      default /mnt/hdd_storage/Video/Plex/Anime
#   DST_MEDIA      default /mnt/games/animes
#   SRC_DOWNLOADS  default /mnt/hdd_storage/Downloads/torrents
#   DST_DOWNLOADS  default /mnt/games/downloads
#   STACK_DIR      default /opt/stacks/plex (prod copy of this repo)
#   RESTART=1      docker compose recreate after --apply
#   CHECKSUM=1     verify with --checksum instead of size+mtime (slow: full re-read)
#   MIN_FREE_PCT   headroom required over the source size (default 2)
set -uo pipefail

SRC_MEDIA="${SRC_MEDIA:-/mnt/hdd_storage/Video/Plex/Anime}"
DST_MEDIA="${DST_MEDIA:-/mnt/games/animes}"
SRC_DOWNLOADS="${SRC_DOWNLOADS:-/mnt/hdd_storage/Downloads/torrents}"
DST_DOWNLOADS="${DST_DOWNLOADS:-/mnt/games/downloads}"
STACK_DIR="${STACK_DIR:-/opt/stacks/plex}"
RESTART="${RESTART:-0}"
CHECKSUM="${CHECKSUM:-0}"
MIN_FREE_PCT="${MIN_FREE_PCT:-2}"

# The HDD is normally mounted at /mnt/hdd_storage (fstab). When it comes up read-only
# under the fuse recovery mapper instead, it lands on /mnt/hdd_ro - and the fstab path
# survives as an empty leftover directory on /, so a plain -d test is not enough.
same_fs() { [ "$(df --output=source "$1" 2>/dev/null | tail -1)" = "$(df --output=source / 2>/dev/null | tail -1)" ]; }
for _var in SRC_MEDIA SRC_DOWNLOADS; do
  _path="${!_var}"
  _alt="${_path/\/mnt\/hdd_storage//mnt/hdd_ro}"
  if { [ ! -d "$_path" ] || same_fs "$_path"; } && [ -d "$_alt" ] && ! same_fs "$_alt"; then
    printf 'note %s is stale/unmounted, using %s instead\n' "$_path" "$_alt"
    printf -v "$_var" '%s' "$_alt"
  fi
done
unset _var _path _alt

FAIL=0
log()  { printf '%s\n' "$*"; }
ok()   { printf 'ok   %s\n' "$*"; }
bad()  { printf 'FAIL %s\n' "$*"; FAIL=1; }
warn() { printf 'warn %s\n' "$*"; }

# source_bytes <dir> - total bytes of regular files; fuseblk/ntfs can be slow, so this
# runs once per invocation and is reused by the space math.
source_bytes() {
  find "$1" -type f -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {printf "%d", s+0}'
}
source_files() {
  find "$1" -type f 2>/dev/null | wc -l
}

# preflight ---------------------------------------------------------------
preflight() {
  log "== preflight =="
  # destination dirs are created by the copy step; only sources and the stack must exist
  for d in "$SRC_MEDIA" "$SRC_DOWNLOADS" "$STACK_DIR"; do
    [ -e "$d" ] || bad "missing path: $d"
  done
  [ -d "$SRC_MEDIA" ] || { log "abort: no source at $SRC_MEDIA"; exit 1; }
  mkdir -p "$DST_MEDIA" "$DST_DOWNLOADS" 2>/dev/null

  local src_fs dst_fs
  src_fs="$(df --output=source "$SRC_MEDIA" 2>/dev/null | tail -1)"
  dst_fs="$(df --output=source "$DST_MEDIA" 2>/dev/null | tail -1)"
  [ "$src_fs" = "$dst_fs" ] && bad "source and destination are the same filesystem ($src_fs)"

  # destination must be writable: the whole point is to land data on it
  if [ -w "$DST_MEDIA" ]; then
    ok "destination writable: $DST_MEDIA ($dst_fs)"
  else
    bad "destination not writable: $DST_MEDIA ($dst_fs)"
  fi

  # A source path that resolves onto / means the disk is NOT mounted and we are looking at
  # an empty leftover directory - copying that would "succeed" with zero files.
  local root_fs src_files
  root_fs="$(df --output=source / 2>/dev/null | tail -1)"
  [ "$src_fs" = "$root_fs" ] && bad "source is not on its own disk ($SRC_MEDIA is on $root_fs, the root fs) - disk likely unmounted"
  src_files="$(source_files "$SRC_MEDIA")"
  [ "$src_files" -gt 0 ] || bad "source has no files: $SRC_MEDIA"
  mountpoint -q "$(df --output=target "$DST_MEDIA" | tail -1)" || warn "destination is not its own mountpoint (nested on /)"
  [ -w "$SRC_MEDIA" ] || warn "source is read-only (fine for copying, no cleanup possible)"

  local bytes files avail need
  bytes="$(source_bytes "$SRC_MEDIA")"; files="$(source_files "$SRC_MEDIA")"
  avail="$(df --output=avail -B1 "$DST_MEDIA" 2>/dev/null | tail -1)"
  need=$(( bytes / 100 * (100 + MIN_FREE_PCT) ))
  log "source   $SRC_MEDIA"
  log "         $files files, $(( bytes / 1024 / 1024 )) MiB ($bytes bytes)"
  log "target   $DST_MEDIA"
  log "         $(( avail / 1024 / 1024 )) MiB free, $(( need / 1024 / 1024 )) MiB needed (+${MIN_FREE_PCT}%)"
  if [ "$avail" -lt "$need" ]; then
    bad "not enough free space: short by $(( (need - avail) / 1024 / 1024 )) MiB"
  else
    ok "free space is enough"
  fi

  # downloads are small but Sonarr imports from them, keep the pair honest
  local dbytes
  dbytes="$(source_bytes "$SRC_DOWNLOADS")"
  log "downloads $SRC_DOWNLOADS -> $DST_DOWNLOADS ($(( dbytes / 1024 / 1024 )) MiB)"

  # what the stack points at right now
  if [ -f "$STACK_DIR/.env" ]; then
    log "current  MEDIA_DIR=$(sed -n 's/^MEDIA_DIR=//p' "$STACK_DIR/.env" | head -1)"
    log "         DOWNLOAD_DIR=$(sed -n 's/^DOWNLOAD_DIR=//p' "$STACK_DIR/.env" | head -1)"
  else
    bad "no .env in $STACK_DIR"
  fi

  # apps store the container path, so a host-side mount change is enough - prove it
  if command -v sqlite3 >/dev/null; then
    local sdb="$STACK_DIR/sonarr/config/sonarr.db" root
    if [ -f "$sdb" ]; then
      root="$(sqlite3 "file:$sdb?immutable=1" 'select Path from RootFolders;' 2>/dev/null | head -1)"
      case "$root" in
        /animes*) ok "sonarr root folder is a container path ($root) - no DB rewrite needed" ;;
        "") warn "sonarr db unreadable at $sdb" ;;
        *) bad "sonarr root folder is not /animes ($root) - DB rewrite would be required" ;;
      esac
    fi
    local pdb
    pdb="$(find "$STACK_DIR/config/Library" -name 'com.plexapp.plugins.library.db' 2>/dev/null | head -1)"
    if [ -n "$pdb" ]; then
      root="$(sqlite3 "file:$pdb?immutable=1" 'select root_path from section_locations;' 2>/dev/null | head -1)"
      case "$root" in
        /animes*) ok "plex section path is a container path ($root) - no DB rewrite needed" ;;
        "") warn "plex db unreadable at $pdb" ;;
        *) bad "plex section path is not /animes ($root) - DB rewrite would be required" ;;
      esac
    fi
  else
    warn "sqlite3 not installed - skipped app path check"
  fi
  return 0
}

# copy --------------------------------------------------------------------
sync_tree() { # sync_tree <src> <dst>
  local src="$1" dst="$2" args=(-a --partial)
  mkdir -p "$dst" || return 1
  # progress lines are only useful on a terminal; logs get one summary line instead
  [ -t 1 ] && args+=(--info=progress2)
  rsync "${args[@]}" "$src"/ "$dst"/ || return 1
  ok "$(source_files "$dst") files, $(source_bytes "$dst") bytes now in $dst"
}

do_copy() {
  log "== copy =="
  sync_tree "$SRC_MEDIA" "$DST_MEDIA" || { bad "rsync failed for $SRC_MEDIA"; return 1; }
  sync_tree "$SRC_DOWNLOADS" "$DST_DOWNLOADS" || { bad "rsync failed for $SRC_DOWNLOADS"; return 1; }
  ok "copy finished"
}

# verify ------------------------------------------------------------------
verify_tree() { # verify_tree <src> <dst> <label>
  local src="$1" dst="$2" label="$3" drift sb db sf df
  local args=(-an --itemize-changes)
  [ "$CHECKSUM" = 1 ] && args+=(--checksum)
  drift="$(rsync "${args[@]}" "$src"/ "$dst"/ 2>&1)"
  if [ -n "$drift" ]; then
    bad "$label: rsync reports pending changes"
    printf '%s\n' "$drift" | head -10
    return 1
  fi
  sf="$(source_files "$src")"; sb="$(source_bytes "$src")"
  df_="$(source_files "$dst")"; db="$(source_bytes "$dst")"
  if [ "$sf" = "$df_" ] && [ "$sb" = "$db" ]; then
    ok "$label: $sf files / $sb bytes on both sides"
  else
    bad "$label: source $sf files/$sb bytes vs target $df_ files/$db bytes"
    return 1
  fi
}

do_verify() {
  log "== verify =="
  verify_tree "$SRC_MEDIA" "$DST_MEDIA" "media"
  verify_tree "$SRC_DOWNLOADS" "$DST_DOWNLOADS" "downloads"
}

# apply -------------------------------------------------------------------
# Two host-side levers: the bind sources in the compose file and the MEDIA_DIR /
# DOWNLOAD_DIR vars in .env. The prod copy still hardcodes the old HDD paths, so it
# gets the same parameterisation the repo already has - one value, one place.
do_apply() {
  log "== apply =="
  local env="$STACK_DIR/.env" cf="$STACK_DIR/docker-compose.yml" ts
  [ -f "$env" ] || { bad "no $env"; return 1; }
  [ -f "$cf" ] || { bad "no $cf"; return 1; }
  ts="$(date +%Y%m%d-%H%M%S)"
  cp -a "$env" "$env.bak-$ts" && cp -a "$cf" "$cf.bak-$ts" || { bad "cannot back up"; return 1; }

  # .env: rewrite in place, or append when the stack never had the vars
  if grep -q '^MEDIA_DIR=' "$env"; then
    sed -i "s#^MEDIA_DIR=.*#MEDIA_DIR=$DST_MEDIA#" "$env"
  else
    printf 'MEDIA_DIR=%s\n' "$DST_MEDIA" >> "$env"
  fi
  if grep -q '^DOWNLOAD_DIR=' "$env"; then
    sed -i "s#^DOWNLOAD_DIR=.*#DOWNLOAD_DIR=$DST_DOWNLOADS#" "$env"
  else
    printf 'DOWNLOAD_DIR=%s\n' "$DST_DOWNLOADS" >> "$env"
  fi
  ok "rewrote $env (backup: $env.bak-$ts)"

  # compose: replace the hardcoded HDD source paths with the vars, keep everything else
  sed -i \
    -e 's#- /mnt/hdd_storage/Video/Plex/Anime:/animes#- ${MEDIA_DIR}:/animes#g' \
    -e 's#- /mnt/hdd_storage/Video/Plex/Anime:/downloads#- ${MEDIA_DIR}:/downloads#g' \
    -e 's#- /mnt/hdd_storage/Downloads/torrents:/downloads#- ${DOWNLOAD_DIR}:/downloads#g' \
    "$cf"
  ok "parameterised $cf (backup: $cf.bak-$ts)"

  # prove the render: the resolved bind source must be the new target
  local rendered
  rendered="$( cd "$STACK_DIR" && docker compose config 2>/dev/null )"
  if [ -z "$rendered" ]; then
    warn "docker compose config returned nothing - check the stack manually"
  elif printf '%s' "$rendered" | grep -q "source: $DST_MEDIA"; then
    ok "compose renders /animes from $DST_MEDIA"
  else
    bad "compose render does not show $DST_MEDIA as /animes source"
    printf '%s' "$rendered" | grep -B2 -A2 'target: /animes' | head -12
  fi
  printf '%s' "$rendered" | grep -q "source: $DST_DOWNLOADS" \
    && ok "compose renders /downloads from $DST_DOWNLOADS" \
    || warn "compose render does not show $DST_DOWNLOADS as /downloads source"

  if [ "$RESTART" = 1 ]; then
    ( cd "$STACK_DIR" && docker compose down --remove-orphans && docker compose up -d ) \
      || { bad "docker compose recreate failed"; return 1; }
    ( cd "$STACK_DIR" && docker compose ps --format '{{.Name}} {{.Status}}' )
  else
    log "  RESTART=1 not set - containers still run with the old mount"
  fi
}

MODE=check
ALL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check)  MODE=check ;;
    --copy)   MODE=copy ;;
    --verify) MODE=verify ;;
    --apply)  MODE=apply ;;
    --all)    ALL=1 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--check|--copy|--verify|--apply|--all]" >&2; exit 2 ;;
  esac
  shift
done

if [ "$ALL" = 1 ]; then
  preflight; [ "$FAIL" = 0 ] || { log "abort: preflight failed"; exit 1; }
  do_copy && do_verify && do_apply
else
  case "$MODE" in
    check)  preflight ;;
    copy)   do_copy ;;
    verify) do_verify ;;
    apply)  do_apply ;;
  esac
fi

[ "$FAIL" = 0 ] && ok "done" || { log "finished with failures"; exit 1; }
