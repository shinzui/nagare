---
id: 289
slug: back-up-and-restore-a-postgresql-server-as-a-daily-full-plus-incremental-base-backups
title: "Back up and restore a PostgreSQL server as a daily full plus incremental base backups"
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
      note: "M1-M5 and M6 code and documents done; k3d inventory run blocked by the foundation refusal"
---

# Back up and restore a PostgreSQL server as a daily full plus incremental base backups

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

A managed PostgreSQL server's scheduled backup is a `pg_dump` of its initial database every 15
minutes, and each app database on the server runs its own full `pg_dump` at the same cadence.
The cost of every run is the size of the data. On the Labs intranet one 5.6 GB app database
kept a Job busy for 11 of every 15 minutes (IR-56,
`docs/improvement-requests/make-scheduled-database-backups-incremental.md`).

After this plan, a PostgreSQL server of version 17 or later is backed up as a whole with
PostgreSQL's own incremental base backup: one full physical copy a day, and every 15 minutes a
run that uploads only the blocks changed since the previous run. An operator can restore the
server's initial database from any accepted point into a scratch database
(`nagarectl db restore NAME RUN_ID --restore-id ID --save-plan DIR`) and into a rebuilt server
after VM loss (`nagarectl db restore-rebuilt`), with the same commands as today. To see it
working, run the local confirmation in Validation: a 1 GB database with a few megabytes changed
between runs produces increments of a few megabytes, and a scratch restore of the fourth
increment returns the rows written just before it.

This plan does not change app databases. They keep their own dump schedules until
`docs/plans/290-restore-one-app-database-from-its-server-s-chain-and-stop-the-per-app-postgresql-dump-schedule.md`.
It is the second child of MasterPlan 40
(`docs/masterplans/40-make-scheduled-database-backups-incremental.md`) and meets IR-56's AC-1.


## Progress

- [x] M1 (prototype, 2026-12-02): promoted. A hand-made chain of `postgres:18` (18.7) containers
  (one full, three increments, `-Ft -X stream --gzip`, over a password replication connection
  from a separate container) combines, starts and returns the expected rows. Evidence, with
  1,054 MB loaded by `pgbench -i -s 70` and 1,200 `pgbench -n` transactions between runs:
  full 68.3 MB (base.tar.gz 68.1 MB, pg_wal 18 KB, manifest 183 KB), 6 client CPU-seconds;
  increments 1.62, 1.60 and 1.59 MB (2.4% of the full), under one CPU-second each on client and
  server. `pg_combinebackup` of the full plus two increments started with no WAL archive and no
  `recovery.signal` ("completed backup recovery … consistent recovery state reached") and held
  27,412 `pgbench_history` rows, the count taken before the second increment; with the third,
  28,612. A chain with a missing link is refused: "backup at … starts at LSN 0/73000028, but
  expected 0/75000028". The image's entrypoint initializes and starts with
  `-c summarize_wal=on -c hba_file=…` on first run.
- [x] M2: a PostgreSQL 17+ server's pod runs with `summarize_wal=on` and a `pg_hba.conf` that
  admits a password replication connection; an existing server takes it through one reviewed
  re-plan and restarts once. Evidence: render tests and `SHOW summarize_wal` on the local server.
  Rendering done (2026-12-02): `Nagare.Dsl.Database.databaseServerConfig` gives a 17+ server
  the arguments, the ConfigMap and the digest annotation; the goldens
  `db-postgres.statefulset.yaml`, `db-postgres.configmap.yaml` and
  `db-postgres16.statefulset.yaml` (the pre-plan bytes with only the tag changed) pass, the
  ClickHouse goldens are unchanged, and nagare-dsl (585) and all 36 nagarectl shards pass. The
  image takes the arguments on first initialization (M1). Restart on re-plan (2026-12-02), on the
  disposable local context: a PostgreSQL 18 server created by the released v0.32.0 nagarectl
  ran with `summarize_wal` off, no `nagare-db-oldpg-mem` ConfigMap and the logical producer. The
  candidate's `db create postgres oldpg --save-plan` reviewed three operations (ConfigMap
  created, StatefulSet and backup CronJob updated); after apply the pod was replaced once
  (StatefulSet generation 2, restart count 0), `SHOW summarize_wal` gave `on`, the CronJob ran
  `pg_basebackup` into `pgchain.tar`, and a second re-plan had no operations.
