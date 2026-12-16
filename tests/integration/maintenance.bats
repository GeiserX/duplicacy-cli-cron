#!/usr/bin/env bats
# The real weekly exhaustive prune and monthly integrity check.

load helpers

setup() {
  reset_world
  export LOCK_WAIT_SECS=1 MAX_LOCK_WAIT=2
}

@test "weekly: every storage is pruned once, boot included" {
  make_repo /local_shares/appdata appdata
  make_repo /local_shares/Multimedia Multimedia
  make_repo /boot_usb boot
  run sh "$SRC/scripts/exhaustive-prune.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^prune -storage appdata -exhaustive' "$STUB/calls")" -eq 1 ]
  [ "$(grep -c '^prune -storage Multimedia -exhaustive' "$STUB/calls")" -eq 1 ]
  [ "$(grep -c '^prune -storage boot -exhaustive' "$STUB/calls")" -eq 1 ]
  grep -q '✅ boot: exhaustive prune OK' "$STUB/notify"
}

@test "weekly: waits on the snapshot ID's lock, not the storage name's" {
  # Two snapshot IDs share storage appdata. The daily lockfile is named after
  # the snapshot ID, so a grampsweb backup in flight must hold the prune back.
  make_repo /local_shares/appdata appdata appdata
  make_repo /local_shares/grampsweb appdata grampsweb
  sleep 60 & holder=$!
  echo "$holder" > /tmp/duplicacy-grampsweb.lock
  run sh "$SRC/scripts/exhaustive-prune.sh"
  kill "$holder"
  ! grep -q '^prune' "$STUB/calls"
  grep -q 'appdata: skipped (lock timeout on grampsweb)' "$STUB/notify"
}

@test "weekly: a half-initialised repo is reported and the rest still run" {
  mkdir -p /local_shares/broken/.duplicacy
  make_repo /local_shares/appdata appdata
  run sh "$SRC/scripts/exhaustive-prune.sh"
  [ "$status" -eq 0 ]
  grep -q '^prune -storage appdata -exhaustive' "$STUB/calls"
  grep -q '/local_shares/broken/: skipped (no storage' "$STUB/notify"
}

@test "weekly: a failed prune is reported" {
  make_repo /local_shares/appdata appdata
  echo 1 > "$STUB/prune_rc"
  run sh "$SRC/scripts/exhaustive-prune.sh"
  grep -q '🚨 appdata: exhaustive prune FAILED' "$STUB/notify"
}

@test "weekly: no repositories is said out loud" {
  run sh "$SRC/scripts/exhaustive-prune.sh"
  [ "$status" -eq 0 ]
  grep -q 'no repositories found' "$STUB/notify"
}

@test "weekly: REPO_DIRS points discovery elsewhere" {
  make_repo /local_shares/appdata appdata
  make_repo /data/photos photos
  REPO_DIRS="/data/*/" run sh "$SRC/scripts/exhaustive-prune.sh"
  rm -rf /data
  grep -q '^prune -storage photos' "$STUB/calls"
  ! grep -q '^prune -storage appdata' "$STUB/calls"
}

@test "weekly: waits for the maintenance lock" {
  make_repo /local_shares/appdata appdata
  rm -f "$STUB/lock-ready"
  flock /tmp/stub-maint.lock sh -c 'touch "$1"; sleep 2' _ "$STUB/lock-ready" &
  _tries=0
  while [ ! -f "$STUB/lock-ready" ]; do
    _tries=$((_tries + 1))
    [ "$_tries" -lt 50 ] || false
    sleep 0.1
  done
  start=$(date +%s)
  MAINT_LOCK=/tmp/stub-maint.lock run sh "$SRC/scripts/exhaustive-prune.sh"
  [ $(( $(date +%s) - start )) -ge 1 ]
  [[ "$output" == *"Waiting for the maintenance lock"* ]]
  grep -q '^prune -storage appdata' "$STUB/calls"
}

@test "monthly: checks every repo once and reports each" {
  make_repo /local_shares/appdata appdata
  make_repo /local_etc etc
  make_repo /boot_usb boot
  mkdir -p /local_shares/broken/.duplicacy
  echo 0 > "$STUB/check_rc"
  run sh "$SRC/scripts/monthly-integrity-check.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^check -storage appdata' "$STUB/calls")" -eq 1 ]
  [ "$(grep -c '^check -storage etc' "$STUB/calls")" -eq 1 ]
  [ "$(grep -c '^check -storage boot' "$STUB/calls")" -eq 1 ]
  grep -q '✅ etc: check OK' "$STUB/notify"
  grep -q '/local_shares/broken/: skipped' "$STUB/notify"
}

@test "monthly: a failed check is reported" {
  make_repo /local_shares/appdata appdata
  echo 1 > "$STUB/check_rc"
  run sh "$SRC/scripts/monthly-integrity-check.sh"
  grep -q '🚨 appdata: check FAILED' "$STUB/notify"
}
