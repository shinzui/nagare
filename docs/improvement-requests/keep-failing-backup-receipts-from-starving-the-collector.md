---
type: Improvement Request
title: Keep failing backup receipts from starving the collector
description: Stop runs that repeatedly fail verification from using the backup collector's whole cycle budget, so newer backups are still verified and published, and report a collector that makes no progress.
generated:
  by: process:claude-code/claude-opus-5-6
  at: "2026-12-22T03:23:54Z"
requestId: IR-68
status: in-progress
targetPlan: mori://shinzui/nagare/plans/297-keep-failing-backup-receipts-from-starving-the-collector
origin: mori://tan/tan-ng-labs
acceptanceCriteria:
  - id: AC-1
    statement: With many due runs of one schedule that always fail verification, each larger than the cycle's byte budget, new valid runs of other schedules are still verified and published within a bounded number of cycles.
    verification: A collector test with 64 failing runs of 4 GiB recorded size, a clock advanced six minutes per cycle, and one new small valid run per schedule publishes every valid run within the documented bound; the same test fails on v0.33.0.
  - id: AC-2
    statement: A run refused from its receipt alone, before any archive read, does not count its archive size against the cycle's byte budget.
    verification: A collector test with a counting object store holds one 4 GiB run whose schedule metadata digest matches no expectation and a newer small valid run; one cycle reads no bytes of the first archive and publishes the second run.
  - id: AC-3
    statement: A backlog does not hide current freshness; each schedule's newest run is verified ahead of its older backlog, and a valid current backup is not graded breached because older runs are waiting.
    verification: A collector test with a backlog larger than one cycle and a fresh valid run per schedule grades every schedule fresh after the documented bound.
  - id: AC-4
    statement: A collector that has deferred runs and has verified none for longer than a documented period is visible as failing in the worker's metrics, with the schedule and reason that block it.
    verification: A worker test holds the collector in that state and asserts the metric; nagarectl or the worker log names the schedule and reason.
  - id: AC-5
    statement: The reason the intranet's kotei-pg receipts match no accepted revision is recorded, and valid receipts of that kind verify or are reported once as failed for good.
    verification: On the intranet the 64 kotei-pg runs leave the pending set, and database.backup.completed events resume for the running schedules.
---

# Improvement Request: keep failing backup receipts from starving the collector

**Created:** 2026-12-21, while investigating missing events on the intranet in
`mori://tan/tan-ng-labs` (v0.33.0).

## Why

The intranet has published no `database.backup.completed` event since 2026-12-07T18:02:38Z, while its
backup CronJobs kept completing every 15 minutes. The newest recovery point the collector has
verified for any schedule is from 2026-11-30, and it grades all ten schedules it has a grade for as
`breached`. That grade reflects the collector's backlog; it says nothing about whether the newer
backups are good.

On 2026-12-21 the worker's receipt loop reported:

| Metric | Value |
| --- | --- |
| `nagare_events_receipts_verified` | 0 |
| `nagare_events_receipts_pending` | 64 |
| `nagare_events_receipts_deferred` | 22,951 |
| `nagare_events_receipts_oldest_pending_seconds` | 2,244,228 (26 days) |
| `nagare_events_cycle_failing{loop="receipts"}` | 0 |

All 64 pending runs belong to `personal/kotei-pg`, were written from 2026-11-25 to 2026-11-30, and
fail with "scheduled receipt schedule metadata differs from accepted native evidence". They have been
tried 25 to 109 times each. Their archives are 3.7 to 5.0 GiB.

The code explains the stall (`cli/nagare-core/src/Nagare/Events/BackupCollector.hs`):

- `collectOnce` sorts due runs oldest first, and `withinBudget` stops at the first run that would
  pass 256 MiB. It always admits the first run, so one oversized archive takes a whole cycle.
- That charge is for bytes never read. `inspectScheduledReceiptAt` checks the receipt first and returns
  this refusal before it fetches the archive, but `withinBudget` has already charged the archive's
  listed size.
- `failedEntry` caps the retry delay at six hours. The worker ran 322 receipt cycles in about 31
  hours, or about 62 in six hours. The 64 failing runs therefore come due about as fast as cycles
  can retry them, and being the oldest they always go first.

The cause was inferred from those figures and the source. It has not been reproduced in a test.
Nothing reports the state as a fault: the loop's cycles succeed, and `/health/ready` answers ready.
`database.backup.failed` is not published either, since this reason is classified as retryable.

It is not known why the `kotei-pg` receipts match no accepted revision. That schedule has since been
suspended. The Pod was also OOMKilled at its 512Mi limit on 2026-12-20; no link to this stall has
been established.

## Requested change

Keep retries from displacing new work. Options include a separate, smaller retry budget, choosing
runs fairly across schedules, and ordering by next due time. Verify each schedule's newest run before
its backlog. Check receipts before choosing which archives fit the byte budget, so that a run refused
from its receipt alone costs only the receipt read.

Decide when a metadata mismatch is final. If no accepted revision can ever match, publish
`database.backup.failed` once and stop retrying; if a later accepted revision could match, retry when
the accepted history changes instead of on a timer.

Expose a stalled collector in the metrics, and find out why the `kotei-pg` receipts mismatch.
[IR-59](grade-recovery-points-across-a-schedule-change-without-walking-the-history.md) concerns
receipts signed under an earlier schedule revision in `server status` and may share that cause.

## Planning

[ExecPlan 297](../plans/297-keep-failing-backup-receipts-from-starving-the-collector.md) implements this
request. As of 2026-12-26:

- AC-1 to AC-4 are met by tests. The starvation tests fail on v0.33.0 and pass on the fix, which
  v0.34.0 carries.
- The cause asked about above is found. The 64 `kotei-pg` receipts do match an earlier accepted
  revision; v0.33.0 reported the current revision's mismatch in place of the real failure. That
  failure is inferred to be the 20-second deadline on archive downloads of 3.9 to 5.3 GB.
- AC-5 is open. On v0.34.0 one of the 64 runs completed, then publication stopped again on 2026-12-23
  because archives larger than the worker's scratch volume got its Pod evicted. v0.35.2 checks archives
  without storing them, and v0.36.0 considers large older archives last. The intranet runs both fixes,
  but no record yet shows that all 64 runs are accounted for and that publication resumed.
