#!/usr/bin/env sh
# shellcheck shell=busybox
# Sourced by the daily wrappers and run by the image's BusyBox sh (there is no
# bash in the image), so it must stay POSIX sh plus the ash extras (pipefail).
set -eu
set -o pipefail

# ───────── Backup Executor ───────────────────────────────────────────────────
# Sourced by daily cron wrapper scripts. Each wrapper sets:
#   REPO_DIR          – container path to back up (e.g. /local_shares/appdata)
#   STORAGENAME       – Duplicacy storage name   (e.g. appdata)
#   SNAPSHOTID        – snapshot identifier       (e.g. appdata)
#   THREADS_OVERRIDE  – (optional) per-repo thread count
#
# Environment (set in docker-compose):
#   HOST              – machine name for notifications
#   DUPLICACY_THREADS – default thread count
#   SHOUTRRR_URL      – Telegram notification URL
#   BACKUP_ATTEMPTS   – backup tries before giving up (default 2)
#   BACKUP_RETRY_DELAY– seconds to wait between tries (default 120)
#   HASH_DAY          – day-of-week (1-7) to run with -hash; "*" = every run,
#                       "0" = never (default 7 = Sunday)
#   STALL_MINUTES     – minutes of no progress before a wedged backup is killed
#                       (default 20, 0 = off; see stall-guard.sh)
#   MAX_RUNTIME_HOURS – age after which a still-running previous run is killed
#                       by the next one (default 71)
#   PRUNE_KEEP        – retention passed to the daily prune
#                       (default "-keep 0:180 -keep 30:90 -keep 7:30 -keep 1:7")
#   PRUNE_EXCLUSIVE   – 1 = run the daily prune with -exclusive when it is safe
#                       (see prune_guard); 0 = never (default)
#   MAINT_LOCK        – flock file shared with the weekly prune and the monthly
#                       check (default /tmp/duplicacy-maintenance.lock)
#
# Garage S3 replication factor 2 handles redundancy across cluster nodes.
# No secondary Duplicacy backup needed — single backup, two-copy replication.
# ─────────────────────────────────────────────────────────────────────────────

MACHINENAME="${HOST:-$(hostname)}"
SHOUTRRR_URL="${SHOUTRRR_URL:-}"
THREADS="${THREADS_OVERRIDE:-${DUPLICACY_THREADS:-4}}"
MAX_RUNTIME_HOURS="${MAX_RUNTIME_HOURS:-71}"
BACKUP_ATTEMPTS="${BACKUP_ATTEMPTS:-2}"
BACKUP_RETRY_DELAY="${BACKUP_RETRY_DELAY:-120}"
HASH_DAY="${HASH_DAY:-7}"
PRUNE_KEEP="${PRUNE_KEEP:--keep 0:180 -keep 30:90 -keep 7:30 -keep 1:7}"
PRUNE_EXCLUSIVE="${PRUNE_EXCLUSIVE:-0}"
MAINT_LOCK="${MAINT_LOCK:-/tmp/duplicacy-maintenance.lock}"

# The wrapper must say what to back up. Without this, set -u stops the run on
# the first use with a bare "parameter not set" and no notification.
for _var in REPO_DIR STORAGENAME SNAPSHOTID; do
  eval "_val=\${${_var}:-}"
  [ -n "$_val" ] || { echo "dual-executor: the wrapper must set ${_var}" >&2; exit 2; }
done

# Reject invalid settings up front: a non-numeric BACKUP_ATTEMPTS would make the
# retry loop's comparison fail every time and spin until killed externally.
case "$BACKUP_ATTEMPTS" in
  ''|*[!0-9]*) echo "BACKUP_ATTEMPTS must be a positive integer" >&2; exit 2 ;;
esac
[ "$BACKUP_ATTEMPTS" -ge 1 ] || { echo "BACKUP_ATTEMPTS must be at least 1" >&2; exit 2; }

case "$BACKUP_RETRY_DELAY" in
  ''|*[!0-9]*) echo "BACKUP_RETRY_DELAY must be a non-negative integer" >&2; exit 2 ;;
esac

case "$HASH_DAY" in
  0|1|2|3|4|5|6|7|\*) ;;
  *) echo "HASH_DAY must be 0, 1-7, or *" >&2; exit 2 ;;
esac

