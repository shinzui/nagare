---
id: 291
slug: make-clickhouse-scheduled-backups-incremental-with-native-base-backups
title: "Make ClickHouse scheduled backups incremental with native base backups"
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
      at: 2026-12-02T12:17:27Z
      mode: "implement"
      note: "M1-M3 done; M4 selection and documents done, local drill blocked by the k3d foundation refusal"
---

# Make ClickHouse scheduled backups incremental with native base backups

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

A managed ClickHouse server and every ClickHouse app database are backed up by a full
`BACKUP DATABASE … TO File(…)` every 15 minutes, then gzipped and uploaded. The cost of each
run is the size of the data, the defect IR-56 reports for every engine
(`docs/improvement-requests/make-scheduled-database-backups-incremental.md`).

After this plan, a ClickHouse schedule takes one full a day and, between fulls, increments made
by ClickHouse itself with `SETTINGS base_backup`, which store only the data parts the base does
not have. Restores use the same commands as today (`nagarectl db restore`,
`db app-database restore`, `db restore-rebuilt`) and work from an increment. To see it working,
run `scripts/clickhouse-drill.sh` on a local context: after a full and two increments, the
second increment's object is a small fraction of the full's, and a scratch restore from it has
the rows inserted just before it.

This is the fourth child of MasterPlan 40
(`docs/masterplans/40-make-scheduled-database-backups-incremental.md`).


## Progress

- [x] M1 (2026-12-02, prototype; promoted): on `clickhouse/clickhouse-server:26.8`
  (26.8.52.10) in Docker, a full and increments made by hand with `base_backup` restore
  correctly into a scratch database. Answers, from three scripted runs:
  1. Yes. A zip increment against a zip full: 9 KiB after 20,000 rows, against a 44 MiB full.
  2. Yes. A base holding only the full's `.backup` index (2.8 KB, as a zip or as a directory
     backup with every data file deleted) makes increments of the same size (61 KB) as the
     whole full does. A `structure_only` base does not: its increment was the full's size.
  3. `RESTORE` looks for the base at the name the increment recorded and fails with
     `BACKUP_NOT_FOUND` when it is gone; `SETTINGS base_backup = File('<other>')` on the
     `RESTORE` points it elsewhere and restores every row.
  4. Yes, every row (3,040,000), but see Surprises: a merge that rewrites the full's parts
     makes the next increment as large as the full.
  The producer and restore path below, run by hand: a directory full tarred for upload
  (60 MB), then reduced to its `.backup` on the server's volume; an increment against it
  (150 KB tarred); both extracted under restore names and restored with `base_backup` naming
  the full gave the 2,030,000 rows recorded before the increment; the full alone gave
  2,000,000.
- [x] M2 (2026-12-02): the chain producer renders for a server and for an app database, signs
  version 6 receipts, and is not yet selected. Evidence: `Nagare.Test.Backup.ClickHouseChain`
  runs the rendered containers against a directory store, a directory volume and a fake
  `clickhouse-client`: a full keeps only its `.backup` and `head.json`; later runs are
  increments on it signing its receipt digest; a replaced source, a head naming another
  digest, a full past its interval, a lost index and a refused increment each take a full;
  an app database backs up all its databases and its receipts parse against the app-database
  expectation; a corrupted read-back stores no receipt and keeps the head. Native run of the
  rendered Job against `clickhouse-server:26.8` and MinIO: a 25.9 MB full and increments of
  8 KB and 13 KB, the volume holding only `head.json` and the full's `.backup`; each
  increment restored from the uploaded archives with the full named by `base_backup` gave the
  row count recorded before it (2,030,000 and 2,060,000).
- [x] M3 (2026-12-02): scratch and rebuilt restores of a server and of an app database accept a
  chain point. The Job downloads the pinned links, the loader extracts them beside the server
  under `backups/nagare-restore-<scratch>/` (`nagare-rebuild-<id>/` for a rebuilt app
  database), restores the point with the full named by `base_backup` and removes the
  directory; a ClickHouse restore needs no scratch volume. The app-database commands resolve
  the full from accepted ingestions, or with the escrowed key for `restore-rebuilt`, and refuse
  a pruned run or base. Evidence: `Nagare.Test.Backup.ClickHouseChainRestore` (a server point
  pins both links and loads on the full; a chain of one loads the full alone; a point without
  its full, a full of another incarnation and a point named as the full's base are refused; the
  rebuilt server form refuses a server holding data; an app database's point restores into
  scratch and rebuilt names on its full and is refused without it). Native run of the
  rendered server Jobs against `clickhouse-server:26.8` and MinIO, on the M2 archives: the
  scratch restore and the rebuild of an empty second server each gave the 2,060,000 rows
  recorded before the point and left no extracted directory; the app-database statement
  restoring two databases from an increment on its full gave both databases' counts.
