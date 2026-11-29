---
id: 24
slug: operate-nagare-as-a-team-run-workplace-intranet-paas
title: "Operate Nagare as a team-run workplace intranet PaaS"
kind: master-plan
created_at: 2026-09-28T14:26:34Z
intention: "intention_01m3m6hh7temkvtd7cgzkb3r15"
provenance:
  created_by:
    model: "claude-opus-5-5"
    harness: "claude-code"
    at: 2026-09-28T14:26:34Z
  revisions:
    - model: "gpt-6-astra"
      harness: "codex-cli"
      at: 2026-09-28T15:02:11Z
      mode: "update"
      note: "Constrain tool evaluation to retained journal/state and current engines; add bounded Velero backup assessment without selecting a tool"
    - model: "gpt-6-astra"
      harness: "codex-cli"
      at: 2026-09-28T18:26:14Z
      mode: "update"
      note: "Prioritize K8up backup evaluation and assess the operator concern about Velero project direction"
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-10-10T02:46:57Z
      mode: "update"
      note: "Add EP-183 for the v0.4.0 intranet gaps; EP-172 is the work-data upgrade path"
    - model: "claude-opus-5-5"
      harness: "claude-code"
      at: 2026-11-07T18:57:26Z
      mode: "update"
      note: "Record the permissions path for MP-24 streams 1-3 and the design rules MP-33 follows"
---

# Operate Nagare as a team-run workplace intranet PaaS

This MasterPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.

