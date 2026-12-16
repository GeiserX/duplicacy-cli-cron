#!/usr/bin/env sh
# shellcheck shell=busybox
set -eu
set -o pipefail

# Weekly exhaustive prune: scans ALL chunks and removes orphans not referenced by any snapshot.
# Regular daily prune only marks chunks as fossils; this actually reclaims space.
# Respects per-repo lockfiles from dual-executor.sh to avoid conflicts with daily backups.
# Stays non-exclusive on purpose: in practice it finds nothing to fossilize, so
# -exclusive would save nothing here and only add risk.
#
#   REPO_DIRS – where to look for repositories (a .duplicacy folder), as shell
#               globs (default "/local_shares/*/ /local_*/ /boot_usb/")
#   MAINT_LOCK – flock file shared with the daily prune and the monthly check
#               (default /tmp/duplicacy-maintenance.lock)

MACHINENAME="${HOST:-$(hostname)}"
SHOUTRRR_URL="${SHOUTRRR_URL:-}"
THREADS="${DUPLICACY_THREADS:-8}"
LOCK_WAIT_SECS="${LOCK_WAIT_SECS:-60}"
MAX_LOCK_WAIT="${MAX_LOCK_WAIT:-3600}"
REPO_DIRS="${REPO_DIRS:-/local_shares/*/ /local_*/ /boot_usb/}"
MAINT_LOCK="${MAINT_LOCK:-/tmp/duplicacy-maintenance.lock}"

notify() { [ -n "$SHOUTRRR_URL" ] && /usr/local/bin/shoutrrr send -u "$SHOUTRRR_URL" -m "$1" || true; }

# An exhaustive prune walks every chunk in the bucket, so it is exposed to the
# same dead-socket wedge that cost a Multimedia backup 20.5 h on 2026-10-18.
if [ -f /config/stall-guard.sh ]; then
  . /config/stall-guard.sh
elif [ -f /usr/local/share/duplicacy-cli-cron/stall-guard.sh ]; then
  . /usr/local/share/duplicacy-cli-cron/stall-guard.sh
else
  echo "WARNING: stall-guard.sh is missing; a wedged prune will not be killed"
  run_guarded() { shift; "$@"; }
  stop_guarded() { :; }
fi

# Wait for one snapshot ID's daily backup. The daily lockfiles are named after
# the snapshot ID (dual-executor.sh), not the storage.
wait_for_lock() {
  LOCKFILE="/tmp/duplicacy-$1.lock"
  WAITED=0
  while [ -f "$LOCKFILE" ] && [ "$WAITED" -lt "$MAX_LOCK_WAIT" ]; do
    LOCK_PID=$(cat "$LOCKFILE" 2>/dev/null || echo "")
    if [ -n "$LOCK_PID" ] && kill -0 "$LOCK_PID" 2>/dev/null; then
      echo "Waiting for $1 backup (PID $LOCK_PID) to finish..."
      sleep "$LOCK_WAIT_SECS"
      WAITED=$((WAITED + LOCK_WAIT_SECS))
    else
      rm -f "$LOCKFILE"
      break
    fi
  done
  if [ "$WAITED" -ge "$MAX_LOCK_WAIT" ]; then
    echo "WARNING: Timed out waiting for $1 lock after ${MAX_LOCK_WAIT}s, skipping."
    return 1
  fi
  return 0
}

# First value of a "key": "value" pair in a preferences file, or nothing.
# Never fails: a half-initialised repository must not stop the whole run.
pref_value() {
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$2" 2>/dev/null | head -1 || true
}

# Ctrl-C has to reach the guarded duplicacy child; see stop_guarded.
trap 'stop_guarded; exit 130' INT TERM

# Never beside an exclusive daily prune or the monthly check: wait for the
# box's maintenance lock (see MAINT_LOCK in dual-executor.sh).
exec 9>>"$MAINT_LOCK"
if ! flock -n 9; then
  echo "Waiting for the maintenance lock $MAINT_LOCK..."
  flock 9
fi

RESULTS=""

# One "storage|snapshot id|dir" line per repo. Several IDs can share one
# storage (for example three apps all writing to storage "appdata"), so each
# storage is pruned once, after waiting for every ID in it.
REPOS=""
for REPO_DIR in $REPO_DIRS; do
  REPO_DIR="${REPO_DIR%/}/"
  [ -d "${REPO_DIR}.duplicacy" ] || continue
  PREFS="${REPO_DIR}.duplicacy/preferences"
  # Read storage name, backend URL and snapshot ID from preferences (authoritative -- directory basename may differ)
  STORAGENAME=$(pref_value name "$PREFS")
  STORAGEURL=$(pref_value storage "$PREFS")
  SNAPID=$(pref_value id "$PREFS")
  if [ -z "$STORAGENAME" ]; then
    echo "WARNING: ${PREFS} is missing or names no storage; skipping ${REPO_DIR}"
    RESULTS="${RESULTS}\n⚠️ ${REPO_DIR}: skipped (no storage in .duplicacy/preferences)"
    continue
  fi
  case "$REPOS" in
    *"|${REPO_DIR}
"*) continue ;;  # the same folder matched by two globs
  esac
  REPOS="${REPOS}${STORAGENAME}|${STORAGEURL}|${SNAPID:-$STORAGENAME}|${REPO_DIR}
"
done

while IFS='|' read -r STORAGENAME STORAGEURL; do
  [ -n "$STORAGENAME" ] || continue
  REPO_DIR=$(printf '%s' "$REPOS" | awk -F'|' -v s="$STORAGENAME" -v u="$STORAGEURL" '$1 == s && $2 == u {print $4; exit}')
  LOCKS_OK=1
  for SNAPID in $(printf '%s' "$REPOS" | awk -F'|' -v s="$STORAGENAME" -v u="$STORAGEURL" '$1 == s && $2 == u {print $3}'); do
    wait_for_lock "$SNAPID" || { LOCKS_OK=0; break; }
  done
  if [ "$LOCKS_OK" -ne 1 ]; then
    RESULTS="${RESULTS}\n⏭️ ${STORAGENAME}: skipped (lock timeout on ${SNAPID})"
    continue
  fi

  if ! cd "$REPO_DIR" 2>/dev/null; then
    RESULTS="${RESULTS}\n🚨 ${STORAGENAME}: exhaustive prune FAILED (cannot enter ${REPO_DIR})"
    continue
  fi
  echo "=== Exhaustive prune: ${STORAGENAME} ==="
  if run_guarded "${STORAGENAME} exhaustive prune" \
       duplicacy prune -storage "$STORAGENAME" -exhaustive -threads "$THREADS" 2>&1; then
    RESULTS="${RESULTS}\n✅ ${STORAGENAME}: exhaustive prune OK"
  else
    RESULTS="${RESULTS}\n🚨 ${STORAGENAME}: exhaustive prune FAILED"
  fi
done <<EOF
$(printf '%s' "$REPOS" | awk -F'|' 'NF >= 4 && !seen[$1 "|" $2]++ {print $1 "|" $2}')
EOF

flock -u 9 2>/dev/null || true

# A report with no repository in it means the mounts or REPO_DIRS are wrong,
# not that there was nothing to do. Say so instead of sending an empty list.
[ -n "$RESULTS" ] || RESULTS="\n⚠️ no repositories found in ${REPO_DIRS}"

MSG="🔧 *${MACHINENAME}* — _Weekly Exhaustive Prune_
---------------------------------------------
$(printf "%b" "$RESULTS")"
echo "$MSG"
notify "$MSG"
