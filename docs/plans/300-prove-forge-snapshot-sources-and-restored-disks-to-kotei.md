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

- [x] M1. The contract is agreed with Kotei. Kotei's own client accepts proofs written to it by a local
  fake, and Kotei's maintainer has agreed how a request is created and closed. (2026-12-26; Kotei's side is complete at
  its commit `c834d102`)
- [x] M2. An operator pins a snapshot by a reviewed plan. Pruning a pinned snapshot, and unpinning one that
  still has a restored disk, are refused. (2026-12-27: `2685f127` and
  `1ff213cf`; on GCP the prune of a pinned copy and the unpin of one with a live claim were refused, then both went through,
  Google's copy was gone and the approval stayed on record)
- [x] M3. The verifier writes true proofs, and none when a read fails, against simulated Google and
  Kubernetes reads. (2026-12-27: `ForgeProofSpec`, 48 cases)
- [x] M4. A Forge namespace refuses every claim and pod outside the contract, on a local k3d cluster. (2026-12-27: 39
  admission checks and the real verifier against k3s 1.35.12 with only the rights it is given; a claim takes 3 ms, or
  59 ms with 1,000 unfinished requests)
- [x] M5. On Google Cloud, Kotei's client restores, uses and releases two disks at once from one pinned
  snapshot, and the disk and snapshot lists return to their baseline. (2026-12-27, context `ep300`, package at `dfe37845`
  plus its images: seven attempts passed, five of them with lost replies or an early stop; two verified restores
  together took 43 s and 46 s. Google's audit log has a completed delete for every restored disk, and disks,
  snapshots and images equalled the baseline after teardown)


## Surprises & Discoveries

- The first M5 run failed because Kotei's drill program deleted its Jobs without a propagation policy, which
  leaves a Job's finished Pods behind. They still named the claims, so `detached` stayed false until they were
  removed. That is the rule working; Kotei's engine already deletes Jobs with their Pods.
- The 300 second wait for a request whose volume was never seen is needed. Google was still creating one disk
  when its claim was already gone, and the proof then said closed and detached; the driver deleted the disk
  5 seconds later.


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
  not read it. Kotei's client only reads proofs today, so it needs a change.
  Date: 2026-12-26 (operator)

- Decision: Kotei may also create a request that is already closed. The object's name settles a race between an open and
  a closed create.
  Rationale: Kotei charges for a disk before its first write to the cluster. If it dies there, no request exists, and
  one that could not be created closed would leave that charge for ever.
  Date: 2026-12-26 (from Kotei's review)

- Decision: The admission policy refuses a claim whose request is closed or differs, and does not look for a missing
  request. Kotei's account is the only one that may create claims in the namespace, and it creates the request first.
  Rationale: `ValidatingAdmissionPolicy` parameters are chosen by a fixed name or a label, never by a name from the
  request, so it can check every request that exists but not that one is absent. A webhook could, but would be one
  more service that has to be up before a build can start.
  Date: 2026-12-26

- Decision: A snapshot name has one approval for ever. Unpinning leaves a permanent record of it, which the verifier still
  reads, and a renewed receipt with another approval needs a new snapshot.
  Rationale: Kotei can crash after charging for a disk and before creating its request, so an unpin cannot see that
  attempt. Its later, already closed request must still get the right approval, from Nagare's own reviewed record and
  never from Kotei, or the charge could not be freed.
  Date: 2026-12-26 (from Kotei's review)

- Decision: Kotei owns the `VolumeProof` definition and its request rules, in its repository. Nagare installs a copy pinned
  by digest and owns the status values.
  Rationale: Kotei must also work without Nagare.
  Date: 2026-12-26 (operator)

- Decision: A pin takes Kotei's receipt file itself, and its record is one ConfigMap in `nagare-csi` that the inventory
  owns. Unpin's checks run when its review is saved.
  Rationale: the approval is the receipt's digest, so a file cannot be mistyped, and its other fields can be compared
  with Nagare's evidence. The verifier can read the ConfigMap without any right to the inventory store. A restore that
  starts between review and apply is harmless: its approval stays on record, and a prune checks for live claims again.
  Date: 2026-12-26

- Decision: The verifier looks every 3 seconds while a request is unfinished and every 15 otherwise, instead of following
  watch events.
  Rationale: Google sends no event when a disk detaches or goes, so it would have to poll anyway, and one complete round
  of lists is simpler to trust than several streams.
  Date: 2026-12-27

- Decision: `fenced` means that in this round the API server refused two dry-run claims, one of the wrong shape and one that
  differs from its request, and that each refusal named its policy.
  Rationale: it tests the rules as enforced. Comparing the stored policies would also pass while they are not bound or not
  yet loaded.
  Date: 2026-12-27

- Decision: `deleted` rests on a complete list of the zone's disks: none is named after the claim's UID, and none carries the
  claim's name in the description the driver writes. If no volume was ever seen, it also waits 300 seconds.
  Rationale: a disk cannot be renamed, so its numeric ID adds nothing, and the description finds a disk whose claim the
  verifier never saw. The driver's provisioner may still finish a disk for a claim that is gone.
  Date: 2026-12-27

- Decision: Admission does not check that a claim's snapshot is pinned. A disk from an unpinned snapshot is created, gets no
  proof, and Kotei never uses it; the namespace's quota limits what it costs.
  Rationale: a policy passes only when it passes for every parameter object, so it can say "no request forbids this" but not
  "some pin allows this". A webhook could, and would have to be up before any build starts.
  Date: 2026-12-27

- Decision: The Forge namespace is two context settings, `NAGARE_FORGE_NAMESPACE` and `NAGARE_FORGE_ACCOUNT`, and its objects
  belong to the scope `platform:csi-snapshots` as a component of their own. Once installed it cannot be renamed or cleared.
  Rationale: the verifier must live in `nagare-csi`, which only that scope may use, and no driver object waits for a Forge
  one. Removing the namespace would delete running builds and their claims.
  Date: 2026-12-27

- Decision: Nagare's app and storage commands accept the installed Forge namespace.
  Rationale: Kubernetes restores a snapshot only in its own namespace, so the workload that fills the source disk must run
  there. Nagare's own scratch restore is refused there, because every restored claim must be Kotei's.
  Date: 2026-12-27

- Decision: The operator approves a snapshot for Forge by applying the reviewed pin of M2.
  Rationale: Kotei asks for an approver independent of the publisher.
  Date: 2026-12-26 (operator)


## Outcomes & Retrospective

Complete on 2026-12-27. An operator can give Kotei one guarded namespace and one pinned snapshot, and Kotei's
own client restored, used and released disks on Google Cloud from the proofs. The capability is off on labs.
Kotei runs all its cluster builds in one namespace, `kotei-ci-builds` there, and Nagare cannot adopt an existing
one, so using it on labs first needs a decision between adopting that namespace, moving Kotei's builds, and a
second namespace in Kotei. Nothing moves to an ADR.


## Context and Orientation

A *claim* (PersistentVolumeClaim, PVC) asks Kubernetes for a disk, and a *volume* (PersistentVolume, PV)
names the disk that answers it. A *VolumeSnapshot* is a namespaced request for a copy of a claim's disk; its
cluster-wide *VolumeSnapshotContent* names the copy Google holds. A *CSI driver* is the program that creates
and attaches those disks. A *UID* tells an object from a later one of the same name.

What exists, from [EP-299](299-support-csi-volume-snapshots-in-nagare.md):

- `cluster/bootstrap/csi-snapshots/driver.yaml.tmpl` installs the driver, the storage class `nagare-pd` and two
  snapshot classes. `nagare-pd-snapshot-retain` keeps Google's copy when the Kubernetes objects are deleted, as
  Kotei requires, proved on GCP in the drill `ep299d`. It is on `master` since `3c8523fc` and in no release yet.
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

Kotei's request is this `spec`; everything in it is immutable except `closed`, which may only go from false to true:

```yaml
apiVersion: storage.kotei.dev/v1
kind: VolumeProof
metadata: {name: forge-<first 48 characters of request>, namespace: kotei-qualify-1}
spec: {request: <sha256>, job: <Job name>, source: <VolumeSnapshot name>, bytes: 11811160064, closed: false}
```

`job` is in clear text because a policy cannot recover it from the digest. The name rule stops a request from taking a
snapshot's name. It and the `spec` rules bind Kotei's account. The snapshot's own proof has the snapshot's name and none
of these fields, so the schema leaves them optional, and only Nagare's account may create such a proof. Kotei may create, read and patch these objects and may not touch `status`.

Reuse Kotei's `scripts/fixtures/forge-csi-handoff` values as a golden test: the same input must give the same `status`.
Nothing else starts until Kotei's client accepts these bytes. Kotei's side is `mori://shinzui/kotei/plans/273-own-the-volume-proof-contract-and-close-every-csi-request`; its first
milestone delivered the definition: `deploy/forge-csi/volumeproof-crd.json` at commit `805c89f1`, SHA-256
`2c73c74921cbee8102cea7016c8de8f4e546212f984b9bbd0c292b15696dc903`. Vendor exactly those bytes.

### M2. Pin a snapshot

Add `nagarectl storage pin-snapshot` and `unpin-snapshot`, each saving a review. The pin is a scope of its own that
records the snapshot, the manifest and approval digests, the allocation quantum and an expiry. Its identity is the
namespace and the snapshot's Kubernetes name, because two volumes' IDs can form the same name. Unpin replaces it with a
terminal record that keeps the approval, as a prune does (ADR 44), and that name is never pinned again. `pruneChanges`
refuses a pinned snapshot. Unpin is refused while a claim, volume or Google disk made from the copy exists, while
a request that names it has not reached `deleted`, or while any of that cannot be read. Google's `sourceSnapshotId` finds
a disk whose Kubernetes objects are gone.

An expired pin stops new restores only. It does not allow a prune, because a running build may still hold a disk, and the
proofs of claims already made keep working. The quantum is whole GiB, because
Kotei requires the claim's and the volume's capacity to equal the requested bytes exactly and Google rounds other
sizes. It needs no minimum: a request is never smaller than the snapshot, whose own disk already met it.

### M3. The verifier

Add an executable beside the lifecycle worker that reads pins, claims, volumes, pods, attachments and Google's
disks and snapshots, and writes proofs valid for 300 seconds, renewed at least every 100. It looks often while a request is
unfinished, because a build waits for `detached`. Move the pure judgements it needs from
`CsiEvidence.hs` into `cli/nagare-core`. The rules that matter:

- A failed or partial read writes nothing, so the old proof expires. All fields of one `status` come from one round of
  reads and are written together.
- `fenced` is true from the first write, so nothing is written until the policy is seen in force. An open request carries
  `closed: false` and `deleted: false` rather than leaving them out. The first event for a request may be a closed one.
- `exclusive` needs one volume holder and at most one pod naming the claim.
- `detached` needs no pod, no `VolumeAttachment` and no user on Google's disk. It is not reported for an open request
  whose volume is not bound yet, and beside `closed` it comes from reads that began after `spec.closed` was seen.
- `closed` needs `spec.closed` and a fence that works: a server-side dry-run create of the claim that this policy itself
  refuses. A quota, permission or already-exists refusal proves nothing. If no claim was ever seen, the verifier first
  waits longer than the API server's request timeout and reads again uncached, because a create admitted just before
  the close may be stored just after it.
- `deleted` needs `closed` and Google's complete list of disks without it.
  A missing claim alone proves nothing.
- `uid`, `volumeUid` and `disk` stay after deletion, because Kotei compares them. A deleted request is final: its
  `validUntil` is the end of its retention, 30 days, after which Nagare removes it.

The dry run needs the right to create claims, so the policy refuses every create by the verifier that is not one.

It runs in `nagare-csi` under its own service account and its own Google identity, with the read role only.

### M4. The namespace

Add a reviewed declaration for a Forge namespace: its quotas, a deny-by-default network policy that also blocks the
metadata server, and Kotei's rights. The account that receives them is a reviewed input, because Kotei can run in
another namespace or through a kubeconfig. Forge's Jobs run in this namespace too, so beside snapshots, contents,
classes, volumes, claims and requests, Kotei needs jobs, pods and their logs, and the secrets, service accounts and
network policies of its Jobs.

Two `ValidatingAdmissionPolicy` objects, which Kubernetes evaluates itself with no webhook to keep running, check four
things:

- A claim made from a snapshot uses `nagare-pd` and `ReadWriteOncePod` and matches an unclosed request if one of its
  name exists. Whether the snapshot is pinned is the proof's to say, not the rule's. Kotei's image staging also creates plain claims here; those pass, within the quota.
- A pod that mounts such a claim is either the request's own Job's, or Kotei's helper: a bare pod with the claim's name and
  request annotation that mounts it read-only.
  A new pod on the claim of a closed request is refused, whoever makes it.
- Only Kotei's account creates `forge-` proofs and only Nagare's creates the others. Only the verifier sets the label
  `storage.kotei.dev/finished`. The definition itself enforces that a `spec` changes only by closing.
- A network policy here may not open the VM's metadata server, which holds the node's Google account.

The claim rule compares names first, so it never reads fields a snapshot's proof lacks.

The policy is evaluated against every proof in the namespace, so measure its cost with a month's worth of closed ones. If it
matters, the verifier labels a proof finished once it is `deleted` and a claim's UID was seen, and the binding skips that
label. Kotei sends one create per claim, so none can follow a claim that existed. Kotei must not be able to set the label.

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

- `storage.kotei.dev/v1` `VolumeProof`: Kotei owns the definition and its request rules. Nagare installs a pinned copy, as it
  does the snapshot definitions in `cluster/bootstrap/vendor/`, and owns the status values.
- `ReadWriteOncePod` with `nagare-pd` holds on GCP: a second pod stayed out of a restored disk in use (drill `ep299d`,
  2026-12-27). Google's `description` of that drill's restored disk named its claim and namespace, as the verifier expects.
- Kotei's qualification plan waits for M4:
  `mori://shinzui/kotei/plans/264-qualify-forge-csi-store-reuse-against-a-warm-binary-cache`.