Full plan before trimming: [24-operate-nagare-as-a-team-run-workplace-intranet-paas.md](https://github.com/shinzui/nagare/blob/0c00498fcc3a332b724c0d0bb767d86c37ce21be/docs/masterplans/24-operate-nagare-as-a-team-run-workplace-intranet-paas.md). This copy keeps the purpose, progress, discoveries, decisions and outcomes.

## Vision & Scope

**Operator constraints, 2026-09-28.** Keep Nagare's typed scopes and cross-tool journal/state, including the filesystem/GCS protocol. Do not evaluate replacing them as the default recommendation. No Flux, no implicit substitute GitOps platform, and no additional messaging engines. Prioritize current database backup/recovery and Kubernetes/volume backup fit; future database engines inform extension cost but are not implementations required here. K8up/restic is the primary volume/application-backup evaluation candidate; Velero is a secondary desk comparison because the operator is concerned about its project direction. CloudNativePG/Barman remains the separate PostgreSQL comparison. Evaluate governance, maintenance continuity, release/support policy, roadmap/deprecations, and exit cost alongside recovery behavior. This prioritization selects no dependency and does not establish that either project is safer. The separately authorized MP-23 scope reduction is recorded in that plan; this evaluation neither blocks its release nor silently reopens its deferred features.

Nagare began as a cheap, single-node personal PaaS: one GCP Compute Engine VM running NixOS and
k3s, with applications deployed as Knative Services through the `nagarectl` CLI. As of 2026-09-28
the operator also intends to run Nagare as a PaaS for an intranet at work. A workplace deployment
is run by more than one person, holds data that is not the operator's alone, and must be
maintainable and auditable by colleagues. Nagare was designed around one operator, and several of
its mechanisms assume that.

After this initiative, a small team can operate one Nagare installation for a workplace intranet.
Several operators can run changes without silently overriding one another; a change can require
approval from a named reviewer; operators can be granted and revoked access to the installation's
deployment material; an installation that holds work data has a reviewed way to move to a new
platform version; and the availability the platform promises (single node or otherwise) is an
explicit, documented decision with stated recovery objectives. Each of these capabilities is
delivered within the retained typed-inventory and cross-tool journal/state boundary, using
established tools where a subsequent evidence-backed adoption decision justifies them.

The initiative deliberately starts with evaluation rather than implementation. The first-pass
research record [RES-3](../research/managed-resource-inventory-scope-and-tooling-overlap.md)
found that much of MasterPlan 23's managed-resource work appears to overlap established tools
(including Kubernetes apply and database/volume backup tools), but that no candidate had
prototype evidence. Its broad overlap list is preliminary research, not a selection list. The
operator has confirmed that the pros and cons of these tools have not yet been investigated in
depth. Choosing how to build the team capabilities before
that evaluation would repeat the mistake RES-3 describes.

In scope: capturing the team's operating requirements; deciding the availability model; a bounded,
prototype-backed evaluation of tooling beneath Nagare's retained ownership/journal boundary; and,
after that evaluation, ExecPlans for multi-operator writer exclusion, named-reviewer approval, team
access to deployment material, and an upgrade path for contexts that hold work data.

Out of scope: editing [MasterPlan 23](23-make-managed-resources-first-class-through-typed-scoped-inventories.md)
or its children. This initiative produces evidence and a recommendation; any change to MasterPlan
23's scope is the operator's decision and is recorded in MasterPlan 23's own Decision Log. Also out
of scope: GKE (MasterPlan 23's operator boundary applies here too), mutating any cloud context
during evaluation, and multi-node or managed-database high availability unless EP-162's
availability decision explicitly requires it.

## Decomposition Strategy

The initiative is split by what must be known before anything can be built. Two child plans exist
now; the implementation streams are named below but deliberately not yet written, because their
design depends on the evaluation's outcome.

[EP-162](https://github.com/shinzui/nagare/blob/940c1481caa27e7b267f070b623201c5da31e64f/docs/plans/162-define-team-operating-requirements-and-decide-availability-for-the-intranet-paas.md)
captures what the workplace actually needs (how many operators, which roles, approval, audit,
access revocation, data classification, recovery objectives, and network placement) and records
the availability decision. It produces the criteria that the evaluation scores against.

[EP-163](https://github.com/shinzui/nagare/blob/940c1481caa27e7b267f070b623201c5da31e64f/docs/plans/163-evaluate-established-tooling-against-nagare-s-managed-resource-layers.md)
performs the evaluation RES-3 did not: desk research against current releases, bounded prototypes
on an isolated local k3d cluster, measured footprints, and a scored comparison per layer. It ends
with a research record superseding RES-3 and a recommendation the operator can accept or reject.

After EP-163's recommendation is decided, this MasterPlan is updated (Mode: update) to add
ExecPlans for these planned streams, each shaped by the chosen tooling:

1. Multi-operator writer exclusion. Today EP-151's GCS inventory store allows one writer, has no
   lease or liveness detection, and needs an explicit operator takeover; Pulumi's own GCS backend
   has separate locking. The stream evaluates improvements to that retained coordination contract and its interaction
   with native tool locks; it does not replace Nagare's journal or conflate native backend state
   with cross-tool execution history.
2. Named-reviewer approval. Today a saved review is published by the operator who runs it. The
   stream binds approval of a change to named reviewers through the reviewed-intent boundary;
   using pull requests for approval would not itself require a GitOps reconciler.
3. Team access to deployment material. [ADR 13](../adr/0013-operator-deployment-material-lives-in-a-private-repository-with-remote-state.md)
   places each installation's contexts, host flakes, sops secrets, and recipients in one
   operator's private repository. The stream defines how a team shares, rotates, and revokes that
   access.
4. Upgrade path for contexts holding work data. Since 2026-10-09 this is MasterPlan 26's EP-172
   (the reviewed release transition, ADR 6 amendment); this initiative consumes it and plans no
   duplicate. Background: MasterPlan 23's first release covers only fresh
   contexts and treats existing data as disposable, and
   [MasterPlan 21](21-rehearsed-replacement-upgrades-with-bounded-downtime-for-nagare.md)
   (replacement upgrades) is independent. The stream defines the supported path once work data
   exists, coordinating with both rather than duplicating them.
5. Availability implementation, only if EP-162's decision requires more than today's single node.
6. The single-operator production gaps v0.4.0 left open. This is
   [EP-183](../plans/183-close-the-intranet-gaps-left-by-v0-4-0-https-login-volume-backups-retention-and-service-rebuild.md),
   planned on 2026-10-09 ahead of the evaluation. Its milestones close:
   - D3: HTTPS routes and protected login;
   - D4, half one: retention as a graded target with a reviewed prune;
   - D2: volumes inside the recovery-point objective;
   - D4, half two: a reviewed rebuild of the service after losing the VM, timed against a
     recovery-time objective.

   Only its volume milestone touched the tooling choice; the operator decided it on 2026-10-09
   (Decision Log).

**Permissions path for streams 1–3 (recorded 2026-11-07, not planned).** MasterPlan 33
([33](33-delegate-a-bounded-part-of-a-context-to-a-ci-deployer-so-engineers-deploy-by-pushing.md))
adds a delegated CI deployer as a second writer. Its child plans already build part of what streams 1–3 need. This
section records how streams 1–3 build on that work, so that neither initiative has to redo the other's. The trigger is
unchanged: these streams are planned only when a UC-3 requirement asks for them, for example operator succession.

What MasterPlan 33 provides:

- EP-247 records an actor on every review as `{kind, name}`. The kinds are `operator` and `deployer`, and an operator
  is named with `NAGARE_OPERATOR`. It adds `inventory history` and checks bounds with a pure function,
  `checkDelegatedProposal`, run both when a review is prepared and at admission against the accepted head. It also adds
  a retryable `review_stale` refusal for a writer that lost a race on the head.
- EP-248 issues, rotates and revokes a scoped credential bundle per identity, through a reviewed record.
- EP-250 adds a relationship, `delegation:D#access`, to the access service En
  ([ADR 29](../adr/0029-site-access-is-a-reviewed-relationship-per-hostname.md)).
- EP-251 adds a second `ObjectOps` store transport. This shows that the store's transport is a replaceable seam.

What remains is one limit, stated in MasterPlan 33's trust model: actors are asserted by the client, and anyone who can
write to the store can bypass the checks in `nagarectl`. Three layers address it, in order. Each layer is useful
without the next:

1. **Permissions as reviewed relationships.** Who may operate a context, approve a change, deploy to a namespace or
   hold a delegation becomes a relationship in En, applied through a review like ADR 29's access grants. Bounds (which
   namespaces, kinds, hostnames and quotas) stay in reviewed inventory records such as the delegation. Relationships
   say who; records say what. Alone, this layer is checked by the client and stays advisory. It serves streams 2 and 3.
2. **Signed reviews and approvals.** Each principal has a signing key. The public key is in a reviewed principal record,
   and the private key is in that person's material (ADR 13, stream 3). The author signs the review digest, and
   named-reviewer approval (stream 2) adds approvers' signatures on the same digest. Admission verifies every
   signature, and the signer's relationship, against the accepted head. This keeps ADR 22's client-side executor. It
   proves the actor, so a forged or unapproved change in the history is detected. Honest clients refuse to apply it,
   but this does not stop a direct write by someone who holds the store's write credential.
3. **A server-side admission service, only if prevention is required.** One service holds the store's write
   credential. People authenticate through the existing login portal
   ([ADR 15](../adr/0015-the-auth-portal-hands-sessions-to-nagare-access-through-response-headers.md)) and deployers
   through their workload identity. The service runs the same pure admission checks before the conditional head write.
   Clients reach it through the `ObjectOps` seam. This layer only prevents bypass when cluster and cloud credentials
   are also scoped per person, as EP-248 does for the deployer, or sit behind the service; until then, a shared
   cluster-admin kubeconfig bypasses the store. It partly supersedes ADR 22's single client-side executor and needs
   its own ADR.

Stream 1 (writer exclusion) still needs a lease or liveness rule for an executor claim held by a writer that died. The
conditional head write and the `review_stale` refusal cover the race but not an abandoned claim. Revisit this once the
deployer runs unattended.

Design rules for work done before these streams, so that nothing has to be redone. MasterPlan 33's plans follow
them:

- Authority is read only from the accepted head the change commits on, never from the environment, the cluster or
  the review alone. Environment values such as `NAGARE_DEPLOYER` only select the actor that is claimed.
- Every authorization check is a pure function of the accepted head, the actor and the proposal, called both when the
  review is prepared and at admission. Then layer 2 can add signature checks next to it, and layer 3 can run it in a
  service, without changing it.
- Everything an approval must cover is inside the review digest. Signatures and approvals are added later as separate
  objects keyed by that digest. They are never added by editing a review, so adding them does not change the review
  wire.
- Each identity gets its own credential, issued and revoked through a reviewed record. No new shared credential is
  introduced. The operator's cluster-admin kubeconfig is the last shared one.
- Store writes go only through `ObjectOps` conditional writes. A new direct write path would close the seam that layer
  3 needs.

Alternatives considered: writing all implementation ExecPlans up front (rejected, because their
content would be speculative until the tooling is chosen); a single ExecPlan for requirements and
evaluation (rejected, because the availability decision and the tooling evaluation are
independently verifiable and the evaluation needs its own prototypes); and folding this work into
MasterPlan 23 (rejected, because its eight remaining active children have a separately agreed
release boundary, and tool research should not create a new release prerequisite).

Relevant local ADRs, read for this plan:
[ADR 13](../adr/0013-operator-deployment-material-lives-in-a-private-repository-with-remote-state.md)
(one operator's private repository and remote Pulumi state, the main single-operator assumption);
[ADR 22](../adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md)
(the retained typed inventory, single-writer store, and review/journal semantics beneath which
candidate tools must fit);
[ADR 9](../adr/0009-assert-the-active-context-project-on-every-cloud-mutating-path.md)
(every cloud-mutating path asserts the active context's project; any selected tool must preserve
this); [ADR 6](../adr/0006-version-platform-state-across-cli-payload-context-host-and-cluster.md),
[ADR 18](../adr/0018-the-upgrade-transaction-is-as-guarded-as-the-recipes-it-replaces.md), and
[ADR 19](../adr/0019-replacement-cutovers-reserve-rollback-before-write-admission.md)
(version and upgrade semantics the upgrade-path stream must honour). No cross-repository ADR was
found to apply.

## Exec-Plan Registry

| # | Title | Path | Hard Deps | Soft Deps | Status |
|---|-------|------|-----------|-----------|--------|
| 162 | Define team operating requirements and decide availability for the intranet PaaS | [docs/plans/162-define-team-operating-requirements-and-decide-availability-for-the-intranet-paas.md](https://github.com/shinzui/nagare/blob/940c1481caa27e7b267f070b623201c5da31e64f/docs/plans/162-define-team-operating-requirements-and-decide-availability-for-the-intranet-paas.md) | None | None | Complete (2026-10-10: UC-3 confirmed, ADR 28 accepted) |
| 163 | Evaluate established tooling against Nagare's managed-resource layers | [docs/plans/163-evaluate-established-tooling-against-nagare-s-managed-resource-layers.md](https://github.com/shinzui/nagare/blob/940c1481caa27e7b267f070b623201c5da31e64f/docs/plans/163-evaluate-established-tooling-against-nagare-s-managed-resource-layers.md) | EP-162 M1 (before EP-163 M3) | EP-162 | Complete (2026-10-10: RES-6 accepted; M2 partial by operator decision) |
| 183 | Close the intranet gaps left by v0.4.0: HTTPS login, volume backups, retention and service rebuild | docs/plans/183-close-the-intranet-gaps-left-by-v0-4-0-https-login-volume-backups-retention-and-service-rebuild.md | None | EP-162 M1 | In Progress (M1 done; M2–M4 code shipped in v0.5.0; the native runs remain open) |

Status values: Not Started, In Progress, Complete, Cancelled.
Hard Deps and Soft Deps reference other rows by their # prefix (e.g., EP-162).
A whole-child hard dependency requires that child to be Complete. If only a milestone's
accepted output is needed, it is named explicitly and explained below.

## Progress

2026-11-07: Streams 1–3 remain unplanned. Their permissions path and the design rules that current work follows are
recorded in Decomposition Strategy, and MasterPlan 33's plans follow those rules.

2026-10-10 (overnight): EP-183 M1 is landed (`1e40d5c0`). The MinIO default fix, M2 (retention,
GCS prune, batch ingestion, lagged cleanup) and M4 (rebuild with PostgreSQL, ClickHouse, Redis
and volume restores) are combined on branch `integrate-ep183`, which is gate-fast green. The full
gate, `gate-deep` and the mutation sweep need the remote builder, and the builder's IAP tunnel
needs gcloud, whose `labs` credentials expired for interactive reauthentication at about 05:45Z.
Landing, the local route-check and rebuild rehearsals (cp3 is claimed and its old context retired
with exports kept), and N2 wait for the operator's `gcloud auth login`. M3's slice checkpoint is
being built in a worktree.

2026-10-10 (later): EP-163 is Complete. RES-6 supersedes RES-3, and the operator accepted its
recommendation: keep the native backup path and adopt no tool. With EP-162 and EP-163 complete and
no team stream required by UC-3, EP-183 is the last open child. EP-183 M1's code is done and its
full gate is running; M2 and M4 are in their worktrees. cp3's stale claim is approved for release
and the old local context for retirement.

2026-10-10: Implementation started. EP-162: the operator answered the requirement questions; UC-3
and ADR 28 (single node, one-hour recovery point, four-hour rebuild, 48 h / 30 day retention) are
written, and the operator confirmed UC-3: EP-162 is Complete, which unblocks EP-163 M3. EP-183: M1 (HTTPS and login checks) and M4
(rebuild lineage) are being implemented in parallel worktrees; M2's targets are confirmed. EP-163:
M1 desk research and the K8up prototype are running as research; M3 waits on EP-162 M1.

2026-10-09: EP-183 added (Not Started). It closes D2, D3 and D4 for the single-operator intranet.
EP-162 M1 now also asks for retention targets.

2026-09-28 candidate reprioritization: EP-163 now prioritizes K8up/restic and retains Velero as a secondary desk comparison. The operator's reason is Velero's project direction; M1/M3 must assess that concern using primary evidence for both projects. CloudNativePG/Barman remains the PostgreSQL comparison. No prototype or adoption begins; child statuses remain Not Started.

2026-09-28 scope alignment: MP-23 now has an operator-approved reduction and retains its journal/state. EP-163 is narrowed to explicit tool boundaries and a Velero backup evaluation. This planning update starts no prototype and selects no tool; child statuses remain Not Started.

2026-09-28: MasterPlan created with EP-162 and EP-163. No child plan started. The implementation
streams listed in Decomposition Strategy are intentionally not yet planned.

## Surprises & Discoveries

- 2026-10-10: The gcloud `labs` credentials needed interactive reauthentication mid-run, about an
  hour after a token check passed (that check used a cached token). This blocked every
  remote-builder gate overnight; it is the same failure the 10-09 unattended run hit. A check
  before an unattended run must make a real API call, not `print-access-token`.

- 2026-10-10: The default local MinIO images (`quay.io/minio/minio` and `quay.io/minio/mc` digests
  in `cluster/local/minio/minio.yaml`) now answer 401 to anonymous pulls, and Docker Hub's
  `minio/*` repositories are gone. A fresh local bootstrap works only through
  `scripts/publish-local-minio-images.sh` and its `NAGARE_LOCAL_MINIO_IMAGE` /
  `NAGARE_LOCAL_MC_IMAGE` overrides. The operator chose to fix it in EP-183, since its fresh local
  runs need it.
- 2026-10-10: EP-163's K8up prototype ran in a second k3d cluster (`mp24-eval`) on cp3 without the
  cp3 claim. The claim was held, stale, by `nagare-verify`. The prototype ran before the stop
  instruction reached it and never touched `nagare-local`. The cluster is deleted. The cp3 VM's
  `fs.inotify.max_user_instances` was raised to 1024 at runtime only. Parallel workers need the
  claim rule stated before they start, not after.
- 2026-10-10: RES-6 found no evidence for the operator's concern about Velero's direction; Velero
  joined the CNCF with a broad maintainer base. It is excluded on technical fit instead. K8up's
  CNCF health rating is "Critical", with one dominant maintainer.

- 2026-10-10: The operator's answers (UC-3) remove the stated need for streams 1–3. The workplace
  installation has one operator and needs no second-person approval, so multi-operator writer
  exclusion, named-reviewer approval and shared deployment material have no requirement today.
  UC-3 records operator succession as an open question. That question, not EP-163's
  recommendation alone, is what would justify stream 3. The binding requirements (personal data,
  public HTTPS login, retention, rebuild) are all EP-183's.
- 2026-10-10: ADR 28 keeps the single node, so stream 5 (availability implementation) is not
  needed.
- 2026-10-10: Two of EP-183's context citations are stale. The legacy volume probe is
  `backupPrefixes` in `cli/nagarectl/src/Nagare/Ops/Probe.hs:267`, not `Ops/Status.hs`. The
  receipt `keep` field is at `cli/nagarectl/src/Nagare/Database/Backup.hs:196`, not around line 708.

## Decision Log

- Decision: Record a three-layer permissions path for streams 1–3, together with design rules that current work must
  follow, but plan no ExecPlan. The layers are reviewed relationships in En, signed reviews and approvals, and a
  server-side admission service only if prevention is required.
  Rationale: MasterPlan 33 adds a second writer and an actor model now. Writing the path and the rules down keeps that
  work compatible with several named operators, so streams 1–3 can start later without reworking the review wire,
  credentials or admission checks. The 2026-10-10 trigger still decides when the streams are planned.
  Date: 2026-11-07

- Decision: Accept RES-6 (EP-163). Adopt no established backup tool. Nagare's native path stays
  for databases and volumes. K8up/restic is EP-183 M3's fallback if its slice checkpoint stops.
  CloudNativePG/Barman is reconsidered only if ADR 28's PostgreSQL recovery point tightens below
  one hour. Velero is not recommended: its file-system backup is beta, it needs a root node agent,
  and its backups are not consistent.
  Rationale: the operator accepted the recommendation on 2026-10-10. Every boundary scored against
  UC-3 and ADR 28 is met by the native path or by EP-183's extension of it, and adopting K8up would
  still need ingestion, grading, refusals, retention and escrow built in Nagare.
  Date: 2026-10-10

- Decision: Do not plan streams 1–3 (multi-operator writer exclusion, named-reviewer approval, team
  access) or stream 5 (availability) now. Each is planned when a UC-3 requirement asks for it,
  whatever EP-163 recommends. EP-163 still completes, because its scoring is the evidence for any
  later tool adoption.
  Rationale: the operator stated one operator and no second approval (UC-3), and ADR 28 keeps the
  single node. Planning those streams now would build for requirements nobody stated, which this
  MasterPlan's first decision rules out.
  Date: 2026-10-10

- Decision: Volume backups extend Nagare's scheduled database producer (EP-183 M3), not K8up. The
  operator's condition is that this stays small. EP-183 M3 starts with a vertical slice, and stops
  and reports if the slice needs new ingestion or restore-authority semantics. EP-163 no longer
  gates EP-183. Its K8up evaluation stays as research and becomes the fallback if the slice stops.
  Rationale: the operator accepted EP-183's recommendation on 2026-10-09. The producer, receipts,
  escrow, grading and restore to a new PVC are proven on v0.4.0, and only the dump step and source
  kind are new.
  Date: 2026-10-09

- Decision: Plan EP-183 now, ahead of EP-163's recommendation, for the v0.4.0 production gaps:
  - HTTPS and login;
  - retention;
  - volume backups;
  - service rebuild.

  Hold only its volume milestone for the volume-backup decision. The plan recommends extending the
  scheduled database producer rather than adopting K8up.
  Rationale: the operator asked on 2026-10-09 for a plan to close the gaps between v0.4.0 and
  intranet use. HTTPS and login, retention and rebuild extend machinery that already exists and
  select no tool. Only volume backup overlaps with the evaluation this MasterPlan put first.
  Date: 2026-10-09

- Decision: Prioritize K8up/restic for volume/application backups; keep Velero as a secondary desk comparison with a prototype only for a concrete unresolved need after project-direction assessment. Keep CloudNativePG/Barman as the PostgreSQL comparison. This supersedes the earlier Velero-first evaluation order.
  Rationale: The operator prefers K8up because of concerns about Velero's project direction. Compare maintenance continuity and upstream direction explicitly without presenting the concern as a verified technical defect or an adoption decision.
  Date: 2026-09-28

- Decision: Retain the typed inventory and cross-tool journal/state; evaluate bounded native/database/volume tooling beneath them. No Flux or new messaging engines. Velero is evaluated for backups only, without selection or a dependency on MP-23 release.
  Rationale: These are the operator's clarified constraints. MP-23's separate scope change must not be turned into a new tooling migration project.
  Date: 2026-09-28

- Decision: The 2026-09-28 MP-23 update is separately authorized by the operator. The earlier research-only instruction below remains the boundary for EP-163 itself, not a prohibition on that already-authorized update.
  Rationale: Evaluation findings and adoption decisions must remain distinct.
  Date: 2026-09-28

- Decision: Evaluate before planning implementation. Create only the requirements and tooling
  evaluation children now, and add implementation ExecPlans after the operator decides on
  EP-163's recommendation.
  Rationale: RES-3 found apparent overlap with established tools but evaluated none of them, and
  the operator confirmed that the pros and cons have not been investigated in depth. The
  implementation design of every team capability depends on that choice.
  Date: 2026-09-28

- Decision: This initiative does not modify MasterPlan 23.
  Rationale: The operator wants to research further before changing MasterPlan 23, and MasterPlan
  23 has active concurrent implementation sessions.
  Date: 2026-09-28

## Outcomes & Retrospective

(To be filled during and after implementation.)
