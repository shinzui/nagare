---
type: Reference
title: "Config reference"
description: "Look up the typed Nagare application configuration model, fields, defaults, and rendering behavior."
docId: DOC-9
tags: [configuration, dsl, applications, reference]
generated:
  by: human:nadeem
  at: 2026-08-23T20:57:05Z
---

# Config reference

> **Status:** ✅ **Built and tested** by the `nagare-dsl` unit, golden,
> negative-type, and QuickCheck suites. This is the field and constructor
> catalogue for typed configs you write in `nagare/Config.hs`. For the deploy
> *workflow* and `nagarectl` commands, see [Deploying apps](deploying-apps.md).

A Nagare deployment is a single Haskell value of type `Deployment`, assembled
through **smart constructors** that make illegal configurations unrepresentable.
The design rule: every constrained field is a newtype whose data constructor is
hidden, exposed only through a validating `mkX :: ... -> Either Text X`. Code in
your `Config.hs` therefore *cannot* hold a bad value — a non-DNS name, an
out-of-range port, a malformed quantity, a `max < min` scale — without first
handling the `Left`.

All of this lives in the `nagare-dsl` library:

| Module | What it gives you |
| --- | --- |
| `Nagare.Dsl.Types` | The `Deployment` type, every field type, and their `mk*` constructors. |
| `Nagare.Dsl.Build` | The `build` field's `BuildSpec` modes and the `Tag` type / `mkTag`. |
| `Nagare.Dsl.Presets` | Reusable building blocks: `webService`, overlays, helpers. |
| `Nagare.Dsl.Config` | `emitDeployment` — the last line of your config's `main`. |

Infrastructure sizing is deliberately outside the application DSL. The active
target context owns `NAGARE_MACHINE_TYPE`, `NAGARE_BOOT_DISK_TYPE`,
`NAGARE_BOOT_DISK_SIZE_GB`, and `NAGARE_DATA_DISK_SIZE_GB`; `nagarectl init` or
`nagarectl context create` records them, and `nagarectl context use` projects
them into Pulumi configuration. See [Target contexts](contexts.md).

---

## The `Deployment` record

```haskell
data Deployment = Deployment
  { name        :: ServiceName              -- required
  , namespace   :: Namespace                -- required (use defaultNamespace for "personal")
  , image       :: ImageRef                 -- required, no tag (the tag is added at deploy time)
  , build       :: BuildSpec                -- required: how the image is produced (see Build modes)
  , domains     :: [DomainSpec]             -- public hostnames ([] = none); exactly one canonical
  , port        :: Port                     -- container port (defaultPort = 8080)
  , env         :: Map EnvName ScopedEnvVar -- environment variables (Map.empty for none)
  , resources   :: Maybe Resources          -- CPU/memory requests and limits (Nothing = omit)
  , scale       :: Maybe Scale              -- autoscaling bounds (Nothing = omit)
  , probes      :: Maybe WebProbes           -- readiness, liveness and startup checks (Nothing = omit)
  , serviceAccount :: Maybe ServiceAccountName -- Nothing = no Kubernetes API token
  , managedEnv  :: ManagedEnv                -- InheritManagedEnv, or NoManagedEnv to drop the managed envFrom
  , volumes     :: [Volume]                  -- durable disks ([] = stateless); see Volumes
  , databases   :: [DatabaseName]            -- managed databases this app uses ([] = none); see below
  , appDatabases :: [AppDatabaseBinding]     -- app databases on shared servers ([] = none); see below
  }
```

