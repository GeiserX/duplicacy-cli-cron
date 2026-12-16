#!/bin/sh
# shellcheck shell=busybox
set -eu

# ─────────────────────────────────────────────────────────────────────────────
# Custom crontab generator for staggered backup schedules
# ─────────────────────────────────────────────────────────────────────────────

# Default cron schedules (can be overridden via environment variables)
# Format: "minute hour day month weekday", or "off" to leave that folder out.
CRON_15MIN="${CRON_15MIN:-*/15 * * * *}"
CRON_HOURLY="${CRON_HOURLY:-0 * * * *}"
CRON_DAILY="${CRON_DAILY:-0 2 * * *}"
CRON_WEEKLY="${CRON_WEEKLY:-0 3 * * 6}"
CRON_MONTHLY="${CRON_MONTHLY:-0 5 1 * *}"
# BusyBox crond log level: 8 (default) logs every job start, 9 logs only errors.
CRON_LOG_LEVEL="${CRON_LOG_LEVEL:-8}"
CRONTAB="${CRONTAB:-/etc/crontabs/root}"
LOCK_DIR="${LOCK_DIR:-/tmp}"

# BusyBox crond reports a bad line as "parse error" and then simply never runs
# it, so a typo in CRON_DAILY would silently mean no backups at all. Refuse to
# start instead: a container that will not come up is noticed.
check_schedule() {
  _cs_name="$1"
  _cs_value="$2"
  [ "$_cs_value" = "off" ] && return 0
  case "$_cs_value" in
    @reboot|@yearly|@annually|@monthly|@weekly|@daily|@midnight|@hourly) return 0 ;;
    *[!0-9\*/,\ -]*)
      echo "ERROR: ${_cs_name}='${_cs_value}' may hold only digits, '*', '/', ',' and '-' (or be 'off')" >&2
      exit 1 ;;
  esac
  # Count the fields with globbing off, so a bare '*' stays a word.
  set -f
  # shellcheck disable=SC2086
  set -- $_cs_value
  set +f
  if [ "$#" -ne 5 ]; then
    echo "ERROR: ${_cs_name}='${_cs_value}' must have 5 fields (minute hour day month weekday), got $#" >&2
    exit 1
  fi
  _cs_idx=0
  for _cs_field in "$@"; do
    _cs_idx=$((_cs_idx + 1))
    case "$_cs_idx" in
      1) _cs_min=0; _cs_max=59 ;;
      2) _cs_min=0; _cs_max=23 ;;
      3) _cs_min=1; _cs_max=31 ;;
      4) _cs_min=1; _cs_max=12 ;;
      5) _cs_min=0; _cs_max=7 ;;
    esac
    _cs_rest="$_cs_field"
    while :; do
      case "$_cs_rest" in
        *,*) _cs_item="${_cs_rest%%,*}"; _cs_rest="${_cs_rest#*,}" ;;
        *)   _cs_item="$_cs_rest"; _cs_rest="" ;;
      esac
      if [ -z "$_cs_item" ]; then
        echo "ERROR: ${_cs_name}='${_cs_value}' has an empty list entry in field ${_cs_idx}" >&2
        exit 1
      fi
      _cs_base="$_cs_item"
      _cs_step=""
      case "$_cs_item" in
        */*/*)
          echo "ERROR: ${_cs_name}='${_cs_value}' has invalid step syntax '${_cs_item}' in field ${_cs_idx}" >&2
          exit 1 ;;
        */*)
          _cs_base="${_cs_item%%/*}"
          _cs_step="${_cs_item#*/}"
          case "$_cs_step" in
            ''|*[!0-9]*)
              echo "ERROR: ${_cs_name}='${_cs_value}' has invalid step '${_cs_step}' in field ${_cs_idx}" >&2
              exit 1 ;;
          esac
          if [ "$_cs_step" -lt 1 ]; then
            echo "ERROR: ${_cs_name}='${_cs_value}' step must be >= 1 in field ${_cs_idx}" >&2
            exit 1
          fi ;;
      esac
      case "$_cs_base" in
        '*') ;;
        *-*)
          _cs_lo="${_cs_base%%-*}"
          _cs_hi="${_cs_base#*-}"
          case "$_cs_lo" in ''|*[!0-9]*) echo "ERROR: ${_cs_name}='${_cs_value}' has invalid range '${_cs_base}' in field ${_cs_idx}" >&2; exit 1 ;; esac
          case "$_cs_hi" in ''|*[!0-9]*) echo "ERROR: ${_cs_name}='${_cs_value}' has invalid range '${_cs_base}' in field ${_cs_idx}" >&2; exit 1 ;; esac
          if [ "$_cs_lo" -lt "$_cs_min" ] || [ "$_cs_hi" -gt "$_cs_max" ] || [ "$_cs_lo" -gt "$_cs_hi" ]; then
            echo "ERROR: ${_cs_name}='${_cs_value}' range '${_cs_base}' out of bounds (${_cs_min}-${_cs_max}) in field ${_cs_idx}" >&2
            exit 1
          fi ;;
        ''|*[!0-9]*)
          echo "ERROR: ${_cs_name}='${_cs_value}' has invalid value '${_cs_base}' in field ${_cs_idx}" >&2
          exit 1 ;;
        *)
          if [ "$_cs_base" -lt "$_cs_min" ] || [ "$_cs_base" -gt "$_cs_max" ]; then
            echo "ERROR: ${_cs_name}='${_cs_value}' value '${_cs_base}' out of bounds (${_cs_min}-${_cs_max}) in field ${_cs_idx}" >&2
            exit 1
          fi ;;
      esac
      [ -n "$_cs_rest" ] || break
    done
  done
}

