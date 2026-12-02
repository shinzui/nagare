---
id: 293
slug: verify-scheduled-backup-receipts-in-nagarectl-with-one-read-of-each-exact-version
title: "Verify scheduled backup receipts in nagarectl with one read of each exact version"
kind: exec-plan
created_at: 2026-12-02T08:28:26Z
intention: "intention_01m8txtffwe50t2azjntq7gw7w"
provenance:
  created_by:
    model: "claude-opus-5-5"
    harness: "claude-code"
    at: 2026-12-02T08:28:26Z
---

# Verify scheduled backup receipts in nagarectl with one read of each exact version

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

A scheduled backup becomes something a restore can use only after `nagarectl` verifies it. The
command checks the run's signed receipt and computes the SHA-256 of its archive. Today the CLI
downloads every object twice on the operator's machine: once at the current version and once at
the exact provider version (a GCS generation or a MinIO version ID). It also downloads the archive
before it has checked whether the receipt is genuine for the current schedule. The `nagare-events`
collector already verifies runs more cheaply. It lists the live versions once, reads each exact
version once, and authenticates the receipt before downloading the archive
(`inspectScheduledReceiptAt`, added by EP-233 in commit `0c29ee57`).

After this change, the CLI uses that same single-read path for receipt ingestion
(`db backup-receipts`, `db app-database backup-receipts`, `storage backup-receipts`, with
`--backup-id` or `--all`), for receipt listings, for the `recovery point` rows of
`server status` and `doctor`, and for the restore pre-check of an accepted run. Each run's archive
is downloaded at most once, and never for a receipt that fails authentication. The bytes an
operator pulls from the bucket are halved. Verification still binds the review to the same
provider versions, digests and lengths.

On tan-ng-labs on 2026-12-02, ingesting the backlog of `kotei-pg` runs this way would have meant
about 10 TB of downloads to the operator's laptop. The 1,168 runs averaged about 4.4 GB, and each
was read twice. Origin: `mori://tan/tan-ng-labs` (project-relative `docs/runbooks/operations.md`,
section "Backups and restore"; artifact URI pending). The broader request is
[IR-56](../improvement-requests/make-scheduled-database-backups-incremental.md). This plan does not
remove the archive download.


## Progress

- [ ] M1: Pairing a run's live receipt and archive versions, and verifying a run against the current
  and earlier schedule revisions, are one shared function in `nagare-core`. The collector uses it.
  `EventsBackupSpec` passes and the four `EP233-*` mutation records are still killed.
- [ ] M2: `backup-receipts --backup-id` and `--all` verify through one versioned listing plus one read
  of each exact version. A counting-reader test shows exactly one receipt read and one archive read
  per verified run, and no archive read for a receipt that fails authentication. The saved review
  for a fixture run has the same digest as before the change.
- [ ] M3: Receipt listings, `server status` and `doctor` recovery-point rows, and the restore
  pre-check of an accepted run use the single-read path. The listing's row text is unchanged for
  the fixtures. `just local-app-database-smoke <context>` passes on a bootstrapped local context.
- [ ] Landed: `just gate-fast`, `just mutation-check <rev> <base>` and `just land` pass on the
  final revision.


## Surprises & Discoveries

(None yet.)


## Decision Log

- Decision: A single read of a version taken from a complete live listing replaces the paired
  current-and-exact reads. Rationale: the paired reads checked that the bytes hashed belong to the
  version the review pins, and that the version was live when inspected. In the single-read path the
  listing supplies the live version, and the reader's response names the version it returned
  (`StoredObject.storedVersion`). Any mismatch refuses, so the review pins the same immutable
  version with the same digest and length. The apply-time ingestion Job
  (`cli/nagarectl/src/Nagare/Inventory/ScheduledIngest.hs`) still rereads both pinned versions
  inside the cluster and checks bytes and HMAC, so admission's guarantee is unchanged. Date:
  2026-12-02.
