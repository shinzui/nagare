---
id: 294
slug: bound-clickhouse-system-logs-and-profilers-on-managed-servers
title: "Bound ClickHouse system logs and profilers on managed servers"
kind: exec-plan
created_at: 2026-12-04T19:40:12Z
intention: "intention_01m918z2d3e9zasfvwha9djb26"
provenance:
  created_by:
    model: "claude-fable-5-2"
    harness: "claude-code"
    at: 2026-12-04T19:40:12Z
  revisions:
    - model: "claude-fable-5-2"
      harness: "claude-code"
      at: 2026-12-04T20:08:31Z
      mode: "update"
      note: "Bound the server's file log and add the per-server clickhouseLogs field; both re-proven on the 26.8 image"
    - model: "claude-opus-5-6"
      harness: "claude-code"
      at: 2026-12-22T05:43:45Z
      mode: "implement"
      note: "Implemented the clickhouse field, the smoke step and the documentation"
---

# Bound ClickHouse system logs and profilers on managed servers

This ExecPlan is a living document. Progress holds the deliverables with pass/fail evidence and
the Decision Log holds dated decisions that change scope or design (operator decision,
2026-10-10). It implements
[IR-63](../improvement-requests/bound-clickhouse-system-logs-on-small-servers.md) and takes its
four acceptance criteria (AC-1 to AC-4) as its own. The operator added three things on 2026-12-04:
the server's file log is bounded too, the log defaults are configurable per server, and so is
the memory cap.


## Purpose / Big Picture

A ClickHouse server that Nagare manages is capped at 1.5 GiB of memory, but it still runs the
image's stock *system logs*: tables in the `system` database, such as `system.metric_log` and
`system.text_log`, that the server fills with its own metrics, traces and log lines. The stock
settings suit a large dedicated server. None of the busy logs expires its rows, the server log is
copied into a table at trace level, and one of them (`metric_log`) has about 2,100 columns. On the
operator's intranet, after 11 days, these tables held 9 GiB beside 1.5 MiB of application data.
The server's background merges of them (ClickHouse continuously combines the small files a table
is written in, and a merge buffers every column) used most of the 1.5 GiB and hit the cap about
2,500 times a day. Whatever ran at that moment was refused: application queries, an operator's
read-only query, and a schema migration that then needed manual recovery. The image also writes
its server log at trace level to a file inside the container, up to ten files of 1000M.

After this change the configuration file Nagare renders for a ClickHouse server, by default,
turns off the two logs that cause the damage (`metric_log` and `trace_log`), writes `text_log`
and the file log at information level, keeps at most four 100M files of the file log, and gives
every remaining system log daily partitions and an expiry of 7 days (3 days for
`asynchronous_metric_log`). A new server is bounded from its first start. An existing server
takes the change through one reviewed update, restarts once, and the user guide names the two
commands that remove the tables it had already grown.

A larger server can raise the cap and take the diagnostics back. A `Database` declaration gains
one field, `clickhouse`, whose default is the small-node behaviour above with the 1.5 GiB cap.
`maxServerMemory` sets the cap. Under `logs`, `metricLog = True` or `traceLog = True` keeps that
log, still with daily partitions and the 7-day expiry, and `level` chooses how verbose `text_log`
and the file log are:

```haskell
    , clickhouse =
        defaultClickHouseServer
          & #maxServerMemory .~ fourGiB        -- from mkClickHouseMemoryMiB 4096
          & #logs . #metricLog .~ True
          & #logs . #level .~ LogDebug
```

Observable outcome: on a server created or updated by the new `nagarectl` with the default,
this query, run as the server's administrator, prints an empty list, `system.metric_log` and
`system.trace_log` do not exist, neither `system.text_log` nor the file log holds a debug or
trace line, and `system.errors` has no `MEMORY_LIMIT_EXCEEDED` row:

```sql
SELECT groupArray(name) FROM system.tables
WHERE database = 'system' AND engine LIKE '%MergeTree' AND name LIKE '%\_log'
  AND engine_full NOT LIKE '% TTL %'
```


## Progress

- [x] M1: `Database` carries `clickhouse`, the loader and emitter round-trip it, and the
  renderer produces the two proven configurations. The default ClickHouse StatefulSet golden's
  `nagare.dev/config-digest` is `c310ed6c41344a87746ca915373232cd33435ba722b6bc215dba550b5275f9eb`
  and the new larger-server golden's (4 GiB cap, both logs, trace level) is
  `2b6c067105bb7464a96017904df218594f304841210c3e54007f8d5976b4ba75`.
  A `clickhouse` key on a PostgreSQL or Redis database is refused at load, and so is a cap below
  512 MiB. No
  Postgres or Redis golden moves. `just gate-commit` is green.
  Done 2026-12-21, commit 79f2c297: both digests match, and `just mutation-check` selects none of
  the 222 records.
