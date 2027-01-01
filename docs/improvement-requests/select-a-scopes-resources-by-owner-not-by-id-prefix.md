---
type: Improvement Request
title: Select a scope's resources by their owner, not by their ID prefix
description: inventory status --scope finds a scope's resources by comparing the start of each resource ID with the scope name, so an application whose resources kept their IDs through an ownership transfer reports no findings, and a deployer that waits for scoped readiness never confirms a healthy release. Select by the accepted owner instead.
generated:
  by: process:claude-code/claude-opus-5-6
  at: "2027-01-01T15:10:00Z"
requestId: IR-70
status: completed
targetPlan: mori://shinzui/nagare/plans/301-use-recorded-ownership-for-scoped-status-transaction-close-and-deployment-events
origin: mori://tan/tan-ng-labs/plans/47-auto-deploy-hanmoto-ui-to-labs-through-kotei
reviews:
  - kind: model
    reviewer: process:claude-code/claude-opus-5-6
    reviewed_at: "2027-01-01T15:10:00Z"
    document_timestamp: "2027-01-01T15:10:00Z"
    scope: content-and-metadata
    outcome: commented
    provider: anthropic
    model: claude-opus-5-6
    effort: unspecified
    context: >-
      Author review at Nagare 888f529f. The status failure is observed on the Labs intranet with
      nagarectl 0.37.0. The effects on inventory close and on deployment events are read from the
      source and were not reproduced.
acceptanceCriteria:
  - id: AC-1
    statement: inventory status --scope returns a finding for every managed resource the accepted scope owns, including resources whose IDs carry the scope they had before an ownership transfer.
    verification: A regression test accepts an application scope that owns a standalone:service-NAME/... resource and asserts the scoped report holds the same findings for that scope as the unscoped report. On the intranet, the scoped status of application:hanmoto-ui lists its three resources.
  - id: AC-2
    statement: A scoped status never includes a resource another scope owns, even when that resource's ID starts with the selected scope's name.
    verification: The same test selects the scope named in the transferred resource's ID prefix and gets no finding for it; if that scope is no longer accepted, the command refuses it as unknown_scope.
  - id: AC-3
    statement: Retained members, collection assessments, collected entries, DNS and CDN bindings in a scoped status follow the same ownership rule, or the documentation says which of them cannot.
    verification: Tests cover a retained member with a transferred ID. For each collection that records no owner, the code or the guide states how it is selected.
  - id: AC-4
    statement: Closing a transaction and recording deployment events treat a transferred resource as part of the scope that owns it.
    verification: A close test with a completed operation on a transferred ID keeps the desired revision instead of reverting the scope, and an event test shows that operation in the scope's readiness proof. If either is already safe, the request records the evidence.
---

# Improvement Request: select a scope's resources by their owner, not by their ID prefix

**Authored by:** a `claude-code` session implementing
`mori://tan/tan-ng-labs/plans/47-auto-deploy-hanmoto-ui-to-labs-through-kotei`
on the `tan-ng-labs` intranet, running Nagare v0.37.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2027-01-01.

## Why

`runInventoryStatus` in `cli/nagarectl/app/Nagare/Cli/Commands/Inventory/Status.hs` (line 150) decides what a
selected scope contains from the text of each resource ID:

```haskell
wanted resource =
  maybe True (== resource) selected
    && maybe True (\scope -> (Resource.scopeIdText scope <> "/") `T.isPrefixOf` Resource.resourceIdText resource) selectedScope
```

A resource keeps its ID when its ownership moves to another scope. hanmoto-ui moved from a standalone service to an
application in December 2026. Its three resources are owned by `application:hanmoto-ui`, but their IDs still start
with `standalone:service-hanmoto-ui/`. No prefix matches, so the scoped status is empty:

```text
$ nagarectl inventory status --contract 1 --scope application:hanmoto-ui
  observationComplete true, scope converged, findings []

$ nagarectl inventory status --contract 1      # findings whose scope is application:hanmoto-ui
  converged  ready    standalone:service-hanmoto-ui/hanmoto-ui.labs.topagentnetwork.net/domain-mapping
  converged  unknown  standalone:service-hanmoto-ui/hanmoto-ui/release-history
  converged  ready    standalone:service-hanmoto-ui/hanmoto-ui/service
```

On 2027-01-01 hanmoto-ui was the only one of the intranet's 665 scopes with this mismatch. Any application moved the
same way will have it. platform-hub's move is planned.

### What it breaks

