---
id: 288
slug: let-a-scheduled-recovery-point-depend-on-an-earlier-one-and-grade-and-prune-the-whole-chain
title: "Let a scheduled recovery point depend on an earlier one, and grade and prune the whole chain"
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
      at: 2026-12-02T09:06:40Z
      mode: "implement"
      note: "M1-M3 implemented and M4's rules and tests; mutation records and ADR remain"
---

# Let a scheduled recovery point depend on an earlier one, and grade and prune the whole chain

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

Today every scheduled recovery point of a database is a full copy, and the code assumes a point
stands alone. Incremental backups need a point to depend on earlier ones: a daily full, then
small increments, each taken against the one before. This plan adds that dependency to Nagare's
receipts, ingestion, freshness grading and retention, with no producer changed yet.

After this plan, a receipt may say which earlier run it was taken against. `nagarectl server
status` calls such a point fresh only if every run back to its full is present, and otherwise
reports the objective as breached and names the missing run. `db prune-scheduled-backups` never
selects a run that a kept run depends on. You can see it working in the test suite: a fabricated
chain with one increment deleted grades as breached with the deleted run's id in the message,
and a prune over mixed chains keeps every base of every kept point.

This is the first child of MasterPlan 40
(`docs/masterplans/40-make-scheduled-database-backups-incremental.md`), which answers IR-56
(`docs/improvement-requests/make-scheduled-database-backups-incremental.md`). It meets IR-56's
AC-2 and AC-4 at the level of rules. The first real producer of chain points is the PostgreSQL one in
`docs/plans/289-back-up-and-restore-a-postgresql-server-as-a-daily-full-plus-incremental-base-backups.md`.


## Progress

- [x] M1 (2026-12-02): a version 6 receipt with a `chain` field parses and authenticates, version
  4 and 5 receipts parse exactly as before, and `Nagare.Inventory.BackupChain.resolveChain`
  returns the ordered chain or the first broken link. Evidence: `Nagare.Test.Backup.Chain`
  ("a version 6 receipt carries…", "…of any other shape refuses; versions 4 and 5 have none",
  "a chain resolves from its full…") pass.
- [x] M2 (2026-12-02): ingestion accepts a chain run only with its base accepted or in the same
  batch, stores the three chain attributes, orders its Job after the base's ingestion Job and
  pins the `chain` object in the in-cluster check. Evidence: BatchIngest "EP-288: a chained run
  is ingested only after its base, accepted or in the same batch" passes.
- [x] M3 (2026-12-02): the recovery-point scan and the lifecycle collector grade a point through
  its whole chain; a missing or altered ancestor is a breach that names the run. Evidence:
  Chain "IR-56 AC-2: a deleted increment breaches the objective and names the missing run" and
  EventsBackupSpec "a point whose chain is broken does not refresh its schedule; an intact
  successor does (EP-288)" pass.
- [x] M4 (2026-12-02): retention keeps every ancestor of a kept point; planning and admission
  of a prune refuse a base whose dependant is kept; a whole chain past policy is pruned in one
  review, dependants first. Evidence: Retention "IR-56 AC-4: a prune keeps every base of a kept
  point and takes a whole past-policy chain, dependants first" and Chain "retention keeps every
  run a kept run depends on…" pass; the records `EP288-split-drops-ancestors`,
  `EP288-admission-ignores-chain`, `EP288-grade-ignores-break` and `EP288-ingest-ignores-base`,
  and `EP183-admission-admits-kept-run` regenerated for the new admission line, are killed:
  `just mutation-sweep 04f6a1de` reported "218 killed, 0 not".
- [x] M5 (2026-12-02): [ADR 43](../adr/0043-scheduled-recovery-points-may-form-signed-chains.md)
  records the chain contract, and `docs/user/backups-and-disaster-recovery.md` describes chained
  points ("Chained points") in its managed-database retention section.


## Surprises & Discoveries

(None yet.)


## Decision Log

