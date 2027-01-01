---
id: 301
slug: use-recorded-ownership-for-scoped-status-transaction-close-and-deployment-events
title: "Use recorded ownership for scoped status, transaction close and deployment events"
kind: exec-plan
created_at: 2027-01-01T15:44:06Z
intention: "intention_01mb8yxtp6e1zrtew7fa6mff6c"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2027-01-01T15:44:06Z
  reviews:
    - model: "claude-fable-5-2"
      harness: "claude-code"
      at: 2027-01-01T16:03:08Z
      verdict: "changes-requested"
      note: "Claims match the tree at ab9d7f8e; M1 could refuse a close with no other exit and the ownership lookup left operations on non-managed declarations unowned"
  revisions:
    - model: "claude-fable-5-2"
      harness: "claude-code"
      at: 2027-01-01T16:04:01Z
      mode: "update"
      note: "Close decides an ownership move as one unit instead of refusing; ownership lookup covers every declaration; mutation base pinned"
    - model: "claude-opus-5-6"
      harness: "claude-code"
      at: 2027-01-01T16:37:32Z
      mode: "implement"
      note: "Milestones 1 to 3 implemented; the intranet confirmation is open"
---

# Use recorded ownership for scoped status, transaction close and deployment events

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

An operator checking `application:hanmoto-ui` should see the service, domain mapping and
release history that the application owns. A deployer can then confirm a healthy release.
The same ownership information must protect the accepted revision when closing a stopped
transaction and identify which completed operations prove a deployment ready.

This addresses [IR-70](../improvement-requests/select-a-scopes-resources-by-owner-not-by-id-prefix.md).
Keep every existing resource ID, live object and historical record intact.


## Progress

- [x] M1 (AC-4). Closing a stopped update keeps the application revision when a transferred member took effect. A stopped ownership move always closes, with exactly one owner. The next plan uses absence evidence only for the exact owner and revision that earned it. 2027-01-01, `37ee4961`: 21 close tests pass. Before the change, 6 of the first 7 transferred-member cases failed.
- [x] M2 (AC-1 through AC-3). Scoped status matches full status filtered by owner, including retained and collected history. The former owner sees none of the transferred members. 2027-01-01, `f463ceec`: 7 "scoped by owner" tests pass, and 3 of them fail when accepted resources are selected by prefix again.
- [x] M3 (AC-4). A converged release publishes one application deployment event whose readiness digest covers the completed operations on its resources, including transferred IDs. 2027-01-01, `e31759ac`: the `Events` groups pass. Before the change, 3 transferred-member cases published no event.
- [ ] Field confirmation (AC-1). Scoped and full status of `application:hanmoto-ui` agree on the Labs intranet. Partly done 2027-01-01: another session ran a development build of the fix read-only against Labs, and the scoped status returned the three expected findings where v0.37.0 returned none (IR-70 has the details). Remaining: compare it with the full status, using the released binary.


## Surprises & Discoveries

The event can disappear before proof construction. `convergedSourceFacts` parses the minting
scope to look up the release log. When the former scope is gone, the desired log is absent
and `deployments` produces no candidate. M3 therefore tests the actual feed.

The close record has a second consumer. `loadUnstartedApplicationCreates` repeats the prefix
test when a later plan needs proof that a create never started. M1 covers both ends.

A close that kept a retired scope wrote a head nothing could read. The close left the scope's
converged revision behind, and the head parser rejects one that is not accepted once no
transaction is active: `converged scopes must also be accepted when no transaction is active`.
Deciding a transfer as one unit makes this easy to reach, so M1 also drops that revision.


## Decision Log

2027-01-01. Resolve ownership at the revision relevant to each decision. Use accepted declarations
for live status, the review's desired declarations for operations and the recorded historical
owner for retained or deleted incarnations. The same ID can have different owners over time.
Keep these lookups in memory and preserve the public contract and stored formats.

2027-01-01. Start with close because it changes accepted state. Limit this change to IR-70's
status, close and deployment paths. Preserve the separate decisions about which stopped
deploy a new deploy may close, which database sessions drained and how failed changes are
labelled. The scope review below explains those boundaries.

2027-01-01. Decide a stopped ownership move as one unit, and never refuse a readable review.
Scopes joined by a member whose owner differs between the review's base and desired revisions
share one disposition. Counting the move's verification against both scopes is not enough:
when it never ran and only one side had an effect of its own, the two still split. Refusing
such a close would leave no exit. Resume cannot advance, an attestation is refused once every
operation is proved, and the transaction blocks every later plan on the context, which is
what ADR 26 exists to prevent. Close refuses only when ownership evidence is missing or corrupt.


