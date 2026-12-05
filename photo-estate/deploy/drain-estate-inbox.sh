#!/usr/bin/env bash
# Drain spooled backup files from the Mac mini's internal SSD inbox onto the external 8 TB drive
# once it is mounted, and refresh the manifest of files confirmed on the external drive.
#
# Installed on johns-mac-mini as ~/.local/bin/drain-estate-inbox.sh and triggered automatically by
# LaunchAgent com.jflam.estate-backup-drain.plist (StartOnMount = true) whenever a volume mounts,
# and also invoked by home-compute's backup-to-mini.sh before each direct sync.
#
# Safety properties:
#   - Verifies DRIVE is an actual mount point (not a stale directory under /Volumes) and has store/.
#   - Append-only (--ignore-existing, never --delete): existing files on the backup drive are never overwritten.
#   - --remove-source-files deletes a file from INBOX only after rsync confirms it was written to DRIVE.
#   - Atomic lockdir prevents overlapping runs (StartOnMount + SSH trigger).
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

DRIVE=${DRIVE:-/Volumes/estate}
INBOX=${INBOX:-$HOME/estate-backup-inbox}
MANIFEST=${MANIFEST:-$INBOX/.manifest}
LOCK=${DRAIN_LOCK:-${TMPDIR:-/tmp}/photo-estate-drain.lock}
CHECK_MOUNT=${CHECK_MOUNT:-1}
AREAS=(store iphone catalog-backups)

log() { printf '[%s] drain: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

is_mounted() {
  if [[ "$CHECK_MOUNT" != "1" ]]; then
    [[ -d "$DRIVE/store" ]]
    return
  fi
  mount | grep -Fq " on $DRIVE " && [[ -d "$DRIVE/store" ]]
}

if ! is_mounted; then
  exit 0
fi

if ! ls "$DRIVE/store" >/dev/null 2>&1; then
  log "cannot read $DRIVE/store (macOS Removable Volumes permission required for LaunchAgent; home-compute SSH drain timer will handle it)"
  exit 0
fi

acquire_lock() {
  if mkdir "$LOCK" 2>/dev/null; then
    echo $$ > "$LOCK/pid"
    return 0
  fi
  local old_pid
  old_pid=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [[ -n "$old_pid" ]] && ! kill -0 "$old_pid" 2>/dev/null; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null && echo $$ > "$LOCK/pid" && return 0
  fi
  return 1
}

if ! acquire_lock; then
  log "already running (lock $LOCK); exiting"
  exit 0
fi
trap 'rm -rf "$LOCK"' EXIT

mkdir -p "$INBOX"

moved_any=0
if [[ "${1:-}" != "--manifest-only" ]]; then
  for area in "${AREAS[@]}"; do
    src="$INBOX/$area"
    [[ -d "$src" ]] || continue
    count=$(find "$src" -type f | wc -l | tr -d ' ')
    if [[ "$count" -gt 0 ]]; then
      log "draining $count file(s) from $src -> $DRIVE/$area"
      mkdir -p "$DRIVE/$area"
      rsync -a --ignore-existing --remove-source-files "$src/" "$DRIVE/$area/"
      # If an identical file already existed on DRIVE, --ignore-existing skips it without removing the
      # source copy; remove inbox files that now exist on DRIVE with the exact same byte size.
      while IFS= read -r -d '' f; do
        rel="${f#"$src/"}"
        dst="$DRIVE/$area/$rel"
        if [[ -f "$dst" ]]; then
          s1=$(wc -c < "$f" | tr -d ' ')
          s2=$(wc -c < "$dst" | tr -d ' ')
          if [[ "$s1" == "$s2" ]]; then
            rm -f "$f"
          fi
        fi
      done < <(find "$src" -type f -print0)
      find "$src" -mindepth 1 -type d -empty -delete 2>/dev/null || true
      moved_any=1
    fi
  done
fi

refresh_manifest() {
  local tmp="${MANIFEST}.tmp.$$"
  (
    cd "$DRIVE"
    for area in "${AREAS[@]}"; do
      if [[ -d "$area" ]]; then
        find "$area" -type f
      fi
    done
  ) | sed 's|^\./||' | LC_ALL=C sort > "$tmp"
  mv "$tmp" "$MANIFEST"
}

if [[ "$moved_any" -eq 1 || "${1:-}" == "--manifest-only" || ! -f "$MANIFEST" ]]; then
  refresh_manifest
  n=$(wc -l < "$MANIFEST" | tr -d ' ')
  log "manifest updated: $n files confirmed on $DRIVE"
fi
