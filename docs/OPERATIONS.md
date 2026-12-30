# Operations

Day-to-day running, backup and restore, home-machine sync, and diagnosis. For first-time setup see the [README](../README.md#start-locally); settings are in [configuration](CONFIGURATION.md) and production rollout is in [deployment](DEPLOYMENT.md).

On the instance, load the production Compose settings before running commands by hand:

```bash
. scripts/lib/superset-stack.sh
configure_superset_stack
```

## Routine commands

```bash
docker compose ps
docker compose logs -f scraper
docker compose --profile scrape run --rm scraper node src/index.js --once
docker compose restart scraper
docker compose --profile migrate run --build --rm migrator
docker compose --profile maintenance run --build --rm maintenance
```

A one-off `compose run` does not inherit the restart policy. The maintenance job waits for the migrator; add `--no-deps` if you have just run it.

The migrator verifies filenames and checksums and fails on edited applied files; see [schema rules](../db/README.md).

**Retention.** The scraper applies raw-response retention after every cycle: it keeps the newest payload and the newest diagnostic for each request URL, so each listing keeps its latest detail response. Search pages are archived only when they are malformed. The maintenance job runs the same retention without contacting OLX, for example on a dashboard-only host. Listing and price history are never pruned.

**Detail catch-up.** Each cycle fetches details for at most `MAX_DETAIL_FETCHES` open listings per search with missing pins, floor area, or missing or stale details. Raise the cap for one run to catch up:

```bash
docker compose --profile scrape run --rm -e MAX_DETAIL_FETCHES=500 scraper node src/index.js --once
```

**Replay** re-maps a retained response offline without changing listing data:

```bash
docker compose --profile scrape run --rm scraper node src/replay-response.js --id=<raw-response-id>
```

**Alerts.** The alert checker runs every 15 minutes as `olx_reporting`, keeps its state in Superset home, and posts firing/recovery transitions to `ALERT_WEBHOOK_URL` when set. Inspect it with `docker compose logs -f superset-alert-check`; the Health dashboard shows the same predicates.

**Dashboard access.** Assign `OLX Viewer`, `OLX Guest`, `OLX Buyer`, `OLX Renter`, `OLX Host` or `OLX Pro` through Superset's `/users/list/`; see [accounts and access](../superset/README.md#accounts-and-access).

## Database care

Autovacuum handles normal updates. After a large restore, run `ANALYZE` on `lean.listings` and `lean.price_history`. Investigate bloat with `pg_stat_user_tables` and `pg_total_relation_size`; use `VACUUM (ANALYZE)`, never routine `VACUUM FULL`, while dashboards are online. Keep `max_locks_per_transaction=512`; schema resets during restore need it.

## PostgreSQL major upgrades

A new major cannot open the previous major's data. `scripts/upgrade-postgres.sh` moves it: it stops the database, copies roles and databases into a new cluster beside the old one, compares row counts and only then switches over. Deployments run it automatically. On any other machine, run it once from Git Bash or a Linux shell before starting the stack:

```bash
bash scripts/upgrade-postgres.sh
docker compose up -d
```

Upgrade the instance before the home machine: `pg_restore` cannot be relied on to read a dump from a newer major.

The volume keeps each major in its own directory, so its name does not change. If the upgrade fails, the old cluster is unchanged. After it succeeds, the old cluster stays in `18/docker` for rollback; remove that directory once a verified backup of the new cluster exists. After rolling back, remove `19/docker` before upgrading again, or the stale copy is used.

Dependabot does not propose PostgreSQL majors. For the next one, update both image pins in `docker-compose.yml` and `OLD_MAJOR` and `OLD_IMAGE` in the script, then rehearse on a copy of the volume.

## Backup and restore

`db-backup` writes verified daily `olx` and `superset_meta` dumps plus a Superset home archive to `./backups/`, and checks freshness hourly. Writes go through private `.partial` files and are renamed only after verification, so a failed run leaves earlier backups usable. Keep an encrypted copy off-host, together with `SUPERSET_SECRET_KEY`.

```bash
docker compose run --rm --no-deps db-backup --once
docker compose exec -T db-backup sh /usr/local/bin/backup.sh --check
docker compose exec -T db pg_dump -U olx_backup -Fc -Z zstd:9 -f /backups/manual.dump olx
docker compose exec -T db pg_restore -l /backups/manual.dump
```

Backups must include both `lean` and `public` (PostGIS and `schema_migrations`). Avoid `pg_restore --clean`: cross-schema extension dependencies break it. Restore through `db/remote-restore.sh`, which validates the archive, resets schemas, restores in one transaction and rolls back on failure. Use a maintenance window, then repair grants and restart clients:

```bash
docker compose stop scraper
docker compose exec -T db bash /docker-entrypoint-initdb.d/zz-database-roles.sh
docker compose --profile superset up -d --force-recreate superset db-backup
docker compose start scraper
```

Restore Superset home only with Superset stopped and a copy of the current volume kept. Rehearse recovery in a disposable stack: check representative data, ownership, reader access, rejection of malformed or oversized input, rollback and writer restart.

## Home-machine scrape and sync

Collection can run on a home machine that sends each cycle's changes to the instance. On the home machine, set user environment variables `OLX_INSTANCE_HOST`, `OLX_SSH_USER` and `OLX_SYNC_KEY`, and optionally `OLX_KNOWN_HOSTS_FILE` to pin the host key. On the instance, authorize the sync key's public half with a forced command that runs `db/remote-restore.sh`. Never reuse this key for GitHub Actions.

```powershell
pwsh -File scripts\sync-to-instance.ps1
pwsh -File scripts\register-sync-task.ps1
```

The home machine needs only the `db` container; the sync runs the scraper and migrator as one-off jobs and stops `db` afterwards unless it was already running. Leave `COMPOSE_PROFILES` empty in its `.env` so that `docker compose up -d` starts nothing else. To remove a dashboard stack started there earlier (volumes are kept):

```powershell
docker compose --profile superset rm --stop --force superset superset-init superset-alert-check db-backup
docker compose stop db
```

**Incremental sync.** After each successful sync, `backups/olx-sync-state.tsv` records a hash of every row. The next sync sends only rows that were added, changed or deleted since. `db/sync-delta.sh` creates the delta on the home machine and applies it on the instance in one transaction, as the writer role. It checks a fingerprint of the whole database before and after, so the instance either matches the home machine exactly or is left unchanged. Dashboards keep working throughout.

**Full sync.** A full dump is sent on the first run, after a migration or neighborhood change, or when the instance rejects a delta. Force one with `sync-to-instance.ps1 -Full`. The instance validates the archive, pauses the scraper, snapshots the current data, replaces `olx` in one transaction, repairs grants, resumes collection, refreshes planner statistics and resets reporting sessions. It rolls back to the snapshot on failure.

**Wrong or empty home database.** Data flows from the home machine to the instance, so the instance refuses any sync, incremental or full, from a database that lacks listings, reported prices, exits or scrape runs it already has. The sync then stops with `HISTORY_LOSS` and the instance is unchanged. Two ways forward:

```powershell
pwsh -File scripts\sync-to-instance.ps1 -Pull               # start again from the instance's copy
pwsh -File scripts\sync-to-instance.ps1 -AllowHistoryLoss   # overwrite the instance on purpose
```

`-Pull` does not scrape. It saves the local database to `backups/olx-before-pull-*.dump`, then replaces it, so scrapes that were never synced remain only in that dump. Use it to set up a new home machine too, after creating the volume and `.env`. `-AllowHistoryLoss` sends a full dump, so the instance keeps a rollback snapshot.

Neither kind of sync touches `superset_meta`. Both end with fresh Home and Overview viewer queries that check active listings, inventory flow and scraper runs. `logs/sync.log` records each run, including why a failed one stopped.

- Input is capped by `OLX_SYNC_MAX_BYTES` (default 512 MiB); temporary files are always removed.
- `RESTORE_OK` / `RESTORE_ERROR` lines form the client protocol; `RESTORE_STAGE` lines report phase durations.
- The sync key cannot open a shell, but its holder can download and replace all application data. Protect it accordingly. Its forced command must leave `SSH_ORIGINAL_COMMAND` set, which OpenSSH does by default; `-Pull` and `-AllowHistoryLoss` are requested through it.

If sync restored the data but the query check failed, repair the reporting grants and rerun the check from an administrative shell on the instance without repeating the restore:

```bash
docker compose exec -T db bash /docker-entrypoint-initdb.d/zz-database-roles.sh
docker compose run --rm --no-deps --entrypoint python superset-access /app/check_sync.py
```

## Diagnosis

- **No current data, or the health endpoint fails:** check `docker compose logs scraper` and `lean.scrape_runs`. Health turns 503 only after `HEALTH_FAILURE_THRESHOLD` consecutive fully failed cycles. Probe the API with `docker compose --profile scrape run --rm scraper node scripts/check-api.js`. A blank first page, a failed page or incomplete pagination is never treated as a complete result.
- **Listings were not closed:** only complete search results close listings, including verified empty searches; incomplete searches keep membership. The cycle-wide sweep skips zero-listing cycles unless every search succeeded.
- **Stale details or sparse segments:** detail fetches are capped per cycle and attributes are optional. Check `details_fetched_at`, `last_enrichment_attempted_at` and the Health coverage panels, then run a one-off cycle with a higher `MAX_DETAIL_FETCHES`.
- **Migration or ownership errors:** rerun the role bootstrap, inspect `public.schema_migrations`, and rerun the migrator.
- **Dashboard unavailable:** check `docker compose logs --tail=100 superset`, `curl -f http://127.0.0.1:3000/health`, `systemctl status cloudflared`, and the reporting role's credentials and grants.
- **Login fails:** verify `SUPERSET_ROOT_URL`, forwarded HTTPS headers, Secure cookies and an unchanged `SUPERSET_SECRET_KEY`.
- **An account sees no dashboards:** assign one of the `OLX` viewer roles; built-in roles such as Gamma open nothing in the viewer. Rerun `superset-access` if a role is missing.
- **Port 3000 occupied:** identify the listener and its Compose project before stopping it.
