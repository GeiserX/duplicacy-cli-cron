# Configuration

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `CRON_DAILY` | `0 2 * * *` | When daily backup scripts run |
| `CRON_WEEKLY` | `0 3 * * 6` | When weekly exhaustive prune runs (Saturday by default) |
| `CRON_MONTHLY` | `0 5 1 * *` | When monthly integrity check runs (1st of month) |
| `CRON_15MIN` | `*/15 * * * *` | When `/etc/periodic/15min` runs |
| `CRON_HOURLY` | `0 * * * *` | When `/etc/periodic/hourly` runs |
| `CRON_LOG_LEVEL` | `8` | BusyBox crond log level. `8` logs every job start, `9` logs errors only |
| `DUPLICACY_THREADS` | `4` | Default parallel upload/download threads |
| `HOST` | `$(hostname)` | Machine name shown in notifications |
| `TZ` | `Etc/UTC` | Timezone |
| `SHOUTRRR_URL` | _(empty)_ | Notification URL ([Shoutrrr format](https://containrrr.dev/shoutrrr/)) |
| `ENDPOINT_1` | _(required)_ | S3 endpoint for storage |
| `BUCKET` | _(required)_ | S3 bucket name |
| `REGION` | _(required)_ | S3 region (use `garage` for Garage) |
| `MAX_RUNTIME_HOURS` | `71` | Kill stuck backups after this many hours |
| `BACKUP_ATTEMPTS` | `2` | Backup tries before the run counts as failed |
| `BACKUP_RETRY_DELAY` | `120` | Seconds between tries |
| `HASH_DAY` | `7` | Weekday (1-7, Monday = 1) to back up with `-hash`. `*` = every run, `0` = never |
| `STALL_MINUTES` | `20` | Minutes without CPU or IO progress before a wedged backup, prune or check is killed and retried. `0` = off |
| `PRUNE_KEEP` | `-keep 0:180 -keep 30:90 -keep 7:30 -keep 1:7` | Retention for the daily prune. Only `-keep n:m` pairs are accepted |
| `PRUNE_EXCLUSIVE` | `0` | `1` = run the daily prune with `-exclusive` when it is safe (see below) |
| `REPO_DIRS` | `/local_shares/*/ /local_*/ /boot_usb/` | Where the weekly prune and the monthly check look for repositories |

Every schedule takes five cron fields, an `@daily`-style shortcut, or `off` to
leave that folder out of the crontab (`CRON_15MIN: "off"` and `CRON_HOURLY:
"off"` stop the log line every 15 minutes if you have no such jobs). A
malformed schedule stops the container at start, because BusyBox crond would
otherwise skip the line and never run it.

## S3 Credential Convention

Duplicacy resolves credentials from environment variables by storage name:

```
DUPLICACY_<STORAGENAME>_S3_ID       -> S3 access key ID
DUPLICACY_<STORAGENAME>_S3_SECRET   -> S3 secret access key
DUPLICACY_<STORAGENAME>_PASSWORD    -> repository encryption password
```

Example for a storage named `appdata`:

```yaml
DUPLICACY_APPDATA_S3_ID: GKabc123...
DUPLICACY_APPDATA_S3_SECRET: f42b4be...
DUPLICACY_APPDATA_PASSWORD: mySecretPassword
```

## Staggering Backups Across Servers

When multiple servers share the same S3 backend, stagger `CRON_DAILY` to avoid contention:

| Server | `CRON_DAILY` | Description |
|--------|-------------|-------------|
| Server A | `0 2 * * *` | Runs at 2:00 AM |
| Server B | `0 3 * * *` | Runs at 3:00 AM |
| Server C | `0 4 * * *` | Runs at 4:00 AM |

## Filter Files

Create `.duplicacy/filters` inside a repo to exclude paths from backup. This reduces backup time and storage for regenerable data:

```
# Exclude cache and generated content
-Cache/
-EncodedVideo/
-Thumbs/
-.DS_Store
-Thumbs.db
-*.tmp
```

See the [Duplicacy wiki on filters](https://github.com/gilbertchen/duplicacy/wiki/Include-Exclude-Patterns) for the full syntax.

## Lock File and Timeout

Each daily wrapper creates a lock file at `/tmp/duplicacy-<SNAPSHOTID>.lock`. If a previous run is still active:

- **Within `MAX_RUNTIME_HOURS`**: the new run is skipped with a Telegram notification.
- **Exceeds `MAX_RUNTIME_HOURS`**: the stuck run is stopped (it gets up to a minute to stop its own Duplicacy process) and a fresh backup starts.

The container removes every `/tmp/duplicacy-*.lock` when it starts, since no
backup can be running yet. The weekly prune waits for the lock of every snapshot
ID that writes to a storage before it prunes that storage.

The weekly prune and the monthly check also hold a box-wide maintenance lock
(`/tmp/duplicacy-maintenance.lock`), so they never run at the same time.

## Exclusive daily prune

With `PRUNE_EXCLUSIVE: "1"`, the daily prune deletes unreferenced chunks at
once instead of renaming them to fossils first. That is fewer S3 operations,
but `-exclusive` assumes nothing else uses the storage. The executor only uses
it when it gets the maintenance lock without waiting and no other `duplicacy`
process runs in the container; otherwise it prunes normally and logs why
(`Prune mode: ...`).

Only turn it on when this container is the **only writer** to each storage.
The check cannot see another machine, or another container, backing up to the
same storage. If you run Duplicacy by hand while a daily chain may run, take the
lock so the prune falls back:

```sh
docker exec -w /local_shares/appdata duplicacy-cli-cron \
  flock /tmp/duplicacy-maintenance.lock duplicacy backup -storage appdata -stats
```

## Prune Retention Policy

Daily prune (skipped on Saturdays when the weekly exhaustive prune runs; change it with `PRUNE_KEEP`):

```
-keep 0:180    # Delete all snapshots older than 180 days
-keep 30:90    # Keep one snapshot every 30 days if older than 90 days
-keep 7:30     # Keep one snapshot every 7 days if older than 30 days
-keep 1:7      # Keep one snapshot every day if older than 7 days
```

Weekly exhaustive prune runs with the `-exhaustive` flag to scan all chunks and reclaim actual storage space.

## Scripts

| Script | Schedule | Purpose |
|--------|----------|---------|
| `scripts/dual-executor.sh` | Daily (sourced) | Shared backup + prune logic |
| `scripts/stall-guard.sh` | Sourced | Kills a Duplicacy run that has stopped making progress |
| `scripts/exhaustive-prune.sh` | Weekly | Full chunk scan across all repos to reclaim space |
| `scripts/monthly-integrity-check.sh` | Monthly | Chunk verification across all repos, one report |

The image ships a copy of every script in `/usr/local/share/duplicacy-cli-cron/`.
A `stall-guard.sh` in `/config` wins; without one, the image's copy is used.

### Example Daily Wrapper

```sh
#!/usr/bin/env sh
STORAGENAME="Multimedia"
SNAPSHOTID="Multimedia"
REPO_DIR="/local_shares/Multimedia"
THREADS_OVERRIDE="8"
. /config/dual-executor.sh
```