- [x] M3 (2026-12-02): the chain producer CronJob renders
  (`Nagare.Database.Backup.PostgresChain`), its accepted bytes yield a receipt expectation for
  `pgchain.tar`, and its receipt parses as version 6. It is not yet the selected schedule.
  Evidence: `Nagare.Test.Backup.PostgresChain` runs the rendered containers' own scripts against
  a directory store and a fake `pg_basebackup`: a full, two increments signing their base's
  receipt digest, and a full after a replaced StatefulSet, an altered state object, a full past
  its interval and a refused increment; an archive that does not read back stores no receipt
  and leaves the state. Removing the state check's source comparison fails it. The shared Job
  pieces moved to `Nagare.Database.Backup.Shared` with every existing producer's bytes
  unchanged (all 36 shards).
- [x] M4 (2026-12-02): `db restore` from an accepted chain point materializes the chain in the
  Job and loads the initial database into a scratch database. Evidence:
  `Nagare.Test.Backup.ChainRestore` compiles a restore from three runs ingested from the model
  database: the Job downloads every link at its pinned version and digests, is ordered after
  each run's ingestion Job and records `restore.backup.chain`; a missing full, reordered bases,
  a base from another incarnation and bases for a non-chain point are refused (removing the
  incarnation check fails the test). The download and combine scripts run against a
  directory store and fake `pg_combinebackup`, `pg_ctl` and `pg_dump`: an altered archive or
  another receipt version fails, links combine oldest first, and a chain of one is the full.
  Full nagarectl suite green. The combine runs on a real server in M6's confirmation.
- [x] M5 (2026-12-02): `db verify-escrowed-backup` and `db restore-rebuilt` accept a chain point,
  verifying every link with the escrowed key. Evidence: "EP-289: a rebuild restore of a chain
  point loads every link the escrowed key verified" (the Job combines the links and keeps the
  empty-database refusal; a chain without its full, reordered bases and a logical point with
  bases are refused) and "EP-289: a PostgreSQL server's escrow covers its chain points, under
  either format" pass; full nagarectl suite green.