Kotei's deployment runner waits for the scoped status to show the release converged with at least one ready resource
(`reviewedApplicationReady` in `mori://shinzui/kotei`, project path `kotei-core/src/Kotei/Deploy/Nagare.hs`). It
rightly refuses an empty report as proof of readiness. hanmoto-ui's first automatic release went live at 05:48 UTC and
was healthy, but the runner gave up at 05:50 with "readiness is unconfirmed". The request then kept its deployment
permit, so the next release had to wait for an operator. Every hanmoto-ui release will stop this way until this is
fixed.

The empty report is also misleading to people. It says the observation is complete and the scope has converged, and
nothing shows that its resources were left out.

### The same test elsewhere

Two other places match scopes by ID prefix. I read them but did not reproduce a failure:

- **`cli/nagarectl/src/Nagare/Inventory/Execute/Close.hs`, line 476.** `classesOf` collects a scope's operations
  through `ownedBy`. With only transferred IDs the list is empty, `all noEffect []` is true, and `disposition` chooses
  `RevertTo` even if the operations completed. Closing a stopped hanmoto-ui transaction could then record the previous
  revision while the cluster runs the new one. **Check this one first**, because it writes accepted state.
- **`cli/nagarectl/src/Nagare/Events/Deployment.hs`, line 123.** `readinessProof` would digest an empty list, so the
  event would carry a proof that covers none of the release's operations.

`hookScopeOf` in `cli/nagarectl/src/Nagare/Inventory/Application/Tasks.hs` (line 300) and `ownerPrefix` in
`cli/nagarectl/src/Nagare/Inventory/AppDatabaseEvidence.hs` (line 106) use the same comparison and deserve a look.

## Requested change

Select by the accepted owner. The composed inventory already knows each resource's scope, and
`inventoryStatusReport` in `cli/nagarectl/src/Nagare/Contract/Project.hs` already filters findings by `findingOwner`,
so the contract document needs no change. Retained findings carry `retainedScope`. Collected entries may have only an
ID, so they may need their own rule.

Filtering only the findings is not enough. `wanted` also chooses which resources are observed, so an unselected
resource would still have no observed health.

One shared helper that answers "which resources does this scope own" would serve the status, close and event code and
stop the comparison from returning.

Changing the resource IDs of transferred applications is not requested. They identify live objects and their history.

## Planning

[ExecPlan 301](../plans/301-use-recorded-ownership-for-scoped-status-transaction-close-and-deployment-events.md)
addresses transaction close and recovery first, followed by scoped status and deployment events.

## Evidence

Implemented on 2027-01-01 in `37ee4961`, `e31759ac` and `f463ceec`. Released in v0.37.1, which the intranet runs.

- **AC-1, AC-2.** The "scoped by owner" tests in `cli/nagarectl/test/InventoryStatusSpec.hs` compare each owner's
  scoped findings, health included, with the full status filtered by owner. They also record which resources are
  observed. The contract test in `cli/nagarectl/test/Nagare/Test/ContractCommands.hs` covers the document. A scope
  that is no longer accepted is still refused as `unknown_scope`. On the intranet,
  the "Kotei release pipeline for hanmoto-ui" session ran the scoped status at 19:47 UTC on 2027-01-01 with v0.37.0
  and with a local development build of this fix. v0.37.0 returned no findings. The fixed build returned the three
  resources, all converged, with the service and domain mapping ready and the release history's health unknown. With the
  released v0.37.1, the scoped status and the full status list the same three findings.
- **AC-3.** The same tests cover retained members, assessments and collected entries. Retained members and their DNS
  and CDN bindings are selected by `retainedOwner`, and collected entries by `tombstoneOwner`, so no collection lacks
  an owner.
- **AC-4.** Neither path was safe. The "transferred members" tests in `cli/nagarectl/test/InventoryCloseSpec.hs`
  reproduced the wrong revert, and those in `cli/nagarectl/test/EventsDeploymentSpec.hs` showed that no event was
  published at all. Both now use the owner in the review's declarations.

Three ID comparisons remain. A failed change is still labelled by the scope that created the resource
(`resourceOwner` in `cli/nagare-core/src/Nagare/Events/ChangeOutcome.hs`). `hookScopeOf` and `ownerPrefix` serve
other decisions, which ExecPlan 301 explains.

## Until then

An operator can confirm a stopped release from the unscoped status and resolve it in Kotei with
`kotei-workers deployments resolve`. The intranet's Kotei runner needs the Nagare release that carries this fix before
hanmoto-ui releases can finish unattended.
