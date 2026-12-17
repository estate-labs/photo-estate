#!/usr/bin/env bash
# Append-only backup of Photo Estate from the Linux PC (/mnt/data/photo-estate) to the Mac mini's
# external 8 TB drive (/Volumes/estate), with automatic failover to an internal-SSD inbox when the
# external drive is unplugged.
#
# Modes:
#   1. External drive mounted on remote:
#        - Drains any previously spooled files from remote inbox -> external drive.
#        - Directly rsyncs new files (store/, iphone/, catalog-backups/) with --ignore-existing.
#        - Refreshes the manifest on remote and caches a copy locally.
#   2. External drive unplugged on remote:
#        - Computes the exact incremental delta against the last confirmed manifest (comm -23)
#          so ONLY new files (never the full 640 GB store) are spooled to remote ~/estate-backup-inbox/.
#        - Guards against filling the Mac mini's internal SSD (MIN_INBOX_FREE_GB, default 50 GB).
#        - Caps spooled catalog-backups/ in the inbox to the latest KEEP_INBOX_CATALOG_BACKUPS snapshots
#          (store/ and iphone/ are never pruned).
#        - When the drive is plugged back in, com.jflam.estate-backup-drain.plist (StartOnMount)
#          automatically drains ~/estate-backup-inbox/ -> /Volumes/estate/.
set -euo pipefail

SRC=${SRC:-/mnt/data/photo-estate}
DB=${DB:-$HOME/estate/estate.db}
# The backup computer's SSH name: REMOTE in the environment, or in this file (REMOTE=<name>). Empty: local test mode.
CONF=${BACKUP_CONF:-$HOME/.config/photo-estate/backup.env}
if [[ -z "${REMOTE+set}" && -f "$CONF" ]]; then
  REMOTE=$(sed -n 's/^REMOTE=//p' "$CONF" | tail -n 1)
  [[ -n "$REMOTE" ]] || unset REMOTE
fi
: "${REMOTE?name the backup computer: REMOTE=<ssh name> in $CONF}"
REMOTE_DRIVE=${REMOTE_DRIVE:-/Volumes/estate}
REMOTE_INBOX=${REMOTE_INBOX:-estate-backup-inbox}
REMOTE_DRAIN=${REMOTE_DRAIN:-'$HOME/.local/bin/drain-estate-inbox.sh'}
REMOTE_RSYNC=${REMOTE_RSYNC:-/opt/homebrew/bin/rsync}
LOCAL_MANIFEST=${LOCAL_MANIFEST:-$HOME/.local/state/estate-backup-manifest.txt}
PENDING_FILE=${PENDING_FILE:-$HOME/.local/state/estate-inbox-pending}
LOCK=${BACKUP_LOCK:-${TMPDIR:-/tmp}/photo-estate-backup-to-mini.lock}
CHECK_MOUNT=${CHECK_MOUNT:-1}
SKIP_DB_BACKUP=${SKIP_DB_BACKUP:-0}
MIN_INBOX_FREE_GB=${MIN_INBOX_FREE_GB:-50}
KEEP_INBOX_CATALOG_BACKUPS=${KEEP_INBOX_CATALOG_BACKUPS:-3}
DRAIN_ONLY=0
if [[ "${1:-}" == "--drain-only" ]]; then
  DRAIN_ONLY=1
fi
AREAS=(store iphone catalog-backups)