check_schedule CRON_15MIN "$CRON_15MIN"
check_schedule CRON_HOURLY "$CRON_HOURLY"
check_schedule CRON_DAILY "$CRON_DAILY"
check_schedule CRON_WEEKLY "$CRON_WEEKLY"
check_schedule CRON_MONTHLY "$CRON_MONTHLY"
case "$CRON_LOG_LEVEL" in
  ''|*[!0-9]*) echo "ERROR: CRON_LOG_LEVEL must be a number (8 = default, 9 = errors only)" >&2; exit 1 ;;
esac

# Nothing can be running yet, so every backup lockfile left in /tmp belongs to a
# run the last container stop killed. `docker restart` keeps /tmp, and the PID
# in a stale lockfile can belong to an unrelated process by now: the next run
# would then skip itself as "still in progress" for up to MAX_RUNTIME_HOURS.
for _lock in "$LOCK_DIR"/duplicacy-*.lock; do
  [ -e "$_lock" ] || continue
  echo "Removing stale lockfile from before the restart: ${_lock}"
  rm -f "$_lock"
done

# One crontab line, or nothing when that schedule is "off".
cron_line() {
  [ "$1" = "off" ] && { echo "# $2 jobs: off"; return 0; }
  printf '%s\trun-parts /etc/periodic/%s >> /proc/1/fd/1 2>&1\n' "$1" "$2"
}

# Create custom crontab with staggered schedules
# Redirect output to PID 1 stdout so Docker captures it in container logs
# (busybox crond captures output internally and tries sendmail; without this
# redirect, cron job output never reaches `docker logs`)
mkdir -p "$(dirname "$CRONTAB")"
cat > "$CRONTAB" << EOF
# Custom crontab for duplicacy-cli-cron
# Schedules can be configured via environment variables

# 15min jobs
$(cron_line "$CRON_15MIN" 15min)

# Hourly jobs
$(cron_line "$CRON_HOURLY" hourly)

# Daily jobs (staggered via CRON_DAILY env var)
$(cron_line "$CRON_DAILY" daily)

# Weekly jobs
$(cron_line "$CRON_WEEKLY" weekly)

# Monthly jobs
$(cron_line "$CRON_MONTHLY" monthly)
EOF

echo "Crontab configured with schedule:"
# Print the timezone crond will actually use. If this shows UTC when TZ is set
# to something else, tzdata is missing from the image and every schedule below
# will fire at the wrong wall-clock time.
echo "  Timezone:   $(date '+%Z %z') (TZ=${TZ:-unset})"
echo "  Daily jobs: ${CRON_DAILY}"
cat "$CRONTAB"

exec crond -f -l "$CRON_LOG_LEVEL" -L /dev/stdout
