---
id: 292
slug: prove-incremental-recovery-points-with-a-vm-loss-drill-and-roll-them-out-to-the-intranet
title: "Prove incremental recovery points with a VM-loss drill and roll them out to the intranet"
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
      at: 2026-12-04T05:52:41Z
      mode: "implement"
      note: "M1 measured and recorded; M2 drill under way"
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-12-04T22:17:47Z
      mode: "implement"
      note: "M2 drill passed in 43 min; M3 v0.33.0 on Labs with chains healthy"
---

# Prove incremental recovery points with a VM-loss drill and roll them out to the intranet

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

MasterPlan 40 (`docs/masterplans/40-make-scheduled-database-backups-incremental.md`) changes how
PostgreSQL and ClickHouse recovery points are made, signed and restored. ADR 28
(`docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md`)
says the four-hour rebuild counts as met only after a timed drill, repeated for any release that
changes a backup, receipt or rebuild format. The repository's rule is that a release counts when
the intranet runs on it. This plan supplies both proofs and closes IR-56
(`docs/improvement-requests/make-scheduled-database-backups-incremental.md`).

After this plan there are three recorded results. On a disposable context, a 5 GB PostgreSQL
app database with about 10 MB changed between points produced increments under 5% of its size
with under one CPU-minute per run (AC-1). A deleted VM was rebuilt with its data from chain
points inside four hours (AC-5). On the Labs intranet, a day of backups for its largest app
database wrote and computed at least ten times less than full dumps did (AC-6). The intranet
runs the release that contains the change.


## Progress

- [x] M1: the 5 GB measurement on a local context, recorded in `docs/audits/`. Acceptance:
  IR-56 AC-1's three numbers. Pass, 2026-12-03,
  [ep292-incremental-recovery-point-cost-2026-12-03.txt](../audits/ep292-incremental-recovery-point-cost-2026-12-03.txt):
  on a 5.5 GB PostgreSQL 18 server one full (302 MB, 52 CPU-s), then eight increments of
  1.76 to 1.83 MB (0.033% of the database) at 21 CPU-s each, after about 13 MB of WAL each.
- [x] M2: the VM-loss drill from chain points on a disposable cloud context, timed, recorded in
  `docs/audits/`, and ADR 28 amended with the result. Acceptance: service answers with its data
  within four hours of starting the rebuild. Pass, 2026-12-04,
  [ep292-vm-loss-drill-2026-12-04.txt](../audits/ep292-vm-loss-drill-2026-12-04.txt): 43 minutes
  from the rebuild's start to the recorded rows of two servers and three app databases matching (chains of two to four
  runs, app-a and app-b from drill-pg's point), the login page answering, `server status` healthy.
  The run paused 12 h before the rebuild on a drill-script defect (it drove another session's
  automation Chrome); the clock restarted with the rebuild. No runbook change was needed.
- [x] M3: a release containing plans 288 to 291 passes its three release proofs, and the Labs
  intranet runs it with every PostgreSQL 17+ server, its app databases and every ClickHouse
  schedule on chain producers. Acceptance: `nagarectl server status` healthy for every database
  and the deploy-and-login check passes. Pass, 2026-12-04: v0.33.0 (`badab1da`) published with a
  green full gate, the rehearsal from v0.32.0 and the intranet move (whose check includes the
  login redirect). The platform's six PostgreSQL servers took chains with the upgrade.
  `labs-postgres` re-planned at 20:06 (restart 15 s): full `e127ecf3` 5.08 GB in 6 m 37 s, then
  increment `bcd3fe11` 2.7 MB in 21 s, both ingested. kotei, kansoku and mori-registry re-planned
  (their PostgreSQL schedules suspended, graded "from server labs-postgres"; `kansoku-ch` takes
  `chchain` fulls). `labs-clickhouse` re-planned at 21:41 with the operator's go-ahead for the
  IR-61 restart; full `f8beb6bd` and increment `32fa0269` ingested. At 22:20 every recovery
  point row of `server status` was healthy. `hanmoto-pg` is declared in Hanmoto's repository and
  changes over at its next deploy; until then it keeps its own dumps.
- [ ] M4: one day of Labs measurements against IR-56's baseline, recorded; IR-56 marked
  completed; the production-readiness checklist updated. Acceptance: IR-56 AC-6.


## Surprises & Discoveries

- The first v0.33.0 candidate (`f610992b`) refused the intranet's first plan, before any change:
  "accepted cloud scope differs from the selected Pulumi resource catalog". 55a9b4ac had dropped
  the admin API reader's two custom roles from the catalog, and a context that accepted them
  cannot retire them. Evidence: `~/.local/state/nagare/releases/v0.33.0/f610992b…/intranet/`.
  Filed as IR-64 (`docs/improvement-requests/retire-a-cloud-catalog-entry-a-context-accepted.md`).


