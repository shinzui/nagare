---
id: 40
slug: make-scheduled-database-backups-incremental
title: "Make scheduled database backups incremental"
kind: master-plan
created_at: 2026-12-02T08:03:21Z
intention: "intention_01m8twf070ebs8rjk7gd4cwfcr"
provenance:
  created_by:
    model: "claude-fable-5-2"
    harness: "claude-code"
    at: 2026-12-02T08:03:21Z
  revisions:
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-12-02T09:06:40Z
      mode: "implement"
      note: "EP-1 In Progress; registry and progress updated"
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-12-02T12:17:27Z
      mode: "implement"
      note: "EP-2 and EP-4 in progress, both blocked only on the local k3d runs"
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-12-04T22:17:47Z
      mode: "implement"
      note: "EP-5 In Progress: drill, release and Labs rollout done; M4 day measurement left"
---

# Make scheduled database backups incremental

This MasterPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.


## Vision & Scope

IR-56
([`docs/improvement-requests/make-scheduled-database-backups-incremental.md`](../improvement-requests/make-scheduled-database-backups-incremental.md)),
filed by `mori://tan/tan-ng-labs`, reports that every scheduled recovery point is a full copy of
its database. Under the `hourly` objective that is one full dump every 15 minutes. A 5.6 GB app
database on the Labs intranet used 2 to 4 cores for 11 of every 15 minutes, uploaded about 425 GB
a day and filled 3.13 TiB of the backup bucket in twelve days. The cost grows with the size of
the database, so any app that grows ends up in the same state.

When this initiative is complete, a scheduled recovery point of a PostgreSQL or ClickHouse
database costs what changed since the previous point:

1. A PostgreSQL server (version 17 or later) is backed up as a whole: one full physical base
   backup a day and an incremental base backup every 15 minutes, taken with PostgreSQL's own
   `pg_basebackup --incremental`. The app databases on a shared server are covered by their
   server's points and no longer run a full `pg_dump` each.
2. A ClickHouse server and each ClickHouse app database are backed up with ClickHouse's own
   `BACKUP … SETTINGS base_backup`: one full a day and increments between.
3. A recovery point that depends on earlier points is called a chain point. `nagarectl server
   status` grades it as fresh only when every point it depends on is present, and names the
   missing piece when one is not. The reviewed prune never removes a point that a kept point
   depends on.
4. One app database can still be restored by itself into scratch names, or into the re-applied
   empty databases after a rebuild, from a point of its server's chain.
5. Nagare still owns every StatefulSet and volume. No operator, sidecar or background retention
   is added.

The six acceptance criteria of IR-56 are the acceptance of this initiative. EP-1 meets AC-2 and
AC-4, EP-2 meets AC-1, EP-3 meets AC-3, and EP-5 meets AC-5 and AC-6 and repeats AC-1 at the
requested 5 GB size.

Out of scope, each a deliberate exclusion:

- **Point-in-time recovery and WAL archiving.** ADR 28 asks for an hourly point, which the
  15-minute increments meet. Continuous WAL archiving needs a process inside or beside the server
  and a second continuity check. RES-6 names CloudNativePG as the candidate if the objective is
  ever tightened.
- **Redis and application volumes.** They keep the full-copy producer and the version 5 receipt.
  Redis has no incremental format and its dumps are small. Volumes are not databases and IR-56
  does not ask for them. The chain contract of EP-1 is not specific to an engine, so either can
  adopt it later without changing receipts, grading or pruning again.
- **PostgreSQL servers older than 17.** They keep the logical dump schedule, because incremental
  base backups do not exist there. Planning says so.
- **Restoring a whole PostgreSQL server by copying the combined base backup onto its volume.**
  Every restore stays a logical load of named databases, as today. See the Decision Log.
- **Checking an upload against the provider's checksum instead of reading it back**, and
  **skipping a point when nothing changed**. Both were suggested by IR-56 as cheaper fixes. With
  increments the read-back is as small as the change and an unchanged database produces a point
  of a few megabytes, so neither is needed and the read-back guarantee stays as strict as it is.
- **On-demand and manual backups.** They stay full logical dumps. That is the right tool for a
  one-off backup before maintenance.


