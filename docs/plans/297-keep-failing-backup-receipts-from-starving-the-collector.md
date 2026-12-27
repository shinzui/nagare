---
id: 297
slug: keep-failing-backup-receipts-from-starving-the-collector
title: "Keep failing backup receipts from starving the collector"
kind: exec-plan
created_at: 2026-12-22T04:20:42Z
intention: "intention_01madzjvk8egbbm6qxd1zn4521"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2026-12-22T04:20:42Z
  revisions:
    - model: "claude-opus-5-6"
      harness: "claude-code"
      at: 2026-12-22T05:07:34Z
      mode: "implement"
      note: "M1 to M3 implemented; M4 probe explained the intranet mismatch, live proof open"
---

# Keep failing backup receipts from starving the collector

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

An operator should see new `database.backup.completed` events and current freshness grades
even when old backups repeatedly fail verification. A worker that spends 30 minutes deferring
work without verifying anything should identify the blocking schedule and reason. Prove both
behaviors with a simulated clock, then account for the 64 affected intranet runs individually.

[IR-68](../improvement-requests/keep-failing-backup-receipts-from-starving-the-collector.md)
reports 64 pending runs of `personal/kotei-pg`, 22,951 deferred runs, zero verified, and a
healthy-looking worker on v0.33.0. Its explanation of the stall is a hypothesis to reproduce.
The metadata mismatch and the reported memory-limit restart need separate evidence. This plan
does not change the backup producer, retention, restore, ingestion authority, or the
[IR-59 status probe](../improvement-requests/grade-recovery-points-across-a-schedule-change-without-walking-the-history.md).


## Progress

- [x] M1. Reproduce starvation on v0.33.0 and publish every small current backup within two cycles on the fix, with correct archive charges and freshness grades (AC-1 through AC-3). 2026-12-21: the four `IR68` tests fail on v0.33.0 ("every valid run is published by the second cycle": expected three completions, got none; AC-3 got no grade) and pass on the fix, with the `turns` group for rotation, oversized archives, ties and restart.
- [x] M2. Resolve metadata mismatches against accepted history, with durable waits or one definitive failure, including across restart and overlapping collectors (AC-5, local proof). 2026-12-21: the `metadata` group passes, including states of versions 1 and 2, more than 256 waits, overlap and restart; a rescheduled and suspended app database's older runs verify through accepted history and a merely reviewed revision authorizes nothing. A GCS download longer than the old deadline completes while bytes arrive and fails once they stop.
- [x] M3. Show sustained lack of progress and its cause in the worker, then show automatic recovery (AC-4). 2026-12-21: the two `IR-68` worker tests pass at 0, 1,799 and 1,800 seconds, with the AC-4 lines, one log line per diagnosis and recovery; all 46 admin API tests pass.
- [ ] M4. Explain the intranet mismatch, account for all 64 runs and confirm resumed publication for running schedules (AC-5, live proof). 2026-12-21: the read-only probe explained the mismatch (below) and saved the 64 identities privately. Open until the intranet runs a release with this fix: 0 of the 64 runs have a completion or a permanent failure, and no running schedule has resumed publication. 2026-12-22, intranet on v0.34.0: the first cycle verified and published 36 runs, and after 77 minutes the worker reported no failure or stall. One of the 64, a 3.9 GB archive from 2026-11-25, completed at 16:42 UTC; 63 remain pending at about one an hour. Open until they are all accounted for. 2026-12-26: publication on the intranet has been stopped since 2026-12-23T10:13:09Z (below); open until it runs a release that digests archives as they arrive.


## Surprises & Discoveries