## Decision Log

- Decision: The 5 GB measurement runs on a local context and the drill on a disposable cloud
  context.
  Rationale: Size and CPU of a producer Job do not depend on the cloud. The rebuild does: it
  replaces a VM and its disk and reads the bucket with escrowed keys.
  Date: 2026-12-02

- Decision: If the drill misses four hours because each app database's restore materializes the
  server's chain again, the fix is made in the restore of plans 289 and 290 (materialize once
  per server), not by relaxing the objective.
  Rationale: The objective is the operator's (ADR 28). Materializing per restore was chosen for
  simplicity and this drill is its test.
  Date: 2026-12-02


- Decision: Revert 55a9b4ac for v0.33.0 and keep the admin API reader's custom roles.
  Rationale: The cloud stage cannot retire an accepted catalog entry, so the change blocked every
  context running the admin API with lifecycle events. The role-ID clash it fixed affects only a
  disposable context rebuilt in the same project. Operator's choice; retirement is IR-64.
  Date: 2026-12-04


## Outcomes & Retrospective

(To be filled during and after implementation.)


## Context and Orientation

Terms. A *chain point* is a scheduled recovery point that depends on earlier ones back to a
daily full. A *context* is a named target installation selected with `nagarectl --context NAME`;
a `mode=local` context is a k3d cluster with a MinIO store on the workstation, and a cloud
context is one GCP project. The *Labs intranet* is the installation operated from
`mori://tan/tan-ng-labs`; its evidence for IR-56 is in that project's
`docs/runbooks/operations.md`, section "Kotei on Labs" (artifact URI pending).

What exists when this plan starts, from the other children of MasterPlan 40, all complete:

- `docs/plans/288-let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain.md`:
  chain-aware receipts, ingestion, `server status` grading and reviewed prune.
- `docs/plans/289-back-up-and-restore-a-postgresql-server-as-a-daily-full-plus-incremental-base-backups.md`:
  PostgreSQL 17+ servers take a daily full and 15-minute incremental base backups; `db restore`
  and `db restore-rebuilt` work from a chain point. An existing server changes over through one
  reviewed re-plan (`db create postgres NAME --save-plan DIR`, `inventory apply`) and restarts
  once.
- `docs/plans/290-restore-one-app-database-from-its-server-s-chain-and-stop-the-per-app-postgresql-dump-schedule.md`:
  app databases on such servers are restored from the server's chain; their own schedules are
  suspended on their next reviewed re-plan.
- `docs/plans/291-make-clickhouse-scheduled-backups-incremental-with-native-base-backups.md`:
  ClickHouse schedules take a daily full and increments.

Baseline from IR-56, read on Labs on 2026-12-02. Before the Kotei data was reduced: the app
database `kotei-pg` was 5.6 GB, each dump a 4.43 GB object taking about 11 minutes of every 15
with 2 to 4 cores in the Job and about 1.4 cores in `labs-postgres`, about 425 GB uploaded a
day. After the reduction: one dump was 645 MB and took 1 minute 55 seconds, which is about
62 GB a day.

The rebuild procedure is `docs/runbooks/disaster-recovery.md`, lines 111 to 239: verify an
escrowed recovery point (`db verify-escrowed-backup`), record rebuild decisions
(`inventory rebuild-decisions --recovery-point …`), `inventory rebuild`, then
`db restore-rebuilt` for each server and `db app-database restore-rebuilt` for each app
database. The last drill is `docs/audits/ep245-vm-loss-drill-2026-11-04.txt` (85 minutes, full
dumps) with its app-database companion
`docs/audits/ep246-app-database-vm-loss-drill-2026-11-04.txt`. There is no drill script; the
audits list the commands.

Rules that apply (from `CLAUDE.md`). Every command acts only on the active context's project.
Cloud-mutating commands need the operator's go-ahead: rehearse, then ask once for the bounded
sequence. When a guard or script refuses, stop and report. A release proves three things: the
full gate is green, the upgrade rehearsal (`just release-rehearse REV PREVIOUS`) reads seeded
data back unchanged, and the real intranet context upgrades and passes the deploy-and-login
check. Releases are cut with the `nagare-release` skill.


## Plan of Work

