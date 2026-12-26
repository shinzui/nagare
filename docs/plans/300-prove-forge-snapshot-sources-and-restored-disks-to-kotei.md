---
id: 300
slug: prove-forge-snapshot-sources-and-restored-disks-to-kotei
title: "Prove Forge snapshot sources and restored disks to Kotei"
kind: exec-plan
created_at: 2026-12-26T19:51:40Z
intention: "intention_01masyh994eqwshqjgyyh1qcx2"
provenance:
  created_by:
    model: "claude-opus-5-6"
    harness: "claude-code"
    at: 2026-12-26T19:51:40Z
---

# Prove Forge snapshot sources and restored disks to Kotei

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

Kotei's build system, Forge, wants to start a build on a private copy of a ready-made Nix store. The copy
is a new disk made from a disk snapshot. Kotei refuses to use one until the platform proves, from Google's
own records, which snapshot the disk came from, that nobody else can write to it, and later that it is
really gone. Nagare has the snapshots but gives no such proof.

After this change an operator can hand one namespace to Forge, pin one reviewed snapshot for it, and read
the proofs Kotei asks for:

```bash
kubectl -n kotei-qualify-1 get volumeproofs.storage.kotei.dev
```

Unpinning, or pruning the pinned snapshot, is refused while any disk made from it still exists.


## Progress

- [ ] M1. The contract is agreed with Kotei. Kotei's own client accepts proofs written to it by a local
  fake, and Kotei's maintainer has agreed how a request is created and closed.
- [ ] M2. An operator pins a snapshot by a reviewed plan. Pruning a pinned snapshot, and unpinning one that
  still has a restored disk, are refused.
- [ ] M3. The verifier writes true proofs, and none when a read fails, against simulated Google and
  Kubernetes reads.
- [ ] M4. A Forge namespace refuses every claim and pod outside the contract, on a local k3d cluster.
- [ ] M5. On Google Cloud, Kotei's client restores, uses and releases two disks at once from one pinned
  snapshot, and the disk and snapshot lists return to their baseline.


## Surprises & Discoveries

(None yet.)


## Decision Log

- Decision: Nagare serves `VolumeProof` as an ordinary custom resource whose status a small controller writes,
  not as an aggregated API server.
  Rationale: Kotei only reads objects at a fixed path. A custom resource needs no extra serving
  certificate, and an outage of the controller lets proofs expire, which Kotei already treats as a refusal.
  Date: 2026-12-26

- Decision: The verifier has its own Google identity with read-only rights, apart from the disk driver's.
  Rationale: Kotei asks for independent evidence. The driver creates and deletes the disks, so it must not
  also be the witness.
  Date: 2026-12-26

- Decision: Build and qualify in a disposable namespace first. Enabling Forge on labs is outside this plan.
  Rationale: Kotei has no measured speedup yet
  (`mori://shinzui/kotei/plans/264-qualify-forge-csi-store-reuse-against-a-warm-binary-cache`), and its
  trial decides whether the route is ever enabled.
  Date: 2026-12-26

- Decision: Kotei creates the `VolumeProof` itself before the claim, with the claim name and request digest in
  `spec`, and later sets `spec.closed`, which can never be unset. The verifier alone writes `status`.
  Rationale: Kotei deletes a claim only after its proof says `closed`, and a claim whose creation failed must be
  closed too, though no object exists. Only Kotei's own database knows when an attempt is over, and Nagare must
  not read it. Kotei's client only reads proofs today, so it needs a change; its exact shape is agreed in M1.
  Date: 2026-12-26 (operator)

- Decision: The operator approves a snapshot for Forge by applying the reviewed pin of M2.
  Rationale: Kotei asks for an approver independent of the publisher.
  Date: 2026-12-26 (operator)


## Outcomes & Retrospective

(To be filled during and after implementation.)


## Context and Orientation

