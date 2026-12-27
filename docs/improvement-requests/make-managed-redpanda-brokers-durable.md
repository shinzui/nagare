---
type: Improvement Request
title: Make managed Redpanda brokers keep acknowledged records across a node crash
description: Nagare starts every managed Redpanda with --mode dev-container, which turns on --unsafe-bypass-fsync, developer_mode and write caching, so a broker acknowledges records it never writes to disk and a node crash can lose them. Offer a durable mode that an app can rely on for an event stream.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-24T01:50:00Z"
requestId: IR-69
status: completed
completedAt: "2026-12-25T17:31:54Z"
resolution: "ExecPlan 298 adds an opt-in durable mode for managed Redpanda brokers (commits ef627578, f07add0f and f5e20176), released in v0.35.0. A durable broker starts without dev-container mode and sets write_caching_default to false. The local drill created a durable broker and migrated a v0.34.0 broker with one reviewed StatefulSet update, keeping its volume, records and high watermark, at one core, 1G broker memory and a 1536Mi limit. Development mode stays the default."
targetPlan: mori://shinzui/nagare/plans/298-make-managed-redpanda-brokers-durable
origin: mori://tan/tan-ng-labs/plans/32-make-meibo-v1-dependable-with-ordered-delivery-and-a-durable-broker
reviews:
  - kind: model
    reviewer: process:claude-code/claude-opus-5-5
    reviewed_at: "2026-12-24T01:50:00Z"
    document_timestamp: "2026-12-24T01:50:00Z"
    scope: content-and-metadata
    outcome: commented
    provider: anthropic
    model: claude-opus-5-5
    effort: unspecified
    context: >-
      Author review at Nagare 0ce782af against redpandaCommand in
      cli/nagare-dsl/src/Nagare/Dsl/Broker/Render.hs and BrokerTopic in
      cli/nagare-dsl/src/Nagare/Dsl/Broker.hs. Evidence is the live labs-events broker
      (Redpanda v26.1.8, Nagare v0.34.0): the redpanda process command line, redpanda.yaml,
      rpk cluster config and rpk topic describe. A durable start was not tried on a broker.
acceptanceCriteria:
  - id: AC-1
    statement: A managed Redpanda broker can be declared durable, and a durable broker starts without --unsafe-bypass-fsync and without developer_mode.
    verification: A render golden test for a durable broker shows neither flag in the redpanda start command; on a live durable broker, the redpanda process's command line has no --unsafe-bypass-fsync=true and rpk cluster config get developer_mode is false.
  - id: AC-2
    statement: Topics on a durable broker acknowledge a produce only after it is fsynced, by default or by a declared per-topic property.
    verification: rpk topic describe TOPIC -c on a durable broker shows write.caching false for a topic declared without overrides, and the DSL can declare write.caching per topic if it is a property rather than a default.
  - id: AC-3
    statement: An existing broker becomes durable through a reviewed broker replan that restarts it once and keeps its PVC data and topic offsets.
    verification: On a disposable context, create a broker with today's Nagare, produce records, replan and apply with the new Nagare, and assert the review restarts the StatefulSet once, the topic's high watermark is unchanged, and the records read back.
  - id: AC-4
    statement: A durable broker still fits a small node, with the same single-core and memory sizing the current DSL accepts.
    verification: The broker smoke test passes for a durable broker with smp 1, memory 1G and a 1536Mi memory limit.
---

# Improvement Request: make managed Redpanda brokers keep acknowledged records across a node crash

**Authored by:** a `claude-code` session implementing
`mori://tan/tan-ng-labs/plans/32-make-meibo-v1-dependable-with-ordered-delivery-and-a-durable-broker`
on the `tan-ng-labs` intranet, running Nagare v0.34.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-24.

## Why

`redpandaCommand` in `cli/nagare-dsl/src/Nagare/Dsl/Broker/Render.hs` starts every managed broker with
`rpk redpanda start --mode dev-container`. That mode is meant for development containers. On the
intranet's broker `labs-events` (Redpanda v26.1.8, namespace `personal`) on 2026-12-23:

- the `redpanda` process runs with `--unsafe-bypass-fsync=true`, so it never fsyncs its log;
- `/etc/redpanda/redpanda.yaml` has `developer_mode: true` and `overprovisioned: true`;
- `rpk cluster config get write_caching_default` is `"true"`, and the one topic, `meibo.v1`,
  reports `write.caching true DEFAULT_CONFIG`.

So the broker acknowledges a produce before the record reaches disk. A crash of the Redpanda
process alone loses nothing, because the kernel's page cache survives it. A node crash, kernel panic
or power loss can lose every acknowledged record that was still in the page cache.

That matters for an outbox relay. Meibo's `meibo-publisher` (`mori://shinzui/meibo`) marks an outbox
row `sent` once the broker acknowledges it and then advances. A lost record is never sent again, and
a consumer that keeps its own copy of the directory (Kizashi will, for notifications) would miss that
change for good. The single-node, single-replica design means no other replica holds the record.

The DSL cannot express a durable broker today. `BrokerTopic` has only name, partitions, replication
factor and retention, and `nagarectl broker create` has no mode or topic-property option. Setting
the cluster or topic property with `rpk` would not help either: with `--unsafe-bypass-fsync=true`,
Redpanda skips fsync whatever `write.caching` says. An operator also must not change a managed
resource outside the inventory.

## Requested change

Give `Broker` a durability choice, for example a `durability` field with `Development` (today's
`--mode dev-container`) and `Durable`. A durable broker:

- starts without `--mode dev-container`, so without `--unsafe-bypass-fsync` and `developer_mode`;
- keeps the small-node settings that do not affect durability (`--overprovisioned`, `--smp`,
  `--memory`, `--reserve-memory 0M`), and the explicit settings the render already passes
  (`empty_seed_starts_cluster`, `auto_create_topics_enabled=false`);
- sets `write_caching_default` to false, or lets a topic declare `write.caching`.

Decide whether `Durable` becomes the default for new brokers, and how an existing broker changes
over: one reviewed replan that restarts the StatefulSet, with the PVC and offsets kept. Document in
the broker guide what each choice guarantees.

The intranet's `labs-events` will move to it as soon as a release carries it, and its plan records
the result.

## Outcome

[ExecPlan 298](../plans/298-make-managed-redpanda-brokers-durable.md) delivered this on 2026-12-25, and
v0.35.0 is the first release that carries it. `nagarectl broker create redpanda --durability durable`,
or `DurableBroker` in a typed config, selects the durable mode. New and existing brokers stay in
development mode unless asked, and a replan that omits the choice cannot weaken a durable broker.

- AC-1: the render golden has neither flag, and the running process had no fsync bypass. Redpanda
  v26.1.8 does not expose `developer_mode` as a cluster property, so the drill read it from the loaded
  node configuration and the Admin API, where it is false.
- AC-2: topics inherit `write.caching false` from the broker default. There is no per-topic override.
  The guarantee needs producers on `acks=all`.
- AC-3 and AC-4: the local drill passed for a new broker and for one created by v0.34.0.

No power failure was simulated. Moving `labs-events` is separate work under
`mori://tan/tan-ng-labs/plans/32-make-meibo-v1-dependable-with-ordered-delivery-and-a-durable-broker`.
