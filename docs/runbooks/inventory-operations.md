# Operate and recover a reviewed inventory

This runbook covers an inventory-admitted context. Complete its operational
checks against the selected release candidate and an eligible disposable context;
have an independent reviewer execute the technical procedures and record F14–F18
verification before safe-use acceptance. The operator retains the final production
go/no-go decision. Bootstrap alone does not
establish that gate. Other supported implementation and release work continues
while that review is pending.

**Prerelease fixture disposition — 2026-10-02.** `f15-preview` and operator
`4c4b667e` are retired from acceptance under [the operator decision](https://github.com/shinzui/nagare/blob/0c00498fcc3a332b724c0d0bb767d86c37ce21be/docs/audits/mp23-prerelease-fixture-disposition.md).
Do not use that context for production, resume its old transaction, wait for its
cascade exception, or keep its binary installed as a completion prerequisite.
The recorded private roots and failed review remain diagnostic evidence.
Installed `8a820ce8` has the latest bounded native controller proof in
`ep150-preview`; this does not establish full release acceptance. Select the
actual candidate and verify its version, context, payload and history bindings
before native work.

## Select the private context

Use the installed candidate and the context's private configuration, state and
cache roots. Set `CONTEXT`, `PROJECT`, `GCLOUD_CONFIGURATION` and `OPERATOR_ROOT`
to the selected eligible fixture and its actual private root. Prefer the existing
`ep150-preview` fixture where its accepted inputs fit the assertion; confirm its
current state rather than reusing a historical head value.

```bash
export XDG_CONFIG_HOME="$OPERATOR_ROOT/config"
export XDG_STATE_HOME="$OPERATOR_ROOT/state"
export XDG_CACHE_HOME="$OPERATOR_ROOT/cache"
export CLOUDSDK_ACTIVE_CONFIG_NAME="$GCLOUD_CONFIGURATION"
export CLOUDSDK_CORE_PROJECT="$PROJECT"
export KUBECONFIG="$XDG_CONFIG_HOME/nagare/kubeconfigs/$CONTEXT.yaml"
nagarectl --context "$CONTEXT" context guard
nagarectl --context "$CONTEXT" inventory store status --json
```

The selected context, project and store binding must agree. With `NAGARE_TRACE=1`, any
inventory command prints its store operation counts and times on stderr when it ends. Keep the context's
mode-0600 kubeconfig private. A fresh workstation without that credential uses
`nagarectl --context "$CONTEXT" kubeconfig recover`; recovery checks the accepted
host and content rather than admitting new infrastructure. Supply the context
profile and the exact declared `hosts/$CONTEXT/host.nix`, `flake.nix` and
`flake.lock` inputs in the new config root; retain their accepted bytes. These
inputs describe the host and are separate from the private kubeconfig. Recovery
refuses an active transaction/claim/fence/migration and incomplete or changed
host inputs before materializing credentials. The installed `71288437` fresh-root
run recovered a mode-0600 kubeconfig in 10.347 seconds, reached the same Ready
node and left generation 479/sequence 458 unchanged. Do not copy a migration
marker or edit shared history to make discovery succeed. Use the actual NixOS/k3s
host; this runbook never selects a GKE cluster.

Before an expensive native command, bind the CLI to the context's accepted
payload workspace and the selected candidate's exact revision. Use
`scripts/inventory-candidate-preflight.sh` with the reviewed workspace digest,
payload identity and expected idle head generation/digest. Derive these from the
selected context's accepted evidence, not from the retired F15 example or a
changing source checkout. An unresolved active transaction requires that
context's supported recovery; do not overwrite expected values merely to pass
preflight. The retired F15 context is excluded from this workflow.

The preflight does not replace saved-review, operation-count, native-identity or
neighbor-revision checks before apply. It is a read-only check, not authority to
reuse another fixture's review.

## Apply a saved review

Save the command's `--save-plan` review or a platform bootstrap `plan --out` review
in a new directory. Planning does not authorize unrelated effects. Inspect its
public operations, target binding, barriers and revision changes:

```bash
jq '{context, payloadIdentity, baseRevisions, desiredRevisions, barriers,
     operations: [.operations[] | {operation, summary}]}' "$REVIEW/review.json"
nagarectl --context "$CONTEXT" inventory apply "$REVIEW" --yes
nagarectl --context "$CONTEXT" inventory store status --json
nagarectl --context "$CONTEXT" inventory explain "$RESOURCE_ID" --json
```

Apply must use the saved review and its private native members. Refuse changed
physical identities, stale scope revisions, unexpected replacements/deletions or
missing evidence. Keep the review, journal and any failed Job after a failure.
A lost response may follow a successful provider write; making a replacement
review is not recovery.

## Resume the original transaction

Take the transaction ID from the command output or active shared-store status.
For an issued review it is `tx-` followed by that review's SHA-256, as recorded in
`review.sha256`. Use the original context and transaction:

```bash
nagarectl --context "$CONTEXT" inventory resume "$TRANSACTION" --yes
nagarectl --context "$CONTEXT" inventory store status --json
```

The driver observes uncertain operations and skips proved completed effects.
It checks each operation when its dependencies permit execution. An unresolved
effect or terminal failure stops with its original evidence available. Repeating
resume cannot turn an unknown result into permission for a blind retry.

## Take over after an operator crash

A crashed operator machine holds its executor claim until another operator takes
over explicitly. The claim does not expire simply because time passes. First
establish that the original executor has stopped, including its local child
processes, and inspect the shared transaction and claim. A provider Job may still
be running; resume observes that original Job rather than creating another one.
Do not take over while the original operator is still executing.

```bash
nagarectl --context "$CONTEXT" inventory store status --json
nagarectl --context "$CONTEXT" inventory resume "$TRANSACTION" --yes --take-over
```

Takeover retains the original review and operation IDs. It does not grant new
resource ownership or replace an active data fence. A foreign claim without
explicit takeover must refuse. Never remove a claim file or rewrite the head.

## Resolve an operation with adapter proof

When ordinary resume cannot prove a result, choose the supported recovery action
for that operation. A version-1 decision binds `transaction`, `operation`, `review`
and `action`. The review field is the exact saved review digest. Actions such as
`accept-adapter-proof` and `retry-after-adapter-proof` still require the adapter's
fresh identity-bound proof; a decision file cannot assert completion by itself.

```bash
nagarectl --context "$CONTEXT" inventory recover "$TRANSACTION" \
  --operation "$OPERATION" --decision "$PRIVATE_DECISION"
nagarectl --context "$CONTEXT" inventory store status --json
nagarectl --context "$CONTEXT" inventory resume "$TRANSACTION" --yes
```

## Close a stopped transaction

When resume stops and cannot make progress, close the transaction
([ADR 26](../adr/0026-stopped-transactions-close-by-per-operation-proof.md)). The review is the
saved review's SHA-256, as in `review.sha256`:

```bash
nagarectl --context "$CONTEXT" inventory close "$TRANSACTION" --review "$REVIEW_SHA256"
nagarectl --context "$CONTEXT" inventory store status --json
```

Close classifies every operation of the review from its journal or from the adapter's fresh
settlement:
- completed, never started, refused with no effect, reverted, or no effect;
- landed, target gone, or terminal partial;
- partial: a Pulumi create the provider stopped partway. The stack export holds some of its
  members and proves the rest absent. A pending operation in the export leaves it unknown until
  `pulumi refresh` resolves it;
- unknown.

It refuses, and changes nothing, in these cases:
- Any operation is unknown. The error names each one and what would resolve it. Investigate;
  never edit an object by hand to make close pass.
- Resume could still progress: a pending operation passes a fresh preflight, or the adapter
  proves an uncertain one complete or safe to retry. Run `inventory resume` first.
- A data fence or a migration is active. Those keep their own recovery phases.
- A reviewed migration (`db rename`) fenced its source and has not finished (`migration-fenced`).
  Close writes nothing, so it cannot release the fence; use
  [abandon-migration](#abandon-a-migration-that-cannot-go-forward).

Otherwise close publishes one record and writes one head. The transaction ends, nothing is
converged, and no incarnation is bound. Scopes the review did not change are untouched. Each
changed scope gets one of two dispositions:
- **Reverted.** Nothing in it took effect, so its accepted revision returns to the review's base
  and the review's own retained additions are removed.
- **Kept.** Something in it completed, landed or partially ran. It keeps the review's desired
  revision; its objects stay owned and unconverged, and the next review plans from them. After a
  partial Pulumi create, that review verifies the members the stack holds and creates the rest.

A scope in which a reviewed migration did not complete every stage always reverts, even if some
of its stages completed, so a half-moved database is never accepted under its new name (F81).

The record also lists the creates that never started and were confirmed absent at close. A later
review of the same accepted scope may create them.

Typical stops:
- **Unready Service.** A created or updated Service that never becomes Ready (F16, F54), for
  example a crash-looping revision. It landed, so close keeps the scope. Fix the configuration and
  publish a new review; it updates the same Service in place.
- **Replaced Service.** The Service was deleted and recreated outside review after the update
  landed (F56). The target is gone and close keeps the scope; the next review plans from the
  replacement.
- **Refused preflight.** An object appeared at an address the review creates (F35), or another
  field manager took some of the object's fields after the review was planned (F37; a plan made
  while the writer already owned them is refused instead, see
  [Repair configuration drift](#repair-configuration-drift)). The operation is refused with no effect.
  If the conflicting object is legitimately someone else's, do not delete it to make progress.
- **Refused verification.** A verification stopped ambiguous because its target was replaced
  just after it ran (F57). Resume retries it, since a verification writes nothing; a refused retry
  is journalled with no effect, and close then accepts it.
- **Terminal Job.** A scratch restore or scheduled prune Job ended terminally. It is terminal
  partial and close keeps the scope. The partial scratch database or PVC remains for a separate
  reviewed recovery; the live source is not restored automatically.

### Attested close: when no adapter can prove an operation

Some one-shot operations cannot be observed after the fact. Examples are a CDN purge whose
acceptance receipt was lost, or a VM power change whose submit was lost or refused (E's U2). Close
refuses them as unknown, and the refusal names `inventory close --attest` as the resolution. Check
the provider yourself (its audit log, the VM's power state), then record what you found:

```json
{
  "version": 1,
  "operator": "you@example.com",
  "reason": "Cloudflare audit log shows purge request 4f2a accepted at 10:42",
  "evidence": [{ "note": "audit log export", "digest": "<sha256 of the export, optional>" }]
}
```

```bash
nagarectl --context "$CONTEXT" inventory close "$TRANSACTION" --review "$REVIEW_SHA256" \
  --attest "$PRIVATE_ATTESTATION"
```

An attested close is admissible only when unknown operations are the sole reason close refused.
Resume must still be stuck, and no fence or migration may be active. If every operation is proved,
it refuses (`attestation-unneeded`), because the proof decides each scope. It accepts nothing:
- every changed scope keeps the admitted desired revision;
- converged revisions, incarnations and retained entries are unchanged;
- no create is recorded as never-started.

So the next plan re-observes every member and binds nothing from this transaction. The close record
keeps the attestation. The file is strict: unknown fields, an empty operator or reason, and any
version other than 1 are refused. Never edit the store by hand instead.

Close is idempotent. If its head write did not land, run the same command again; it only
completes the release. A closed transaction is final: resume reports it closed, and `inventory
recover` refuses any other decision for it. Add `--take-over` only after establishing that the
original executor stopped.

Version-1 decision files naming `stop-incomplete-application`, `abandon-refused-operation`,
`abandon-partial-prune`, `abandon-partial-volume-restore` or `abandon-partial-database-restore`
are aliases of close. Their operation must belong to the transaction's review.

Before ADR 26 these exits behaved differently: an abandon returned the scope to its last
converged revision and dropped completed effects from ownership. Close keeps a scope in which
anything took effect, and reverts to the review's base rather than to the converged revision.

## Abandon a migration that cannot go forward

A reviewed `db rename` has no forward exit when its source was replaced outside review after
admission, or when the copy script refuses its source (an empty volume, for example). If its fence
stage ran, the old database's writer is scaled to zero and its backup schedule may be suspended.
Resume refuses each time, and close refuses with `migration-fenced`. End it with:

```bash
nagarectl --context "$CONTEXT" inventory abandon-migration "$TRANSACTION" --review "$REVIEW_SHA256"
nagarectl --context "$CONTEXT" inventory status --json
```

Abandon refuses (`migration-past-return`) once the rename's new writer may have started; after that
point only `inventory resume` goes on. Otherwise it:
- releases the writer fence and the backup-schedule suspension that this migration set. The patch
  is preconditioned on the reviewed incarnation's UID and resourceVersion. An object the migration
  never fenced, including a replacement made outside review, is left as it is;
- ends the transaction with close's record. The database's scope reverts to its old name and
  revision, and its incarnation records are unchanged;
- deletes nothing. Destination objects the rename created stay in the cluster, unaccepted.

It is re-enterable: after a failure, fix the cause and run the same command; a released fence is
not written again. If status then reports a replaced source, follow
[Replaced and unrecorded members](#replaced-and-unrecorded-members) before renaming again.

### Leftover destination objects block the next rename (D1, deferred)

After an abandoned or reverted rename, the destination objects its completed stages created remain
at the new name. The next `db rename` to that name refuses with "rename destination address is not
confirmed absent". The old database is accepted, running and backed up; only renaming it is
blocked. A reviewed cleanup is on the deferral ledger. Until then, remove the leftovers by exact UID:

1. List the objects at the new name that carry this context's stamp:
   `kubectl get statefulset,pvc,service,secret,serviceaccount,role,rolebinding,cronjob -n NAMESPACE -o json`,
   and keep those whose `nagare.dev/context-id` is the context and whose name is the rename's
   destination (`NEW`, `nagare-db-NEW`, `nagare-db-NEW-data`, `nagare-dbbackup-NEW`,
   `nagare-dbbackup-NEW-signing`).
2. Confirm that none is accepted: `inventory status --json` must not name them, and the database's
   accepted scope must be the old name.
3. Delete each with a UID precondition, so only the object you inspected goes. For the claim:

   ```bash
   echo '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"UID"}}' > precondition.json
   kubectl delete --raw /api/v1/namespaces/NAMESPACE/persistentvolumeclaims/nagare-db-NEW-data -f precondition.json
   ```

   The path follows each kind's API group (`/apis/apps/v1/.../statefulsets/NEW`,
   `/api/v1/.../secrets/nagare-db-NEW`, and so on). A destination volume holds at most a partial
   copy of the old data; the old volume is untouched.
4. Plan the rename again.

## Other recovery decisions

If recovery also needs takeover, add `--take-over` after establishing that the
original executor stopped. For an existing bootstrap private
image credential failure, `inventory registry-recovery-plan "$TRANSACTION"
--operation "$OPERATION" --out "$PRIVATE_DECISION"` prepares its bounded proof.
Apply that exact decision through `inventory recover`; do not patch a Secret,
ServiceAccount or host unit outside its accepted authority.

Private exports made with `inventory export --out "$PRIVATE_EXPORT"` contain
reviewed native material and may contain credentials. Keep them private. Generated
Kubernetes passwords, authentication keys and backup signing keys are absent from
their reviewed templates; preserve those live values separately in the encrypted
off-cluster recovery archive. Export is evidence preservation, not permission to
replace live shared history with an older copy. See the
[recovery-material requirement](../user/backups-and-disaster-recovery.md).

## Replaced and unrecorded members

Nagare records each Kubernetes member's *incarnation*: the UID the API server returned for the
reviewed write that created, adopted or updated it
([ADR 27](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md)).
`inventory status --json` reports two identity categories:
- **`replaced-incarnation`.** A different object answers at the member's address, for example
  after `kubectl replace --force` or a restore from a saved manifest. It may hold none of the
  accepted data.
- **`unrecorded`.** No incarnation is recorded, as in a store from before ADR 27, or a member whose
  create lost its response.

These operations refuse a replaced or unrecorded member, because they move or certify data:
- backups, snapshots and restores;
- scheduled-receipt listing and ingestion;
- data fences, which cover live restore and maintenance;
- rename sources;
- collections.

Ordinary updates of stateless members proceed.

There are two reviewed ways forward:
- **Retire it.** Retiring a replaced member retains its record, names the replacement, and
  converges. Retained history never names the replacement as the accepted object, so its data
  needs a separate reviewed recovery.
- **Rebind it.** When the live object is the one to keep, a rebind records it as the incarnation.
  It is an adoption input with `"rebind": true` and the live UID:

```json
{
  "version": 1,
  "candidate": "candidate",
  "binding": { "context": "...", "project": "..." },
  "resources": [
    {
      "resource": "standalone:pg/data/resource",
      "address": { "...": "the member's address" },
      "physicalIdentity": "<live UID from inventory status>",
      "rebind": true
    }
  ]
}
```

```bash
nagarectl --context "$CONTEXT" inventory adopt --input "$REBIND_INPUT" --out "$REVIEW"
nagarectl --context "$CONTEXT" inventory apply "$REVIEW" --yes
```

Saving the review prints what the rebind records and what it supersedes. The recovery points of a
superseded incarnation no longer describe the member's object. Admission refuses the rebind if the
live object changed after review. The member keeps its declaration; a rebind changes only the
record.

## Rebuilt members

After the cluster is lost, an accepted durable member whose object is confirmed
absent is refused at planning (`durable-resource-missing`). A reviewed **rebuild**
recreates it as a new incarnation ([ADR 27 amendment](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md));
the whole procedure is
[Rebuild the service after losing the VM](disaster-recovery.md#rebuild-the-service-after-losing-the-vm).
`inventory rebuild-decisions --out FILE` writes the input, and `inventory rebuild
--input FILE --out DIR` reviews it:

```json
{
  "version": 1,
  "binding": { "context": "...", "project": "..." },
  "rebuilds": [
    {
      "resource": "standalone:database-pg/pg/pvc",
      "address": { "...": "the member's accepted address" },
      "predecessor": "<the recorded incarnation's UID>",
      "recoveryPoint": {
        "kind": "scheduled",
        "receipt": "gs://BUCKET/databases/pg/JOB_UID.sql.gz.receipt.json",
        "receiptDigest": "<SHA-256 of the receipt bytes>"
      }
    },
    {
      "resource": "standalone:database-pg/pg/credential",
      "address": { "...": "..." },
      "predecessor": "<UID>",
      "fresh": true
    }
  ]
}
```

- `predecessor` is the member's recorded incarnation, and is omitted only when
  none was ever recorded.
- Each entry names exactly one source. A volume takes `recoveryPoint`, which needs
  a recorded predecessor, or `fresh` (it starts empty and none of its data is
  recovered). A generated Secret always takes `fresh`.
- `kind` is `scheduled` for a database volume's scheduled backup (verified with
  the escrowed key) and `volume-snapshot` for an application volume's accepted
  manual snapshot. `manual` is reserved for a database's manual backup; no
  restore command loads it yet.
- Admission refuses the review if a member reappeared after it was saved.
- The review that converges records the lineage in the journal. Only the named
  recovery point may then restore into the new incarnation, through `db
  restore-rebuilt` or `storage restore-rebuilt`; later recovery points of the
  predecessor need another decision.

### App databases on a rebuilt server

An app database (EP-202) lives inside its shared server, so it comes back after
the server, in three steps. Note each app database's newest backup ID first
(`gcloud storage ls -l gs://BUCKET/app-databases/NAMESPACE/NAME/`): once its schedule
is back, it also writes backups of the empty database.

1. Rebuild the server as above. `inventory rebuild-decisions` says which app
   databases are waiting for it. A logical server backup holds only its initial
   database, never the app databases or their users, so its volume may start
   fresh. A PostgreSQL server whose schedule takes chain points (`pgchain.tar`)
   holds every app database: restoring the server from its point brings them all
   back, and steps 2 and 3 are needed only for an app database you load alone.
2. Run `inventory rebuild-decisions` again. Their logical databases are now confirmed
   absent; start each one empty with
   `--fresh standalone:appdb-<name>/<name>/database-<db>` and review the rebuild. It
   recreates the users, the empty databases, their grants and the schedule.
3. Load each one's backup, and verify it first if you want to see its recovery point:

   ```bash
   nagarectl db app-database verify-escrowed-backup NAME --backup-id ID
   nagarectl db app-database restore-rebuilt NAME --backup-id ID --restore-id RID --save-plan DIR
   nagarectl inventory apply DIR --yes
   ```

   This needs the escrow from before the loss (`db app-database escrow-signing-key`),
   and refuses a server volume that no reviewed rebuild created. The Job refuses a
   database that already holds relations (PostgreSQL) or tables (ClickHouse), so
   deploy the app afterward. Then run `db app-database escrow-signing-key NAME` again,
   because the rebuilt schedule has a new key.

An app-owned app database (ADR 37) comes back the same way: step 2 recreates its owner, its
owning role and the empty database, and step 3's Job first recreates the roles and logins the app
created, with their passwords, memberships and settings and the database's grants, from the role
file in the backup, then loads the data. It refuses before any change if a role in the file already
exists on the server and is not the app's, so restore each app-owned database onto a server where
no other app has taken its role names.

To load one app database from its server's chain point instead, verify the point with
`db verify-escrowed-backup SERVER --backup-id JOB_UID` and pass the same ID to
`db app-database restore-rebuilt`. It reads the server's escrow (`db escrow-signing-key
SERVER`) when the app database's own escrow does not verify the run, or the one `--escrow`
names, and the Job loads only that app's database into its empty declared database.

`db app-database restore NAME --rebuilt` loads a run ingested before the loss
instead. Without `--rebuilt`, it restores into scratch names `<db>_restore_<RID>` beside
the live databases.

## A database volume claim deleted outside review (F77)

This is a documented limit of MP-23 ([F77](../audits/mp23-findings.md#f77)). Nagare has no reviewed
exit for it yet; the steps below are out of band except where they name `nagarectl`.

**Recognize it.** Someone or something deleted the PersistentVolumeClaim of a database (PostgreSQL,
Redis or ClickHouse) while its pod still mounts it. Kubernetes' `pvc-protection` finalizer holds the
claim in `Terminating` for as long as that pod runs, which can be indefinitely. Nagare reads a
terminating object as unavailable and waits for it to go, so every review that touches the database
refuses at planning:
- a deploy or update: `observation-unavailable`, naming the claim's resource ID;
- a retirement: `invalid-retirement`.

The refusal does not say why the observation is unavailable. Check the claim yourself:

```bash
kubectl get pvc "$CLAIM" -n "$NAMESPACE" \
  -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers} {.spec.volumeName}{"\n"}'
```

A timestamp, `["kubernetes.io/pvc-protection"]` and a volume name mean this case.

**What Kubernetes does next** ([RES-4](../research/kubernetes-api-semantics-for-inventory-proofs.md)
rule U6, experiment E16 in [the k8s semantics audit](../audits/k8s-semantics-2026-10-06/results.md#e16)):
- The running pod keeps the claim mounted and its data readable.
- No new pod can mount the claim. A backup Job that mounts it stays Pending with
  `persistentvolumeclaim "…" is being deleted`.
- When the pod ends for any reason, the claim goes within seconds. Reasons include a delete, a
  node restart, an eviction or a rollout. The StatefulSet's replacement pod then waits for a claim
  that no longer exists.
- With the default local-path `Delete` reclaim policy, the volume and its data go with the claim.
  With `Retain`, the volume stays `Released` and can be bound again.

So the data is one pod restart away from loss. Do the first two steps at once, before anything
else.

1. **Keep the volume.** Set its reclaim policy to `Retain`. This touches only the PersistentVolume,
   which Nagare does not manage.

   ```bash
   VOLUME=$(kubectl get pvc "$CLAIM" -n "$NAMESPACE" -o jsonpath='{.spec.volumeName}')
   kubectl patch pv "$VOLUME" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
   ```

2. **Save the claim's manifest**, which carries Nagare's ownership stamp, to a private location:

   ```bash
   kubectl get pvc "$CLAIM" -n "$NAMESPACE" -o json > "$PRIVATE/claim.json"
   ```

3. **Back up through the running pod.** Nagare cannot plan its reviewed backup now, and nothing can
   mount the claim beside the pod. Use the database's own dump tool inside the pod, or over the
   database's Service, and write the dump to private storage outside the cluster. For example, for
   PostgreSQL:

   ```bash
   kubectl exec -n "$NAMESPACE" "$POD" -- pg_dumpall -U postgres > "$PRIVATE/dump.sql"
   ```

   Check the dump before going on. E16 verified a file-level stream out of the running pod (`tar` over
   `kubectl exec`); the database-level commands follow each engine's own documentation.

4. **Let the claim go.** Delete the pod. Do not scale or edit the StatefulSet, which Nagare owns,
   and never remove the `pvc-protection` finalizer by hand.

   ```bash
   kubectl delete pod "$POD" -n "$NAMESPACE"
   kubectl get pv "$VOLUME" -o jsonpath='{.status.phase}{"\n"}'   # Released
   ```

5. **Close any stopped transaction on the database's scope** as in
   [Close a stopped transaction](#close-a-stopped-transaction). If close refuses only because an
   operation on the claim is unknown, check the claim yourself and use an
   [attested close](#attested-close-when-no-adapter-can-prove-an-operation) that records what you
   found. Planning now refuses `durable-resource-missing`. No review can re-create an accepted
   durable member, or retire one that is absent.

6. **Restore the claim.**
   - **The retained volume, with its original data (preferred).** Free the volume and recreate the
     claim from the saved manifest, pinned to the volume, as Nagare's field manager:

     ```bash
     kubectl patch pv "$VOLUME" --type=json -p '[{"op":"remove","path":"/spec/claimRef"}]'
     jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.deletionTimestamp,
             .metadata.deletionGracePeriodSeconds, .metadata.finalizers, .metadata.managedFields, .status)
         | .metadata.annotations |= with_entries(select(.key | (startswith("pv.kubernetes.io/") or startswith("volume.")) | not))' \
       "$PRIVATE/claim.json" | kubectl create --field-manager=nagare-inventory -f -
     ```

     The StatefulSet's waiting pod starts on the original data. E16 verified this sequence with plain
     kubectl.
   - **The volume is gone.** Recreate the claim the same way, but without `spec.volumeName` (add
     `| del(.spec.volumeName)` to the filter). The database starts empty. Restore the dump from step
     3 with the engine's own client.

7. **Rebind the claim in Nagare.** The new claim carries the member's stamp under a new UID, so
   `inventory status --json` reports the claim's resource as `replaced-incarnation`. When it is the
   object to keep, rebind it as in [Replaced and unrecorded members](#replaced-and-unrecorded-members).
   Reviews of the database plan normally again. Its earlier recovery points describe the superseded
   incarnation.

The Kubernetes steps (1, 2, 4 and 6) were verified on k3s v1.34.6 in E16. Steps 5 and 7 are the
documented close and rebind procedures. They have not been exercised end to end on this case
through `nagarectl`. A reviewed exit that plans the backup, the release of the claim and the rebind
is deferred to the next MasterPlan ([F77](../audits/mp23-findings.md#f77)).

## A database whose own template never becomes Ready (F78)

**Symptom.** Every review of a standalone database stops at its StatefulSet
(stopped as landed and not ready), and `inventory status` reports members
planned after it as missing, for example the backup account and its role
binding. The database's pod is stuck at a template that never becomes Ready.

**Why.** A transaction ends at its first stop. Until the StatefulSet's template
becomes Ready, its later operations never start, including those of members
that do not depend on it. This is a documented limit of this release, deferred
to the next MasterPlan ("let a transaction continue independent operations past
a stop"). No data is lost: the volume and its data are untouched.

**Exit.**
1. Close the stopped transaction ([Close a stopped transaction](#close-a-stopped-transaction)).
   The StatefulSet landed, so close keeps the scope.
2. Correct the database's spec and apply the reviewed update. The correction
   lands, but the stuck pod keeps the old revision.
3. Run `db restart` for the database and apply its review. It replaces the
   stuck pod through a reviewed, precondition-guarded delete, and the StatefulSet
   rolls to the corrected revision.
4. Once the StatefulSet is Ready, the next review of the database creates the
   missing members, and `inventory status` no longer reports them.

If the corrected pod does not become Ready either, close again, correct the
template again and repeat. While the pod is stuck at the current template,
`db restart` plans nothing and says to correct the spec first. The full
procedure, with its messages, is in [Managed databases: A database whose pod is
stuck](../user/managed-databases.md#a-database-whose-pod-is-stuck).

## Repair configuration drift

`inventory status --json` reports a changed accepted object as
`configuration-drift`, separate from `retained-orphan`, `unowned` and the other
categories. The repair is an ordinary reviewed replan of the owning scope, for
example the same `app deploy --save-plan` that created it. When Nagare's field
manager (`nagare-inventory`) still owns every non-status field, that update
restores the reviewed bytes.

An edit made with `kubectl edit`, `kubectl patch`, `kubectl annotate` or another
tool leaves that tool as the field manager of what it changed. Every plan that
would update such an object is then refused before a review exists:

```text
Kubernetes object has fields managed by another writer: <resource ID> (cronjob.batch/<name> in <namespace>): kubectl-patch owns spec.schedule. Replan with --take-over-fields (…) to take these fields back in a reviewed update, or declare the change (a context value or an overlay) so Nagare renders it
```

The refusal names each object, each writer and the fields it owns. Nothing is
written and no transaction is opened, so there is nothing to close. Decide per
edit:

- **Keep the edit.** Declare it (a context value or an overlay) so Nagare renders
  it, and plan again. Nagare never imports a hand edit as accepted state.
- **Take the fields back.** Plan again with the explicit opt-in. Four commands
  accept it: `platform transition plan`, `platform bootstrap plan`,
  `inventory plan` and `app deploy --save-plan`.

```bash
nagarectl --context "$CONTEXT" app deploy -f "$CONFIG" --save-plan "$REVIEW" \
  --take-over-fields  # plus the deploy's usual reviewed inputs
nagarectl --context "$CONTEXT" inventory apply "$REVIEW" --yes
```

Every other command that plans a Kubernetes update (database, task, worker,
site, broker, environment, restore, backup) refuses the same way and has no
opt-in: repair the object through the command that owns its scope's ordinary
replan, or one of the four above.

A release transition plans one stage at a time and the host stage comes first.
Before `platform transition plan` plans a stage that precedes the platform
stage, it prepares the platform stage against the cluster as it is and stops on
this refusal, so the host is not changed for a release that would stop at a
patched object. That preflight publishes and writes nothing. If the platform
stage cannot be prepared yet for any other reason, a `note:` line says the
check was skipped and the platform stage's own plan makes it.

Planning reads the object's managed fields and records the exact foreign entries
(manager, operation and fields, without timestamps) together with the object's
UID and resourceVersion. The review summary names the managers it will take over
from. Apply proceeds only while the object has the same UID and resourceVersion
and every live foreign entry is one of the recorded ones; a new manager, or the
same manager owning different fields, refuses before writing. The write is
Nagare's usual forced server-side apply of the reviewed object. Afterwards the
object must have no foreign owner of a non-status field left; if one remains (it
owns fields the declaration does not set), the operation stops ambiguous rather
than reporting success. A forced apply takes a field from another writer only when
it changes the field's value, so a field the other writer had already set to the
declared value stays owned by both. After the apply, Nagare therefore removes the
fields its own apply owns from each recorded writer's managed-field entry, with a
patch bound to the object's UID and resourceVersion that changes no field.
Objects without foreign managers plan exactly as before. A review saved by an
earlier release keeps its strict semantics: its apply still stops with
`KnownNoEffect "Kubernetes object has fields managed by another writer: …"`
before any write; close that transaction with `inventory close` (see above) and
plan again.

## Synchronize a newly protected backend

After applying a reviewed application that adds or removes a protected host,
review and apply `access portal sync`. The backend map and Shomei settings come
from all accepted contributions; synchronization rolls the accepted Shomei and
access-enforcer workloads after those maps. Both processes load their settings at
startup. The rollout preserves their images and names; it does not upgrade the
admitted platform payload.

```bash
nagarectl --context "$CONTEXT" access portal sync --save-plan "$SYNC_REVIEW"
nagarectl --context "$CONTEXT" inventory apply "$SYNC_REVIEW" --yes
```

Verify actual request behavior separately from DomainMapping readiness. A new
protected host must no longer return “no backend configured”; document requests
redirect to sign-in and API requests return 401. Browser authentication additionally
needs working HTTPS because its session cookies are Secure. The current fresh
fixture has no HTTPS listener, so browser sign-in is unaccepted even if the HTTP
route and En grant/revoke checks pass.

The bounded native access proof uses the stable endpoint
`http://127.0.0.1:19463`. Its fault-injection proxy has stopped; a direct local En
port-forward can expose that same endpoint for ordinary inspection. Reviewed
access no longer depends on that URL: it reaches the context's En through its own
port-forward (F97). Use the context's private read-write key
through environment input, never in command arguments or a saved review.

## Known cloud timings

These are observed installed-command times, not service-level promises. The
[retained interruption/second-root proof](https://github.com/shinzui/nagare/blob/0c00498fcc3a332b724c0d0bb767d86c37ce21be/docs/audits/mp23-archive/mp23-native-bootstrap-results-2026-09-30/cloud-interruption-and-second-root.json)
uses candidate `2101b834` on `ep150-preview`, preserving payload `6082dbd6`.

| Command or boundary | Observed time |
| --- | ---: |
| Fresh operator root reads shared head | 4.836 s |
| Recover its accepted private kubeconfig | 18.747 s |
| Refuse another active executor | 11.295 s |
| Explicit takeover and original backup resume | 23.858 s |
| Save the two-operation backup review | 24.804 s |

The historical `4c4b667e` run on now-retired `f15-preview` measured manual backup
planning at 20.019 seconds and apply at 79.941 seconds, isolated restore planning
at 20.992 seconds and apply at 36.096 seconds, foreign executor refusal at
14.090 seconds, and second-root explicit takeover/resume at 24.243 seconds.
The latter resumed the original third Job with its exact UID; no replacement Job
was created. These checks do not establish another engine or volume procedure.

The [fresh F15 stage report](https://github.com/shinzui/nagare/blob/0c00498fcc3a332b724c0d0bb767d86c37ce21be/docs/audits/mp23-archive/mp23-native-bootstrap-results-2026-09-30/f15-cloud-sequence-rehearsal.json)
separately records original-payload image publication (249.546 s), image binding
(37.798 s), VM creation (51.569 s), guarded host operations (86.780 s), and private
kubeconfig installation (13.778 s). Fresh cluster convergence passed in 1,284.026
seconds on `71288437`: 22 exact scopes converged with 31 Ready workloads and two
Succeeded migration Pods. The expired boot registry token returned 401, the timer
refreshed all three owned Secrets, and an authenticated native re-pull passed
without a k3s restart or cache eviction. These accepted checks are preserved across
the narrowly changed operator candidate. Check measured provider work and journal
progress before interpreting a long command as an operator crash.

## Supported recovery and remaining constraints

Scheduled backup keep-N/expiry retention is unenforced. Archives grow until a
supported separately reviewed disposal is applied; a receipt or expiry timestamp
does not prove deletion. Manual backup pruning and snapshot pruning bind exact
accepted receipts, object versions and dependencies. Retained data and unresolved
operations block disposal. Read the [backup procedures](../user/backups-and-disaster-recovery.md)
before selecting any archive for deletion.

MP-23 does not support an in-place platform-version upgrade after inventory
admission. Preserve the accepted payload during maintenance and recovery.
Database and volume restores use isolated destinations; they do not provide an
automatic application cutover or live overwrite. The PostgreSQL procedure creates a
new logical database within the accepted PostgreSQL instance/PVC; it does not
provision a separate instance or storage volume. The bounded fixture restore name
is `mp23-f15-pg-a_restore_mp23f15pgav1`, and the original database remains intact.
The installed receipt-only path now accepts a reviewed `verified-v1` manual
record with exact GCS object/receipt generations and hashes. Its producer Job
may be collected only in a separate UID-bound review. A new isolated restore
then rechecks the pinned stored bytes without reading the removed Job/Pod.
`mp23f15pgav3` returns the original backed-up row after primary Job collection.
Keep the accepted receipt record, original collection tombstone and both GCS
objects. Failed `mp23f15pgav2` never started PostgreSQL; its failed Job remains
preserved for separate reviewed recovery.

Scope retirement retains resources; collection is a separate reviewed command.
Release-history ConfigMaps keep their web dependency edges. A saved policy
review can change a legacy stateless history member to `DeleteWhenUnreferenced`;
retirement retains objects, and a separate history collection must precede
Service collection. Application B's exact history collection is accepted, and
its nine database members remain retained. The retired F15 Orphan review left a terminating Service because the Knative
webhook rejected orphaned Route/Configuration objects. Its record remains a
failure; current collection uses explicitly reviewed descendant authority below. Eligible completed Job
collection remains accepted and preserves source data.
New custom interactive mutating maintenance and generalized scheduled pruning remain unavailable. Existing
admitted historical operations retain their evidence-bound recovery paths.

Real low-risk workloads remain gated on fresh-context operational evidence,
installed reviewed access, exact rehearsal cleanup and independent F14–F18 runbook execution. Full release acceptance additionally requires the remaining native-system,
feature and immutable-evidence gates in [MasterPlan 23](../masterplans/23-make-managed-resources-first-class-through-typed-scoped-inventories.md).

## Reviewed controller collection

Explicit descendant authority for Knative Service collection has local interpreter,
public CLI and bounded native proof on installed `8a820ce8`. Independent F20
verification and native same-scope retained-data coverage remain. The option
cannot amend an already-issued Orphan review.

After normal dependency checks and retirement, prepare a separate review for one
eligible Service:

```bash
nagarectl --context "$CONTEXT" inventory collect --resource "$RESOURCE_ID" \
  --controller-descendants --out "$REVIEW"
```

Inspect its summary before applying through the normal saved-review procedure.
It authorizes Background GC of exclusive controller descendants, including later
children. A graph snapshot does not restrict Kubernetes GC to an atomic fixed UID
list; this assumes trusted controllers and namespace writers. Preparation requires
complete API discovery/list access and refuses unsupported or independently owned
children. Missing access or incomplete lists are errors, not evidence of absence.

Apply can remain unresolved after the parent disappears. Resume the original
transaction: completion also checks recorded descendants, observed new reachable
children and protected inventory identities. Do not issue a replacement review or
repeat DELETE to accelerate finalization. See the [proof and limitations](https://github.com/shinzui/nagare/blob/0c00498fcc3a332b724c0d0bb767d86c37ce21be/docs/audits/mp23-archive/mp23-reviewed-controller-collection-proof.md).

## Retired prerelease checkpoint — not a recovery task

The [fixture disposition](https://github.com/shinzui/nagare/blob/0c00498fcc3a332b724c0d0bb767d86c37ce21be/docs/audits/mp23-prerelease-fixture-disposition.md) records
F15 generation 752/sequence 673 and its unresolved transaction. Its exception
proposal is withdrawn from execution. No successful recovery, finalizer change,
history reset or physical teardown is claimed. EP-156 owns non-blocking scoped
teardown after checking actual ownership and preserving private diagnostics.
These resources do not have to be recovered to complete this runbook elsewhere.

Installed historical proof establishes application/configuration isolation,
HTTP access/grant/revoke recovery, shared-history resume/takeover and credential
recovery, verified GCS manual receipts and Job-free isolated PostgreSQL restore,
and completed-Job/history collection. The corrected candidate also has bounded
native controller collection and interruption/recovery proof. Reuse evidence
only where its candidate and input bindings remain applicable.

Finish candidate-bound retained-data collection coverage, protected HTTPS/browser
support disposition, and independent F14–F18 runbook execution. Remaining
engine/volume/CDN/command/native-system/release requirements remain. General live
overwrite/promotion, custom interactive mutating maintenance, generalized
scheduled pruning and admitted-context platform upgrades stay deferred.
Safe-use acceptance is pending; remaining implementation continues through
steps 5–6 without waiting for recovery of the retired fixture.


## Staged cloud teardown acceptance

Use a new disposable current-payload perimeter for this proof. Preserve the accepted host/application
fixtures and their retained diagnostic transactions. Save and apply `infra destroy --save-plan DIR`
stages separately: policy verification, retained retirement, then exact leaf collection. Record
accepted revisions and native IDs before each stage. Policy and retirement must send no native
mutation. Each collection must contain exactly one selected delete and an immutable saved Pulumi
plan; all other native registrations, retained dependencies, durable disks, backup/image buckets,
credentials, IAM, foundation, provider and stack authority remain unchanged. Repeat until no eligible
leaf remains, then verify the reported retained set rather than asserting total deletion.

Test old-payload refusal, unresolved/protected VM refusal, an active or retained dependency refusal,
and component omission with an unselected child. Simulate acknowledgement loss after one exact
collection, then resume the original review: prove absence with no second delete. Repeating an
already completed review must preserve later state. Later collection plans must omit earlier tombstones
without recreating them. Candidate-bound independent native acceptance is required before marking
this command's coverage complete.