A *claim* (PersistentVolumeClaim, PVC) asks Kubernetes for a disk, and a *volume* (PersistentVolume, PV)
names the disk that answers it. A *VolumeSnapshot* is a namespaced request for a copy of a claim's disk; its
cluster-wide *VolumeSnapshotContent* names the copy Google holds. A *CSI driver* is the program that creates
and attaches those disks. A *UID* tells an object from a later one of the same name.

What exists, from [EP-299](299-support-csi-volume-snapshots-in-nagare.md):

- `cluster/bootstrap/csi-snapshots/driver.yaml.tmpl` installs the driver, the storage class `nagare-pd` and two
  snapshot classes. `nagare-pd-snapshot-retain` keeps Google's copy when the Kubernetes objects are deleted, as
  Kotei requires. It is on `master` since `3c8523fc` and in no release yet.
- `cli/nagarectl/src/Nagare/Inventory/CsiEvidence.hs` proves that a claim, volume, disk, snapshot and Google copy
  belong together. `bindClaim` and `bindSnapshot` are pure and can be shared with the verifier.
- `cli/nagarectl/src/Nagare/Inventory/CsiPrune.hs` decides whether a snapshot may be pruned. It knows only restores
  made by Nagare. `Inventory/Adapters/CsiSnapshots.hs` also refuses while a live claim names the snapshot.
- `infra/pulumi/src/components/NagareCsiSnapshots.ts` creates the driver's Google identity and its read role.
- `cli/nagare-api-server/app/Events.hs` is the long-running lifecycle worker, the model for the verifier.

What Kotei requires is in `mori://shinzui/kotei` at `docs/operations/forge-ci.md`, section "CSI restore handoff"
(artifact-level URI pending), and in its client, `kotei-core/src/Kotei/Forge/NixStore/CSI.hs`. It reads
`/apis/storage.kotei.dev/v1/namespaces/NS/volumeproofs/NAME` and compares these `status` fields:

| Field | Snapshot's proof | Claim's proof |
| --- | --- | --- |
| `verifier`, `approval`, `validUntil`, `fenced` | yes | yes |
| `manifest`, `origin`, `backing`, `pinned`, `quantum` | yes | `backing` only |
| `request`, `uid`, `volumeUid`, `disk`, `bytes` | no | yes |
| `exclusive`, `detached`, `closed`, `deleted` | no | yes |

`origin`, `backing` and `disk` are SHA-256 digests of the source disk's, the copy's and the restored disk's
handles, such as `projects/P/global/snapshots/NAME`. `approval` is the digest of the receipt the operator approved.

Relevant decisions:

- [ADR 44](../adr/0044-disk-snapshots-are-proved-by-recorded-provider-identity.md): copies are proved by Google's
  numeric identity, a failed read is never taken as absence, and a copy leaves only through its prune.
- [ADR 42](../adr/0042-workloads-reach-google-cloud-through-identity-federation-never-a-key.md): a workload
  reaches Google through federation, never a key. The verifier follows it.
- [ADR 22](../adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md): everything Nagare owns
  is declared in a reviewed scope.
- `mori://shinzui/kotei` at `docs/adr/0064-isolate-forge-store-reuse-from-execution-authority.md` (artifact-level URI
  pending): Kotei keeps a store's approval apart from the right to read it.


## Plan of Work

### M1. Agree the contract

Write the `VolumeProof` definition under `cluster/bootstrap/csi-snapshots/`, with `status` as a subresource so
that only the verifier can write it. Agree with Kotei's maintainer how its client creates and closes a request. Reuse Kotei's `scripts/fixtures/forge-csi-handoff` values as a golden test: the same input must
give the same `status`. Nothing else starts until Kotei's client accepts these bytes.

### M2. Pin a snapshot

