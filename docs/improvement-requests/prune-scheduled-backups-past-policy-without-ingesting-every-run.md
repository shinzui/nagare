---
type: Improvement Request
title: Prune scheduled backups past policy without ingesting every run first
description: Let the reviewed prune of scheduled backups remove runs past policy that were never ingested, verified from the signed receipt and the provider's checksum, so retention does not wait on downloading thousands of archives.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-02T10:38:06Z"
requestId: IR-58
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
      Author review at Nagare 128ba540 against Nagare.Inventory.ScheduledPrune (notYetIngestedRuns),
      Nagare.Inventory.ScheduledIngest and ADR 28. Labs figures come from nagarectl v0.32.0 server
      status and a bucket listing on 2026-12-02. Split out of IR-56's section "Pruning must work at
      this scale". No prototype ran.
acceptanceCriteria:
  - id: AC-1
    statement: A reviewed prune can name runs past policy that were never ingested, and applying it removes them without first running `db backup-receipts --all`.
    verification: On a disposable context with 200 scheduled runs and none ingested, save a prune plan and apply it. Confirm that only the runs past `standardRetention` are gone, and that every run the policy keeps is still listed.
  - id: AC-2
    statement: Each run a prune removes is identified from its signed receipt and the provider's stored checksum, without downloading its archive.
    verification: Count the bytes the operator machine downloads during the prune in AC-1. They should be on the order of the receipts' size, not the archives'.
  - id: AC-3
    statement: A run whose receipt does not verify is reported and never deleted by the prune.
    verification: Corrupt one old receipt, save the prune, and confirm the plan names that run as unresolved and leaves its objects in place.
  - id: AC-4
    statement: The retention WARN in `server status` names the command that clears it when no run has been ingested.
    verification: With 4,000 uningested runs past policy, run `server status` and follow its advice to a clean retention row.
---

# Improvement Request: prune scheduled backups past policy without ingesting every run first

**Authored by:** a `claude-code` session fixing `nagarectl server status` on the `tan-ng-labs`
intranet, running Nagare v0.32.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-02.

## Why

After the five drifted backup CronJobs on tan-ng-labs were re-reviewed, `server status` still
reports:

```text
WARN  retention  personal/kansoku-ch: 2 accepted scheduled recovery point(s) past policy (…); review them with db app-database prune-scheduled-backups
WARN  retention  personal/kansoku-pg: 2 accepted scheduled recovery point(s) past policy (…); review them with db app-database prune-scheduled-backups
WARN  retention  personal/kotei-pg: 1 accepted scheduled recovery point(s) past policy (…); review them with db app-database prune-scheduled-backups
```

Following that advice fails. `notYetIngestedRuns` in
`cli/nagarectl/src/Nagare/Inventory/ScheduledPrune.hs` tolerates an uningested run only if it is
newer than every accepted run. Any older one refuses the whole prune:

```text
run … is not ingested and not newer than the newest accepted run; ingest it first (db backup-receipts --all)
```

On 2026-12-02 the bucket held 4,189 `kansoku-ch` runs and 4,213 `kansoku-pg` runs. A handful of
each had been ingested. `kotei-pg` held 215 runs, after the operator deleted 963 runs past policy
by hand. Ingestion verifies each run by downloading its receipt and archive on the operator's
machine, through `gcloud` subprocesses. For thousands of runs that takes hours, and for `kotei-pg`
it would have been terabytes. Retention therefore never happens, and the WARN never clears.

## Requested change

- Let a reviewed prune name runs past policy that were never ingested. Identify each one from its
  signed receipt (the HMAC already binds the schedule, the run and the archive's digest) and the
  provider's stored checksum, without downloading the archive.
- Keep ADR 28's guarantees: the prune is reviewed, it never deletes a run the policy keeps, and a
  run that does not verify is reported, never deleted.
- Report in `server status` how many runs are waiting to be ingested, so the backlog shows before
  it reaches thousands.

This applies to the existing full-dump runs even after incremental backups ship
(`mori://shinzui/nagare/okf/improvement-requests/concepts/IR-56`,
`mori://shinzui/nagare/masterplans/40-make-scheduled-database-backups-incremental`): those runs must
still age out.

## Related

- `mori://shinzui/nagare/okf/improvement-requests/concepts/IR-56`: its section "Pruning must work
  at this scale" now points here.
- `mori://shinzui/nagare/plans/293-verify-scheduled-backup-receipts-in-nagarectl-with-one-read-of-each-exact-version`:
  reduces each verification to one read of each version, but ingestion still downloads every
  archive.
- Labs evidence is in `mori://tan/tan-ng-labs`, project-relative `docs/runbooks/operations.md`,
  section "Backups and restore" (artifact URI pending).
