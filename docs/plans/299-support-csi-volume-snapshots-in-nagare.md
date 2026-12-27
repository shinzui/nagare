---
id: 299
slug: support-csi-volume-snapshots-in-nagare
title: "Support CSI volume snapshots in Nagare"
kind: exec-plan
created_at: 2026-12-25T20:17:00Z
intention: "intention_01maqdgsqdejmted0jfgvyzh72"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2026-12-25T20:17:00Z
  reviews:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-25T20:46:19Z
      verdict: "changes-requested"
      note: "Reserve the controller identity, enforce regional storage, separate prune authority from collection and repair the staged drill and audit command."
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-25T20:50:24Z
      verdict: "approved"
      note: "Rechecked revised milestones, controller and storage safeguards, proof recovery, drill commands, local citations and baseline tests. Native CSI verification remains M5."
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-25T20:46:27Z
      mode: "update"
      note: "Clarify controller trust, bootstrap sequencing, regional snapshots, evidence and deletion controls, and make the packaged drill reproducible."
    - model: "claude-opus-5-6"
      harness: "claude-code"
      at: 2026-12-25T21:21:19Z
      mode: "implement"
      note: "M1 implemented: opt-in setting, shared identity pool, conditioned controller roles and namespace reservation"
---

# Support CSI volume snapshots in Nagare

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see [the friction guide](../../agents/skills/exec-plan/FRICTION.md)).


## Purpose / Big Picture

An operator can enable Compute Engine Persistent Disk snapshots on a Nagare Google Cloud (GCP) context
through the usual reviewed bootstrap. An app author can then choose a separate disk for a new volume.
The operator can capture it, see when the snapshot is usable, restore it to a separate scratch disk for
inspection, and remove the copies through reviewed operations. Prove this by uploading `before`, taking
a snapshot, writing `after`, and reading `before` from scratch while the running app still serves
`after`.

Both choices are explicit. A context that has never opted in provisions no snapshot infrastructure and
applications keep their existing storage and backup behavior. Enabling a context alone moves no data
and buys no application disks.


## Progress

