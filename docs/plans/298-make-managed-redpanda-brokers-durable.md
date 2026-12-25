---
id: 298
slug: make-managed-redpanda-brokers-durable
title: "Make managed Redpanda brokers durable"
kind: exec-plan
created_at: 2026-12-25T15:18:30Z
intention: "intention_01mapwdkezegvsddqzedv5drmz"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2026-12-25T15:18:30Z
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-25T17:04:15Z
      mode: "implement"
      note: "Implement and verify opt-in Redpanda durability and reviewed transitions."
---

# Make managed Redpanda brokers durable

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see
[the friction guide](../../agents/skills/exec-plan/FRICTION.md)).


## Purpose / Big Picture

An application can mark an event as sent as soon as Redpanda acknowledges it. Today a node
crash can erase that event while the application believes it was delivered. Give operators a
durable mode for a single managed broker. With producer acknowledgements set to `acks=all`,
Redpanda must wait for the operating system to flush the batch to persistent storage
(`fsync`) before reporting success. This assumes the storage honors flushes and survives the
crash.

Prove the change on a small disposable node. Inspect a new broker's actual process and topic
settings, then upgrade a broker created by Nagare v0.34.0 through one saved review. Observe
one pod replacement, the same disk and topic positions, and the same records in order.


## Progress

- [x] M1 (2026-12-25). All 597 DSL tests passed, including the unchanged legacy fixture and goldens. Old declarations still render identically, and a typed durable broker round-trips through configuration and renders a tested, fail-closed startup sequence.
- [x] M2 (2026-12-25). All 36 nagarectl shards passed. Help, invalid options, flags and typed previews passed. Planner and adapter tests cover a pinned key, both topic shapes, missing evidence, lost reply, failed readiness and a replacement UID. The commit gate passed.
- [x] M3 (2026-12-25). Two local runs passed, including `s1225171949` with packaged v0.34.0 and `f07add0f`. Both histories ran v26.1.8 with one core, 1G broker memory and a 1536Mi limit. The final drill also refused an omitted-mode downgrade and an owned preview. The command audit passed.
- [x] M4 (2026-12-25). The packaged CLI previewed the checked-in `events` example as durable with no writes. Strict validation passed for 48 user concepts and two guides. ADR 28 records the single-node contract. `just gate-fast HEAD` passed at `c466dd64` for nagarectl, the DSL and the API server.

## Surprises & Discoveries

2026-12-25. Before the change the durable JSON regression failed with
`durable request started dev-container`. The pinned image runs as UID 101, includes
`timeout` and can write its default configuration. Setting developer mode false with
`rpk` omits the false field on disk. Require explicit false from the loaded node
configuration and Admin API in the drill. On v26.1.8 the startup log reports
`redpanda.developer_mode:0` and the node API reports a JSON boolean. The cluster
query returns `Bad Request, Unknown property {developer_mode}`. The cache
query emits a quoted string and the topic uses `DEFAULT_CONFIG`.

2026-12-25. Both packaged CLIs refused a combined first broker and topic review
with `observation-unavailable` because topic inspection runs inside the pod.
See [FRIC-31](../friction-log/31-fresh-broker-review-cannot-observe-a-topic-before-its-pod-exists.md).

## Decision Log

2026-12-25. Create each standalone broker without topics first and add the topic
after readiness in a second saved review with the same binary. This preserves
topic observation and ownership checks on both versions. The transition itself
must still have exactly one write.

2026-12-25. Keep development as the default for new and legacy declarations. A silent default
change would restart existing installations on an ordinary replan. Make durability explicit
and recommend it for event streams.
Require separate review for any mode change and refuse to weaken an accepted durable broker
through omission.

2026-12-25. Use the broker-wide `write_caching_default=false` route allowed by
[IR-69](../improvement-requests/make-managed-redpanda-brokers-durable.md). Manage it in the
reviewed pod startup so it also applies on previously initialized storage. This covers topics that
inherit the default, including future topics. Nagare has no per-topic cache overrides. Leave
topic shape and the retention-only update protocol intact.