- 2026-12-21. The 64 intranet receipts are not mismatched. Read at their exact versions with v0.33.0's own code, all 64 carry the same policy revision and metadata digest, those of the older of the schedule's two accepted revisions, and pass every receipt check against it: signature, source identities, address and format. The loader resolves both revisions; they differ only in `scheduleRevision`, from the schedule change that also suspended the CronJob. v0.33.0 tries the current revision first and discards the older one's error, so it reported the current revision's mismatch in place of the real failure. What remains after a passing receipt is the archive read. All 64 archives are present, at 3.9 to 5.3 GB (311 GB together), and the GCS reader gave each whole download the 20-second deadline of a metadata call, about 2 Gbit/s for these. That deadline as the cause is inferred from the code and sizes; the worker's own error was discarded. This added the download fix to M2.
- 2026-12-26. v0.34.0's download fix let the worker read archives larger than its 6 GiB scratch volume. The collector's head has not moved since 2026-12-23T10:13:09Z: its saved reservation names a 19.27 GB `labs-postgres` archive, and the pod is evicted for its `tmp` volume about every six minutes, each new one starting from the same reservation. 18 unpublished archives are over 6 GiB, up to 21.68 GB. Before the stall 23,404 older runs were also unpublished, and a normal cycle published about 14, little more than the current runs. This changed how archives are read (Decision Log); the older backlog is not addressed.


## Decision Log

- 2026-12-21. Separate receipt checks from archive admission. Give current runs first access to every other contested cycle and rotate the remaining work. This protects small current backups even when a retry genuinely needs to read a large archive, while leaving large valid backups a way through.
- 2026-12-21. Require affirmative evidence for a permanent metadata failure. An unknown revision may become accepted later. Remember such a wait separately from timed retries and recheck it when the relevant accepted evidence changes.
- 2026-12-21. Use 30 minutes of deferred work without verification, the hourly objective's warning age. Report the stall independently of whether the loop executed successfully so operators retain the latest counts and the worker can continue collecting.
- 2026-12-21. Bound a GCS backup download by 20 seconds without a byte instead of 20 seconds in total. Fair selection alone would have left every archive of a few GB failing for good. Metadata calls and listings keep their total deadline.
- 2026-12-21. Reserve a cycle for a large archive only once every schedule has had its turn in the round, and never two cycles in a row. This keeps the two-cycle bound for small current runs while a large archive still gets through.
- 2026-12-26. Compute an archive's length and checksum as its bytes arrive and store none of it, in memory or on disk. A larger scratch volume would fail again at the next larger archive, and skipping large archives would leave valid backups unannounced. `events-memory` peaks at 70 MiB in use for a 1 GiB and a 20 GiB archive alike, with 17 KB in the temporary folder.
- 2026-12-26. Consider older runs and retries larger than the byte budget after all others. On the intranet the 64 oldest due runs were all `kotei-pg` archives past the budget; they filled the 64 places without fitting beside other work, so cycles published 13 runs and one large archive by turns while 26,212 small runs (25 GiB together) waited. Large archives keep their turn through the reserved cycle. The run count, the byte budget and the interval stay as they are: a higher limit adds load for a backlog that clears once.


## Outcomes & Retrospective


## Context and Orientation

A schedule is a Kubernetes CronJob that periodically writes an archive and a signed JSON
receipt. A run is one Job, identified by its unique ID. An expectation describes the archive
location, format, metadata and physical source identities allowed by an accepted CronJob.
A digest is a fingerprint of exact bytes. The signature here is a message authentication code
(HMAC) checked using the schedule's secret key.

`cli/nagare-core/src/Nagare/Events/BackupSources.hs` builds `BackupSchedule` values from the
accepted inventory. `loadBackupSchedules` includes the current expectation and usable older
ones from `cli/nagare-core/src/Nagare/Inventory/ScheduleHistory.hs`. This path can omit missing
historical native bytes (the actual Kubernetes definitions), and `build` silently skips older
definitions that fail to parse. It already tries history. A schedule covered by its server's
incremental backups can be collected with `graded = False`.

In `cli/nagare-core/src/Nagare/Events/BackupCollector.hs`, activation records the existing
receipts as a baseline. Each `collectOnce` lists each storage root once, pairs versions,
excludes that baseline and known completions, and tests which retries are due. Today
`withinBudget` takes an oldest-first prefix. It admits the first archive even above 256 MiB
and stops at the first overflow. Thus a 4 GiB listing can exclude all later work before
`inspectScheduledReceiptAt` even opens the receipt. `failedEntry` doubles five minutes up to
six hours. Sixty-four failures can cover the 60 six-minute cycles in that interval.

An observation is a group of event candidates committed together with state by conditionally
replacing `receipts/head.json` in `cli/nagare-core/src/Nagare/Events/Receipts.hs`. An orphan
is an observation written before that replacement failed. The next writer adopts it.
`cli/nagare-core/src/Nagare/Events/Materialize.hs` turns committed observations into the
public feed, deduplicating by event ID. `CollectOutcome.published` counts completion candidates.
Only reading the feed demonstrates publication. The collector has no right to accept a
backup for restore.