- Decision: A run stays one archive object and one receipt object. A version 6 receipt adds one
  payload field, `chain`, with keys `full`, `base`, `baseReceipt` and `state`.
  Rationale: About forty places assume one archive and one receipt per run (listing
  classification, ingestion pins, the prune Job, events, escrow, restore). A link between runs
  leaves all of them valid.
  Date: 2026-12-02

- Decision: When grading, only the newest run's archive is downloaded and hashed. An accepted
  ancestor is checked by its pinned object version and length. An ancestor not yet accepted is
  checked by authenticating its receipt and finding its archive listed.
  Rationale: Hashing every ancestor on every `server status` would download the day's full each
  time. A pinned version identifies the exact bytes that ingestion already hashed. Every link is
  hashed in full at ingestion and again at restore.
  Date: 2026-12-02

- Decision: A chained run's ingestion Job is ordered after its base's ingestion Job
  (`OrderedAfter` across the two receipt scopes); the scope also records the three chain
  attributes. `pendingScheduledRuns` stays a list of run ids: apply order comes from the
  dependency, and the review drops a run whose base is neither accepted nor verified in it.
  The prune review's generic rule ("a scope that names a run protects it") skips the schedule's
  own receipt scopes; protection inside a chain is the retention closure, and every run a
  protected run depends on is protected too.
  Rationale: The inventory graph already refuses a dangling dependency and orders apply, so the
  "base first" rule needs no second mechanism. Without the skip, every base would protect
  itself through its dependant and no chain could ever be pruned.
  Date: 2026-12-02

- Decision: A broken point at least as new as the newest intact one grades the objective as
  breached, whatever the intact point's age (`gradeRecoveryPoints`). The collector instead
  records no new point for a broken one, so its schedule ages from its last intact point. An
  accepted ancestor is checked by its pinned object and receipt versions being live in the
  provider's version listing (which gives no lengths); an ancestor not yet accepted by its
  receipt's HMAC alone (`authenticatedReceiptChain`), not against a schedule revision.
  Rationale: IR-56 AC-2 asks that the breach never read healthy, and a 20-minute-old intact
  point would. A schedule revision can change mid-chain, and a base signed under the previous
  revision must not read as a break before it is ingested; ingestion and restore still verify
  every link in full. A version identifies exact bytes on both backends.
  Date: 2026-12-02

- Decision: Lifecycle event payloads do not change.
  Rationale: A completion still describes one archive. Consumers of `GET /v1/events` need no new
  field to act on a backup; the freshness event already carries the grade.
  Date: 2026-12-02


## Outcomes & Retrospective

Completed 2026-12-02. A scheduled recovery point may now depend on an earlier one: a version 6
receipt signs its chain link, ingestion accepts a run only after its base, `server status` and
the lifecycle collector grade a point through its whole chain and name a missing run, and
retention and prune keep every base of a kept point. No producer writes version 6 yet; EP-289
and EP-291 do. The durable rules are in
[ADR 43](../adr/0043-scheduled-recovery-points-may-form-signed-chains.md). One lesson for the
mutation tooling: adding a record changes `records.json`, which makes `just mutation-check`
select every record and run one Nix build each; `just mutation-sweep` proves them all in one
build and is the faster choice then.


## Context and Orientation

Terms used here. A *schedule* is a Kubernetes CronJob that Nagare renders for one source: a
managed database (`nagare-dbbackup-<name>`), an app database (`nagare-appdb-<name>`) or an
application volume (`nagare-volbackup-…`). A *run* is one execution of it. A run uploads one
*archive* to the backup bucket at `<prefix><job uid>.<format>` and one *receipt* beside it at
`<archive>.receipt.json`. The *run id* is the Job's Kubernetes UID. A receipt is a small JSON
envelope `{version, payload, hmacSha256}` signed with the schedule's HMAC key. *Ingestion* is the
reviewed operation (`db backup-receipts NAME --all --save-plan DIR`, then `inventory apply`) that
turns an uploaded run into an *accepted* run: an inventory scope holding the pinned object
versions, lengths and digests. Only an accepted run can be restored or pruned. The
*recovery-point objective* is `hourly` (a run every 15 minutes, warning at 30 minutes, breach at
60) or `daily`.