# THREADS goes straight onto the duplicacy command line, and MAX_RUNTIME_HOURS
# into shell arithmetic; anything but a number would break both in odd ways.
case "$THREADS" in
  ''|*[!0-9]*|0) echo "THREADS_OVERRIDE / DUPLICACY_THREADS must be a positive integer" >&2; exit 2 ;;
esac
case "$MAX_RUNTIME_HOURS" in
  ''|*[!0-9]*|0) echo "MAX_RUNTIME_HOURS must be a positive integer" >&2; exit 2 ;;
esac
case "$PRUNE_EXCLUSIVE" in
  0|1) ;;
  *) echo "PRUNE_EXCLUSIVE must be 0 or 1" >&2; exit 2 ;;
esac

# PRUNE_KEEP is split into words on purpose, so only "-keep n:m" pairs may pass:
# anything else (-exclusive, -delete-only, a glob) must never reach prune.
_keep_ok=1
case "$PRUNE_KEEP" in
  *[!kep0-9:\ -]*|'') _keep_ok=0 ;;
esac
if [ "$_keep_ok" -eq 1 ]; then
  _want=flag
  _keep_count=0
  for _tok in $PRUNE_KEEP; do
    if [ "$_want" = flag ]; then
      [ "$_tok" = "-keep" ] || { _keep_ok=0; break; }
      _want=value
    else
      case "$_tok" in
        *[!0-9:]*|*:*:*) _keep_ok=0; break ;;
        [0-9]*:[0-9]*) _keep_count=$((_keep_count + 1)) ;;
        *) _keep_ok=0; break ;;
      esac
      _want=flag
    fi
  done
  [ "$_want" = flag ] && [ "$_keep_count" -ge 1 ] || _keep_ok=0
fi
[ "$_keep_ok" -eq 1 ] || { echo "PRUNE_KEEP must be one or more '-keep <n>:<m>' pairs" >&2; exit 2; }

LOCKFILE="/tmp/duplicacy-${SNAPSHOTID}.lock"

# Kills a backup that has stopped making progress, so the retry loop below can
# resume it. A copy in /config wins, so a deployed version can be pinned there;
# otherwise the copy shipped in the image is used.
if [ -f /config/stall-guard.sh ]; then
  . /config/stall-guard.sh
elif [ -f /usr/local/share/duplicacy-cli-cron/stall-guard.sh ]; then
  . /usr/local/share/duplicacy-cli-cron/stall-guard.sh
else
  echo "WARNING: stall-guard.sh is missing; a wedged backup will not be killed"
  run_guarded() { shift; "$@"; }
  stop_guarded() { :; }
fi

# ───────── helpers ───────────────────────────────────────────────────────────

# Send one Telegram line through Shoutrrr. Never fails the run: a notification
# that cannot be delivered must not abort a backup that worked.
notify() { [ -n "$SHOUTRRR_URL" ] && /usr/local/bin/shoutrrr send -u "$SHOUTRRR_URL" -m "$1" || true; }

# Drop this repository's lockfile. Idempotent, so it is safe on every exit path.
cleanup() { rm -f "$LOCKFILE"; }

# Stop a previous run that holds the lock. TERM first, so its own trap stops the
# duplicacy child and waits for it (stop_guarded allows 30 s); SIGKILL only if
# it is still there after that. Killing the wrapper early would orphan its
# duplicacy child, which would then run beside the new backup.
#   KILL_GRACE_SECONDS – seconds to wait after TERM (default 60)
stop_previous() {
  kill "$1" 2>/dev/null || true
  _sp_i=0
  while kill -0 "$1" 2>/dev/null && [ "$_sp_i" -lt "${KILL_GRACE_SECONDS:-60}" ]; do
    sleep 1
    _sp_i=$((_sp_i + 1))
  done
  kill -9 "$1" 2>/dev/null || true
}

