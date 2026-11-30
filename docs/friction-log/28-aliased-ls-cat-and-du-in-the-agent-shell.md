---
type: Friction Entry
title: "Aliased ls, cat and du in the agent shell"
description: "The agent's zsh aliases ls, cat and du to interactive replacements (bat, dust, an ls that printed nothing or hung), so plain commands misbehave and one profile run hung until stopped."
generated:
  by: "claude-code/claude-opus-5-5"
  at: "2026-11-30T23:08:19Z"
frictionId: FRIC-28
status: logged
impact: detour
kind: environment
origin: "mori://shinzui/nagare"
affects: "mori://shinzui/nagare"
plan: "docs/plans/281-bound-the-lifecycle-worker-s-memory-with-a-heap-profile-and-streamed-backup-reads.md"
workaround: "/bin/ls, /bin/cat and /usr/bin/du by absolute path"
---
# Aliased ls, cat and du in the agent shell

## Attempted

listing and printing harness output files

## Encountered

ls printed nothing, then hung a backgrounded run; cat ran bat and failed on a missing file; du ran dust

## Workaround

/bin/ls, /bin/cat and /usr/bin/du by absolute path