- [x] M4: ClickHouse schedules are given the chain producer; the ClickHouse drill and the
  app-database smoke pass on a local context; documents updated. Evidence: their summaries.
  - [x] (2026-12-02) Selection: every ClickHouse server and every ClickHouse app database is
    rendered with the chain producer, and an accepted logical schedule is reviewed into it
    alone. Evidence: `scheduledProducer ClickHouse` is the chain producer and renders the
    chain CronJob; the prune-removal review of a server whose accepted schedule is the
    `.zip.gz` dump yields the chain schedule and nothing else; an app database's schedule
    expects `chchain.tar.gz`, and its ingested full restores as a chain of one.
  - [x] (2026-12-02) Documents: user guide (producer, volume space, merges, by-hand recovery
    of a chain point), managed databases, capability limits, runbook inventory, ADR 43
    amendment. The by-hand recovery was run as written against `clickhouse-server:26.8`
    and restored the point's 50,123 rows.
  - [x] (2026-12-02) ClickHouse drill, on a disposable local context bootstrapped from
    00524e55 (the operator's `local` context has no accepted platform foundation):
    `scripts/clickhouse-drill.sh` on `ep291-ch3` passed. The scheduled run is the full
    (3,939,481 bytes with 300,000 bulk rows); after 10,000 more rows each, the two
    increments are 141,439 and 282,051 bytes (the second 7.2% of the full, both based on the
    full). Both ingested in one review; `db restore` of the second pinned the chain
    full,second and its scratch database held 320,000 bulk rows and the three probe rows, the
    values before that run, with no `nagare-restore-` directory left on the volume.
    `server status` graded it `healthy`; with the full's object deleted, `unhealthy; …
    point a7247c1a-… depends on missing run 6a2d3a0c-…`.
  - [x] (2026-12-02) App-database smoke on the same context: PASS. Its first run found every
    app-database increment refused (see Surprises); with app databases taking fulls, step 8a's
    fresh `zeta` schedule ran a second time with no increment attempted and that run heading
    its chain, and steps 7 and 8 restored and graded alpha-ch's runs. The smoke's `zeta`
    configuration gained the `ownership` field the DSL now requires.


## Surprises & Discoveries

- The app-database producer's increments were all refused by ClickHouse and retaken as fulls,
  and every run still succeeded, so only the app-database smoke's chain check saw it; the native
  harness had run as the admin user. Evidence: `nagare-appdb-alpha-ch-s1202203915-i` logs
  `ACCESS_DENIED … READ ON FILE` then `incremental backup refused; taking a full`. It led to
  the decision that app databases take fulls.

- A merge that rewrites the full's parts makes the next increment as large as the full. After
  `OPTIMIZE TABLE … FINAL`, an increment against the full was 44 MiB against the full's
  44 MiB. Ordinary background merges of new parts did not: with 60 small inserts between four
  runs, increments stayed at 127 to 142 KB. Correctness is unaffected; a full a day bounds the
  cost. Evidence: M1's second and first runs.
  Date: 2026-12-02


## Decision Log

- Decision: A ClickHouse app database's runs are all fulls, stored as chains of one; its
  schedule's full interval is zero, so the source names no base and no increment is tried.
  Rationale: the app-database smoke showed every increment refused (`Code: 497 … READ ON FILE`)
  and silently retaken as a full. The producer runs as the app's migration user, whose `FILE`
  grant is write-only (ADR 30, EP-209) so no app reads another's backups; an increment must
  read its base. Granting `READ ON FILE` or running as the server's admin would cross that
  boundary. Cost is what it was before this plan; the server's own schedule, which backs up its
  `default` database, keeps increments.
  Date: 2026-12-02 (operator)

- Decision: Every increment's base is the chain's full, so a chain is at most two runs deep.
  Rationale: M1 found that an increment on an increment works and a four-deep chain restores,
  but under background merges increments against the previous run were no smaller than
  against the full (127 to 142 KB each). A two-run chain restores with two downloads and loses
  one point, not the rest of the day, when an increment is damaged. A full a day bounds the
  growth.
  Date: 2026-12-02 (rationale revised after M1)

- Decision: The server's volume keeps only the full's `.backup` index, as a directory backup
  whose data files the dump step deletes once the full is uploaded.
  Rationale: M1 showed the index alone (kilobytes) makes increments as small as the whole full
  does, so no second copy of the data is kept beside the server. Backing up straight to object
  storage with `S3(…)` stays out: it needs static S3 keys, and a cloud context reaches GCS with
  the node's identity. Supersedes keeping the whole full on the volume.
  Date: 2026-12-02

- Decision: Each run is a directory backup uploaded as one gzipped tar,
  `<prefix><run>.chchain.tar.gz`; a restore extracts the links under restore names and names
  the full with `RESTORE … SETTINGS base_backup`.
  Rationale: Deleting a full's data files to keep its index needs a directory backup; the
  server image has no tool that writes a zip. A directory holds ClickHouse's LZ4 part files,
  which deflate still shrinks by about half (the zip full was 44 MiB of 97 MiB), so the tar is
  gzipped as the logical producer's archive is. Naming the base on `RESTORE` means a restore
  never places a file at the live chain's paths. Supersedes uploading the zip without gzip.
  Date: 2026-12-02


## Outcomes & Retrospective

ClickHouse servers now back up as a daily native full and increments based on it, each run a
signed `chchain.tar.gz`; the volume keeps only the full's index, a chain is two runs deep, and
restore, rebuild, escrow and grading follow it. On the disposable local context the second
increment was 7.2% of the full, its scratch restore held the rows recorded before it, and
deleting the full made `server status` name it. ClickHouse app databases take a full every run
in the same format, because their migration user may only write backup files (ADR 30); the
server's own schedule, of its `default` database, takes increments. Remaining: plan 292's
measurement and drill. The ClickHouse specifics, including the app-database decision, are in
ADR 43's amendment.

## Context and Orientation

Terms. ClickHouse stores a table as immutable *parts*; new data arrives as new parts and
background *merges* replace several parts with one. `BACKUP DATABASE d TO File('x.zip')` writes
an archive under the server's backups directory. With `SETTINGS base_backup = File('b.zip')` it
writes only files that `b.zip` does not already contain, and a `RESTORE` from the increment
reads the base as well. A *run*, *receipt*, *accepted* run, *chain* and *full* are defined in
`docs/plans/288-let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain.md`,
which this plan requires complete: it provides the version 6 receipt whose `chain` object names
`full`, `base`, `baseReceipt` and `state`, and chain-aware ingestion, grading and retention.

What the ClickHouse documentation states and does not state (read 2026-12-02 at
`https://clickhouse.com/docs/operations/backup`). Stated: the `base_backup` syntax for `Disk(…)`
and `S3(…)` destinations, with zip archives as both base and increment; "the base backup must be
kept available to restore from any incremental backup"; one `BACKUP` and one `RESTORE` run at a
time by default; `system.backups` reports `status`, `base_backup_name`, `num_files` and
`total_size`. Not stated: an example with `File(…)`; whether making an increment reads the
base's data or only its metadata; whether an increment may be the base of another; how `RESTORE`
finds the base and whether `base_backup` may be given to `RESTORE` to point elsewhere. M1
answers these on the version Nagare ships.

How things are today, under `cli/`:

- `nagare-dsl/src/Nagare/Dsl/Database/Render.hs` and `nagare-dsl/src/Nagare/Dsl/Database.hs`
  render the server: image `clickhouse/clickhouse-server:<version>`, default `26.8`, data at
  `/var/lib/clickhouse` on the claim `nagare-db-<name>-data`, and a ConfigMap
  `nagare-db-<name>-mem` mounted into `config.d` with a `nagare.dev/config-digest` annotation
  that rolls the pod when it changes. No backups disk or allowed path is configured; `File(…)`
  backups land in `/var/lib/clickhouse/backups/` by the image's default.
- `nagare-core/src/Nagare/Database/Backup.hs`: `dumpShell ClickHouse` (line 594) and
  `appDatabaseDumpShell ClickHouse` (line 610) run `BACKUP DATABASE … TO File('<run>.zip')`,
  copy the archive from the server's volume (mounted in the Job at `/source-data`, with pod
  affinity to the server's node, `clickHouseSourceAffinity`) to `/dump/backup.zip` and delete
  it from the volume. The upload step gzips it to `<run>.zip.gz`. This file is at the
  repository's 1,000-line cap.
- `nagare-core/src/Nagare/Database/AppDatabase/Backup.hs` renders the app-database schedule
  `nagare-appdb-<name>`, which backs up all of the app's logical databases in one archive.
- `nagarectl/src/Nagare/Database/Restore.hs` renders restores. A scratch restore copies the
  downloaded archive to `/source-data/backups/nagare-restore-<scratch>.zip` and runs
  ``RESTORE DATABASE default AS `<scratch>` FROM File(…)``; a rebuild restore loads into a
  staging database and renames its tables into `default`.
  `nagarectl/src/Nagare/Inventory/AppDatabaseRestore.hs` (lines 344 to 375 and 438 to 450) does
  the same for an app's databases and re-applies its grants.
- If plan 289
  (`docs/plans/289-back-up-and-restore-a-postgresql-server-as-a-daily-full-plus-incremental-base-backups.md`)
  has landed, `Nagare.Inventory.Database.scheduledProducer` chooses a database's producer and
  `Nagare.Database.Restore` has a sum type for a restore Job's first stage. If it has not, this
  plan adds the same two things in the same places.
- `scripts/clickhouse-drill.sh` exercises a manual and a scheduled ClickHouse restore on a
  local context; `just local-app-database-smoke CONTEXT` covers ClickHouse app databases.

Relevant decisions. ADR 28
(`docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md`):
hourly points and reviewed retention. ADR 30
(`docs/adr/0030-app-databases-are-reviewed-tenants-of-a-shared-server.md`): a ClickHouse app
database's backups belong to it; this plan keeps that, because ClickHouse backups are per
database. ADR 12
(`docs/adr/0012-platform-data-disk-capacity-is-forward-only-and-grows-itself.md`): the data disk
grows itself, which is what makes keeping a base on the server's volume acceptable.


## Plan of Work

**M1, prototype.** On a local context, create a ClickHouse server with `db create clickhouse`,
load a table with about 1 GB, and with `clickhouse-client` in the server pod: take a full to
`File('chain/proto/full.zip')`; insert a few megabytes; take an increment to
`File('inc1.zip') SETTINGS base_backup = File('chain/proto/full.zip')`; insert again, run
`OPTIMIZE TABLE … FINAL` to force a merge, and take `inc2.zip` against the same full. Record
each archive's size and the query's elapsed and CPU time from `system.backups` and
`system.query_log`. Then answer, with the commands and their output:

1. Does an increment to `File(…)` with a zip base work on this version?
2. With the base's data removed and only its metadata kept (try a `structure_only` copy and an
   archive holding only `.backup`), can a new increment still be made? If yes, the producer
   keeps only that.