> `webService` populates `build` with a default Dockerfile build, so preset-based
> configs need not mention it. A hand-written record literal must set `build` —
> see [Build modes](#build-modes) and the [migration note](build-modes.md). It
> must also set `domains` (use `[]` for none), `probes` and `serviceAccount` (use
> `Nothing`), and `managedEnv` (use `InheritManagedEnv`).

> **`env` values carry scopes.** Each env value is a `ScopedEnvVar` — an `EnvVar`
> (literal or secret reference) plus the set of scopes it applies to. A bare
> variable is `runtimeScoped (EnvLiteral …)` (runtime only); see
> [Environment and secrets](env-and-secrets.md) for build/preview scopes.

Fields are strict and **unprefixed** — `name`, not `depName`. You build a
`Deployment` with a record literal after constructing each field through its
smart constructor (there is no hidden constructor for the record itself; the
safety comes from the field *types*).

## Field types and constructors

Every `mk*` returns `Either Text` — `Left` carries a precise, human-readable
message; `Right` carries the validated value.

### `ServiceName` — the Knative Service name

```haskell
mkServiceName :: Text -> Either Text ServiceName
serviceNameText :: ServiceName -> Text
```

A DNS-safe RFC 1123 label: **1–63 characters**, lowercase letters, digits, and
hyphens, **not starting or ending with a hyphen**. Rejected: empty, too long,
leading/trailing `-`, uppercase, or any other character.

### `Namespace`

```haskell
mkNamespace      :: Text -> Either Text Namespace
defaultNamespace :: Namespace          -- "personal"
namespaceText    :: Namespace -> Text
```

Same rules as `ServiceName`. Use `defaultNamespace` for the standard `personal`
namespace.

### `ImageRef` — the container image, **without a tag**

```haskell
mkImageRef  :: Text -> Either Text ImageRef
imageRefText :: ImageRef -> Text
```

Non-empty and **must not contain a colon** — the tag is appended separately at
deploy time (`nagarectl` computes a UTC timestamp tag, or you pass `--tag`).

You now supply only the app's **image name**, not the full registry path. Write
`mkImageRef "notes"` (or pass the bare name as `webService`'s second argument). At
deploy time `nagarectl` derives the registry prefix from your active context —
`<NAGARE_REGISTRY_HOST>/<CLOUDSDK_CORE_PROJECT>/<NAGARE_ARTIFACT_REGISTRY_ID>` — and
prefixes the bare name, so the pushed/pulled image is e.g.
`us-west1-docker.pkg.dev/tan-nb-exp/nagare/notes` for the default-example target. A
name that already contains a `/` (e.g. a public image like
`gcr.io/knative-samples/helloworld-go`) is treated as fully qualified and left
untouched.

```haskell
-- before (project + region baked into application source):
mkImageRef "us-west1-docker.pkg.dev/tan-nb-exp/nagare/notes"
-- after (just the name; the prefix comes from the active context at deploy time):
mkImageRef "notes"
```

See [MasterPlan 17](../masterplans/17-first-class-target-contexts-for-nagare.md)
Integration Point 3 (the active context export) and EP-62 for the mechanism.

### `Port`

```haskell
mkPort      :: Int -> Either Text Port
defaultPort :: Port                    -- 8080
portInt     :: Port -> Int
```

A TCP port in **1–65535**. `defaultPort` is `8080`.

### `Quantity` — Kubernetes CPU/memory quantities

```haskell
mkQuantity   :: Text -> Either Text Quantity
quantityText :: Quantity -> Text
```

A digit run, an optional `.fraction`, then an optional recognised suffix:
`m k M G T P E Ki Mi Gi Ti Pi Ei`. Examples: `"250m"`, `"512Mi"`, `"1"`,
`"2Gi"`. Rejected: empty, not starting with a digit, or an unknown suffix.

### `EnvName` and `SecretName`

```haskell
mkEnvName     :: Text -> Either Text EnvName
mkSecretName  :: Text -> Either Text SecretName
envNameText   :: EnvName -> Text
secretNameText :: SecretName -> Text
```

Both must be non-empty.

### `EnvVar` — the headline safety invariant

```haskell
data EnvVar
  = EnvLiteral Text         -- rendered as `value: <text>`
  | EnvSecretRef SecretName -- rendered as valueFrom.secretKeyRef
```

An environment value is **either** a literal **or** a secret reference, never
both. In YAML you could write a single entry with both a `value:` and a
`secretRef:` key, producing an invalid manifest; modelling this as a sum type
makes that simply impossible to express. A `SecretRef` renders
`valueFrom.secretKeyRef` with `name` = the secret and `key` = the env var's own
name.

Build the `env` map directly, e.g.:

```haskell
import Data.Map.Strict qualified as Map

env = Map.fromList
  [ (literalVar, EnvLiteral "production")
  , (secretVar,  EnvSecretRef dbSecret)
  ]
```

…where `literalVar`, `secretVar` came from `mkEnvName` and `dbSecret` from
`mkSecretName`. (The `secretEnv` preset helper, below, does this in one call.)

### `Resources` — requests and limits

```haskell
data Resources = Resources
  { cpu         :: Maybe Quantity   -- request: guaranteed CPU
  , memory      :: Maybe Quantity   -- request: guaranteed memory
  , cpuLimit    :: Maybe Quantity   -- limit: CPU ceiling (Nothing = no limit)
  , memoryLimit :: Maybe Quantity   -- limit: memory ceiling (Nothing = no limit)
  }
```

A plain record (no smart constructor) — but every field is `Quantity`, so the
only way to populate them is through `mkQuantity`. **Requests** (`cpu`/`memory`)
are what the pod is scheduled against — the guaranteed amount; **limits**
(`cpuLimit`/`memoryLimit`) are the ceiling the container may not exceed. The
renderer emits a `requests:` sub-block and/or a `limits:` sub-block only for the
quantities present, e.g.:

```yaml
        resources:
          requests:
            cpu: 250m
            memory: 128Mi
          limits:
            cpu: 500m
            memory: 512Mi
```

Set the whole `resources` field to `Nothing` on the `Deployment` to omit the
block entirely. The `webService` preset sets requests only (250m / 128Mi) with
both limits `Nothing`; add limits by overwriting the field:

```haskell
res = Resources
  { cpu = Just c250m, memory = Just m128, cpuLimit = Just c500m, memoryLimit = Just m512 }
```

### `WebProbes` — independent HTTP checks

```haskell
data HealthScheme = HTTP | HTTPS

data HttpCheck = HttpCheck
  { path             :: Text        -- non-empty, must start with "/"
  , checkPort        :: Maybe Port  -- Nothing = the container port
  , scheme           :: HealthScheme
  , initialDelay     :: Int         -- seconds before the first probe (>= 0)
  , period           :: Int         -- seconds between probes (>= 1)
  , timeout          :: Int         -- per-probe timeout seconds (>= 1)
  , failureThreshold :: Int         -- consecutive failures before unhealthy (>= 1)
  }

data WebProbes = WebProbes
  { readiness :: HttpCheck        -- required: failing removes the Pod from routing
  , liveness  :: Maybe HttpCheck  -- failing restarts the container
  , startup   :: Maybe HttpCheck  -- holds liveness back until the process has started
  }

mkHttpCheck   :: HttpCheck -> Either Text HttpCheck   -- validates an assembled value
httpCheck     :: Text -> Either Text HttpCheck        -- a path + sensible defaults
readinessOnly :: HttpCheck -> WebProbes
```

Each probe is its own check, with its own path and timings, and only a declared
probe is rendered. Readiness can fail without a restart when no liveness check
depends on the same condition, so point `readiness` at what must be up to serve
(a database, for example) and `liveness` at the process alone.

`httpCheck "/healthz"` fills `scheme = HTTP`, `initialDelay = 0`, `period = 10`,
`timeout = 1` and `failureThreshold = 3`.

```haskell
do ready <- httpCheck "/ready"
   alive <- httpCheck "/healthz"
   pure WebProbes {readiness = ready, liveness = Just alive, startup = Nothing}
```

`checkPort` must be the container port when it is set: Knative Serving probes a
single-container revision only on its serving port and silently rewrites any
other, so the loader refuses one.

### `ServiceAccountName` — Kubernetes API access

Web, worker and task Pods run with no Kubernetes API token. To give a workload
API access, create a ServiceAccount and its RBAC yourself in the workload's
namespace and set `serviceAccount = Just account`; Nagare does not create either.

```haskell
mkServiceAccountName :: Text -> Either Text ServiceAccountName
```

A named account renders as `serviceAccountName`, and the token follows that
account's own `automountServiceAccountToken` setting. The namespace's `default`
account is refused. A Knative Service naming an account that does not exist is
refused at admission; a worker or task Pod stays unscheduled until it exists.

A web Pod's shutdown allowance is the Knative revision timeout, which is 300
seconds by default on Knative Serving 1.22. A worker's is its `shutdown` field,
described in [Workers](workers.md).

### `ManagedEnv` — the inherited managed store

```haskell
data ManagedEnv = InheritManagedEnv | NoManagedEnv
```

A `Deployment`, a `Worker` and a `Task` each carry `managedEnv`. `InheritManagedEnv`
renders the `envFrom` of the managed Runtime ConfigMap and Secret; `NoManagedEnv` renders
none, and the workload receives only what its configuration names. The serialized
configuration writes the key only for `NoManagedEnv`. See
[Which workloads receive the managed store](env-and-secrets.md#which-workloads-receive-the-managed-store).

### `Scale` — autoscaling bounds

```haskell
data Scale = Scale { minScale :: Int, maxScale :: Int }
mkScale :: Int -> Int -> Either Text Scale   -- mkScale min max
```

`mkScale` rejects negative values and requires `min <= max`. `minScale = 0`
means **scale to zero** when idle. Always build a `Scale` with `mkScale`;
constructing the record directly bypasses the check.

### `Domain` and `DomainSpec` — public hostnames

```haskell
mkDomain   :: Text -> Either Text Domain
domainText :: Domain -> Text

data DomainTls = AutomaticTls | SuppliedTlsSecret SecretName
data DomainSpec = DomainSpec { domain :: Domain, canonical :: Bool, tls :: DomainTls }

mkDomains       :: [(Text, Bool)] -> Either Text [DomainSpec]
withTlsSecret   :: SecretName -> DomainSpec -> DomainSpec
canonicalDomain :: [DomainSpec] -> Maybe Domain
```

A `Domain` is a normalized lowercase ASCII hostname with at least two RFC 1123
labels. `mkDomain` removes one terminal dot and rejects wildcards, IP literals,
Unicode (supply an IDNA A-label instead), duplicate or empty labels, invalid
hyphens, labels over 63 bytes, and names over 253 bytes. A `Deployment`,
`StaticSite`, or `ServerSite` carries a *list* of domains
(`domains :: [DomainSpec]`), each paired with a `canonical` flag and an origin
TLS policy. Build the list with `mkDomains`, passing
`(hostname, isCanonical)` pairs:

```haskell
mkDomains [("app.example.com", True), ("www.example.com", False)]
```

- An **empty list** means "no custom domain" — the app is reached at its
  automatic `name.namespace.<baseDomain>` URL.
- A **non-empty list** must mark **exactly one** entry `canonical` (`mkDomains`
  rejects zero or two-plus canonicals). The canonical domain is the one
  `nagarectl` prints as the app's URL.
- `mkDomains` defaults every entry to `AutomaticTls`. Apply `withTlsSecret` to
  an entry when an existing namespace-local Kubernetes TLS Secret supplies the
  origin certificate.
- The renderer emits **one `DomainMapping` per domain**, so every hostname routes
  to the Service.

Static and server configs previously used `[Domain]`. Migrate source configs to
`mkDomains [(hostname, True)]` (or a multi-entry list with exactly one `True`).
Already-emitted legacy JSON string arrays remain readable for compatibility;
their first entry is treated as canonical and all entries use automatic TLS.

> **Redirects are not installed.** Each domain gets a DomainMapping and the
> canonical one drives the reported URL, but a non-canonical hostname is *not*
> HTTP-redirected to the canonical one — that hard redirect remains deferred
> future work. All listed domains serve the app directly.

`AutomaticTls` works under the platform base zone, where it requires Knative
external-domain TLS and the configured `ClusterIssuer` to be Ready. The DNS-01
solver may write only in the base zone and in the context's content-domain
zones, so a host in another Cloud DNS zone, even in the same project, cannot be
issued automatically; nothing checks this before the deploy, and the
certificate stays pending. For any other authority use `withTlsSecret`; the
Secret must already exist in the workload namespace with `tls.crt` and
`tls.key` keys. Nagare reads only the key names and never prints Secret data.
Untrusted content on a separate domain is served by a
[content domain](content-domains.md), not a DomainMapping.

## Build modes

The `build` field (type `BuildSpec`, from `Nagare.Dsl.Build`) says **how** the
container image at `image` is produced. The repository path is always the
`Deployment`'s `image`; the mode only says what — if anything — to build and which
tag to deploy. For a full walkthrough with copyable configs, see
**[Build modes](build-modes.md)**.

```haskell
data BuildSpec
  = PrebuiltImage Tag                        -- deploy an existing image; build nothing
  | DockerfileBuild                          -- docker build from a Dockerfile, then push
      { dockerfile :: FilePathText
      , context    :: FilePathText
      , buildArgs  :: Map Text Text
      }
  | NixpacksBuild                            -- nixpacks build from source (no Dockerfile), then push
      { context   :: FilePathText
      , buildArgs :: Map Text Text
      }
```

| Constructor | Builds? | Fields |
| --- | --- | --- |
| `PrebuiltImage tag` | No | `tag :: Tag` — the tag to deploy (the cluster sees `image:tag`). |
| `DockerfileBuild {dockerfile, context, buildArgs}` | Yes | Dockerfile path, build context, and `--build-arg`s. |
| `NixpacksBuild {context, buildArgs}` | Yes | Build context and build-time env vars (`--env`). |

### `Tag` — a Docker image tag

```haskell
mkTag   :: Text -> Either Text Tag
tagText :: Tag -> Text
```

1–128 characters from `[A-Za-z0-9_.-]`, not starting with `.` or `-`, no
whitespace. Digests (`@sha256:...`) are out of scope. Used by `PrebuiltImage`.

### `FilePathText` — a relative project path

```haskell
mkFilePathText :: Text -> Either Text FilePathText   -- from Nagare.Dsl.Path
filePathText   :: FilePathText -> Text
```

A relative path inside the project (a build context like `"."`, a Dockerfile path
like `"docker/Dockerfile"`). Rejects empty, absolute (leading `/`), and
`..`-escaping paths. Re-exported from `Nagare.Dsl.Static.Types` as well.

### `defaultBuild` — the historical default

```haskell
defaultBuild :: Either Text BuildSpec   -- from Nagare.Dsl.Build
```

A `DockerfileBuild` with `dockerfile = "Dockerfile"`, `context = "."`, and no
build args — exactly Nagare's pre-`BuildSpec` behavior. `webService` uses this, so
a preset-based config already has it. Use it in a hand-written literal to keep the
old behavior: `build <- defaultBuild` (in an `Either` block).

## Volumes

`volumes :: [Volume]` attaches durable disks to an app. It defaults to `[]` (so
existing configs are unaffected — a stateless app has no volumes). Each `Volume`
renders one `PersistentVolumeClaim` plus a container `volumeMount` and pod
`volume`; see [Persistent storage](persistent-storage.md) for the full feature.

| Field | Type | Meaning |
| --- | --- | --- |
| `volName` | `VolumeName` (via `mkVolumeName`) | DNS-label name, unique within the app. |
| `size` | `Quantity` (via `mkQuantity`, e.g. `"1Gi"`) | Requested disk size. |
| `mountPath` | `MountPath` (via `mkMountPath`) | Absolute in-container path; unique within the app. |
| `accessMode` | `AccessMode` | `ReadWriteOnce` (single-node default). |
| `readOnly` | `Bool` | Mount the volume read-only. |
| `retention` | `RetentionPolicy` | `Retain` (keep on app deletion, backup-included) or `Delete` (destroy on deletion, backup-excluded). |

Name and mount-path uniqueness across an app's volumes is checked at load time;
a duplicate name or path is a `MarshalError "volumes"`. The ergonomic way to add
a `Retain` volume is the `attachVolume` overlay from `Nagare.Dsl.Presets`:

```haskell
import Nagare.Dsl.Presets (attachVolume, webService)

deployment =
  webService "notes" "gcr.io/myproject/notes"
    >>= attachVolume "data" "1Gi" "/data"   -- name size mountPath; Retain, RWO, rw
```

On a cloud context with disk snapshots enabled, `attachGcePdVolume` takes the same arguments and gives
the volume a Compute Engine disk of its own, a `GcePdVolume` record with the fields above. Its size is
whole GiB, from `10Gi` to `65536Gi`, and is billed in full. A volume cannot change between the two kinds
after its first deploy. See
[disk snapshots](persistent-storage.md#disk-snapshots-on-google-cloud).

For a backup-excluded (`Delete`) volume, build the `Volume` record literal
directly (`Volume(..)`, `mkVolumeName`, `mkQuantity`, `mkMountPath` are exported
from `Nagare.Dsl.Types`) and set `retention = Delete`, then
`pure base { volumes = [v] }`. Attaching any volume pins the Service to
`min-scale = 1` / `max-scale = 1` / `rollout-duration = 0s` (single-writer +
stay-warm; see [Persistent storage](persistent-storage.md)).

## Managed databases

A **managed database** is a separate typed resource — not a `Deployment` field —
declared as a `Database` value and emitted with `emitDatabase` (the database
analogue of `emitDeployment`). It is provisioned and operated with the
`nagarectl db` command group, not `nagarectl deploy`. See
[Managed databases](managed-databases.md) for the full feature.

```haskell
data Engine = Postgres | Redis | ClickHouse

data Database = Database
  { name      :: DatabaseName       -- DNS-label name, unique in the namespace
  , logicalKey :: Maybe LogicalKey  -- stable identity across a rename; usually Nothing
  , engine    :: Engine             -- Postgres | Redis | ClickHouse
  , version   :: EngineVersion      -- pinned image tag (mkEngineVersion eng "18"); no "latest"
  , namespace :: Namespace          -- reuses the Deployment namespace type ("personal" default)
  , size      :: Quantity           -- data PVC size, e.g. mkQuantity "10Gi"
  , resources :: Maybe Resources    -- container CPU/memory; set a memory limit for ClickHouse
  , retention :: RetentionPolicy    -- Retain (keep the disk on delete) | Delete
  , clickhouse :: ClickHouseServer  -- defaultClickHouseServer, unless a ClickHouse server needs more
  }
```

| Field type | Constructor | Notes |
| --- | --- | --- |
| `DatabaseName` | `mkDatabaseName :: Text -> Either Text DatabaseName` | DNS-1123 label (same rules as `ServiceName`). Exported from `Nagare.Dsl.Database` (and re-exported there from `Nagare.Dsl.Types`). |
| `Engine` | constructors `Postgres`/`Redis`/`ClickHouse` | `defaultEngineVersion` gives the modern major per engine (Postgres `18`, Redis `8`, ClickHouse `26.8`, the supported LTS line). A declaration that names a version keeps it. |
| `EngineVersion` | `mkEngineVersion :: Engine -> Text -> Either Text EngineVersion` | Rejects empty, `latest`, and `:`-bearing tags; ClickHouse's `YY.M` form is accepted. |
| `ClickHouseServer` | `defaultClickHouseServer` | The memory cap (`maxServerMemory`, from `mkClickHouseMemoryMiB`, at least 512) and the kept diagnostics (`logs`: `metricLog`, `traceLog`, `level`). Only a ClickHouse database may change it. See [ClickHouse server settings](managed-databases.md#clickhouse-server-settings). |

`namespace`, `size`, `resources`, and `retention` reuse the same types as the
app model (above). The generated password is **not** in this config — it is
created by `nagarectl db create` and stored only in the managed Secret
`nagare-db-<name>`.

An app references databases by name through the `databases :: [DatabaseName]`
field on `Deployment` (above). At deploy time the app receives the per-engine
connection env — host/port/user/db as literals and the composed `*_URL`/password
as Secret references; the exact variables are in
[Managed databases](managed-databases.md#connecting-an-app-to-a-database).

An app database on a shared server is bound through `appDatabases ::
[AppDatabaseBinding]` on a `Deployment`, a `Worker` or a `Task`:

```haskell
data AppDatabaseBinding = AppDatabaseBinding
  { name        :: AppDatabaseName  -- the app database
  , urlVariable :: Maybe EnvName    -- Nothing = the engine's fixed variables
  }

appDatabaseBinding :: AppDatabaseName -> AppDatabaseBinding  -- urlVariable = Nothing
```

A binding with a `urlVariable` injects only that variable, holding the connection
URL; see [Managed databases](managed-databases.md#sharing-one-server-between-apps).

## One-shot jobs

A `Job` is a separate typed workload for one bounded execution. It is not part
of `Deployment` or `Application`, and it is not a scheduled `Task`. A config
emits it with `emitJob`; an integration loads it with `loadJob` and renders its
ServiceAccount, NetworkPolicy, and Kubernetes Job with `renderJob`. There is no
`nagarectl job` command yet. See [Bounded one-shot jobs](one-shot-jobs.md) for
the operating model and current integration boundary.

```haskell
data Job = Job
  { jobName                    :: ServiceName
  , jobNamespace               :: Namespace
  , jobImage                   :: ImageRef
  , jobBuild                   :: BuildSpec
  , jobCommand                 :: Maybe Command
  , jobEnv                     :: Map EnvName ScopedEnvVar
  , jobResources               :: Maybe Resources
  , jobBackoffLimit            :: Int
  , jobActiveDeadlineSeconds   :: Maybe Int
  , jobTtlSecondsAfterFinished :: Maybe Int
  , jobScratchSize             :: Quantity
  , jobNixConfigMap            :: Maybe ConfigMapName
  }
```

| Field | Meaning |
| --- | --- |
| `jobName` | Logical DNS-label name. Kubernetes resources use `nagare-job-<name>`; choose a unique name for every run because Job Pod templates are immutable. |
| `jobNamespace` | Namespace for all three resources; `oneShotJob` uses `personal`. |
| `jobImage` / `jobBuild` | Image repository and tag/build specification. The Job library does not qualify, build, or push the image; the caller must make it pullable. |
| `jobCommand` | Optional argv built with `mkCommand :: [Text] -> Either Text Command`; no shell splitting is performed. |
| `jobEnv` | Scoped environment map. Runtime-scoped values are rendered into the Job container. |
| `jobResources` | All four request/limit quantities must be present when set. `Nothing` selects the hardened 250m/512Mi requests and 1 CPU/1Gi limits. |
| `jobBackoffLimit` | Retry count; must be `>= 0`. |
| `jobActiveDeadlineSeconds` | Optional positive wall-clock deadline, copied to the Job and Pod. Required for admission to Nagare's bounded-run quota. |
| `jobTtlSecondsAfterFinished` | Optional positive cleanup delay for the completed Job and Pods. |
| `jobScratchSize` | Size limit for the writable `/scratch` `emptyDir`. |
| `jobNixConfigMap` | Optional ConfigMap containing a `nix.conf` key, mounted read-only at `/etc/nix/nix.conf`; also adds the `nagare.dev/nix-cache-client=true` label. |

The preset validates the name and image and then applies safe defaults:

```haskell
oneShotJob :: Text -> Text -> Either String Job
mkJob     :: Job -> Either Text Job
```

Call `mkJob` after record updates that change numeric or resource fields. The
renderer always disables the API token, runs as non-root UID 65532, makes the
root filesystem read-only, drops all capabilities, supplies size-limited
scratch space, and emits a default-deny ingress/egress policy.

## App object buckets

`Nagare.Dsl.ObjectBucket` declares a private bucket with expiry rules and per-workload grants (see
[Object storage](object-storage.md)). `emitObjectBuckets` prints the document that
`nagarectl bucket plan` reads.

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | `BucketName` | The bucket's name; the store bucket is `nagare-app-<name>` |
| `logicalKey` | `Maybe LogicalKey` | The scope key, `bucket-<key>`; the name when absent |
| `expire` | `[ExpireRule]` | `ExpireRule prefix afterDays`: objects under the prefix are deleted after that many days; one rule per prefix |
| `grants` | `[BucketGrant]` | `BucketGrant namespace workload access signUrls`, `access` is `ReadWrite` or `ReadOnly`; one grant per workload |

A `Deployment`, `Worker` or `Task` binds buckets with `buckets :: [BucketBinding]`; the key is
omitted from the JSON when the list is empty.

## Signing key sets

`Nagare.Dsl.KeySet` declares a key set the platform generates and rotates (see
[Signing keys](signing-keys.md)). `emitKeySets` prints the `KeySets` document that
`nagarectl keyset plan` reads.

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | `KeySetName` | A DNS label of at most 30 characters that starts with a letter (`mkKeySetName`) |
| `logicalKey` | `Maybe LogicalKey` | The scope key, `keyset-<key>`; the name when absent |
| `namespace` | `Namespace` | Where the key set's objects live; only workloads there can bind it |
| `rotation` | `RotationPolicy` | `mkRotationPolicy period overlap`: a period of at least 10 minutes, an overlap of at least 5 and no longer than the period |

A `Deployment`, `Worker` or `Task` binds key sets with `keySets :: [KeySetBinding]`, where
`KeySetBinding name Sign` mounts the public and private files and `KeySetBinding name Verify` only
the public one, at `/var/run/nagare/keysets/NAME/`, with `NAGARE_KEYSET_NAME_DIR`. The key is
omitted from the JSON when the list is empty.

## Reusable presets

`Nagare.Dsl.Presets` lets two apps share one definition. The pattern: start from
a base preset, then thread it through overlays with `do`/`=<<`.

```haskell
webService   :: Text -> Text -> Either Text Deployment
development  :: Deployment -> Either Text Deployment
production   :: Deployment -> Either Text Deployment
secretEnv    :: Text -> Text -> Deployment -> Either Text Deployment
stdResources :: Either Text Resources
teamDefaults :: Deployment -> Deployment
```

| Building block | Effect |
| --- | --- |
| `webService name image` | A standard HTTP service: namespace `personal`, port `8080`, scale `0..3`, `stdResources` (250m / 128Mi requests, no limits), no env, no domains, no health check. |
| `development dep` | Overlay → scale `0..1` (still scale-to-zero, at most one replica). |
| `production dep` | Overlay → scale `1..5` (always-warm) and larger resources (500m / 256Mi). |
| `secretEnv var secret dep` | Adds a `EnvSecretRef` env var, preserving existing entries. |
| `stdResources` | The 250m / 128Mi resource block. |
| `teamDefaults dep` | Pins namespace `personal` and clears any custom domains. (Pure — returns `Deployment`, not `Either`.) |

Every overlay is `Deployment -> Either Text Deployment` and routes any
constrained field it touches back through a smart constructor, so composing
valid presets always yields a valid `Deployment` — a property the library proves
with QuickCheck. Example composition (two apps, one shared definition):

```haskell
-- app A
deployment = production =<< webService "notes" "gcr.io/myproject/notes"

-- app B — same preset + overlay, plus a secret
deployment = do
  base   <- webService "tasks" "gcr.io/myproject/tasks"
  withDb <- secretEnv "DATABASE_URL" "tasks-db" base
  production withDb
```

## Emitting the value: `Nagare.Dsl.Config`

```haskell
emitDeployment :: Deployment -> IO ()
```

Call this as the last action of your config's `main`. It serialises the
already-validated `Deployment` to JSON on stdout; `nagarectl` reads that JSON
back and **re-runs every smart constructor** as defence in depth. The canonical
`main`:

```haskell
main :: IO ()
main = case deployment of
  Left err  -> ioError (userError err)   -- a constructor rejected something
  Right dep -> emitDeployment dep
```

## How load errors map to mistakes

When `nagarectl` loads a config, each failure becomes a precise `LoadError`
(from `Nagare.Dsl.Load`), printed as one line:

| `LoadError` | Cause | Message |
| --- | --- | --- |
| `FileNotFound` | config path doesn't exist | `nagare: config file not found: <path>` |
| `CompileError` | config won't compile / crashed | `nagare: compile error in <path>:` + GHC diagnostic |
| `MissingBinding` | ran but printed nothing (no `emitDeployment`) | `nagare: <path> compiled but did not produce a 'deployment' value` |
| `MarshalError` | a value failed a smart constructor | `nagare: field '<field>' failed validation: <message>` |

## Related docs

- [Deploying apps](deploying-apps.md) — the workflow and `nagarectl` commands,
  including [multi-workload applications](deploying-apps.md#multi-workload-applications):
  describing a Service + Workers + Databases + a migration Task as one typed
  `Application` and deploying them in one ordered rollout with `nagarectl app deploy`.
- [Running workers](workers.md) — the `Worker` config (a headless `apps/v1`
  Deployment), its fields, and its optional exec/TCP/HTTP `liveness` probe.
- [Scheduled tasks](scheduled-tasks.md) — the `Task` config (a Kubernetes CronJob).
  Its `trigger` is `OnSchedule` with a cron `Schedule`, or `ReleaseOnly` for an
  `Application` pre-deploy hook whose CronJob stays suspended; `releaseHook name app
  command` builds one.
- [Bounded one-shot jobs](one-shot-jobs.md) — the finite `Job` config, hardened
  renderer, and deadline-based concurrency quota.
- [App lifecycle](app-lifecycle.md) — day-2 `app`/`deployments` commands using the
  health-check, limits, and multiple-domain fields above.
- [Build modes](build-modes.md) — prebuilt, Dockerfile, and Nixpacks builds.
- [Secrets](secrets.md) — managing the Kubernetes Secrets that `EnvSecretRef`
  points at.
- [Reference](reference.md) — platform identifiers, registry path, ports.
- [MasterPlan](../masterplans/2-type-safe-haskell-deployment-dsl-for-nagarectl.md)
  — the design rationale and the substrate decision. The source under
  `cli/nagare-dsl/` is the authoritative contract if anything here drifts.
