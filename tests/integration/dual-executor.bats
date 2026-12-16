#!/usr/bin/env bats
# The real scripts/dual-executor.sh, sourced the way a daily wrapper does it.

load helpers

setup() {
  reset_world
  make_repo /local_shares/appdata appdata
}

@test "a good run backs up, prunes, notifies green and drops its lock" {
  run_daily appdata /local_shares/appdata
  [ "$status" -eq 0 ]
  # The log lines duplicacy-exporter parses must not move.
  [[ "$output" == *"--- Backup -> Primary (appdata) ---"* ]]
  [[ "$output" == *"DUPLICACY_META snapshot_id=appdata machine=TestBox"* ]]
  [[ "$output" == *"--- Prune Primary ---"* ]]
  grep -qx 'backup -storage appdata -stats -threads 4' "$STUB/calls"
  grep -qx 'prune -storage appdata -keep 0:180 -keep 30:90 -keep 7:30 -keep 1:7' "$STUB/calls"
  grep -q '🟢 \*TestBox\* — _appdata_' "$STUB/notify"
  grep -q '🔄 Pruned' "$STUB/notify"
  [ ! -e /tmp/duplicacy-appdata.lock ]
}

@test "HASH_DAY adds -hash on its day only" {
  FAKE_DOW=7 run_daily appdata /local_shares/appdata
  grep -qx 'backup -storage appdata -stats -hash -threads 4' "$STUB/calls"
}

@test "THREADS_OVERRIDE beats DUPLICACY_THREADS" {
  DUPLICACY_THREADS=8 THREADS_OVERRIDE=2 run_daily appdata /local_shares/appdata
  grep -qx 'backup -storage appdata -stats -threads 2' "$STUB/calls"
}

@test "a failure is retried, and a final failure skips the prune and notifies red" {
  printf '1\n1\n' > "$STUB/backup_rc"
  BACKUP_ATTEMPTS=2 run_daily appdata /local_shares/appdata
  [ "$(grep -c '^backup' "$STUB/calls")" -eq 2 ]
  [[ "$output" == *"Backup failed after 2 attempt(s) (exit 1)"* ]]
  ! grep -q '^prune' "$STUB/calls"
  grep -q '🔴' "$STUB/notify"
  grep -q 'Prune skipped (backup failed)' "$STUB/notify"
}

@test "a failure followed by a success counts as a success" {
  printf '1\n0\n' > "$STUB/backup_rc"
  run_daily appdata /local_shares/appdata
  [[ "$output" == *"Backup succeeded on attempt 2/2"* ]]
  grep -q '🟢' "$STUB/notify"
}

@test "no daily prune on Saturday" {
  FAKE_DOW=6 run_daily appdata /local_shares/appdata
  ! grep -q '^prune' "$STUB/calls"
  grep -q 'Prune skipped (Saturday)' "$STUB/notify"
}

@test "a missing source folder is reported, not silently skipped" {
  run_daily appdata /local_shares/not-mounted
  [ "$status" -eq 1 ]
  [[ "$output" == *"Backup failed: cannot enter /local_shares/not-mounted"* ]]
  [ ! -s "$STUB/calls" ]
  grep -q '🔴' "$STUB/notify"
  grep -q 'Backup not started' "$STUB/notify"
  [ ! -e /tmp/duplicacy-appdata.lock ]
}

@test "a wrapper that forgets REPO_DIR is told so" {
  run sh -c "STORAGENAME=appdata; SNAPSHOTID=appdata; . '$SRC/scripts/dual-executor.sh'"
  [ "$status" -eq 2 ]
  [[ "$output" == *"the wrapper must set REPO_DIR"* ]]
}

@test "bad settings are refused before anything runs" {
  for bad in "THREADS_OVERRIDE=abc" "THREADS_OVERRIDE=0" "MAX_RUNTIME_HOURS=x" \
             "PRUNE_EXCLUSIVE=yes" "BACKUP_ATTEMPTS=0" "HASH_DAY=9" \
             "PRUNE_KEEP='-keep 1:7 -exclusive'" "PRUNE_KEEP='-keep'" \
             "PRUNE_KEEP='-keep 1:7:3'" "PRUNE_KEEP='*'" "PRUNE_KEEP='-keep 1:7 1:7'"; do
    run sh -c "export $bad; STORAGENAME=appdata; SNAPSHOTID=appdata; REPO_DIR=/local_shares/appdata; . '$SRC/scripts/dual-executor.sh'"
    [ "$status" -eq 2 ] || { echo "accepted: $bad"; return 1; }
  done
  [ ! -s "$STUB/calls" ]
}

