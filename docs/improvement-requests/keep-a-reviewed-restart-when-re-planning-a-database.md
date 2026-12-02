---
type: Improvement Request
title: Keep a reviewed restart when re-planning a database
description: Carry a database's accepted restart stamp into a later db create re-plan, so a review that changes only the backup schedule does not propose a pod template change that restarts the database.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-02T10:38:06Z"
requestId: IR-61
status: proposed
origin: mori://tan/tan-ng-labs
reviews:
  - kind: model
    reviewer: process:claude-code/claude-opus-5-5
    reviewed_at: "2026-12-02T10:38:06Z"
    document_timestamp: "2026-12-02T10:38:06Z"
    scope: content-and-metadata
    outcome: commented
    provider: anthropic
    model: claude-opus-5-5
    effort: unspecified
    context: >-
      Author review at Nagare 128ba540 against compileStatefulSetRestartScope and
      compileStandaloneDatabase in Nagare.Inventory.DataService. Evidence is the live labs-clickhouse
      StatefulSet, whose pod template carries nagare.dev/restartedAt from a reviewed restart on
      2026-10-20, compared with the renderer's output, which carries only nagare.dev/config-digest.
      A db create re-plan was not saved, so the proposed StatefulSet update is inferred from the code
      and that comparison, not observed in a plan.
acceptanceCriteria:
  - id: AC-1
    statement: After a reviewed restart, a `db create … --save-plan` that changes nothing else proposes no StatefulSet change.
    verification: On a disposable context, create a database, apply a reviewed restart, then save `db create` for the same declaration. The plan should list no change to the StatefulSet.
  - id: AC-2
    statement: A re-plan that changes only the backup schedule updates only the backup CronJob, and the database pod keeps running.
    verification: After a reviewed restart, change the backup schedule through `db create … --save-plan` and apply it. The pod's start time should not change.
  - id: AC-3
    statement: A re-plan that really changes the pod template still carries the accepted restart stamp, so the restart history is not lost.
    verification: After a reviewed restart, change the database's version or resources through a re-plan and confirm the new pod template still has `nagare.dev/restartedAt` and the scope still has `operational.restart.<name>`.
---

# Improvement Request: keep a reviewed restart when re-planning a database

**Authored by:** a `claude-code` session fixing `nagarectl server status` on the `tan-ng-labs`
intranet, running Nagare v0.32.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-02.

## Why

On 2026-12-02 the `labs-clickhouse` backup CronJob had to be re-reviewed onto its derived schedule
offset. The usual path, `db create clickhouse labs-clickhouse … --save-plan`, would also change the
ClickHouse StatefulSet, and applying it would restart the database.

A reviewed restart (`compileStatefulSetRestartScope` in
`cli/nagarectl/src/Nagare/Inventory/DataService.hs`) does two things. It stamps
`nagare.dev/restartedAt` into the StatefulSet's pod template, and it records
`operational.restart.<name>` in the scope's overrides. `labs-clickhouse` was restarted this way on
2026-10-20, and its live pod template carries:

```json
{
  "nagare.dev/config-digest": "eea29667…",
  "nagare.dev/restartedAt": "2026-10-20T19:51:24.159801Z"
}
```

`compileStandaloneDatabase` renders the database again from its declaration
(`compileDatabaseForBackend`) and builds a fresh scope. It neither reads the accepted restart
override nor writes the annotation back. The rendered pod template carries only
`nagare.dev/config-digest`, so the re-plan differs from the accepted StatefulSet, and applying it
rolls the pod.

On Labs the operator avoided this with `db disable-backup-prune labs-clickhouse --save-plan`. That
compiles a change to the backup CronJob only, so it moved the schedule without touching the
StatefulSet. That is a workaround that only works when the CronJob is the only thing to change.
Any later declaration change to a database that was once restarted will also restart it.

## Requested change

- When a database is compiled over an accepted scope, carry `operational.restart.<name>` and the
  pod template's `nagare.dev/restartedAt` forward from accepted inventory, the same way the
  restart itself preserves everything else.
- Treat the restart stamp as operational state outside the declaration's desired spec, so it never
  shows up as a difference in a plan.
- Check whether app restarts (`app restart`) have the same gap when an app is re-planned.

## Related

- Labs evidence is in `mori://tan/tan-ng-labs`, project-relative `docs/runbooks/operations.md`,
  section "Backups and restore" (artifact URI pending).