- [ ] M2: The native proof passes on a `mode=local` context with the packaged `nagarectl`:
  `just local-app-database-smoke <context>` updates an existing `smoke-ch` (or creates one), and
  drops the log tables the update left behind, and its new step 8c shows no system log without a
  TTL, no `metric_log` or `trace_log`, no debug or trace line in `text_log` or the file log, no stale log table after the documented cleanup, and
  no `MEMORY_LIMIT_EXCEEDED`. The run ends in `app-database smoke: PASS`.
  Partial, 2026-12-21, on local context `ep40` with the CLI packaged at 1e0ab1a8. All of this
  plan's own checks pass: the reviewed update of a 19-day-old `smoke-ch`, 13 stale tables dropped,
  and step 8c. The last refusal at the server cap was two seconds before the drop; 61 seconds after
  8b's restart there were none, the system logs held 2.28 MiB, and the largest merge of the last
  five minutes peaked at 26 MiB. The `PASS` came from a run resumed at 8a: steps 7c and 8 (EP-290's
  chain ingestion and `server status` grading) failed because that context holds more than 1,000
  backup objects per server, which the local listing refuses. Remaining: those two steps on a
  fresh local context.
- [x] M3: `docs/user/managed-databases.md` describes the bounded logs, the
  `clickhouse` field, the one-time update of an existing server and the cleanup commands; the examples and
  the guide's declaration carry the new field; IR-63 is `in-progress`; `just gate-fast` is green
  and the work is landed with `just land`.
  Done 2026-12-21: `just gate-fast` is green at 6f0cbe46; landed with the commit that records this.
