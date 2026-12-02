---
type: Improvement Request
title: Grade recovery points across a schedule change without walking the history
description: Let server status accept a receipt signed under an earlier converged revision of a backup schedule, as ingestion already does, and bound how many runs one status probe verifies.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-02T10:38:06Z"
requestId: IR-59
status: proposed
origin: mori://tan/tan-ng-labs
reviews:
  - kind: model
    reviewer: process:claude-code/claude-opus-5-5
    reviewed_at: "2026-12-02T10:38:06Z"
    document_timestamp: "2026-12-02T10:38:06Z"
    scope: content-and-metadata
    outcome: commented
    provider: anthropic
    model: claude-opus-5-5
    effort: unspecified
    context: >-
      Author review at Nagare 128ba540 against scheduledReceiptScanSource (NewestVerified) in
      cli/nagarectl/app/Nagare/Cli/Data/ScheduledReceipts.hs, newestRecoveryPoint in
      Nagare.Inventory.BackupFreshness, and the EP-207 fallback in the same module's ingestion path.
      The Labs behaviour was observed with nagarectl v0.32.0 on 2026-12-02. No prototype ran.
acceptanceCriteria:
  - id: AC-1
    statement: Right after a reviewed schedule change converges, and before the new revision has produced a run, `server status` grades the source from the newest run signed under the earlier converged revision.
    verification: Change a database's backup schedule through a reviewed apply, then run `server status` at once. The recovery-point row should be OK, or graded by age, from the previous run, and the command should finish as quickly as it does when nothing changed.
  - id: AC-2
    statement: One status probe verifies at most a fixed number of runs per source, and when it gives up it says how many it tried and why none verified.
    verification: On a source with 1,000 runs, none of which verify under any accepted revision, run `server status`. It should finish within the budget, and the row should name the count and the first reason.
  - id: AC-3
    statement: A run signed under a revision that never converged is still rejected.
    verification: Sign a run under a revision that was never applied and confirm that status does not count it as a recovery point.
---

# Improvement Request: grade recovery points across a schedule change without walking the history

**Authored by:** a `claude-code` session fixing `nagarectl server status` on the `tan-ng-labs`
intranet, running Nagare v0.32.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-02.

## Why

On 2026-12-02, five backup CronJobs on tan-ng-labs were re-reviewed onto the staggered minutes
that v0.28.0 derives. Each reviewed apply changed the schedule's revision. Afterwards, `server
status` ran for many minutes without finishing, and the operator stopped it. Once every schedule
had produced one run under its new revision, the same command finished in about five minutes.

The `server status` recovery-point probe uses `scheduledReceiptScanSource NewestVerified`. It lists
every run of the schedule, then walks them newest-first through `newestRecoveryPoint`, verifying
each run until one passes. A run is verified only against the schedule's current revision.
Before any run exists under that revision, no run passes, so the probe verifies every run on the
prefix. On Labs that was about 4,200 runs each for `kansoku-pg` and `kansoku-ch`, and each
verification read the receipt and the archive through `gcloud` subprocesses. Nothing limits the
walk.

Ingestion already handles this. EP-207 verifies a run signed under an earlier converged revision
of the schedule against that revision (`convergedScheduleRevisions`, in the ingestion path of
the same module). The status probe does not use that fallback, so a correct, reviewed schedule
change is graded as no recovery point at all until a new run lands.

## Requested change

- In the status probe, verify a run against the converged schedule revisions, as ingestion does,
  so the newest run signed before the change still counts.
- Bound the walk. Verify at most a few runs per source, then report that none verified and why,
  instead of reading the whole history.
- When the newest run is under an earlier revision, mention that in the row's detail. For example:
  `newest point signed under the previous schedule revision; first run under the current one
  expected by 10:12`.

## Related

- `mori://shinzui/nagare/okf/improvement-requests/concepts/IR-60`: makes each verification
  cheaper. This request bounds how many there are.
- Labs evidence is in `mori://tan/tan-ng-labs`, project-relative `docs/runbooks/operations.md`,
  section "Backups and restore" (artifact URI pending). Until this lands, the runbook tells
  operators to run status only after every changed schedule has completed one run.