Add `nagarectl storage pin-snapshot` and `unpin-snapshot`, each saving a review. The pin is a scope of its own that
records the snapshot, the manifest and approval digests, the allocation quantum and an expiry. `pruneChanges`
refuses a pinned snapshot. Unpin is refused while a claim, volume or Google disk made from the copy exists, or
while that cannot be read; Google's `sourceSnapshotId` finds a disk whose Kubernetes objects are gone.

An expired pin stops new restores only. It does not allow a prune, because a running build may still hold a disk.

### M3. The verifier

Add an executable beside the lifecycle worker that reads pins, claims, volumes, pods, attachments and Google's
disks and snapshots, and writes proofs that are valid for a few minutes. Move the pure judgements it needs from
`CsiEvidence.hs` into `cli/nagare-core`. The rules that matter:

- A failed or partial read writes nothing, so the old proof expires.
- `exclusive` needs one volume holder and at most one pod naming the claim.
- `detached` needs no pod, no `VolumeAttachment` and no user on Google's disk.
- `closed` needs Kotei's request and a fence that works. The verifier sends a server-side dry-run create of the
  claim and reports `closed` only when it is refused.
- `deleted` needs `closed` and Google's answer that the disk is absent, by name and, if one was seen, by numeric ID.
  A missing claim alone proves nothing.

It runs in `nagare-csi` under its own service account and its own Google identity, with the read role only.

### M4. The namespace

Add a reviewed declaration for a Forge namespace: its quotas, a deny-by-default network policy that also blocks the
metadata server, and Kotei's rights. Kotei may read snapshots, contents, classes, volumes and proofs, and may
create, read and delete claims and helper pods in that namespace alone.

A `ValidatingAdmissionPolicy`, which Kubernetes evaluates itself with no webhook to keep running, admits a claim only
if it names the pinned snapshot, `nagare-pd`, `ReadWriteOncePod` and an unclosed request. It admits a pod that
mounts such a claim only if the request's own job owns it.

### M5. Prove it on Google Cloud

Extend `just csi-snapshot-drill`, or add a sibling recipe, for a disposable context in `tan-nb-exp`. Kotei's own
client drives two attempts at once, one of them interrupted after each create and delete. Each cloud run needs the
operator's go-ahead.


## Concrete Steps

From the repository root, for each milestone's commits:

```bash
just gate-commit
just gate-fast && just land HEAD
```

M2 changes how a snapshot may be deleted, so before landing it also run:

```bash
just mutation-check HEAD origin/master
```


## Validation and Acceptance

- A proof's bytes satisfy Kotei's unmodified comparison code, apart from changes agreed in M1.
- Each of these gives no usable proof: a replaced claim or snapshot with the same name, a disk made from another
  snapshot, a second pod, an expired pin, a denied Google read, and a stopped verifier.
- `storage prune-snapshot` on a pinned snapshot, and `unpin-snapshot` with a live restored disk, exit non-zero and name
  the reason.
- A claim created after its request was closed is refused by the API server.
- Deleting a claim's Kubernetes objects while its Google disk remains never yields `deleted: true`.
- After M5's drill no disk or snapshot is left that was absent before it.


## Idempotence and Recovery

The verifier holds no state of its own beyond the proofs, so it can be restarted or removed at any time; proofs then
expire and Kotei stops acquiring disks. Pins outlive it, so nothing is pruned meanwhile. Turning the feature off means
stopping new work in Kotei, waiting for its disks to go, then unpinning. No finalizer is cleared and no disk is
deleted by name prefix.


## Interfaces and Dependencies

- `storage.kotei.dev/v1` `VolumeProof`: the group name and the `status` fields belong to Kotei. Nagare owns the
  definition's installation and the status values.
- `ReadWriteOncePod` with `nagare-pd` is checked in the EP-299 follow-up drill `ep299c`; M4 depends on it.
- Kotei's qualification plan waits for M4:
  `mori://shinzui/kotei/plans/264-qualify-forge-csi-store-reuse-against-a-warm-binary-cache`.
