# stack-speedtest-tracker

[Speedtest Tracker](https://speedtest-tracker.dev), a self-hosted internet speed
and uptime monitor, as a stack for
[homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

Everything is built from nixpkgs: Speedtest Tracker on PHP-FPM and nginx, its
queue worker, its minutely scheduler, and Ookla's `speedtest` CLI. Data is kept
in a SQLite database in `/var/lib/speedtest-tracker`.

Scheduled tests are off by default so the stack does not saturate your internet
line until you choose a schedule. Speedtest Tracker accepts Ookla's license and
GDPR terms when it runs `speedtest`, and `ookla-speedtest` is unfree software
permitted explicitly in `stack.nix`.

## Getting started

1. Add the stack: `homelab stacks add github:homelab-ngx/stack-speedtest-tracker`,
   or Add stack on the dashboard's Stacks page.
2. Optionally set `SPEEDTEST_SCHEDULE`, `ADMIN_EMAIL` and `ADMIN_PASSWORD`
   before the first start.
3. Approve the grants and start the stack.
4. Open `https://speedtest.<your domain>` and sign in.

If `ADMIN_PASSWORD` is unset at the first start, the stack creates the initial
admin account (`admin@example.com`, or `ADMIN_EMAIL` if set) with a random
password and writes it to `/var/lib/speedtest-tracker/first-admin-password` in
the stack. On the host, that file is
`/var/lib/homelab/appdata/stacks/speedtest-tracker/root/var/lib/speedtest-tracker/first-admin-password`.
Change the password in Speedtest Tracker and delete that file.

Speedtest Tracker has no OIDC sign-in, so the stack has no OIDC variables.

## Scheduled tests and servers

Leave `SPEEDTEST_SCHEDULE` unset to run tests only when you trigger one in the
web interface. To test on a schedule, set `SPEEDTEST_SCHEDULE` to a five-field
cron expression evaluated in the host's time zone, such as `0 */6 * * *` (every
six hours) or `0 4 * * *` (daily at 04:00):

```bash
printf '0 */6 * * *' | homelab stacks var set speedtest-tracker SPEEDTEST_SCHEDULE --value-stdin
homelab services restart speedtest-tracker-phpfpm-speedtest-tracker
```

Each test saturates your internet connection for several seconds, so avoid
running tests more than a few times a day.

To pin specific Ookla servers instead of letting Ookla pick one, set
`SPEEDTEST_SERVERS` to a comma-separated list of server IDs and restart
`phpfpm-speedtest-tracker.service`. The same restart applies changes to
`PRUNE_RESULTS_OLDER_THAN` and `PUBLIC_DASHBOARD`.

## Public dashboard and Prometheus

By default, visitors are redirected to `/admin/login`. Setting
`PUBLIC_DASHBOARD` to `true` lets anyone who can reach
`https://speedtest.<your domain>` view the results page without signing in;
running tests and changing settings still require an account.

Prometheus metrics are served at `/prometheus` when enabled under Settings >
Data Integration. If another stack scrapes it, link that stack to this one with
`homelab stacks link add <scraper> speedtest-tracker` so it reaches port 8080.

## Backup and restore

The database is backed up as a copy, `database.sqlite` in
`/var/backup/speedtest-tracker`, made with SQLite's backup command while
Speedtest Tracker runs. It holds results, users, settings, notification
channels and API tokens. The live database is left out, since a file copy can
catch a write halfway. The data folder adds:

- `app-key`: Laravel's `APP_KEY`, which decrypts stored secrets and sessions.
- `storage/app`: exported files kept by Speedtest Tracker.

To restore:

1. Stop `phpfpm-speedtest-tracker.service` on the stack's page, or run
   `homelab services stop speedtest-tracker-phpfpm-speedtest-tracker`.
2. Restore both folders from your backup.
3. Copy `/var/backup/speedtest-tracker/database.sqlite` to
   `/var/lib/speedtest-tracker/storage/database/database.sqlite`, owned by
   `speedtest-tracker:speedtest-tracker`, and delete any `database.sqlite-wal`,
   `database.sqlite-shm` or `database.sqlite-journal` beside it.
4. Start `phpfpm-speedtest-tracker.service`.

<!-- manifest:start -->
<!-- Made from homelab-stack.json. Change the manifest, not these lines. -->

Speedtest Tracker internet speed and uptime monitor.

## Services

- [Speedtest Tracker](https://speedtest-tracker.dev) (`phpfpm-speedtest-tracker.service`): Self-hosted internet performance tracking application that runs speedtests using Ookla's Speedtest service.
- [nginx](https://nginx.org) (`nginx.service`)

## Grants

You approve each of these before the stack starts.

- Route: `speedtest.<your domain>` to port 8080 in the stack. Speedtest Tracker web interface and API.

## Variables

| Name | Kind | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `SPEEDTEST_SCHEDULE` | env | no |  | Cron expression for scheduled speed tests in the host's time zone, such as 0 */6 * * *. Unset, scheduled tests are off. |
| `SPEEDTEST_SERVERS` | env | no |  | Comma-separated Ookla server IDs to test against. Unset, Ookla picks a nearby server. |
| `PRUNE_RESULTS_OLDER_THAN` | env, number | no |  | Delete results older than this many days. Unset or 0 keeps all results. |
| `PUBLIC_DASHBOARD` | env, boolean | no |  | Set to true to let visitors view the dashboard without signing in. Defaults to false. |
| `ADMIN_EMAIL` | env | no |  | Email address for the initial admin account (defaults to admin@example.com). Read only on the first start. |
| `ADMIN_PASSWORD` | secret | no |  | Password for the initial admin account. Unset, the stack makes a random one at the first start and writes it to /var/lib/speedtest-tracker/first-admin-password. |

## Backup

The stack recommends these folders. None is backed up until you add it to a backup.

- Database copy: `/var/backup/speedtest-tracker` in the stack.
- Speedtest Tracker data: `/var/lib/speedtest-tracker` in the stack.
  - Without `/storage/database/database.sqlite*`. The live database. The database copy covers it.
  - Without `/storage/framework/**`. Sessions, caches and compiled views it makes again.
  - Without `/storage/logs/**`. Logs; Speedtest Tracker logs to the journal.
  - Without `/cache/**`. Laravel's caches, made again at start.
  - Without `/.config/**`. Ookla CLI state, made again on the next run.
  - Without `/first-admin-password`. Initial password file, removed after you change the password.

A backup run starts `speedtest-tracker-dump.service` in the stack and waits for it before it copies.

## Health

An update is kept when all of this holds, and rolled back when it does not.

- `phpfpm-speedtest-tracker.service` is active.
- `speedtest-tracker-queue-worker.service` is active.
- `nginx.service` is active.
- Port 8080 answers at `/api/healthcheck`.

Manifest version 1.1, built with nixpkgs `nixos-unstable`. Runs on [homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

<!-- manifest:end -->

## License

MIT, see [LICENSE](LICENSE). Speedtest Tracker is MIT; the bundled Ookla
`speedtest` CLI is unfree.
