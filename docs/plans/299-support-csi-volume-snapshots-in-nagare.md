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

Both choices are explicit. With no opt-in, a context provisions no snapshot infrastructure and
applications keep their existing storage and backup behavior. Enabling a context alone moves no data
and buys no application disks.


## Progress

- [ ] M1. Context reviews and cloud plans provision a dedicated keyless controller identity only when
  requested, including on a fresh context without buckets.
- [ ] M2. Reviewed bootstrap and upgrades install a working snapshot service on k3s and report its
  health. Disabled contexts remain unchanged.
- [ ] M3. A typed application volume provisions a separate disk, keeps its archive protection and
  refuses in-place class changes.
- [ ] M4. Saved reviews create, inspect, restore and prune exact CSI snapshots with tested recovery
  from interruption and replacement.
- [ ] M5. A packaged candidate proves the complete lifecycle on disposable GCP infrastructure,
  including cleanup, unchanged legacy volumes and a no-op replan. Operators have a tested guide.


## Surprises & Discoveries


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


## Outcomes & Retrospective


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
retains hourly protection for included volumes and the four-hour rebuild objective.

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
An existing cluster can start at this second cloud review. Preserve accepted cloud resources during
temporary API failure. Include key rotation in cloud drift detection and refresh federation after a
cluster rebuild. Exercise the same catalog and inputs through
`cli/nagarectl/app/Nagare/Cli/Platform/Upgrade.hs` and
`cli/nagarectl/src/Nagare/Platform/Transition.hs`.

Create one Google service account impersonable only by `system:serviceaccount:nagare-csi:pd-controller`
in this pool. Derive a minimal custom role from the verified driver's operations for zonal disk
provision, attachment, detachment, snapshot, restore, deletion and required reads. Record the exact
permission list, project-wide exposure and supported resource restrictions in the review and tests.
Restrict mutation to the target VM and CSI-managed resources where Google allows conditions. Never
grant editor, compute admin, a downloaded key or new node rights. Refuse a mismatched project,
namespace, issuer, audience or missing identity. Keep these platform mutations operator-only.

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
dependent custom objects. Split the next bootstrap stage if discovery is needed at review time. Declare
the snapshot controller, namespace, accounts, minimal role bindings, CSIDriver registration, PD
controller with provisioner, attacher and snapshotter helper containers, and the node plugin with its
registrar. Run the node plugin as a DaemonSet, one pod per eligible node. Bound resources, grant
privileged mounts only to the node components that require them and keep every image pinned.

Use the projected token and external account configuration pattern in
`cli/nagarectl/src/Nagare/Inventory/BucketCloudScope.hs` for the Google-facing controller. Verify the
selected driver actually consumes these credentials, and that broken federation fails without node
privileges. Verify node metadata, VM name, zone, disk device links, kubelet socket paths and mount
propagation against `nixos/hosts/nagare-01/k3s.nix` and `nixos/hosts/nagare-01/storage.nix`. If a host
change is needed, gate it through `nixos/modules/nagare-host.nix`, test it in `nixos/flake.nix` and use
the reviewed host stage. Never format or reassign the shared disk. Test that a new attachment does not
cause `infra/pulumi/src/components/NagareInstance.ts` to detach it on the next cloud review. Keep the
protected data-disk check intact.

Declare non-default `nagare-pd` (zonal pd-balanced, ext4, WaitForFirstConsumer, reclaim policy Delete)
and `nagare-pd-snapshot` (standard snapshots, deletion policy Delete) for `pd.csi.storage.gke.io`. The
first defers allocation until a consuming pod is scheduled. Both Delete policies take effect only when
the corresponding Kubernetes claim or snapshot is deleted. Nagare retains the source claim by default.
Surface the cost and deletion consequences in review. Confirm the node advertises the driver's topology
and the selected zone.