## Outcomes & Retrospective

2026-12-25. Fresh and migrated brokers reported developer mode off, no bypass
in the running process, cache default false and inherited `write.caching false`
on `jobs`. The v0.34.0 baseline had bypass enabled and both settings true.
The local `ep40` drill recorded one StatefulSet update, generation 1 to 2, one
pod replacement and zero container restarts. Controller, Service and claim UIDs
and volume `pvc-22697839-c0b0-4389-85de-c2f5330607bb` were unchanged.
Partition 0 retained high watermark 3 and identical records at offsets 0–2.
The next `acks=all` write landed at 3. Both unchanged plans had zero operations.
Private evidence is under the drill's state home in
`nagare/broker-durability-smoke/ep40/drill/runs/s1225171949`.

[FRIC-31](../friction-log/31-fresh-broker-review-cannot-observe-a-topic-before-its-pod-exists.md)
was accepted. The two-stage setup keeps the live topic ownership check.

The drill confirmed startup and record continuity on a clean rollout. The flush
guarantee still requires `acks=all`, inherited uncached writes and surviving
storage that honors flushes. No power failure was simulated. The broker guide
covers these limits and the reviewed migration. Release and downstream rollout
remain separate work.


## Context and Orientation

This is a standalone follow-up to [MasterPlan 15](../masterplans/15-cluster-messaging-broker-for-nagare.md).
That work established an internal Kafka-compatible service and demonstrated that records survive
a pod restart. The host's memory survives that test. IR-69 observed a running v26.1.8 broker
with `--unsafe-bypass-fsync=true`, developer mode and cached writes enabled. Removing only
one of these shortcuts leaves a gap. A single replica has no second copy. This work covers a
surviving disk, not disk loss, replication, backups, exactly-once processing or an upgrade of a
real installation.

A broker stores named streams called topics. A partition is an ordered part of a stream. An
offset is a record's position in that partition and the high watermark is the boundary after
the last committed offset. Kubernetes runs the broker container in a pod. A StatefulSet
maintains one such pod under a stable name, a Service gives it a stable network address and a
persistent volume claim (PVC) keeps its data volume attached across pod replacements.

At repository revision `90461684`, the Haskell configuration library (DSL) defines `Broker`,
`BrokerSizing`, `BrokerTopic` and the existing v26.1.8 image default in
`cli/nagare-dsl/src/Nagare/Dsl/Broker.hs`. The default process uses one core and `1G` of
memory. A container memory limit is separate and absent by default. In
`cli/nagare-dsl/src/Nagare/Dsl/Broker/Render.hs`, `renderBroker` returns the PVC, Service
and StatefulSet in that order. The local `redpandaCommand` in `redpandaContainer` always uses
`/usr/bin/rpk redpanda start --mode dev-container`. Only `/var/lib/redpanda/data` is mounted
on the PVC. `rpk` is the Redpanda administration program.