log() { printf '[%s] backup: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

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

TMP_WORK=$(mktemp -d "${TMPDIR:-/tmp}/photo-estate-backup-work.XXXXXX")
trap 'rm -rf "$LOCK" "$TMP_WORK"' EXIT

[[ -d "$SRC/store" ]] || { log "ERROR: source $SRC/store not found"; exit 1; }
mkdir -p "$(dirname "$LOCAL_MANIFEST")" "$(dirname "$PENDING_FILE")"

run_remote() {
  if [[ -n "$REMOTE" ]]; then
    ssh -o ConnectTimeout=10 -o BatchMode=yes "$REMOTE" "$@"
  else
    bash -c "$1"
  fi
}

rsync_dest() {
  local path="$1"
  if [[ -n "$REMOTE" ]]; then
    printf '%s:%s' "$REMOTE" "$path"
  else
    printf '%s' "$path"
  fi
}

RSYNC_EXTRA=()
if [[ -n "$REMOTE" ]]; then
  RSYNC_EXTRA+=(--rsync-path="$REMOTE_RSYNC")
fi

# 1. Take a fresh online SQLite backup unless one already ran in the last 6 hours.
if [[ "$DRAIN_ONLY" != "1" && "$SKIP_DB_BACKUP" != "1" && -f "$DB" ]]; then
  mkdir -p "$SRC/catalog-backups"
  recent=$(find "$SRC/catalog-backups" -maxdepth 1 -type f -name 'estate*' -mmin -360 | head -n 1 || true)
  if [[ -z "$recent" ]]; then
    ts=$(date +%Y%m%d-%H%M%S)
    bak="$SRC/catalog-backups/estate-${ts}.db"
    log "creating online catalog backup $bak"
    sqlite3 "$DB" ".backup $bak"
    qc=$(sqlite3 "$bak" "PRAGMA quick_check;")
    if [[ "$qc" != "ok" ]]; then
      rm -f "$bak"
      log "ERROR: catalog backup quick_check failed: $qc"
      exit 1
    fi
  fi
fi

# 2. Check whether the external backup drive is mounted on the remote.
remote_status=$(run_remote "
  export PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\$PATH\"
  if [[ '$CHECK_MOUNT' == '1' ]]; then
    mounted=0
    if mount | grep -Fq ' on $REMOTE_DRIVE ' && [[ -d '$REMOTE_DRIVE/store' ]]; then
      mounted=1
    fi
  else
    mounted=0
    if [[ -d '$REMOTE_DRIVE/store' ]]; then
      mounted=1
    fi
  fi
  inbox_path='$REMOTE_INBOX'
  case \"\$inbox_path\" in
    /*) ;;
    *) inbox_path=\"\$HOME/\$inbox_path\" ;;
  esac
  mkdir -p \"\$inbox_path\"
  free_kb=\$(df -Pk \"\$inbox_path\" | awk 'NR==2 {print \$4}')
  free_gb=\$((free_kb / 1024 / 1024))
  echo \"mounted=\$mounted free_gb=\$free_gb inbox=\$inbox_path\"
")
log "remote probe: $remote_status"

mounted=$(sed -n 's/.*mounted=\([0-9]*\).*/\1/p' <<< "$remote_status")
free_gb=$(sed -n 's/.*free_gb=\([0-9]*\).*/\1/p' <<< "$remote_status")
remote_inbox_abs=$(sed -n 's/.*inbox=\(.*\)/\1/p' <<< "$remote_status")

if [[ "$DRAIN_ONLY" == "1" ]]; then
  if [[ "$mounted" != "1" ]]; then
    log "drain-only: drive still not mounted at $REMOTE_DRIVE; waiting"
    exit 0
  fi
  log "drain-only: drive mounted at $REMOTE_DRIVE — draining inbox"
  run_remote "DRIVE='$REMOTE_DRIVE' INBOX='$remote_inbox_abs' CHECK_MOUNT='$CHECK_MOUNT' $REMOTE_DRAIN"
  if run_remote "test -f '$remote_inbox_abs/.manifest'"; then
    rsync -a ${RSYNC_EXTRA[@]+"${RSYNC_EXTRA[@]}"} "$(rsync_dest "$remote_inbox_abs/.manifest")" "$LOCAL_MANIFEST"
  fi
  rm -f "$PENDING_FILE"
  log "drain-only: inbox drained to $REMOTE_DRIVE"
  exit 0
fi

if [[ "$mounted" == "1" ]]; then
  log "drive mounted at $REMOTE_DRIVE — draining inbox and syncing directly"
  run_remote "DRIVE='$REMOTE_DRIVE' INBOX='$remote_inbox_abs' CHECK_MOUNT='$CHECK_MOUNT' $REMOTE_DRAIN"
  for area in "${AREAS[@]}"; do
    [[ -d "$SRC/$area" ]] || continue
    run_remote "mkdir -p '$REMOTE_DRIVE/$area'"
    rsync -a --ignore-existing ${RSYNC_EXTRA[@]+"${RSYNC_EXTRA[@]}"} --stats "$SRC/$area/" "$(rsync_dest "$REMOTE_DRIVE/$area/")"
  done
  run_remote "DRIVE='$REMOTE_DRIVE' INBOX='$remote_inbox_abs' CHECK_MOUNT='$CHECK_MOUNT' $REMOTE_DRAIN --manifest-only"
  rsync -a ${RSYNC_EXTRA[@]+"${RSYNC_EXTRA[@]}"} "$(rsync_dest "$remote_inbox_abs/.manifest")" "$LOCAL_MANIFEST"
  rm -f "$PENDING_FILE"
  n=$(wc -l < "$LOCAL_MANIFEST" | tr -d ' ')
  log "direct backup complete ($n files confirmed on $REMOTE_DRIVE)"
  exit 0
fi

# 3. External drive is unplugged — failover to incremental spool in remote inbox.
log "drive NOT mounted at $REMOTE_DRIVE — failing over to incremental inbox at $remote_inbox_abs"

# Pull remote manifest if we don't have one locally (or if remote has a newer one from a drain).
if run_remote "test -f '$remote_inbox_abs/.manifest'"; then
  rsync -au ${RSYNC_EXTRA[@]+"${RSYNC_EXTRA[@]}"} "$(rsync_dest "$remote_inbox_abs/.manifest")" "$LOCAL_MANIFEST" || true
fi

if [[ ! -s "$LOCAL_MANIFEST" ]]; then
  log "ERROR: no confirmed backup manifest ($LOCAL_MANIFEST) exists yet; refusing to spool entire library to SSD. Run once with $REMOTE_DRIVE mounted first."
  exit 1
fi

if [[ "${free_gb:-0}" -lt "$MIN_INBOX_FREE_GB" ]]; then
  log "ERROR: only ${free_gb} GB free on remote SSD (< ${MIN_INBOX_FREE_GB} GB guard); skipping spool"
  exit 1
fi

# Build sorted list of current local files and compute exact delta against confirmed drive manifest.
# For catalog-backups/, only consider the newest KEEP_INBOX_CATALOG_BACKUPS snapshots for inbox
# spooling so a multi-day unplugged stretch never re-uploads older DB snapshots only to prune them
# (direct sync copies all catalog-backups/ once the drive reconnects).
current_list="$TMP_WORK/current.txt"
delta_list="$TMP_WORK/delta.txt"
(
  cd "$SRC"
  for area in store iphone; do
    if [[ -d "$area" ]]; then
      find "$area" -type f
    fi
  done
  if [[ -d catalog-backups ]]; then
    while IFS= read -r name; do
      if [[ -f "catalog-backups/$name" ]]; then
        printf 'catalog-backups/%s\n' "$name"
      fi
    done < <(ls -1t catalog-backups 2>/dev/null | awk -v n="$KEEP_INBOX_CATALOG_BACKUPS" 'NR <= n')
  fi
) | sed 's|^\./||' | LC_ALL=C sort > "$current_list"

LC_ALL=C comm -23 "$current_list" "$LOCAL_MANIFEST" > "$delta_list"
delta_count=$(wc -l < "$delta_list" | tr -d ' ')

if [[ "$delta_count" -eq 0 ]]; then
  log "no new files since last confirmed backup; nothing to spool"
  exit 0
fi

log "spooling $delta_count incremental file(s) to $remote_inbox_abs"
rsync -a --ignore-existing ${RSYNC_EXTRA[@]+"${RSYNC_EXTRA[@]}"} --files-from="$delta_list" --stats "$SRC/" "$(rsync_dest "$remote_inbox_abs/")"

# Cap spooled catalog backups in the inbox so weeks unplugged never fill the SSD with daily DB snapshots
# (store/ and iphone/ originals are NEVER pruned).
run_remote "
  dir='$remote_inbox_abs/catalog-backups'
  if [[ -d \"\$dir\" ]]; then
    ls -1t \"\$dir\" 2>/dev/null | tail -n +$((KEEP_INBOX_CATALOG_BACKUPS + 1)) | while IFS= read -r old; do
      rm -f \"\$dir/\$old\"
    done
  fi
"

date -u '+%Y-%m-%dT%H:%M:%SZ' > "$PENDING_FILE"
log "SPOOLED $delta_count incremental file(s) to $remote_inbox_abs (will auto-drain when $REMOTE_DRIVE mounts)"