- Decision: The receipt format, the apply-time ingestion Job, accepted scope overrides and the
  pruning path stay unchanged. Archives are still downloaded and hashed. Trusting provider
  checksums or skipping the archive download is IR-56's question, not this plan's. Date:
  2026-12-02.
- Decision: `db verify-escrowed-backup` and volume snapshot restores
  (`cli/nagarectl/src/Nagare/Inventory/VolumeRestoreSource.hs`) keep the current `ObjectReader`
  path. Escrow verification must work without the cluster, against an offline MinIO copy with a
  private credential file (F41). Volume snapshots are a different object layout. Neither reads more
  than one run per command. Date: 2026-12-02.
- Decision: On GCS, the CLI reads through the in-process gogol reader that `nagarectl events
  collect` already uses, which proves bucket ownership first, instead of `gcloud storage`
  subprocesses. Rationale: one reader for the CLI and the collector, with ownership proved before
  any read, as the inventory store's reader does. Date: 2026-12-02.
- Decision: Coordinate with [MasterPlan 40](../masterplans/40-make-scheduled-database-backups-incremental.md),
  which leaves read-back verification out of its scope.
  [EP-289](289-back-up-and-restore-a-postgresql-server-as-a-daily-full-plus-incremental-base-backups.md)
  M4 checks every link of a restore chain with `verifyAcceptedScheduledReceipt`. On the
  current path that downloads each link twice, so a day's chain would be roughly 2 × (one
  full + 95 increments). Whichever of EP-289 M4 and this plan's M3 lands second moves those calls to
  `verifyAcceptedScheduledReceiptAt`. M3 deletes `verifyAcceptedScheduledReceipt` only when no
  caller remains, including EP-289's. Date: 2026-12-02.


## Outcomes & Retrospective

(To be filled at completion.)


## Context and Orientation

**Terms.** A *scheduled run* is one execution of a backup CronJob. It uploads two objects to the
backup bucket under the schedule's key prefix: the archive `<prefix><run>.<format>` and its receipt
`<prefix><run>.<format>.receipt.json`. Here `<run>` is the Job's controller UID, and the format is,
for example, `tar.gz` for an app database. The *receipt* is a JSON document carrying the archive's
SHA-256 and the source's StatefulSet and PVC UIDs. It is signed with HMAC-SHA256 by the schedule's
`<schedule>-signing` Secret. *Ingestion* is a reviewed inventory change that records a verified run
as an accepted scope (`standalone:...-scheduled-receipt-...`). Only accepted runs can be restored or
pruned. A *provider version* is the immutable identity of one object revision: a GCS generation, or
a MinIO (S3) version ID. The backup buckets are versioned.

**The two verification functions** are in `cli/nagare-core/src/Nagare/Inventory/ScheduledReceipt.hs`:

- `inspectScheduledReceipt :: ObjectReader -> ScheduledReceiptExpectation -> Text -> Text -> IO (Either Text ScheduledReceiptEvidence)`
  reads the receipt at its current version, then again at that exact version, and compares the two.
  It authenticates the receipt and checks it against the expectation. It then reads the archive at
  its current version and at that exact version, and hashes both. That is two full archive downloads
  per run.
- `inspectScheduledReceiptAt` takes a `readAt :: Text -> Text -> FilePath -> IO (Either Text StoredObject)`
  plus the receipt and archive versions from a listing. It reads the receipt once, checks the
  returned version and length against the listing, then authenticates and parses it. Only then does
  it read the archive once, and it checks the returned version, the length and the SHA-256 against
  the receipt. It returns the same `ScheduledReceiptEvidence`.
- `verifyAcceptedScheduledReceipt` and `verifyAcceptedScheduledReceiptPoint`, in the same module,
  recheck an already accepted run against the pins in its scope overrides
  (`scheduled.backup.object.version`, `.length`, `.sha256`, and the receipt's version, length and
  digest). Each object is read at its current and pinned versions (`verifyOne`), so this path also
  downloads the archive twice.