- [x] M6 (2026-12-02): PostgreSQL 17+ servers are given the chain producer; the local confirmation passes
  end to end (produce, ingest, grade, scratch restore, delete an increment and see the breach);
  user and runbook pages describe it. Evidence: the transcript summary in this section.
  - [x] (2026-12-02) Selection: `scheduledProducer` gives PostgreSQL 17+ the chain producer
    (the DSL's `incrementalBaseBackupsFor` drives both it and the server settings), and an
    accepted logical schedule is reviewed into the chain schedule. Evidence: the two EP-289
    selection tests in `Nagare.Test.Backup.PostgresChain`; full nagarectl and DSL suites green.
  - [x] (2026-12-02) Native run of the rendered Jobs in Docker against `postgres:18` (with the
    rendered `pg_hba.conf` and `summarize_wal = on`) and MinIO: five runs, a 38 MB full and four
    increments of about 2.9 MB, each version 6 receipt naming its base, the full and the base
    receipt's digest; the rendered restore Job's download, combine (real `pg_combinebackup`) and
    load of the fourth point gave `4800:-173947` rows:balance, the value before that run (live
    then `6400:-148577`). It found the private server's log in the root-owned `/scratch`; the
    log moved to `/scratch/run`.
  - [x] (2026-12-02) Documents: user guide (producer, chain total-loss procedure), managed
    databases, capability limits, runbook inventory; ADR 43 amended.
  - [x] (2026-12-02) The k3d inventory run, on a disposable local context bootstrapped from
    00524e55 (`scripts/site-access-drill.sh` with `NAGARE_DRILL_BOOTSTRAP_ONLY=1`; the operator's
    `local` context has no accepted platform foundation): a PostgreSQL 18 server with
    `summarize_wal = on`, pgbench scale 70 (1,054 MB), five runs from the CronJob, ingested in
    one review. Objects: the full 63,918,080 bytes, the increments 2,078,720, 2,007,040,
    2,037,760 and 1,986,560 (about 3.2% each). `server status`: `healthy`. `db restore` of the
    fourth point pinned the chain full,1,2,3,4 and its scratch database held `3000:183574`
    rows:delta, the value before that run (live then `4000:115708`). With the third run's
    object deleted, `server status` reported `unhealthy; hourly objective breached; point …
    depends on missing run bdac10e0-…`.


## Surprises & Discoveries

- The pgbench full compresses 15 times (1,054 MB to 68 MB), so M1's increment-to-full ratio is
  pessimistic; real data compresses less and the ratio falls. Five seconds of unthrottled
  pgbench touched about 25,000 random pages and gave 26 MB increments: an increment costs the
  pages changed, not the rows. Evidence: M1 runs i1 to i3 before the throttled j1 to j3.


## Decision Log

- Decision: The producer is a Job that runs `pg_basebackup` over the network, not a process in
  the database pod.
  Rationale: Nagare stays the only owner of the StatefulSet (ADR 22) and the producer keeps the
  shape every other schedule has. The cost is that the server must accept a replication
  connection from another pod, which needs one line in `pg_hba.conf` and so one restart.
  Date: 2026-12-02

- Decision: The previous run's backup manifest travels in a small "continuation state" object
  outside the schedule's key prefix, and its digest is signed in the receipt.
  Rationale: `pg_basebackup --incremental` needs the manifest of the run it builds on. The Job
  has no persistent disk, and downloading the previous archive to read its manifest would cost
  the size of a full once a day. The prune and the listing classifier refuse unknown keys under
  the schedule's prefix, so the object lives elsewhere. Signing its digest lets the next run
  prove it is building on exactly the accepted base.
  Date: 2026-12-02

- Decision: Restore materializes the chain in the restore Job, runs a private PostgreSQL there,
  dumps the wanted database and hands the dump to the existing load step.
  Rationale: See MasterPlan 40's Decision Log. The live server, the scratch-database contract
  and every refusal stay as they are.
  Date: 2026-12-02

- Decision: The hba ConfigMap keeps the one per-database name `nagare-db-<name>-mem`, and a
  rename moves it as a stateless companion.
  Rationale: The legacy ownership checks (`dataCommandNativeOwned`) know a database by name
  only, not by engine or version, so a second name would need facts they do not have. The
  file names no database. The extra member moves the rename and recovery models' pinned
  ordinals: D1's reads shift by eight, B8's by six and seven, F79's mutation by one, each
  checked to be the same placement by probing the candidates with the ConfigMap disabled.
  Date: 2026-12-02

- Decision: The state object is a gzipped tar of `head.json` (`run`, `full`,
  `fullRecoveryPoint`) and `backup_manifest`; `head.json` drops the plan's `receiptSha256` and
  `source`. The source container fetches the named run's receipt and checks its HMAC, run id,
  `chain.state` and `source` against this run's probe, so the state needs neither.
  `scheduledProducer` waits for M6, its first caller.
  Date: 2026-12-02

- Decision: A PostgreSQL server's escrow covers both of its formats (`sql.gz` and
  `pgchain.tar`), because the schedule keeps its signing Secret when M6 switches the producer.
  Verification reads a run under either format, and re-escrowing after the switch reports the
  escrow as already taken instead of refusing a "different" one.
  Date: 2026-12-02

- Decision: A chain restore is a scratch restore only (M4); `db restore --recovery-backup` on a
  chain point is refused with a message, because the live path's verified download is the
  single-archive one. The restore command checks every base exactly as it checks the selected
  run: no accepted prune, same incarnation, stored receipt at its accepted version, and the
  ingestion Job's readback.
  Date: 2026-12-02

- Decision: The chain producer is committed unselected (M3) and selected only in M6, after
  restore exists.
  Rationale: Commits land on `master` and any landed commit may be released. A selected
  producer whose points cannot be restored would leave a server without a usable recovery point.
  Date: 2026-12-02

- Decision: No planning line for PostgreSQL servers older than 17; the user guide states that
  they keep logical dumps.
  Rationale: Planning has no note channel; its notes come only from observations. A channel for
  one sentence would be a new surface, and the producer choice is already visible in the
  reviewed CronJob. Removing a step is preferred to adding one.
  Date: 2026-12-02

- Decision: The collector's 256 MiB budget needs no change for chains.
  Rationale: A run past the budget is still verified when it is the first of a cycle
  (`withinBudget` defers only after one run is kept), so a large daily full is verified alone
  and the increments after it follow in the next cycle. Nothing is skipped or starved.
  Date: 2026-12-02


## Outcomes & Retrospective

