---
type: Improvement Request
title: Make scheduled database backups incremental
description: Make each scheduled recovery point cost in proportion to what changed since the last one, not to the size of the database, while keeping signed receipts, hourly freshness grading, reviewed retention, per-app restore and Nagare's ownership of the database lifecycle.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-02T07:40:00Z"
requestId: IR-56
status: in-progress
targetPlan: mori://shinzui/nagare/masterplans/40-make-scheduled-database-backups-incremental
origin: mori://tan/tan-ng-labs
reviews:
  - kind: model
    reviewer: process:claude-code/claude-opus-5-5
    reviewed_at: "2026-12-02T07:40:00Z"
    document_timestamp: "2026-12-02T07:40:00Z"
    scope: content-and-metadata
    outcome: commented
    provider: anthropic
    model: claude-opus-5-5
    effort: unspecified
    context: >-
      Author review at Nagare 04ce3cf6 (v0.32.0) against Nagare.Inventory.BackupFreshness,
      Nagare.Database.Backup, Nagare.Inventory.BackupRetention, ADR 28 and RES-6. Labs figures were read
      on 2026-12-02 from the live CronJobs, Job history, VictoriaMetrics and the backup bucket listing.
      No design is approved and no prototype ran.
acceptanceCriteria:
  - id: AC-1
    statement: Once the first full backup exists, a scheduled recovery point uploads bytes and spends CPU in proportion to the data changed since the previous point, not the database's size.
    verification: On a disposable context, load a 5 GB PostgreSQL app database, then change about 10 MB between scheduled points. Verify that each later point uploads under 5% of the database size, that its producer Job uses less than one CPU-minute, and that a full backup runs only on the schedule the design sets.
  - id: AC-2
    statement: The hourly recovery-point objective is still graded by `server status`. A recovery point counts as fresh only if every piece it depends on (base, increments or WAL) is present and verified, and a gap is reported as a breach.
    verification: Delete one increment or WAL segment that a retained point depends on. Verify that `server status` reports a breach for that point and names the missing piece, rather than grading the point as fresh.
  - id: AC-3
    statement: One app database on a shared server can still be restored by itself into scratch from an incremental recovery point, without changing or exposing other apps' databases in the target.
    verification: With two app databases on one shared PostgreSQL server, restore one from an incremental point into scratch. Verify its data matches the point and that the target contains no data from the other app.
  - id: AC-4
    statement: Retention stays a reviewed prune under ADR 28. A prune removes only whole chains that no retained recovery point depends on, and nothing deletes backups in the background.
    verification: Run the reviewed prune across a mix of chains. Verify that every point retained under `standardRetention` still restores, and that no increment or WAL segment a retained point needs was deleted.
  - id: AC-5
    statement: Nagare remains the lifecycle owner of the database StatefulSets and PVCs (ADR 22), and the VM-loss drill still meets ADR 28's four-hour recovery time.
    verification: Inspect the rendered resources and confirm that no other operator owns the database pods or PVCs. Repeat the ADR 28 VM-loss drill from incremental recovery points and record the time.
  - id: AC-6
    statement: On the tan-ng-labs intranet, the backup storage written per day and the CPU spent on backups for its largest app database fall by at least an order of magnitude compared with full dumps.
    verification: Compare a day of `kotei-pg` backups before and after the change, using the bucket's total bytes per day and the producer Jobs' CPU seconds from VictoriaMetrics.
---

# Improvement Request: make scheduled database backups incremental

**Authored by:** a `claude-code` session debugging host CPU on the `tan-ng-labs` intranet, running
Nagare v0.32.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-02.

## Why

Under the `hourly` recovery-point objective, every managed database and app database is dumped in
full every 15 minutes (`recoveryPointSchedule` in `Nagare.Inventory.BackupFreshness`). For an app
database on PostgreSQL, the producer Job runs `pg_dump -Fc` and then gzips the dump again with
`gzip -9`. It uploads the result to GCS, downloads the whole object again to check its SHA-256, and
signs a receipt. For ClickHouse it runs `BACKUP DATABASE … TO File(…)`, also a full backup each
time. So each run costs time proportional to the database's size, even when almost nothing has
changed.

On tan-ng-labs, the app database `kotei-pg` grew to 5.6 GB through large retained Kotei Results.
Kotei's side of that is `mori://shinzui/kotei/okf/improvement-requests/concepts/IR-64`. Before the
Kotei data was reduced on 2026-12-02:

- Each `kotei-pg` dump was a 4.43 GB object and took about 11 minutes of each 15-minute period. The
  Job used 2 to 4 cores, and `labs-postgres` stayed near 1.4 cores serving `COPY`. Node CPU rose from
  about 2.2 to 3.5–4 of its 8 cores over ten days.
- Consecutive dumps differed in size by only 10 to 30 KB (for example 4,431,849,745 and
  4,431,861,519 bytes, 15 minutes apart). Almost every byte uploaded was a copy of the previous
  dump.