- [x] Intranet (release work, needs the operator's go-ahead): `labs-clickhouse` on `tan-ng-labs`
  takes the configuration through a reviewed `db create` update, its stale tables are dropped,
  and one hour later `system.errors` has no `MEMORY_LIMIT_EXCEEDED`. IR-63 is then `completed`.
  Done 2026-12-22 on v0.34.0 (tx-3d3c748f): the review held the ConfigMap and StatefulSet updates
  only. 23 old log tables were dropped, `trace_log` by name because a hand-set TTL hid it from the
  guide's query. The 8 refusals since the restart all predate the end of the drop; 61 minutes after
  the restart there were no more, and the system logs held 2.85 MiB against about 4.5 GiB before.


## Surprises & Discoveries

- The update alone does not stop the refusals: the server keeps merging the old, unwritten
  `metric_log`. On `ep40`, whose `smoke-ch` had run for 19 days on the stock logs, the old table
  (28 parts, 191 MiB) failed its merge at the 1.5 GiB cap 112 times in the first 95 seconds after
  the update (`system.errors`; every failed merge names that table's UUID). Run C missed it
  because its tables were minutes old. So the cleanup comes directly after the update: in the
  smoke script's step 1 instead of 8c, and in the user guide as a required step.


## Decision Log

- Decision: The stale tables are dropped directly after the update, not at leisure. The smoke
  script drops them in step 1, and step 8c only asserts. Nagare still does not drop them itself.
  Rationale: The finding above. After step 8b's restart the merge of an old `metric_log` would
  resume and fill `system.errors` again, so a drop in 8c could not prove AC-3.
  Date: 2026-12-21

- Decision: By default, remove `metric_log` and `trace_log`; keep every other system log with
  daily partitions and a 7-day expiry (`asynchronous_metric_log`: 3 days); write `text_log` at
  `information`.
  Rationale: `metric_log` is the memory problem. On the 26.8 image a merge of 6 parts holding 46
  rows (352 KiB) peaked at 73 MiB, against 14 MiB for a 6-part merge of `text_log` or `query_log`
  (`system.part_log.peak_memory_usage`, Context and Orientation). Nothing in Nagare reads it.
  `trace_log` was the largest table on the intranet (4.21 GiB) and is written only by the
  profilers. The other logs record events an operator looks up after the fact (queries, parts,
  backups, errors) and are narrow, so they are kept and bounded. Daily partitions let an expired
  day be dropped as whole files instead of being rewritten by a merge; the stock configuration
  does the same for its one short-lived log, `asynchronous_insert_log`.
  Date: 2026-12-04

- Decision: The defaults are configurable per server through one new `Database` field,
  `clickhouse :: ClickHouseServer`, holding the memory cap (`maxServerMemory`) and the log knobs
  (`logs`: `metricLog`, `traceLog` and `level`). The 7-day and 3-day expiries, the daily
  partitions and the file log's rotation are not knobs. This replaces the first draft's decision
  to add no override.
  Rationale: Operator requests, 2026-12-04: bigger servers must be able to add the logs back,
  and the cap must be configurable with them, because `metric_log` under a 1.5 GiB cap is
  IR-63's failure. One field for everything ClickHouse-specific means one addition to every
  declaration, not two. The log knobs are exactly what the default takes away. A log that is
  added back stays bounded, so no setting of the field can reproduce IR-63's unbounded growth. A new field on a record
  follows the precedent of v0.8.0 and v0.9.0: a config that builds the record with record syntax
  adds the field. The field is emitted in the declaration's JSON only when it differs from the
  default, so existing declarations and their digests are unchanged.
  Date: 2026-12-04

- Decision: The server's file log is bounded by the same file: its level follows
  `clickhouse.logs.level` (default `information`) and it rotates at 100M with 3 archived files.
  This replaces the first draft's decision to leave it alone.
  Rationale: Operator request, 2026-12-04. The image writes the log at trace level to
  `/var/log/clickhouse-server/clickhouse-server.log` inside the container, not to the pod's
  stdout as IR-63 assumed, rotated at 1000M with 10 files: up to about 10 GiB of the node's
  ephemeral storage. One level for the table and the file keeps the field small; ClickHouse
  raises the root logger to the table's level anyway.
  Date: 2026-12-04

- Decision: The profiler settings are left at the image's values. AC-2's "the profilers do not
  fill `trace_log`" is met by the table not existing, or by its expiry when an operator keeps it.
  Rationale: The query profiler periods (`query_profiler_real_time_period_ns`,
  `query_profiler_cpu_time_period_ns`, `memory_profiler_step`) are profile settings. They live in
  the users configuration (`/etc/clickhouse-server/users.d/`), a second file, while
  `ServerConfig` mounts exactly one. With `trace_log` removed the profilers have no table to
  write to, so a second mounted file would change nothing observable; an operator who sets
  `traceLog = True` wants the profilers' output.
  Date: 2026-12-04

- Decision: The user guide tells the operator to `DROP` the stale tables of an existing server.
  It does not say `TRUNCATE`, although AC-4's verification text names `TRUNCATE`. Nagare does not
  drop them itself.
  Rationale: Proven on the image (Run C below). When a system log's configured partitioning or
  expiry differs from its existing table, ClickHouse renames the old table to `<name>_0` and
  creates a new one, and the table of a removed log stays as it is. The grown data therefore ends
  up in tables the server no longer writes or expires; truncating the live tables would remove
  nothing. Dropping an operator's diagnostic history is a destructive act on a database server,
  so it stays a documented command the operator runs, not a side effect of an update.
  Date: 2026-12-04

- Decision: The cap is a whole number of MiB, at least 512, with 1536 (today's 1.5 GiB) as the
  default. `mark_cache_size` is not a knob: it is one sixth of the cap, rounded down. Nagare does
  not compare the cap with the container's memory limit.
  Rationale: One sixth reproduces today's pair exactly (1,610,612,736 and 268,435,456 bytes), so
  the default rendering is unchanged and a larger cap gets a proportionate mark cache without a
  second setting. 512 MiB is twice the default mark cache; below it the server cannot do useful
  work. The DSL's `Quantity` is kept as Kubernetes text and has no conversion to bytes, so a
  check against `resources.memoryLimit` would need one; the user guide says to set the container
  limit above the cap, as it already does.
  Date: 2026-12-04

- Decision: The ConfigMap name (`nagare-db-<name>-mem`) and its key (`low-memory.xml`) are kept.
  Rationale: Renaming the ConfigMap or its key would retire and recreate reviewed resources for
  no gain (the same decision as EP-209).
  Date: 2026-12-04

- Decision: The native run confirms the default only. The larger-server configuration is pinned
  by its golden's digest against the bytes proven on the image.
  Rationale: Size the ceremony to the risk (operator, 2026-11-17). The override changes which
  proven sections are rendered, which a pure test decides; a second native server would prove
  nothing the image runs (F and G) did not.
  Date: 2026-12-04

- Decision: The intranet rollout is release work, not this plan's acceptance. The plan completes
  on the image proof, the goldens and the local native run.
  Rationale: Operator rule of 2026-10-10 (a release proves the full gate, the EP-172 rehearsal
  and the intranet upgrade); cloud mutations need the operator's go-ahead. AC-3's one-hour idle
  observation is only meaningful on a server old enough to merge, which is the intranet's.
  Date: 2026-12-04


## Outcomes & Retrospective

(To be filled at completion.)


## Context and Orientation

**Terms.** A *managed database server* is a single-replica StatefulSet that `nagarectl db create`
provisions from a typed `Database` declaration. A *system log* is a table in ClickHouse's
`system` database whose name ends in `_log`; each is configured by a section of the same name in
the server's configuration, where `<ttl>` sets an expiry and `<partition_by>` sets how the table
is split into partitions. The *file log* is the server's ordinary text log, configured by the
`<logger>` section (`<level>`, and `<size>` and `<count>` for rotation). A *part* is one
immutable set of files of a table; a *merge* combines parts in the background. A file in
`/etc/clickhouse-server/config.d/` is merged over the image's
`/etc/clickhouse-server/config.xml`: a section with the attribute `remove="1"` deletes the stock
section, and any other section is merged element by element. A *review* is a saved plan applied
with `nagarectl inventory apply DIR --yes`.

**The declaration.** `cli/nagare-dsl/src/Nagare/Dsl/Database.hs` holds the `Database` record
(`name`, `logicalKey`, `engine`, `version`, `namespace`, `size`, `resources`, `retention`). It
has no hidden constructor: operators build it with record syntax in a config file such as the
intranet's `databases/nagare/ClickHouse.hs` (in `mori://tan/tan-ng-labs`), and
`nagarectl db create <engine> <name>` without `--config` builds one from flags in
`buildDatabase` (`cli/nagarectl/src/Nagare/Database/Create.hs`). A config file prints the
declaration as JSON with `emitDatabase`; `databaseJSON` in
`cli/nagare-dsl/src/Nagare/Dsl/Config.hs` is the encoder, and `JsonDatabase`, its `FromJSON`
instance and `toDatabase` in `cli/nagare-dsl/src/Nagare/Dsl/Load/Database.hs` are the decoder.
An optional key is emitted only when set (`logicalKey` is the model) and read with `.:?`. The
round-trip tests are in `cli/nagare-dsl/test/Spec.hs` (`clickhouse database round-trips`).

**Where the configuration is rendered.** The same `Database.hs` holds
`engineMemoryConfig :: Engine -> Maybe Text`, the text of the one configuration file Nagare gives
ClickHouse. Today it sets `max_server_memory_usage` (1.5 GiB), `mark_cache_size` and
`access_control_improvements.enable_read_write_grants`. `databaseServerConfig :: Database ->
Maybe ServerConfig` wraps it in a `ServerConfig` (`file = "low-memory.xml"`, mounted at
`/etc/clickhouse-server/config.d/low-memory.xml`); nothing else calls `engineMemoryConfig`.
`cli/nagare-dsl/src/Nagare/Dsl/Database/Render.hs` puts the text in the ConfigMap
`nagare-db-<name>-mem` (`configMapValue`), mounts it with `subPath`, and stamps the
StatefulSet's pod template with the annotation `nagare.dev/config-digest`, the SHA-256 of the
text (`configDigest` in `statefulSetValue`). Kubernetes never updates a `subPath` file in a
running container, so that annotation is what makes a configuration change replace the pod. The
goldens are `cli/nagare-dsl/test/golden/db-clickhouse.configmap.yaml` and
`db-clickhouse.statefulset.yaml`, checked by the `goldenVsString` cases in
`cli/nagare-dsl/test/Spec.hs` from the value `clickhouseDb`.

**How an existing server takes a changed rendering.** Through one reviewed update of that server:
`nagarectl db create clickhouse <name> ...` on an accepted server plans exactly its ConfigMap and
StatefulSet ("For a standard create or update" in `docs/user/managed-databases.md`). A release
transition does not touch database servers (EP-209's Decision Log,
`docs/plans/209-keep-the-clickhouse-migration-file-grant-write-only-across-a-server-restart.md`).

**The native proof.** `scripts/local-app-database-smoke.sh`, run as
`just local-app-database-smoke <context>`, exercises a ClickHouse server `smoke-ch` on a
`mode=local` k3d context with the packaged `nagarectl`. Its step 1 creates the servers, and
updates a `smoke-ch` left by an earlier `nagarectl` when its pod template has no
`nagare.dev/config-digest` (the BUG-7 branch). Its helpers are `n` (a `nagarectl` call that saves
its review once per run), `apply`, `ch_admin "<sql>"` (SQL as the server's administrator),
`expect LABEL GOT WANTED`, `fail` and `log`. Steps are named in `DRILL_STEPS` and guarded by
`step_on <name>` (`scripts/lib/drill.sh`), so a rerun resumes at the step that failed. Step 8b
restarts `smoke-ch` through review; `drill_passed` and `echo "app-database smoke: PASS"` end the
script.

**What was proven before this plan was written.** On 2026-12-04, on
`clickhouse/clickhouse-server:26.8` (26.8.52.10, arm64, Docker on Colima), with the configuration
file copied in by `docker cp` and `SYSTEM FLUSH LOGS` used to make the server create every log
table. Runs B and C used the default configuration below without its `<logger>` section; Run D
repeated Run B's checks with it.

```text
Run A  today's low-memory.xml, fresh volume:
       17 of 22 *_log MergeTree tables have no TTL, among them metric_log, trace_log, text_log,
       part_log, asynchronous_metric_log and query_log; metric_log has 2,122 columns; text_log
       holds Debug and Trace rows; trace_log fills while idle; the pod's stdout has 6 lines and
       the file log grows at trace level.
       Forced merges, system.part_log: metric_log 6 parts, 46 rows, 352 KiB: peak 73.17 MiB;
       text_log 6 parts, 9,016 rows: 13.97 MiB; query_log 6 parts: 13.05 MiB.
Run B  bounded logs, fresh volume: the server starts; after a workload (inserts, a query, a
       failing query, a query with an OpenTelemetry trace parent) and a flush, every *_log
       MergeTree table has PARTITION BY event_date and TTL event_date + toIntervalDay(7)
       (asynchronous_metric_log 3; opentelemetry_span_log on finish_date); metric_log and
       trace_log do not exist; text_log holds Information, Warning and Error only.
Run C  bounded logs on Run A's volume: user data intact; every existing log table is renamed
       <name>_0 (20 tables) and a new bounded one created; metric_log and trace_log stay,
       unwritten. DROP TABLE system.<name> SYNC for the 22 stale tables succeeds; after a second
       restart none comes back, the query in Purpose prints [], and system.errors has no
       MEMORY_LIMIT_EXCEEDED.
Run D  the default configuration, fresh volume: "Logging information to
       /var/log/clickhouse-server/clickhouse-server.log"; the file holds no <Debug> or <Trace>
       line; text_log holds Information and Warning; the query in Purpose prints []; metric_log
       and trace_log do not exist.
Run F  both logs kept and trace level, at the default cap, on a volume first started with today's file: metric_log and
       trace_log are recreated with PARTITION BY event_date and TTL event_date +
       toIntervalDay(7) and are written (the old ones become metric_log_0 and trace_log_0);
       text_log holds Debug and Trace again; "Logging trace to ..."; the query in Purpose
       prints [].
Run G  the larger-server configuration (4 GiB cap, both logs, trace level), fresh volume:
       system.server_settings shows max_server_memory_usage 4294967296 and mark_cache_size
       715827882; the query in Purpose prints []; the cleanup query in Concrete Steps lists
       nothing.
```

Run F answers IR-63's open point: an expiry on `metric_log` set through the configuration loads,
although `ALTER TABLE system.metric_log MODIFY TTL` fails on the intranet with
`QUERY_IS_TOO_LARGE`. The intranet's server (26.8.28.14) had its five large tables truncated and
twelve given a TTL by hand on 2026-12-04; those tables still have monthly partitions, so the
update renames them `_0` as well.

**The two proven configurations.** The default, `clickhouse = defaultClickHouseServer`, with
two-space indentation and a final newline (3,554 bytes, SHA-256
`c310ed6c41344a87746ca915373232cd33435ba722b6bc215dba550b5275f9eb`):

```xml
<clickhouse>
  <max_server_memory_usage>1610612736</max_server_memory_usage>
  <mark_cache_size>268435456</mark_cache_size>
  <access_control_improvements>
    <enable_read_write_grants>true</enable_read_write_grants>
  </access_control_improvements>
  <logger>
    <level>information</level>
    <size>100M</size>
    <count>3</count>
  </logger>
  <metric_log remove="1"/>
  <trace_log remove="1"/>
  <text_log>
    <level>information</level>
    <partition_by>event_date</partition_by>
    <ttl>event_date + INTERVAL 7 DAY DELETE</ttl>
  </text_log>
  <asynchronous_metric_log>
    <partition_by>event_date</partition_by>
    <ttl>event_date + INTERVAL 3 DAY DELETE</ttl>
  </asynchronous_metric_log>
  <opentelemetry_span_log>
    <engine>ENGINE = MergeTree PARTITION BY finish_date ORDER BY (finish_date, finish_time_us) TTL finish_date + INTERVAL 7 DAY DELETE</engine>
  </opentelemetry_span_log>
  <query_log>
    <partition_by>event_date</partition_by>
    <ttl>event_date + INTERVAL 7 DAY DELETE</ttl>
  </query_log>
  ... the same three-line section for each remaining log, in this order ...
</clickhouse>
```

The sections from `query_log` on, each with the `partition_by` and 7-day `ttl` shown, are, in
order: `query_log`, `query_thread_log`, `query_views_log`, `part_log`,
`background_schedule_pool_log`, `error_log`, `instrumentation_trace_log`, `query_metric_log`,
`iceberg_metadata_log`, `delta_lake_metadata_log`, `crash_log`, `processors_profile_log`,
`asynchronous_insert_log`, `backup_log`, `s3queue_log`, `blob_storage_log`,
`aggregated_zookeeper_log`, `zookeeper_log`, `zookeeper_connection_log`. With `metric_log` and
`trace_log` these are all the log sections of the 26.8 image's `config.xml`.
`opentelemetry_span_log` is special because the stock section gives a whole `<engine>` and the
table has no `event_date`.

The field changes four places and nothing else. `maxServerMemory` is written in bytes into
`<max_server_memory_usage>`, and one sixth of it, rounded down, into `<mark_cache_size>`.
`logs.level` is written, as its lowercase token, into both `<logger><level>` and
`<text_log><level>`. `logs.metricLog = True` replaces the line `<metric_log remove="1"/>`, in
the same position, by the common three-line section named `metric_log`; `logs.traceLog = True`
does the same for `trace_log`. The larger-server configuration (4096 MiB, so 4294967296 and
715827882; `metricLog = True`, `traceLog = True`, `level = LogTrace`) is 3,737 bytes with
SHA-256 `2b6c067105bb7464a96017904df218594f304841210c3e54007f8d5976b4ba75`.

**ADRs.** No ADR governs the content of the ClickHouse configuration file.
[ADR 30](../adr/0030-app-databases-are-reviewed-tenants-of-a-shared-server.md) records, as a
consequence, that a pod-template change restarts existing ClickHouse servers once on their next
reviewed apply; this plan relies on that path and does not change it.
[ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md) says
native runs only confirm: here there is no interpreter for the engine's own configuration, so the
image proof above stands in for it and the local run confirms. No ADR needs to change.


## Plan of Work

### M1: The field, its codec and the rendering

In `cli/nagare-dsl/src/Nagare/Dsl/Database.hs` add and export the types below and a
`clickhouse :: !ClickHouseServer` field at the end of `Database`. Replace
`engineMemoryConfig` by `clickHouseServerConfig :: ClickHouseServer -> Text`, which returns the
text described in Context and Orientation, and have `databaseServerConfig` pass it
`db ^. #clickhouse`. Build the text from data, not from one long literal: the fixed settings,
the logger, the two optional logs, the three special sections, and the ordered list of logs that
take the common section. Update the module's comments to say what the file does and why (the
cap, the grant setting, and the logs, citing IR-63).

```haskell
-- | How verbose a ClickHouse server's text_log table and file log are.
data ClickHouseLogLevel = LogWarning | LogInformation | LogDebug | LogTrace
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

-- | "warning", "information", "debug", "trace": ClickHouse's own level names.
clickHouseLogLevelToken :: ClickHouseLogLevel -> Text
parseClickHouseLogLevel :: Text -> Maybe ClickHouseLogLevel

-- | The diagnostics a ClickHouse server keeps about itself. Every kept system
-- log has daily partitions and expires; this record only chooses which of the
-- costly ones exist and how verbose the server is.
data ClickHouseLogs = ClickHouseLogs
  { metricLog :: !Bool
  -- ^ Keep system.metric_log (about 2,100 columns, one row a second).
  , traceLog :: !Bool
  -- ^ Keep system.trace_log, which the query and memory profilers fill.
  , level :: !ClickHouseLogLevel
  }
  deriving stock (Generic, Eq, Show)

-- | Sized for a small shared node: neither log, information level.
defaultClickHouseLogs :: ClickHouseLogs
defaultClickHouseLogs = ClickHouseLogs {metricLog = False, traceLog = False, level = LogInformation}

-- | The server's max_server_memory_usage, in MiB. At least 512.
newtype ClickHouseMemory = ClickHouseMemory Int
  deriving stock (Generic, Eq, Ord, Show)

mkClickHouseMemoryMiB :: Int -> Either Text ClickHouseMemory
clickHouseMemoryMiB :: ClickHouseMemory -> Int

-- | 1536 MiB: the cap EP-43 proved keeps a small node out of memory pressure.
defaultClickHouseMemory :: ClickHouseMemory

-- | What a ClickHouse server's declaration can set beyond the common fields.
-- Ignored by the renderer for other engines; the loader refuses it there.
data ClickHouseServer = ClickHouseServer
  { maxServerMemory :: !ClickHouseMemory
  -- ^ The mark cache is one sixth of it. Keep the container's memory limit above it.
  , logs :: !ClickHouseLogs
  }
  deriving stock (Generic, Eq, Show)

defaultClickHouseServer :: ClickHouseServer
defaultClickHouseServer = ClickHouseServer {maxServerMemory = defaultClickHouseMemory, logs = defaultClickHouseLogs}
```

In `cli/nagare-dsl/src/Nagare/Dsl/Config.hs`, `databaseJSON` emits a `clickhouse` object
(`maxServerMemoryMiB`, and `logs` with `metricLog`, `traceLog` and `level` as its token) only
when the field differs from `defaultClickHouseServer`. In
`cli/nagare-dsl/src/Nagare/Dsl/Load/Database.hs`, `JsonDatabase` reads the key with `.:?`;
`toDatabase` defaults it, refuses an unknown level or a cap below 512 with
`MarshalError "clickhouse"`, and refuses a present key on an engine other than ClickHouse with a
message that names the engine. Re-export the new names wherever `Database (..)` is
re-exported for config authors.

Every place that builds a `Database` with record syntax then fails to compile; give each
`clickhouse = defaultClickHouseServer`, except code that copies an existing declaration, which
carries the field over. `buildDatabase` takes the default: `db create` without `--config` has no
flag for it, and the user guide says that a server declared in a config file is updated with the
same `--config`.

In `cli/nagare-dsl/test/Spec.hs`: `clickhouseDb` takes the default. Add a value with every knob
changed (4096 MiB, `metricLog = True`, `traceLog = True`, `level = LogTrace`), a round-trip case
for it, a case that the default's emitted JSON has no `clickhouse` key, a case that the key on a
PostgreSQL database is refused, a case that `mkClickHouseMemoryMiB 511` is refused, and two
goldens for it,
`test/golden/db-clickhouse-logs.configmap.yaml` and `db-clickhouse-logs.statefulset.yaml`.
Re-accept the ClickHouse goldens and read the diff. The default ConfigMap golden gains the
sections; the default StatefulSet golden changes in one line, the digest annotation. Each digest
must be the SHA-256 given in Progress; if it is not, the rendered bytes differ from what was
proven, so fix the rendering, not the expectation. No Postgres or Redis golden changes.

### M2: The native proof

In `scripts/local-app-database-smoke.sh`, step 1: beside the BUG-7 branch, update an existing
`smoke-ch` when its ConfigMap does not yet hold the new sections, with the same
`n db create clickhouse smoke-ch ...` line, and log it. The test is that
`kubectl -n "$NS" get configmap nagare-db-smoke-ch-mem -o jsonpath='{.data.low-memory\.xml}'`
does not contain `<logger>`. The existing rollout wait follows. Then
run `SYSTEM FLUSH LOGS`, list the stale tables with the query the user guide documents, drop each
with `DROP TABLE system.<name> SYNC`, and log how many there were. On a context whose `smoke-ch`
predates this change that is the existing-server path run natively; on a fresh one the list is
empty.

Add a step `8c` after 8b (append it to `DRILL_STEPS` and to the header comment), before
`drill_passed`. It runs `SYSTEM FLUSH LOGS`, then asserts, with `expect`: the stale list is empty; the query in Purpose prints `[]`; `metric_log` and
`trace_log` do not exist; `text_log` has no row with `level > 'Information'`; the file
`/var/log/clickhouse-server/clickhouse-server.log` in `smoke-ch-0` has no `<Debug>` or `<Trace>`
line; and `system.errors` has no row named `MEMORY_LIMIT_EXCEEDED`. It logs
`IR-63: system logs and the file log are bounded on smoke-ch`.

Run the script on a bootstrapped `mode=local` context (see `docs/user/local-development.md`)
with the packaged `nagarectl` built from the committed revision. Prefer a context that already
holds a `smoke-ch` from an earlier run, so that the update and the cleanup are both exercised.

### M3: Documentation, the request, and landing

In `docs/user/managed-databases.md`:

- "Declaring a database in `Config.hs`": add the field to the example and one paragraph on
  `clickhouse`, with the bigger-server lines from Purpose and their imports. Say that the field
  is ClickHouse-only, that the container's memory limit must stay above `maxServerMemory`, that
  a kept log still expires after 7 days, and that keeping `metric_log` on a server under the
  default 1.5 GiB cap brings back the refusals this change removes.
- The three places that say the cap is about 1.5 GiB ("Three hard constraints", the
  `resources` bullet and "Constraints and limits") now say it is the default.
- "Constraints and limits": after the "ClickHouse memory" item, what a ClickHouse server keeps
  by default (no `metric_log` or `trace_log`; `text_log` and the file log at information; four
  100M files at most; 7 days for every other system log, 3 for `asynchronous_metric_log`).
- The existing-server path: a server created before this takes it through one reviewed
  `db create` update of that server, with the same `--config` it was declared with, and restarts
  once. ClickHouse then keeps each old log table as `<name>_0` and leaves the old `metric_log`
  and `trace_log` in place; give the two commands that list and drop them (Concrete Steps), and
  say that dropping them deletes that diagnostic history and nothing else.

Add the field to the declarations under `cluster/examples/` that build a `Database`. Run
`just user-documentation-validate`.

Note for the release that carries this plan, under "Changed": a config that builds a `Database`
with record syntax adds `clickhouse = defaultClickHouseServer`; existing ClickHouse servers
take the bounded logs through their own reviewed `db create` update and restart once. The
intranet's declaration is `databases/nagare/ClickHouse.hs` in `mori://tan/tan-ng-labs`.

Set IR-63's `status` to `in-progress` with a line in `docs/improvement-requests/log.md`. It
becomes `completed` with the intranet rollout. Land with `just land` after a green
`just gate-fast` on a clean tree.


## Concrete Steps

All commands run from the repository root.

M1:

```bash
cabal test nagare-dsl-test --project-dir=cli/nagare-dsl --test-options='-p /lickhouse/ --accept'
git status --short cli/nagare-dsl/test/golden/
grep -o 'config-digest: .*' cli/nagare-dsl/test/golden/db-clickhouse.statefulset.yaml \
  cli/nagare-dsl/test/golden/db-clickhouse-logs.statefulset.yaml
just haskell-style-check
just gate-commit
```

Expected: the status names the two modified ClickHouse goldens and the two new
`db-clickhouse-logs` goldens, and the grep prints

```text
cli/nagare-dsl/test/golden/db-clickhouse.statefulset.yaml:config-digest: c310ed6c41344a87746ca915373232cd33435ba722b6bc215dba550b5275f9eb
cli/nagare-dsl/test/golden/db-clickhouse-logs.statefulset.yaml:config-digest: 2b6c067105bb7464a96017904df218594f304841210c3e54007f8d5976b4ba75
```

`just gate-commit` builds the touched packages; the new field reaches `nagare-core`,
`nagare-api-server` and `nagarectl` through their `Database` values, so expect compile errors
there until each has the field. Commit as
`feat(database)!: bound ClickHouse system logs and make them configurable` with a
`BREAKING CHANGE:` footer naming the new field and the trailer
`ExecPlan: docs/plans/294-bound-clickhouse-system-logs-and-profilers-on-managed-servers.md`.
The renderer is not code a mutation record guards; `just mutation-check HEAD origin/master`
should select no record, and if it selects one, run it before landing.

M2:

```bash
NAGARECTL="$(nix build --no-link --print-out-paths "git+file://$PWD?rev=$(git rev-parse HEAD)#nagarectl")/bin/nagarectl"
env -i HOME="$HOME" PATH="$PATH" XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}" \
  NAGARE_SMOKE_CONTEXT=<context> NAGARECTL="$NAGARECTL" scripts/local-app-database-smoke.sh
```

Expected tail:

```text
HH:MM:SS app-database smoke: IR-63: system logs and the file log are bounded on smoke-ch
app-database smoke: PASS
```

The two cleanup commands, as step 1 runs them through `ch_admin` and as the user guide gives
them (run as the server's administrator, for example with
`kubectl -n <namespace> exec <server>-0 -- clickhouse-client --user ... --password ... --query`).
The first lists the tables ClickHouse renamed and any log table that has no expiry, which is
what an old `metric_log` or `trace_log` is; it never lists a bounded table, so it is safe on a
server that keeps those logs:

```sql
SELECT name FROM system.tables
WHERE database = 'system' AND engine LIKE '%MergeTree'
  AND (match(name, '_log_[0-9]+$')
       OR (name LIKE '%\_log' AND engine_full NOT LIKE '% TTL %'));

DROP TABLE system.`<name>` SYNC;  -- once per name the first query printed
```

M3:

```bash
just user-documentation-validate
just gate-fast
just land HEAD
```


## Validation and Acceptance

Required for this plan, by IR-63's criteria and the operator's two additions:

1. AC-1: the default goldens hold the proven configuration and the digest matches (M1); on the
   local server the query in Purpose prints `[]` with no manual `ALTER` (M2).
2. AC-2: on the local server, after the smoke script's own query workload, `system.text_log`
   holds no row below information and `system.trace_log` does not exist (M2).
3. AC-3: on the local server `system.errors` has no `MEMORY_LIMIT_EXCEEDED` at the end of the
   run (M2). The one-hour idle observation is made on the intranet (below).
4. AC-4: on a context whose `smoke-ch` predates the change, the update is a reviewed
   `db create` that changes the ConfigMap and restarts the pod, and the documented commands
   leave no stale table (M2); the user guide names them (M3).
5. The file log: on the local server it holds no debug or trace line (M2), and the rendered
   `<logger>` section carries the 100M size and the count of 3 (M1's golden).
6. Configurable: the larger-server declaration round-trips through its JSON and renders the
   proven bytes (its golden's digest); a `clickhouse` key on a PostgreSQL database and a cap
   below 512 MiB are refused at load; a declaration with the default emits the same JSON as
   before the change (M1).
7. `just gate-fast` is green on the landed commit and `just land` starts the full gate.

On the intranet, with the release that carries the change (release work; ask the operator once
for the whole sequence, since it mutates a cloud context):

1. Add `clickhouse = defaultClickHouseServer` to `databases/nagare/ClickHouse.hs`, upgrade the
   `tan-ng-labs` context to that release, then run the reviewed update of the server:
   `nagarectl db create clickhouse labs-clickhouse --config databases/nagare/ClickHouse.hs ...`
   with the context's recovery options. The review holds exactly the ConfigMap and the
   StatefulSet; the pod restarts once. Each ClickHouse app database still re-plans to
   `no operations`.
2. At once, because the old `metric_log` keeps failing its merges until it is gone: run the
   listing query, record the stale tables and their sizes from `system.parts`, and drop
   them.
3. One hour later: the query in Purpose prints `[]`;
   `SELECT value FROM system.errors WHERE name = 'MEMORY_LIMIT_EXCEEDED'` prints nothing; and
   `SELECT formatReadableSize(sum(bytes_on_disk)) FROM system.parts WHERE database = 'system' AND active`
   is recorded. Then IR-63 is `completed`.


## Idempotence and Recovery

Re-accepting goldens is safe as long as the diff is read. The smoke script resumes at the step
that failed; step 1's drop loop is empty on a second pass. `db create` on an accepted server
is a reviewed update and can be repeated.

The configuration change itself deletes nothing: ClickHouse renames old log tables and keeps
them until an operator drops them, and application databases are untouched (Run C read its rows
back). The file log lives in the container and starts empty with the new pod. Reverting the
commit and re-running the server's update restores the stock logs; the server then renames the
bounded tables to `<name>_1` and starts new unbounded ones. Turning `metricLog` or `traceLog`
off again later leaves that log's bounded table in place, unwritten, until it is dropped.

If the server does not start with the rendered file (a `CrashLoopBackOff` after the update,
with a configuration error in `kubectl logs`), the rendered text differs from the proven one:
compare the ConfigMap with the configuration above. If a later ClickHouse image adds a log
section, step 8c's first assertion names the table without a TTL; add its section to the list.


## Interfaces and Dependencies

- `Nagare.Dsl.Database`: new `ClickHouseLogLevel (..)`, `clickHouseLogLevelToken`,
  `parseClickHouseLogLevel`, `ClickHouseLogs (..)`, `defaultClickHouseLogs`, `ClickHouseMemory`,
  `mkClickHouseMemoryMiB`, `clickHouseMemoryMiB`, `defaultClickHouseMemory`,
  `ClickHouseServer (..)`, `defaultClickHouseServer`; new field `Database.clickhouse`;
  `clickHouseServerConfig :: ClickHouseServer -> Text` replaces `engineMemoryConfig`;
  `databaseServerConfig` keeps its type.
- The declaration's JSON: optional object `clickhouse` with `maxServerMemoryMiB` (integer) and
  `logs`, an object with `metricLog`, `traceLog` (booleans) and `level` (`warning`,
  `information`, `debug` or `trace`), written by
  `Nagare.Dsl.Config.databaseJSON` and read by `Nagare.Dsl.Load.Database`.
- `Nagare.Dsl.Database.Render` is unchanged: `configMapValue` and the
  `nagare.dev/config-digest` annotation already follow `databaseServerConfig`.
- The goldens `cli/nagare-dsl/test/golden/db-clickhouse.{configmap,statefulset}.yaml` and the
  new `db-clickhouse-logs.{configmap,statefulset}.yaml`.
- `scripts/local-app-database-smoke.sh` (step 1's update branch, new step 8c) and
  `scripts/lib/drill.sh`.
- ClickHouse server configuration of the 26.8 line: `remove="1"` on a log section;
  `<partition_by>`, `<ttl>`, `<level>` and `<engine>` inside one; `<logger>` with `<level>`,
  `<size>` and `<count>`. Docker for any re-proof of the image; a `mode=local` k3d context and
  the packaged `nagarectl` for M2.
- No new Haskell dependency.

Revision, 2026-12-04: at the operator's request the plan now bounds the server's file log and
adds a per-server field; both were re-proven on the image (Runs D and F), and the default
configuration and its digest changed with the `<logger>` section. A second revision the same day
made the memory cap configurable in that field, now `clickhouse` (Run G); the default rendering
did not change.