# Decide whether the daily prune may run with -exclusive (PRUNE_EXCLUSIVE=1).
# An exclusive prune deletes unreferenced chunks at once, with no fossil step,
# so a backup or check running beside it on the same storage could lose chunks
# it is using. Exclusive only when this run holds the maintenance lock AND no
# other duplicacy process exists in the container (hand runs included).
# Otherwise the prune runs non-exclusive and says why.
# Needs fd 9 open on $MAINT_LOCK. Sets PRUNE_EXCL ("-exclusive" or "") and
# PRUNE_WHY, and keeps the lock only when PRUNE_EXCL is set. A run started
# after this check is not seen. Other machines writing to the same storage are
# never seen: only set PRUNE_EXCLUSIVE=1 when this container is the storage's
# only writer.
prune_guard() {
  PRUNE_EXCL=""
  if ! flock -n 9; then
    PRUNE_WHY="maintenance lock ${MAINT_LOCK} is held by the weekly prune or the monthly check"
    return 0
  fi
  _pg_pids=$(pgrep -x duplicacy | tr '\n' ' ' || true)
  if [ -n "$_pg_pids" ]; then
    flock -u 9
    PRUNE_WHY="another duplicacy process is running (PID ${_pg_pids% })"
    return 0
  fi
  PRUNE_EXCL="-exclusive"
  PRUNE_WHY="maintenance lock taken, no other duplicacy process"
}

# ───────── lock check ────────────────────────────────────────────────────────
# Prevents duplicate runs. If a previous backup is still running:
#   - Within MAX_RUNTIME_HOURS: skip with notification
#   - Exceeds MAX_RUNTIME_HOURS: kill the stuck process and start fresh

if [ -f "$LOCKFILE" ]; then
  LOCK_PID=$(cat "$LOCKFILE" 2>/dev/null || echo "")
  if [ -n "$LOCK_PID" ] && kill -0 "$LOCK_PID" 2>/dev/null; then
    LOCK_AGE=$(( $(date +%s) - $(stat -c %Y "$LOCKFILE" 2>/dev/null || echo "0") ))
    if [ "$LOCK_AGE" -ge $(( MAX_RUNTIME_HOURS * 3600 )) ]; then
      stop_previous "$LOCK_PID"
      rm -f "$LOCKFILE"
      notify "⚠️ *${MACHINENAME}* — _${SNAPSHOTID}_
Killed after ${MAX_RUNTIME_HOURS}h timeout (PID: $LOCK_PID)"
    else
      notify "⏭️ *${MACHINENAME}* — _${SNAPSHOTID}_
Skipped — previous run still in progress (PID: $LOCK_PID)"; exit 0
    fi
  else rm -f "$LOCKFILE"; fi
fi

echo $$ > "$LOCKFILE"
# INT and TERM must EXIT, not just clean up. A trap handler that returns hands
# control back to the line that was interrupted: the retry loop below would see
# the killed attempt as a normal failure and start another one, except the
# lockfile is already gone, so the next cron run would start a second executor
# against the same repository. Exiting here makes the EXIT trap remove the
# lockfile exactly once, on the way out.
trap cleanup EXIT
trap 'stop_guarded; exit 130' INT
trap 'stop_guarded; exit 143' TERM

# ───────── backup ────────────────────────────────────────────────────────────
echo "--- Backup -> Primary ($STORAGENAME) ---"
# Explicit, machine-readable label contract for duplicacy-exporter (parsed by
# RE_META_LINE). Makes snapshot_id/machine deterministic instead of relying on
# section-header/notification heuristics. storage_target is still derived from
# the "Storage set to" line the duplicacy backup emits below.
echo "DUPLICACY_META snapshot_id=$SNAPSHOTID machine=$MACHINENAME"

# A source that is not there (an unmounted share, a typo in REPO_DIR) used to
# stop the run under set -e with no notification at all: the backup silently
# never happened. Say so, the same way a failed backup does.
if ! cd "$REPO_DIR" 2>/dev/null; then
  echo "Backup failed: cannot enter ${REPO_DIR} (not mounted or missing)"
  MSG="🔴 *${MACHINENAME}* — _${SNAPSHOTID}_
❌ Backup not started: ${REPO_DIR} is missing or not mounted"
  echo "$MSG"; notify "$MSG"
  exit 1
fi
# -hash makes Duplicacy re-read and re-hash EVERY file instead of using
# size+mtime to detect changes. It is thorough but expensive: it turns each run
# into a full read of the repository, which lengthens runtimes and widens the
# window in which a transient storage error can abort the backup. Run it weekly
# (Sunday by default) and use normal change detection the rest of the week.
HASHFLAG=""
if [ "$HASH_DAY" = "*" ] || { [ "$HASH_DAY" != "0" ] && [ "$HASH_DAY" = "$(date +%u)" ]; }; then
  HASHFLAG="-hash"
