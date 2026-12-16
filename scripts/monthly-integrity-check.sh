#!/usr/bin/env sh
# shellcheck shell=busybox
set -eu
set -o pipefail

# Monthly integrity check: verify all backup chunks exist and are valid.
#
#   REPO_DIRS  – where to look for repositories (a .duplicacy folder), as shell
#                globs (default "/local_shares/*/ /local_*/ /boot_usb/")
#   MAINT_LOCK – flock file shared with the daily and weekly prunes
#                (default /tmp/duplicacy-maintenance.lock)

MACHINENAME="${HOST:-$(hostname)}"
SHOUTRRR_URL="${SHOUTRRR_URL:-}"
THREADS="${DUPLICACY_THREADS:-4}"
REPO_DIRS="${REPO_DIRS:-/local_shares/*/ /local_*/ /boot_usb/}"
MAINT_LOCK="${MAINT_LOCK:-/tmp/duplicacy-maintenance.lock}"

notify() { [ -n "$SHOUTRRR_URL" ] && /usr/local/bin/shoutrrr send -u "$SHOUTRRR_URL" -m "$1" || true; }

# A check downloads and verifies every chunk, so it is exposed to the same
# dead-socket wedge that cost a Multimedia backup 20.5 h on 2026-10-18.
if [ -f /config/stall-guard.sh ]; then
  . /config/stall-guard.sh
elif [ -f /usr/local/share/duplicacy-cli-cron/stall-guard.sh ]; then
  . /usr/local/share/duplicacy-cli-cron/stall-guard.sh
else
  echo "WARNING: stall-guard.sh is missing; a wedged check will not be killed"
  run_guarded() { shift; "$@"; }
  stop_guarded() { :; }
fi

# First value of a "key": "value" pair in a preferences file, or nothing.
# Never fails: a half-initialised repository must not stop the whole run.
pref_value() {
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$2" 2>/dev/null | head -1 || true
}

# Ctrl-C has to reach the guarded duplicacy child; see stop_guarded.
trap 'stop_guarded; exit 130' INT TERM

# A prune deletes chunks before it deletes the revisions that used them, so a
# check running beside an exclusive prune reports missing chunks that are not a
# real fault. Wait for the box's maintenance lock (MAINT_LOCK in
# dual-executor.sh); while this check holds it, daily prunes run non-exclusive.
exec 9>>"$MAINT_LOCK"
if ! flock -n 9; then
  echo "Waiting for the maintenance lock $MAINT_LOCK..."
  flock 9
fi

RESULTS=""
SEEN=""

for REPO_DIR in $REPO_DIRS; do
  REPO_DIR="${REPO_DIR%/}/"
  [ -d "${REPO_DIR}.duplicacy" ] || continue
  case "$SEEN" in *"|${REPO_DIR}|"*) continue ;; esac  # matched by two globs
  SEEN="${SEEN}|${REPO_DIR}|"

  # Read storage name from preferences (authoritative -- directory basename may differ)
  PREFS="${REPO_DIR}.duplicacy/preferences"
  STORAGENAME=$(pref_value name "$PREFS")
  if [ -z "$STORAGENAME" ]; then
    echo "WARNING: ${PREFS} is missing or names no storage; skipping ${REPO_DIR}"
    RESULTS="${RESULTS}\n⚠️ ${REPO_DIR}: skipped (no storage in .duplicacy/preferences)"
    continue
  fi
  if ! cd "$REPO_DIR" 2>/dev/null; then
    RESULTS="${RESULTS}\n🚨 ${STORAGENAME}: check FAILED (cannot enter ${REPO_DIR})"
    continue
  fi
  echo "=== Check: ${STORAGENAME} ==="
  if run_guarded "${STORAGENAME} check" \
       duplicacy check -storage "$STORAGENAME" -threads "$THREADS" 2>&1; then
    RESULTS="${RESULTS}\n✅ ${STORAGENAME}: check OK"
  else
    RESULTS="${RESULTS}\n🚨 ${STORAGENAME}: check FAILED"
  fi
done

flock -u 9 2>/dev/null || true

# A report with no repository in it means the mounts or REPO_DIRS are wrong.
[ -n "$RESULTS" ] || RESULTS="\n⚠️ no repositories found in ${REPO_DIRS}"

# Garage scrubs its own blocks on its own schedule (see `garage worker get` on a node). The trigger that
# used to live here needed an admin token this container never had; its failure aborted the
# script under set -e before the report was sent, every month (fleet audit 2026-09-02, wt-11).
MSG="🔍 *${MACHINENAME}* — _Monthly Integrity Check_
---------------------------------------------
$(printf "%b" "$RESULTS")"
echo "$MSG"
notify "$MSG"
