---
title: "Scheduled recovery points may form signed chains"
status: accepted
date: 2026-12-02
authors: [shinzui]
related:
  - docs/masterplans/40-make-scheduled-database-backups-incremental.md
  - docs/plans/288-let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain.md
  - docs/improvement-requests/make-scheduled-database-backups-incremental.md
  - docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md
  - docs/adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md
  - docs/research/established-backup-tooling-beneath-nagare-s-journal.md
---

# ADR 43 — Scheduled recovery points may form signed chains

## Status

Accepted. The contract is implemented by
[EP-288](../plans/288-let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain.md)
(MasterPlan 40), for IR-56. Its producers are the PostgreSQL and ClickHouse plans of the same
MasterPlan.

## Context

Every scheduled recovery point was a full copy of its database. Under the hourly objective
(ADR 28) that is a full dump every 15 minutes, and the cost grows with the database: a 5.6 GB
database on the Labs intranet spent 2 to 4 cores for 11 of every 15 minutes and wrote about
425 GB a day (IR-56). Points that cost only what changed must depend on earlier points, and
about forty places in the code assumed a point stands alone: receipts, ingestion, listing,
grading, retention, the prune Job, lifecycle events, escrow and restore.

## Decision

1. **A run is still one archive and one receipt.** A version 6 receipt is the version 5 payload
   plus one signed field, `chain`, with exactly the keys `full` (the chain's full run; a full
   names itself), `base` (the run this one was taken against, `null` for a full),
   `baseReceipt` (the SHA-256 of the base's receipt bytes) and `state` (the digest of what the
   producer saved for its next increment, which only producers read). Versions 4 and 5 stay
   valid and stand alone.
2. **One walk.** `Nagare.Inventory.BackupChain` resolves a run to its chain, oldest first, or to
   the first link that does not hold (a missing run, a base whose receipt differs from the one
   signed, a run of another chain, a loop). Grading, retention, ingestion and restore planning
   call it; nothing else walks links.
3. **Ingestion is base first.** A chained run is ingested only with its base accepted or in the
   same review, at the receipt it signed. Its ingestion Job is ordered after the base's, and its
   scope records `scheduled.backup.chain.full`, `.base` and `.base.receipt.digest`.
4. **A point is fresh only with its whole chain.** `server status` and the lifecycle collector
   check every run a point depends on. A point newer than the newest intact one whose chain is
   broken breaches the objective and names the run at fault. An accepted base is checked by its
   pinned versions being live; a base not yet accepted by its receipt's HMAC and its listed
   archive. Every link is hashed in full at ingestion and again at restore.
5. **Retention keeps bases.** The policy of ADR 28 chooses the kept points; every run a kept
   point, or a point an accepted restore names, depends on is kept too. A chain past policy is
   pruned whole in one review, each base after its dependants. Admission evaluates the same
   closure.
6. **A producer takes a full instead of failing.** It takes a full when no earlier run of its
   schedule verifies, when the chain's full is older than `fullInterval` (one day under
   `hourly`, seven under `daily`), when the source's StatefulSet or volume UID differs from the
   base receipt's (ADR 27), or when the engine refuses the increment.
7. **Native incremental mechanisms.** PostgreSQL 17's `pg_basebackup --incremental` and
   ClickHouse's `BACKUP … SETTINGS base_backup`, each run by a CronJob in Nagare's inventory. Not
   pgBackRest or WAL-G beside the StatefulSet, which bring their own catalogue and background
   retention (RES-6); not deduplicated logical dumps, which still read the whole database every
   15 minutes and add a repository password to escrow.

## Consequences

- A chain is as available as its weakest link. A deleted or altered run breaks every later
  point of its chain until the producer's next full, at most one day under `hourly`, and
  `server status` says which run.
- A point's restore reads every run back to its full, so restore time and the bytes kept grow
  with the chain, bounded by the full interval. Retention may keep up to one interval of runs
  beyond what ADR 28 alone would keep.
- Lifecycle event payloads are unchanged: a completion still describes one archive.
- Redis, application volumes and PostgreSQL before 17 keep standalone points; either can adopt
  the chain later without another change to receipts, grading or pruning.