Extend `cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesKinds.hs`,
`cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesReadiness.hs` and
`cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesRuntime.hs` for the new readiness checks.
Require a current observed generation, nonzero expected nodes and a ready updated DaemonSet, available
controllers, driver registration on the selected CSINode, served v1 resources and matching classes.
Support versioned controller updates with existing conditional writes. Refuse incompatible immutable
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

Keep `cli/nagarectl/src/Nagare/Inventory/Application/VolumeBackup.hs` scheduling archives for retained
volumes. In `cli/nagarectl/src/Nagare/Inventory/VolumeRestore.hs` accept the verified managed class
alongside local-path when extracting the original storage request for archive restore. Keep the
existing archive scratch destination and object-version checks. Verify
`cli/nagarectl/src/Nagare/Inventory/VolumeRebuildRestore.hs` still consumes only the exact authorized
archive. Add the fixture `cluster/examples/uploads-volume/nagare/CsiConfig.hs` using the existing image
and HTTP handlers with a distinct service name.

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
Google snapshot belongs to this project, its sourceDiskId matches the reviewed disk and it is ready.
Save the returned snapshot UID, content UID, handles, provider IDs, time and restore size in versioned
private completion evidence. Bind a digest of that evidence to `verifiedProof` and make it reloadable
after restart. An opaque digest alone cannot supply the pins needed later. Recheck the source after
binding because the Kubernetes request names a claim without a UID. Treat delays and transient
controller errors as pending, never successful. Refuse changed or incomplete bindings.

For restore, re-read that exact accepted snapshot, content and cloud identity. Create a fresh
same-namespace PVC with the snapshot as its data source. Request the larger of the recorded source
capacity and minimum restore size, rounding up to whole GiB. Compare parsed byte quantities, refuse
unknown capacity or incompatible volume mode and leave the live PVC untouched. Include a fixed,
tokenless Job mounting only the scratch claim read-only to trigger deferred binding. Order it after PVC
creation without making all PVC creation wait for binding. Require Job success, a distinct bound disk
and Google's `sourceSnapshotId` matching the recorded snapshot. Report the scratch name. A name swap
during provisioning must prevent acceptance. The Job must have no other mounts or cloud access. For the
drill, use its read-only mount to compute a checksum of the fixture file and record the result
privately. Never attach scratch to the live application.