## Decomposition Strategy

The work has one shared contract and three consumers of it, so the contract is its own plan and
goes first. Today about forty places in the code assume that a recovery point is exactly one
archive object and one receipt object with no relation to any other point. EP-1 keeps "one run is
one archive and one receipt" and adds only a signed link from a run to the run it depends on.
That keeps ingestion, the prune Job, lifecycle events and escrow nearly unchanged, and puts every
chain rule (grading, retention, ingestion order) in one plan that can be proved with unit tests
and interpreters before any producer exists.

PostgreSQL is split in two by who is affected. EP-2 changes only the server's own schedule and
includes both the producer and the restore, because a producer whose points cannot be restored
must never be the selected schedule. EP-3 then moves the app databases onto their server's
chain. That is a separate change of ownership (ADR 30 says backups belong to the app database)
with its own restore commands and its own status rows, and until it lands the app databases keep
their existing dumps, so every intermediate release is safe to run.

ClickHouse (EP-4) shares the contract and nothing else: its backups stay per database, its
increments are made by the server, and its unknowns are different. The final plan (EP-5) is the
proof ADR 28 requires for any release that changes a backup format, plus the measurement on the
installation that reported the problem.

Alternatives rejected:

- **Deduplicated logical dumps** (IR-56 option 3: uncompressed `pg_dump` output in a chunk store
  such as restic or kopia). Storage and upload would shrink, but `pg_dump` still reads the whole
  database and the server still serves it every 15 minutes, so CPU and run time stay
  proportional to size and AC-1 is not met. A 50 GB database would not finish inside the
  15-minute cadence. It would also add a repository format and a password to escrow (RES-6).
- **pgBackRest or WAL-G beside the StatefulSet** (option 2). Both bring their own catalogue,
  retention and repository layout. Nagare would have to ingest a second source of recovery-point
  identity and turn their retention off, which is the cost RES-6 already rejected. PostgreSQL 17
  and later provide the one mechanism needed.
- **A receipt that names several objects.** It would change every one of the forty places. A
  link between single-object runs changes a handful.
- **A second schedule beside the logical one, switched later.** `server status` classifies
  schedules by name, so a second name is a second source to grade, ingest and prune. Changing
  the existing schedule's bytes through a reviewed plan is already supported, and earlier runs
  stay valid under the schedule's converged history (EP-207).
- **One ExecPlan.** The chain contract, two engines, the app-database ownership change and a
  cloud drill have unrelated unknowns and unrelated proofs.

Relevant ADRs:

- [ADR 28](../adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md):
  hourly recovery point graded by `server status`; retention of every point for 48 hours and the
  newest of each day for 30 days, applied only by a reviewed prune; a four-hour rebuild proved by
  a timed drill, repeated for any release that changes a backup, receipt or rebuild format. This
  initiative changes all three formats, so EP-5 repeats the drill.
- [ADR 22](../adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md): one
  lifecycle owner per resource. Every producer here is a CronJob in Nagare's inventory.
- [ADR 27](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md):
  receipts bind the source's StatefulSet and volume UIDs. A chain never crosses a change of
  either.
- [ADR 30](../adr/0030-app-databases-are-reviewed-tenants-of-a-shared-server.md): "Backups belong
  to the app database", and they hold "never roles or password hashes". EP-3 amends both for
  PostgreSQL.
- [ADR 37](../adr/0037-an-app-may-own-its-database-and-nagare-keeps-apps-apart.md): an app-owned
  database's backup carries the app's roles. EP-3 keeps that at restore time.
- [ADR 12](../adr/0012-platform-data-disk-capacity-is-forward-only-and-grows-itself.md): the data
  disk grows itself. EP-2 and EP-4 use scratch space on it during a restore and, for ClickHouse,
  for the chain's base.
- [ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md): rules
  are proved by interpreters and unit tests; a native run only confirms. Each child plan has one
  native confirmation on a local context.
- [RES-6](../research/established-backup-tooling-beneath-nagare-s-journal.md): the earlier
  evaluation that kept the native path and rejected tools that own the database pods or delete
  in the background.

No cross-repository ADR applies; a Mori search for backup decisions returned none about Nagare's
backups.

