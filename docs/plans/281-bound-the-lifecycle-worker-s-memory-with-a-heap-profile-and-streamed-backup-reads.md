---
id: 281
slug: bound-the-lifecycle-worker-s-memory-with-a-heap-profile-and-streamed-backup-reads
title: "Bound the lifecycle worker's memory with a heap profile and streamed backup reads"
kind: exec-plan
created_at: 2026-11-23T20:33:04Z
provenance:
  created_by:
    model: "claude-opus-5-5"
    harness: "claude-code"
    at: 2026-11-23T20:33:04Z
  revisions:
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-11-30T23:07:52Z
      mode: "implement"
      note: "M1 synthetic heap profile, M2 streamed S3 reads, M3 limit to 512Mi; listing growth deferred to an operator decision"
---

# Bound the lifecycle worker's memory with a heap profile and streamed backup reads

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

The lifecycle event worker (`nagare-events`, `cli/nagare-api-server/app/Events.hs`) publishes a
context's change and backup events. On 2026-11-23, during the v0.28.0 rollout, the work intranet's
worker (`mori://tan/tan-ng-labs`, context `intranet`) was OOM-killed in a loop, first at its 512Mi
limit and then at 2Gi. Two causes were found and fixed in v0.28.0:

1. `gogolVersionedReader`'s `readAt` (`cli/nagare-core/src/Nagare/Inventory/Store/Gogol.hs`)
   downloaded each backup archive with `G.sinkLBS` before writing it to scratch. The collector
   verifies up to four archives at a time and the intranet's app-database archives reach 999 MiB.
   The body now streams to the file. After the fix the worker held about 72Mi.
2. Schedule history (`cli/nagare-core/src/Nagare/Inventory/ScheduleHistory.hs`) decoded every
   converged review (804 reviews, 73 MB of JSON) and held them together. It now keeps only each
   review's desired revisions.

The operator asked for a proper investigation (2026-11-23: "we must have a space leak"). After this
plan, the worker's memory is bounded by its budgets, not by the size of the context's history: a
heap profile on a copy of the intranet's journal and backup listing shows a flat working set, the
remaining whole-body reads use streamly, the Nagare standard for streaming (operator, 2026-11-23),
and the worker's limit goes back to a small fixed value.


## Progress

- [x] M1 (2026-11-30): `benchmark events-memory` (`cli/nagare-core/bench/EventsMemory.hs`) runs one
  activation and three collection cycles of the real collector and a real reader, over HTTP,
  against an in-process fake bucket at the intranet's scale, with a 1 GiB archive in cycle 2.
  Synthetic data (operator, 2026-11-30), so the journal and reviews are not in it. Peaks with
  `+RTS -T -hT -i0.5 -s`:

  ```text
  run                   max live   RTS in use   max RSS
  gcs, 47,922 objects     25 MiB       95 MiB    137 MB
  s3,  47,922 objects     49 MiB      144 MiB    182 MB
  gcs, 191,688 objects    95 MiB      301 MiB    353 MB
  ```

  The peak is the listing, not the archive: cycle 2 adds nothing over cycle 1 beyond garbage. At
  48k objects the heap is mostly `ARR_WORDS`; at 192k it is `Text`, `Integer`, `Map` nodes and
  `VersionedObject`, about 0.5 KiB live (1.6 KB resident) per listed object.
- [ ] M2: done for the archive reads, not for the listing. The S3 reader's `readAt` streams the
  body to scratch with streamly (`s3HttpDownload`). `BackupReaderStreamSpec` sends half an archive
  and waits for it on disk before sending the rest. It passes for both readers and fails for each
  when its body is buffered (checked 2026-11-30 by mutating `s3HttpDownload` and the gogol
  `readAt`). The listing is unchanged: see Surprises & Discoveries and the Decision Log.
- [ ] M3: the cloud limit is 512Mi, equal to the local template (2026-11-30). Pending: the full
  gate on the landed commit and a day on the intranet at 512Mi without a restart after the
  release that carries it.


## Surprises & Discoveries