3. Restore `inc2.zip` into a scratch database after moving the full to another name. Does
   `RESTORE … SETTINGS base_backup = File('<new name>')` find it? If not, the restore must
   place the base at the path the increment recorded.
4. Does a restore of an increment taken after the merge return every row?

**M2, the producer.** Add `cli/nagare-core/src/Nagare/Database/Backup/ClickHouseChain.hs` with a
renderer for a server and one for an app database, both built on the scheduled CronJob pieces
plan 289 shares in `Nagare.Database.Backup.Shared`. The dump step keeps, on the server's volume
under `backups/chain/<schedule>/`, a small `head.json` (`run`, `receiptSha256`,
`recoveryPoint`, the source UIDs) and the full's index directory `<full run>/` holding only
`.backup`. It takes a full to `File('chain/<schedule>/<run>/')` when `head.json` or the index is
missing, its recovery point is older than `fullInterval` (rendered into the Job in seconds), its
UIDs differ from this run's, or an increment fails; otherwise an increment to
`File('chain/<schedule>/inc/<run>/')` with `base_backup` naming the full's index. The run's
directory is tarred and gzipped to `/dump/backup.chchain.tar.gz` and removed from the volume,
except that a full's directory keeps its `.backup` once the full's receipt is read back. The
upload step uploads `<prefix><run>.chchain.tar.gz` create-only, reads it back and compares
SHA-256, and signs a version 6 receipt with `full`, `base` and `baseReceipt` set as plan 288
defines and `state` null. After a full's receipt is read back it writes the new `head.json`
and deletes the previous full's index. Before taking an increment the step fetches the full's
receipt from the bucket and checks its HMAC and that its SHA-256 equals `receiptSha256`. Add
the ClickHouse case to `scheduledProducer`, still returning the existing producer.