- About 425 GB a day was uploaded, and the same amount downloaded again for verification.
- The `kotei-pg` prefix held 1,165 dumps, 3.13 TiB of the bucket's 3.16 TiB. The reviewed prune had
  not run, which is an operator matter, but even fully pruned to `standardRetention` (48 hours of
  every point plus 30 daily points), full dumps of this database keep about 1 TiB.

After the Kotei data was reduced, one dump was 645 MB and took 1m55s. The cost is still
proportional to database size, so any app that grows is back in the same state. The recovery-point
objective does not require this; only the full-dump design does.

## Requested change

Make a scheduled recovery point incremental: a periodic full base plus changes since the previous
point. It must keep what the current design guarantees:

- **Signed receipts and freshness grading.** A recovery point's receipt covers everything it
  depends on, and `BackupFreshness` grades the whole chain. A missing piece is a breach, never a
  silently fresh point.
- **Reviewed retention (ADR 28 decision 4).** A prune removes whole chains that no retained point
  depends on. Tools whose own retention deletes in the background must have it turned off.
- **Per-app restore on shared servers.** WAL and physical backups cover a whole server, while
  Nagare's app-database contract restores one app's databases. The design has to keep per-app
  restore (for example, restore the server into scratch and extract one database). It also has to
  say how per-app erasure and access boundaries apply to backups that contain every app on the
  server.
- **Nagare owns the lifecycle (ADR 22).** RES-6
  (`docs/research/established-backup-tooling-beneath-nagare-s-journal.md`) rejected CloudNativePG
  mainly because it takes ownership of the database pods and PVCs. Prefer tools that run beside
  Nagare's StatefulSet.

Options to evaluate:

1. **PostgreSQL's native incremental backup.** `labs-postgres` already runs PostgreSQL 18, which
   provides `summarize_wal` with `pg_basebackup --incremental` and `pg_combinebackup`.
   Archiving WAL as well would also give point-in-time recovery inside the hour.
2. **pgBackRest or WAL-G beside the StatefulSet**, through `archive_command` or a sidecar. Both
   offer block-level incremental or delta backups and GCS support, without taking over the
   lifecycle.
3. **Deduplicated logical dumps.** Store uncompressed (`-Z0`) `pg_dump` output in a
   content-addressed, chunked store such as restic or kopia. This keeps the logical, per-app restore
   path unchanged. Successive dumps share almost all their chunks, as Labs shows.
4. **ClickHouse native incremental backup** through `BACKUP … SETTINGS base_backup = …` for
   ClickHouse app databases and servers.

Cheaper fixes that help whichever option is chosen:

- Do not run `gzip -9` over a `pg_dump -Fc` archive that is already compressed.
- Verify the upload against the object's stored checksum (CRC32C or MD5) instead of downloading
  the whole object again.
- Skip or shorten a point when the database has not changed since the last verified point.

## Pruning must work at this scale

The reviewed prune considers only runs whose receipts Nagare has ingested. On tan-ng-labs, 2 of
1,168 `kotei-pg` runs had been ingested. Ingestion
(`db app-database backup-receipts --all`) verifies each run by downloading its archive twice on the
operator's machine (`Nagare.Inventory.ScheduledReceipt`). That would have been about 10 TB, so on
2026-12-02 the operator deleted the 963 runs past policy by hand instead. Whatever format replaces
full dumps, a reviewed prune must be able to remove runs past policy without ingesting and
downloading every one first. That applies to the existing full-dump runs too, so it is tracked
separately as
[IR-58](prune-scheduled-backups-past-policy-without-ingesting-every-run.md).

## Planning

[MasterPlan 40](../masterplans/40-make-scheduled-database-backups-incremental.md) takes this
request's acceptance criteria as its own. As of 2026-12-04, EP-288 (chained recovery points),
EP-289 (PostgreSQL daily full plus incremental base backups), EP-290 (app-database restore from the
server's chain) and EP-291 (ClickHouse native incremental backups) are complete, and v0.33.0 carries them.
[EP-292](../plans/292-prove-incremental-recovery-points-with-a-vm-loss-drill-and-roll-them-out-to-the-intranet.md)
is in progress:

- AC-1's measurement passed: on a 5.5 GB PostgreSQL server each increment uploaded 0.033% of the
  database and used 21 CPU-seconds.
- AC-5's VM-loss drill rebuilt from chain points in 43 minutes.
- The intranet runs v0.33.0 or later with its server-scheduled databases on chains.

AC-6 is open. It needs one full day of Labs figures compared with the baseline above (EP-292 M4), and
none is recorded.

## Related

- ADR 28, `docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md`:
  recovery-point objective, retention, drills.
- RES-6, `docs/research/established-backup-tooling-beneath-nagare-s-journal.md`: the earlier
  tooling evaluation.
- IR-31 (quiesce and on-demand backup of one app database): any new format needs the same
  on-demand path and receipt.
- Labs evidence is in `mori://tan/tan-ng-labs`, project-relative `docs/runbooks/operations.md`,
  section "Kotei on Labs" (artifact URI pending).
