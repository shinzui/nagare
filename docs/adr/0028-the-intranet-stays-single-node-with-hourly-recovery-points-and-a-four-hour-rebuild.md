---
title: "The intranet stays single-node with hourly recovery points and a four-hour rebuild"
status: accepted
date: 2026-10-10
authors: [shinzui]
related:
  - docs/plans/298-make-managed-redpanda-brokers-durable.md
  - docs/use-cases/003-operate-nagare-as-a-team-run-intranet-paas.md
  - [docs/plans/162-define-team-operating-requirements-and-decide-availability-for-the-intranet-paas.md](https://github.com/shinzui/nagare/blob/940c1481caa27e7b267f070b623201c5da31e64f/docs/plans/162-define-team-operating-requirements-and-decide-availability-for-the-intranet-paas.md)
  - docs/plans/183-close-the-intranet-gaps-left-by-v0-4-0-https-login-volume-backups-retention-and-service-rebuild.md
  - docs/masterplans/24-operate-nagare-as-a-team-run-workplace-intranet-paas.md
  - docs/adr/0012-platform-data-disk-capacity-is-forward-only-and-grows-itself.md
  - docs/adr/0014-the-active-context-owns-the-vm-shape.md
  - docs/adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md
---

# ADR 28 — The intranet stays single-node with hourly recovery points and a four-hour rebuild

## Status

Accepted on 2026-10-10. The operator stated the objectives below on 2026-10-09 in answer to
EP-162's questions ([UC-3](../use-cases/003-operate-nagare-as-a-team-run-intranet-paas.md)): an
hourly recovery point, the proposed retention, and a four-hour recovery time. The operator chose
the four-hour objective over a one-hour objective that would have needed a warm standby.

## Context

Nagare runs on one Compute Engine VM in one zone. It runs NixOS and k3s, and its data is on one
persistent disk ([ADR 12](0012-platform-data-disk-capacity-is-forward-only-and-grows-itself.md),
[ADR 14](0014-the-active-context-owns-the-vm-shape.md)). Managed databases are single-replica
StatefulSets, and the Redpanda broker is a single node. Scheduled database backups are uploaded
every 15 minutes under the `hourly` objective. They go to a regional GCS bucket with public access
prevention enforced (`infra/pulumi/src/components/NagarePerimeter.ts`), and their signing keys are
escrowed. v0.4.0 proved that data survives the destruction of the cluster
([checklist](../releases/production-readiness-checklist.md), section 2). It did not prove that the
same installation can be brought back into service.

The workplace intranet holds personal data and is run by one operator, who accepts up to four hours
of downtime after the VM is lost.

## Decision

1. **Single node remains the supported shape for the intranet.** Nagare does not add a second
   node, replicated databases, or a managed database for it. A VM, disk or zone failure is an
   outage, recovered by rebuilding from backups.
2. **Recovery point objective: one hour** for every authoritative store, using the existing
   `hourly` preset. This covers the managed databases and the backup-included application volumes
   (EP-183 M3). `nagarectl server status` grades it, warns before a breach, and reports a breach as
   unhealthy.
3. **Recovery time objective: four hours.** The clock starts when the operator begins the rebuild
   and stops when the service answers with its data. Detection time is not counted; the operator
   watches `server status` and the VM.
4. **Retention.** Keep every scheduled recovery point for 48 hours, the newest point of each day
   for 30 days, and always the newest verified point. Retention is a target that `server status`
   grades plus a reviewed prune. Nothing deletes backups in the background (EP-183 M2).
5. **Restore is tested by drills, not assumed.** The four-hour objective counts as met only after a
   timed drill that deletes the VM and rebuilds the installation with its data (EP-183 M5, native
   run N2). The drill is repeated for any release that changes a backup, receipt or rebuild format.
   A disposable context met it on 2026-11-04 in 85 minutes on v0.16.2's code
   ([evidence](../audits/ep245-vm-loss-drill-2026-11-04.txt)); the intranet itself has not run it.
   Repeated for v0.33.0's incremental chain points (MasterPlan 40): on 2026-12-04 a disposable
   context rebuilt two PostgreSQL 18 servers, the platform's auth databases, a ClickHouse server and
   three app databases from chain points in 43 minutes, every row count matching
   ([evidence](../audits/ep292-vm-loss-drill-2026-12-04.txt)).
6. **Backups stay in the installation's region.** The regional bucket survives the loss of the
   VM's zone, but not of the region. Surviving a region loss is not an objective.

## Consequences

- An intranet outage can last up to four hours, and up to one hour of writes can be lost. Users of
  the intranet should be told this.
- No availability implementation stream is needed in MasterPlan 24 (its stream 5). It reopens only
  if the operator tightens the recovery time objective or asks for zero data loss.
- EP-183's milestones carry these objectives: retention (M2), volumes (M3), rebuild (M4) and the
  timed drill (M5).
- Managed databases and the broker stay non-HA. Their capability pages cite this ADR.

## Amendment (2026-10-10, EP-183 M2): how the retention policy is bound

- **The release fixes the policy.** `Nagare.Inventory.BackupRetention.standardRetention` is the one
  policy, as MasterPlan 23's decision D6 fixed the two objective presets. No context or environment
  value selects another. The signed schedule metadata is unchanged: its `keep` field is the legacy
  keep-last-N of unadmitted CronJobs, and no reviewed schedule uses it. Not adding a field means no
  accepted CronJob changes bytes, so the upgrade rewrites no schedule. A second preset, if one is
  ever needed, goes into the signed metadata the way `recoveryPoint` did: written only when it is
  not the default, so existing bytes stay the same.
- **Only signed times count.** The policy reads the recovery point that a v5 receipt signed and
  ingestion recorded (`scheduled.backup.recovery.point`). A run accepted without one, a v4
  receipt, is kept and never selected.
- **Admission re-evaluates the policy.** A reviewed prune records its policy text
  (`scheduled.prune.policy.retention`). Admission refuses unless every pruned run is past policy at
  admission time against the accepted receipts. The check uses the widest objective's breach window,
  so the newest point, any point inside the 48-hour or breach window, and each retained day's newest
  point can never be removed.
- **Deletion is pinned and proved, archive first.** Each prune Job deletes the archive before its
  receipt, by the reviewed MinIO version or GCS generation (`--if-generation-match`). It then proves
  that no live object remains at each key: on GCS, the JSON API answers 404 for the live object; a
  failed command never counts as absence.
- **A failed prune always has an exit.** A Job may fail before any deletion, or after deleting only
  the archive. Close keeps the prune scope accepted in both cases. `db recover-scheduled-prune`
  reviews one recovery Job that converges each key in order and finishes exactly the reviewed
  deletion. A key with no live object is done, the reviewed version is deleted, and anything else
  refuses. Before this, a Job that failed before deleting anything left the run marked pruned with
  both objects live. Nothing could recover it, and the listing check then refused every later prune.
- **The producer may keep uploading.** A prune tolerates listed runs that no accepted scope names
  while each is strictly newer, by every listed key, than every accepted unpruned run. They are
  reported as not yet ingested and are never candidates. An older un-ingested run, a key that is no
  run of the schedule, or an accepted run's key listed again still refuses. Planning and the
  apply-time provider preflight check the same rule (`notYetIngestedRuns`); admission is
  store-only and cannot read the provider.
- **A cloud prune leaves a noncurrent copy for 30 days.** The GCS backup bucket is versioned (EP-99),
  so a pruned generation stays noncurrent until the bucket's lifecycle rule deletes it 30 days
  later, plus the GCS soft-delete window. This keeps EP-99's protection against a compromised node
  wiping backups. It also means personal data in a pruned run lingers that long; shortening the
  window is a bucket-policy decision for the operator.

## Amendment (2026-12-25, EP-298) — Redpanda acknowledgements on a surviving disk

A retained PVC protects the identity and lifetime of the volume. A producer that treats
an acknowledgement as permission to discard its copy also needs a disk flush. Keep the
legacy development mode as the default so an unchanged declaration does not roll the
only broker. For event streams select durable mode explicitly and require producers to
use `acks=all`. This assumes the storage honors flushes and survives the failure.

The reviewed StatefulSet owns both controls. Disable developer mode before the launcher
selects its defaults, then verify the cluster's live `write_caching_default=false` during
startup, including on initialized storage. A topic must inherit this default. Per-topic
overrides are unsupported. Keep the topic adapter limited to creation and reviewed
retention changes. Require a saved review for either direction and explicit intent to
downgrade. A mode change rolls the single pod in place and interrupts service. It does
not add another replica, recover previously lost records or establish a backup policy.