[Plan 276](276-publish-lifecycle-events-for-the-changes-failures-backups-and-upgrades-an-admin-needs-to-see.md)
introduced failure and grade events. [Plan 281](281-bound-the-lifecycle-worker-s-memory-with-a-heap-profile-and-streamed-backup-reads.md)
keeps archives streamed to disk. [Plan 293](293-verify-scheduled-backup-receipts-in-nagarectl-with-one-read-of-each-exact-version.md)
proposes sharing the listed-run verifier. At drafting, `tryExpectations` is still local to
`collectOnce`. If that extraction lands first, split the shared implementation and preserve
its one-call interface for other callers. Neither plan needs to wait for the other's CLI work.

[ADR 16](../adr/0016-adopt-haskell-jitsurei-for-production-haskell.md) sets the Haskell module,
record and test conventions. [ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md)
calls for reproducing the fault in simulated stores before live confirmation.
[ADR 27](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md)
requires the recorded physical identities, even when names match.
[ADR 28](../adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md)
sets the intranet's one-hour recovery objective.
[ADR 43](../adr/0043-scheduled-recovery-points-may-form-signed-chains.md) requires intact,
authenticated dependencies before an incremental backup advances freshness.
[ADR 33](../adr/0033-lifecycle-delivery-separates-destination-state-from-transport-adapters.md)
keeps delivery separate from production of events.
[ADR 39](../adr/0039-lifecycle-sources-are-committed-by-the-converged-release.md) distinguishes
committed inventory facts from observations. A reviewed or in-flight change alone grants
no authority. Keep the established accepted-history loader and the collector's own commit path.


## Plan of Work

### M1. Give current backups a bounded turn

Start with the v0.33.0-compatible tests below in `cli/nagarectl/test/EventsBackupSpec.hs`.
Use `newWorldFor`, `scheduleFor`, `receiptBytesFor` and separate prefixes in one shared
bucket. Activate empty, then upload. Override only the listed sizes of selected archives in
`listLive`. Count reads by exact key and version using atomic counter updates in `readAt`
because four reads may overlap. Inject a read error for an archive that must never open.
Use real signed fixtures, `collectOnce`, `materializeOnce` and the feed reader. Drain pages
when the fixture exceeds the single page returned by `publishedEvents`.

Split `inspectScheduledReceiptAt` in `cli/nagare-core/src/Nagare/Inventory/ScheduledReceipt.hs`
at the archive read. Read the exact listed receipt once, check returned version and length,
authenticate it, and try the current and historical expectations matching the actual listed
address and format against the same bytes. Keep the checks in `parseScheduledBackupReceipt`
in `cli/nagare-core/src/Nagare/Inventory/BackupReceipt.hs`. Return a checked value carrying
the parsed receipt, digest, length and both exact object references. Release the receipt file
before returning. Only the second stage can produce `ScheduledReceiptEvidence`. It streams
the chosen archive to a temporary file and checks version, length and checksum. Once an
expectation matches, propagate its archive error directly. The old fallback can hide that
error behind the current revision's metadata mismatch.

In `collectOnce` keep complete listings, baseline ties, recent IDs, feed lookup, signing
Secret identity checks and the separate missing-archive path. Group due, complete, unseen
pairs by schedule. Choose the newest by receipt modification time, breaking ties by key
and version. This is a scheduling hint. Only the signed recovery time can advance the grade.
Give each schedule one turn before a second from that schedule. Rotate the starting label
after the last served when the count or bytes run out. If all current candidates cannot
fit, resume the unfinished round before giving a previously served label another turn.
Within the remaining work interleave
older untried runs oldest first and due retries by earliest `retryAfter`, alternating which
class starts when both wait. Keep paused retries out until due.

A normal cycle gives the newest untried pair per schedule priority. Reserve the next
cycle's first archive slot for an otherwise eligible pair that could not fit, including
an oversized retry. After a reserved turn always return to a normal cycle, even if another
large pair waits. Serve the reservation only if still due and listed at the same versions.
Rotate among schedules with waiting large pairs. A schedule's current candidate gets its
first opportunity before its older work can earn a reservation. With no competition use
all available capacity. Persist the turns and reservation with the collector state described
below. Do not write a new head just to advance an idle turn.