PostgreSQL 17 and later servers now back up as a daily `pg_basebackup` full and incremental
base backups on it, each run a signed `pgchain.tar` whose version 6 receipt names its base;
ingestion, grading, escrow, scratch restore and rebuilt restore all follow the chain, and a
missing link is a breach that names the run. On the disposable local context, increments of a
1 GB database were about 3% of the full, a chain point restored the exact rows recorded before
it, and a server from v0.32.0 took the settings through one reviewed re-plan and one restart.
Remaining: the 5 GB measurement and the VM-loss drill belong to plan 292, and the operator's
`local` context needs a reviewed bootstrap before it can run inventory reviews. The chain
format and the restart on upgrade are recorded in ADR 43's amendments.


## Context and Orientation

Terms. A *base backup* is a copy of a PostgreSQL server's data directory taken while it runs,
with the write-ahead log (WAL) needed to make it consistent. An *incremental* base backup
contains only the blocks changed since an earlier backup; the server finds them from *WAL
summaries*, which it writes when `summarize_wal` is on. `pg_combinebackup` rebuilds a full data
directory from a full and its increments, given oldest first. A *backup manifest* is the file
list `pg_basebackup` writes beside a backup; an increment is requested by giving the previous
run's manifest. These exist from PostgreSQL 17. A *run*, *receipt*, *ingestion*, *accepted* and
*chain* are defined in
`docs/plans/288-let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain.md`,
which this plan requires complete: it provides the version 6 receipt (version 5 plus a `chain`
object with `full`, `base`, `baseReceipt` and `state`), chain ingestion, chain grading and chain
retention, and the module `Nagare.Inventory.BackupChain`.

Facts from the PostgreSQL 18 documentation that the design relies on. An increment fails if the
needed WAL summaries are missing; the remedy is a full. `pg_basebackup -Ft -X stream` writes
`base.tar`, `pg_wal.tar` and `backup_manifest`; only client-side gzip compresses `pg_wal.tar`.
The connection uses the replication protocol, needs a superuser or `REPLICATION` role, and
matches only a `pg_hba.conf` record whose database is `replication`. `pg_combinebackup` reads
plain directories, so each tar must be unpacked first, and it checks that the inputs form a
legal chain but not that each is intact. `summarize_wal` can be set on the server command line.
The documentation does not state whether the combined output of `-X stream` backups starts
without a `recovery.signal`; M1 answers that.

How things are today, under `cli/`:

- `nagare-dsl/src/Nagare/Dsl/Database/Render.hs` renders the server StatefulSet. For PostgreSQL
  it sets no command or arguments (`commandPairs`, line 248) and mounts no configuration. The
  image is `postgres:<version>`, default `18`, with no lower bound on the version. The data
  volume is the claim `nagare-db-<name>-data` mounted at `/var/lib/postgresql/data`, and the
  Secret `nagare-db-<name>` holds `POSTGRES_USER`, `POSTGRES_PASSWORD` and `POSTGRES_DB`. The
  ClickHouse branch of the same file shows the pattern to copy: a ConfigMap mounted by
  `subPath` and a pod annotation `nagare.dev/config-digest` that rolls the pod when the
  configuration changes.
- `nagare-core/src/Nagare/Database/Backup.hs` renders every producer. `renderScheduledCronJob`
  wraps a Job body as a CronJob and computes the schedule revision. The Job has an init
  container `source` that records the StatefulSet and volume UIDs and the recovery-point time,
  an init container `dump` in the engine's image, and a container `upload` in the store image
  that compresses, uploads create-only, reads the object back, compares SHA-256, signs and
  uploads the receipt. This file is exactly 1,000 lines, the repository's cap.
- `nagare-core/src/Nagare/Inventory/Database.hs`, `compileDatabaseForBackend` (line 63), calls
  `renderInventoryDbBackupCronJob` for every retained database.
  `nagare-dsl/src/Nagare/Resource/Database.hs` (`compileDatabaseBundle`) adds the schedule's
  ServiceAccount, Role, signing Secret `nagare-dbbackup-<name>-signing` and the CronJob.
- `nagare-core/src/Nagare/Inventory/BackupReceipt.hs`,
  `scheduledReceiptExpectationFromCronJob` (line 89), derives what a receipt must say from the
  accepted CronJob bytes. It requires one container named `upload`, the run id from the Job's
  controller UID, and the metadata fields `database`, `namespace`, `engine`, `format`,
  `schedule`, `scheduleRevision`, `keep`.
