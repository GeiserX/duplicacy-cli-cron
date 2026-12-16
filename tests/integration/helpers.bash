# Shared setup for the integration tests. They run the real scripts under
# BusyBox sh inside a throwaway alpine container (tests/run-integration.sh),
# with duplicacy, shoutrrr, date and crond replaced by stubs, so they write
# to /config, /tmp, /local_* and /usr/local/bin freely.

SRC="${SRC:-/src}"
STUB=/stub

reset_world() {
  rm -rf /local_* /boot_usb /config /usr/local/share/duplicacy-cli-cron "$STUB" /stubbin
  rm -f /tmp/duplicacy-*.lock /tmp/stub-*
  mkdir -p /config "$STUB" /stubbin /usr/local/bin
  cp "$SRC/scripts/stall-guard.sh" /config/stall-guard.sh

  # duplicacy: records each call; backup exit codes come one per line from
  # $STUB/backup_rc, prune and check from $STUB/prune_rc and $STUB/check_rc.
  cat > /usr/local/bin/duplicacy <<'STUBEOF'
#!/bin/sh
echo "$*" >> /stub/calls
case "$1" in
  backup)
    # How many "slowhold" duplicacy processes (a previous run's child) are
    # still alive beside this backup. Matched by command line: children this
    # stub forks carry the comm name "duplicacy" until they exec, so counting
    # by name would race with this very pipeline.
    pgrep -f '[s]lowhold' | wc -l | tr -d ' ' >> /stub/others
    echo "Storage set to minio://garage@127.0.0.1:9000/bucket/host/x"
    n=$(grep -c '^backup' /stub/calls)
    rc=$(sed -n "${n}p" /stub/backup_rc 2>/dev/null)
    exit "${rc:-0}" ;;
  list)
    printf 'Snapshot x revision 1 created at 2026-12-01 02:00\nSnapshot x revision 2 created at 2026-12-02 02:00\n' ;;
  prune) exit "$(cat /stub/prune_rc 2>/dev/null || echo 0)" ;;
  check) exit "$(cat /stub/check_rc 2>/dev/null || echo 0)" ;;
  hold) sleep "$2" ;;
  slowhold) trap 'sleep 8; exit 143' TERM; while :; do sleep 1; done ;;
esac
STUBEOF
  cat > /usr/local/bin/shoutrrr <<'STUBEOF'
#!/bin/sh
# shoutrrr send -u URL -m MSG
printf '%s\n--\n' "$5" >> /stub/notify
STUBEOF
  # date +%u answers $FAKE_DOW when set, so prune/hash day logic is testable
  # on any weekday.
  cat > /stubbin/date <<'STUBEOF'
#!/bin/sh
if [ "${1:-}" = "+%u" ] && [ -n "${FAKE_DOW:-}" ]; then echo "$FAKE_DOW"; exit 0; fi
exec /bin/date "$@"
STUBEOF
  cat > /stubbin/crond <<'STUBEOF'
#!/bin/sh
echo "CROND $*"
STUBEOF
  chmod +x /usr/local/bin/duplicacy /usr/local/bin/shoutrrr /stubbin/date /stubbin/crond
  touch "$STUB/calls" "$STUB/notify"

  export PATH="/stubbin:$PATH"
  export SHOUTRRR_URL="stub://"
  export HOST="TestBox"
  export STALL_MINUTES=0
  export BACKUP_RETRY_DELAY=0
  export FAKE_DOW=3
  unset BACKUP_ATTEMPTS HASH_DAY THREADS_OVERRIDE DUPLICACY_THREADS PRUNE_KEEP \
        PRUNE_EXCLUSIVE MAX_RUNTIME_HOURS KILL_GRACE_SECONDS MAINT_LOCK REPO_DIRS \
        CRON_15MIN CRON_HOURLY CRON_DAILY CRON_WEEKLY CRON_MONTHLY CRON_LOG_LEVEL
}

# make_repo <dir> <storage name> [snapshot id]
make_repo() {
  mkdir -p "$1/.duplicacy"
  cat > "$1/.duplicacy/preferences" <<PREFS
[
    {
        "name": "$2",
        "id": "${3:-$2}",
        "repository": "",
        "storage": "minio://garage@127.0.0.1:9000/bucket/host/$2",
        "encrypted": true
    }
]
PREFS
}

# run_daily <snapshot id> <repo dir> [storage name]: run the executor the way a
# daily wrapper does, under BusyBox sh.
run_daily() {
  run sh -c "STORAGENAME='${3:-$1}'; SNAPSHOTID='$1'; REPO_DIR='$2'; . '$SRC/scripts/dual-executor.sh'"
}

calls() { cat "$STUB/calls"; }
notifications() { cat "$STUB/notify"; }