**M3, restore.** Add a ClickHouse chain form to the restore Job's first stage: download the
pinned full and increment (or the full alone), compare every SHA-256, and extract them under
`/source-data/backups/nagare-restore-<scratch>/`. The load step restores from the increment's
directory with `SETTINGS base_backup = File('nagare-restore-<scratch>/<full run>/')` (from the
full's directory for a chain of one) and removes the directory. Wire it into `db restore`, `db
restore-rebuilt` and both targets of `db app-database restore` the way plan 289 wires the
PostgreSQL form: resolve the chain with `Nagare.Inventory.BackupChain.resolveChain`, refuse a
pruned or missing link, and verify each link (with the escrowed key for the rebuilt forms).

**M4, selection, confirmation, documents.** Select the chain producer for ClickHouse servers
and app databases. Existing schedules take it through an ordinary reviewed re-plan; if M1 found
that a `config.d` entry is needed, the review also shows the one restart. Extend
`scripts/clickhouse-drill.sh` with a full, two increments, ingestion and a scratch restore from
the second increment, and let the app-database smoke do the same for one ClickHouse app
database. Update `docs/user/backups-and-disaster-recovery.md`, `docs/user/managed-databases.md`
(including the space the kept base needs on the server's volume), and
`docs/capabilities/managed-databases-and-backups.md`, and amend the chain ADR with the ClickHouse
specifics.


## Concrete Steps

From the repository root in the dev shell, on a bootstrapped `mode=local` context
(`docs/user/local-development.md`):

```bash
just gate-commit
just mutation-check HEAD <base>
just gate-fast
scripts/clickhouse-drill.sh
just local-app-database-smoke <local context name>
```


## Validation and Acceptance

Unit tests beside the existing ones in `cli/nagarectl/test/Nagare/Test/Backup/` and
`cli/nagarectl/test/InventoryRebuildRestoreSpec.hs`:

- The chain CronJob for a server and for an app database yields a receipt expectation, and a
  version 6 receipt built as the upload shell builds it parses against it.
- PostgreSQL, Redis and volume producers render the bytes they rendered before.
- A restore from an increment pins both links and refuses when the full is pruned or missing.

Native acceptance: in the drill, the second increment's object is under 10% of the full's after
a few megabytes of inserts, the scratch restore from it returns the row count recorded before
it, and after deleting the full's object from the local store `nagarectl server status` reports
the database unhealthy and names the full's run.


## Idempotence and Recovery

A failed run leaves at most an archive without a receipt in the bucket and, on the server's
volume, a directory the next run removes: the dump step first deletes `chain/<schedule>/inc/`
and any full index under `chain/<schedule>/` that `head.json` does not name. `head.json` is written last, so the
next run builds on the last signed full or takes a new one. Restores place files only under
`/source-data/backups/` and remove them. Reverting M4's selection re-plans schedules back to
full dumps; accepted chain points stay restorable.


## Interfaces and Dependencies

Requires plan 288 complete, except M1, which needs only a local cluster. Uses, and creates if
plan 289 has not yet, `Nagare.Inventory.Database.scheduledProducer` and the first-stage sum type
in `Nagare.Database.Restore`. Changes only the ClickHouse branch of
`cli/nagare-core/src/Nagare/Database/AppDatabase/Backup.hs`; plan 290 changes only its
PostgreSQL branch. External tool: `clickhouse-client` from the server's own image.