## Outcomes & Retrospective

Close, scoped status and deployment events now find a resource's scope from recorded ownership,
and no ID, stored format or contract changed. At `f463ceec` the fast gate is green and all 27
mutation records the change touches still fail their tests. A development build returned the
three expected findings on the intranet. Confirming that against the full status with the released
binary remains. So do the three ID comparisons this plan left alone,
of which the failed-change label is the one an operator can see. The close rules, including the
converged revision of a scope kept retired, moved to ADR 26.


## Context and Orientation

A scope is one owner's declaration of its resources. The inventory store's head records the
accepted revision of each scope and, separately, the last revision proved to have converged.
Admission accepts the desired revisions before the operations finish. Closing a stopped
transaction decides which changed scopes keep those revisions. It never proves convergence.
A retained member is a resource that left the desired inventory while its live object, its
incarnation, was kept. The head records who owned it then (`retainedOwner`).

In `cli/nagare-dsl/src/Nagare/Resource/Types.hs`, `mintResourceId` embeds the creating scope
in a stable ID. In `cli/nagarectl/src/Nagare/Inventory/Plan/Lifecycle.hs`, `ApproveTransfer`
allows an unchanged Kubernetes or Helm resource to move between two selected scopes.
`cli/nagarectl/src/Nagare/Inventory/Plan/Changes.hs` plans a verification under the same ID.
The `owner` of the resulting managed declaration answers who owns it now.

At `82f8ba11`, evaluating the predicates from `runInventoryStatus` and `closeRecordFor`
with GHC on IR-70's three IDs gave these match counts. The former owner's count is for the
predicate alone. The command first refuses a scope absent from accepted history.

```text
status wanted    unscoped 3    application 0    former standalone 3
close ownedBy                  application 0    former standalone 3
```

The existing scoped test in `cli/nagarectl/test/Nagare/Test/ContractCommands.hs` passes
already constructed findings to `inventoryStatusReport`. The projection in
`cli/nagarectl/src/Nagare/Contract/Project.hs` correctly checks `findingOwner`, but it cannot
restore observations removed before that point. The reported Labs incident is recorded in
`mori://tan/tan-ng-labs/plans/47-auto-deploy-hanmoto-ui-to-labs-through-kotei`. The deployer's
`reviewedApplicationReady` requires nonempty converged findings and at least one ready member
(`mori://shinzui/kotei`, project path `kotei-core/src/Kotei/Deploy/Nagare.hs`, file URI pending).
The predicate experiment did not run a live close, deploy or cloud query.

[ADR 22](../adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md)
requires one lifecycle owner and reuse of the history loaded for a particular head.
[ADR 26](../adr/0026-stopped-transactions-close-by-per-operation-proof.md) bases close on
proof for each operation and preserves unchanged scopes.
[ADR 39](../adr/0039-lifecycle-sources-are-committed-by-the-converged-release.md) commits
event facts with the head change that establishes convergence.
[ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md)
puts failure cases in local tests with simulated providers.
[ADR 16](../adr/0016-adopt-haskell-jitsurei-for-production-haskell.md) governs Haskell style,
including the package Prelude, strict fields and generic-lens labels.

Two other comparisons mentioned in IR-70 serve different decisions.
`hookScopeOf` in `cli/nagarectl/src/Nagare/Inventory/Application/Tasks.hs` infers an
application relationship from an ordering dependency on a hook Job. A moved dependency
can fool this test. Changing it would change automatic recovery authority in
`cli/nagarectl/app/Nagare/Cli/Application/Inputs.hs`. `ownerPrefix` in
`cli/nagarectl/src/Nagare/Inventory/AppDatabaseEvidence.hs` selects historical database
session proofs. The supported transfer check excludes the app database executor.
Neither supplies IR-70's three paths. Likewise `resourceOwner` in
`cli/nagare-core/src/Nagare/Events/ChangeOutcome.hs` labels a failed operation separately
from a converged deployment. It still parses the ID, so a failed change of
`application:hanmoto-ui` is published under `standalone:service-hanmoto-ui`. That stays
open after this plan.


## Plan of Work

### M1. Keep the right revision on close

