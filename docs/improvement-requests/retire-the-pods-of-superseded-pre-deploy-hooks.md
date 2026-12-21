---
type: Improvement Request
title: Retire the Pods of superseded pre-deploy hooks
description: Each release leaves its completed pre-deploy hook Job's Pod on the node, and that exited container keeps the old app image out of reach of every image prune; delete the Pods of superseded completed hooks while keeping the Jobs and their proofs.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-21T18:30:00Z"
requestId: IR-66
status: in-progress
targetPlan: mori://shinzui/nagare/plans/295-retire-the-pods-of-superseded-pre-deploy-hooks-after-a-converged-deploy
origin: mori://tan/tan-ng-labs
acceptanceCriteria:
  - id: AC-1
    statement: After an application deployment whose pre-deploy hook completes, the terminal Pods of that task's earlier completed hook Jobs are deleted, every one of those Jobs remains with condition Complete, and the newest completed hook Job keeps its Pod.
    verification: On a disposable context, deploy an app with a release-only hook at three tags, then list the hook Jobs and their Pods; all three Jobs are Complete and only the third has a Pod.
  - id: AC-2
    statement: A failed hook Job, and a hook Job that has not finished, keep their Pods.
    verification: An effect-interpreter test with a failed earlier attempt and an in-progress Job asserts no Pod deletion for either.
  - id: AC-3
    statement: Removing the Pods changes nothing in the accepted inventory, re-runs no hook, and makes the superseded images eligible for the reviewed image prune and nagarectl cleanup --images.
    verification: After AC-1, inventory status reports no drift for the hook scopes, a repeat app deploy plans zero operations, and an image prune review lists the first two tags' images.
---

# Improvement Request: retire the Pods of superseded pre-deploy hooks

**Created:** 2026-12-21, while freeing disk on the intranet in `mori://tan/tan-ng-labs` (v0.33.0).

## Why

`compileApplicationHooks` (`cli/nagarectl/src/Nagare/Inventory/Application/Tasks.hs`) gives each
tag its own hook Job, `nagare-task-<task>-hook-<12 hex>`, and keeps prior Jobs and completion
proofs in accepted history. Each Job is rendered from the task's CronJob with no
`ttlSecondsAfterFinished`, which is correct: a TTL would delete an inventory-owned Job. Its
succeeded Pod stays on the node, however, and that Pod's exited container references the app image
of that tag.

Both of Nagare's image prunes protect any image an exited container references.
`ImagePruneScript.hs` observes `k3s crictl ps -a`, and `nagarectl cleanup --images` relies on
`crictl rmi --prune`. Every past release image therefore stays on the boot disk indefinitely.

On the intranet on 2026-12-21 the root disk was 67% used (126G of 197G). The containerd image store
held 130 images. Of these, 51 (32.8G) were pinned only by the succeeded Pods of 53 completed hook
Jobs: 32 `kotei` tags, 10 `hanmoto`, 5 `mori-registry` and 4 `meibo`. A release adds roughly
another 0.9G for Kotei and 1.6G for Hanmoto.

The operator recovered the space by hand. Pre-deploy hook readiness is `jobCompleted`, the Job's
`Complete` condition (`KubernetesReadiness.hs`), and the Job controller creates no Pods for a
finished Job. On that basis the operator deleted only those Pods and kept the Jobs. Afterwards all 57
completed hook Jobs were still Complete and no replacement Pod appeared. Removing the 51 images then
freed 31G (root at 42%). That procedure rests on reading Nagare's source; it is not a supported
operation, and it has to be repeated as releases accumulate.

## Requested change

When an application deployment's hook completes and its proof is recorded, delete the terminal Pods
of that task's earlier hook Jobs that are Complete. Use a UID precondition against the Pod and check
its ownership against the exact Job UID. Keep the Job objects, their proofs and the newest completed
hook's Pod, so that the current release's migration log remains readable. Leave Pods of failed or
unfinished Jobs alone as evidence.

Check whether any other reader needs those Pods first. `DataFence/CompletedJob.hs`
(`requireTerminalPods`) tolerates an empty Pod list. Backup receipts are read from the upload
container's termination message, but that read applies to backup Jobs, not hook Jobs.

An alternative is to have the reviewed image prune treat an image referenced only by exited
containers of a completed Nagare-owned Job as unused and remove those containers. That approach
reaches the container runtime beneath kubelet, so the Pod deletion above is preferred.