New decisions that deserve an ADR: EP-1 writes one new ADR for the chain contract and the choice
of native incremental mechanisms. EP-3 amends ADR 30 and ADR 37. EP-5 amends ADR 28 with the
drill result.


## Exec-Plan Registry

| # | Title | Path | Hard Deps | Soft Deps | Status |
|---|-------|------|-----------|-----------|--------|
| 1 | Let a scheduled recovery point depend on an earlier one, and grade and prune the whole chain | docs/plans/288-let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain.md | None | None | Complete |
| 2 | Back up and restore a PostgreSQL server as a daily full plus incremental base backups | docs/plans/289-back-up-and-restore-a-postgresql-server-as-a-daily-full-plus-incremental-base-backups.md | EP-1 | None | Complete |
| 3 | Restore one app database from its server's chain and stop the per-app PostgreSQL dump schedule | docs/plans/290-restore-one-app-database-from-its-server-s-chain-and-stop-the-per-app-postgresql-dump-schedule.md | EP-2 | None | Complete |
| 4 | Make ClickHouse scheduled backups incremental with native base backups | docs/plans/291-make-clickhouse-scheduled-backups-incremental-with-native-base-backups.md | EP-1 | EP-2 | Complete |
| 5 | Prove incremental recovery points with a VM-loss drill and roll them out to the intranet | docs/plans/292-prove-incremental-recovery-points-with-a-vm-loss-drill-and-roll-them-out-to-the-intranet.md | EP-2, EP-3, EP-4 | None | In Progress |

Status values: Not Started, In Progress, Complete, Cancelled.
Hard Deps and Soft Deps reference other rows by their # prefix (e.g., EP-1, EP-3).


## Dependency Graph

EP-1 is first. EP-2 and EP-4 both sign version 6 receipts, ingest runs with a base, and rely on
chain grading and pruning, all of which EP-1 defines. Neither can produce an accepted chain
point without it.

EP-2 and EP-4 can proceed in parallel once EP-1 is complete. Their first milestones are
prototypes that need nothing from EP-1 (a PostgreSQL chain and a ClickHouse chain made by hand
on a local cluster), so those two milestones may start while EP-1 is in progress. Nothing else
in either plan may start early. EP-4's dependency on EP-2 is soft: EP-2 introduces the "source
stage" of a restore Job (see Integration Points), and EP-4 reuses that shape if it exists.

EP-3 needs EP-2 complete. It restores an app database from the server chain that EP-2 produces
and reuses EP-2's materialization step, and it must not stop the per-app dumps before the server
chain is the accepted schedule.

EP-5 needs EP-2, EP-3 and EP-4 complete, because its drill rebuilds an installation whose every
PostgreSQL and ClickHouse point is a chain point.

A release may be cut after any child plan completes. Each one leaves every database with a
restorable scheduled recovery point.


## Integration Points

**The chain link in a receipt (version 6).** Defined by EP-1 in
`cli/nagare-core/src/Nagare/Inventory/BackupReceipt.hs`; produced by EP-2 and EP-4. A version 6
payload is the version 5 payload plus one field, `chain`, an object with exactly four keys:
`full` (the run id of the chain's full point; equal to this run's id when this run is a full),
`base` (the run id this run was taken against, or JSON `null` for a full), `baseReceipt` (the
lowercase hex SHA-256 of the base's receipt object bytes, or `null`), and `state` (the SHA-256
of whatever the producer saved for its next increment, or `null`; only producers read it). A
run id is the producer Job's Kubernetes UID, as today. A run is still one archive object and
one receipt object beside it. Version 5 receipts stay valid and mean "no base".

**Ingested chain attributes.** Defined by EP-1 in
`cli/nagarectl/src/Nagare/Inventory/ScheduledIngest.hs`; read by EP-2, EP-3 and EP-4 at restore
planning. An ingested chain run's scope carries `scheduled.backup.chain.full`,
`scheduled.backup.chain.base` and `scheduled.backup.chain.base.receipt.digest`, and names its
base's ingestion scope as a dependency. A run with a base is ingested only after, or in the same
batch as, its base.