Start with `keepsCompletedEffects` in `cli/nagarectl/test/InventoryCloseSpec.hs`.
Create a scope whose members all have IDs minted under a standalone service. Reuse the
ownership change in `cli/nagarectl/test/InventoryTransactionSpec.hs` or seed its accepted
result. In a **later** application revision, complete a write on one such member and stop
a dependent operation with a known refusal. Make resume unable to advance. Exercise
`closeTransaction` and read back the head. Before the fix, `classesOf` is empty and
`all noEffect []` selects `RevertTo`. Require `KeepDesired`, the desired accepted revision,
the old converged revision and an inactive transaction. Keep a separate no-effect case
that reverts to the review base.

Build the ownership lookup described under Interfaces and Dependencies. In
`cli/nagarectl/src/Nagare/Inventory/Execute/Close.hs`, supply it to `closeRecordFor` from
the published review used by both `closeTransactionWith` and `closeRolledBack`.
Group each classified operation once per distinct affected owner across all
`plannedResources`. Use that grouping for `classesOf` and `migrationIncomplete`.
For `closedRetainedRemoved`, use `retentionOwner` and `migrationProofOwner` on the
corresponding proofs. Remove only additions of reverting scopes. Preserve existing rules
for genuine zero-operation changes, unknown effects, incomplete migrations, attestation
and replay of an already journalled close. An attested close keeps every scope and uses
no ownership, so a failed lookup must not block it.

Distinguish a stopped transfer itself from an update after transfer. Compare base and
desired ownership for members of changed scopes using the review's exact base revisions.
When ownership moves in this review, deciding each scope alone can restore the old owner
while keeping the new one, or lose both. Join the scopes on either side of each moved
member into one unit and evaluate the existing rule once over the unit's operations. The
unit reverts when none took effect or one of its migrations is incomplete. Otherwise every
scope in it keeps its desired revision. A scope with no moved member is a unit of one, so
its result does not change. Test a two-scope transfer whose verification never started
while a create in the new owner completed and a dependent update was refused: both keep.
Test the same transfer with no effect at all: both revert. Recompose each resulting head
to prove the member has exactly one owner. Once the transfer has converged, only the new
owner participates in later updates to this resource. Amend ADR 26 in the same change:
decision 2 reads an operation's scope from the review's declarations and decides an
ownership move as one unit.

In `cli/nagare-core/src/Nagare/Inventory/Plan/History.hs` pass the loaded
`InventoryHistory` into `loadUnstartedApplicationCreates` from both planning and
`retentionCoverage` in `cli/nagarectl/src/Nagare/Inventory/Execute/Admission.hs`.
Match each `closedNeverStarted` ID to its composed accepted owner. Require a selected
owner and a present accepted revision equal to that owner's `closedDesired` revision.
Keep the idle, incomplete and final-journal-event guards. Exercise a follow-up plan
with a confirmed absent, never-started create alongside a completed write, then show
that selecting the old owner or changing the revision cannot reuse the proof.


### M2. Select resources before observing them

In `cli/nagarectl/src/Nagare/Inventory/Status.hs` expose a pure selection function over
the composed inventory, history, optional exact resource ID and optional accepted scope.
Have `runInventoryStatus` in `cli/nagarectl/app/Nagare/Cli/Commands/Inventory/Status.hs`
use its result for both the observation inputs and the output lists. Delete `wanted` rather
than repair it, so the compiler names each of its ten uses. No test reaches this command's
wiring. Keep the full inventory available for dependency, consumer and provider lookups.
Take managed owners directly
from composed declarations, including resources created by combining contributions from
several scopes. For external declarations and observed children use their containing scope,
as the dependency trace already does. Preserve unscoped reads and the exact-ID path for
`inventory explain`. Keep the existing accepted-scope check before observing anything.

Use the selected managed IDs for native loading, provider requests, health reads, active
DNS and Cloudflare bindings and drift findings. Filter retained members separately by
`retainedOwner` from `historyRetained`. Use those IDs for historical CDN bindings from
`cli/nagarectl/app/Nagare/Cli/Inventory/CdnHistory.hs`, retained observations, findings
and collection assessments. An assessment is a read-only evaluation of whether a retained
object could be deleted. It carries only the ID, so join it to retained membership after
computing consumers across the whole inventory. A collected entry is a deletion record.
Use `tombstoneOwner` from `cli/nagare-core/src/Nagare/Inventory/Store/Manifest.hs`.
Keep these sets separate even when an ID occurs in multiple histories. Compute missing
providers and completeness from the selected findings.

