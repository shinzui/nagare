---
type: Improvement Request
title: Retire a cloud catalog entry a context accepted
description: Let a release drop a resource from the Pulumi resource catalog when existing contexts have accepted it, by planning its deletion in the cloud stage instead of refusing every cloud plan.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-04T13:20:00Z"
requestId: IR-64
status: proposed
origin: mori://shinzui/nagare
acceptanceCriteria:
  - id: AC-1
    statement: A context whose accepted cloud scope holds a member the new catalog no longer lists plans its cloud stage instead of refusing, and the plan deletes that member after any member that replaces it is created.
    verification: On a disposable cloud context on a release with the admin API reader's custom roles, upgrade to a build whose catalog uses predefined roles. The first plan should list the two new IAM members and the deletion of both IAMCustomRole members, and applying it should converge.
  - id: AC-2
    statement: A member that is absent from the catalog only because a feature flag is off is still handled as today.
    verification: A unit test of the cloud stage candidate with a disabled feature and with a dropped catalog entry gives different results.
---

# Improvement Request: retire a cloud catalog entry a context accepted

**Created:** 2026-12-04, while cutting v0.33.0 under
[MasterPlan 40](../masterplans/40-make-scheduled-database-backups-incremental.md).

## Why

Commit 55a9b4ac replaced the admin API reader's two custom roles with predefined roles and removed
the two `gcp:projects/iAMCustomRole:IAMCustomRole` entries from `infra/pulumi/resource-catalog.json`.
A deleted custom role's ID stays reserved for 37 days, so a disposable context rebuilt in the same
project could not create them again.

The intranet runs the admin API with lifecycle events, so its accepted cloud scope names both roles.
`buildCloudStageCandidate` (`cli/nagarectl/app/Nagare/Cli/Bootstrap/Cloud.hs`) requires every
accepted cloud member's URN to be in the selected catalog, and the v0.33.0 candidate's first plan
refused before any change: "accepted cloud scope differs from the selected Pulumi resource
catalog". There is no way for a release to retire a catalog entry, so 55a9b4ac was reverted
(badab1da) and the roles stay.

## Requested change

Let the catalog mark an entry retired, or let the cloud stage plan the deletion of an accepted
member the catalog dropped, ordered after the members that replace it. Then reapply 55a9b4ac.
