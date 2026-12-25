---
type: Guide
title: "Messaging brokers"
description: "Choose an acknowledgement policy, migrate a single Redpanda broker and bind workloads to its topics."
docId: DOC-22
tags: [messaging, kafka, redpanda, brokers, durability]
timestamp: 2026-12-25T17:10:00Z
generated:
  by: human:nadeem
  at: 2026-06-21T17:58:55Z
---

# Messaging brokers

> **Status:** Working for Redpanda-backed, single-node, in-cluster brokers.

Nagare brokers are internal Kafka-compatible message brokers for workers and
services that need asynchronous work: queues, event streams, fan-out, or
background processors.

A **broker** is the long-running stateful process. A **topic** is a named stream
inside that broker. A **producer** writes messages to a topic. A **consumer**
reads messages from a topic. A **bootstrap server** is the broker address Kafka
clients use first; clients then learn the broker's advertised listener from the
broker itself.

Nagare's user-facing contract is provider-neutral:

- provision a broker by name;
- create topics by name;
- bind workloads to broker/topic names;
- receive generated Kafka-compatible environment variables at deploy time; and
- inspect health and metrics through `nagarectl broker get` and Grafana.

Redpanda is the v1 provider. Tansu is reserved as a future provider; see
[Tansu migration readiness](#tansu-migration-readiness).

## Choose an acknowledgement policy

For an event stream, use **durable** and configure every producer with `acks=all`
(`-1`). With one replica, Redpanda then waits for the batch to flush to the
broker disk before acknowledging it. This can increase latency. The disk must
honor flushes and survive the crash. A producer using leader-only acknowledgements
(`acks=1`) or no acknowledgements (`acks=0`) cannot rely on this guarantee.

**Development** is the default for new brokers and old declarations. Omitting
`--durability` or passing `--durability development` selects `dev-container`,
which can bypass disk flushes. A persistent volume claim (PVC) retains the disk
across pod replacements in both modes. It cannot save acknowledged records that
are still only in memory when a node fails.

Durable startup disables developer mode before starting Redpanda, runs its
startup checks and verifies `write_caching_default=false` before the pod becomes
ready. The hook changes a true default on existing storage and checks it again.
An unavailable Admin API, unrecognized value or failed readback can prevent
readiness. The broker default covers existing and future topics that inherit it.
Nagare does not manage per-topic cache overrides. An override of `true` breaks
the guarantee. Verify inheritance before admitting writers and after changes.

This is a single broker. Disk loss, replication, backups and exactly-once
delivery are outside this acknowledgement policy.

## Provision a broker

Create the broker first. Once it is ready, add the topics in a second review.
Planning a topic uses `rpk` inside the running broker to confirm the name is
available. Including `--topic` before that pod exists fails with
`observation-unavailable`. In Bash, reuse the same flags for both reviews.

```bash
broker=(broker create redpanda events
  --namespace personal --version v26.1.8 --size 5Gi
  --durability durable --redpanda-smp 1 --redpanda-memory 1G --memory 1536Mi
  --recovery-backup redpanda-backup
  --recovery-key broker-key --recovery-key-version v1)
nagarectl "${broker[@]}" --save-plan ./events-review
nagarectl inventory apply ./events-review --yes

nagarectl "${broker[@]}" --topic jobs --topic-partitions 1 \
  --topic-retention-ms 86400000 --save-plan ./jobs-review
nagarectl inventory apply ./jobs-review --yes
```

Inspect each review before applying it. The first creates a single-replica
StatefulSet, an internal ClusterIP Service and a `local-path` PVC. The second
adds `jobs`. Initial creation without topics can also omit `--save-plan` to
publish, reload and apply the review in one command. Changing an accepted
broker's mode or adding a topic requires separate review and apply.

For a broker already accepted into a standalone scope, review retirement with
`nagarectl broker retire events --save-plan ./events-retire`, then run
`nagarectl inventory apply ./events-retire --yes`. Supply `--scope-key KEY` if
the broker was created with a pinned logical key different from its current
name. The accepted StatefulSet name and namespace are checked before planning.
Applying this retirement review preserves the broker and its topics and records
their identities as retained history. Reviewed Kubernetes deletion is not yet
supported for these resources. `broker delete` is an alias for this saved
retirement review and also requires `--save-plan`; neither command deletes the
provider resources.
The offline `broker create --dry-run` renderer refuses accepted or retained
StatefulSet, Service, or PVC addresses, including after StatefulSet collection.

The recovery options identify the durable broker and topic recovery policy and
key reference. The plan requires an accepted platform Namespace bound to the
selected cluster identity. A `--config` broker must match the command's
provider and name. A declared topic receives its own broker-scoped ownership
claim and is created only after the StatefulSet is ready. An existing topic is
not adopted by name. A later reviewed `broker create` with the same stable
broker and topic identities can change an explicit `--topic-retention-ms` value
to another explicit value. Save that change with `--save-plan` and apply the
review separately; the one-invocation route refuses accepted topic changes.
The review checks the previously accepted setting
against the live topic before applying `rpk topic alter-config`. Partition and
replica changes, and adding or removing the explicit retention override, still
refuse. Shortening retention can make older records eligible for deletion.
If topic creation or retention update loses its acknowledgement, inventory
recovery does not assume the matching topic is the same incarnation; inspect
and resolve the uncertain transaction before another apply.

```text
events.personal.svc.cluster.local:9092
```

Useful commands:

```text
nagarectl broker list [--namespace personal]
nagarectl broker get NAME [--namespace personal]
nagarectl broker restart NAME [--namespace personal]
nagarectl broker delete NAME [--namespace personal] --save-plan DIR
```

For an accepted broker, `broker restart` reviews and applies a pod template
update while preserving its PVC, Service, and topic claims. To inspect before
apply, run `nagarectl broker restart events --save-plan ./events-restart`, then
`nagarectl inventory apply ./events-restart --yes`. An accepted broker refuses
`--dry-run`; an unaccepted broker has no reviewed restart authority. Live
create and restart use reviewed scopes in every context. `broker delete` saves
the same retirement review as `broker retire`; exact collection of the retained
provider members requires a separate reviewed operation when supported.

## Typed broker config

Use a checked-in config when you want broker shape and topics reviewed with the
app:

```haskell
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Data.Text (Text)
import qualified Data.Text as Text
import Nagare.Dsl.Broker
import Nagare.Dsl.Config (emitBroker)
import Nagare.Dsl.Types (mkNamespace, mkQuantity)

broker :: Broker
broker =
  DurableBroker
    { name = unsafe (mkBrokerName "events")
    , logicalKey = Nothing
    , provider = Redpanda
    , version = unsafe (mkBrokerVersion Redpanda "v26.1.8")
    , namespace = unsafe (mkNamespace "personal")
    , storageSize = unsafe (mkQuantity "5Gi")
    , sizing = defaultBrokerSizing
    , topics =
        [ unsafe
            (mkBrokerTopic (unsafe (mkTopicName "jobs")) 1 1 (Just 86400000))
        ]
    }

main :: IO ()
main = emitBroker broker

unsafe :: Either Text a -> a
unsafe (Right a) = a
unsafe (Left e) = error (Text.unpack e)
```

Use `Broker` for development or `DurableBroker` for durability. You can also
use `withBrokerDurability BrokerDurable existingBroker`. The checked-in example
uses the default process sizing without an explicit container memory limit.
Choose either `--config` or `--durability`. Combining them is refused, including
for a preview. For a new broker, first set `topics = []` and apply the
following command with a fresh review directory. Then restore the topic list
and repeat with another directory, as shown here for the second review.

```bash
nagarectl broker create redpanda events \
  --config cluster/examples/broker-worker/nagare/Broker.hs \
  --recovery-backup redpanda-backup \
  --recovery-key broker-key --recovery-key-version v1 \
  --save-plan ./events-topics
nagarectl inventory apply ./events-topics --yes
```

## Move an existing broker to durable

Schedule a single-node outage. Pause producers, drain outstanding requests and
verify a recoverable copy. Record the StatefulSet, Service and PVC UIDs, bound
volume, pod UID, partition high watermarks and a sample of offset/value pairs.
Keep the context fixed throughout. In the following example `CTX` names the
Nagare and Kubernetes context and `events` has one partition on `jobs`.

```bash
kube() { kubectl --context "$CTX" -n personal "$@"; }
broker_rpk() {
  kube exec pod/events-0 -- rpk "$@" -X brokers=events.personal.svc.cluster.local:9092
}
kube get sts/events svc/events pvc/nagare-broker-events-data pod/events-0 -o json
broker_rpk topic describe jobs -p
# For a stream with at least three retained records
broker_rpk topic consume jobs -o start -n 3 --format '%o %v\n'
```

First save the unchanged declaration and check it has no writes. Preserve the
name, namespace, logical key, image, volume, sizing, complete topic list,
retention and recovery options. Change only the mode. For typed config change
the constructor in the same file and keep `logicalKey` unchanged. For flags,
this example assumes the exact small broker shape above in development mode.

```bash
nagarectl --context "$CTX" broker create redpanda events \
  --namespace personal --version v26.1.8 --size 5Gi \
  --redpanda-smp 1 --redpanda-memory 1G --memory 1536Mi \
  --topic jobs --topic-partitions 1 --topic-retention-ms 86400000 \
  --recovery-backup redpanda-backup \
  --recovery-key broker-key --recovery-key-version v1 \
  --durability durable --save-plan ./events-durable
jq '.operations' ./events-durable/review.json
```

Expect `development -> durable`, one in-place StatefulSet update and the cache
default change on startup. Stop for any other write, especially to storage or
topics. Apply the saved review once. The template update replaces the pod.
No additional restart is needed.

```bash
nagarectl --context "$CTX" inventory apply ./events-durable --yes
kube rollout status sts/events --timeout=5m
kube exec pod/events-0 -- cat /proc/1/cmdline | tr '\000' '\n'
kube logs events-0 | grep -E 'redpanda\.developer_mode:[01][[:space:]]'
kube get --raw /api/v1/namespaces/personal/pods/events-0:9644/proxy/v1/node_config |
  jq -e '.developer_mode == false'
broker_rpk cluster config get write_caching_default
broker_rpk topic describe jobs -c
```

Verify the Redpanda process runs without development mode or enabled
`--unsafe-bypass-fsync`. Look for `redpanda.developer_mode:0` at startup and
`developer_mode` false from the node Admin API. The YAML file can omit false.
On v26.1.8, `rpk cluster config get developer_mode` reports
`Unknown property {developer_mode}` because the setting belongs to the node. Require
`write_caching_default` false and `write.caching false DEFAULT_CONFIG` on **every**
declared topic. Stop on an override. Repeat the identity and data checks before
writing. Expect one new pod with zero restarts, the same controller, Service,
PVC and volume, and identical high watermarks and ordered records. Save the
durable declaration again in a new directory and require no writes. Resume
producers with `acks=all` only after these checks pass.

If startup fails, keep writers paused and preserve the disk. Inspect pod events,
logs and `nagarectl inventory store status`. Follow
[inventory recovery](resource-inventory.md#interruptions-and-recovery) to resolve
the original transaction. The cache setting may already have persisted. Avoid
manual edits or a second restart. An explicit downgrade requires
`--durability development --save-plan DIR` with the full matching flag declaration.
Omission and a legacy config cannot authorize it. If flags cannot represent
your pinned key, keep it and fix forward. Reverting loses the flush guarantee,
leaves any persisted settings in place and cannot recover lost messages.

## Bind a workload to a topic

Workloads declare broker/topic names, not Kubernetes DNS:

```haskell
brokers =
  [ BrokerBinding
      { name = unsafe (mkBrokerName "events")
      , topics = [unsafe (mkTopicName "jobs")]
      }
  ]
```

At deploy time, Nagare resolves the live broker and topic and injects:

| Env var | Meaning |
| --- | --- |
| `KAFKA_BOOTSTRAP_SERVERS` | Broker bootstrap address, e.g. `events.personal.svc.cluster.local:9092` |
| `KAFKA_SECURITY_PROTOCOL` | `PLAINTEXT` for the internal v1 broker |
| `NAGARE_BROKER_NAME` | Logical broker name, e.g. `events` |
| `NAGARE_TOPIC_JOBS` | Logical topic name, e.g. `jobs` |

If a broker or topic is missing, deploy fails before rendering a misleading
manifest. This is deliberate: the config says the workload depends on that
broker contract. The same check runs for `--dry-run`, so a broker-bound workload
dry-run also needs the referenced broker and topics to exist.

For `app deploy --save-plan`, an application, Service, or worker may bind to a
broker and its topics only when the standalone broker scope and every requested
topic have accepted inventory claims. The reviewed workload receives the broker
connection and topic values, depends on the broker Service and exact topic
claims, and verifies unchanged topics before creating a new consumer. Other
workers do not inherit a Service or worker binding; application-level bindings
reach every workload. A missing or unaccepted topic refuses the saved plan.

## Worker or service?

Use a **worker** when the process must run continuously, such as a queue
consumer. Workers render to `apps/v1` Deployments and never scale to zero.

Use a **service** when the process handles HTTP requests and can scale with
traffic. Services render to Knative Services and can still publish or consume
messages during request handling.

See [Running workers](workers.md) for the worker model and
[`cluster/examples/broker-worker`](../../cluster/examples/broker-worker) for a
complete broker plus worker example.

## Sizing

The default profile is intentionally small for Nagare's current single-node VM:
one broker, one replica, `5Gi` storage by default in CLI examples, Redpanda
`smp=1`, and modest process memory. This is enough for personal queues and
small streams, not high availability.

For a new broker on a larger VM, create the broker without topics first.

```bash
nagarectl broker create redpanda events \
  --namespace personal \
  --size 100Gi \
  --cpu 2 \
  --memory 5Gi \
  --redpanda-smp 2 \
  --redpanda-memory 4G \
  --durability durable --recovery-backup redpanda-backup \
  --recovery-key broker-key --recovery-key-version v1
```

These flags change the generated Kubernetes resources and Redpanda runtime
settings without editing manifests by hand.

## Observability

Run `just observability` to install or update the Victoria stack. It applies the
broker scrape config and loads the `Nagare Brokers` Grafana dashboard.

CLI health does not require Grafana:

```bash
nagarectl broker get events --namespace personal
```

Expected health lines:

```text
Health:
  OK      readiness         pod/events-0 Ready
  OK      metrics endpoint  /public_metrics reachable
  OK      metrics scrape    VictoriaMetrics has up=1 for this broker
```

If metrics are missing, check [Troubleshooting](troubleshooting.md#broker-metrics-are-missing).

## Tansu migration readiness

Tansu is not a supported Nagare provider yet. It is documented here so v1
Redpanda choices do not block the future switch.

As of the 2026-06-21 research pass, Tansu describes itself as a stateless
Kafka-compatible broker with PostgreSQL, libSQL/SQLite, S3, and memory storage
engines. Its broker options include Kafka listener and advertised-listener URLs,
a storage-engine URL, topic CLI support, produce/consume helpers, and a
Prometheus listener option.

For Nagare to add a `Tansu` provider later, it must satisfy this checklist:

- Kafka-compatible bootstrap from inside the cluster;
- internal-only listener by default;
- advertised listener that resolves from Nagare workloads;
- topic create/delete/list or describe commands Nagare can run idempotently;
- durable storage configuration appropriate for the chosen Tansu storage engine;
- Prometheus-format metrics reachable through a Nagare-labelled Service;
- mapping to the `Nagare Brokers` dashboard concepts; and
- no change to workload config or generated env names.

Application configs should continue to say "broker `events`, topic `jobs`."
Provider-specific details belong in the broker provider implementation, not in
workload config.