fi

# A transient storage error (e.g. an S3 chunk upload reset mid-PUT) leaves an
# incomplete snapshot. Duplicacy resumes from it, so a second attempt continues
# where the first stopped rather than restarting from zero. The same resume is
# what makes the stall guard's kill cheap: a wedged attempt costs the minutes it
# sat idle, not the hours of work already uploaded.
B1=0
ATTEMPT=1
while : ; do
  B1=0
  # HASHFLAG is empty or "-hash"; unquoted so an empty one adds no argument.
  # shellcheck disable=SC2086
  run_guarded "${SNAPSHOTID} backup" \
    duplicacy backup -storage "$STORAGENAME" -stats $HASHFLAG -threads "$THREADS" 2>&1 || B1=$?
  if [ "$B1" -eq 0 ]; then break; fi
  if [ "$ATTEMPT" -ge "$BACKUP_ATTEMPTS" ]; then break; fi
  echo "Backup attempt ${ATTEMPT}/${BACKUP_ATTEMPTS} failed (exit ${B1}); retrying in ${BACKUP_RETRY_DELAY}s"
  ATTEMPT=$((ATTEMPT + 1))
  sleep "$BACKUP_RETRY_DELAY"
done
if [ "$B1" -eq 0 ] && [ "$ATTEMPT" -gt 1 ]; then
  echo "Backup succeeded on attempt ${ATTEMPT}/${BACKUP_ATTEMPTS}"
elif [ "$B1" -ne 0 ]; then
  echo "Backup failed after ${ATTEMPT} attempt(s) (exit ${B1})"
fi

B1M=$( [ "$B1" -eq 0 ] && echo "✅" || echo "❌" )

# ───────── prune ─────────────────────────────────────────────────────────────
# Skip on Saturdays — the weekly exhaustive prune handles it
# Only prune if backup succeeded to avoid deleting snapshots after a failed backup
if [ "$B1" -ne 0 ]; then
  PM="⏭️ Prune skipped (backup failed)"
elif [ "$(date +%u)" = "6" ]; then
  PM="⏭️ Prune skipped (Saturday)"
else
  SNAP_COUNT=$(duplicacy list -storage "$STORAGENAME" 2>&1 | grep -c "^Snapshot" || true)
  if [ "$SNAP_COUNT" -lt 2 ]; then
    PM="⏭️ Prune skipped (only ${SNAP_COUNT} snapshot(s))"
  else
    echo "--- Prune Primary ---"
    PRUNE_EXCL=""
    if [ "$PRUNE_EXCLUSIVE" = "1" ]; then
      exec 9>>"$MAINT_LOCK"
      prune_guard
      if [ -n "$PRUNE_EXCL" ]; then
        echo "Prune mode: exclusive (${PRUNE_WHY})"
      else
        echo "Prune mode: non-exclusive fallback (${PRUNE_WHY})"
      fi
    fi
    # Guarded too: a prune that wedges on a dead socket holds this repo's
    # lockfile, which makes the next day's backup skip itself rather than run.
    # PRUNE_KEEP was checked above to hold only "-keep n:m" pairs, and
    # PRUNE_EXCL is empty or "-exclusive"; both are split on purpose.
    PRC=0
    # shellcheck disable=SC2086
    run_guarded "${SNAPSHOTID} prune" \
      duplicacy prune -storage "$STORAGENAME" $PRUNE_KEEP $PRUNE_EXCL 2>&1 || PRC=$?
    if [ "$PRUNE_EXCLUSIVE" = "1" ]; then
      # Unlock explicitly: the stall guard's background children inherited fd 9.
      flock -u 9 2>/dev/null || true
      exec 9>&-
    fi
    if [ "$PRC" -eq 0 ]; then
      PM="🔄 Pruned${PRUNE_EXCL:+ (exclusive)}"
    else
      PM="🚨 Prune failed (exit ${PRC}${PRUNE_EXCL:+, exclusive})"
    fi
  fi
fi

# ───────── notification ──────────────────────────────────────────────────────
ICON=$( [ "$B1" -eq 0 ] && echo "🟢" || echo "🔴" )
MSG="${ICON} *${MACHINENAME}* — _${SNAPSHOTID}_
${B1M} ${PM}"
echo "$MSG"; notify "$MSG"