Inspect at most 64 complete pairs per default cycle, including refusals. Use deterministic
selection between waves of at most four concurrent operations. Charge listed archive bytes
only for checked pairs admitted to the second stage, including a read that subsequently
fails. Allow one archive over 256 MiB only as the sole archive in that cycle. On normal
turns fit small current archives before oversized ones. Decide archive admission across
the entire first round before starting an oversized read, even if it arrived in wave one.
Continue past non-fitting pairs.
Count each unexamined due pair and each checked but unadmitted pair once in `deferred`.
Deferral neither increments attempts nor creates a failure. Keep `chainedPoints` and
`gradeSchedules` working from verified runs and the complete listing, including bases
outside the selected set. Sort each batch's completions by ascending receipt time with
stable key and version ties to preserve existing event ordering.

Prove AC-1 through AC-3 with the focused collector command. The bound is two successful
collection cycles, each followed by materialization, for one new small complete run on
each of up to 63 other schedules with combined size at most 256 MiB, one competing
schedule, and available keys and stores. The next normal cycle has room for all those
current runs. It assumes no replacement of those runs before service. Larger workloads
get rotating turns without a fixed two-cycle promise.


### M2. Decide when metadata can still match

First trace a real app-database fixture from `renderInventoryAppDatabaseBackupCronJob` in
`cli/nagare-core/src/Nagare/Database/AppDatabase/Backup.hs` through the accepted-history
loader and collector. Change the schedule, then suspend it under server coverage. Verify an
older signed run still completes without creating a grade for the covered schedule. Also
supply a revision that was only reviewed. It must never authorize a completion.

Compare the authenticated canonical `backup` metadata digest with every eligible expectation's
`scheduledMetadataDigest`. The nested `scheduleRevision` corresponds to `scheduledPolicyRevision`.
It is derived by `renderScheduledCronJobWith` in `cli/nagare-core/src/Nagare/Database/Backup/Shared.hs`
from the provisional CronJob with a zeroed revision. These two digests describe different
objects. Extract typed mismatch information during parsing. Avoid making a decision from
the first error string. Preserve bad signatures, wrong source identities, changed bytes
and transient store or key errors as distinct cases.

If a match exists, verify normally. If the authenticated receipt asserts a known immutable
producer revision but its metadata contradicts that revision's uniquely determined metadata,
report a permanent failure after checking all applicable revisions. Prove that invariant
with the producer fixture before relying on it. Missing historical bytes, rejected historical
parses, an unknown revision, age, suspension or high attempt count alone cannot prove it.
For unresolved but potentially valid metadata, remove the run from timed retries and remember
it as waiting for accepted evidence. Compute a per-schedule fingerprint from a canonical,
sorted set of usable expectations, source and signing identities, and relevant history
availability. Reconsider waits when that input changes. A newly listed receipt version
gets a new check. An unrelated inventory write or six elapsed hours must cause no reread.
If the intranet evidence exposes a loader omission, reproduce that omission locally and
repair the derivation from verified historical CronJob bytes. Never manufacture an
expectation from the submitted receipt.

For a proven contradiction add `ScheduleMetadataMismatch` with wire value
`schedule-metadata-mismatch` to `cli/nagare-core/src/Nagare/Events/Source/Facts.hs` and
`ReasonScheduleMetadataMismatch` to `cli/nagare-contract/src/Nagare/Contract/EventData.hs`.
Update the schema description, exercise the new reason through
`cli/nagarectl/test/Nagare/Test/EventData.hs` and regenerate the
affected contract fixture in `docs/api/openapi.json`. Keep the existing
`database.backup.failed` source key per schedule and run. Remember the final disposition
for the exact receipt so it leaves pending, is never retried on a timer and cannot be
rediscovered as new. Deduplicate the failure key at commit, including adopted orphans,
competing head replacements and already materialized failures. A replaced receipt can
still verify. Preserve the existing retry behavior for other failure classes.