**Readers.** `cli/nagare-core/src/Nagare/Inventory/ScheduledStore.hs` defines `ObjectReader`, whose
`readObjectToFile` takes an optional version, and `VersionedReader`, with `listLiveVersions` and
`readVersionToFile`. The CLI's `ObjectReader` comes from `withScheduledObjectStore` in
`cli/nagarectl/src/Nagare/Inventory/ScheduledGcs.hs`. On GCS it runs `gcloud storage objects list`
and `gcloud storage` reads (`readGcsObjectAt` in
`cli/nagarectl/src/Nagare/Inventory/ManualReceiptSource.hs`). On a local context it uses `curl`
through a MinIO port-forward. The CLI can already build a `VersionedReader`: `targetBackupReader`
in `cli/nagarectl/src/Nagare/Events/Target.hs` returns gogol on GCS (through `remoteBackupReader`
in `cli/nagarectl/src/Nagare/Inventory/Store/Remote.hs`, after the bucket-ownership proof) and
signed S3 requests on MinIO. `nagarectl events collect` uses it in
`cli/nagarectl/app/Nagare/Cli/Commands/EventsCollect.hs`.

**The collector** (`cli/nagare-core/src/Nagare/Events/BackupCollector.hs`) lists live versions
under each schedule's key-space root. It pairs each run's receipt with its archive (`candidate`
values with `run`, `receipt :: VersionedObject` and `archive :: Maybe VersionedObject`). `verifyFound`
then tries the current schedule expectation and falls back to earlier expectations whose format
matches the archive's key (`tryExpectations` and `fallback`), calling `inspectScheduledReceiptAt`
each time.

**CLI call sites to change**, all in `cli/nagarectl/app/Nagare/Cli/Data/`:

- `ScheduledReceipts.hs`, `runReviewedScheduledSourceReceiptPlan`. `inspectRun` calls
  `inspectScheduledReceipt` for the current expectation, then for each `pastExpectations` entry (EP-207:
  a run signed under an earlier converged schedule revision). The `IngestRun` selection inspects
  one run. `IngestAllVerified` lists the prefix with `listObjectEntries` and inspects every
  `pendingScheduledRuns` entry. The evidence feeds `ScheduledIngestRequest.ingestEvidence`, then
  `compileScheduledIngestBatchWithHistory`.
- `ScheduledReceipts.hs`, `scheduledReceiptScanSource`. This serves `db backup-receipts NAME`
  without `--save-plan` (`FullListing`, every run) and the `server status` and `doctor` recovery-point
  probe (`NewestVerified`, newest first until one verifies; F92 limited it to that). For a pending
  run it calls `inspectScheduledReceipt`. For an accepted run of the current schedule revision it
  calls `inspectScheduledReceipt`, otherwise `verifyAcceptedScheduledReceiptPoint`.
- `Restore.hs`, around the scheduled-restore pre-check. It calls `verifyAcceptedScheduledReceipt`
  for the accepted run being restored.

**Tests.** `cli/nagarectl/test/Nagare/Test/Backup/Scheduled.hs` holds the receipt tests, including
"scheduled backup inspection binds exact receipt and object versions" (a hand-built `ObjectReader`)
and "scheduled GCS ingestion executes fixed-generation checks and rejects changed bytes".
`cli/nagarectl/test/EventsBackupSpec.hs` builds an in-memory `VersionedReader`
(`VersionedReader (listLive world) (readAt world)`) for the collector. The mutation records
`cli/nagarectl/test/mutations/EP233-*.diff` guard the collector.

**ADRs.**
[ADR 22](../adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md) makes each
accepted run its own independent scope, and its EP-183 M2 amendment allows one batch review for
`--all`. This plan keeps that shape.
[ADR 27](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md)
requires physical identities to be recorded and read through checked accessors. The provider
versions pinned here are that kind of identity, and they are still recorded unchanged.
[ADR 28](../adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md)
sets the hourly recovery-point grading that `server status` performs. Its behaviour must not
change. No ADR covers the read pattern itself, and this plan adds none.


## Plan of Work

