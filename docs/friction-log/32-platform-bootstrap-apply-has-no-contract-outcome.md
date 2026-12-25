---
type: Friction Entry
title: "platform bootstrap apply has no contract outcome"
description: "The platform bootstrap apply command prints only human text, so a harness must parse its stop line to learn which transaction to resume."
generated:
  by: "claude-code/claude-opus-5-6"
  at: "2026-12-25T22:40:35Z"
frictionId: FRIC-32
status: logged
impact: detour
kind: interface
origin: "mori://shinzui/nagare"
affects: "mori://shinzui/nagare"
plan: "docs/plans/299-support-csi-volume-snapshots-in-nagare.md"
workaround: "Read the 'ambiguous TX at OP' line as the transition drill does, then resume with inventory resume --contract 1"
---
# platform bootstrap apply has no contract outcome

## Attempted

Drive bootstrap stages from the CSI snapshot drill with --contract 1, as inventory apply and inventory resume accept

## Encountered

platform bootstrap apply rejects --contract; found by checking the drill's command lines against the real help, since the fake transport had accepted them

## Workaround

Read the 'ambiguous TX at OP' line as the transition drill does, then resume with inventory resume --contract 1
