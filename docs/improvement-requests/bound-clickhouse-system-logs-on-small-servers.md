---
type: Improvement Request
title: Bound ClickHouse's system logs on a managed server
description: Nagare's ClickHouse config caps the server at 1.5 GiB but leaves the stock system logs on, unbounded and at trace level. On the intranet they grew to 9 GiB against 1.5 MiB of app data, and their background merges hit the memory cap about 2,500 times a day, failing app queries and a Kansoku migration.
generated:
  by: process:claude-code/claude-opus-5-5
  at: "2026-12-04T06:05:00Z"
requestId: IR-63
status: completed
completedAt: "2026-12-22T17:14:05Z"
resolution: "ExecPlan 294 bounds the system logs in the rendered config and adds the clickhouse field; released in v0.34.0. The app-database smoke proved the config on a local server. On the intranet, labs-clickhouse took it through a reviewed update, its old log tables were dropped, and an hour later it had no new MEMORY_LIMIT_EXCEEDED and 2.85 MiB of system logs. The guide drops the old tables rather than truncating them."
targetPlan: mori://shinzui/nagare/plans/294-bound-clickhouse-system-logs-and-profilers-on-managed-servers
origin: mori://tan/tan-ng-labs/plans/30-enable-kansoku-view-analytics-for-hanmoto-and-its-console-on-labs
reviews:
  - kind: model
    reviewer: process:claude-code/claude-opus-5-5
    reviewed_at: "2026-12-04T06:05:00Z"
    document_timestamp: "2026-12-04T06:05:00Z"
    scope: content-and-metadata
    outcome: commented
    provider: anthropic
    model: claude-opus-5-5
    effort: unspecified
    context: >-
      Author review at Nagare 4d9d9d33 against engineMemoryConfig in
      cli/nagare-dsl/src/Nagare/Dsl/Database.hs. Evidence is the live labs-clickhouse server
      (ClickHouse 26.8.28.14, Nagare v0.32.0): system.parts, system.errors, system.metrics,
      system.merges and the image's /etc/clickhouse-server/config.xml. The proposed settings were
      not tried on a server; the metric_log ALTER failure was observed.
acceptanceCriteria:
  - id: AC-1
    statement: A managed ClickHouse server's system log tables are bounded in time by the config Nagare renders, with no manual ALTER.
    verification: Create a ClickHouse server on a disposable context and assert that every system *_log MergeTree table it creates carries a TTL, or that the log is disabled.
  - id: AC-2
    statement: text_log is not written at trace level, and the query and memory profilers do not fill trace_log by default.
    verification: On that server, run a query workload and assert text_log holds no trace-level rows and trace_log stays empty or bounded.
  - id: AC-3
    statement: Background merges of system logs no longer reach the server's memory cap on an idle server.
    verification: Leave the server idle for an hour with sampling of MergesMutationsMemoryTracking, and assert system.errors shows no MEMORY_LIMIT_EXCEEDED.
  - id: AC-4
    statement: An existing server picks up the change through a reviewed db re-plan, and the docs say how to empty the tables that already grew.
    verification: Re-plan an existing server with the new Nagare, apply it, and assert the config.d file changed and the server restarted under review; the runbook names the TRUNCATE commands.
---

# Improvement Request: bound ClickHouse's system logs on a managed server

**Authored by:** a `claude-code` session implementing
`mori://tan/tan-ng-labs/plans/30-enable-kansoku-view-analytics-for-hanmoto-and-its-console-on-labs`
on the `tan-ng-labs` intranet, running Nagare v0.32.0.
**Addressed to:** `shinzui/nagare` agents.
**Created:** 2026-12-04.

## Why

`engineMemoryConfig` in `cli/nagare-dsl/src/Nagare/Dsl/Database.hs` renders `low-memory.xml`
with only `max_server_memory_usage` (1.5 GiB), `mark_cache_size` and `enable_read_write_grants`.
Everything else is the image's stock `config.xml`, which is set up for a large dedicated server:

- `text_log` at `<level>trace</level>`, `metric_log` collecting about 2,100 columns every second,
  `trace_log` fed by the query profiler (1 s real and CPU periods) and the memory profiler
  (`total_memory_profiler_step` 4 MiB), plus `asynchronous_metric_log` and `part_log`.
- No `<ttl>` on those five tables, so they grow without limit. The stock config sets a TTL only on
  a few other logs.