- Streaming `listRoots` alone cannot bound the worker. The collector's baseline is fixed at
  activation and `recent` keeps 256 runs, so every cycle lists, decodes and filters every backup
  object since activation, and looks up every older post-activation run in the feed. Memory grows
  linearly with the bucket (M1's table), about 1,250 objects a day on the intranet.
- A false peak of 850 MiB live (2 GiB in use) in the first M1 runs came from the harness itself: a
  lazy `foldl` over the archive's chunks while signing its receipt. crypton's `hashlazy` in
  `sha256File` was suspected and cleared by measurement (25 MiB live with it, after the harness
  fix), so the verifier is unchanged.


## Decision Log

- Decision: Use streamly for Nagare's own streaming code; consume gogol's conduit `Stream` only at
  the gogol call site.
  Rationale: streamly is the operator's standard (2026-11-23). Gogol's download API returns a
  conduit stream, so draining it into a file with conduit's `sinkFile` needs no adapter.
  Date: 2026-11-23.
- Decision: M1 uses synthetic data at the intranet's scale, not a copy of the intranet's state
  bucket (operator, 2026-11-30). The harness profiles by closure type (`-hT`) on a threaded,
  non-profiled build, as `nagare-events` is linked, instead of `-prof`.
  Rationale: no read outside the active context, and no profiling build of gogol. Closure types
  were enough to name the growth.
  Date: 2026-11-30.
- Decision: `s3VersionedReader` takes an `S3Download` beside its `S3Transport`. The download checks
  the status and the version header before opening the scratch file, so a refused answer writes
  nothing.
  Date: 2026-11-30.
- Decision: leave the listing as it is in this plan, and set the limit to 512Mi.
  Rationale: bounding the listing needs the collector to advance its baseline as runs resolve (a
  watermark), which changes the collector state that decides what is announced. That is a design
  decision for the operator, not part of this plan. At about 1.5 KB resident per listed object
  (137 MB at 47,922 objects, 353 MB at 191,688), collection alone reaches 512Mi near 300k objects.
  Schedule loading is not in the profile, so the headroom it needs is a guess; keeping about 180 MB
  free for it puts the limit near 190k objects, about four months from 2026-11-23 at the 1,250 a
  day measured then. The bucket grows only while old backups are not retired by the reviewed
  retirement command, which has not been checked on the intranet.
  Date: 2026-11-30.


## Outcomes & Retrospective

(To be filled during and after implementation.)


## Context and Orientation

The worker runs `activate` once, then a loop of `sourceCycle` (feed materialization) and
`receiptCycle` (backup collection) in `cli/nagare-api-server/src/Nagare/Api/Events/Worker.hs`.
`receiptCycle` re-resolves every backup schedule (`loadBackupSchedules`, which reads the whole
journal) whenever the inventory head moves, then `collectOnce` lists each key-space root of the
backup bucket and verifies new runs within `defaultCollectBudget` (64 runs, 256 MiB, four at a
time). The intranet's numbers on 2026-11-23: 12,648 journal events (5 MB), 804 reviews (73 MB),
47,922 backup objects growing by about 1,250 a day, archives up to 999 MiB.

No ADR covers worker memory. [ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md)
applies: the profile is the finding, a native run only confirms.


## Plan of Work

M1. Build `nagare-events` with profiling (`-prof -fprof-auto` through a local cabal project
override, never a release build), point it at a local filesystem copy of the intranet's inventory
store and a MinIO bucket holding the listing's keys with small objects plus one 1 GiB archive, run
with `+RTS -hT -i0.5`, and record the peak and the top retainers. M2 follows the profile. M3 sets
the limit.


## Concrete Steps

From `cli/nagarectl`, build the harness and run it from a scratch directory. The arguments are the
provider, the live objects already in the bucket, and the large archive's size in MiB:

```bash
cabal build -v1 --enable-benchmarks nagare-core:bench:events-memory
B=$(cabal list-bin -v0 --enable-benchmarks nagare-core:bench:events-memory)
cd "$(mktemp -d)" && /usr/bin/time -l "$B" gcs 47922 1024 +RTS -T -hT -i0.5 -s -RTS
```

It prints the live and peak heap after activation and each cycle, and writes
`events-memory.hp` (`hp2ps -c events-memory.hp` renders it). Expected at 47,922 objects with GCS:

```text
cycle 2: listed 47908, verified 1, deferred 3, failures []
cycle 2: live 1 MiB, max live 25 MiB, max in use 95 MiB
```

The streaming test runs with the suite:

```bash
cd cli/nagarectl && "$(cabal list-bin -v0 nagarectl-test)" -p 'BackupReaderStream'
```


## Validation and Acceptance

M1 is accepted when the profile file and its peak are recorded in this plan. M2 is accepted when
a test streams a fixture archive larger than a chosen heap bound through each reader and the
profile repeated after the change stays within the bound. M3 is accepted when the worker on the
intranet runs a day at the new limit without a restart.


## Idempotence and Recovery

Profiling runs locally against copies; nothing touches a live context until M3's reviewed
bootstrap, which can be reverted by restoring the previous limit.


## Interfaces and Dependencies

`streamly` and `streamly-core` (`mori://composewell/streamly`) are new dependencies of
`nagare-core` in M2.