For cleanup, retire and collect the scratch Job and claim first, checking consumers, claim UID and
backing disk. For CSI prune require the reviewed finite expiry to have passed and no pending, accepted,
retained or live restore reference. Omitted expiry means retain. Add the narrow snapshot delete path in
`cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesCollection.hs` and enforce policy in
`cli/nagarectl/src/Nagare/Inventory/CollectionPolicy.hs` and the apply adapter. Generic collection must
never bypass expiry or turn durable claims into stateless resources. Use the exact UID and
resourceVersion for the namespaced delete. Let the controller remove content and provider snapshot
under the recorded Delete policy. Prove both gone before completion. Never delete a content object
directly, clear a finalizer (Kubernetes' cleanup interlock), or accept a replacement as the original.
Surface orphaned disks or snapshots and block destructive context teardown until accounted for.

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
GCP.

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
scripts/test-managed-command-audit.sh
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
export NAGARECTL="$(nix build --no-link --print-out-paths .#nagarectl)/bin/nagarectl"
"$NAGARECTL" version
just csi-snapshot-drill "${CTX:?set the approved disposable GCP context}"
```

The following is the command contract for that drill, not an additional run. Use Bash at the repository
root with the packaged binary, a bootstrapped disposable context pinned to the candidate and an
accepted `personal` namespace. Set `PROJECT` to the verified context project ID, `REGISTRY` to its
Artifact Registry path and `URL` to the deployed fixture's HTTPS address once ready. Assert the active
project number, kubeconfig server, node and context binding before any mutation. Keep the run directory
private and reuse it on restart. Inspect each review before applying it. Stop on any unexpected
replacement, unrelated change or identity mismatch.

```bash
set -euo pipefail
umask 077
run=$(mktemp -d)
project_number=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')
"$NAGARECTL" context create "$CTX" --force --enable-csi-snapshots \
  --project-number "$project_number" --save-plan "$run/context"
"$NAGARECTL" context apply "$run/context" --yes
nagare_candidate() { "$NAGARECTL" --context "$CTX" "$@"; }
nagare_candidate platform bootstrap plan --out "$run/cloud"
nagare_candidate platform bootstrap apply "$run/cloud" --yes
nagare_candidate platform bootstrap plan --out "$run/platform"
nagare_candidate platform bootstrap apply "$run/platform" --yes
nagare_candidate storage csi-status
nagare_candidate platform status --json
```

Each bootstrap plan selects the next pending stage. If installation split out the CRDs, repeat the plan
and apply pair with a fresh directory after establishment. Verify the review's actual stage each time.
Expect a ready controller and node, the two non-default classes and no change in the existing
local-path claim UID. A second plan must have no pending changes.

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
snapshot during restore is a refused run.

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
  --backend csi --restore-id copy1 --save-plan "$run/restore"
nagare_candidate inventory apply "$run/restore" --yes
test "$(curl -fsS "$URL/files/probe")" = after
```

Compare the restore Job's private checksum of `probe` to the checksum of the six bytes `before`. Limit
fixture-specific verification to the drill. Do not expose file contents or require any particular file
in ordinary restores. Record the scratch scope and exact Job and PVC resource IDs from the accepted
review as `RESTORE_SCOPE`, `JOB_ID` and `PVC_ID`. First prove prune refuses while protected. Retire the
scratch scope, collect the Job and then the claim. Check the detached scratch disk disappears. After
expiry, apply the snapshot prune.

```bash
nagare_candidate inventory retire --scope "$RESTORE_SCOPE" --out "$run/retire"
nagare_candidate inventory apply "$run/retire" --yes
nagare_candidate inventory collect --resource "$JOB_ID" --out "$run/job"
nagare_candidate inventory apply "$run/job" --yes
nagare_candidate inventory collect --resource "$PVC_ID" --out "$run/claim"
nagare_candidate inventory apply "$run/claim" --yes
nagare_candidate storage prune-snapshot csi-uploads uploads point1 --config "$config" \
  --backend csi --save-plan "$run/prune"
nagare_candidate inventory apply "$run/prune" --yes
nagare_candidate platform bootstrap plan --out "$run/recheck"
```

End the run with a concise summary derived from observations. These are expected assertions, not
recorded results.

```text
CSI ready, local-path unchanged
snapshot ready, source disk verified
scratch=before live=after
scratch disk and snapshot removed, source unchanged
bootstrap changes=0
```


## Validation and Acceptance

M1 and M2 pass when the registration and bootstrap tests demonstrate both opt-ins, a safe first
install, a bucket-only regression case, key refresh and a stable repeat. Contexts that have never opted
in gain no service account, role, pod, storage class or background probe. A disabled or broken
installation must explain what prevents capture. Validate the controller's actual Google principal from
cloud evidence and verify the VM account and ordinary workloads gained no disk authority.

M3 and M4 pass when the old configuration goldens and archive tests pass unchanged and the new tests
demonstrate typed provisioning and independent snapshot, restore and deletion. Exercise the same ID in
the two backends without cross-selection. Test an unready snapshot, swapped content, same-name new
source, source change during restore, wrong project, expired source, retained dependent, interrupted
prune and no-response create. No negative case may touch the source, fall back to an archive, weaken
retention or mark an unverified effect complete.

M5 requires the actual GCP round trip and a checked cleanup record. Record commit, context, versions,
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
observation. An unrecorded replacement requires reviewed recovery. A pending delete waits for the same
objects to disappear, and an unreadable provider stays unresolved.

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
from pure validation and reviewed mutation. Persist optional, versioned evidence compatibly with
pre-CSI journals. The controller owns dynamically generated PVs, disks, VolumeSnapshotContents and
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
