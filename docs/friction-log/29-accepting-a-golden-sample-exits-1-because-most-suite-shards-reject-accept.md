---
type: Friction Entry
title: "Accepting a golden sample exits 1 because most suite shards reject --accept"
description: "The documented --accept command for changed contract samples writes the sample but exits 1 with pages of usage text, because each shard holding no golden test does not know the option."
generated:
  by: "claude-code/claude-opus-5-6"
  at: "2026-12-22T05:31:10Z"
frictionId: FRIC-29
status: "resolved"
impact: nuisance
kind: tooling
origin: "mori://shinzui/nagare"
affects: "mori://shinzui/nagare"
plan: "docs/plans/296-read-lifecycle-events-newest-first.md"
workaround: "Run the suite as one process: NAGARE_SUITE_SHARDS=1 before the same command."
resolution: "docs/api/README.md now gives the accept command with NAGARE_SUITE_SHARDS=1."
amended:
  - by: "claude-code/claude-opus-5-6"
    at: "2026-12-22T05:31:34Z"
    change: "Resolved by correcting the documented command"
---
# Accepting a golden sample exits 1 because most suite shards reject --accept

## Attempted

cabal test nagarectl-test --test-options='-p /event-list-backward/ --accept' from cli/nagarectl, as docs/api/README.md and the plan say.

## Encountered

The suite ran as 36 shards. The shard with the sample created it; 23 of the others stopped with "Invalid option", so the command failed although the sample was written.

```text
Invalid option `--accept'
suite: shards failed: [0,2,3,5,6,8,9,11,12,14,15,17,18,20,23,24,26,27,29,30,32,33,35]
```

## Workaround

Run the suite as one process: NAGARE_SUITE_SHARDS=1 before the same command.