On `labs-clickhouse` (`tan-ng-labs`, 11 days of uptime) on 2026-12-04:

| Table | On disk | Rows |
| --- | --- | --- |
| `system.trace_log` | 4.21 GiB | 175 M |
| `system.text_log` | 2.66 GiB | 72 M |
| `system.metric_log` | 0.90 GiB | 3.9 M |
| `system.part_log` | 0.74 GiB | 8.1 M |
| `system.asynchronous_metric_log` | 0.70 GiB | 1.1 B |
| Kansoku's `analytics.events_raw`, the only app data | 1.5 MiB | 10 K |

The cost is memory, not disk. Merges of these tables use most of the 1.5 GiB cap:

- Tracked memory swung between about 330 MiB and 1.48 GiB every few seconds, with
  `MergesMutationsMemoryTracking` alone at 1.18 GiB. A `metric_log` merge of 26 parts totalling
  only 35 MiB is enough, because each of its ~2,100 columns needs its own buffers.
- About 1,300 `metric_log` merges an hour were logged that day.
- `system.errors` counted 28,027 `MEMORY_LIMIT_EXCEEDED` since start, about 2,500 a day. Whatever
  runs when a merge peaks is refused: two Kansoku runtime queries that day, an operator's read-only
  query, and the first `kansoku-ch-migrate up` of the Kansoku 9bbbe10 upgrade. That last one then
  needed a reconcile under a maintenance fence before it could retry.
- Raising the container's memory limit in the server's `Database` does not help, because the
  1.5 GiB cap is hard-coded, and the cap exists to protect the rest of a small node.

An operator cannot fix this durably from the deployment. The DSL has no field for the server's
config, and the intranet worked around it by hand (below).

## Requested change

Render system-log settings into the managed ClickHouse config, sized for the small nodes Nagare
targets:

1. Give every system log Nagare keeps a `<ttl>`, for example `event_date + INTERVAL 7 DAY DELETE`
   (3 days for high-volume logs). The image's `config.xml` already supports `<ttl>` in each log
   section.
2. Drop `text_log` to `information` or `warning` level, or disable it. The pod's stdout already
   carries the server log.
3. Disable `metric_log` (for example `<metric_log remove="1"/>`), or at least lengthen its
   `collect_interval_milliseconds`. Nagare does not scrape ClickHouse today. If its metrics are
   wanted, ClickHouse's Prometheus endpoint into Nagare's existing metrics stack is a lighter route
   than a 2,100-column table. Its TTL also cannot be added afterwards: on 26.8.28.14,
   `ALTER TABLE system.metric_log MODIFY TTL …` fails with `QUERY_IS_TOO_LARGE` because the table's
   metadata (311,250 bytes) would exceed `max_query_size`. If it is kept, prove that a TTL set
   through the config loads.
4. Set the query and memory profilers to 0 by default (`query_profiler_real_time_period_ns`,
   `query_profiler_cpu_time_period_ns` and `memory_profiler_step` in the default profile, and
   `total_memory_profiler_step`), or bound `trace_log` with a short TTL.
5. Make the config change a reviewed server update that restarts the pod. Document that tables
   already grown should be emptied once with `TRUNCATE TABLE system.<log> SYNC`, since a TTL added
   later applies only as parts merge.

A per-server override in the DSL would also help, but the defaults matter more: every managed
ClickHouse server degrades this way after a few days.

## Workaround in use

On 2026-12-04 at 05:55 UTC the intranet ran, as the server's default user:

- `TRUNCATE TABLE system.<t> SYNC` for `trace_log`, `text_log`, `metric_log`, `part_log` and
  `asynchronous_metric_log`. System logs went from 9.21 GiB to 66 MiB.
- `ALTER TABLE system.<t> MODIFY TTL event_date + INTERVAL 7 DAY SETTINGS
  materialize_ttl_after_modify = 0` on all thirteen `*_log` tables with `event_date`. Twelve
  took it; `metric_log` refused, as described above.

ClickHouse recreates a system log table when its structure changes, for example on an upgrade, so
these TTLs can be lost. `metric_log` and the trace-level `text_log` will grow back.

## Related

- [Configure vmagent for small nodes](configure-vmagent-for-small-nodes.md) (IR-62): the same
  small-node sizing concern for metrics collection.
- [Give each app database reviewed resource limits](per-app-database-resource-limits.md) (IR-32):
  per-user ceilings, which cannot stop server-wide background merges.
