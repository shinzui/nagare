---
id: 295
slug: retire-the-pods-of-superseded-pre-deploy-hooks-after-a-converged-deploy
title: "Retire the Pods of superseded pre-deploy hooks after a converged deploy"
kind: exec-plan
created_at: 2026-12-21T20:02:18Z
intention: "intention_01mad355vqex1ard1s4x0gkamf"
provenance:
  created_by:
    model: "claude-opus-5-6"
    harness: "claude-code"
    at: 2026-12-21T20:02:18Z
---

# Retire the Pods of superseded pre-deploy hooks after a converged deploy

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

Each application release runs its pre-deploy hook (a database migration, usually) as its own
Kubernetes Job. The Job's finished Pod stays on the node, and its exited container keeps that
release's image out of reach of both image prunes, so the boot disk fills with old images. On the
intranet on 2026-12-21, 51 images (32.8G) were held only this way.

After this change, a deploy that converges deletes the finished Pods of the same task's earlier
completed hook Jobs. The Jobs, their completion proofs and the newest completed hook's Pod (the
current migration log) stay. Pods of failed or unfinished Jobs stay as evidence. The operator sees
`superseded hook Pods: deleted N` on stderr, and the next image prune can take the old images.
Origin: [IR-66](../improvement-requests/retire-the-pods-of-superseded-pre-deploy-hooks.md).


## Progress

- [x] M1 (2026-12-21): A converged `app deploy`, `inventory apply` or `inventory resume` that changed a
  hook scope deletes the superseded Pods. The seven `superseded hook Pods` tests assert the exact
  DELETE requests (IR-66 AC-2 and the selection half of AC-1), and a model-world test reads the Jobs
  from real accepted history around a failed, closed attempt.
- [x] M2 (2026-12-21): Confirmed against a k3s v1.34.6 API server and Job controller, control plane only
  (Pod phases were set through the status subresource; no container ran). Of five Jobs, only the first
  two completed ones lost their Pods. The newest completed, the failed and the unfinished Job kept
  theirs, all three completed Jobs stayed Complete, no Pod was recreated, and a second run deleted
  nothing.
- [ ] M3: IR-66 AC-1 and AC-3 through the CLI on a bootstrapped disposable context: three tags deployed,
  no drift, a repeat deploy plans zero operations, and an image prune review lists the first two
  tags' images. Not run: the only running local cluster is the operator's, its Docker VM has no inotify
  capacity for a second full node, and the prune review needs a cloud host.


## Surprises & Discoveries

(None yet.)


## Decision Log

- Decision: The deletion is a step after convergence, not a planned operation. Rationale: Pods are not
  inventory members, so a planned operation would add a reviewed effect, a proof and a recovery path
  for something that holds no state. A step that could not finish is repeated by the next deploy.
  Date: 2026-12-21.
- Decision: The step reports on stderr and never fails the command. Rationale: the release has already
  converged, and under `--contract 1` stdout holds only the outcome document. Date: 2026-12-21.
- Decision: A delegated CI deployer's role is not widened. Its Kubernetes role cannot list or delete
  Pods ([ADR 35](../adr/0035-a-delegated-deployer-is-trusted-and-repository-content-is-not.md)), and
  RBAC could not limit the grant to hook Pods, so it would reach database Pods in the same namespace.
  Its deploys report the refusal, and the next deploy by the operator retires the Pods. Date:
  2026-12-21.


## Outcomes & Retrospective

(To be filled at completion.)


## Context and Orientation

`compileApplicationHooks` in `cli/nagarectl/src/Nagare/Inventory/Application/Tasks.hs` gives each
hook run its own inventory scope, `standalone:app-hook-<hash>`, with one Job named
`nagare-task-<task>-hook-<12 hex>` and one completion operation. The scope records the task's name in
its `task` override. A scope is the unit the inventory accepts; it is converged once its operations
are proved. Earlier hook scopes stay in accepted history.

A hook Job is ready when its `Complete` condition is true
(`cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesReadiness.hs`), and the Job controller creates
no Pod for a finished Job, so its Pods can go. The other reader of completed Jobs' Pods,
`cli/nagarectl/src/Nagare/Inventory/DataFence/CompletedJob.hs`, accepts an empty list.

Relevant decisions: [ADR 27](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md)
(an object is the accepted one only when its UID equals the recorded one) and
[ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md) (interpreter
tests find defects; native runs confirm).


## Plan of Work

`cli/nagarectl/src/Nagare/Inventory/HookPods.hs` selects and deletes. `acceptedHookJobs` reads the
accepted history: for each task that ran a hook in the changed scopes, its converged hook Jobs with
their recorded UIDs. `retireSupersededHookPods` reads those Jobs live, keeps the ones that carry the
recorded UID and are Complete, and takes every one that completed before the task's newest. It then
deletes each finished Pod controlled by such a Job's UID, with the Pod's UID as a precondition.

`cli/nagarectl/app/Nagare/Cli/Inventory/HookPods.hs` runs that for a converged command. It is called
from `runAppDeployPlan` (`Nagare/Cli/Commands/Application.hs`) and from `runInventoryApply` and
`runInventoryResume` (`Nagare/Cli/Inventory/Workflow.hs`).


## Concrete Steps

From `cli/nagarectl`:

```bash
cabal build -j nagarectl-test exe:nagarectl
cabal test nagarectl-test --test-option=-p --test-option='/superseded hook Pods/'
```

From the repository root, before each commit:

```bash
just gate-commit
```


## Validation and Acceptance

The interpreter tests assert the exact DELETE requests: earlier completed Jobs lose their Pods, and
failed, unfinished, replaced and newest Jobs keep theirs. On a disposable context, deploy an app with a
release-only hook at three tags, then:

```bash
kubectl -n personal get jobs,pods -l batch.kubernetes.io/job-name
nagarectl --context NAME inventory status
nagarectl --context NAME cleanup --images --id after-hooks --save-plan prune-review
```

All three Jobs are Complete, only the third has a Pod, and status reports no drift. The image prune
review runs on a cloud host only.


## Idempotence and Recovery

Every deploy recomputes the selection from accepted history and the live cluster, so a missed or
interrupted run is repeated by the next one. A Pod already gone is not listed. The first deploy of each
application after an upgrade clears its whole backlog.


## Interfaces and Dependencies

```haskell
acceptedHookJobs :: InventoryHistory -> Set ScopeId -> [[HookJob]]
retireSupersededHookPods :: KubernetesRuntimeConfig -> [[HookJob]] -> IO RetiredPods
```

No new package dependency, stored format or permission.