In `cli/nagarectl/test/InventoryStatusSpec.hs` build the three transferred members and a
second accepted scope that still owns a different member. Give the simulated observer
only the production selection and record the IDs it receives. Compare the resulting
findings with the unscoped ones filtered by owner, including health. Make an unrelated
provider unavailable, then a selected one, and check that only the latter makes scoped
observation incomplete. Add retained, assessment, tombstone and active and historical
DNS/CDN cases with misleading prefixes. Verify that an outside consumer still blocks
collection. Use the same selection before contract projection in the contract commands
test. Explain the difference between the ID's minting scope and the owner in
`docs/user/resource-inventory.md`.


### M3. Publish the right release and its completion proofs

Extend `cli/nagarectl/test/EventsDeploymentSpec.hs` first. Its `member` fixture normally
mints every ID under its owner. Allow a different minting scope for both workload and
release history while keeping the real owner on the declaration. Run two releases
through `withWorld`, `deploy` and `published`. Before the fix the log lookup can miss
both deployments. Require one event per changed release, with the application subject,
correct previous release and original resource ID. Repeat the same release and expect
no additional event.

In `cli/nagarectl/src/Nagare/Inventory/Execute/Sources.hs` replace `ownerOf` in
`convergedSourceFacts` with the reviewed lookup from M1. Build ownership for **every**
operated resource before filtering for the members whose object bytes producers want.
Use the desired owner for the current log. For previous bytes use the matching member
at the prior converged revision, including its previous owner when this review moves it.
For an ownership-only transfer with unchanged current release, assert no new deployment.
Keep native object reads restricted to requested members. If a required scope or object
cannot be read, return the existing source construction error so release stays resumable.

Pass the ownership map in `SourceInput` to `readinessProof` in
`cli/nagarectl/src/Nagare/Events/Deployment.hs`. Include a completed operation once
when any of its resources belongs to the event's scope. Preserve transaction matching,
sorting by operation ID, canonical encoding and digest calculation. In the feed test
independently construct the expected digest from the known operation IDs and journal
completion proofs. Compare both the event payload and its readiness evidence. Include a
workload outside the release-log selection, a multi-member operation and another
scope's operation. Changing the application's proof must change the digest. Changing
only the unrelated proof must leave it unchanged.


## Concrete Steps

Run from the repository root in the development shell (`nix develop` if needed).
The base for the mutation check is `ab9d7f8e`, the commit that added this plan. Only
documentation changed between it and the first code commit. First run the relevant
regressions against unchanged production code and observe the failures described above.
Repeat after each milestone. Keep the new tests in the named groups.

```bash
(
  cd cli/nagarectl
  pattern='/close by per-operation proof/ || /inventory status/ || /a scoped status report/ || /Events.Deployment/ || /Helm scope transfer/'
  NAGARE_SUITE_SHARDS=1 cabal test nagarectl-test --test-show-details=direct --test-option=-p --test-option="$pattern"
  cabal build exe:nagarectl
)
```

The existing local test executable passed all 40 selected cases during planning.
After implementation expect those and the new regressions to pass, and the executable
to build. The executable build checks the private CLI wiring outside the test library.
Before each Haskell commit run the following from the root. It must pass style,
the affected builds and the selected tests.

```bash
just gate-commit
```

When preparing an authorized landing, use that base for the whole change. The check
selects the patches in `cli/nagarectl/test/mutations/` that touch a file this work
edits. At the base, 27 do: eleven in `Execute/Close.hs`, seven in `Inventory/Status.hs`,
five in `Execute/Admission.hs`, two in `Events/Deployment.hs` and one each in
`Plan/History.hs` and `Execute/Abandon.hs`. These deliberately introduce old defects. Each
selected defect must still fail its test. If a patch no longer applies, preserve
its original defect when updating its context. Stop on a surviving defect or
a refused gate. Start the fast gate on a clean tree and land only the gated commit.

```bash
just mutation-check HEAD ab9d7f8e
git status --short
just gate-fast HEAD
just land HEAD
```


## Validation and Acceptance

M1 passes when the read-back head and next plan prove both sides of AC-4's close
decision. Also check a reverted retention with a transferred ID, a migration that
did not finish, an operation spanning owners and re-entry after a failed head write.
An unreadable owner must never become an empty list of effects. No arrangement of proved
operations may leave a stopped transfer that close refuses.