- `nagarectl/src/Nagare/Database/Restore.hs` renders restore Jobs. The first container
  (`downloadShell`, line 603) fetches the pinned receipt and archive versions, compares both
  SHA-256 values and writes `/dump/backup.sql`. The load step (`verifiedRestoreShell`, line 658)
  runs `createdb "$SCRATCH_DATABASE"` and `psql -v ON_ERROR_STOP=1 -f /dump/backup.sql` against
  the live server. `rebuildRestoreShell` (line 120) loads into a rebuilt server's empty initial
  database. `nagarectl/src/Nagare/Inventory/Restore.hs` (`compileManualRestoreScope`) and
  `nagarectl/app/Nagare/Cli/Data/Restore.hs` plan `db restore`; a run id must name an accepted
  run, and `--into-live` is always refused.
- `nagarectl/app/Nagare/Cli/Data/SigningKeyEscrow.hs` and
  `nagarectl/app/Nagare/Cli/Data/RebuildRestore.hs` serve rebuild after VM loss: a receipt is
  verified with the escrowed signing key and no ingestion, and its address must be
  `databases/<db>/<run>.<format>.receipt.json`.
- `nagare-core/src/Nagare/Cluster/GcsJob.hs` provides the store helpers (`storeCpToStdout`,
  `storeCpCreateOnlyFromFile`, `storeObjectUrl`, …) for GCS and for the local MinIO store.
- A change to a schedule's bytes is an ordinary reviewed re-plan. Runs signed under earlier
  bytes stay valid through `nagare-core/src/Nagare/Inventory/ScheduleHistory.hs`.

Relevant decisions. ADR 28
(`docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md`):
hourly points, reviewed retention, drills. ADR 22
(`docs/adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md`): one
lifecycle owner. ADR 27
(`docs/adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md`):
receipts bind source UIDs. ADR 12
(`docs/adr/0012-platform-data-disk-capacity-is-forward-only-and-grows-itself.md`): scratch space
on the data disk is acceptable. The chain ADR written by plan 288 is amended in M6.


## Plan of Work

**M1, prototype.** On a local context (see Concrete Steps), create a PostgreSQL 18 server with
`db create`, then by hand: patch the pod to run with `-c summarize_wal=on` and an `hba_file`
that adds `host replication all all scram-sha-256`; load about 1 GB with `pgbench -i -s 70`;
from a throwaway pod of the same image take a full with
`pg_basebackup -h <server> -U "$POSTGRES_USER" -D /b/full -Ft -X stream --gzip --checkpoint=fast`,
change about 10 MB (`pgbench -t` for a few seconds), and take three increments with
`--incremental=/b/<previous>/backup_manifest`. Unpack each into a plain directory (`base.tar.gz`
into the directory, `pg_wal.tar.gz` into its `pg_wal`), run `pg_combinebackup` oldest first,
start `postgres` on the output with a Unix socket only, and compare `pgbench_history` row counts
with the live server at each point. Record: archive sizes, the Job pod's CPU seconds (from
`kubectl top` or the container's cgroup `cpu.stat`), whether a `recovery.signal` is needed, and
whether the official image's entrypoint accepts the `-c hba_file=…` argument during first
initialization. Keep the commands as a script only if M6 reuses them.

**M2, the server.** In `Render.hs`, for a PostgreSQL server whose major version is 17 or later,
render container arguments `-c summarize_wal=on -c hba_file=/etc/nagare/pg_hba.conf`, a
ConfigMap `nagare-db-<name>-hba` with the image's default records plus
`host replication all all scram-sha-256`, its `subPath` mount, and the `nagare.dev/config-digest`
pod annotation. Older servers render as before. An existing server takes the change through
`nagarectl db create postgres NAME --save-plan DIR` and `inventory apply`; the review shows one
StatefulSet update and the pod restarts once. Say so in `docs/user/managed-databases.md`.

**M3, the producer.** Add `cli/nagare-core/src/Nagare/Database/Backup/PostgresChain.hs` with
`renderInventoryPostgresChainCronJob`, built on `renderScheduledCronJob`. `Backup.hs` cannot
grow, so first move what the new module needs to share into a small internal module without
changing any rendered byte (the existing render tests pin them). The Job:

1. `source` (store image): as today, plus fetch the continuation state from
   `database-chains/<namespace>/<name>/head` if it exists. It is a tar holding `head.json`
   (`run`, `full`, `fullRecoveryPoint`, `receiptSha256`, `source`) and `backup_manifest`. Fetch
   the receipt of `run`, check its HMAC with the signing key and that its `chain.state` equals
   the SHA-256 of the state object. Leave `/dump/base/backup_manifest` only when every check
   passes, the source UIDs equal this run's, and `fullRecoveryPoint` is younger than
   `fullInterval` (one day for `hourly`, seven for `daily`, rendered into the Job as seconds).
