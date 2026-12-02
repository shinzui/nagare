---
type: Improvement Request
title: Make server status finish in seconds
description: Bring nagarectl server status on a context with a few dozen backup schedules from about five minutes to under a minute, by listing each prefix once through an in-process storage client and verifying recovery points without downloading archives.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-02T10:38:06Z"
requestId: IR-60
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
      Author review at Nagare 128ba540 against Nagare.Ops.Status, scheduledReceiptScanSource in
      cli/nagarectl/app/Nagare/Cli/Data/ScheduledReceipts.hs and Nagare.Inventory.ScheduledGcs. The
      timing was measured on tan-ng-labs with nagarectl v0.32.0 on 2026-12-02, from an operator
      laptop. The command was not profiled, so the split of the time between listing and
      verification is not measured.
acceptanceCriteria:
  - id: AC-1
    statement: On tan-ng-labs, with every schedule converged and a new run under each, `server status` finishes in under 60 seconds.
    verification: Run `time nagarectl server status` on tan-ng-labs from an operator laptop and record the wall time before and after.
  - id: AC-2
    statement: Grading a recovery point does not download the run's archive. The signed receipt plus the provider's stored checksum or generation is the evidence.
    verification: Measure the bytes downloaded during one `server status` run against the combined size of the newest archives. They should be on the order of the receipts' size.
  - id: AC-3
    statement: Listing and reading a source's objects does not start a subprocess per object.
    verification: Trace process creation during `server status` and confirm the number of `gcloud` or `gsutil` processes does not grow with the number of runs or sources.
  - id: AC-4
    statement: Independent probes run concurrently, with a bounded concurrency.
    verification: Compare the wall time of `server status` with the sum of its probes' times, both reported under a `--timings` flag or a trace.
---

# Improvement Request: make server status finish in seconds

**Authored by:** a `claude-code` session fixing `nagarectl server status` on the `tan-ng-labs`
intranet, running Nagare v0.32.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-02.

## Why

On tan-ng-labs, with every backup schedule healthy and converged, `nagarectl server status`
took 5 minutes 15 seconds to print 53 rows. An operator who has to wait that long for a health
check runs it less often. A slow check also hides problems like the one IR-59 describes, where the
command cannot be told apart from one that is stuck.

Thirty of the rows are recovery points, one for each scheduled backup source. For each source,
`scheduledReceiptScanSource NewestVerified`:

- lists every run on the prefix, and on Labs a prefix holds up to about 4,200 runs;
- verifies the newest run by reading its receipt and its archive, which for a large app database
  is hundreds of megabytes;
- does this through `gcloud storage` subprocesses (`Nagare.Inventory.ScheduledGcs`), one at a
  time, and one source after another.

## Requested change

- Grade a recovery point from the signed receipt and the provider's metadata for the archive
  (stored checksum, size, generation), without downloading the archive. The receipt's HMAC already
  binds the archive's digest. Downloading the whole archive belongs to an explicit verify or
  restore drill.
- Read GCS through an in-process client, with one listing per prefix, instead of a subprocess per
  call. `mori://shinzui/nagare/plans/293-verify-scheduled-backup-receipts-in-nagarectl-with-one-read-of-each-exact-version`
  moves the CLI onto the single-read path; this request asks that `server status` also benefit.
- Run independent probes concurrently, with a limit.
- Keep listings small. Once retention works
  (`mori://shinzui/nagare/okf/improvement-requests/concepts/IR-58`), a prefix should hold
  hundreds of runs, not thousands.

## Related

- `mori://shinzui/nagare/okf/improvement-requests/concepts/IR-59`: bounds the number of runs
  verified after a schedule change.
- Labs evidence is in `mori://tan/tan-ng-labs`, project-relative `docs/runbooks/operations.md`,
  section "Backups and restore" (artifact URI pending).