M2 passes when the selected IDs, observed health and returned findings agree for
both owners. The former scope, if still accepted, sees only its own remaining members.
If retired, it yields `unknown_scope` and exit 2. Check retained and collected entries
in `--json`. Contract 1 reports managed findings only. M3 passes when the real feed
shows the expected release and exact nonempty proof, including a stopped run that
announces nothing until it resumes and converges once.

For IR-70's read-only field confirmation use the fixed binary only when the active,
guarded context is already the intended Labs intranet and the operator has access.
Run from the repository root. Do not switch targets, start a deployment or close a
real transaction for this test. Record the field result separately if the context
is unavailable during development.

```bash
nagarectl inventory status --contract 1 --scope application:hanmoto-ui
nagarectl inventory status --contract 1 | jq '[.findings[] | select(.scope == "application:hanmoto-ui")]'
```

With the reported release unchanged, expect one converged scope, complete observation,
no active transaction and the same three findings in both views. The service and
domain mapping are ready. Release history can have unknown health. All three IDs
still begin with `standalone:service-hanmoto-ui/`. If the application has changed,
compare the two views at the same revision and retain the original three-member
fixture as the regression. Record the evidence against AC-1 through AC-4 in IR-70
when resolving it, and note there that failed changes are still labelled by the ID's
minting scope. Shipping the fix and settling a pending external deployment
are separate operator actions.


## Idempotence and Recovery

The tests use disposable stores and simulated providers. Rerun with fresh fixtures.
No migration, rewrite of old events or repair of previously closed transactions is
part of this work. If ownership evidence is absent or corrupt, fail before committing
a close or convergence and preserve the active transaction. The same command succeeds
once the evidence can be read. A readable review always receives a disposition. A retry
after a committed close must load the immutable close record and finish its head
write without recomputing ownership from a newer head. Stop and report any real
guard refusal.


## Interfaces and Dependencies

Add a small pure module `cli/nagare-core/src/Nagare/Inventory/Ownership.hs` and expose
it in `cli/nagare-core/nagare-core.cabal`. Build a checked ownership map over every
composed declaration: a managed one by its `owner`, an external one or an observed child
by each scope that declares it, the rule M2 uses. A declared operation may affect a
declaration that is not managed. The `operation-reference` check in
`cli/nagare-dsl/src/Nagare/Resource/Inventory.hs` requires only that it is declared. A map
of managed members alone would leave such an operation without an owner and refuse its
close and its convergence. Expose a lookup for the distinct owners of a planned
operation's nonempty list of IDs.
Use the historical proof for a collection (`reviewCollections`) and the migration
source proof for migration stages. Keep historical and desired lookups distinct.
Every ID in a verified review then resolves, so treat two managed owners or an
unresolved ID as corrupt evidence and refuse.
Use `composedDeclarations` from `cli/nagare-dsl/src/Nagare/Resource/Inventory.hs`
and propagate composition errors. For the accepted head, `historyComposition` in
`cli/nagare-core/src/Nagare/Inventory/Plan/Types.hs` already does. `historyDeclarations`
beside it discards those errors.

A review document stores scope revisions. Its published bundle contains the
corresponding desired bytes keyed by digest. Decode each once with `decodeScopeMember`
in `cli/nagare-core/src/Nagare/Inventory/ScopeMember.hs`, which checks the digest and
scope identity. Carry the already loaded desired scope members through the in-memory
`ReviewedPlan` in `cli/nagare-core/src/Nagare/Inventory/Plan/Types.hs`. Carry them as
the bytes the bundle already holds and decode where ownership is read, at close and at
convergence. The verification functions run on every apply and resume, and the Labs
intranet has 665 scopes, so decoding there would repeat the history load's work for
each command. This cost was not measured. Update both
verification functions in `cli/nagarectl/src/Nagare/Inventory/Plan/Validation.hs`,
the constructor in `cli/nagarectl/src/Nagare/Inventory/Execute/Abandon.hs` and exports
in `cli/nagarectl/src/Nagare/Inventory/Plan.hs`. Reuse unchanged revisions. Load
different base or previous revisions by their recorded digest only where needed.

Add the internal ownership field to `SourceInput` in
`cli/nagare-core/src/Nagare/Events/Source/Facts.hs`. Its `members` field is a subset
and cannot establish ownership for every completion. Update fixture constructors in
`cli/nagarectl/test/EventsBackupSpec.hs`, `cli/nagarectl/test/EventsChangeSpec.hs`
and `cli/nagarectl/test/EventsSourceSpec.hs`. No new package, provider API, wire field
or contract version is required.
