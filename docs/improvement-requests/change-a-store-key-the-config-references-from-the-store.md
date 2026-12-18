---
type: Improvement Request
title: Change a store key the Config references from the store
description: Let secret set and secret sync change a key that the app's Config reads from that same managed store through secretKeyRef, instead of refusing it as an inline literal.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-18T23:55:00Z"
requestId: IR-65
status: proposed
origin: mori://tan/tan-platform/plans/53-automatically-deploy-platform-hub-to-labs-with-kotei-ci
originPlan: mori://tan/tan-platform/plans/53-automatically-deploy-platform-hub-to-labs-with-kotei-ci
acceptanceCriteria:
  - id: AC-1
    statement: secret set and secret sync accept a change to a key whose only Service env entry is a secretKeyRef to the same key of the app's own managed store Secret.
    verification: A unit test of the shadowed-key check with a native Service whose env holds that secretKeyRef returns no shadowed keys, and on a disposable context a saved secret sync review that changes the key applies and converges.
  - id: AC-2
    statement: A key the Config sets with an inline value, or reads from another Secret or ConfigMap, is still refused with the existing message.
    verification: The same unit test with an inline value and with a reference to another Secret both return the key as shadowed.
---

# Improvement Request: change a store key the Config references from the store

**Created:** 2026-12-18, while enrolling the Platform Hub Forge recipe on the Labs Kotei under
`mori://tan/tan-platform/plans/53-automatically-deploy-platform-hub-to-labs-with-kotei-ci`.

## Why

Labs Kotei reads its GitHub App settings from its runtime store. Its Config
(`apps/kotei/nagare/Config.hs` in `mori://tan/tan-ng-labs`, artifact URI pending) declares
`KOTEI_GITHUB_APP` as `EnvSecretRef nagare-secret-kotei-runtime`. The Service therefore carries an
env entry with `valueFrom.secretKeyRef` pointing at the same Secret and key that the store manages.

A new Forge recipe for `topagentnetwork/tan-platform` needs repository `1455933843` added to that
setting's `repositoryIds`. On Labs with the released CLI, both `secret set kotei KOTEI_GITHUB_APP`
and a `secret sync kotei --runtime` that changed only that key refused before saving a review:

```text
nagarectl: KOTEI_GITHUB_APP is set as a literal in the app's Config, which overrides env set, env sync and secret set; change it in the Config, or remove it there to manage it here
```

`shadowedEnvKeys` in `cli/nagarectl/src/Nagare/Inventory/Environment.hs` collects every `name` in
the Service container's `env` list, whatever its source. The F98 hazard it guards against is an
inline value that wins over `envFrom`. A `secretKeyRef` to the store itself has the opposite
effect: it reads the value being changed. The only remaining ways to change the key are an
out-of-band patch of the inventory-owned Secret, or a new store and Config refactor. Kotei's
repository Apps already moved to a separate `kotei-repository-apps` store, which may be the same
workaround. Enrollment of the Platform Hub recipe is waiting on this request.

## Requested change

In `shadowedEnvKeys`, skip an env entry whose `valueFrom.secretKeyRef` names the app's own
managed store Secret with the same key. Keep refusing inline values and references to any other
Secret or ConfigMap.
