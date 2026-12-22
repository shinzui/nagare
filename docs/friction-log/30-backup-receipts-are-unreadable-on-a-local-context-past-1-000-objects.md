---
type: Friction Entry
title: "Backup receipts are unreadable on a local context past 1,000 objects"
description: "The local object-store client reads one 1,000-key listing page and refuses a longer one, so the app-database smoke cannot pass steps 7c and 8 on a drill context that has run its 15-minute schedules for weeks."
generated:
  by: "claude-code/claude-opus-5-6"
  at: "2026-12-22T06:06:08Z"
frictionId: FRIC-30
status: logged
impact: detour
kind: tooling
origin: "mori://shinzui/nagare"
affects: "mori://shinzui/nagare"
plan: "docs/plans/294-bound-clickhouse-system-logs-and-profilers-on-managed-servers.md"
workaround: "Resumed the smoke from step 8a, which left steps 7c and 8 unproven on that context"
---
# Backup receipts are unreadable on a local context past 1,000 objects

## Attempted

Running just local-app-database-smoke on the 19-day-old local context ep40

## Encountered

db backup-receipts smoke-pg --all failed, and server status graded every live database's recovery point UNKNOWN; each server had about 1,560 objects

```text
nagarectl: local object-store listing is incomplete
```

## Workaround

Resumed the smoke from step 8a, which left steps 7c and 8 unproven on that context