**M1: one shared listed-run verifier in nagare-core.** In
`cli/nagare-core/src/Nagare/Inventory/ScheduledReceipt.hs`, add a pure function that pairs runs from
a complete live listing. Given the bucket address, a schedule's key prefix and the listed
`VersionedObject`s, it returns each run's receipt object and optional archive object. Move the
collector's pairing logic there rather than writing a second copy. Add
`inspectListedScheduledRun`. It takes a `readAt`, the current expectation, the earlier expectations
in order, the run, the signing key and the run's paired objects. It applies the collector's rule:
try the current expectation, then each earlier one whose format matches the archive key, each
through `inspectScheduledReceiptAt`, and return the first success or the current expectation's
failure. Change `BackupCollector.hs` to call both functions, and change nothing else about the
collector. Acceptance: `EventsBackupSpec` and the scheduled-receipt groups pass unchanged, and
`just mutation-check HEAD <base>` kills every `EP233-*` record.

**M2: ingestion.** In `runReviewedScheduledSourceReceiptPlan`, open the reader with
`targetBackupReader active backend` instead of `withScheduledObjectStore`. Take one
`listLiveVersions` of the schedule's key prefix, which is `scheduledObjectPrefix expectation` with
the bucket address removed, and pair it with the M1 function. For `IngestRun backupId`, verify the
paired objects of that run. If the run is missing from the listing, refuse with the existing
"unresolved" wording. For `IngestAllVerified`, verify every `pendingScheduledRuns` run from the same
listing. Pass `pastExpectations` as the earlier expectations, so EP-207 behaviour is kept. Every
downstream value (`ScheduledIngestRequest`, `scheduledIngestEvidenceMatches`, the compiled review)
is unchanged, because `ScheduledReceiptEvidence` is the same type with the same fields. Add a test in
`cli/nagarectl/test/Nagare/Test/Backup/Scheduled.hs` with a counting `VersionedReader` over an
in-memory bucket. It asserts one receipt read and one archive read per run, no archive read when the
HMAC is wrong, and a refusal when the read returns a version other than the listed one. Add a
second test that compiles the ingestion review for a fixture run through both the old and the new
inspection and asserts the two review digests are equal. Delete the old-path half of that test once
M3 removes the last caller.

**M3: listings, status and restore.** In `scheduledReceiptScanSource`, replace the `ObjectReader`
with the versioned reader and listing from M2, and keep `classifyScheduledListingKeys` for the
unresolved cases. A pending run is verified with `inspectListedScheduledRun`. For an accepted run,
add `verifyAcceptedScheduledReceiptAt` next to `verifyAcceptedScheduledReceiptPoint`. It requires the
listed live versions of the archive and receipt to equal the accepted pins (otherwise it returns
the existing "unresolved" reasons), reads each pinned version once, and checks length, SHA-256 and
receipt digest as today. It returns the same recovery-point timestamp. `NewestVerified` keeps its
newest-first, stop-at-first-verified order. Switch the restore pre-check in `Restore.hs` to
`verifyAcceptedScheduledReceiptAt`, with a listing of the run's two keys. If EP-289 M4 has landed,
also move its per-link chain check in `cli/nagarectl/app/Nagare/Cli/Data/Restore.hs` to the new
function, using one listing of the schedule's prefix for every link. Then remove
`inspectScheduledReceipt`, `verifyAcceptedScheduledReceipt`, `verifyAcceptedScheduledReceiptPoint`
and `verifyOne` if no caller remains (see the Decision Log on MasterPlan 40). The escrow verification (Decision Log) still uses
`inspectScheduledReceipt`, so keep that one function and add a comment naming its only remaining
caller and why.


## Concrete Steps

Work from the repository root, `/Users/shinzui/Keikaku/bokuno/nagare`, with the dev shell loaded
(`direnv allow` once).

During development, run the touched groups:

```bash
cd cli/nagarectl && cabal test nagarectl-test --test-options='-p "/scheduled/ || /Events.Backup/"'
```

Each test listed should print `OK`, followed by:

```text
All N tests passed
```

Per commit, and before each milestone is checked off:

```bash
just haskell-style-check
just gate-commit
```

