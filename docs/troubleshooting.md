# Troubleshooting

## Backup skipped every day ("previous run still in progress")

The container removes stale lock files when it starts, so a restart clears a
lock left by a run it killed. To clear one without a restart:

```bash
docker exec duplicacy-cli-cron rm -f /tmp/duplicacy-<SNAPSHOTID>.lock
```

If the problem recurs, your backup may genuinely need more time. Increase `MAX_RUNTIME_HOURS` or reduce the data volume being backed up.

## "Storage not found" or initialization errors

Each repo directory must be initialized with `duplicacy init` before backups can run. Verify the `.duplicacy` directory exists:

```bash
docker exec duplicacy-cli-cron ls -la /local_shares/appdata/.duplicacy/
```

If missing, re-run the initialization script:

```bash
docker exec duplicacy-cli-cron sh /config/config-s3.sh
```

## Container keeps restarting with "must have 5 fields"

A `CRON_*` variable is malformed. Use five fields (`0 2 * * *`), an `@daily`-style
shortcut, or `off`. The container refuses to start rather than silently never
running that schedule.

## "Backup not started: ... is missing or not mounted"

The wrapper's `REPO_DIR` does not exist inside the container. Check the volume
mounts in your compose file and the path in the wrapper.

## Container logs show no cron output

Cron job output is redirected to PID 1 stdout so Docker can capture it. Check with:

```bash
docker logs --tail 100 duplicacy-cli-cron
```

If logs are empty, verify the cron scripts are executable:

```bash
docker exec duplicacy-cli-cron ls -la /etc/periodic/daily/
```

All wrapper scripts must have the execute bit set (`chmod +x`).

## Exhaustive prune takes too long

The weekly exhaustive prune scans all chunks across all repos. For large repositories, this is expected. If it overlaps with daily backups, it will wait up to 1 hour for locks to clear. Options:

- Stagger the weekly schedule earlier (e.g., `CRON_WEEKLY: "0 0 * * 6"`)
- Ensure daily backups finish well before the weekly prune starts

## High memory usage during backup

Duplicacy's memory usage scales with thread count. If the container is being OOM-killed:

- Lower `DUPLICACY_THREADS` or `THREADS_OVERRIDE`
- Add a memory limit in your `docker-compose.yml`: `mem_limit: 512m`