Introduce collector state version 3 for M1's scheduling fields and M2's dispositions.
Keep the strict canonical decoder for versions 1 and 2, retaining baseline, recent
completions, pending ages and attempts, dropped count and any grades. Initialize new
fields empty. Land the complete version 3 shape in M1 with empty dispositions, so M2
can populate them without changing that format. Re-evaluate legacy metadata failures
once through the bounded queue even
if their old timer lies in the future. Retain the 256-entry pending and recent bounds.
Store compact exact-version fingerprints for waits and final decisions separately,
grouped by schedule and accepted fingerprint for waits. Keep only still-listed unresolved
identities after a successful complete scan. For large sets use immutable sorted pages
of at most 256 entries referenced by digest from state under the existing `stateKey`
prefix. Reuse unchanged pages. Avoid losing decisions to pending eviction or retaining
receipt bodies. Treat an unreadable page as a store failure.

Publish pages before state and state before the conditional head replacement. Reconcile
against the latest head on contention so a stale attempt cannot resurrect a resolved
entry or overwrite newer scheduling progress. Cover both old state formats, more than
256 mismatches, a changed expectation, an unrelated change, object replacement, deletion,
overlap, lost acknowledgement and restart. Update the existing version-1 fixture to
remove all later fields and expect version 3 on write. Adjust mixed-failure assertions
to distinguish waits from pending and definitive failures. A second identical cycle after
restart must do no work on unchanged waits or definitive mismatches. A newly matching
older revision must yield exactly one completion. Run the collector and contract checks.


### M3. Report a collector that cannot advance

In `cli/nagare-api-server/src/Nagare/Api/Events/Worker.hs` track the first successful
receipt cycle with `deferred > 0` and `verified == 0` in `WorkerStatus`. Use the injected
clock to measure elapsed time from that cycle. Set `nagare_events_receipts_stalled`
and `nagare_events_cycle_failing{loop="receipts"}` to 1 at 1,800 elapsed seconds of this
condition. Clear the stall on a verification, zero deferred work or disabled collection.
A restart starts a new observation window. Retain the timer through a real cycle error,
which already reports failure immediately. Preserve the other loops and the existing
readiness semantics for execution errors. A stalled successful cycle should still publish
its counts and completion time. Keep the stall separate from `lastError`.

Pass one representative blocking schedule and a short sanitized reason from the collector.
Choose the most frequent failed schedule and reason, breaking ties by label, or the first
deferred schedule and its budget constraint if no failure occurred. Log that diagnosis
when the stall begins or changes and log recovery once. Use a testable log sink. Keep
object names, arbitrary provider errors, keys and run IDs out of metric labels. Document
the counts, bound, wait behavior and alert in `docs/user/lifecycle-events.md` and
`docs/user/backups-and-disaster-recovery.md`, updating `docs/user/log.md` with the guides.

In `cli/nagare-api-server/test/Nagare/Api/Server/Test/Worker.hs` drive the same recording
path as `runWorker` with a fake clock and captured logs. Check `renderMetrics` at 0,
1,799 and 1,800 seconds, then after a successful verification and separately after an
empty cycle. Include a healthy quiet worker, pending-only waits, a real listing failure
and a healthy source loop. The worker command must pass and the stalled sample below
must include current counts, with the log naming the schedule and cause.


### M4. Account for the intranet runs

Use the authorized intranet operator environment for `mori://tan/tan-ng-labs`. Its
project-relative `docs/runbooks/operations.md`, “Backups and restore” (artifact-level
URI pending), describes the app-database history. Capture the original 64 schedule,
run and receipt-version identities privately before upgrading. Read the collector head
and the exact state it references. Compare each authenticated metadata digest and policy
revision with the accepted CronJob bytes for the same owner and resource identity.
Include historical definitions skipped by the loader and the reasons for skipping them.
Compare format, declaration, database set, retention, source identities and schedule
changes. Distinguish a missing revision from a known revision with different metadata.
Record only redacted digest groups, counts, differing field names and the evidenced cause
in Outcomes & Retrospective. Suspension by itself explains no mismatch.

Use the read-only probe below before rollout, reproducing any newly found case in M2
before shipping. After the normal reviewed upgrade, use the same identities and the
public feed to reconcile each run to a verified completion or one justified permanent
failure. Confirm new completions from each currently running schedule over a full
production interval plus collection and feed catch-up. Recheck after another cycle.
A waiting entry, disappeared object, lower aggregate pending count or a new baseline
alone cannot close AC-5. If evidence is missing or rollout has not occurred, record
the outstanding identities by count and the specific missing proof and leave M4 open.