@test "PRUNE_KEEP sets the daily retention" {
  PRUNE_KEEP="-keep 0:365 -keep 1:30" run_daily appdata /local_shares/appdata
  grep -qx 'prune -storage appdata -keep 0:365 -keep 1:30' "$STUB/calls"
}

@test "a live previous run makes this one skip" {
  sleep 60 & holder=$!
  echo "$holder" > /tmp/duplicacy-appdata.lock
  run_daily appdata /local_shares/appdata
  kill "$holder"
  [ "$status" -eq 0 ]
  [ ! -s "$STUB/calls" ]
  grep -q "Skipped — previous run still in progress (PID: $holder)" "$STUB/notify"
}

@test "a lockfile whose PID is gone does not block the run" {
  echo 999999 > /tmp/duplicacy-appdata.lock
  run_daily appdata /local_shares/appdata
  grep -q '^backup' "$STUB/calls"
}

@test "an over-age previous run is stopped, duplicacy child included, before the new backup" {
  # The previous run's TERM trap stops its duplicacy child and waits for it,
  # as stop_guarded does; that child needs 8 s to flush. Killing the wrapper
  # after a fixed 5 s orphaned the child, which then ran beside the new backup.
  sh -c 'trap "kill \$c; wait \$c; exit 143" TERM
         /usr/local/bin/duplicacy slowhold & c=$!
         while :; do sleep 1; done' & holder=$!
  sleep 0.5
  echo "$holder" > /tmp/duplicacy-appdata.lock
  touch -d '2000-01-01 00:00:00' /tmp/duplicacy-appdata.lock
  KILL_GRACE_SECONDS=30 run_daily appdata /local_shares/appdata
  ! kill -0 "$holder" 2>/dev/null
  grep -q 'Killed after 71h timeout' "$STUB/notify"
  grep -q '^backup' "$STUB/calls"
  [ "$(head -1 "$STUB/others")" = "0" ]
}

@test "PRUNE_EXCLUSIVE=1 prunes exclusive when nothing else runs" {
  PRUNE_EXCLUSIVE=1 run_daily appdata /local_shares/appdata
  [[ "$output" == *"Prune mode: exclusive"* ]]
  grep -qx 'prune -storage appdata -keep 0:180 -keep 30:90 -keep 7:30 -keep 1:7 -exclusive' "$STUB/calls"
  grep -q 'Pruned (exclusive)' "$STUB/notify"
}

@test "PRUNE_EXCLUSIVE=1 falls back while the maintenance lock is held" {
  flock /tmp/stub-maint.lock sleep 30 & holder=$!
  sleep 0.5
  MAINT_LOCK=/tmp/stub-maint.lock PRUNE_EXCLUSIVE=1 run_daily appdata /local_shares/appdata
  kill "$holder"
  [[ "$output" == *"Prune mode: non-exclusive fallback (maintenance lock"* ]]
  ! grep -q -- '-exclusive' "$STUB/calls"
}

@test "PRUNE_EXCLUSIVE=1 falls back while another duplicacy runs" {
  /usr/local/bin/duplicacy hold 30 & holder=$!
  sleep 0.5
  PRUNE_EXCLUSIVE=1 run_daily appdata /local_shares/appdata
  kill "$holder"
  [[ "$output" == *"another duplicacy process is running"* ]]
  ! grep -q -- 'prune.*-exclusive' "$STUB/calls"
}

@test "the daily prune is never exclusive by default" {
  run_daily appdata /local_shares/appdata
  ! grep -q -- '-exclusive' "$STUB/calls"
  [[ "$output" != *"Prune mode"* ]]
}

@test "the stall guard shipped in the image is used when /config has none" {
  rm /config/stall-guard.sh
  mkdir -p /usr/local/share/duplicacy-cli-cron
  cp "$SRC/scripts/stall-guard.sh" /usr/local/share/duplicacy-cli-cron/
  run_daily appdata /local_shares/appdata
  [[ "$output" != *"stall-guard.sh is missing"* ]]
  rm -rf /usr/local/share/duplicacy-cli-cron
  run_daily appdata /local_shares/appdata
  [[ "$output" == *"stall-guard.sh is missing"* ]]
}
