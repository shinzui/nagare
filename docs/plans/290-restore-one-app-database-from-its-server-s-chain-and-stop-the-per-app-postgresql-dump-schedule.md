---
id: 290
slug: restore-one-app-database-from-its-server-s-chain-and-stop-the-per-app-postgresql-dump-schedule
title: "Restore one app database from its server's chain and stop the per-app PostgreSQL dump schedule"
kind: exec-plan
created_at: 2026-12-02T08:10:09Z
intention: "intention_01m8twf070ebs8rjk7gd4cwfcr"
master_plan: "docs/masterplans/40-make-scheduled-database-backups-incremental.md"
provenance:
  created_by:
    model: "claude-fable-5-2"
    harness: "claude-code"
    at: 2026-12-02T08:10:09Z
  revisions:
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-12-03T06:44:19Z
      mode: "implement"
      note: "M1: app-database restore from the server's chain"
---

# Restore one app database from its server's chain and stop the per-app PostgreSQL dump schedule

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

Each app database on a shared PostgreSQL server runs its own full `pg_dump` every 15 minutes.
That is the cost IR-56 reports
(`docs/improvement-requests/make-scheduled-database-backups-incremental.md`): one 5.6 GB app
database on the Labs intranet wrote 425 GB a day. Plan 289
(`docs/plans/289-back-up-and-restore-a-postgresql-server-as-a-daily-full-plus-incremental-base-backups.md`)
gives the server an incremental physical chain that already contains every app database on it.

After this plan, an app database on a PostgreSQL 17 or later server takes its scheduled
recovery points from its server's chain. Its own schedule stops firing and remains only as the
template for an on-demand backup. An operator restores one app database from a server point with
the command used today,
`nagarectl db app-database restore NAME --backup-id RUN_ID --restore-id ID --save-plan DIR`,
and gets that app's data in scratch databases and nothing belonging to any other app.
`nagarectl server status` shows each such app database with its server's freshness. To see it
working, run `just local-app-database-smoke CONTEXT`: with two apps on one server, it restores
one from the server's chain and checks that the other app's tables are absent from the scratch
database.

This is the third child of MasterPlan 40
(`docs/masterplans/40-make-scheduled-database-backups-incremental.md`) and meets IR-56's AC-3.
ClickHouse app databases are not touched here; plan 291 covers them.


## Progress

- [x] M1: `db app-database restore` accepts a run of the server's chain and renders a restore
  Job that materializes the chain, dumps only this app's databases (and, for an app-owned
  database, its role file) and loads them through the unchanged load step, into scratch names or
  with `--rebuilt` into the re-applied empty databases. Evidence: render and refusal tests.
  (2026-12-02) The command looks for the run among the app database's own accepted runs, then
  among its server's accepted chain points. Three tests in
  `cli/nagarectl/test/Nagare/Test/Backup/ChainRestore.hs` pass:
  - The compile test, for both ownerships: the Job pins the server's three links, is ordered
    after each link's ingestion, and dumps only `alpha` with `pg_dump -Fc`, plus the role-file
    tar for an app-owned database; the scratch volume is 3Gi.
  - The refusal test: a missing full, a server point passed as the app's own run, another
    server's point, another incarnation into scratch, and a logical run are refused; the
    previous incarnation into `--rebuilt` compiles.
  - The dump test, run against fake tools: it leaves the custom dump, or the tar of the dump and
    `roles.json`, and a point without the database exits 5, naming the point and the database.
- [x] M2: `db app-database restore-rebuilt` accepts a server chain point verified with the
  server's escrowed key. Evidence: rebuild tests. (2026-12-02) With no `--escrow`, the command
  tries the app database's escrow and then the server's
  (`backup-signing/<ns>-<server>.sops.yaml`). A server escrow verifies the point and its bases
  at `databases/<server>/`. The test "EP-290: a rebuilt server's app database loads a server
  point its server's escrow verified, into its declared database only" checks the load into
  `alpha` behind the empty-database refusal. The escrowed point is refused into scratch and
  without its full.
