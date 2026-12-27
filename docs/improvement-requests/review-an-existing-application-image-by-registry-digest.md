---
type: Improvement Request
title: Review an existing application image by registry digest
description: Admit an authorized registry manifest into Nagare inventory through a saved review and deploy a rendered application using the accepted digest.
timestamp: "2026-11-23T05:46:41Z"
generated:
  by: process:codex
  at: "2026-11-23T05:46:41Z"
requestId: IR-53
status: completed
completedAt: "2026-11-23T20:57:45Z"
resolution: "Commit 9b9b0b4a adds app image-plan --registry-reference and inventory image-references --contract 1, released in v0.28.0. It was implemented under the requesting plan, mori://shinzui/kotei/plans/185-deploy-a-verified-oci-image-by-digest, with no Nagare plan. That plan's digest-review qualification ran the v0.28.0 source against an isolated registry: the reviews wrote nothing to it, the workload served the accepted digest after its display tag moved, and a fresh review restored the earlier digest."
origin: mori://shinzui/kotei
originPlan: mori://shinzui/kotei/plans/185-deploy-a-verified-oci-image-by-digest
reviews:
  - kind: model
    reviewer: process:codex
    reviewed_at: "2026-11-23T05:46:41Z"
    document_timestamp: "2026-11-23T05:46:41Z"
    scope: content-and-metadata
    outcome: commented
    provider: openai
    model: gpt-6.2-astra
    effort: unspecified
    context: Checked the archive requirement in v0.24.5 and v0.27.0 and the reviewed application's accepted image resource against the requested digest path.
acceptanceCriteria:
  - id: AC-1
    statement: A scoped operator can save and apply a review of an existing repository@sha256 reference and retrieve the exact context, resource, repository and digest through versioned inventory output.
    verification: Use an isolated registry and read-only registry credentials. Verify manifest bytes against the requested digest, observe no mutation during preview, then apply the saved review with no archive, push or blob upload.
  - id: AC-2
    statement: Rendered application review, apply and readiness preserve the accepted immutable image identity.
    verification: Move a display tag between review and apply. Inspect the saved review, healthy workload and serving revision, then redeploy the prior accepted digest through a fresh review.
  - id: AC-3
    statement: The provider enforces target authority and refuses unverifiable image inputs before workload mutation.
    verification: Attempt a tag-only input, unauthorized repository, missing manifest and inconsistent digest. Inspect inventory and the workload for unintended changes.
---

# Review an existing application image by registry digest

Kotei's authorized publisher can verify an image already in the target registry. Its separate deployment runner needs to admit that image to Nagare inventory and bind a rendered application review to it. Kotei owns the producer and publication receipts. Nagare owns the saved review, target authorization, inventory transaction and observed deployment. [Consumer request](mori://shinzui/kotei/okf/improvement-requests/concepts/IR-61) and [consumer plan](mori://shinzui/kotei/plans/185-deploy-a-verified-oci-image-by-digest).

In both the consumer pin v0.24.5 and release v0.27.0, `appImagePlanOptsParser` requires a Docker archive and a destination tag. Reviewed app deployment takes a previously accepted image resource. Provide a released, machine-readable path from an external digest to that resource and document how consumers can detect support. [Image-plan parser](../../cli/nagarectl/app/Nagare/Cli/Parser/Application.hs) and [reviewed application deployment](../../cli/nagarectl/app/Nagare/Cli/Commands/Application.hs).

## Outcome

Commit `9b9b0b4a`, first released in v0.28.0, delivered this under the consumer plan
`mori://shinzui/kotei/plans/185-deploy-a-verified-oci-image-by-digest`; no Nagare plan owns it. The
evidence is in `mori://shinzui/kotei`, project-relative `docs/plans/evidence/185/digest-review.json`
and `digest-deploy.json` (artifact URIs pending).

- AC-1: `nagarectl app image-plan --registry-reference REPOSITORY@sha256:DIGEST` saves the review, and
  `inventory image-references --contract 1` returns the context, resource, reference and digest. The
  registry saw no writes during the reviews. The later `digest-deploy` run also checked that the read
  credential cannot upload.
- AC-2: the workload ran the accepted digest after the display tag moved, and the earlier digest was
  redeployed through a fresh review.
- AC-3: the qualification refused a tag-only input, a missing manifest and another registry, with no
  review saved. `scripts/test-deployer-artifact-transport.sh` refuses manifest bytes that differ from the
  reviewed digest.

Consumers can detect support from the `--registry-reference` option in `app image-plan --help`. Kotei's
own promotion, rollback and Labs timing work stays open in its plan.
