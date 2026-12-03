---
title: "App databases are reviewed tenants of a shared server"
status: accepted
date: 2026-10-19
authors: [shinzui]
related:
  - docs/plans/202-host-per-app-databases-on-shared-postgresql-and-clickhouse-servers.md
  - docs/improvement-requests/shared-database-servers-with-per-app-databases.md
  - docs/adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md
  - docs/adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md
  - docs/adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md
  - docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md
---

# ADR 30 — App databases are reviewed tenants of a shared server

## Status

Accepted on 2026-10-19 with [EP-202](../plans/202-host-per-app-databases-on-shared-postgresql-and-clickhouse-servers.md),
which answers [IR-29](../improvement-requests/shared-database-servers-with-per-app-databases.md).

Amended on 2026-11-11 by [ADR 37](0037-an-app-may-own-its-database-and-nagare-keeps-apps-apart.md) for app-owned databases.

Amended on 2026-12-02 by [EP-290](../plans/290-restore-one-app-database-from-its-server-s-chain-and-stop-the-per-app-postgresql-dump-schedule.md)
under [MasterPlan 40](../masterplans/40-make-scheduled-database-backups-incremental.md): the
scheduled recovery points of an app database on a PostgreSQL chain server belong to the server
(see the amendment below).

## Context

Until v0.6.6 each managed database was its own server: one StatefulSet, volume, Service and one
shared administrator credential, bound directly by every app that named it. Its scheduled backup
covered only the server's initial database. An intranet with many small apps needs one PostgreSQL
and one ClickHouse server shared between them, with each app confined to its own data and its
backups restorable on their own.

## Decision

- **An app database is its own standalone scope**, `appdb-<key>`, that references an accepted
  server scope ([ADR 22](0022-compose-independent-resource-scopes-through-a-typed-inventory.md)).
  It holds two credential Secrets (`<name>-runtime`, `<name>-migration`), two database users,
  one member per logical database, and its own backup bundle. It is provisioned, rotated and
  retired without revising the server or any app.
- **A server is direct or shared, never both.** A workload binds an app database through
  `appDatabases`, which injects only `<name>-runtime`; planning refuses to bind a shared server
  directly and to place an app database on a directly bound server.
- **The declaration is the authority for users and grants.** Grants are explicit lists (never
  `ALL`, whose expansion varies by engine version) and belong to the logical-database member.
  Observation classifies the catalog; access Nagare never grants is refused as drift, not
  revoked. Passwords live only in the retained Secrets: PostgreSQL SCRAM verifiers and ClickHouse
  `sha256_hash` values are computed client-side, so no password reaches a server log.
- **Credential changes are forward-only reviewed operations.** Rotation writes the Secret first,
  then the user, and runs once per review. An existing user whose password differs from its
  Secret is never re-passworded silently; rotation is the reviewed exit. Retirement is a revision
  that turns logins and grants off and keeps databases and Secrets; dropping them is not offered.
- **Backups belong to the app database.** Its signed schedule `nagare-appdb-<name>` dumps with
  the migration credential into `app-databases/<namespace>/<name>/`. Backups hold data and
  object ACLs, never roles or password hashes; the receipt's signed metadata binds the
  declaration digest. A restore runs as the server administrator into scratch names, or, after a
  server rebuild, into the re-applied empty databases, refusing any database that holds data.

## Consequences

- One server per engine serves many apps, and an app's compromise is confined to its own
  databases on that server.
- The server's own backup still covers only its initial database. Recovering a shared server is
  three steps: the server, then each app database re-applied (absent logical databases rebuilt
  `--fresh`), then each app database's backup restored with `--rebuilt`.
- A workload still binds at most one database per engine, since bindings inject fixed variable
  names.
- Turning on SQL access management changes the ClickHouse pod template, so existing ClickHouse
  servers restart once on their next reviewed apply.
- The persisted form of a grant belongs to the server: Nagare's ClickHouse servers turn on
  `access_control_improvements.enable_read_write_grants`, so the migration user's `WRITE ON FILE`
  survives a restart as written. The `READ` that a legacy-stored entity reloads is the one
  engine-derived privilege every user-access block revokes. It is never drift
  ([EP-209](../plans/209-keep-the-clickhouse-migration-file-grant-write-only-across-a-server-restart.md),
  BUG-7).
- Moving an existing direct consumer onto an app database is an explicit data migration, not a
  rebinding.
- Backup and restore Job pods label themselves `nagare.dev/database-job`, never the
  `nagare.dev/database` label a server's Service selects, so no Job pod becomes a database
  endpoint while it runs.

## Amendment — 2026-12-02: a PostgreSQL chain server's points cover its app databases

On a PostgreSQL server whose accepted schedule is the chain producer (PostgreSQL 17 or later,
EP-289), the server's physical points hold every app database on it, so they are the app
databases' scheduled recovery points:

- An app database is covered once its server's accepted CronJob is the chain producer. Its own
  schedule `nagare-appdb-<name>` is rendered with `suspend: true`, outside the schedule revision,
  so runs not yet ingested stay current, and it stays the template of `db app-database backup`.
  Its dumps and on-demand runs keep this ADR's form and bucket prefix.
- `db app-database restore` and `restore-rebuilt` also take a chain point of the server: the Job
  restores the chain into a scratch server, dumps only the app's database (with its role file
  for an app-owned database) and loads it exactly as the app database's own run. A point taken
  before the app database existed refuses, naming the database.
- The status row of a covered app database carries its server's grade and names the server;
  the lifecycle worker does not grade it separately.
- The points contain every app's data, roles and password verifiers, which amends "never roles or
  password hashes" for these points. They are reachable only by the operator, and a restore
  extracts one app's database. An app database's data leaves the backups when the server's
  points age out of retention and the bucket's noncurrent window, the same horizon its own dumps
  had.
- Recovering a shared chain server keeps the three steps above. The server's own restore loads
  only its initial database, and each app database's `restore-rebuilt` loads its database from
  the server's point, verified with the server's escrow.
- ClickHouse app databases are unchanged: each keeps its own schedule, of fulls only.
