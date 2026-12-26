---
title: "Disk snapshots are proved by recorded provider identity"
status: accepted
date: 2026-12-25
authors: [shinzui]
related:
  - docs/plans/299-support-csi-volume-snapshots-in-nagare.md
  - docs/adr/0026-stopped-transactions-close-by-per-operation-proof.md
  - docs/adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md
  - docs/adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md
  - docs/adr/0042-workloads-reach-google-cloud-through-identity-federation-never-a-key.md
---

# ADR 44 — Disk snapshots are proved by recorded provider identity

## Status

Accepted with [EP-299](../plans/299-support-csi-volume-snapshots-in-nagare.md) and confirmed on Google
Cloud on 2026-12-25 with the code released as v0.35.1. v0.35.0 could not install, restore or prune.

## Context

A volume with its own Compute Engine disk can be copied by the Persistent Disk CSI driver. Kubernetes
names a claim, a snapshot or a disk, and a name can come to mean another object between a review and
its effect. The objects that hold the data, the disk and Google's copy, are created and deleted by
controllers rather than by Nagare, and they cost money and outlive the cluster.

## Decision

1. **Opt-in, beside the archives.** File archives stay the default, and the only source for scheduled
   recovery points and for rebuilding a lost cluster (ADR 28). A disk snapshot is an extra copy in the
   context's region, crash-consistent, taken by hand.
2. **The controller has its own identity.** It reaches Google by federation (ADR 42) with rights limited
   to this context's VM and name prefix. The node's account, which every pod can reach through the
   metadata service, gains nothing.
3. **Every step proves the whole chain.** Claim, volume, disk, snapshot, content object and Google copy
   are bound to each other by UID and numeric ID, before a write and again after it. A read that failed
   is never taken as absence.
4. **Evidence counts only through the journal.** What a completion learned is stored as a document, and
   read back only when the journal's completed event for that operation carries its digest. A claim's
   disk is recorded once, when its first consumer runs.
5. **A copy leaves only through its prune.** The copy is retained, never garbage. A prune needs a passed
   expiry and no restore that uses it, retains and collects in one review, proves that Google's copy is
   gone, and leaves a terminal record so its ID is never used again. Generic retirement and collection
   refuse it. Since 2026-12-26 copies are taken with a second class whose deletion policy is `Retain`, so
   deleting the Kubernetes objects by hand keeps Google's copy. Only the prune lets one go: it sets that
   content object's policy to `Delete` and marks it for deletion, by UID, before it deletes the snapshot.
   In that order the content waits on its finalizer, and a snapshot controller that has not yet read the
   new policy cannot leave the copy behind. The first class stays, for its existing snapshots and for
   workloads that name it.
6. **A restore is always beside the live volume.** It gets a new disk, and a Job without network access
   or credentials reads it. There is no overwrite in place. Only a completed connection counts as
   network access, because k3s enforces the deny policy by rejecting. A failed Job stays collectable, so
   a failed restore never strands its billed disk.
7. **Nothing is stranded silently.** Turning the capability off, and destroying the infrastructure, are
   refused while a claim, volume or copy exists. `storage csi-status` lists Google disks and copies that
   no cluster object names.

## Consequences

- A write whose process died before its reply leaves an object without a recorded identity. A reviewed
  rebind (ADR 27) records it before it can be restored or pruned.
- A copy made without an expiry cannot be pruned and is billed until its context is dealt with by hand.
- Copies cannot be imported into another cluster, so losing the cluster leaves them usable only through
  Google Cloud directly.
- Another CSI driver, scheduled disk snapshots and moving an existing volume to its own disk each need
  their own decision.