- [x] M3: a covered app database's schedule is rendered suspended as an on-demand template,
  `server status` grades the app database from its server's chain, and
  `db app-database backup` still produces a signed logical dump. Evidence: unit tests and the
  status text. (2026-12-02) An app database is covered when its server's accepted schedule is
  the PostgreSQL chain producer, so re-planning the app database before its server keeps its
  dumps.
  - `cli/nagarectl/test/AppDatabaseScheduleSpec.hs`, the schedule test: a covered app
    database's CronJob has `suspend: true` and otherwise the bytes and revision a firing schedule
    has, and quiesce then resume leave it suspended. On PostgreSQL 16 and on ClickHouse the
    schedule is unchanged.
  - The same module, the status test: the row carries the server's grade with "; from server
    smoke-pg", fails when the server breaches, and reads as retired only after retirement.
  - `EventsBackupSpec`: the lifecycle worker still collects a covered schedule's runs but emits
    no freshness change for it.
  - The on-demand backup test (IR-31 AC-5) passes with the PostgreSQL 18 server, which is now
    covered.
  - The quiesce, retirement (F131) and drain-ordering tests of a firing PostgreSQL schedule now
    use a PostgreSQL 16 server.
- [x] M4: the app-database smoke passes on a local context with the cross-app check, and ADR 30,
  ADR 37 and the user pages are updated. Evidence: the smoke's summary lines. (2026-12-02) On
  the disposable `ep40` context with nagarectl at 400037aa, run s1203070536 passed. It
  resumed once at step 5b after a ClickHouse memory-limit failure in IR-32's probe, which this
  plan does not touch:

  ```text
  07:22:03 app-database smoke: EP-290: alpha-pg restored from smoke-pg's chain point bb634d61-2e18-4904-97cf-59e46011b7df: its newest row and none of beta-pg's
  07:26:52 app-database smoke: F132: status grades all four app databases' recovery points, beta-ch retired; alpha-pg has no runs past policy
  app-database smoke: PASS
  ```

  Step 7c also asserts that `alpha-pg`'s own schedule is suspended. Step 8 asserts that its
  status row ends `; from server smoke-pg`. ADR 30 and ADR 37 have amendments, and the
  capability page, `docs/user/managed-databases.md`, the runbook's "App databases on a rebuilt
  server" and the user log are updated.


## Surprises & Discoveries

(None yet.)


## Decision Log

- Decision: A covered app database keeps its CronJob, rendered with `suspend: true`, instead of
  losing it.
  Rationale: The on-demand backup (`db app-database backup`, EP-205) submits the schedule's own
  Job template byte for byte and signs with the schedule's key. Keeping the object keeps that
  command, its receipts, its key escrow and the restore of every dump already accepted. The
  schedule revision does not cover `suspend`, so earlier runs stay current.
  Date: 2026-12-02

- Decision: An app database's freshness is its server's freshness.
  Rationale: A physical point of the server contains every database that existed when it was
  taken. A separate per-database signal would need the producer to sign the database list, and
  the receipt's metadata is fixed by the CronJob's bytes. A restore of a point taken before the
  app database existed fails in the Job with a message naming the database and the point.
  Date: 2026-12-02

- Decision: Scheduled recovery points of a PostgreSQL app database belong to the server, and
  contain every app's data, roles and password verifiers.
  Rationale: See MasterPlan 40's Decision Log. Backups are reachable only by the operator, a
  restore extracts one app's databases, and data ages out with retention as it does today. This
  amends ADR 30 ("Backups belong to the app database", "never roles or password hashes").
  Date: 2026-12-02