**Chain resolution.** EP-1 owns one pure function, in a new module
`cli/nagare-core/src/Nagare/Inventory/BackupChain.hs`, that takes the runs of one schedule and a
run id and returns the ordered list from the full to that run, or the first missing or
inconsistent link. Grading, retention, restore planning and rebuild verification all call it.
No other plan walks a chain itself.

**When a producer takes a full.** EP-1 defines the rule as data in the same module
(`fullInterval`: one day under the `hourly` objective, seven days under `daily`); EP-2 and EP-4
implement it in their producer shells. A producer takes a full when no earlier run of its
schedule verifies, when the chain's full is older than the interval, when the source's
StatefulSet or volume UID differs from the base's receipt, or when the engine refuses the
increment. A producer never fails a run because an increment is impossible; it takes a full.

**Producer modules.** `cli/nagare-core/src/Nagare/Database/Backup.hs` is exactly 1,000 lines,
which is the repository's line cap. EP-2 adds `Nagare.Database.Backup.PostgresChain` and EP-4
adds `Nagare.Database.Backup.ClickHouseChain` beside it, both built on the exported
`renderScheduledCronJob`. Neither plan grows `Backup.hs`.

**Which producer a database gets.** EP-2 adds one function in
`cli/nagare-core/src/Nagare/Inventory/Database.hs` that chooses the producer from the engine and
version. EP-4 adds the ClickHouse case to it. EP-3 uses it to decide whether an app database is
covered by its server.

**The source stage of a restore Job.** Defined by EP-2 in
`cli/nagarectl/src/Nagare/Database/Restore.hs`. Today a restore Job's first container downloads
one pinned archive, checks its SHA-256 and leaves `/dump/backup.<ext>` for the engine's load
step. EP-2 makes that first container a choice: download one archive (unchanged), or materialize
a PostgreSQL chain and dump one named database from it into the same `/dump` file. The load step
does not change. EP-3 calls the second form with an app database's name. EP-4 adds its own
ClickHouse form.

**The PostgreSQL server pod template.** Owned by EP-2
(`cli/nagare-dsl/src/Nagare/Dsl/Database/Render.hs`). It gains `summarize_wal=on` and a
`pg_hba.conf` that admits a replication connection with a password. No other plan changes it.

**The app-database schedule.** `cli/nagare-core/src/Nagare/Database/AppDatabase/Backup.hs` is
changed by EP-3 (PostgreSQL: the schedule becomes an on-demand template) and by EP-4
(ClickHouse: the schedule becomes a chain producer). The two engines are separate branches of
that renderer; EP-3 does not change ClickHouse bytes and EP-4 does not change PostgreSQL bytes.

**Status sources.** `cli/nagare-core/src/Nagare/Inventory/ScheduledStatus.hs` lists what
`server status` grades. EP-1 makes each row chain-aware. EP-3 adds the row "app database covered
by its server's chain".

Representative early check: EP-2's milestone 3 proves in unit tests that the receipt its
producer writes parses against the expectation EP-1's parser derives from the producer's own
bytes, and its milestone 6 is the first accepted chain on a local context. Both come before
EP-3 and EP-4 add producers, and any disagreement is fixed in EP-1's modules.


## Progress