## Concrete Steps

Run from the Nagare root in its development shell (`nix develop` if needed). Capture
`base` before implementation. Write the M1 regression tests first, naming them with
`IR68`, using only the old public interface and keeping their helpers in the same test
file. Run these tests against the tag in an isolated copy before editing production code.

```bash
base=$(git rev-parse HEAD)
scratch=$(mktemp -d)
git archive v0.33.0 | tar -x -C "$scratch"
cp cli/nagarectl/test/EventsBackupSpec.hs "$scratch/cli/nagarectl/test/"
(cd "$scratch/cli/nagarectl" && cabal test nagarectl-test --test-options='-p /IR68/' --test-show-details=direct)
```

Expect a compiled test failure showing missing valid completions at the deadline.
A setup or build failure supplies no evidence. Record the failing assertion. Use these
focused checks after M1 and M2 and the worker check after M3.

```bash
(cd cli/nagarectl && cabal test nagarectl-test --test-options='-p "/Events.Backup/ || /scheduled/ || /Contract/"' --test-show-details=direct)
(cd cli/nagarectl && cabal test nagare-api-server-test --test-options='-p "/Events.Worker/ || /document/"' --test-show-details=direct)
```

For M2 regenerate the contract after the reason change, inspect the diff, and rerun the
focused checks. Expect only the intended schema change and passing tests. Use the
repository checks at their normal boundaries.

```bash
cabal run --project-dir=cli/nagarectl nagare-api-openapi
git diff -- docs/api
just user-documentation-validate
just gate-commit
```

Run `just gate-commit` for each Haskell commit. With the implementation committed and
the working tree clean, check that deliberate faults are caught and run the landing
gate. If changes to the verifier invalidated a patch in `cli/nagarectl/test/mutations/`,
refresh its context while preserving the fault and test pattern.

```bash
just mutation-check HEAD "$base"
just gate-fast
```

For M4 use a temporary, unshipped `auditReceipts` action in
`cli/nagarectl/app/Nagare/Cli/Commands/EventsCollect.hs` exported to the interactive
Haskell shell. Reuse the command's context resolution with `Just "intranet"` and the
configured backup backend. Use `openTargetStoreReadOnly` and `openTargetFeedReadOnly`,
`observeCollector`, `readFeedObject` with `stateKey`, `loadBackupSchedules`,
`targetBackupReader` and `targetSigningKey`. Feed only the recorded versions to M1's
receipt stage. Save the original identity list in a private operator directory and read
it on subsequent probes. Emit a grouped comparison and current dispositions. Exercise
the action against a fake store that rejects all writes and archive downloads first.
Keep this probe in a separate local copy of the candidate for the two inspections and
omit it from the release. The normal `events collect-backups --once` command writes
lifecycle state and is unsuitable for
this inspection.

```bash
nagarectl --context intranet context guard --json
(cd cli/nagarectl && cabal repl exe:nagarectl)
```

Confirm the expected intranet project and cluster before proceeding. At the Haskell prompt run

```text
:module + Nagare.Cli.Commands.EventsCollect
auditReceipts
:quit
```

In the same guarded operator environment, verify the selected Kubernetes context and run
the port forward in a foreground terminal. Stop it with Ctrl-C after sampling.

```bash
kubectl config current-context
kubectl -n nagare-system port-forward deployment/nagare-events 18086:8086
```

From a second operator terminal, run

```bash
curl -fsS http://127.0.0.1:18086/metrics | grep -E '^nagare_events_(receipts_|cycle_failing\{loop="receipts")'
kubectl -n nagare-system logs deployment/nagare-events --since=1h
nagarectl --context intranet events list --type database.backup.completed --type database.backup.failed --first 100 --contract 1
```

Follow `pageInfo.endCursor` with `--after` while `hasNextPage` is true. Save the last
nonempty cursor as `cursor` and poll past that snapshot after rollout using the same filters.

```bash
nagarectl --context intranet events list --type database.backup.completed --type database.backup.failed --first 100 --after "$cursor" --refresh --contract 1
```