- Decision: a covered schedule keeps `pg_dump -Fc` as it is; it gains no `-Z0`.
  Rationale: `-Z0` changes the CronJob's bytes and so its revision, which would make every run
  not yet ingested stale. A suspended schedule runs only on demand, so the double compression
  costs almost nothing.
  Date: 2026-12-02

- Decision: an app database is covered when its server's accepted CronJob is the PostgreSQL
  chain producer, not when the server's version would select one.
  Rationale: the app database's dumps stop at its re-plan. Reading the accepted schedule means
  that happens only after the server's chain schedule is accepted, whatever order the two are
  re-planned in.
  Date: 2026-12-02


## Outcomes & Retrospective

A PostgreSQL app database on a server that takes chain backups now relies on the server's points.
Its own schedule stays suspended as the on-demand template, its status takes the server's grade,
and `restore` and `restore-rebuilt` load one app's database from a server point. A point taken
before the app database existed is refused. The local smoke proves this end to end. A
re-planned app database picks the coverage up only after its server's chain schedule is
accepted, so no dump stops early. The intranet rollout and the VM-loss drill remain with EP-5.
The ownership and erasure change is now in ADR 30 and ADR 37's amendments.


## Context and Orientation

Terms. A *shared server* is a managed PostgreSQL server that apps do not bind directly. An *app
database* is a reviewed tenant of it (scope `appdb-<key>`): one or more logical databases, users
and Secrets for one app. It is *declared-access* (Nagare creates a runtime and a migration user
and applies declared grants) or *app-owned* (the app has one owner login and manages its own
roles; PostgreSQL 18 or later only). A *run* is one execution of a backup schedule, identified
by its Job's UID; an *accepted* run has been ingested by a reviewed plan; a *chain point* is a
run that depends on earlier runs back to a full. A *covered* app database, a term this plan
introduces, is one on a server whose schedule is the chain producer.

What plan 289 provides and this plan uses: the function
`Nagare.Inventory.Database.scheduledProducer` that says whether a server gets the chain
producer (PostgreSQL 17 or later); server chain runs under `databases/<server>/<run>.pgchain.tar`,
accepted with chain attributes; and, in `cli/nagarectl/src/Nagare/Database/Restore.hs`, the
chain form of a restore Job's first stage. That form downloads and verifies every pinned link,
runs `pg_combinebackup`, starts a private PostgreSQL inside the Job, and dumps one named
database into `/dump` for the load step. Chains are resolved with
`Nagare.Inventory.BackupChain.resolveChain` from plan 288
(`docs/plans/288-let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain.md`).

How app databases are backed up and restored today, under `cli/`:

- `nagare-core/src/Nagare/Database/AppDatabase/Backup.hs` renders the schedule
  `nagare-appdb-<name>`, writing to `app-databases/<namespace>/<name>/`.
  `nagare-core/src/Nagare/Database/Backup.hs` (`appDatabaseDumpShell`, line 609) runs
  `pg_dump -Fc` with the migration credential, or for an app-owned database as the server
  administrator together with a role file (`roles.json`, from
  `Nagare.Database.AppDatabase.Sql.renderRoleFile`), tarred with the dump. The upload step then
  runs `gzip -9` over the already compressed dump.
- `nagare-core/src/Nagare/Inventory/AppDatabase.hs` (around line 244) compiles that schedule
  into the app database's scope.
- `nagarectl/src/Nagare/Inventory/AppDatabaseRestore.hs` compiles a restore. `ScratchTarget`
  loads into `<db>_restore_<ID>` beside the live databases; `RebuiltTarget` loads into the
  declared databases, which must be empty. The run must be an accepted run of this app
  database's scope under its own key prefix (lines 181 to 186 and 277 to 284). Scratch creation
  re-applies the declared grants; an app-owned restore validates and applies the role file
  (`appOwnedRestoreShell`, line 404).
