---
type: Friction Entry
title: "Fresh broker review cannot observe a topic before its pod exists"
description: "Both packaged broker planners required a second review to create the first topic."
generated:
  by: "codex-cli/gpt-6.3-astra"
  at: "2026-12-25T17:13:25Z"
frictionId: FRIC-31
status: "accepted"
impact: detour
kind: interface
origin: "mori://shinzui/nagare"
affects: "mori://shinzui/nagare"
affectedVersion: "v0.34.0"
plan: "docs/plans/298-make-managed-redpanda-brokers-durable.md"
workaround: "Save and apply the broker without topics, then save and apply the complete declaration with jobs before producing."
resolution: "The two reviewed steps preserve the required ownership check on both versions and are documented for operators."
amended:
  - by: "codex-cli/gpt-6.3-astra"
    at: "2026-12-25T17:20:29Z"
    change: "Keep inspection on the running broker and document the two-stage creation sequence."
---
# Fresh broker review cannot observe a topic before its pod exists

## Attempted

Save a fresh broker create redpanda review with --topic jobs --topic-partitions 1 and all recovery flags on a local context.

## Encountered

The topic observation uses rpk in the broker pod, which does not exist at the first review. Both v0.34.0 and the candidate refused the plan.

```text
observation-unavailable: required resource observation is unavailable (standalone:broker-preflight-s1225171253/preflight-s1225171253/topic-jobs)
```

## Workaround

Save and apply the broker without topics, then save and apply the complete declaration with jobs before producing.
