---
type: Guide
title: "Persistent storage"
description: "Declare, deploy, back up, restore, and operate persistent application volumes on Nagare."
docId: DOC-26
tags: [storage, volumes, backups, applications]
generated:
  by: human:nadeem
  at: 2026-09-12T21:26:55Z
---

# Persistent storage

> **Status:** 🟡 **Built and tested through render/unit coverage, with cloud GCS
> and local MinIO data-movement backends implemented.** The typed `volumes` model,
> renderer, deploy-time PVC provisioning, `nagarectl storage` commands, restore
> verb, and backup policy exist. Live cluster drills still depend on the target
> you are operating. The earlier direct local MinIO round-trip was verified;
> the reviewed `just local-smoke` cutover still needs native proof (see
> [Local development](local-development.md#run-the-local-smoke-test)).

This guide is for **app developers whose app needs to keep data across restarts**
— a SQLite database, uploaded files, a generated cache. By default a Nagare app
is stateless: its Knative Service runs a container whose filesystem is wiped on
every pod restart or scale-to-zero. Declare a **volume** in your typed config and
Nagare provisions a durable disk, mounts it into your container, lets you inspect
it from the CLI, and can back it up to GCS in cloud mode or MinIO in local mode.


## Concepts

- A **volume** is a durable disk attached to your app, declared as one entry in
  the new `volumes` list on your `Deployment`. It has a name, a size, a mount
  path, an access mode, a read-only flag, and a retention policy.
- A **PersistentVolumeClaim (PVC)** is the Kubernetes object that requests that
  disk. On this single-node k3s cluster a PVC is satisfied by the built-in
  **`local-path`** StorageClass, which carves a directory out of the host data
  disk at `/var/lib/nagare/local-path` and mounts it into your pod.
- A **mount path** is the in-container directory where the disk appears, e.g.
  `/data`. **Anything your app writes *inside* a mount path survives a restart;
  anything written elsewhere in the container filesystem is lost.**
- **ReadWriteOnce (RWO)** is the only access mode: "one node mounts this disk
  read-write." Nagare is intentionally single-node, so every volume is RWO.
- A **retention policy** says what happens to the disk when the app is *deleted*:
  `Retain` (keep the disk and its data — the default and safest) or `Delete`
  (destroy it). This is independent of object-store backups.

> **Durable volume vs container filesystem.** A file at `/data/app.db` (inside a
> volume mounted at `/data`) survives pod restarts, revision rolls, and
> scale-to-zero. A file at `/tmp/app.db` or `/app/app.db` (not under a mount
> path) is gone the moment the pod is replaced.

> **Running out of room.** Every volume shares the one host data disk at
> `/var/lib/nagare` (100 GiB by default), and a volume's declared `size` is not a
> hard quota on `local-path`. When that disk fills, the `DiskUsageHigh` alert
> fires. Find the consumer with `sudo du -sh /var/lib/nagare/*` on the host, then
> either free space or follow
> [Growing the data disk](resizing-the-vm.md#growing-the-data-disk). The disk can
> grow but never shrink.


## Declaring a volume in `Config.hs`

Attach a `1Gi` volume mounted at `/data` to a `webService` with the `attachVolume`
overlay from `Nagare.Dsl.Presets`:

```haskell
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Data.Bifunctor (first)
import Nagare.Dsl.Config (emitDeployment)
import Nagare.Dsl.Presets (attachVolume, webService)

deployment :: Either String Deployment
deployment =
  first show
    (webService "notes" "gcr.io/myproject/notes"
       >>= attachVolume "data" "1Gi" "/data")

main :: IO ()
main = case deployment of
  Left err -> ioError (userError err)
  Right dep -> emitDeployment dep
```

`attachVolume name size mountPath` validates each field through smart
constructors — a duplicate volume name, a relative or colliding mount path, or a
malformed size like `"1Gigs"` is rejected at config-load time with a precise
error — and defaults the new volume to `accessMode = ReadWriteOnce`,
`readOnly = False`, and `retention = Retain` (kept on app deletion, and included
in backups). The full field catalogue is in
[config reference → Volumes](config-reference.md#volumes).

> **Attaching a volume pins the app's scaling.** Any Service with at least one
> volume is rendered with `min-scale = 1`, `max-scale = 1`, and
> `rollout-duration = 0s` (verified by EP-33). A single-node `ReadWriteOnce`
> disk must not have two concurrent writers and the app should stay warm, so a
> volume-bearing app overrides whatever `scale` the config or a preset set. This
> is deliberate; plan capacity accordingly.

To opt a volume *out* of backups (throwaway data — a cache, scratch space), give
it `retention = Delete`. `attachVolume` only builds `Retain` volumes, so an
excluded volume is a record literal today:

```haskell
import Data.Bifunctor (first)
import Nagare.Dsl.Types

cacheVol :: Either String Volume
cacheVol = do
  vn <- first show (mkVolumeName "cache")
  sz <- first show (mkQuantity "1Gi")
  mp <- first show (mkMountPath "/cache")
  pure Volume
    { volName = vn, size = sz, mountPath = mp
    , accessMode = ReadWriteOnce, readOnly = False
    , retention = Delete           -- excluded from backups; warned at deploy
    }
```

then `pure base { volumes = [v] }`. `nagarectl deploy` prints a warning naming
every `Delete` volume so nothing is silently unprotected (see
[Backup ownership](#backup-ownership-and-the-deploy-time-warning)).


## Seeing the rendered storage offline

`nagarectl deploy --dry-run` renders the manifests from your typed config with no
cluster contact — the offline proof your storage is correct. Volumes print
**before** the Service (they are created first):

```bash
nagarectl deploy -f nagare/Config.hs --dry-run
```

```text
--- PersistentVolumeClaim manifest ---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nagare-vol-notes-data
  namespace: personal
  labels:
    nagare.dev/managed-by: nagarectl
    nagare.dev/app: notes
    nagare.dev/volume: data
spec:
  accessModes:
  - ReadWriteOnce
  storageClassName: local-path
  resources:
    requests:
      storage: 1Gi
--- Knative Service manifest ---
apiVersion: serving.knative.dev/v1
kind: Service
metadata:
  name: notes
  ...
spec:
  template:
    metadata:
      annotations:
        autoscaling.knative.dev/min-scale: '1'
        autoscaling.knative.dev/max-scale: '1'
        serving.knative.dev/rollout-duration: 0s
    spec:
      containers:
      - image: gcr.io/myproject/notes:...
        ...
        volumeMounts:
        - name: data
          mountPath: /data
          readOnly: false
      volumes:
      - name: data
        persistentVolumeClaim:
          claimName: nagare-vol-notes-data
```

On a real `nagarectl deploy`, the PVC is `kubectl apply`ed before the Service
(the `local-path` provisioner binds the disk only once the consuming pod
schedules — `WaitForFirstConsumer` — so the deploy applies PVC → Service → waits
Ready, then reports each volume's bound phase). Re-deploying **reuses** the PVC;
it never recreates or wipes the disk.


## Operating volumes: `nagarectl storage`

PVCs are discovered by the `nagare.dev/managed-by: nagarectl` label plus a
per-volume `nagare.dev/app`/`nagare.dev/volume` label, so the commands always
reflect what `nagarectl deploy` provisioned.

```bash
nagarectl storage list notes
```

```text
  VOLUME      PVC                       SIZE    STATUS    CLASS       CSI-SNAPSHOT  NODE-PATH
  data        nagare-vol-notes-data     1Gi     Bound     local-path  no            /var/lib/nagare/local-path/pvc-...
```

A volume declared in the config but not yet deployed shows `STATUS = MISSING` and
`NODE-PATH = -`. Inspect one volume's PVC in detail:

```bash
nagarectl storage inspect notes data
```

Snapshot a volume's contents to the active backup store (GCS in cloud mode,
MinIO in local mode; see next section):

```bash
nagarectl storage snapshot notes data --snapshot-id run-001 --save-plan ./volume-review
nagarectl inventory apply ./volume-review --yes
```

Snapshots default to `retain`. Add `--expires-at YYYY-MM-DDTHH:MM:SSZ` when
creating a snapshot that may later be pruned. After that time, an accepted
snapshot with no accepted restore or other dependent resource can be removed
through a separate review:

```bash
nagarectl storage prune-snapshot notes data run-001 --save-plan ./volume-prune-review
nagarectl inventory apply ./volume-prune-review --yes
```

The prune Job rechecks the completed snapshot receipt, current object and
receipt hashes, and exact provider versions before deleting. It cannot prune
a retained or unexpired snapshot. Partial deletion requires explicit recovery.


## Disk snapshots on Google Cloud

A cloud context can give a volume a Compute Engine persistent disk of its own and copy it with a disk
snapshot, which takes seconds whatever the volume holds. It is off by default. File archives stay the
default backend, and the only source for scheduled backups and for rebuilding a lost cluster.

**Turn it on.** The project's numeric number is needed for the driver's keyless Google identity:

```bash
nagarectl context create NAME --force --enable-csi-snapshots \
  --project-number "$(gcloud projects describe PROJECT --format='value(projectNumber)')" \
  --save-plan ./context-review
nagarectl context apply ./context-review --yes
nagarectl platform bootstrap plan --out ./stage-1      # repeat plan and apply until a plan is empty
nagarectl platform bootstrap apply ./stage-1 --yes
nagarectl storage csi-status
```

**Ask for a disk.** Use `attachGcePdVolume "uploads" "10Gi" "/uploads"` in place of `attachVolume`. The
size is whole GiB, at least 10. The volume must be new: a volume's class cannot change after its first
deploy, so an existing volume is moved by copying its files into a new one. Site previews cannot use it.

**Copy, restore and prune.** Each command saves a review for `nagarectl inventory apply`:

```bash
nagarectl storage snapshot APP VOLUME --backend csi --snapshot-id before-upgrade \
  --expires-at 2027-01-31T00:00:00Z --save-plan ./copy
nagarectl storage snapshots APP VOLUME --backend csi
nagarectl storage restore APP VOLUME before-upgrade --backend csi --restore-id check \
  --save-plan ./restore
nagarectl storage prune-snapshot APP VOLUME before-upgrade --backend csi --save-plan ./prune
```

A restore creates a separate claim, `nagare-csi-restore-APP-VOLUME-ID`, on a new disk and never touches
the live volume. A Job without network access or credentials checks that it mounts. To remove the
restore, retire its scope, then collect its Job, claim and policy in that order; the restore's scope is
in the `RESTORES` column of `storage snapshots`:

```bash
nagarectl inventory retire --scope SCOPE --out ./retire
nagarectl inventory collect --resource SCOPE/ID/verify --out ./job
nagarectl inventory collect --resource SCOPE/ID/scratch --out ./claim
nagarectl inventory collect --resource SCOPE/ID/policy --out ./policy
```

A copy without `--expires-at` is kept until you decide otherwise and cannot be pruned. Pruning is refused
before the expiry and while a restore still uses the copy. A pruned ID is never reused.

**Snapshot classes.** Nagare takes every copy with `nagare-pd-snapshot-retain`. Its deletion policy is
`Retain`, so Google's copy survives if someone deletes the snapshot or its namespace with `kubectl`; only
the prune above removes both. `csi-status` lists a copy left that way, which Nagare can no longer restore
or prune. A workload that takes its own `VolumeSnapshot` can name this class too, and must then delete
Google's copy itself. The other class, `nagare-pd-snapshot`, deletes Google's copy with the snapshot.
A context that had the driver before the second class was added gets it from its next `platform bootstrap`;
until then `csi-status` reports that class as absent and new copies are refused.

**Keep a copy for Kotei's Forge.** Forge restores build disks from a snapshot that you approved. Kotei
writes a receipt for the snapshot; the pin checks it against the evidence Nagare recorded, and applying
the review is your approval:

```bash
nagarectl storage pin-snapshot APP VOLUME SNAPSHOT_ID --receipt ./receipt.json --quantum 10Gi --save-plan ./pin
nagarectl storage unpin-snapshot APP VOLUME SNAPSHOT_ID --save-plan ./unpin
```

A pinned copy cannot be pruned, even after its expiry. Unpinning is refused while a claim, an unfinished
Forge request or a Google disk made from the copy exists, or while one of those lists cannot be read. A
snapshot has one approval for good: to approve a new receipt, take a new snapshot.

**Give Forge its namespace.** Forge uses a restored disk only after Nagare proves, from Google's records,
which snapshot it came from and that nothing else can use it. Name one namespace, and the Kubernetes
account Kotei runs as:

```bash
nagarectl context create NAME --force --forge-namespace forge --forge-account kotei/kotei --save-plan ./forge
nagarectl context apply ./forge --yes
nagarectl platform bootstrap --save-plan ./bootstrap
```

The next reviewed bootstrap creates the namespace with a quota (20 claims, 500 GiB of `nagare-pd`, 40
pods), a network policy that allows nothing by default, Kotei's rights in it, and the rules every claim
and pod there must pass. It also starts `forge-verifier` in `nagare-csi`, with a Google identity that can
only read disks and snapshots. `kubectl -n forge get volumeproofs.storage.kotei.dev` shows its proofs.
Each lasts five minutes, so if the verifier stops, Forge stops taking disks. A snapshot is restored
only in its own namespace, so deploy the workload that fills the source disk there too. It has no network
unless you allow it, and `storage restore` is refused there. The namespace and the
account cannot be changed or cleared once installed.

If the application's repository is gone, add `--namespace NS`; the commands then work from the accepted
inventory and need no config.

**A copy is crash-consistent.** It holds what had reached the disk, as after a sudden power loss. Data
an application has not flushed is missing. Stop writers first, or use an application's own backup, when
several files must agree.

**What it costs.** Google bills the whole provisioned size of every disk, including a scratch restore's,
and the stored bytes of every copy, until they are deleted. Both count against the project's disk and
snapshot quotas for the region. Copies are stored in the context's region only.

**What survives.** Copies are in the same project and region as the VM. They survive the loss of the VM
or its disks. Nagare cannot import them into a rebuilt cluster, and pruning needs the cluster that made
them, so keep the volume's archives.

**Turning it off.** `--disable-csi-snapshots` is refused while any such claim, volume or copy exists. The
driver stays installed, and `csi-status` then reads "disabled for new use". `nagarectl infra destroy` is
refused for the same reason.

| `csi-status` or an error says | Do this |
| --- | --- |
| `pending` | Run the remaining bootstrap stages. |
| Forge waits for a proof | Read `kubectl -n nagare-csi logs deploy/forge-verifier`. It names each proof it withheld and why. |
| `disk controller` not available | Read the `pd-controller` pods in `nagare-csi`. A Google permission error usually means the identity has not propagated; wait a few minutes. |
| `driver registration` missing | Read the `pd-node` pod in `nagare-csi` on the node. |
| "Not held by any live Kubernetes volume or snapshot" | A Google disk or copy has no owner in the cluster and is still billed. Check its ID in Google Cloud before you delete it. |
| "has no recorded disk" | The volume is not a `gce-pd` volume, or its application has never run. Deploy it, or use the archive backend. |
| "has no recorded incarnation" | The process that created the object was interrupted. Record it with a reviewed rebind (`nagarectl inventory adopt`), then retry. |


## Backup ownership and the deploy-time warning

Every app volume is, by an explicit policy, **either** included in the object-store
backup flow **or** explicitly excluded — and an excluded volume triggers a **warning at
deploy time**, so no volume is ever silently unprotected:

- `retention = Retain` (the default) ⇒ **backup-included**: a reviewed `nagarectl
  storage snapshot APP VOLUME --snapshot-id ID --save-plan DIR` Job tars the
  volume's contents to `manual-volumes/<namespace>/<app>/<volume>/<id>.tar.gz`
  in the active store. In cloud mode
  that is `gs://<backup-bucket>/...`; in local mode it is
  `s3://nagare-backups/...` on MinIO. The Job verifies stored bytes and a
  separate receipt. Expiring snapshots use the separate reviewed pruning action.
- `retention = Delete` ⇒ **backup-excluded**: `nagarectl deploy` prints, to
  stderr, `warning: volume '<vol>' on app '<app>' is NOT backed up (backup
  excluded in config)`.

Retention controls the *local disk* on app deletion; an object-store snapshot is a
*separate* durable copy. The two are independent.

> **Hot databases.** `nagarectl storage snapshot` copies files at the moment it
> runs; a snapshot of a *live, actively-written* SQLite database can capture a
> torn page. For a database that is written while serving, prefer the continuous
> **Litestream** pattern (see the SQLite example below) for consistent,
> point-in-time-recoverable replication. Uploaded files, generated assets, and a
> stopped app's database snapshot cleanly.


## Restoring

Restores are **scratch-first**: restore an accepted snapshot into a separate PVC,
compare its contents, then promote through an explicit procedure.
The full step-by-step is in
[Backups & disaster recovery](backups-and-disaster-recovery.md#app-volumes-backup-included-by-default-opt-out-explicitly)
and the [disaster-recovery runbook](../runbooks/disaster-recovery.md); save and
apply a review with `nagarectl storage restore APP VOLUME BACKUP_ID --restore-id ID
--save-plan DIR` and `nagarectl inventory apply DIR --yes`. Live PVC restore is
unavailable.

Live snapshot and scratch restore require an accepted PVC and saved reviews in
every context. `storage restore --dry-run` remains
available to inspect the rendered operation without changing the cluster.


## Two worked examples

- **[`cluster/examples/sqlite-pvc-litestream/`](../../cluster/examples/sqlite-pvc-litestream/)**
  — a SQLite database on a `1Gi` durable volume at `/data`, with a Litestream
  sidecar continuously replicating to GCS. The README deploys it, writes a row,
  rolls a revision, and shows the row survives (durable PVC) — *unlike* the older
  raw `cluster/examples/sqlite-litestream/`, which keeps the database on an
  ephemeral `emptyDir` and is applied with raw `kubectl`, not `nagarectl deploy`.

- **[`cluster/examples/uploads-volume/`](../../cluster/examples/uploads-volume/)**
  — a web app that stores uploads on a durable volume at `/uploads`. The README
  uploads a file, rolls the app, confirms it is still served, then runs
  `nagarectl storage snapshot` and walks a restore drill.

## Replacement-transfer boundary

Retained volumes are never assumed safe to copy while hot. A replacement transaction must inventory
every retained PVC and host path, rehearse an explicit adapter into independent candidate storage,
and capture quiesce and verification hooks. An unmatched path or a hot SQLite-style volume without
an application consistency contract blocks cutover. Finalize deletes only former-active disks
recorded by the transaction and never prunes ordinary backups.