- `nagarectl/app/Nagare/Cli/Data/AppDatabase.hs` runs `db app-database restore`, `backup`,
  `backup-receipts` and `restore-rebuilt`. The last verifies a run with the escrowed signing key
  at `$XDG_CONFIG_HOME/nagare/cluster-secrets/<context>/backup-signing/app-databases/<ns>-<name>.sops.yaml`
  and requires that the target was created by a converged rebuild.
- `nagarectl/src/Nagare/Inventory/AppDatabaseBackup.hs` compiles the on-demand backup from the
  accepted schedule's Job template.
- `nagarectl/app/Nagare/Cli/Data/ScheduledReceipts.hs` (lines 159 to 190) builds the
  `server status` rows. An app database whose schedule is suspended is reported as retired, or
  as quiesced when its scope records quiesced roles, and is not graded.
  `nagare-core/src/Nagare/Events/BackupSources.hs` resolves the schedules the lifecycle worker
  watches.

Relevant decisions. ADR 30
(`docs/adr/0030-app-databases-are-reviewed-tenants-of-a-shared-server.md`) says backups belong to
the app database, hold no roles or password hashes, and that recovering a shared server is three
steps: the server, each app database re-applied, then each app database restored with
`--rebuilt`. ADR 37
(`docs/adr/0037-an-app-may-own-its-database-and-nagare-keeps-apps-apart.md`) says an app-owned
database's backup carries the roles the app created, and that an app's role may hold privileges
on its own scratch restores. ADR 28
(`docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md`)
sets the hourly objective and notes that pruned data lingers 30 days as a noncurrent object.


## Plan of Work

**M1, restore from the server's chain.** In `Cli/Data/AppDatabase.hs`, resolve `--backup-id`
first among the app database's own accepted runs (unchanged path) and then, for a covered app
database, among its server's accepted chain runs. For a server run, resolve and verify the chain
exactly as plan 289's `db restore` does, and refuse if the server's recorded StatefulSet or
volume UID differs from the run's, unless the target is `--rebuilt`. In
`AppDatabaseRestore.hs`, accept a server chain source and compile the chain form of the first
stage with this app's logical database names. Its dump step must leave in `/dump` exactly what
the single-archive download leaves today: for a declared-access database the custom-format dump;
for an app-owned database `backup.dump` and `roles.json`, the latter produced by running the
`renderRoleFile` query against the private PostgreSQL, where the roles and their verifiers are
present. The load shells (`appOwnedRestoreShell` and the declared-access shell) do not change,
so grants, role-file validation and the refusals that protect other apps apply as before. The
private PostgreSQL is never reachable from outside the Job's pod, and the Job deletes its
scratch volume with the pod.

**M2, restore after a rebuild.** `db app-database restore-rebuilt NAME --backup-id RUN
--escrow FILE` accepts a server chain point when the app database is covered. The key that
signed it is the server's schedule key, so the escrow file is the server's
(`…/backup-signing/<ns>-<server>.sops.yaml`), and the lineage check is against the server's
rebuilt incarnation and its predecessor. Verification walks the chain with that key as plan
289's `db restore-rebuilt` does. ADR 30's three steps keep their order; each `--rebuilt` restore
names the same server point.

**M3, the schedule and the status row.** In `AppDatabase/Backup.hs`, when the server is covered,
render the PostgreSQL schedule with `spec.suspend: true` and dump with `pg_dump -Fc -Z0`, so the
upload's gzip is the only compression pass. ClickHouse bytes do not change. In
`Inventory/AppDatabase.hs`, pass coverage (from `scheduledProducer` on the server found in the
snapshot) to the renderer. In `Cli/Data/ScheduledReceipts.hs`, a covered app database that is
neither retired nor quiesced is graded with its server's chain grade, and its detail names the
server, for example:

```text
labs/kotei-pg  Recovery-point freshness: healthy; age=412s; objective=hourly; from server labs-postgres
```

