#!/usr/bin/env bats
# The real entrypoint.sh, with crond stubbed to print its arguments.

load helpers

setup() {
  reset_world
  export CRONTAB=/tmp/stub-crontab
}

@test "defaults: five schedules, output to PID 1, crond at log level 8" {
  run sh "$SRC/entrypoint.sh"
  [ "$status" -eq 0 ]
  grep -qP '^\*/15 \* \* \* \*\trun-parts /etc/periodic/15min >> /proc/1/fd/1 2>&1$' "$CRONTAB"
  grep -qP '^0 \* \* \* \*\trun-parts /etc/periodic/hourly ' "$CRONTAB"
  grep -qP '^0 2 \* \* \*\trun-parts /etc/periodic/daily ' "$CRONTAB"
  grep -qP '^0 3 \* \* 6\trun-parts /etc/periodic/weekly ' "$CRONTAB"
  grep -qP '^0 5 1 \* \*\trun-parts /etc/periodic/monthly ' "$CRONTAB"
  [[ "$output" == *"CROND -f -l 8 -L /dev/stdout"* ]]
}

@test "overrides land in the crontab" {
  CRON_DAILY="30 4 * * *" CRON_WEEKLY="0 1 * * 0" run sh "$SRC/entrypoint.sh"
  grep -qP '^30 4 \* \* \*\trun-parts /etc/periodic/daily ' "$CRONTAB"
  grep -qP '^0 1 \* \* 0\trun-parts /etc/periodic/weekly ' "$CRONTAB"
}

@test "off leaves a folder out of the crontab" {
  CRON_15MIN=off CRON_HOURLY=off run sh "$SRC/entrypoint.sh"
  [ "$status" -eq 0 ]
  ! grep -q 'periodic/15min' "$CRONTAB"
  ! grep -q 'periodic/hourly' "$CRONTAB"
  grep -q 'periodic/daily' "$CRONTAB"
}

@test "a malformed schedule stops the container instead of never running" {
  for bad in "0 2 * *" "0 2 * * * *" "daily" "0 2 * * mon;rm"; do
    CRON_DAILY="$bad" run sh "$SRC/entrypoint.sh"
    [ "$status" -eq 1 ] || { echo "accepted: $bad"; return 1; }
    [[ "$output" == *"CRON_DAILY"* ]]
    [[ "$output" != *"CROND"* ]]
  done
}

@test "@-shortcuts are accepted" {
  CRON_MONTHLY="@monthly" run sh "$SRC/entrypoint.sh"
  [ "$status" -eq 0 ]
  grep -qP '^@monthly\trun-parts /etc/periodic/monthly ' "$CRONTAB"
}

@test "CRON_LOG_LEVEL reaches crond and must be a number" {
  CRON_LOG_LEVEL=9 run sh "$SRC/entrypoint.sh"
  [[ "$output" == *"CROND -f -l 9 -L /dev/stdout"* ]]
  CRON_LOG_LEVEL=quiet run sh "$SRC/entrypoint.sh"
  [ "$status" -eq 1 ]
}

@test "lockfiles left by the previous container are removed at start" {
  echo 1 > /tmp/duplicacy-appdata.lock
  echo 1 > /tmp/duplicacy-Multimedia.lock
  echo keep > /tmp/stub-other
  run sh "$SRC/entrypoint.sh"
  [ ! -e /tmp/duplicacy-appdata.lock ]
  [ ! -e /tmp/duplicacy-Multimedia.lock ]
  [ -e /tmp/stub-other ]
  [[ "$output" == *"Removing stale lockfile"* ]]
}