Two details govern the implementation. The v26.1.8 startup code in
`mori://redpanda-data/redpanda`, project-relative path
`src/go/rpk/pkg/cli/redpanda/start.go` (artifact-level URI pending), lines 152–171 and
914–944, selects development defaults from the loaded configuration **before** processing
`--set`. Omitting the mode or appending a late false value alone cannot prove safe startup.
Also, an existing cluster can keep its configuration on the PVC. The
[broker properties](https://docs.redpanda.com/streaming/26.1/reference/properties/broker-properties/#developer_mode)
place `developer_mode` on the node. The
[cluster properties](https://docs.redpanda.com/streaming/26.1/reference/properties/cluster-properties/#write_caching_default)
describe `write_caching_default` as a string setting that can change without another restart.
[Topic configuration](https://docs.redpanda.com/streaming/26.1/develop/manage-topics/config-topics/)
allows a topic to override it. Test the effective topic value as well as the cluster default.

The inventory is Nagare's record of declared resources, ownership and reviewed changes.
`compileStandaloneBroker` in `cli/nagarectl/src/Nagare/Inventory/DataService.hs` binds the
three rendered objects to stable identities and content digests (fingerprints of their bytes).
`compileBrokerTopics` in `cli/nagare-dsl/src/Nagare/Resource/Broker.hs` orders retained topics
after the StatefulSet. Inventory's existing `Durable recovery` protects data ownership.
It says nothing about flushes. Topic operations in
`cli/nagarectl/src/Nagare/Inventory/Adapters/Broker.hs` and
`cli/nagarectl/src/Nagare/Inventory/Adapters/BrokerRuntime.hs` inspect the broker, create
topics and change explicit retention. Keep those rights unchanged.

[ADR 3](../adr/0003-package-the-typed-config-runtime-with-nagarectl.md) puts the matching
configuration compiler in the packaged CLI, so test old Haskell source with the new package.
[ADR 16](../adr/0016-adopt-haskell-jitsurei-for-production-haskell.md) calls for strict
records and label-based field access. [ADR 9](../adr/0009-assert-the-active-context-project-on-every-cloud-mutating-path.md)
requires target isolation. Use only a named loopback local context for native confirmation.

[ADR 22](../adr/0022-compose-independent-resource-scopes-through-a-typed-inventory.md)
requires a complete owned scope, reviewed operations, guarded execution and retained data.
[ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md)
requires simulated failure tests before native confirmation. For this data-loss risk,
capture a failing regression against the old behavior and turn native surprises into fixtures.
[ADR 26](../adr/0026-stopped-transactions-close-by-per-operation-proof.md) requires proof of
each effect before retry or closure. [ADR 27](../adr/0027-physical-identity-is-recorded-at-creation-and-read-through-one-checked-accessor.md)
requires checking the unique Kubernetes identity (UID) recorded at creation. A matching topic
name alone cannot prove continuity. [ADR 28](../adr/0028-the-intranet-stays-single-node-with-hourly-recovery-points-and-a-four-hour-rebuild.md)
keeps the supported topology single-node and accepts downtime.


## Plan of Work

### M1. Declare and render safe startup

In `cli/nagare-dsl/src/Nagare/Dsl/Broker.hs` add the two modes and conversion functions
specified under Interfaces. Preserve existing Haskell record construction by keeping the
`Broker` constructor for development and adding `DurableBroker` with the same field names,
strictness and types. Use total accessors and conversions covering both constructors. Adding
a new required strict field to the old constructor would break checked-in user programs.
In `cli/nagare-dsl/src/Nagare/Dsl/Config.hs` emit the top-level `durability` token for
durable brokers, omitting the default to preserve old bytes. In
`cli/nagare-dsl/src/Nagare/Dsl/Load/Broker.hs` extend `JsonBroker`, its decoder and
`toBroker`. Accept absent as development, accept both explicit spellings and reject invalid
types, null and unknown values with a field-specific error. Keep the old fixture
`cli/nagare-dsl/test/fixtures/broker/redpanda/nagare/Config.hs` unchanged.

Factor common start arguments in `cli/nagare-dsl/src/Nagare/Dsl/Broker/Render.hs`.
Keep the development output byte-identical. For durable pods, mark the StatefulSet with
`nagare.dev/broker-durability: durable` and prepare the node configuration **before** start.
Use a fixed shell fragment with separately passed arguments, along these lines inside the
container, where the remaining arguments are rendered as individual array entries.

```sh
set -eu
/usr/bin/rpk redpanda config set redpanda.developer_mode false
exec /usr/bin/rpk redpanda start "$@"
```

Supply a dummy argument zero after `/bin/sh -ec SCRIPT`. Keep user values out of shell text.
Keep the node ID, all listener and advertised addresses, `--smp`, `--memory`,
`--reserve-memory 0M`, `--overprovisioned`, `redpanda.empty_seed_starts_cluster=true`
and `redpanda.auto_create_topics_enabled=false`. Omit the mode and bypass flags entirely.
Keep process signal delivery via `exec`. Preserve storage, permissions, resource limits and
the ready endpoint. Verify the image can write the same configuration it reads. If the image
requires a writable alternate config, copy its defaults into container-local writable space
and point both commands at it. Never persist node config over the data directory.

Use a durable-only [postStart hook](https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/)
in that same reviewed container to reconcile the live default. The hook runs concurrently
with start. Poll the local admin endpoint, independent of Service readiness, with bounded
command and overall deadlines inside the rollout budget. These are the hook's operations,
never manual workstation changes.

```sh
rpk cluster config get write_caching_default -X admin.hosts=127.0.0.1:9644
rpk cluster config set write_caching_default false -X admin.hosts=127.0.0.1:9644
rpk cluster config get write_caching_default -X admin.hosts=127.0.0.1:9644
```

Parse only known scalar output, including quoted strings. Skip the write on false. On true
set it once, then poll for false. After a lost reply reread before considering another write.
Refuse unknown values, including a stronger `disabled` policy, without rewriting them. Fail
closed on timeout, malformed replies or a rejected write. No ready pod before success.
Keep ordinary readiness probes read-only. Test the actual rendered scripts against stub
`rpk` responses for initial true, already false, delayed availability, failed preparation,
lost reply, failed readback and repeat invocation. Verify argv boundaries and failure exit
codes. A hook failure can restart the container, so a successful migration must show zero
such restarts. If the image lacks a needed utility or a startup check fails, capture the exact
failure and fix the narrow prerequisite without relaxing fsync or increasing the requested size.

Extend `cli/nagare-dsl/test/Spec.hs` with emission/loading, legacy fixture and invalid-token
cases. Add `cli/nagare-dsl/test/golden/broker-redpanda-durable.statefulset.yaml` with the
small limit. Check parsed start arguments separately from configuration preparation. Compare
the same broker in both modes for identical PVC and Service bytes and unchanged topic specs.
Run the M1 command below. Inspect the new golden and require the existing default and large
goldens to stay unchanged.

### M2. Carry the choice through a reviewed replan

Add an optional typed `--durability development|durable` to `BrokerCreateOpts` in
`cli/nagarectl/app/Nagare/Cli/Options.hs` and `brokerCreateOptsParser` in
`cli/nagarectl/app/Nagare/Cli/Parser/Data.hs`. Pass it through
`cli/nagarectl/app/Nagare/Cli/Commands/Broker.hs` to `BrokerCreateParams` and `buildBroker`
in `cli/nagarectl/src/Nagare/Broker/Create.hs`. Use the DSL parser. In `resolveBroker` reject
combining that flag with `--config` on either route. Preserve provider/name checks, existing
ownership checks on dry-run, the reserved Tansu refusal and all recovery arguments. Print the
resolved mode in the preview. Update `cli/nagarectl/test/Nagare/Test/Broker.hs` for the new
parameters, defaults, invalid values, sizing and help.

In `runBrokerCreatePlan` keep the accepted-topic check. It compares only logical topic
specifications, so a durability-only transition currently bypasses it. For an accepted owner
read the exact accepted StatefulSet by resource ID with `loadAcceptedNativeSelected` in
`cli/nagarectl/src/Nagare/Inventory/Status.hs`. Follow the store, history and snapshot
composition in `cli/nagarectl/app/Nagare/Cli/Data/Lifecycle.hs`. In
`cli/nagarectl/src/Nagare/Inventory/DataService.hs` compare the authenticated accepted
manifest with the requested mode. Recognize the legacy unmarked development command and the
marked durable template. Refuse absent, mismatched or ambiguous evidence. Reject a mode
change without `--save-plan`. For a downgrade also require an explicit `--durability development`
or an explicit typed declaration of that intent. Since the old `Broker` constructor cannot
express that distinction, refuse downgrades via legacy config and explain how to proceed.
Never let a dry run, automatic apply or simple `broker restart` silently weaken an accepted
broker.

Keep `compileStandaloneBroker`'s identities and dependencies. Pass the candidate through the
existing planner, journal and Kubernetes adapter. The pod template itself triggers one rollout.
Do not issue a separate restart. Extend the public review summary in
`cli/nagarectl/src/Nagare/Inventory/Adapters/Kubernetes.hs` for broker StatefulSet writes,
using the reviewed native data as the existing `shomeiIssuerClause` does. Show target mode,
the default-cache change on durable startup and the expected interruption on update. Display
the old and new modes when saving a transition. Keep unrelated summaries unchanged and
never expose private manifest bytes.

In `cli/nagarectl/test/InventoryApplicationSpec.hs` exercise the actual scope compiler and
planner against the old fixture, with and without topics and with a pinned logical key. Show
that a mode-only change updates just the StatefulSet, preserving the PVC, Service, topic
claims, recovery policy, retention and dependencies. Include a second identical plan with
zero writes, an omitted-mode downgrade, a missing accepted manifest, and the existing rejection
of unreviewed retention changes. In `cli/nagarectl/test/AppDeploySpec.hs` cover restart of a
durable broker and unchanged consumer bindings. Drive the Kubernetes adapter with an old ready
generation, an updated unready pod, a lost update reply, later readiness and a replacement
UID. Check `statefulSetReady` in
`cli/nagarectl/src/Nagare/Inventory/Adapters/KubernetesReadiness.hs` waits for the observed
generation and ready, updated replica. A failed hook cannot converge, recovery must not repeat
a proved update, and a replacement must refuse. Run the M2 tests below before native work.


### M3. Prove the two storage histories locally

Add `scripts/local-broker-durability-smoke.sh` and a `local-broker-durability-smoke context`
recipe in `justfile`. Follow `scripts/local-secret-scope-smoke.sh` for the local-mode and
loopback kubeconfig checks and `scripts/lib/drill.sh` for private run directories and
resumable reviews. Require both binaries. Run the first producer/consumer path as soon as
the reviewed create works, before expanding the drill. Use the actual pinned image, one
partition, one replica and no topic overrides. Prove a fresh durable broker becomes Ready,
the hook completes, the process is safe and the three messages below read back. Confirm
the memory limit on the live pod, not just in a file. Keep the commands and actual scalar
formats that work as fixtures. If a prepared configuration or hook fails, reproduce it with a
failing test before changing the renderer.

For the second path use the **previous** binary to save and apply a development broker
without the new option. Confirm the original unsafe process and inherited true setting.
Produce and read three unique records, then stop producing. Save the StatefulSet, PVC,
Service and pod UIDs, bound volume name, current revision, partition high watermark and
ordered offset/value pairs. Run the candidate's unchanged legacy replan first and require
zero writes. Change only the mode. Refuse the automatic route and inspect the saved plan
before applying it with the candidate.

Start a name-filtered pod watch from the pre-apply resource version, retaining each distinct
UID and container restart count through rollout and the unchanged replan. Bound the watch
and fail on gaps. Require one new UID, no extra restarts, the same StatefulSet UID with one
new template revision, and unchanged PVC UID, volume and Service UID. Compare the watermark
and exact records **before** publishing anything else. Verify the new effective settings on
the existing topic. Produce one more record with all acknowledgements and check that it
follows the old records. A repeated durable review must require no further write or restart.
Report evidence under the run directory and print the PASS line only after both paths pass.


### M4. Teach operators the contract

Update [the broker guide](../user/messaging-brokers.md) and
`cluster/examples/broker-worker/nagare/Broker.hs` with a durable example. Include the
currently missing `logicalKey = Nothing` in the example record. Cover both CLI and Haskell,
the default and explicit choices, the difference between PVC retention and
flushing, possible latency cost, required producer settings and topic inheritance. Include
all recovery flags in live examples. Explain how to pause producers, verify a recoverable
copy, preserve the complete declaration and key, inspect and apply a saved review, check
the data, then resume writes. Describe the single-node outage, changed startup checks,
unsupported overrides and the limits of reverting. Refresh the guide's bundle metadata
and `docs/user/log.md` according to its existing convention. Check the example with the
packaged CLI on an unused address, run the documentation validation below and distill the
durable policy into the relevant local ADR under `docs/adr/` following
`agents/skills/exec-plan/ADR.md`. Record actual evidence here. Release and downstream
migration remain separate work.


## Concrete Steps

Run from the repository root in `nix develop`, with Bun, Cabal and Just available. For M1
use the first test command. For M2 run both suites and check the public parser. Expect the
suites to report PASS and the help to list both durability values. Before implementation
the help lacks this option and the existing golden selects development.

```bash
cabal test nagare-dsl-test --project-dir=cli/nagare-dsl --test-show-details=direct
cabal test nagarectl-test --project-dir=cli/nagarectl --test-show-details=direct
(cd cli/nagarectl && cabal run exe:nagarectl -- broker create --help)
git diff --check
just gate-commit
```

For M3 use a bootstrapped, disposable local k3d context (Kubernetes running in local
containers) with accepted `personal` namespace and working `local-path` storage. For a new
one follow [local setup](../user/local-development.md) through `just local-up` and
`just local-bootstrap`. Use an isolated environment with no cloud overrides. Change
`ir69-local` below to that disposable context's name. Build the packaged executables from
the local release tag and committed candidate. The current checkout has the v0.34.0 tag.
Keep these variables in the same Bash session for M4.

```bash
export CTX=ir69-local
previous=$(git rev-parse 'v0.34.0^{commit}')
candidate=$(git rev-parse HEAD)
old=$(nix build --no-link --print-out-paths "git+file://$PWD?rev=$previous#nagarectl")
new=$(nix build --no-link --print-out-paths "git+file://$PWD?rev=$candidate#nagarectl")
export NAGARECTL_PREVIOUS="$old/bin/nagarectl" NAGARECTL="$new/bin/nagarectl"
"$NAGARECTL_PREVIOUS" version
"$NAGARECTL" --context "$CTX" context env | grep '^export NAGARE_MODE='
just local-broker-durability-smoke "$CTX"
```

Expect v0.34.0, local mode and finally `broker durability smoke: PASS`. Inside the guarded
script use the following commands as the core of the transition. `DRILL_RUN` and
`DRILL_RUN_DIR` come from `drill_init`. Set `KUBECONFIG` to the checked context file
before any Kubernetes calls. Use the same name throughout one run. For the fresh case use
a separate `fresh-$DRILL_RUN` and the candidate with `--durability durable` from the start.
Wrap the save/apply pairs with the drill helpers, selecting the matching binary for both
steps. Interleave the checks described in M3 at the comments.

```bash
name="upgrade-$DRILL_RUN"
reviews="$DRILL_RUN_DIR/reviews"
args=(broker create redpanda "$name" --namespace personal --version v26.1.8
      --size 5Gi --redpanda-smp 1 --redpanda-memory 1G --memory 1536Mi
      --topic jobs --topic-partitions 1 --recovery-backup redpanda-backup
      --recovery-key broker-key --recovery-key-version v1)
old_cli() { "$NAGARECTL_PREVIOUS" --context "$CTX" "$@"; }
new_cli() { "$NAGARECTL" --context "$CTX" "$@"; }
kube() { kubectl --context "$CTX" -n personal "$@"; }
broker_rpk() {
  kube exec -i "pod/$name-0" -- rpk "$@" -X "brokers=$name.personal.svc.cluster.local:9092"
}
# Omit the two topic options only for the initial empty broker.
base=(broker create redpanda "$name" --namespace personal --version v26.1.8
      --size 5Gi --redpanda-smp 1 --redpanda-memory 1G --memory 1536Mi
      --recovery-backup redpanda-backup --recovery-key broker-key --recovery-key-version v1)
old_cli "${base[@]}" --save-plan "$reviews/before"
old_cli inventory apply "$reviews/before" --yes
kube rollout status "statefulset/$name" --timeout=5m
old_cli "${args[@]}" --save-plan "$reviews/before-topic"
old_cli inventory apply "$reviews/before-topic" --yes
printf '%s\n' "$name-one" "$name-two" "$name-three" | broker_rpk topic produce jobs --acks=-1
# Capture the before-state, check the unchanged plan and assert the unsaved change refuses.
new_cli "${args[@]}" --durability durable --save-plan "$reviews/change"
# Check the operation list and start the watch before applying.
new_cli inventory apply "$reviews/change" --yes
kube rollout status "statefulset/$name" --timeout=5m
# Compare data and live settings, then append and read the fourth record.
new_cli "${args[@]}" --durability durable --save-plan "$reviews/again"
```

For the fresh path use the same two reviews with the candidate and durable mode on both.
Use these read-only checks inside the script before and after the transition. Bound the
consume command with a deadline so missing records fail. Compare parsed partition numbers
and high watermarks, ignoring changing leader metadata. Record offsets alongside values.

```bash
kube get "sts/$name" "pvc/nagare-broker-$name-data" "svc/$name" "pod/$name-0" -o json
kube exec "pod/$name-0" -- cat /proc/1/cmdline | tr '\000' '\n'
kube exec "pod/$name-0" -- cat /etc/redpanda/redpanda.yaml
kube logs "pod/$name-0" | grep -E 'redpanda\.developer_mode:[01][[:space:]]'
if ! broker_rpk cluster config get developer_mode > "$DRILL_RUN_DIR/$name.developer" 2>&1; then
  grep -F "Bad Request, Unknown property {developer_mode}" "$DRILL_RUN_DIR/$name.developer" || exit 1
  kube get --raw "/api/v1/namespaces/personal/pods/$name-0:9644/proxy/v1/node_config" |
    jq -er 'if (.developer_mode | type) == "boolean" then (.developer_mode | tostring) else error("no developer_mode") end'
else
  cat "$DRILL_RUN_DIR/$name.developer"
fi
broker_rpk cluster config get write_caching_default
broker_rpk topic describe jobs -c
broker_rpk topic describe jobs -p --format json
broker_rpk topic consume jobs -o start -n 3 --format '%o %v\n'
```

For M4, use a disposable context where `events` is unclaimed. Verify a durable preview
ending without cluster changes and successful validation. Run the committed revision gate
after the implementation commits.

```bash
"$NAGARECTL" --context "$CTX" broker create redpanda events \
  --config cluster/examples/broker-worker/nagare/Broker.hs --dry-run
just user-documentation-validate
git diff --check
just gate-fast HEAD
```


## Validation and Acceptance

**AC-1, safe process.** Both typed configuration and flags select durable. Inspect the
golden and the actual Redpanda process, following the process tree if PID 1 is a wrapper.
Fail if the process cannot be identified, if development mode was selected or if any enabled
form of bypass is present. Require `developer_mode` false. Try IR-69's cluster query and
record false if available. If the pinned CLI specifically reports an unknown node-only
property, preserve that diagnostic and verify false in the actual loaded node configuration
and through the running node's Admin API instead. Do not count a failed query or a missing
line as false. A transport error is a failure.

**AC-2, acknowledgement policy.** Both fresh and migrated brokers must report cluster
`write_caching_default` false and effective `write.caching false` from the default on
`jobs`. Verify this before resuming writers on every declared topic. An explicit true
override invalidates the guarantee and must be reported, never reset silently. With
`acks=all` (the numeric `-1`), uncached batches wait for the one replica's flush. Producers
requesting no acknowledgement or only a leader acknowledgement cannot rely on that promise.
A clean restart demonstrates data continuity. It cannot simulate a power cut or establish
that hardware honors flushes. No destructive crash experiment is required.

**AC-3, reviewed continuity.** The original v0.34.0 create and the candidate replan must
use the same context and inventory. Require a single StatefulSet update, no replacement of
the controller or storage, zero topic mutations and the UID and record comparisons in M3.
Expect a result of this form with actual values recorded in the run evidence.

```text
pod replacements=1 container restarts=0
StatefulSet UID unchanged, PVC UID unchanged, volume unchanged
jobs partition 0 high watermark 3 -> 3
offsets 0,1,2 and values identical
repeat plan writes=0
broker durability smoke: PASS
```

**AC-4, small node.** For both histories confirm `--smp 1`, `--memory 1G`,
`--reserve-memory 0M` and `--overprovisioned` on the running broker and a `1536Mi`
container memory limit. Require readiness, successful produce and consume, and no
out-of-memory termination. Keep an increased limit or a return to development mode from
passing the test.


## Idempotence and Recovery

Use fresh review paths under the private run directory and retain the previous binary,
saved plans, identities, baseline records and watch evidence until comparison succeeds.
On interruption resume the recorded step with the same root. Read the topic before retrying
a produce with an uncertain reply. Continue only from a proven prefix, otherwise stop and
preserve evidence. Never recreate a missing PVC or adopt a same-name broker. If observation
of the rollout has a gap, repeat the proof on a fresh disposable broker with a new run ID.

For a stopped apply, inspect the journal and resume the original transaction by the ID in
its output. From the repository root with the same context and applying binary, use the
following for the candidate.

```bash
"$NAGARECTL" --context "$CTX" inventory store status
"$NAGARECTL" --context "$CTX" inventory resume "${TRANSACTION:?set the observed transaction ID}" --yes
```

If the rollout cannot become ready, keep producers paused, retain the PVC, inspect pod
events and logs, and follow [inventory recovery](../user/resource-inventory.md#interruptions-and-recovery).
A landed change can include a persisted cluster setting even if the pod failed readiness.
Resolve unknown effects before any corrected review. Prefer fixing forward with the same
identities. An explicitly reviewed return to development loses the flush guarantee and
does not restore old cluster defaults or recover lost messages. Never patch the StatefulSet,
delete data, change configuration by hand or run a second restart to force acceptance.


## Interfaces and Dependencies

Expose this interface from `Nagare.Dsl.Broker`. Use mode names distinct from the
inventory data policy. Make conversion preserve all eight existing fields and work in
both directions.

```haskell
data BrokerDurability = BrokerDevelopment | BrokerDurable
brokerDurability :: Broker -> BrokerDurability
withBrokerDurability :: BrokerDurability -> Broker -> Broker
brokerDurabilityToken :: BrokerDurability -> Text
parseBrokerDurability :: Text -> Maybe BrokerDurability
```

Use exactly `development` and `durable` for JSON and flags. Keep the existing broker
provider, recovery intent, workload environment and topic interfaces. Use the existing
Redpanda image and its own tools, Kubernetes, the local test cluster, and the current
Haskell dependencies. No new provider, image upgrade, storage format or independent
configuration writer is needed. Record any change to the proposed startup mechanism with
its evidence here before accepting it.

Revision (2026-12-25). Split initial provisioning into two reviews to allow in-pod
topic inspection and use the observed v26.1.8 startup log and node API for the
node-only developer setting. The mode transition remains a single reviewed update.
