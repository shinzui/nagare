---
type: Improvement Request
title: Probe only the backup prefixes a context uses
description: Stop server status from probing a hard-coded litestream prefix that nothing on the context writes, and report an empty prefix apart from a missing storage tool.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-02T10:38:06Z"
requestId: IR-57
status: proposed
origin: mori://tan/tan-ng-labs
reviews:
  - kind: model
    reviewer: process:claude-code/claude-opus-5-5
    reviewed_at: "2026-12-02T10:38:06Z"
    document_timestamp: "2026-12-02T10:38:06Z"
    scope: content-and-metadata
    outcome: commented
    provider: anthropic
    model: claude-opus-5-5
    effort: unspecified
    context: >-
      Author review at Nagare 128ba540 against Nagare.Ops.Probe (backupPrefixes) and Nagare.Ops.Status
      (probeBackup). The Labs output was read from nagarectl v0.32.0 server status on 2026-12-02. No
      prototype ran.
acceptanceCriteria:
  - id: AC-1
    statement: On a context where nothing declares a Litestream replica, `server status` has no `backup litestream` row.
    verification: Run `nagarectl server status` on a context with no Litestream replica and confirm no row names the `litestream` prefix.
  - id: AC-2
    statement: Any object-store prefix that `server status` still probes comes from accepted inventory, not a constant.
    verification: Declare a resource that writes to such a prefix, accept it, and confirm the row appears. Retire the resource and confirm the row goes away.
  - id: AC-3
    statement: A probed prefix that is empty is reported as empty, and a storage tool that is missing or fails is reported as that, never as one combined message.
    verification: Probe an empty prefix, and separately run with the storage CLI off `PATH`. Confirm the two rows give different details.
---

# Improvement Request: probe only the backup prefixes a context uses

**Authored by:** a `claude-code` session fixing `nagarectl server status` on the `tan-ng-labs`
intranet, running Nagare v0.32.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-02.

## Why

On tan-ng-labs, every `server status` run ends with:

```text
UNKNOWN  backup litestream        gsutil unavailable or prefix empty
```

No app on the context uses Litestream, and nothing writes to `gs://<bucket>/litestream/`. The row
comes from `backupPrefixes _ = ["litestream"]` in `cli/nagarectl/src/Nagare/Ops/Probe.hs`. It
ignores its argument, and `Nagare.Ops.Status` calls it as `backupPrefixes []`. `probeBackup` runs
`gsutil ls -l` on the prefix. `gsutil` exits non-zero when nothing matches, and every failure
becomes the same `UNKNOWN … gsutil unavailable or prefix empty`. So a context that is healthy
always shows an UNKNOWN that nobody can act on. Operators learn to ignore that UNKNOWN, and a
missing `gsutil` looks the same.

The comment above `backupPrefixes` already says that managed databases and application volumes
are graded from signed receipts (`recoveryPointProbe`), and that the `volumes/` and `postgres`
prefixes are no longer probed. `litestream` is the only prefix left.

## Requested change

- Derive the prefixes probed by newest-object age from accepted inventory. If nothing declares a
  Litestream replica, or any other writer graded by object age, probe nothing.
- If Litestream is no longer a supported backup path, remove the probe and say so in the user
  documentation.
- Report an empty prefix (`WARN no objects`) apart from a storage tool that is missing or failed
  (`UNKNOWN`). Prefer the same storage client the receipt probes use over `gsutil`, which Google
  has deprecated in favour of `gcloud storage`.

## Related

- Labs evidence is in `mori://tan/tan-ng-labs`, project-relative `docs/runbooks/operations.md`,
  section "Backups and restore" (artifact URI pending).