Compare `events[].event.id`, `type`, `data` and publication time with the original cohort
and newly produced runs. Keep raw operator output private.


## Validation and Acceptance

**AC-1.** Give one schedule 64 older complete pairs, each listing a 4 GiB archive and
a signed receipt with unrecognized metadata. Add one small valid run each for the
Redis, ClickHouse and app-database fixtures. Advance the fake clock by 360 seconds
per cycle for 72 cycles, taking a feed snapshot at each deadline. Require every valid
ID exactly once by cycle two and none of the bad IDs as completions. Repeat with
failures injected during archive reads after a successful receipt check, so the
metadata policy alone cannot make the test pass. In the read-error case let the old
retries recur across the six-hour boundary and add a second batch of current runs then.
Test a valid oversized archive amid steady small arrivals, more schedules than slots,
equal timestamps, and
restart between turns. Require progress by each schedule and no budget overrun beyond
the single-archive exception.

**AC-2.** In isolation put one older 4 GiB mismatched pair and a newer small valid pair
in the same cycle. Assert a read of the bad receipt, zero opens and zero bytes for its
archive, and one exact read of the valid archive followed by its completion. Include
a matched historical receipt with a failed archive check and verify the actual failure
reason survives. Retain regression coverage for baseline ties, late archives, listing
failure, replaced Secrets and one listing per root.

**AC-3.** Seed each graded schedule with a verified point, advance beyond its hour,
then add more than 64 older runs per schedule and one current signed point each.
Require the current run selected ahead of that schedule's backlog, `GradeFresh` and
the signed newest time in committed state within two cycles, with backlog still
deferred. Verify the transition from breached when previously recorded. A first grade
is silent. Repeat with an intact incremental point and a broken base. Only the intact
chain advances freshness. Backfill must never move the newest point backwards.

**AC-4.** For a test cycle with 22,951 deferred, zero verified and repeated archive
read failures, the worker exposes these lines at the threshold and logs the corresponding
schedule and reason. After progress the first two values return to zero in the same
iteration. Verify counts remain visible and normal execution failures still affect readiness.

```text
nagare_events_cycle_failing{loop="receipts"} 1
nagare_events_receipts_stalled 1
nagare_events_receipts_deferred 22951
nagare_events_receipts_verified 0
```

**AC-5.** Require both the M2 local outcomes and M4 operator evidence. Record the
worker version, observation interval, cause by group, counts of completed and permanently
failed runs summing to 64, zero of the original cohort pending or waiting, and evidence
of fresh completion IDs per running schedule. Count unique run identities, excluding
duplicate reads of the same event. No backup acceptance, deletion or schedule
reactivation is needed to demonstrate collection.


## Idempotence and Recovery

Repeat tests with new in-memory stores. Preserve the original baseline and feed cursor
during upgrades. A failed listing or state read must leave the committed state alone.
Retry a failed write through ordinary collection and verify orphan adoption and stable
event IDs. Keep unchanged idle cycles free of writes. Old workers reject an unfamiliar
state version or event reason. Upgrade readers with the writer and recover forward with
a compatible build after the first new write. Never edit the head, clear pending entries,
re-activate collection, rewrite a receipt or prune objects to clear the fault. Run only
read-only observations on the intranet during diagnosis. The reviewed release and rollout
are separate operator actions.


## Interfaces and Dependencies

Keep `collectOnce` and `CollectorOps` shared by the CLI and worker. Use `VersionedReader`
in `cli/nagare-core/src/Nagare/Inventory/ScheduledStore.hs` for exact versions and
`cli/nagare-core/src/Nagare/Inventory/BackupChain.hs` for the chain walk. Keep the
checked receipt constructor private. Expose a receipt check returning either a typed
refusal or that value, and an archive check accepting it and returning verified
evidence or an error. Store scheduling and disposition fields only in collector state.
Extend `CollectOutcome` with a waiting count and optional schedule and reason for
diagnostics. Preserve existing counters and failure details for the CLI. Keep state
codecs and selection helpers in private modules registered in
`cli/nagare-core/nagare-core.cabal` if necessary to meet the module size limits.
Use the existing clock, file-backed readers, service account and lifecycle store.
No additional libraries, cloud privileges or changes to the signed receipt format
are required.