EP-1, EP-2 and EP-4 are Complete (2026-12-02). PostgreSQL 17+ and ClickHouse servers back up as
signed chains, every restore form accepts a chain point, and both passed their drills on a
disposable local context: PostgreSQL increments about 3% of a 1 GB database's full, ClickHouse's
7.2%, each restore holding the rows recorded before its point, and a deleted link graded as a
breach that names it. ClickHouse app databases take a full every run (plan 291's Decision Log).
EP-3 is Complete (2026-12-02): a PostgreSQL app database relies on its server's chain points.
Its own schedule is suspended as the on-demand template, its status takes the server's grade,
and a restore from a server point loads only its database. The app-database smoke passed with
the cross-app check. EP-5 is In Progress (2026-12-04): the 5 GB measurement passed (increments
0.03% of the database, 21 CPU-seconds), the VM-loss drill rebuilt from chain points in 43
minutes, and v0.33.0 is published and runs on Labs with every server-scheduled database on a
chain and `server status` healthy. On Labs the first `labs-postgres` increment was 2.7 MB in 21 s
against a 5.08 GB full. Left: EP-5's M4, a full UTC day of Labs figures (from 2026-12-06T00:00Z),
then IR-56's closure.

Cross-plan gate, owned by EP-5: the VM-loss drill from chain points inside four hours, and one
day of `kotei-pg` on the Labs intranet with at least ten times less backup storage written and
CPU spent than the figures in IR-56.


## Surprises & Discoveries

- ClickHouse app databases cannot take increments: they back up as the app's migration user,
  whose `FILE` grant is write-only (ADR 30), and an increment reads its base. The refusal was
  retaken silently as a full; the app-database smoke found it. They now take a full every run,
  and the server's chain covers only its `default` database. EP-3 and EP-5 should expect no
  ClickHouse app-database increments.
- The operator's `local` context has no accepted platform foundation, so inventory reviews
  refuse there. EP-2's and EP-4's drills ran on a disposable context bootstrapped with
  `scripts/site-access-drill.sh` (`NAGARE_DRILL_BOOTSTRAP_ONLY=1`), which with a dev-tree
  nagarectl needs the built net-certmanager controller archive linked in before the bootstrap
  (FRIC-22); EP-3 and EP-5 can do the same.
- A release cannot drop a cloud catalog entry an existing context accepted: the first v0.33.0
  candidate refused on the intranet for the admin API reader's custom roles (55a9b4ac, not part
  of this initiative). It was reverted for v0.33.0; retirement is IR-64. See plan 292.


## Decision Log

- Decision: PostgreSQL uses its native incremental base backup, taken by a Job every 15 minutes,
  with no WAL archive.
  Rationale: It is the only option whose cost on the server and in the Job follows the changed
  blocks. It fits the existing shape of a producer (a CronJob's Job uploads one object and signs
  one receipt), so nothing runs inside the database pod and Nagare stays the lifecycle owner.
  Each point includes the WAL it needs, so there is no archive whose continuity must be graded.
  Date: 2026-12-02

- Decision: A run stays one archive and one receipt; a chain is a signed link between runs.
  Rationale: The single-object assumption is in about forty places across receipts, ingestion,
  prune, events, escrow and restore. A link changes few of them and lets the existing rule that
  a prune never removes a run another scope names protect a base.
  Date: 2026-12-02

- Decision: One full a day under `hourly`, increments chained each on the previous run.
  Rationale: A day of 5.6 GB writes one full and 95 small increments, about 85 times less than
  96 fulls. Chaining keeps each upload near the size of 15 minutes of change, which AC-1
  requires; taking every increment against the day's full would grow through the day. A chain is
  at most 96 runs, and a broken link costs at most the rest of that day because the producer
  starts a new full when it cannot verify its base. The interval is fixed by the release, as
  ADR 28's amendment fixed the retention policy.
  Date: 2026-12-02

- Decision: A physical PostgreSQL point is restored by materializing it in a restore Job's own
  scratch space, dumping the named database there, and loading it through the existing logical
  restore.
  Rationale: Every restore Nagare offers loads named databases into scratch names or into
  re-applied empty databases, with declared users and grants re-applied. Keeping that means
  per-app restore, the rebuild sequence of ADR 30 and every refusal stay as they are. The cost
  is restore time proportional to the server's size, which EP-5's drill measures against the
  four-hour objective.
  Date: 2026-12-02

- Decision: A PostgreSQL server's chain contains every app database on it, including roles and
  password verifiers, and an app database's data leaves backups only when the points age out.
  Rationale: A physical backup cannot be narrowed to one database. Backups are reachable only
  by the operator (UC-3 `protect-personal-data`), a restore extracts one database and loads
  nothing else, and data already lingers until retention plus the bucket's 30-day noncurrent
  window (ADR 28). EP-3 records this as an amendment to ADR 30 and ADR 37.
  Date: 2026-12-02

- Decision: Redis, volumes, PostgreSQL before 17, read-back verification and unchanged-database
  skipping are left as they are (see Vision & Scope).
  Rationale: None is needed to meet IR-56, and each would add a format or weaken a guard.
  Date: 2026-12-02


## Outcomes & Retrospective

(To be filled during and after implementation.)