Its retention row keeps counting its own accepted logical runs past policy until they are
pruned. The policy always keeps the newest, so one final dump per app database remains; say so
in the user page. Make `BackupSources.hs` leave a covered app database's idle schedule out of
the lifecycle worker's freshness events. Check that `db app-database quiesce` and `resume`
leave a covered database's schedule suspended, and that `db app-database backup` on a covered
database submits the template and produces a run that ingests and restores through the
unchanged path.

**M4, confirmation and documents.** Extend `scripts/local-app-database-smoke.sh`: after its two
PostgreSQL app databases have data, trigger server chain runs
(`kubectl create job --from=cronjob/nagare-dbbackup-<server>`), ingest them, restore one app
database from the newest into scratch, compare a row count with the live database, and assert
that no table of the other app exists in the scratch database. Amend ADR 30 and ADR 37 with the
ownership change and with how erasure applies: an app database's data leaves backups when the
server's points age out of retention and the bucket's noncurrent window, the same horizon as
today. Update `docs/capabilities/app-databases-on-shared-servers.md` (lines 80 to 84),
`docs/user/managed-databases.md` (the section "Backups and restore") and
`docs/runbooks/inventory-operations.md` ("App databases on a rebuilt server").


## Concrete Steps

From the repository root in the dev shell:

```bash
just gate-commit                       # before each Haskell commit
just mutation-check HEAD <base>        # before landing; ScheduledIngest and Restore records apply
just gate-fast
just local-app-database-smoke <local context name>
```

The smoke needs a bootstrapped `mode=local` context (`docs/user/local-development.md`). An
existing app database becomes covered by re-planning its scope after its server has been
re-planned under plan 289 (`nagarectl inventory plan` of the app database's declaration, then
`inventory apply`); the review shows one CronJob update.


## Validation and Acceptance

Unit tests in `cli/nagarectl/test/AppDatabaseSpec.hs`, `AppOwnedDatabaseSpec.hs` and
`cli/nagarectl/test/Nagare/Test/Backup/`:

- A restore of a covered app database from a server chain run renders the chain first stage
  with only that app's database names, and the unchanged load step.
- It refuses a run of another server, a chain with a pruned or missing link, and a server
  whose UIDs changed (without `--rebuilt`).
- A covered PostgreSQL app database's CronJob has `suspend: true`; the same declaration on a
  PostgreSQL 16 server, and every ClickHouse app database, render the bytes they rendered before.
  The fixtures in `cli/nagarectl/test/fixtures/app-database/` that must re-encode identically
  still do.
- The status row of a covered app database carries the server's grade, and a broken server
  chain makes every covered app database's row unhealthy.

Native acceptance, IR-56 AC-3: the smoke restores one of two app databases from a chain point
into scratch; its data matches the point and the scratch database contains no table of the other
app.


## Idempotence and Recovery

Restores write only to new scratch names or to empty rebuilt databases and refuse otherwise, so
a failed restore is planned again under a new restore id. Suspending a schedule deletes nothing:
every accepted logical run stays restorable and prunable. Re-planning a covered app database
back onto a server that lost coverage (for example after reverting plan 289's selection) renders
the schedule unsuspended again. The step with consequence is the first apply that suspends the
dumps; do it only after `server status` shows the server's chain healthy.


## Interfaces and Dependencies

Requires plan 289 complete: the selected chain producer, accepted chain runs, the chain first
stage in `Nagare.Database.Restore` and `Nagare.Inventory.Database.scheduledProducer`. Requires
plan 288's `Nagare.Inventory.BackupChain.resolveChain`.

Provides to plan 292
(`docs/plans/292-prove-incremental-recovery-points-with-a-vm-loss-drill-and-roll-them-out-to-the-intranet.md`):
per-app restore from a server chain, in scratch and rebuilt forms, and the covered status row.

Shares `cli/nagare-core/src/Nagare/Database/AppDatabase/Backup.hs` with plan 291, which changes
only the ClickHouse branch.