M1 touches the collector, and every milestone touches receipt verification, which guards restore
authority. Before landing, prove the mutation records the range touches (replace `<base>` with the
commit before this plan's first commit):

```bash
just mutation-check HEAD <base>
```

Expected: every selected record reports killed, and the command exits 0. A surviving record means
a test no longer catches a known bug. Fix the test before landing.

For the native confirmation in M3, use a bootstrapped local context (`just local-up` then
`just local-bootstrap`; see `docs/user/local-development.md` for the context profile):

```bash
just local-app-database-smoke <context>
```

It ingests runs with `--backup-id` and `--all`, restores into scratch, and checks the
`server status` recovery-point rows. Expect it to finish with its success line and exit 0.

To land:

```bash
just gate-fast
just land <rev>
```


## Validation and Acceptance

- **Single read per version (M2).** With the counting `VersionedReader`, ingesting two runs with
  `IngestAllVerified` records exactly four reads: each run's receipt version and archive version
  once. With the HMAC key changed, the same call records two reads (receipts only) and reports both
  runs as "Not ingested (unresolved)".
- **Same review (M2).** For the fixture run, the saved ingestion review's `review.json` digest from
  the new path equals the digest the old `inspectScheduledReceipt` path produces.
- **Version binding kept (M2, M3).** A reader that returns another version than the one listed, or
  bytes whose SHA-256 differs from the receipt, makes inspection refuse with "scheduled backup
  version, length, or checksum changed". The existing test "scheduled GCS ingestion executes
  fixed-generation checks and rejects changed bytes" still passes, adapted to the versioned reader.
- **Listing and status unchanged (M3).** For the fixture buckets, `db backup-receipts NAME` rows and
  the `recovery point` probe text are identical before and after. The local app-database smoke
  passes.
- **Operator-visible effect.** On a context with large runs, `nagarectl db app-database
  backup-receipts NAME --backup-id RUN --save-plan DIR` downloads the archive once. Watch the
  network counter or the temporary directory size: the peak is about the archive's size, not twice
  that.


## Idempotence and Recovery

Every command this plan changes is read-only until `inventory apply`. Rerunning listing,
`server status` or `--save-plan` is safe and writes no provider or inventory state. A review saved
by an older `nagarectl` stays valid, because the evidence and the compiled scopes are unchanged and
the apply-time Job is untouched. If the new path misbehaves after landing, revert the M2 or M3
commit. The old functions are deleted only in M3's last commit, so reverting that commit restores
them.


## Interfaces and Dependencies

These new functions are in `Nagare.Inventory.ScheduledReceipt`
(`cli/nagare-core/src/Nagare/Inventory/ScheduledReceipt.hs`). The names are proposed; the shapes
matter:

```haskell
-- One run's live objects from a complete listing of its schedule's prefix.
data ListedScheduledRun = ListedScheduledRun
  { run :: !Text
  , receipt :: !VersionedObject
  , archive :: !(Maybe VersionedObject)
  }

listedScheduledRuns :: Text -> Text -> [VersionedObject] -> [ListedScheduledRun]

-- Current expectation first, then earlier ones whose format matches the archive key.
inspectListedScheduledRun ::
  (Text -> Text -> FilePath -> IO (Either Text StoredObject)) ->
  ScheduledReceiptExpectation ->
  [ScheduledReceiptExpectation] ->
  Text ->
  ListedScheduledRun ->
  IO (Either Text ScheduledReceiptEvidence)

verifyAcceptedScheduledReceiptAt ::
  (Text -> Text -> FilePath -> IO (Either Text StoredObject)) ->
  ListedScheduledRun ->
  Text ->
  ScopeDeclaration ->
  IO (Either Text (Maybe UTCTime))
```

`VersionedObject`, `VersionedReader` and `StoredObject` are in `Nagare.Inventory.ScheduledStore`.
The CLI obtains its `VersionedReader` from `Nagare.Events.Target.targetBackupReader`. No new
library dependency is needed: gogol and the S3 transport are already in the build.