2. `dump` (the server's image): run `pg_basebackup -Ft -X stream --gzip --checkpoint=fast`,
   with `--incremental=/dump/base/backup_manifest` when that file exists. If the incremental
   command fails, remove its output and take a full. Write `/dump/chain.json` with this run's
   `full`, `base` and `baseReceipt`.
3. `upload` (store image): tar `base.tar.gz`, `pg_wal.tar.gz` and `backup_manifest` into one
   uncompressed archive, upload it create-only to `databases/<name>/<run>.pgchain.tar`, read it
   back and compare SHA-256, build the new state object, sign and upload a version 6 receipt
   whose `chain.state` is the state object's SHA-256, read the receipt back, and only then
   overwrite the state object.

The receipt metadata keeps the seven fields with `format` set to `pgchain.tar`. Extend the
expectation builder in `BackupReceipt.hs` only as far as the new Job shape requires. Add
`scheduledProducer :: Engine -> EngineVersion -> ScheduledProducer` to
`cli/nagare-core/src/Nagare/Inventory/Database.hs` returning the logical producer for every
input; M6 changes its PostgreSQL 17+ case.

**M4, restore.** In `Database/Restore.hs`, make the first stage of a restore Job a sum type:
the existing single-archive download, or a PostgreSQL chain. The chain form is two init
containers. The first (store image) receives the ordered links as pinned keys, versions and
SHA-256 values, downloads each archive and receipt at its exact version and compares every
digest. The second (the server's image and version, taken from the accepted server scope)
unpacks each link, runs `pg_combinebackup`, starts a private `postgres` on a Unix socket with
`listen_addresses=''`, runs `pg_dump --no-owner --no-privileges -d "$POSTGRES_DB"` into
`/dump/backup.sql`, and stops it. The load step is unchanged. Scratch space is a generic
ephemeral volume (`ephemeral.volumeClaimTemplate`, storage class `local-path`) requesting three
times the server's declared volume size, so it sits on the data disk, not in the node's
ephemeral storage. In `Inventory/Restore.hs` and `Cli/Data/Restore.hs`, when the named run has
chain attributes, resolve its chain with `Nagare.Inventory.BackupChain.resolveChain` over the
accepted runs, refuse if any link has an accepted prune or a changed source UID, verify each
link with `verifyAcceptedScheduledReceipt`, and compile the chain form. Put new code in new
modules where a file would pass 1,000 lines.

**M5, rebuild.** `db verify-escrowed-backup NAME --backup-id RUN` on a chain point reads the
receipts under the prefix, resolves the chain, verifies every link's HMAC with the escrowed key
and hashes every archive, and prints the same `rebuild recovery point:` line for the named run.
`db restore-rebuilt` accepts a recovery point whose format is `pgchain.tar`, repeats that
verification, and compiles the chain form of the first stage in front of the existing
`rebuildRestoreShell`. A chain point from a server whose incarnation is the rebuild's
predecessor is accepted exactly as a single-archive point is today.

**M6, selection, confirmation, documents.** Change `scheduledProducer` so PostgreSQL 17 or later
gets the chain producer, and have `compileDatabaseForBackend` call it. A server older than 17
keeps the logical producer and planning prints one line saying incremental recovery points need
PostgreSQL 17. Run the local confirmation. Check how
`Nagare.Events.BackupCollector` treats a run larger than its 256 MiB budget, and make sure a
large daily full cannot hold back the events of later increments. Update
`docs/user/backups-and-disaster-recovery.md` (the managed-database section, and the total-loss
procedure, which today restores a `.sql.gz` with `psql` and needs a `pg_combinebackup` variant),
`docs/user/managed-databases.md`, `docs/capabilities/managed-databases-and-backups.md` (line 92
says backups are not physical) and `docs/runbooks/disaster-recovery.md`. Amend the chain ADR
with the PostgreSQL specifics and the restart on upgrade.


## Concrete Steps

All commands run from the repository root in the dev shell. A local context needs Docker; create
and bootstrap one as `docs/user/local-development.md` describes ("Create the local context").
Nothing here touches a cloud project.

```bash
just gate-commit                      # before each Haskell commit
just mutation-check HEAD <base>       # before landing M3 to M6
just gate-fast                        # before `just land`
```

The local confirmation for M6, on the local context:

```bash
nagarectl db create postgres chaindb --save-plan /tmp/chain-create && nagarectl inventory apply /tmp/chain-create --yes
kubectl -n <namespace> exec chaindb-0 -- pgbench -i -s 70 -U <user> <db>
kubectl -n <namespace> create job chain-1 --from=cronjob/nagare-dbbackup-chaindb   # full
# change a few megabytes, then repeat for chain-2 .. chain-5
nagarectl db backup-receipts chaindb --all --save-plan /tmp/chain-ingest && nagarectl inventory apply /tmp/chain-ingest --yes
nagarectl server status
nagarectl db restore chaindb <run id of chain-4> --restore-id c4 --save-plan /tmp/chain-restore && nagarectl inventory apply /tmp/chain-restore --yes
```

Expected: five objects under `databases/chaindb/`, the first near the size of the data and the
others a few megabytes; `server status` reports the database `healthy`; the scratch database
`<db>_restore_c4` has the row count recorded before `chain-4` ran. Then delete the object of
`chain-3` from the local store and run `server status` again: it reports the objective at risk
or breached and names that run.


## Validation and Acceptance

Unit tests, beside the existing ones in `cli/nagarectl/test/Nagare/Test/Backup/` and
`cli/nagarectl/test/InventoryKubernetesSpec.hs`:

- A PostgreSQL 18 server renders the two `-c` arguments, the ConfigMap and the digest
  annotation; a PostgreSQL 16 server renders the bytes it rendered before this plan.
- The chain CronJob's bytes produce a receipt expectation, and a version 6 receipt built the
  way the `upload` shell builds it parses against that expectation.
- Every existing producer (Redis, ClickHouse, volumes, app databases, the frozen legacy
  renderers) renders the same bytes as before.
- A restore from a chain point renders the two-container first stage with every link pinned,
  and refuses when a link is pruned, missing, or from another source incarnation.
- An escrow verification of a chain refuses when one link's HMAC or digest is wrong.

Native acceptance is the local confirmation above. IR-56 AC-1 at this plan's scale: with about
1 GB of data and about 10 MB changed between runs, each increment's archive is under 5% of the
full's, and an increment's Job uses under one CPU-minute. The 5 GB measurement that AC-1 names
is run by
`docs/plans/292-prove-incremental-recovery-points-with-a-vm-loss-drill-and-roll-them-out-to-the-intranet.md`.


## Idempotence and Recovery

A producer run that fails at any step leaves either nothing or an archive without a receipt,
which the existing listing rules already treat as an unresolved run; the state object is
overwritten last, so the next run builds on the last fully signed run. A missing, stale or
unverifiable state object makes the next run a full. Uploads are create-only and keyed by the
Job's UID, so a retry never overwrites. A restore Job has `backoffLimit 0` and writes only to
its own scratch volume and a new scratch database; a failed one is removed by the usual reviewed
cleanup and can be planned again under a new restore id. The M2 restart is the only step that
interrupts a running server; if the pod does not become Ready, the existing stuck-rollout path
in `docs/user/managed-databases.md` applies. Reverting M6's selection re-plans a server back to
the logical producer; accepted chain points stay restorable through the schedule's history.


## Interfaces and Dependencies

Requires plan 288 complete, except M1, which needs only a local cluster.

Provides, for plan 290
(`docs/plans/290-restore-one-app-database-from-its-server-s-chain-and-stop-the-per-app-postgresql-dump-schedule.md`)
and plan 291
(`docs/plans/291-make-clickhouse-scheduled-backups-incremental-with-native-base-backups.md`):

- `Nagare.Inventory.Database.scheduledProducer`, the one place that says which producer a
  database gets.
- The first-stage sum type in `Nagare.Database.Restore`, whose PostgreSQL chain form takes the
  ordered pinned links, the server image and the name of the database to dump.
- The archive layout `databases/<name>/<run>.pgchain.tar` (an uncompressed tar of
  `base.tar.gz`, `pg_wal.tar.gz`, `backup_manifest`) and the state object
  `database-chains/<namespace>/<name>/head`.

External tools: `pg_basebackup`, `pg_combinebackup`, `pg_dump` and `postgres` from the server's
own `postgres:<version>` image; no new image and no new dependency.