- [x] M1. Context reviews and cloud plans provision a dedicated keyless controller identity only when
  requested, including on a fresh context without buckets. (2026-12-25: nagarectl's full suite and the
  Pulumi program tests pass; the four bucket/CSI combinations, the wait for an accepted kubeconfig, a
  key rotation and a refused namespace claim are in `cli/nagarectl/test/CsiCloudAccessSpec.hs`,
  `cli/nagarectl/test/InventoryCloudSpec.hs`, `cli/nagarectl/test/Nagare/Test/Delegation.hs` and
  `infra/pulumi/test/`. Google's evaluation of the IAM conditions is proved only by M5.)
- [x] M2. Reviewed bootstrap and upgrades install a working snapshot service on k3s and report its
  health. Contexts that never opted in remain unchanged. (2026-12-25: the compiled scopes, status,
  dependents and disk guard are in `cli/nagarectl/test/CsiSnapshotsSpec.hs`; the full suite and the
  Pulumi tests pass. A k3s v1.35.12 API server accepted every object under strict validation and
  returned each declared field unchanged. The bootstrap stage order itself has no unit test, and no
  driver pod has run yet: M5 proves both, with the node mounts and the credential exchange.)
- [x] M3. A typed application volume provisions a separate disk, keeps its archive protection and
  rejects in-place class changes. (2026-12-25: the typed choice, the claim's dependency on the
  reviewed class, the refusals and the live class check are in `cli/nagare-dsl/test/Spec.hs` and
  `cli/nagarectl/test/CsiVolumeSpec.hs`; archive extraction and rebuild of such a claim are in the
  two restore specs; the first claim, PV and disk binding is recorded with its first consumer, in
  `cli/nagarectl/test/InventoryCsiSnapshotSpec.hs`.)
- [x] M4. Saved reviews create, inspect, restore and prune exact CSI snapshots with tested recovery
  from interruption and replacement. (2026-12-25: `cli/nagarectl/test/InventoryCsiSnapshotSpec.hs`
  runs the real compilers, reviews and adapter against a simulated driver and Google: the round trip,
  substitutions, forged content, denied reads, the expiry instant, a prune closed and run again, and a
  store fault at every write of capture, restore and prune. The full suite passes. The live kubectl
  and gcloud reads in `cli/nagarectl/app/Nagare/Cli/Runtime/CsiReads.hs` are proved only by M5.)
- [x] M5. A packaged candidate proves the complete lifecycle on disposable GCP infrastructure,
  including cleanup, unchanged legacy volumes and a no-op replan. Operators have a tested guide.
  (2026-12-25: `just csi-snapshot-drill ep299 tan-nb-exp` passed on packaged CLIs, installing with
  `02da6e77` and running capture through prune with `62f8e18d`, on k3s v1.35.9+k3s1, zone `us-west1-a`, snapshots in `us-west1`. Source disk `1941581312557221875`
  was unchanged throughout; the restore's scratch disk `8084836025739963025` held the old bytes
  (`6db7d803…`) while the live volume held the new ones; the prune was refused before its expiry and
  while the restore used the copy, then removed Google's copy. The file archive of the same volume
  restored too, the replan was empty, 32 of 32 scopes converged, and the project's snapshot list ended
  equal to its baseline. By hand: every disk and snapshot call in the audit log came from the
  controller's own account, and the VM's account holds only `artifactregistry.writer` and `dns.reader`;
  the restore pod reached no network while a control pod did; `google-*` links appeared for the
  attached disks. The installation's two database backup CronJobs stayed registered and ran.
  Teardown removed the installation, its fixture disk included, and left the project's disk and snapshot
  lists equal to the baseline.
  2026-12-27: the same drill passed as `ep299d` with `3a3af82b`, whose copies use the Retain class and whose node
  driver starts after its account. A fresh context bootstrapped without a stop, and Google's copy survived the deletion of its
  `VolumeSnapshot` with `kubectl`.)


## Surprises & Discoveries

2026-12-25. `buildCloudStageCandidate` admits one dependency layer per review. A fixed pair of
bootstrap applies can stop before the platform stage. The current `reservedNamespace` also permits
`nagare-csi` as a delegated application or build namespace. A name-based federation grant would
therefore trust a subject the platform might not control.

2026-12-25. The uploads fixture closes the file without requesting durable writes. An immediate HTTP
read can succeed from memory even if the snapshot misses the write. The drill needs an explicit flush
before the server acknowledges the upload.

2026-12-25. A store fault at every write of a prune found that a transaction stopped after its delete
could not be resumed: the active review still expected the member among the retained ones, although its
own collection had already recorded the tombstone
(`cli/nagarectl/src/Nagare/Inventory/Plan/Validation.hs`). The check now defers to the tombstone.

2026-12-25. The GCP run found four defects that every simulated run had passed: the upstream
definitions carry a `status` that inventory refuses; k3s enforces a deny policy by rejecting, which the
restore check read as an open path; a failed Job could not be collected, which stranded a failed
restore's disk; and the prune command supplied the planner a member it accepts only when declared. The
simulation drove the compilers and planner, not the packaged command, the real definitions or the real
network. All four are fixed in v0.35.1.

## Decision Log

2026-12-25. The operator requested first-class, opt-in support including Nagare provisioning the GCP
driver and snapshot infrastructure. Use one cloud context capability and a typed choice per new
application volume. Keep the built-in storage default. Snapshotting the existing shared data disk would
include unrelated applications and platform data.

2026-12-25. Start with manual single-volume snapshots on the GCE Persistent Disk driver. Keep file
archives as the default and the source for scheduled recovery, retention grading and rebuilding a lost
cluster. Native snapshots are additional, billable copies. Live overwrite, migration of existing
claims, scheduled CSI capture, managed database and broker disk changes, other drivers and
cross-cluster imports are outside this plan.

2026-12-25. Use a dedicated federated controller identity. The node's metadata service is reachable
from application pods. Giving its account disk permissions would extend those permissions to workloads
that never requested them.

2026-12-25. Keep snapshots in the context region under ADR 28. Give expiry-checked CSI prune its own
reviewed operation because ordinary collection authorizes only retained stateless resources. Keep
disposable restore claims on the existing collection path with additional disk checks.

2026-12-25. The controller holds two custom roles. The change role carries every mutation and is
conditioned on the context's VM and on disk and snapshot names with a context-specific prefix, which the
sidecars will use when naming volumes. The read role is project-wide, because Google cannot condition
list permissions or operation reads by name; it exposes metadata of the project's disks, snapshots and
VMs, not their contents. `compute.instances.detachDisk` names only the VM, so the controller could detach
`nagare-data`; it cannot delete, attach or snapshot it. Attaching also needs
`roles/iam.serviceAccountUser`, granted on the node account alone.

2026-12-25. The `nagare-csi` reservation judges the head a review would leave, not `validateDelegation`,
which also decodes stored delegations. While the setting is only requested, planning refuses a new holder
of the namespace; once the identity is accepted, admission refuses any. The live namespace, account,
role bindings and pool providers are read on every cloud stage until the federation grant is accepted.

2026-12-25. Pin the driver at v1.29.1. Upstream has GitHub releases v1.30.1 and v1.26.15, but
`registry.k8s.io` publishes no image for either, and v1.29.1 is the newest it does publish.

2026-12-25. Judge disk attachments in a wrapper around the Pulumi operations
(`cli/nagarectl/src/Nagare/Inventory/Adapters/AttachedDisks.hs`), active only while the CSI identity is
declared. It proves `nagare-data` by its recorded Google identity before every cloud change, refuses a
plan that changes the VM's attachments, and refuses to replace or delete the VM while another disk is
attached. With no other disk attached, the existing approval for a VM replacement still governs. The
Pulumi program also ignores `attachedDisks` on that VM, so a refreshed stack does not block later changes.

2026-12-25. The node plugin runs on the control-plane node and drops upstream's `/lib/udev`,
`/etc/udev` and `/lib/modules` host mounts, which NixOS does not provide at those paths. No host change
is planned; M5 must show that attached disks still get their `google-*` links.

2026-12-25. Disabling checks live claims, volumes, snapshots and contents, and Google disks and snapshots
with the context's name prefix, when the review is saved and again when it is applied. The installed
driver stays, and the status then reads "disabled for new use".

2026-12-25. Read a claim's storage from its dependency on the reviewed class, not from its rendered
bytes. The accepted scope alone then shows a class change, for claims a removed volume left behind as
well as current ones. Turning the capability off refuses new disks but keeps an accepted application
deployable. The live class is read again whenever such a claim is created, at review, at admission and
before the write. Site previews refuse these volumes, because each branch would bill a disk.

2026-12-25. Prune retains and collects the snapshot in one review and replaces its scope with a terminal
record of the removed identities. A prune that stopped after admission finishes by collecting the
retained member. A snapshot that never became ready, and so has no evidence, can still be pruned after
its expiry.

2026-12-25. Keep completion evidence as store documents that count only when the journal's completed
event for the named operation carries their digest. The claim's disk binding is written once, by its
first consumer's completion. A claim whose consumer never ran has no binding and cannot be captured.

2026-12-25. Put the disk proofs in a wrapper around the Kubernetes adapter
(`cli/nagarectl/src/Nagare/Inventory/Adapters/CsiSnapshots.hs`), active only for reviews that hold such a
member. Admission runs the same preflight first, so an expiry or replacement since the review leaves no
transaction to close.

2026-12-25. A write whose process died leaves its member without a recorded incarnation, as ADR 27
decided. Restore and prune then refuse and name the reviewed rebind that records it. A rebound object
with no evidence document of its own still cannot be restored.

2026-12-25. Infrastructure teardown refuses while any claim, volume, snapshot or Google copy of the
context remains. After the cloud scope is retired the cluster may be gone, so only Google's lists are
checked. `storage csi-status` lists Google copies that no cluster object names.

2026-12-25. The drill takes the project as well as the context and refuses when they differ, because it
applies every review without asking again. It reaches the application by name at the VM's address, so the
disposable context needs no public DNS.

## Outcomes & Retrospective

2026-12-25. A cloud context can opt in to disk snapshots, and an operator can capture, restore beside the
live volume and prune one through saved reviews, proved on Google Cloud and released in v0.35.1. v0.35.0
shipped the capability before that run, and none of install, restore or prune worked in it; no context
had turned it on. The lesson is that the simulation proved the planner and not the packaged command, so a
capability is announced as usable only after its native run. The intranet runs v0.35.1 with 612 of 612
scopes converged and snapshots off; turning them on there is a separate decision. Scheduled disk
snapshots, moving existing volumes and other drivers stay out of scope. FRIC-32 is accepted. The durable
rules, among them what counts as network access and that a failed Job stays collectable, are in ADR 44.


## Context and Orientation

Nagare runs Kubernetes on a single Compute Engine VM using the k3s distribution.
`nixos/hosts/nagare-01/k3s.nix` selects k3s 1.35 and puts `local-path` under
`/var/lib/nagare/local-path`. Each persistent volume claim (PVC) asks for storage. A StorageClass
selects the provisioner that satisfies it, and a persistent volume (PV) records the actual storage
bound to the claim. Today each app gets a directory. The Container Storage Interface (CSI) lets a
Kubernetes driver provision and snapshot an individual disk. Installing snapshot definitions alone
cannot snapshot a directory.

[MasterPlan 7](../masterplans/7-persistent-storage-for-nagare.md) explicitly excluded CSI.
[Plan 36](36-app-volume-backup-ownership-snapshot-to-gcs-and-retention.md) chose file copies.
[Plan 183](183-close-the-intranet-gaps-left-by-v0-4-0-https-login-volume-backups-retention-and-service-rebuild.md)
added scheduled protection and rebuild. This is a separate plan. In
`cli/nagare-core/src/Nagare/Inventory/Backup.hs`, `compileVolumeSnapshotScope` builds a Job (a one-off
pod task) that uploads an archive and a receipt to Google Cloud Storage or local MinIO.
`cli/nagarectl/src/Nagare/Inventory/VolumeRestore.hs` currently requires a local-path source
declaration for scratch restore. These paths must continue working.

A context is one named installation. The inventory records ownership in independently versioned groups
called scopes. A saved review binds the proposed objects and their dependencies. Apply checks the
selected context and the accepted history again under the writer lock, records intent before each write
and records proof of completion. A Kubernetes UID identifies one lifetime of an object. A resource
version identifies a particular edit of that lifetime. Objects recreated under old names have different
UIDs.

[ADR 6](../adr/0006-version-platform-state-across-cli-payload-context-host-and-cluster.md),
[ADR 9](../adr/0009-assert-the-active-context-project-on-every-cloud-mutating-path.md) and
[ADR 18](../adr/0018-the-upgrade-transaction-is-as-guarded-as-the-recipes-it-replaces.md) require the
pinned payload, project and cluster checks, exact cloud review, and replacement guards through
upgrades. [ADR 11](../adr/0011-host-activation-is-guarded-and-self-reverting.md) requires reversible
host activation. [ADR 12](../adr/0012-platform-data-disk-capacity-is-forward-only-and-grows-itself.md)
protects the existing data disk and its growth path.

[ADR 22](../adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md) gives each
managed object one owner and delegates generated children to controllers.
[ADR 27](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md)
requires recorded identities on reads and explicit rebuild lineage.
[ADR 26](../adr/0026-stopped-transactions-close-by-per-operation-proof.md) requires evidence for each
interrupted operation.
[ADR 28](../adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md)
retains hourly protection for included volumes, the four-hour rebuild objective and regional backup
storage. [ADR 43](../adr/0043-scheduled-recovery-points-may-form-signed-chains.md) grades and prunes
scheduled recovery points with their dependencies. Manual CSI copies never enter that chain.

[ADR 35](../adr/0035-a-delegated-deployer-is-trusted-and-repository-content-is-not.md) requires
authorization at review and admission.
[ADR 36](../adr/0036-application-pods-hold-no-kubernetes-api-token-unless-they-name-an-account.md)
keeps application pods free of ambient API credentials.
[ADR 42](../adr/0042-workloads-reach-google-cloud-through-identity-federation-never-a-key.md) exchanges
short-lived Kubernetes tokens for Google access.
[Plan 284](284-give-each-granted-workload-a-keyless-cloud-identity-on-a-gcs-bucket.md) implemented this
for buckets.

Follow [ADR 16](../adr/0016-adopt-haskell-jitsurei-for-production-haskell.md) for Haskell types and
[ADR 24](../adr/0024-release-and-harness-tooling-follows-the-production-haskell-standard.md) for
verification tooling.
[ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md) requires the
real decision logic to run against simulated provider failures before cloud confirmation.


## Plan of Work

### M1. Review the opt-in and the Google identity

Add `--enable-csi-snapshots` and `--disable-csi-snapshots` to context creation and reviewed edits. Use
`NAGARE_CSI_SNAPSHOTS_ENABLED=1` in the stored profile. Missing means off, omission on edit preserves
the stored setting, malformed values fail and local enablement refuses. Follow the lifecycle events
option in `cli/nagarectl/app/Nagare/Cli/Parser/Context.hs`, `cli/nagarectl/app/Nagare/Cli/Options.hs`,
`cli/nagarectl/app/Nagare/Cli/Runtime/Context.hs`, `cli/nagarectl/src/Nagare/Target.hs`,
`cli/nagarectl/src/Nagare/Init.hs`, `cli/nagarectl/src/Nagare/Context/Review.hs` and
`nagare.target.env.example`. Require a verified numeric project number for federation. Check the
Compute Engine, IAM, IAM Credentials and Security Token Service APIs in the normal cloud prerequisites.
Bind the setting into review and transition inputs. Changing an environment variable after review
cannot authorize installation.

Pulumi is the program that provisions cloud resources. Add
`infra/pulumi/src/components/NagareCsiSnapshots.ts` and its conditional registrations in
`infra/pulumi/index.ts` and `infra/pulumi/resource-catalog.json`. Mirror membership and intent in
`cli/nagarectl/src/Nagare/Inventory/Cloud.hs`, `cli/nagarectl/app/Nagare/Cli/Bootstrap/Cloud.hs` and
`cli/nagarectl/app/Nagare/Cli/Inventory/Foundation.hs`. Today `withAppBuckets []`,
`foundationBucketKeys` and the TypeScript bucket guard skip federation. Extract shared derivation from
`cli/nagarectl/src/Nagare/Inventory/BucketCloudAccess.hs` and reuse
`infra/pulumi/src/components/NagareWorkloadIdentity.ts`. One pool and provider per context must serve
either feature or both. Use the accepted installation as well as the requested setting to keep existing
identity resources until explicit teardown. Preserve existing bucket identities, grants and hashes.

The provider trusts the cluster token issuer and its public signing keys (JWKS). A new context runs its
initial cloud stage before a Kubernetes API exists. In
`cli/nagarectl/app/Nagare/Cli/Bootstrap/Sequence.hs`, defer only the CSI identity additions until the
host and guarded kubeconfig are accepted. Then plan the cloud additions before the platform needs them.
On each invocation derive one catalog and configuration from the same accepted head. Before the first
accepted kubeconfig, omit the new registrations and their derived inputs from both. Afterwards let
`buildCloudStageCandidate` plan each missing dependency layer ahead of the platform. A failed issuer
read on an established cluster stops planning and preserves accepted cloud resources. Include key
rotation in cloud drift detection and refresh federation after a cluster rebuild. Exercise the same
catalog and inputs through
`cli/nagarectl/app/Nagare/Cli/Platform/Upgrade.hs` and
`cli/nagarectl/src/Nagare/Platform/Transition.hs`.

Create one Google service account impersonable only by `system:serviceaccount:nagare-csi:pd-controller`
in this pool. Derive a minimal custom role from the verified driver's operations for zonal disk
provision, attachment, detachment, snapshot, restore, deletion and required reads. Record the exact
permission list, project-wide exposure and supported resource restrictions in the review and tests.
Restrict mutation to the target VM and CSI-managed resources where Google allows conditions. Never
grant editor, compute admin, a downloaded key or new node rights. Refuse a mismatched project,
namespace, issuer, audience or missing identity. Keep these platform mutations operator-only.

Before granting impersonation, check accepted and retained namespace ownership, delegations and the
live namespace, service account and role bindings. On first install require the names free or already
owned by this installation. While requested or installed, reserve `nagare-csi` against application,
build and delegation requests at review and admission, including
`cli/nagarectl/src/Nagare/Inventory/DeployerDelegation.hs`. Preserve decoding of existing delegations
and block enablement on a conflict. Test a prior grant, a stale delegation review and a foreign
account. None may produce a usable controller grant. Verify the pool has no other provider capable
of issuing the same subject.

Prove all four bucket/CSI combinations in `cli/nagarectl/test/InventoryCloudSpec.hs`,
`cli/nagarectl/test/InventoryFoundationSpec.hs` and `infra/pulumi/test/resourceProgramParity.test.ts`.
Assert exact registration parity, no early cluster read, no duplicate pool, no key, no replacement and
no unrelated context diff. Include the full fresh stage sequence and a repeat plan with zero changes.


### M2. Install and observe the platform capability

Add `cli/nagarectl/src/Nagare/Inventory/Components/CsiSnapshots.hs` and immutable inputs under
`cluster/bootstrap/vendor/` following `cli/nagarectl/src/Nagare/Inventory/Components/Upstream.hs`.
Verify released versions against upstream release tags and image registries for the selected k3s minor
and Linux architecture before pinning. Record source URLs, licenses, checksums, image digests and the
tested k3s version beside the inputs. Include them in the packaged payload. Installation must work from
the reviewed payload without downloading manifests or running an upstream installer at apply time.

Compose `platform:csi-snapshots` in `cli/nagarectl/app/Nagare/Cli/Bootstrap/Platform.hs` with the
ordinary scope composition, private native bytes and final version stamp in
`cli/nagarectl/src/Nagare/Inventory/Bootstrap.hs`. Refuse foreign ownership of shared definitions,
drivers, classes or controllers. Install the three v1 custom resource definitions (CRDs, which add
snapshot object types to Kubernetes). Wait for Established and successful API discovery before planning
dependent custom objects. Declare the snapshot controller, namespace, accounts, minimal role bindings,
CSIDriver registration, PD
controller with provisioner, attacher and snapshotter helper containers, and the node plugin with its
registrar. Run the node plugin as a DaemonSet, one pod per eligible node. Bound resources, grant
privileged mounts only to the node components that require them and keep every image pinned.

Give the definitions a separate complete `platform:csi-snapshot-crds` scope. Reuse the existing
`crdEstablished` check, then discover all three v1 resources through the guarded client. Preserve that
scope on subsequent reviews. Only issue the dependent stage after discovery succeeds. Keep the final
platform stamp pending until both scopes converge. Exercise the release transition's foreign-owner
preflight on a cluster without these APIs using the definitions stage first.

Use the projected token and external account configuration pattern in
`cli/nagarectl/src/Nagare/Inventory/BucketCloudScope.hs` for the Google-facing controller. Verify the
selected driver actually consumes these credentials, and that broken federation fails without node
privileges. Verify node metadata, VM name, zone, disk device links, kubelet socket paths and mount
propagation against `nixos/hosts/nagare-01/k3s.nix` and `nixos/hosts/nagare-01/storage.nix`. If a host
change is needed, gate it through `nixos/modules/nagare-host.nix`, test it in `nixos/flake.nix` and use
the reviewed host stage. Never format or reassign the shared disk.

`infra/pulumi/src/components/NagareInstance.ts` declares only `nagare-data` in `attachedDisks`.
Compare live Compute attachments with reviewed VM and disk identities before and after cloud changes.
Guard previews in `cli/nagarectl/src/Nagare/Inventory/Adapters/PulumiRuntime.hs`. Test both stale
and refreshed stack state with an attached PD and an unrelated VM update. Refuse a plan that can detach, replace or
reassign either disk. Fail closed on a missing or substituted `nagare-data` even if the preview is
empty. A bootstrap that skips Pulumi cannot establish this property by itself.

Declare non-default `nagare-pd` (zonal pd-balanced, ext4, WaitForFirstConsumer, reclaim policy Delete)
and `nagare-pd-snapshot` (standard snapshots, deletion policy Delete) for `pd.csi.storage.gke.io`. The
first defers allocation until a consuming pod is scheduled. Set the snapshot class parameter
`storage-locations` to the single context region and validate it against the selected zone. Check
[Google's location parameter](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/persistent-volumes/backup-pd-volume-snapshots)
against the pinned driver. Refuse an absent or different location. Both Delete policies take effect when
the corresponding Kubernetes claim or snapshot is deleted. Nagare retains the source claim by default.
Surface the cost and deletion consequences in review. Confirm the node advertises the driver's topology
and the selected zone.

Extend `cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesKinds.hs`,
`cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesReadiness.hs` and
`cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesRuntime.hs` for the new readiness checks.
Require a current observed generation, nonzero expected nodes and a ready updated DaemonSet, available
controllers, driver registration on the selected CSINode, served v1 resources and matching classes.
Add DaemonSet to the conditional update and readiness tables and test the runtime's kind-to-API
mapping. Support versioned controller updates with conditional writes. Refuse incompatible immutable
changes. Report disabled, pending, ready or degraded and the specific failed check in
`nagarectl storage csi-status` and `cli/nagarectl/app/Nagare/Cli/Runtime/PlatformStatus.hs`. Off
without installed state performs no CSI probes.

Prove disabled, incomplete, foreign, mismatched and healthy installations against simulated
observations. A second identical bootstrap has zero writes. Test a controller image upgrade without
deleting a CRD, volume or snapshot. A context disable request must refuse with named blockers while
managed, retained, pending or live dependencies exist or enumeration is incomplete. Once clear, disable
new use through review, retain installed infrastructure explicitly and report this state. Re-enable by
reconciling the same identities. Never cascade-delete CRDs or drop the shared pool by omission.


### M3. Let applications request a new snapshot-capable disk

In `cli/nagare-dsl/src/Nagare/Dsl/Types.hs` preserve the public `Volume` constructor and add a distinct
GCE PD alternative sharing its existing fields. Use a total accessor for the storage choice and update
exhaustive patterns. Expose `attachGcePdVolume` beside `attachVolume` in
`cli/nagare-dsl/src/Nagare/Dsl/Presets.hs`. Encode only the opt-in as `"storage":"gce-pd"` in
`volumeJSON` in `cli/nagare-dsl/src/Nagare/Dsl/Config.hs`. Decode and validate in `JsonVolume` and
`toVolume` in `cli/nagare-dsl/src/Nagare/Dsl/Load/Fields.hs`. Reject unknown choices, invalid sizes and
arbitrary class names. Use whole GiB within the verified disk limits. Preserve old JSON, Haskell
literals, rendered bytes, logical keys and default retention.

Have `pvcValue` in `cli/nagare-dsl/src/Nagare/Dsl/Render.hs` select the class and preserve single-node
read-write access. In `cli/nagarectl/src/Nagare/Inventory/Application/Service.hs` and
`cli/nagarectl/src/Nagare/Inventory/Application/Compile.hs` bind the claim to the accepted platform
class and add the dependency. Validate the live provider and class again at admission before any write.
Reject class changes in either direction for an existing claim, including omission on redeploy. Direct
the user to a separately named volume. Keep previews offline, showing the prerequisite and additional
disk cost. Check all entry points sharing this renderer, including
`cli/nagarectl/src/Nagare/Inventory/Application/Worker.hs` and
`cli/nagarectl/src/Nagare/Inventory/Site.hs`. Route supported consumers through the same validation and
reject unsupported uses explicitly. Do not broaden delegated permissions in
`cli/nagarectl/src/Nagare/Inventory/DeployerDelegation.hs`.

Keep PVC creation and disk verification separate. Record the returned claim UID at creation. Let
the scheduled consumer trigger provisioning, then verify the claim, PV and disk binding before
reporting the volume eligible. Store the PV UID, volume handle and numeric disk ID with that claim
incarnation. Use the same evidence mechanism described in M4 for this first binding. Reject a
same-name disk substitution even on the first snapshot. For a rebuild, let the authorized archive
restore Job be the first consumer and keep the service fenced until restore succeeds. Test a Pending
claim becoming Bound only after its consumer appears.

Keep `cli/nagarectl/src/Nagare/Inventory/Application/VolumeBackup.hs` scheduling archives for retained
volumes. In `cli/nagarectl/src/Nagare/Inventory/VolumeRestore.hs` accept the verified managed class
alongside local-path when extracting the original storage request for archive restore. Keep the
existing archive scratch destination and object-version checks. Verify
`cli/nagarectl/src/Nagare/Inventory/VolumeRebuildRestore.hs` still consumes only the exact authorized
archive. Add the fixture `cluster/examples/uploads-volume/nagare/CsiConfig.hs` using the existing image
and HTTP handlers with a distinct service name. In `cluster/examples/uploads-volume/app.py` flush
the file buffer, call `os.fsync` on the file and sync its containing directory before returning 201.
Test that a failed sync cannot return success. This makes the drill's single write durable without
promising application consistency for other workloads. See
[Compute Engine snapshot consistency](https://docs.cloud.google.com/compute/docs/disks/snapshot-best-practices).

Prove old fixtures and a mixed two-volume service round-trip through the packaged config loader. Only
the selected claim renders `nagare-pd`. A missing capability, local target, changed claim class,
invalid binding or stale review fails before a PVC is created. Tests must show that a retained PD still
gets its scheduled backup, manual archive, scratch extraction and archive-based rebuild checks.


### M4. Implement reviewed snapshot, restore and removal

Extend `cli/nagarectl/app/Nagare/Cli/Options.hs`, `cli/nagarectl/app/Nagare/Cli/Parser/Data.hs` and
`cli/nagarectl/app/Nagare/Cli/Commands/Storage.hs`. Add `--backend csi` to snapshot, restore and
prune-snapshot. Omission keeps the archive path. Dispatch before resolving a bucket or credentials.
Reject combinations with bucket overrides, scheduled runs, live overwrite or the legacy Job preview.
Add read-only `storage snapshots APP VOLUME --backend csi` showing accepted IDs, status, age, expiry,
restore size and dependencies. Show the backing class and eligibility in
`cli/nagarectl/src/Nagare/Storage/List.hs` and `cli/nagarectl/src/Nagare/Storage/Inspect.hs`. Resolve
accepted ownership and namespace from inventory. A config file can select a volume but cannot authorize
access. Allow list, restore and prune by accepted application and namespace when the original config is
gone. Bind restore to the original claim record, and refuse substitution of a newly deployed
application at the same name.

Support an explicit `--namespace` for these config-free CSI reads and reviews. Bypass the default
`nagare/Config.hs` lookup in that case and refuse a conflicting explicit config. Require operator
authority for CSI operations. Register both read commands in `scripts/audit-managed-commands.py`,
keep mutations in the reviewed group and include the drill recipe in the audit where applicable.

Start with one complete create-to-restore case through the real compiler, saved review, adapter and
simulated controllers. Add pure compilers in `cli/nagarectl/src/Nagare/Inventory/CsiSnapshot.hs` and
`cli/nagarectl/src/Nagare/Inventory/CsiRestore.hs`, using `bindKubernetesObject` from
`cli/nagare-core/src/Nagare/Inventory/Kubernetes.hs`. Use distinct standalone scope prefixes
`csi-snapshot-` and `csi-restore-`, keyed by namespace, application, volume and validated operation ID.
Follow the existing 20-character ID limit and validate generated names and collisions. Bind source
revisions, UIDs, policy, class and driver into private review evidence. Keep generated identifiers out
of the desired digest. Never manufacture an archive receipt for a CSI object.

For capture, require one accepted, bound filesystem PVC and the recorded incarnation through
`checkedPhysical` and `requireAccepted` in `cli/nagare-core/src/Nagare/Inventory/Identity.hs`. Verify
the PV's reverse claim reference, UID, CSI driver and volume handle (the provider's disk identifier),
project, zone, numeric disk ID and matching managed classes. Refuse a terminating, foreign, local-path
or unrecorded source. Recheck pins under the lock and immediately before creation in
`cli/nagarectl/src/Nagare/Inventory/Adapters/Kubernetes.hs`, alongside `verifyBackupSources`. Use a
create-only namespaced VolumeSnapshot, which asks the controller for a new point-in-time copy.

Poll with a bounded deadline. Require `status.readyToUse=true`, no outstanding error and
`status.boundVolumeSnapshotContentName`. Read the named cluster-wide VolumeSnapshotContent, the
controller's record of the physical snapshot. Verify its reverse reference by namespace, name and
snapshot UID, source volume handle, driver, policy, class, readiness and snapshot handle. Confirm the
Google snapshot belongs to this project, its `sourceDiskId` matches the reviewed disk, its
`storageLocations` contains exactly the approved region and its status is `READY`. Check the
numeric ID as well as the handle whenever reloading an accepted snapshot.
Save the returned snapshot UID, content UID, handles, provider IDs, time and restore size in versioned
private completion evidence. Bind a digest of that evidence to `verifiedProof` and make it reloadable
after restart. An opaque digest alone cannot supply the pins needed later. Recheck the source after
binding because the Kubernetes request names a claim without a UID. Treat delays and transient
controller errors as pending, never successful. Refuse changed or incomplete bindings.

For restore, re-read that exact accepted snapshot, content and cloud identity. Refuse a new restore
at or after expiry, both during planning and immediately before PVC creation. After a confirmed
create, finish observing that same attempt even if the deadline passes. Create a fresh
same-namespace PVC with the snapshot as its data source. Request the larger of the recorded source
capacity and minimum restore size, rounding up to whole GiB. Compare parsed byte quantities, refuse
unknown capacity or incompatible volume mode and leave the live PVC untouched. Include a fixed,
tokenless Job mounting only the scratch claim read-only to trigger deferred binding. Order it after PVC
creation without making all PVC creation wait for binding. Let the scheduler choose the node as
required by [delayed binding](https://kubernetes.io/docs/concepts/storage/storage-classes/#volume-binding-mode).
Require Job success, a distinct bound disk
and Google's `sourceSnapshotId` matching the recorded snapshot. Report the scratch name. A name swap
during provisioning must prevent acceptance. The Job must have no other mounts or cloud access.
Disabling Kubernetes token mounting alone leaves the VM metadata service reachable. Apply a reviewed
egress deny policy selecting the Job before it starts, check for overlapping allows and verify denial
of metadata and external access on the actual host. Refuse the restore if isolation cannot be enforced.
For the drill, bind a fixed probe for `/scratch/probe` into the review using `--verify-upload-probe`
on CSI restore. Read a regular file only, reject symlinks, and store only its SHA-256 privately.
Ordinary restores test the read-only mount without reading a user-selected file. Never attach scratch
to the live application.

Own the Job and scratch claim as disposable `Stateless`, `DeleteWhenUnreferenced` members of the
restore scope. Keep the Job's dependency on the claim and the claim's dependency on the snapshot
through retirement. Collect the Job first, wait for its pods to disappear, then check consumers, claim
UID, PV and disk again before claim deletion. Wait for detachment and confirmed absence of the PV and
disk before releasing the dependency. Apply the same disk safeguards when collecting an application
PD explicitly declared disposable. A retained source stays durable. Keep the deny policy in force
until all selected pods are gone. Own it in the restore scope with a unique selector and have the
Job depend on it. Extend the collection policy, API path and model only for this disposable
`networking.k8s.io/v1` NetworkPolicy, checking the recorded identity before deletion.

For CSI prune require a finite expiry at or before the current UTC time and no pending, accepted,
retained or live restore reference. Omitted expiry means retain. Make `storage prune-snapshot` issue
a dedicated prune decision for the accepted snapshot scope with its exact revision and evidence.
Check expiry first so an early request consistently reports that reason. After expiry report any
blocking restore by ID. Unknown dependency state blocks deletion.
Use `cli/nagarectl/src/Nagare/Inventory/Lifecycle.hs` and
`cli/nagarectl/src/Nagare/Inventory/Plan/Lifecycle.hs` to distinguish it from ordinary
`CollectRetained`, which requires a previously retired stateless member. Bind the decision into the
saved review and re-evaluate expiry, dependencies and the full identity chain under lock and just
before deletion. Reject generic retirement or collection that would lose the pins or bypass prune,
including in `cli/nagarectl/src/Nagare/Inventory/CollectionPolicy.hs` and the apply adapter.

In `cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesCollection.hs` use the exact UID and
resourceVersion for the namespaced delete. Let the controller remove content and provider snapshot
under the recorded Delete policy. Prove both gone before completion. Never delete a content object
directly, clear a finalizer (Kubernetes' cleanup interlock), or accept a replacement as the original.
Keep a terminal record of the pruned ID and proof in history so replay cannot recreate it. Surface
orphaned disks or snapshots and block destructive context teardown until accounted for.

Extend `cli/nagarectl/test/Nagare/Test/World/Kinds.hs`,
`cli/nagarectl/test/Nagare/Test/World/Kubernetes.hs` and
`cli/nagarectl/test/Nagare/Test/Model/Scenarios.hs` for every new kind and controller transition. Check
`cli/nagarectl/test/InventoryKindTotalitySpec.hs`. Add `cli/nagarectl/test/InventoryCsiSnapshotSpec.hs`
covering the round trip, substitutions between review and write, missing APIs, forged content, mixed
backends, controller delay, lost replies, deletion in progress, denied reads, expiry boundaries and
interrupted store writes. Prove no duplicate disk or snapshot and a reviewed exit after each finite
fault.


### M5. Confirm the packaged workflow and document operations

Implement a repeatable cloud drill in `cli/nagare-harness/src/Nagare/Harness/CsiSnapshots.hs`,
registered in `cli/nagare-harness/app/Main.hs` and exposed as `just csi-snapshot-drill CONTEXT` in
`justfile`. Register new modules and tests in the respective Cabal files and test runners. Use the
existing upload fixture, record the exact published image and reviews, and keep real response fixtures
sanitized. Start with one disk, one snapshot and one restore. Verify this through the public commands
before testing retries, expiry and reconfiguration in the cloud. Include a pre-existing local-path
volume, a cloud replan while the PD is attached and a post-cleanup check for billable leftovers.
Simulate fresh installs and both federation consumers before confirming the existing-context path on
GCP. Register the example in `fixtures/inventory-release/local/fixture-smoke.json` with directory
`../../../cluster/examples/uploads-volume`, port 8080, no bindings and a 200 probe on `/healthz`.
Use a Docker daemon isolated from running clusters for `just fixture-smoke`.

Update `docs/user/contexts.md`, `docs/user/cluster-bootstrap.md`, `docs/user/config-reference.md`,
`docs/user/persistent-storage.md`, `docs/user/backups-and-disaster-recovery.md` and
`docs/architecture/managed-resource-coverage.md`. Explain provisioning, IAM (Google permissions), cost,
quotas, selecting the backend, troubleshooting, disablement and retained data. Explain crash
consistency, meaning the disk may look like it did after sudden power loss. Pause writers or use an
application-aware backup for consistent transactions. Document what survives cluster loss. Record
durable ownership and recovery decisions in `docs/adr/` at implementation time.


## Concrete Steps

Start at the Nagare repository root. Enter the development environment with `nix develop`. Use these
commands from the root, adding the applicable suites as each milestone lands. Run the Pulumi tests
after M1, the CLI tests throughout, the DSL tests for M3 and the harness tests for M5. Register any new
TypeScript test file in `infra/pulumi/package.json`.

```bash
(cd infra/pulumi && npm ci && npm run build && npm test)
cabal test nagarectl-test --project-dir=cli/nagarectl --test-show-details=direct
cabal test nagare-dsl-test --project-dir=cli/nagare-dsl --test-show-details=direct
cabal test nagare-harness-test --project-dir=cli/nagare-harness --test-show-details=direct
(cd cli/nagarectl && cabal run exe:nagarectl -- storage snapshot --help)
bash scripts/test-managed-command-audit.sh
just user-documentation-validate
git diff --check
just gate-commit
```

Expect zero exits, passing suites and help documenting the archive default and explicit CSI selection.
Before native confirmation, follow [the native run checklist](../runbooks/before-a-native-run.md). Use
a clean committed candidate, run the gates below and require `green` for that revision. Verify that the
entire drill has already run against the simulated provider. The last command is the proposed M5 entry
point, to be run once the bounded, billable sequence is authorized.

```bash
just mutation-check HEAD "${BASE:?commit before implementation}"
just gate-fast HEAD
just gate HEAD
just gate-verify HEAD
just fixture-smoke
export NAGARECTL="$(nix build --no-link --print-out-paths .#nagarectl)/bin/nagarectl"
"$NAGARECTL" version
just csi-snapshot-drill "${CTX:?set the approved disposable GCP context}"
```

The Bash excerpts below specify the public commands the harness orchestrates. Use the repository
root with the packaged binary, a bootstrapped disposable context pinned to the candidate and an
accepted `personal` namespace. Set `PROJECT` to the verified context project ID, `REGISTRY` to its
Artifact Registry path and `URL` to the deployed fixture's HTTPS address once ready. Assert the active
project number, kubeconfig server, node and context binding before any mutation. Keep the run directory
private and reuse it on restart. Before enabling CSI, save a full baseline of attachments, disks,
snapshots, claims, the existing local-path volume and its sentinel. Inspect each review before applying
it. Stop on any unexpected replacement, unrelated change or identity mismatch. Persist the run path,
context, candidate, tag, image digest, expiry and each stage's review and result. On restart load these
values and resume the first incomplete operation. The creation commands below describe the first run.

```bash
set -euo pipefail
umask 077
run=$(mktemp -d)
project_number=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')
"$NAGARECTL" context create "$CTX" --force --enable-csi-snapshots \
  --project-number "$project_number" --save-plan "$run/context"
"$NAGARECTL" context apply "$run/context" --yes
nagare_candidate() { "$NAGARECTL" --context "$CTX" "$@"; }
```

Use the bounded loop in `cli/nagare-harness/src/Nagare/Harness/Release/TransitionDrill.hs` as a
model. For each increasing stage number `n` starting at 1, plan to a fresh directory. Read it with
`readReviewCounts` from `cli/nagare-harness/src/Nagare/Harness/Release/Review.hs`. Stop without
applying when `isConverged AllOperations` holds, meaning zero operations, reaccepted scopes other
than the stamp and outstanding validations. Otherwise verify the stage against the expected cloud
layers, optional host change, definitions and controllers, apply once and repeat. Fail on a repeated
unchanged work set or deadline. Never apply a failed or unrecognized review.

```bash
stage="$run/stage-${n:?current stage number}"
nagare_candidate platform bootstrap plan --out "$stage"
```

Only for a verified pending stage run the following command.

```bash
nagare_candidate platform bootstrap apply "$stage" --yes
```

After convergence check the installation.

```bash
nagare_candidate storage csi-status
nagare_candidate platform status --json
```

Expect a ready controller and node, the two non-default classes and no change in the existing
local-path claim UID or sentinel.

Build `cluster/examples/uploads-volume/nagare/CsiConfig.hs` from
`cluster/examples/uploads-volume/nagare/Config.hs` with this deployment expression, keeping its
surrounding error handling and emission. Publish the example image as described in
[Deploying apps](../user/deploying-apps.md). Use a fresh tag and publication key per independent drill
and retain them on retry.

```haskell
webService "csi-uploads" "uploads-volume"
  >>= attachGcePdVolume "uploads" "10Gi" "/uploads"
```

```bash
config=cluster/examples/uploads-volume/nagare/CsiConfig.hs
tag="csi-$(date -u +%s)"
image="$REGISTRY/uploads-volume:$tag"
docker build --platform linux/amd64 -t "$image" cluster/examples/uploads-volume
docker save "$image" -o "$run/image.tar"
nagare_candidate app image-plan --archive "$run/image.tar" --destination "$image" \
  --key "$tag" --save-plan "$run/image"
nagare_candidate inventory apply "$run/image" --yes
nagare_candidate deploy --file "$config" --tag "$tag" \
  --image-resource "${IMAGE_ID:?use the resource ID printed by image-plan}" --save-plan "$run/deploy"
nagare_candidate inventory apply "$run/deploy" --yes
nagare_candidate storage inspect csi-uploads uploads --config "$config"
```

The claim must bind to its own zonal PD. Record its UID, disk ID and the original shared disk ID. Use
the returned URL and a future UTC expiry recorded once at the start of capture. The harness sets it far
enough ahead for the restore, then waits until expiry before the positive prune check. An expired
snapshot before restore admission is a refused run. While the source is attached, compare the live
attachments to the baseline and run a guarded read-only cloud preview against refreshed observations.
Assert no proposed detach, disk replacement or other change. Preserve the exact IDs for the final
check.

```bash
curl -fsS --data-binary before "$URL/upload/probe"
test "$(curl -fsS "$URL/files/probe")" = before
expiry=$(bun -e 'console.log(new Date(Date.now() + 900000).toISOString().slice(0,19) + "Z")')
nagare_candidate storage snapshot csi-uploads uploads --config "$config" \
  --backend csi --snapshot-id point1 --expires-at "$expiry" --save-plan "$run/capture"
nagare_candidate inventory apply "$run/capture" --yes
nagare_candidate storage snapshots csi-uploads uploads --config "$config" --backend csi
curl -fsS --data-binary after "$URL/upload/probe"
nagare_candidate storage restore csi-uploads uploads point1 --config "$config" \
  --backend csi --restore-id copy1 --verify-upload-probe --save-plan "$run/restore"
nagare_candidate inventory apply "$run/restore" --yes
test "$(curl -fsS "$URL/files/probe")" = after
```

Compare the restore Job's private checksum of `probe` to the checksum of the six bytes `before`. Limit
fixture-specific verification to the drill. Do not expose file contents or require any particular file
in ordinary restores. Record the scratch scope and exact Job, PVC and NetworkPolicy resource IDs from
the accepted review as `RESTORE_SCOPE`, `JOB_ID`, `PVC_ID` and `POLICY_ID`. Run the following negative
check before expiry, then wait with a bounded deadline until the recorded expiry and repeat while the
restore still exists. Set `phase` to `early` and `dependent` respectively. Require the corresponding
expiry and consumer diagnostics, no issued review and no mutation. A transport failure fails the drill.

```bash
if nagare_candidate storage prune-snapshot csi-uploads uploads point1 --config "$config" \
  --backend csi --save-plan "$run/rejected-$phase" 2>"$run/$phase.err"; then
  exit 1
fi
```

Retire scratch, collect the Job, wait for its pods to disappear and collect the claim and policy.
Check the detached scratch disk disappears before issuing the positive prune review.

```bash
nagare_candidate inventory retire --scope "$RESTORE_SCOPE" --out "$run/retire"
nagare_candidate inventory apply "$run/retire" --yes
nagare_candidate inventory collect --resource "$JOB_ID" --out "$run/job"
nagare_candidate inventory apply "$run/job" --yes
nagare_candidate inventory collect --resource "$PVC_ID" --out "$run/claim"
nagare_candidate inventory apply "$run/claim" --yes
nagare_candidate inventory collect --resource "$POLICY_ID" --out "$run/policy"
nagare_candidate inventory apply "$run/policy" --yes
nagare_candidate storage prune-snapshot csi-uploads uploads point1 --config "$config" \
  --backend csi --save-plan "$run/prune"
nagare_candidate inventory apply "$run/prune" --yes
test "$(curl -fsS "$URL/files/probe")" = after
nagare_candidate storage snapshot csi-uploads uploads --config "$config" \
  --snapshot-id archive1 --save-plan "$run/archive"
nagare_candidate inventory apply "$run/archive" --yes
nagare_candidate storage restore csi-uploads uploads archive1 --config "$config" \
  --restore-id archivecopy --save-plan "$run/archive-restore"
nagare_candidate inventory apply "$run/archive-restore" --yes
nagare_candidate platform bootstrap plan --out "$run/recheck"
```

Verify the archive receipt and the size and SHA-256 of `after` in the restore Job manifest, as in
`scripts/lib/smoke-readback.sh`, using the guarded client and the accepted Job UID. Account for
the archive, its scratch objects and the retained source in the disposal record. Re-read the legacy
sentinel, source and shared disk IDs and compare complete listings with the baseline. Require
`isConverged AllOperations` for `recheck`. Derive the final summary from observations. The following
lines describe expected results.

```text
CSI ready, local-path unchanged
snapshot ready, source disk verified
scratch=before live=after
scratch disk and snapshot removed, source unchanged
archive restore=after, scheduled protection registered
bootstrap changes=0
```


## Validation and Acceptance

M1 passes when the four registration cases agree across both programs, issuer reads wait for an
accepted kubeconfig, key refresh changes only the necessary resources and a repeated plan is empty.
Conflicting controller ownership or delegation must prevent impersonation. Contexts that have never
opted in gain no CSI service account, role, pod, storage class or background probe.

M2 passes when the simulated first install, upgrade and repeat prove stage order, discovery,
readiness, preservation of attachments and the final no-op. Disabled, retained and broken
installations must explain what prevents capture. A wrong snapshot region must prevent readiness.

M3 passes when the old configuration goldens and archive tests pass unchanged, the mixed service
gets exactly one new PD and class substitutions fail before mutation. Prove scheduled protection,
manual archive restore and fenced rebuild with the delayed-binding consumer.

M4 passes when the simulation demonstrates independent capture, restore and deletion, including a
restart after each evidence write. Exercise the same ID in the two backends without cross-selection.
Test an unready snapshot, swapped content, same-name new
source, source change during restore, wrong project or location, expired source, retained dependent,
interrupted prune and no-response create. Test generic collection bypass attempts and the expiry
boundary with a controlled clock and no dependents. No negative case may modify the source, fall
back to an archive, weaken retention or mark an unverified effect complete.

M5 requires the actual GCP round trip and a checked cleanup record. Validate the controller's actual
Google principal from cloud evidence, confirm regional placement, prove scratch network isolation
and verify the VM account and ordinary workloads gained no disk authority. Record commit, context, versions,
regions, sanitized operation counts, identities and results in this plan. A local fake cannot establish
that a self-managed driver attaches and mounts disks on NixOS. If cloud access is unavailable, retain
the off-cloud evidence and leave M5 open. Prove a normal archive capture and scratch restore still work
on the fixture and that scheduled protection remains registered. Before teardown, inventory all created
resources against the pre-run baseline. Use a disposable project whose authorized teardown covers the
retained fixture disk. If disposal is outside the approval, record its ID and ongoing costs as
retained. Never discard a retained source to make the count zero.


## Idempotence and Recovery

Use the same review and stable IDs on retry. Identical accepted intent yields the existing result
without a second write. Reusing an ID for different bytes, source or policy refuses. Re-read identities
before every mutation. On an ambiguous response, reconcile exact native evidence first. A name, label
or matching contents alone cannot establish ownership. A known create with pending readiness resumes
observation. If a create loses its reply before its UID is recorded, refuse automatic adoption and
duplicate creation. Use the ADR 26 reviewed close and ADR 27 identity recovery path, keeping the
unproved object visible for investigation. A pending delete waits for the same objects to disappear.
An unreadable provider stays unresolved.

Run from the root with the interrupted transaction ID from inventory history. Use the second command
only when resume cannot progress and the reviewed close digest is available. Closing accepts no new
provider effects.

```bash
nagare_candidate inventory resume "$TX" --yes
nagare_candidate inventory close "$TX" --review "$CLOSE_DIGEST"
```

For a partial installation, correct the failed input, resume or close the affected transaction, then
plan the next stage again. Preserve shared federation, the legacy disk, CRDs, source claims and
snapshot contents through rollback. Diagnose leaked cloud resources by exact numeric identity and
report remaining charges. Never force deletion by name. Support reviewed cleanup of failed scratch and
snapshot attempts when their identity and ownership can be proved, including a controller failure
before content exists.


## Interfaces and Dependencies

Use the existing Haskell inventory adapter, explicit-context kubectl transport and Pulumi program. Add
typed `CsiSource`, `CsiSnapshotRequest`, `CsiSnapshotEvidence` and `CsiRestoreRequest` in the new
inventory modules. Keep proof constructors private. Trace the accepted completion from
`cli/nagarectl/src/Nagare/Inventory/Execute/Journal.hs` to
`cli/nagare-core/src/Nagare/Inventory/Journal.hs` and load it through
`cli/nagarectl/src/Nagare/Inventory/Execute/Incarnations.hs`. Separate read-only provider observations
from pure validation and reviewed mutation.

The journal decoder accepts only version 1 ordinary events and version 2 convergence events.
Keep those bytes unchanged. For CSI operations store a private, immutable, versioned evidence
document by content digest before appending `Completed`. Include the operation identity, parent
UID, normal completion proof and the verified binding. Use the document digest as the completion
proof and keep `eventPhysical` for the parent UID. Load only from the accepted operation, verify
the digest, version and identity and fail closed on missing or corrupt bytes. Carry these objects
through store export and recovery. Simulate failure before and after publishing the document and
before committing the head. In particular, `sameCompletion` can preserve an earlier completion
with a different digest. Reload the winning event's evidence and refuse conflicting identities.
Unreferenced bytes alone never authorize a retry or delete.

The controller owns dynamically generated PVs, disks, VolumeSnapshotContents and
provider snapshots. Inventory owns the parent claims and snapshot requests and observes the children.
Pulumi owns only static cloud prerequisites.

The [Kubernetes snapshot lifecycle](https://kubernetes.io/docs/concepts/storage/volume-snapshots/),
[class policies](https://kubernetes.io/docs/concepts/storage/volume-snapshot-classes/) and
[CSI v1 API](https://kubernetes-csi.github.io/docs/api/volume-snapshot.html) define the bindings. The
following are the essential native fields for the fixture. Both objects are in `personal`. The compiler
adds the reviewed metadata and sizes the scratch request from the evidence.

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: nagare-csi-csi-uploads-uploads-point1
  namespace: personal
spec:
  volumeSnapshotClassName: nagare-pd-snapshot
  source:
    persistentVolumeClaimName: nagare-vol-csi-uploads-uploads
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nagare-csi-restore-csi-uploads-uploads-copy1
  namespace: personal
spec:
  storageClassName: nagare-pd
  accessModes: [ReadWriteOnce]
  volumeMode: Filesystem
  resources:
    requests:
      storage: 10Gi
  dataSource:
    apiGroup: snapshot.storage.k8s.io
    kind: VolumeSnapshot
    name: nagare-csi-csi-uploads-uploads-point1
```

Use Google's
[PD snapshot fields](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/persistent-volumes/backup-pd-volume-snapshots),
[disk](https://docs.cloud.google.com/compute/docs/reference/rest/v1/disks) and
[snapshot](https://docs.cloud.google.com/compute/docs/reference/rest/v1/snapshots) identities,
[self-hosted federation](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-kubernetes)
and [Compute permissions](https://docs.cloud.google.com/compute/docs/access/iam) to validate the
integration. Nagare runs self-managed k3s. The
[driver maintainers](https://github.com/kubernetes-sigs/gcp-compute-persistent-disk-csi-driver)
(`mori://kubernetes-sigs/gcp-compute-persistent-disk-csi-driver`, project-relative `README.md`,
artifact URI pending) state that Google does not officially support manual deployment. Treat this as a
Nagare-maintained integration and demonstrate compatibility on the actual host.

## Revision Notes

2026-12-25. Review clarified controller ownership, regional storage, staged installation and
recoverable deletion. The drill now distinguishes durable writes, expiry and dependency checks,
and verifies the default archive path separately from CSI.