**M1, the 5 GB measurement.** On a local context, create a PostgreSQL 18 server and one app
database on it, load about 5 GB into the app database (`pgbench -i -s 350` reaches that size),
and let the server's schedule run: one full, then at least eight increments with a short
`pgbench` burst of about 10 MB of change between them. For each run record the object's size
from the store listing and the Job pod's CPU seconds (the container's cgroup `cpu.stat`
`usage_usec`, read before the pod is removed, or the local metrics if the context has them).
Confirm from the receipts that only the first run is a full. Write the table and the commands
to `docs/audits/ep292-incremental-recovery-point-cost-<date>.txt`.

**M2, the drill.** On a disposable cloud context (never the intranet), with the operator's
go-ahead for the whole sequence: bootstrap the candidate, create a PostgreSQL server with two
app databases and a ClickHouse server with one, load recognisable data, let chains reach at
least a full and several increments, escrow the signing keys, and note row counts. Delete the
VM. Start the clock, follow `docs/runbooks/disaster-recovery.md` using the newest chain point of
each server, and stop the clock when the app answers with its data and the row counts match.
Record the timeline in `docs/audits/ep292-vm-loss-drill-<date>.txt` and amend ADR 28's decision
5 with the date, the time and the release. Fix the runbook wherever the drill showed it wrong.
If the time exceeds four hours, apply the Decision Log entry above and repeat.

**M3, release and intranet.** Cut a release with the `nagare-release` skill. With the
operator's go-ahead, upgrade the Labs context to it, then re-plan and apply, in this order and
one review each: each PostgreSQL server (its pod restarts once; tell the operator before
applying), each app database on those servers, each ClickHouse server and app database. After
each server, wait for its first full and one increment, ingest them
(`db backup-receipts NAME --all --save-plan DIR`), and check `nagarectl server status` before
moving on. Do not re-plan an app database until its server's chain grades healthy. Run the
deploy-and-login check.

**M4, the day's measurement and closing.** After a full UTC day on chain producers, read for
`labs-postgres`: the bytes written under `databases/labs-postgres/` that day from the bucket
listing, and the producer Jobs' CPU seconds from VictoriaMetrics, as IR-56 did. Compare with
both baselines above and record the figures in this plan and in the improvement request. Mark
IR-56 `completed` in its frontmatter and in `docs/improvement-requests/log.md`, and update
section 2 of `docs/releases/production-readiness-checklist.md`. Tell the operator that the
3.13 TiB of earlier full dumps is removed only by the reviewed prune
(`db app-database prune-scheduled-backups`), which this plan does not run for them.


## Concrete Steps

From the repository root in the dev shell.

```bash
# M1, on a local context (docs/user/local-development.md)
nagarectl --context <local> server status
kubectl -n <namespace> get pods -l nagare.dev/database-job=<server>

# M3, per PostgreSQL server on the intranet context, after the operator's go-ahead
nagarectl --context <labs> db create postgres <server> --save-plan /tmp/replan-<server>
nagarectl --context <labs> inventory apply /tmp/replan-<server> --yes
nagarectl --context <labs> db backup-receipts <server> --all --save-plan /tmp/ingest-<server>
nagarectl --context <labs> inventory apply /tmp/ingest-<server> --yes
nagarectl --context <labs> server status
```

Expected after M3, for every database row of `server status`:

```text
Recovery-point freshness: healthy; age=<under 1800>s; objective=hourly
```


## Validation and Acceptance

- IR-56 AC-1: in M1's table, every run after the first uploads under 5% of the database's size
  (under 250 MB for 5 GB) and its Job uses under 60 CPU-seconds, and a full appears only once
  in the day.
- IR-56 AC-5: no resource rendered for a database is owned by anything but Nagare's inventory
  (the drill's context shows only Nagare's StatefulSets, claims and CronJobs), and M2's clock
  reads under four hours.
- IR-56 AC-6: M4's bytes per day and CPU seconds per day are each at least ten times lower than
  full dumps of the same database.
- The intranet's `server status` is healthy for every database and the deploy-and-login check
  passes on the released version.


## Idempotence and Recovery

M1 and M2 use contexts made for them and deleted afterwards. In M3 every step is a reviewed
plan; a server that does not come back after its restart follows the stuck-rollout path in
`docs/user/managed-databases.md`. Until an app database is re-planned it keeps its own dumps, so
stopping part-way through M3 leaves every database with scheduled recovery points. If a server's
chain does not grade healthy, stop there: do not suspend its app databases' dumps, and report.


## Interfaces and Dependencies

Requires plans 288, 289, 290 and 291 complete. Uses the `nagare-release` skill for the release,
`just release-rehearse` for the upgrade rehearsal, and the operator's go-ahead for every
cloud-mutating sequence. It changes no code unless a drill finding requires a fix, which lands
under the plan that owns the code.