The modules this plan changes, all under `cli/`:

- `nagare-core/src/Nagare/Inventory/BackupReceipt.hs`. `parseScheduledBackupReceipt` (line 457)
  accepts version 4 (five payload fields: `sha256`, `jobUid`, `object`, `source`, `backup`) and
  version 5 (those plus `recoveryPoint`), checks the HMAC over the canonical payload, and
  returns `ScheduledBackupReceipt` (line 75). The *expectation* it checks against
  (`ScheduledReceiptExpectation`, line 62) is derived from the accepted CronJob's bytes, never
  from the receipt.
- `nagare-core/src/Nagare/Inventory/ScheduledReceipt.hs`. `inspectScheduledReceipt` (line 93)
  reads a receipt, authenticates it and downloads and hashes its archive.
  `verifyAcceptedScheduledReceiptPoint` (line 240) re-verifies an accepted run's pinned objects.
- `nagarectl/src/Nagare/Inventory/ScheduledIngest.hs`. `compileScheduledIngestScopeWithHistory`
  (line 241) builds one scope per run and stores `scheduled.backup.*` attributes (lines 465 to
  513). `pendingScheduledRuns` (line 168) finds runs to ingest. The ingest Job's script
  (`ingestScriptWith`, line 690) re-checks the receipt inside the cluster.
- `nagarectl/app/Nagare/Cli/Data/ScheduledReceipts.hs`. `scheduledRecoveryPointProbes` (line
  159) builds what `server status` grades; the scan at lines 423 to 562 lists the prefix and
  calls `Nagare.Inventory.BackupFreshness.newestRecoveryPoint`, which tries candidates
  newest-first and stops at the first that verifies.
- `nagare-core/src/Nagare/Inventory/BackupFreshness.hs` and
  `nagarectl/src/Nagare/Inventory/BackupRetention.hs`. `backupFreshness` grades an age;
  `splitByRetention` splits runs into kept and past policy under `standardRetention` (every
  point for 48 hours, the newest of each UTC day for 30 days, always the newest).
- `nagarectl/src/Nagare/Inventory/ScheduledPrune.hs` and
  `nagarectl/app/Nagare/Cli/Data/ScheduledPrune.hs`. `selectScheduledPruneCandidates` (line 191)
  picks past-policy runs; the CLI computes `protected` (lines 213 to 237): a run that another
  scope names, by scope id or receipt address, is never a candidate.
  `scheduledPruneRetentionAdmission` (line 549) re-checks the policy at admission. Each
  candidate gets its own prune scope and Job, which deletes the archive and then the receipt.
- `nagare-core/src/Nagare/Events/BackupCollector.hs`. The lifecycle worker discovers receipts in
  the bucket (`discover`, line 321) and emits `database.backup.freshness.changed` from
  `gradeSchedules` (line 538).

Relevant decisions. ADR 28
(`docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md`)
fixes the objective and the retention policy and says nothing deletes backups outside a reviewed
prune; its amendment says only signed recovery-point times enter the policy and that admission
re-evaluates it. ADR 27
(`docs/adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md`)
is why receipts bind the source's StatefulSet and volume UIDs. ADR 25
(`docs/adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md`) is why this
plan is proved by unit tests over fabricated receipts and has no native run of its own. No ADR
covers dependent recovery points yet; M5 writes it.

Two constraints. Files have a 1,000-line cap that the fast gate enforces, and
`ScheduledPrune.hs` is at 1,000 lines, so new prune logic goes in a new module. Mutation records
in `cli/nagarectl/test/mutations/` name `BackupReceipt.hs`, `ScheduledIngest.hs`,
`BackupRetention.hs`, `BackupFreshness.hs` and `ScheduledPrune.hs`, so `just mutation-check`
must pass before landing.


## Plan of Work

**M1, the receipt and the chain module.** In `BackupReceipt.hs`, accept version 6: the version
5 payload plus `chain`, an object with exactly the keys `full`, `base`, `baseReceipt` and `state`.
`full` is a Kubernetes UID. For a full run, `full` equals `jobUid` and `base` and `baseReceipt` are
JSON `null`. For an increment, `base` is a Kubernetes UID different from `jobUid` and
`baseReceipt` is 64 lowercase hex characters. `state` is JSON `null` or 64 lowercase hex
characters on any run: it is the SHA-256 of whatever the producer saved for its next increment
(for PostgreSQL, the object holding this run's backup manifest), and only producers read it. Any
other shape refuses. Add
`scheduledChain :: !(Maybe ChainLink)` to `ScheduledBackupReceipt`; versions 4 and 5 give
`Nothing`.

Create `cli/nagare-core/src/Nagare/Inventory/BackupChain.hs`:

```haskell
data ChainLink = ChainLink
  { full :: !Text
  , base :: !(Maybe Text)
  , baseReceipt :: !(Maybe ContentDigest)
  , state :: !(Maybe ContentDigest)
  }

data ChainRun = ChainRun
  { run :: !Text
  , link :: !(Maybe ChainLink)
  , receiptDigest :: !ContentDigest
  }

data ChainBreak
  = MissingRun !Text
  | ReceiptMismatch !Text
  | FullMismatch !Text
  | ChainCycle !Text

-- | The runs from the full to the named run, oldest first.
resolveChain :: Map Text ChainRun -> Text -> Either ChainBreak [ChainRun]

-- | How old a chain's full may be before the producer takes a new one.
fullInterval :: RecoveryPointObjective -> NominalDiffTime
```

`resolveChain` follows `base` links. It returns `MissingRun` for a base that is not in the map,
`ReceiptMismatch` when a base's receipt digest differs from the dependant's `baseReceipt`,
`FullMismatch` when two runs of one chain name different fulls, and `ChainCycle` if a run is
reached twice. A run with no link is a chain of one. `fullInterval` is one day for `hourly` and
seven days for `daily`. Register the module in `cli/nagare-core/nagare-core.cabal`.

**M2, ingestion.** In `ScheduledIngest.hs`, store `scheduled.backup.chain.full`,
`scheduled.backup.chain.base` and `scheduled.backup.chain.base.receipt.digest` for a version 6
run, and add the base run's ingestion scope to the new scope's dependencies, the same way the
scope already depends on the CronJob and signing Secret. Compilation refuses a run whose base is
neither accepted nor in the same batch, and refuses when the base's accepted receipt digest
differs from `baseReceipt`. `pendingScheduledRuns` returns runs ordered so a base precedes its
dependants. Extend `ingestScriptWith` so the in-cluster check accepts the version 6 field count
and compares the `chain` object with the values the plan pinned.

**M3, grading.** In `Cli/Data/ScheduledReceipts.hs`, a candidate verifies only if its chain
does. Build the `ChainRun` map from the accepted scopes' attributes and from the listed
receipts, call `resolveChain` for the candidate, then check the ancestors as the Decision Log
says: an accepted ancestor by its pinned version and length, an unaccepted one by its receipt's
HMAC and its archive being listed. If the newest candidate's chain is broken, the scan does not
fall back silently: it reports the newest intact point's age as before, and the status detail
adds which run broke which point, for example:

```text
Recovery-point freshness: unhealthy; age=4210s; hourly objective breached; point 7c1e… depends on missing run 2b9f…
```

Add the breaking run to `RecoveryPointGrade` in `BackupFreshness.hs` as an optional field so
`recoveryPointDetail` renders it. Make `BackupCollector.gradeSchedules` apply the same chain
check to the receipts it discovered, so the freshness event agrees with `server status`.

**M4, retention and prune.** In `BackupRetention.hs`, add a chain-aware split that takes each
run's base and returns `kept` as the policy's choice plus every ancestor of a kept run, and
`pastPolicy` as the rest. A run is past policy only when no kept run depends on it.
`acceptedPastPolicy`, `selectScheduledPruneCandidates` and `scheduledPruneRetentionAdmission`
use it; put new code in `cli/nagarectl/src/Nagare/Inventory/ScheduledPruneChain.hs`. In
`Cli/Data/ScheduledPrune.hs`, a dependant that is itself a candidate of the same review does not
protect its base, and the base's prune scope is ordered after its dependants' prune scopes, so a
whole chain goes in one review with the newest run deleted first. A stopped prune therefore
never leaves a kept point without a base. Add mutation records that remove the ancestor closure
from the split and from admission.

**M5, the ADR and the user page.** Write a new ADR in `docs/adr/` (next number, same frontmatter
as ADR 37) titled "Scheduled recovery points may form signed chains". It records: the link
fields; that a point is fresh only with its whole chain; that retention keeps ancestors; that
the producer takes a full instead of failing; the choice of native incremental mechanisms over
pgBackRest, WAL-G and deduplicated dumps, with the reasons in MasterPlan 40. Update the
retention section of `docs/user/backups-and-disaster-recovery.md`.


## Concrete Steps

Work in the repository root inside the dev shell (`direnv allow` once).

```bash
just gate-commit
```

runs the style check and the tests of the touched packages before each Haskell commit. To run
one group while developing:

```bash
cabal build nagarectl-test
"$(cabal list-bin -v0 nagarectl-test)" -p '/chain/'
```

Before landing M1 to M4:

```bash
just mutation-check HEAD <the commit before this plan's first commit>
just gate-fast
```


## Validation and Acceptance

Tests go beside the existing ones in `cli/nagarectl/test/Nagare/Test/Backup/` (`Scheduled.hs`,
`BatchIngest.hs`, `Retention.hs`, `Prune.hs`, `PruneWorld.hs`) and
`cli/nagarectl/test/InventoryRecoveryPointScanSpec.hs`. Each fabricates receipts with the test
suite's existing signing helpers. Required cases, each failing before its milestone:

- A version 6 receipt for a full and for an increment parses; one with `base` set and
  `baseReceipt` null, with an extra key, or with `full` different from `jobUid` on a full, is
  refused. Frozen version 4 and 5 fixtures parse to the same values as before.
- `resolveChain` on a full with three increments returns four runs oldest first; with the
  second increment removed it returns `MissingRun` naming it.
- A batch holding an increment without its base is refused; a batch holding both ingests the
  base first.
- IR-56 AC-2: with a chain whose newest point is 10 minutes old, deleting one increment makes
  the scan report a breach whose text contains that increment's run id, and never `healthy`.
- IR-56 AC-4: given two chains, one with its newest-of-day point inside 30 days and one wholly
  older, the split keeps every run of the first chain's kept point back to its full and marks
  every run of the second past policy; admission refuses a prune that names a base of a kept
  point; after the prune of the second chain, every kept point still resolves.

`just gate-fast` passes on the final commit and `just mutation-check` reports the new records
killed.


## Idempotence and Recovery

Every change is additive to parsing and stricter in selection, so re-running tests or re-planning
has no side effect. A context upgraded to this code has only version 4 and 5 runs, which have no
link and behave exactly as before; nothing is migrated. If M4's ordering proves wrong in the
prune world test, the safe fallback is to keep a base protected while any dependant's receipt
scope exists, at the cost of pruning a chain over several reviews; record that in the Decision
Log if taken.


## Interfaces and Dependencies

No prerequisite plan. This plan defines, for the other children of MasterPlan 40:

- The version 6 payload and `Nagare.Inventory.BackupReceipt.ScheduledBackupReceipt.scheduledChain`.
- `Nagare.Inventory.BackupChain` (`ChainLink`, `ChainRun`, `ChainBreak`, `resolveChain`,
  `fullInterval`).
- The scope attributes `scheduled.backup.chain.full`, `scheduled.backup.chain.base` and
  `scheduled.backup.chain.base.receipt.digest`.
- The rule a producer follows: take a full when no earlier run verifies, when the chain's full
  is older than `fullInterval`, when the source's StatefulSet or volume UID differs from the
  base receipt's, or when the engine refuses an increment.

A producer signs the version 6 envelope the same way the version 5 one is signed in
`cli/nagare-core/src/Nagare/Database/Backup.hs` (`receiptPreamble`): the HMAC-SHA256 of the
payload serialized with sorted keys and no spaces.
