---
type: Reference
title: "Reference"
description: "Look up Nagare identifiers, context variables, commands, infrastructure contracts, ports, paths, and operational interfaces."
docId: DOC-29
tags: [nagare, commands, configuration, infrastructure, reference]
generated:
  by: human:nadeem
  at: 2026-09-12T21:26:55Z
---

# Reference

> **Status:** ✅ Working — a quick lookup for the fixed identifiers, config keys,
> recipes, ports, and paths you'll keep needing. Values reflect the current
> repo; if one drifts, the code is the source of truth.

---

## Default-example identifiers (derived from the active context)

These are the values for the default-example target (`tan-nb-exp` / `us-west1`).
For your own project they **derive from the active target context**: registry
host `<region>-docker.pkg.dev`, buckets `<project>-nagare-*`, SA
`nagare-node@<project>…`.

| Thing | Value (default example) |
| --- | --- |
| GCP project | `tan-nb-exp` |
| Region | `us-west1` |
| Zone | `us-west1-a` |
| Instance | `nagare-01` (`e2-standard-2`) |
| Generated host | `tan-nb-exp-nagare` (NixOS, flake attribute, and Tailscale identity) |
| Subnet CIDR | `10.10.0.0/24` |
| Node service account | `nagare-node@tan-nb-exp.iam.gserviceaccount.com` |
| Artifact Registry | `us-west1-docker.pkg.dev/tan-nb-exp/nagare` |
| Backup bucket | `tan-nb-exp-nagare-backups` |
| Image-staging bucket | `tan-nb-exp-nagare-images` |
| Data disk device | `/dev/disk/by-id/google-nagare-data` → mounted at `/var/lib/nagare` |
| Host age key (on host) | `/var/lib/sops-nix/age-key.txt` |
| k3s kubeconfig (on host) | `/etc/rancher/k3s/k3s.yaml` (mode `0640`, owner `root:wheel`) |
| NixOS `stateVersion` | `26.05` |

## Context store

The context store is user-level, not per-checkout:

```text
${XDG_CONFIG_HOME:-$HOME/.config}/nagare/
  contexts/<name>.env
  kubeconfigs/<name>.yaml
  current-context
```

Selection precedence is `--context` / `NAGARE_CONTEXT` > `current-context` >
in-repo profile > built-in default. Per-field values still follow environment >
context/profile > default, except guarded cloud scripts reject a project
override that disagrees with the selected context. See [Target contexts](contexts.md).

## Platform payload and workspace

Packaged operation separates release-owned assets from mutable context state.
`nagare-platform` installs the Pulumi program, cluster manifests, scripts, NixOS
source, documentation, and `justfile` as an immutable payload. Commands that may
generate files use a content-addressed copy below:

```text
${XDG_STATE_HOME:-$HOME/.local/state}/nagare/<context>/platform/<payload-id>-<digest>/
```

Run `nagarectl platform root` (or `--json`) to inspect the resolved payload and
workspace. Resolution is the packaged `NAGARE_PLATFORM_ROOT`, then a validated
source-checkout ancestor for contributor workflows; an explicitly configured
but incomplete payload fails without falling back. The packaged `nagare`
launcher runs operator recipes from the active workspace, so its current
directory does not need to be a Nagare checkout.

Encrypted cluster bootstrap credentials are not workspace assets. They default
to `${XDG_CONFIG_HOME:-$HOME/.config}/nagare/cluster-secrets/<context>/`; set
`NAGARE_CLUSTER_SECRETS_DIR` for an explicit operator-owned location. Source
checkouts still read a `cluster/secrets/` directory as a compatibility fallback,
but the public repository ships none.

Fetched Kubernetes credentials live at `kubeconfigs/<context>.yaml` by default. Each private
mode-`0600` file names its cluster, user, and current context after the Nagare context and points at
that context's generated host name. It is operator state, not part of the immutable workspace.

Reviewed infrastructure plans are operator-confidential directories chosen with
`infra preview --save-plan`; each contains `pulumi-plan.json`, `review.json`, and `metadata.json`.
An upgrade keeps the same bundle under its private transaction directory and records Pulumi apply
state in mode-`0600` `pulumi-apply-receipt.json`. This receipt is transaction-bound evidence; it is
not a file to edit or remove during recovery.
Per-context builder routing lives at
`${XDG_STATE_HOME:-$HOME/.local/state}/nagare/<context>/nix-builder/{ssh_config,builders}`. Both use a
private mode-`0700` directory and mode-`0600` files.

The `platform upgrade` and rollback commands below are legacy compatibility for
untouched contexts; after inventory admission they refuse mutation. An
inventory-backed context moves to a new release with `platform transition plan`
and `platform transition commit`; see
[Upgrades](upgrades.md#move-an-installed-context-to-a-new-release).

| Platform command | Does |
| --- | --- |
| `nagarectl platform status [--json]` | Compare CLI, payload, context, host, and cluster release identities. |
| `nagarectl platform adopt --version VERSION --yes` | Confirm observations and assign the first explicit release to a legacy context. |
| `nagarectl platform transition plan --out DIR [--take-over-fields]` | Review the next stage that moves an admitted context from its pinned release to this payload's (EP-172). Apply it with `inventory apply DIR --yes` and plan again until the review has no operations. A platform object whose fields another writer owns refuses the plan before the first stage is applied; `--take-over-fields` records those fields so the reviewed apply takes them over ([Repair configuration drift](../runbooks/inventory-operations.md#repair-configuration-drift)). The first admitted stage opens a transition marker in the store head; until the commit, only this payload's `nagarectl` applies, resumes, recovers or closes. |
| `nagarectl platform transition commit --yes` | Pin the context to this release once the inventory is idle, every platform scope has converged, and the payload, host and cluster report it; then close the transition. |
| `nagarectl platform upgrade --to VERSION --dry-run [--json]` | Persist Nix, Pulumi, and Kubernetes preflight results without mutating the target. |
| `nagarectl platform upgrade --apply --resume ID --yes` | Apply or resume a reviewed transaction; advance the context pin last. |
| `nagarectl platform upgrade status [ID] [--json]` | Inspect a selected or latest context-owned transaction. |
| `nagarectl platform upgrade recover-pulumi ID --outcome applied\|retry --yes` | Record an audited decision for an ambiguous or pre-receipt Pulumi outcome. |
| `nagarectl platform upgrade rollback ID --yes` | Reverse the release selection only when target metadata permits it. |
| `nagarectl release publish --repo OWNER/REPO --version VERSION --assets DIR [--yes]` | Review exact tag, commit, release manifest, checksums, and attachment bytes, including the candidate-bound EP-172 transition rehearsal record and platform metadata; with `--yes`, recover or publish a GitHub release through its provider-bound draft and verification receipt, then write a local completion observation beside the candidate files. This is a repository-level command and does not select a context. |
| `nagarectl release cleanup-starter --repo OWNER/REPO --version VERSION --assets DIR --release-id ID --asset-id ID --asset-name NAME [--yes]` | Review and, with `--yes`, remove one exact failed upload placeholder from the bound draft. Published or uploaded assets are refused. |

When invoking these platform commands from an immutable release without installing it, use
`nix shell "${TARGET_NAGARE}#nagare" -c nagarectl ...`. The `#nagare` package carries the
release-pinned operator tools; the smaller `#nagarectl` output is for application-only work.

See [Upgrades](upgrades.md) for compatibility states, recovery, and rollback
boundaries.

`nagarectl inventory export --out DIRECTORY` writes a private, digest-checked
history backup. `nagarectl inventory restore --from DIRECTORY` reviews its
context/project binding; `--yes` restores only into an empty local store.

Every command that plans a Kubernetes update refuses, before a review exists,
an object whose non-status fields another writer owns (a `kubectl patch`, say),
naming the object, the writer and its fields. `nagarectl inventory plan`,
`platform bootstrap plan`, `platform transition plan` and `app deploy
--save-plan` accept `--take-over-fields`, which records those fields in the
review so its apply takes them over; see
[Repair configuration drift](../runbooks/inventory-operations.md#repair-configuration-drift).

`nagarectl inventory plan --inventory DIRECTORY --retain-resource RESOURCE_ID
--out REVIEW` can review a compiled candidate that removes one accepted member
while keeping its scope and other members. Repeat `--retain-resource` for every
removed member. The saved review binds each removed member to its accepted scope
revision and observed provider identity. Apply it with `nagarectl inventory
apply REVIEW --yes`. This **retains the live resource** and reserves its
address; it does not stop a CronJob or delete any provider object. For supported
stateless Kubernetes resources, use a later `inventory collect --resource
RESOURCE_ID --out REVIEW` and separate reviewed apply after checking that no
consumer still depends on the retained resource.

A site that no longer declares a member (a dropped custom domain's route) is reviewed the same way from its
config: `nagarectl site deploy -f nagare/Config.hs --retain-resource RESOURCE_ID --save-plan REVIEW`, then
`nagarectl inventory apply REVIEW --yes`; collect a retained DomainMapping with
`nagarectl inventory collect --resource RESOURCE_ID --controller-descendants --out REVIEW`.

`nagarectl inventory retire --scope KIND:NAME --out REVIEW` reviews retention of
a whole accepted scope: every member stays live and retained, and nothing is
deleted. Repeat `--scope` to retire scopes that depend on each other in one
review (Knative Serving, Kourier and the certificate controller, for example).
A scope that still has consumers outside the review refuses with
`dangling-reference`; retire those consumers first. Contributed targets the
scope owns, such as the access backend map, are retained with it.

## Cloud context variables (also `nagare.target.env`)

Each context `.env` file uses the same flat schema as the git-ignored
`nagare.target.env` back-compat profile (documented by
`nagare.target.env.example`). `nagarectl init NAME` writes a named context;
unnamed `nagarectl init` writes the old `nagare.target.env`.

| Variable | Default | Derivation |
| --- | --- | --- |
| `CLOUDSDK_CORE_PROJECT` | `tan-nb-exp` | the GCP project id |
| `CLOUDSDK_COMPUTE_REGION` | `us-west1` | compute region |
| `CLOUDSDK_COMPUTE_ZONE` | `us-west1-a` | compute zone |
| `NAGARE_REGISTRY_HOST` | `us-west1-docker.pkg.dev` | `<region>-docker.pkg.dev` |
| `NAGARE_ARTIFACT_REGISTRY_ID` | `nagare` | the Artifact Registry repo id |
| `NAGARE_IMAGE_BUCKET` | `tan-nb-exp-nagare-images` | `<project>-nagare-images` |
| `NAGARE_BACKUP_BUCKET` | `tan-nb-exp-nagare-backups` | `<project>-nagare-backups` |
| `NAGARE_NIX_CACHE_ENABLED` | `0` | cloud-only Attic opt-in (`0` or `1`) |
| `NAGARE_CDN_ENABLED` | `0` | cloud-only Google CDN opt-in (`0` or `1`); projects `nagare:enableCdn` and `nagare:cdnApex: false` |
| `NAGARE_NIX_CACHE_BUCKET` | `tan-nb-exp-nagare-nix-cache` | `<project>-nagare-nix-cache` |
| `NAGARE_NIX_CACHE_NAR_SIZE_THRESHOLD` | `65536` | bytes; Attic splits a newly pushed NAR this large or larger into chunks. `0` stores every NAR whole, so a cache hit redirects to GCS. A malformed value is an error. See [Choose the chunking threshold](nix-binary-cache.md#choose-the-chunking-threshold). |
| `NAGARE_BASE_DOMAIN` | `apps.example.com` | wildcard apps domain |
| `NAGARE_CONTENT_DOMAINS` | — (none) | comma-separated content domains, each a registrable domain that must not equal, contain or be under the base domain. A direct cloud context creates a Cloud DNS zone, `*.D` and `D` records and the DNS-01 solver's grant per domain (`nagare:contentDomains`); a tunnel context creates none. `nagarectl domains check` reports each zone's name servers and whether public DNS delegates the domain to them. |
| `NAGARE_ACME_EMAIL` | — (none) | Let's Encrypt contact for the cluster's ACME account. **No default**; rendering the `letsencrypt-dns` ClusterIssuer refuses without it. See [ACME identity](contexts.md#acme-identity). |
| `NAGARE_ACME_DIRECTORY` | `production` | ACME service: `production`, `staging` (untrusted certs, looser rate limits), or an absolute `https://` directory URL. An unrecognized value is an error, not a fallback. |
| `NAGARE_INSTANCE_NAME` | `nagare-01` | the VM instance name |
| `NAGARE_MACHINE_TYPE` | `e2-standard-2` | GCE machine type; live changes are in-place stop/start resizes |
| `NAGARE_BOOT_DISK_TYPE` | `pd-balanced` | boot-disk type; changing a live VM replaces the instance |
| `NAGARE_BOOT_DISK_SIZE_GB` | `100` | boot-disk size in GB; changing a live value replaces the instance and its boot-resident k3s state; shrinking is unsupported |
| `NAGARE_DATA_DISK_SIZE_GB` | `100` | protected data-disk size in GB; growth only |
| `NAGARE_TARGET_PLATFORM` | `linux/amd64` | Docker/Nixpacks build platform for cloud node images |
| `NAGARE_BUILDER_PROJECT` | target project | GCP project of the context's x86_64 Nix builder; a different value also requires `--allow-shared-builder PROJECT`. |
| `NAGARE_BUILDER_ZONE` | target zone | GCE zone of the Nix builder. |
| `NAGARE_BUILDER_INSTANCE` | `nix-builder-x86` | GCE instance selected by the context-owned builder proxy. |
| `NAGARE_PULUMI_BACKEND` | `local` | Pulumi state backend: `local` (per-context `file://`) or `gcs` (opt-in remote, cloud-only). |
| `NAGARE_PULUMI_BACKEND_URL` | — (derived) | explicit `gs://bucket/path`; empty + `gcs` derives `gs://<project>-nagare-pulumi-state/nagare/<context>`. |
| `NAGARE_PLATFORM_VERSION` | current payload for new contexts | explicit per-context release intent; absent means legacy/unadopted. |
| `NAGARE_DEPLOYER` | — (none) | names a delegated deployer; the context reviews as `deployer:NAME` and runs only its delegated commands. See [Delegating deployments](delegating-deployments.md). |
| `NAGARE_OPERATOR` | — (none) | an optional name for the operator actor recorded in each review (`operator:NAME`); never set together with `NAGARE_DEPLOYER`. |
| `NAGARE_BACKUP_RECOVERY_POINT` | `hourly` | scheduled database backup objective: `hourly` (15-minute schedule; warning at 30 minutes, breach at one hour) or `daily` (daily schedule; warning at 25 hours, breach at 26 hours). Written into each reviewed backup CronJob's signed metadata; an unrecognized value is an error. Applies to local contexts too. |

See [Getting started](getting-started.md), [Target contexts](contexts.md), and
[`CLAUDE.md`](../../CLAUDE.md) for the configurable-isolation model.

## Local context variables (also `nagare.local.env`)

The git-ignored `nagare.local.env` (schema in `nagare.local.env.example`) is now
the back-compatible form of a `mode=local` context.

| Variable | Default example | Purpose |
| --- | --- | --- |
| `NAGARE_MODE` | `local` | mode switch; unset or `cloud` keeps cloud behavior |
| `NAGARE_REGISTRY_HOST` | `k3d-registry.localhost:5000` | local image registry |
| `NAGARE_BASE_DOMAIN` | `127-0-0-1.sslip.io` | loopback wildcard app domain |
| `NAGARE_TARGET_PLATFORM` | `linux/arm64` in the example | local image build platform |
| `NAGARE_LOCAL_OBJECT_STORE` | `http://minio.nagare-system.svc.cluster.local:9000/nagare-backups` | MinIO endpoint + bucket for local backups |

Local mode uses neither `NAGARE_ACME_EMAIL` nor `NAGARE_ACME_DIRECTORY`: it never
contacts Let's Encrypt. `just local-bootstrap` installs the `nagare-local-ca`
ClusterIssuer and configures Knative external-domain TLS to use it.

## Host-switch identity variables

The generated `host.nix`, not the GCE instance variable, is the default source for NixOS and
Tailscale identity. `nagarectl host name [--context NAME] [--json]` prints that validated name.

| Variable | Default | Purpose |
| --- | --- | --- |
| `NAGARE_HOST_ATTR` | generated host name | Nix attribute below `nixosConfigurations`; a direct troubleshooting override only. |
| `NAGARE_SSH_HOST` | `NAGARE_HOST_ATTR`, then generated host name | Logical Tailscale/SSH destination; use `NIX_SSHOPTS` to map that name through another transport such as an IAP localhost tunnel. |
| `NAGARE_SSH_USER` | `deploy` | User prepended to the logical SSH destination. |
| `NAGARE_INSTANCE_NAME` | `nagare-01` | GCE resource identity for `gcloud` and IAP; never a Nix attribute or host-switch SSH fallback. |

`nagarectl platform upgrade` replaces the first two values with the identity preserved in the
transaction's staged host flake, so inherited values from another context cannot redirect apply.

## `nagarectl context` commands

| Command | Does |
| --- | --- |
| `nagarectl context list` | List stored contexts and mark the current one. |
| `nagarectl context current` | Print the current context name. |
| `nagarectl context use NAME` | Set the current context, select its Pulumi stack/backend, and regenerate its config projection. |
| `nagarectl context show [NAME]` | Print a context bundle as `export VAR=value`; with no name, show the active context. |
| `nagarectl context create NAME [flags]` | Write a context. Flags include `--project`, `--region`, `--zone`, `--base-domain`, `--machine-type`, `--boot-disk-type`, `--boot-disk-size-gb`, `--data-disk-size-gb`, `--registry-host`, `--artifact-registry-id`, `--image-bucket`, `--backup-bucket`, `--enable-nix-cache`/`--disable-nix-cache`, `--enable-cdn`/`--disable-cdn`, `--enable-admin-api`/`--disable-admin-api`, `--enable-lifecycle-events`/`--disable-lifecycle-events`, `--enable-lifecycle-delivery`/`--disable-lifecycle-delivery` (sending defaults off), `--enable-csi-snapshots`/`--disable-csi-snapshots` (cloud-only, defaults off, needs `--project-number`), `--forge-namespace` and `--forge-account NAMESPACE/NAME` ([Kotei's Forge](persistent-storage.md#disk-snapshots-on-google-cloud), needs CSI snapshots), `--project-number`, `--nix-cache-bucket`, `--instance-name`, `--service-account-id`, `--target-platform`, `--mode`, `--local-object-store`, `--acme-email`, `--acme-directory` (`production`\|`staging`\|URL), `--pulumi-backend` (`local`\|`gcs`), `--pulumi-backend-url`, `--pulumi-backend-member`, `--force`, and `--use`. The cache is cloud-only and defaults off. Both ACME flags are optional here (unlike `nagarectl init`) because this command also writes local contexts. With `--force` on an existing context, only the passed flags change; every other field and the platform pin are kept. For admitted history, add `--save-plan DIR` to review compatible operational input changes, then run `context apply DIR --yes`. Authority/resource identity changes refuse; direct `--force` and `init NAME` remain guarded. |
| `nagarectl context delete NAME --save-plan DIR` | Review removal of the local profile, retaining its history locator and recovery material. Apply with `context apply DIR --yes`; no provider resources or history are deleted. Direct `--yes` remains available only before admission. |
| `nagarectl context apply DIR --yes` | Apply or resume a local profile review. Changes to shared history since review refuse before a new local effect. |
| `nagarectl context restore DIR --yes` | Restore the exact profile from a completed removal review in its original configuration root. Use its retained original profile to open existing history after removal; refuse another occupying profile, a foreign store/project, or migrated authority. |
| `nagarectl infra guard [--allow-replacement]` | Compatibility guard that previews and classifies protected replacements. New apply workflows use the saved-plan commands below. |
| `nagarectl infra preview --save-plan DIR [--allow-replacement]` | Guard, save, classify, and bind one Pulumi preview as a private immutable bundle. |
| `nagarectl infra apply --plan DIR --yes [--allow-replacement]` | Apply an inventory review through the shared executor, or re-run guards and apply an older Pulumi plan only while the context has no substantive inventory history. |
| `nagarectl infra forget-lost-vm` | Drop a lost VM's record from Pulumi state so the bootstrap can recreate it. Refuses unless GCP confirms the VM is gone and the refresh changes nothing else. Writes only Pulumi state. |
| `nagarectl infra destroy --save-plan DIR` | Review stateless cloud policy, retained scope retirement, then one eligible exact collection per invocation; preserve protected data, authority and dependency-blocked members. Apply each saved review separately. |
| `nagarectl host init [--context NAME] --ssh-public-key-file PATH... --sops-file PATH` | Atomically generate and Nix-evaluate a context-owned host flake. `--dry-run` needs no secrets file; `--force` preserves an existing encrypted file when `--sops-file` is omitted. |
| `nagarectl host place-age-key [--context NAME] --key-file PATH [--force] [--save-plan DIR]` | Save a reviewed credential transition with `--save-plan`; replacement pins the observed prior key and requires `--force`. Apply with `host apply` and the same `NAGARE_HOST_AGE_KEY_FILE`. Private key bytes stay outside reviews. Direct placement remains available only before inventory admission. |
| `nagarectl host plan --save-plan DIR [--age-key-file PATH] [--replace-age-key]` | Review operator host configuration under the unchanged accepted dependency lock; binds the exact host, closures and optional credential digest. |
| `nagarectl host apply DIR --yes` | Apply only a saved host review through the shared executor; use `inventory resume` for an interrupted transaction. |
| `nagarectl host show [--context NAME]` | Print the generated public operator module. |
| `nagarectl host path [--context NAME]` | Print the generated host-flake path. |
| `nagarectl host name [--context NAME] [--json]` | Print the generated NixOS/flake/Tailscale host name after validating that `host.nix` declares it exactly once. |
| `nagarectl kubeconfig plan --save-plan DIR` | Review the credentials of a cluster rebuilt on a new VM; the only way to accept credentials that differ from the accepted ones. Refuses a linked kubeconfig. |
| `nagarectl kubeconfig fetch [--context NAME] [--output FILE]` | Fetch k3s credentials through the context's project-confined IAP transport, normalize all identities and the API endpoint, and atomically install a private per-context kubeconfig. |
| `nagarectl cluster guard [--context NAME] [--json]` | Refuse unless ambient kubectl selects the named Nagare context and reports exactly its context-owned server node. Cloud Kubernetes mutation recipes run this automatically. |

`nagarectl --context NAME ...` is the global per-command target selector.
Shell recipes use `NAGARE_CONTEXT=NAME just <recipe>`.

## `justfile` recipes

| Recipe | Does | Plan |
| --- | --- | --- |
| `just` / `just default` | List all recipes | — |
| `just infra-preview --save-plan DIR` | Save and classify one guarded cloud-perimeter plan | MP-22 EP-136 |
| `just infra-up --plan DIR --yes` | Verify and non-interactively apply the exact reviewed plan | MP-22 EP-136 |
| `just infra-destroy --save-plan DIR` | Save the next inventory-managed cloud teardown stage | MP-23 EP-153 |
| `just vm-stop --operation-id ID --save-plan DIR` / `just vm-start --operation-id ID --save-plan DIR` | Review power changes for the accepted VM; apply the saved directory with `nagarectl inventory apply DIR --yes` | MP-23 |
| `nagarectl host image --save-plan DIR` (`just host-image --save-plan DIR`) | Review the next immutable image build or GCE publication stage. Apply with `inventory apply DIR --yes`, then review again. Bootstrap separately reviews the Pulumi image link and VM. | MP-23 EP-153 |
| `just nixos-registry-host` | Compatibility alias that shows the generated host module; it no longer writes source | MP-20 EP-107 |
| `just host-switch REVIEW_DIR` | Apply the exact saved host review; no-argument legacy switching refuses after inventory admission | MP-20 EP-107 |
| `just cluster-bootstrap` | Guard the selected cluster; apply cert-manager, Knative, Kourier, and config-domain; import the payload's patched latest net-certmanager controller; verify certificate policy | EP-4 ✅ / MP-22 EP-134, EP-138 |
| `just cluster-enable-tls` | Guard the selected cluster, then enable Knative external-domain TLS after DNS delegation | EP-4 / MP-22 EP-134 |
| `just job-runs-bootstrap` | Guard the selected cluster, then apply the two-slot ResourceQuota for deadline-bounded one-shot Jobs in `personal` | MP-18 EP-95 ✅ / MP-22 EP-134 |
| `just job-runs-status` | Show bounded-run quota use, admitted Pods, and `FailedCreate` backpressure events | MP-18 EP-95 ✅ |
| `nagare nix-cache-secret-init [--rotate]` | Write context-owned sops ciphertext for Attic JWT and GCS HMAC credentials | MP-18 EP-96 |
| `nagare nix-cache-publish` | Mirror the payload's digest-pinned Attic image into the selected registry | MP-18 EP-96 |
| `nagare nix-cache-bootstrap` | Reconcile the enabled Attic database, server, cache, policies, and consumer ConfigMap | MP-18 EP-96 |
| `nagare nix-cache-status` | Report readiness, public trust, retention, schedules, and ConfigMap digest without credentials | MP-18 EP-96 |
| `nagarectl nix-cache token --out FILE [--subject NAME] [--validity DURATION]` | Mint a pull-and-push token for `nagare-cache` inside the cluster into a new mode-0600 file (default subject `operator-push`, validity `1h`, at most `24h`); an existing file is refused | MP-18 EP-230 |
| `nagarectl nix-cache forward [--contract 1]` | Forward 127.0.0.1:18080 to the cache and print its endpoint, cache name and public key; stays open until interrupted. Refuses when the port is busy, since the server admits only that loopback host | MP-18 EP-230 |
| `nagarectl nix-cache push STORE-PATH... [--contract 1]` | Push store paths with their closures to the context's cache: mints a 15-minute token into a private directory, forwards, runs the packaged Attic client, and removes every credential on any exit. `--endpoint URL --token-file FILE [--cache NAME]` pushes to any Attic with no cluster contact | MP-18 EP-230 |
| `just context-show` | Print the selected kubectl context and API server without contacting the cluster | MP-8 |
| `just local-up` | Create local k3d cluster + local registry | MP-16 EP-82 |
| `just local-bootstrap` | Install Knative/Kourier locally with the `nagare-local-ca` TLS issuer | MP-16 EP-82 / EP-85 |
| `just local-minio` | Install local MinIO backup object store | MP-16 EP-84 |
| `just local-down` | Delete the local k3d cluster and registry | MP-16 EP-82 |
| `nagare local-smoke` (`just local-smoke` in a checkout) | Local zero-cloud smoke: reviewed image/deploy → reviewed volume/database backup+restore (MinIO) → HTTP 200; accepted resources remain for review | MP-16 EP-86 / MP-19 EP-101 |
| `nagare observability` (`just observability` in a checkout) | Guard the selected cluster, then install the Victoria stack + Grafana via Helm using context-owned encrypted Secrets | EP-5 / MP-19 EP-101 / MP-22 EP-134 |
| `just deploy-hello IMAGE_RESOURCE TAG` | Guard the selected cluster, then deploy the typed hello example through a reviewed Service scope. `IMAGE_RESOURCE` must name an accepted publication of the exact context-registry `hello:TAG` image. | EP-153 |
| `just status` | `kubectl get pods -A` + `kubectl get ksvc -A` | — |
| `just live-test` | Open an IAP/SSH-forwarded kube connection and print the `KUBECONFIG` to use | MP-8 EP-70 |
| `just smoke` | Run the cloud reviewed image/deploy, GCS volume round-trip, and HTTP check; accepted resources remain for review | EP-69 |

## Pulumi config keys (`infra/pulumi/Pulumi.<context>.yaml`)

These keys are a **derived projection of the active context**. `nagarectl init
NAME`, `nagarectl context use NAME`, and `nagarectl context create NAME --use`
write `infra/pulumi/Pulumi.<context>.yaml` in the resolved platform workspace
with `pulumi config set --stack <context>`. The generated stack config files are
context-local; you normally do not hand-edit them for a new project. Each
context also has its own file backend
and `PULUMI_HOME` under `${XDG_STATE_HOME:-$HOME/.local/state}/nagare/<context>/`.

A cloud context can instead store **state** in GCS by setting
`NAGARE_PULUMI_BACKEND=gcs` (see the context-variable table above); `PULUMI_HOME`
stays local and only `PULUMI_BACKEND_URL` points at
`gs://<project>-nagare-pulumi-state/nagare/<context>`. Migrate between backends
with `scripts/migrate-pulumi-backend.sh`. See
[Target contexts › Remote GCS Pulumi state](contexts.md#remote-gcs-pulumi-state-opt-in-cloud-contexts-only).

| Key | Required | Default | Notes |
| --- | --- | --- | --- |
| `gcp:project` | yes | `tan-nb-exp` | Your target project (default example `tan-nb-exp`). Seeded from the context by `nagarectl init` / `context use`. |
| `gcp:region` | yes | `us-west1` | |
| `gcp:zone` | yes | `us-west1-a` | |
| `nagare:imageBucket` | yes | `tan-nb-exp-nagare-images` | |
| `nagare:baseDomain` | no | `apps.example.com` | Set to your real apps domain. |
| `nagare:nagareImageSelfLink` | no | — | Set by `upload-images.sh`; **gates the VM**. |
| `nagare:instanceName` | no | `nagare-01` | |
| `nagare:machineType` | no | `e2-standard-2` | |
| `nagare:dataDiskSizeGb` | no | `100` | Data-disk (`/var/lib/nagare`) size in GiB. An increase is an in-place update and the filesystem grows online; shrinking is refused (`protect: true`). See [Growing the data disk](resizing-the-vm.md#growing-the-data-disk). |
| `nagare:bootDiskSizeGb` | no | `100` | Boot-disk size in GiB. Any live change replaces the instance and loses its boot-resident k3s state; shrinking is unsupported. Size it for the VM lifetime. |
| `nagare:bootDiskType` | no | `pd-balanced` | Changing a live VM's disk type forces instance replacement; pin the current type until a deliberate rebuild. |
| `nagare:vmDeletionProtection` | no | `true` | GCE refuses instance deletion/replacement while true. Disable only for the deliberate rebuild window, then re-enable. |
| `nagare:artifactRegistryId` | no | `nagare` | |
| `nagare:serviceAccountId` | no | `nagare-node` | Set a unique ID for an isolated second stack in the same project before preview. This optional Pulumi setting is not seeded from the context profile. |
| `nagare:backupBucket` | no | `tan-nb-exp-nagare-backups` | |
| `nagare:enableNixCache` | no | `false` | Opt in to the cloud-only Attic provider. |
| `nagare:nixCacheBucket` | no | `<project>-nagare-nix-cache` | Dedicated unversioned cache-chunk bucket. |
| `nagare:enableCdn` | no | `false` | Opt in to the standing, billable Google Cloud CDN load balancer. Inventory contexts set it through `NAGARE_CDN_ENABLED`. |
| `nagare:cdnApex` | no | `true` | Route the base-domain apex through a constructed CDN. Inventory contexts project `false`, so the apex stays on the VM. |
| `nagare:cdnCertificateMode` | no | `legacy` | Google edge-certificate migration: `legacy`, `prepare`, or `certificate-map`. Invalid text fails the Pulumi program. Existing stacks stay legacy until explicitly prepared and activated. |

## Pulumi stack outputs (the integration contract — names are stable)

`publicIp`, `apexIp`, `sshCommand`, `baseDomain`, `instanceName`, `serviceAccountEmail`,
`dataDiskName`, `dnsZoneName`, `artifactRegistry`, `backupBucket`, `nixCacheEnabled`,
`nixCacheBucket`, `nixCacheHmacAccessId`, secret `nixCacheHmacSecret`, `cdnGlobalIp`,
`cdnBackendService`, `cdnUrlMap`, `cdnCertificate`, `cdnCertificateMap`,
`cdnCertificateMode`.

`publicIp` is the VM and wildcard-DNS target. `apexIp` is the exact base-domain target: it equals
`cdnGlobalIp` when the opt-in CDN component exists and otherwise equals `publicIp`.

```bash
pulumi -C infra/pulumi stack output <name>
```

## Firewall / ports

| Port | Source | Purpose |
| --- | --- | --- |
| `80`, `443` TCP | `0.0.0.0/0` | Kourier ingress (k3s ServiceLB binds host 80/443) |
| `22` TCP | `35.235.240.0/20` (IAP only) | SSH via IAP tunnel — never public |
| `41641` UDP | `0.0.0.0/0` | Tailscale direct connections (optimization; relays work without it) |
| `6443` | `tailscale0` (trusted iface) | kube-apiserver — reachable over the tailnet only |

## On-host storage layout (`/var/lib/nagare`)

Created by the `nagare-data-layout` unit *after* the data-disk mount:

```text
/var/lib/nagare/
  victoria-metrics/    # VictoriaMetrics data (EP-5)
  victoria-logs/       # VictoriaLogs data (EP-5)
  victoria-traces/     # VictoriaTraces data (EP-5)
  postgres/            # host Postgres data (Tier 3)
  sqlite/              # SQLite app data (Tier 2, Litestream → GCS)
  backups/             # local backup staging (EP-7)
  local-path/          # k3s local-path-provisioner volumes
```

## k3s server flags (`nixos/hosts/nagare-01/k3s.nix`)

```text
--disable=traefik
--write-kubeconfig-mode=0640
--write-kubeconfig-group=wheel
--secrets-encryption
--default-local-storage-path=/var/lib/nagare/local-path
```

ServiceLB (Klipper) is **left enabled** — Kourier's `LoadBalancer` Service needs
it. Only Traefik is disabled.

## Scripts (`scripts/`)

| Script | Purpose |
| --- | --- |
| `lib/target.sh` | Sourced helper: resolves the active context, sets `TARGET_PROJECT`/`REGION`/`ZONE`, exports `NAGARE_REGISTRY_PREFIX`, and runs the fail-closed `_require_target_project` guardrail. Every script sources it. |
| `lib/host.sh` | Resolve and validate `NAGARE_HOST_FLAKE`, defaulting to `nagarectl host path` for the active context. |
| `enable-apis.sh` | Enable the six GCP service APIs against the target project (run by `nagarectl init`). |
| `upload-images.sh` | Artifact transport for reviewed image builds/publication. Inspection requires a running builder and cannot implicitly start it; old payloads without the read-only inspection protocol refuse. |
| `nix-builder-proxy.sh` | Packaged as `nagare-nix-builder-proxy`; start one positional project/zone/instance and proxy SSH through an IAP local tunnel. |
| `host-switch.sh` | Internal reviewed host transport, or guarded compatibility switching before inventory admission; apply the active generated host flake over its logical Tailscale/SSH name; `--dry-run` prints the GCE instance, Nix attribute, and SSH target separately. |
| `setup-nix-builder.sh` | Provision the on-demand x86_64-linux Nix builder. |
| `nix-builder-startup.sh.tpl` | Startup-script template for the builder VM (no project literal). |
| `iap-ssh.sh` | IAP-tunneled `ssh`/`scp`/`recv-file`/`tunnel` wrapper (macOS-safe), exposed from installed releases as `nagare iap-ssh`. |
| `live-test.sh` | Open the IAP + SSH kube-apiserver forward, fetch/rewrite kubeconfig, and print the environment to use. |
| `vm-power.sh` | Context-guarded VM `start`/`stop` implementation used by the `just` recipes. |
| `migrate-pulumi-backend.sh` | Export/import one context's state between its local file backend and opt-in GCS backend. |
| `live-smoke.sh` | Cloud reviewed deploy + GCS-backed volume snapshot/restore + HTTP acceptance path; retains accepted resources. |
| `local-smoke.sh` | Zero-cloud k3d/MinIO equivalent of the reviewed live smoke path; retains accepted resources. |

### `nagarectl init` (onboarding)

`nagarectl init [NAME]` is the guided onboarding command (the one command
permitted to drive Pulumi/gcloud). Flags: `--project`, `--region`, `--zone`,
`--base-domain`, `--machine-type`, `--boot-disk-type`, `--boot-disk-size-gb`,
`--data-disk-size-gb`, `--acme-email`, `--acme-directory` (`production`\|`staging`\|URL),
`--pulumi-backend` (`local`\|`gcs`), `--pulumi-backend-url`,
`--pulumi-backend-member`, `--force`, `--skip-preflight`, `--skip-enable`,
`--skip-seed`, `--dry-run`. `--acme-email` is **required**: on a terminal it is
prompted for, and a non-interactive run without it exits non-zero naming the
flag. With `NAME`, it preflights gcloud auth + the six operator IAM roles,
writes a named context, sets it current, runs `enable-apis.sh`, and seeds that
context's Pulumi keys. Without `NAME`, it writes the legacy `nagare.target.env`.
Both forms refuse before preflight or provider writes when the selected existing
context has substantive resource inventory history.
See
[Bring-your-own-project onboarding](onboarding-bring-your-own-project.md).

## IAM granted to `nagare-node`

| Role | Scope | Why |
| --- | --- | --- |
| `roles/dns.admin` | Nagare managed zone only | cert-manager writes Let's Encrypt DNS-01 challenge records |
| `roles/dns.reader` | project | cert-manager discovers the configured managed zone before writing its challenge |
| `roles/artifactregistry.writer` | project | `nagarectl` pushes images |
| `roles/storage.objectAdmin` | backup bucket only | EP-7 backup jobs write to GCS |

All via **non-authoritative** `*IAMMember` resources (never clobber the shared
project's existing bindings).

## Global `nagarectl` target selection

The global parser accepts `nagarectl --context NAME ...`. Commands that resolve
a Nagare target context use it instead of `NAGARE_CONTEXT` or the
current-context pointer. Kubernetes-only lifecycle commands still use the
current `kubectl` context, so verify that it names the same target before a live
operation.

## `nagarectl deploy`, `app`, and `deployments`

| Command | Does |
| --- | --- |
| `nagarectl deploy [-f FILE] [--dry-run]` | An accepted `--image-resource` and explicit tag are required. Deploy publishes and applies a standard reviewed Service change, `--save-plan` saves its review, and `--dry-run` prints the public scope. Publish an image archive first with `app image-plan`. |
| `nagarectl app image-plan --registry-reference REPOSITORY@sha256:DIGEST --key KEY --save-plan DIR` | Verify an existing single-platform OCI manifest in the context's authorized registry and save its inventory review. Apply it with `inventory apply DIR --yes` and read its accepted identity with `inventory image-references --contract 1`. A rendered application may then select that resource with `app deploy --rendered FILE --image-resource ID --tag TAG`. The workload uses the saved digest and the release record uses the explicit tag as its label. |
| `nagarectl app deploy [-f FILE] [--dry-run] [--json]` | An accepted `--image-resource` and explicit tag are required. Deploy publishes and applies a standard reviewed app change, `--save-plan` saves its review, and `--dry-run` prints the public scope. Publish an image archive first with `app image-plan`; its `--build-input-resource RESOURCE-ID` option binds accepted Build channels used by the external build. Google CDN requires `--cdn-backend-resource RESOURCE-ID` naming the accepted platform BackendService; Cloudflare requires an accepted platform zone grant selected by `CF_ZONE_ID`. Aggregate hooks require `--hook-affects TASK=database:NAME` or `TASK=RESOURCE-ID` for each affected resource, or `--hook-no-data-effects TASK`. With `--save-plan`, `--take-over-fields` records fields another writer manages on drifted objects so the reviewed apply takes them over; see [Repair configuration drift](../runbooks/inventory-operations.md#repair-configuration-drift). |
| `nagarectl app render [-f FILE] [--out PATH]` | Run the Application config program once and print its `rendered-application` document. Needs no context, store or credentials. `worker render` and `site render` do the same for a standalone worker and a site. |
| `--rendered PATH` | Accepted by `app check`, `app deploy`, `worker deploy`, `site deploy` and `site preview deploy` in place of `-f`, exactly one of the two. It decodes the document as data with no GHC and runs no program. A deployer context (`NAGARE_DEPLOYER`) refuses every config program and must use it. |
| `nagarectl app list [-n NS] [--all]` | List Nagare-managed Knative apps; `--all` includes unmanaged Services. |
| `nagarectl app get NAME [-n NS]` | Show image, revision, URL, readiness, and config-enriched limits/domains when available. |
| `nagarectl app logs NAME [--follow] [--tail N]` | Show or stream current app logs. |
| `nagarectl app restart NAME` | Create a fresh revision and bring a stopped app back online. |
| `nagarectl app stop NAME` | Recoverably take an app offline. |
| `nagarectl app delete NAME --save-plan DIR [--scope-key KEY]` | Save retirement of an accepted application or standalone web-Service scope. Apply the review separately; managed members remain retained until their own collection reviews. |
| `nagarectl deployments list NAME` | List recorded deployment ids newest first. |
| `nagarectl deployments logs NAME [DEPLOYMENT_ID]` | Show logs for the live revision or one recorded deployment. |

See [Deploying apps](deploying-apps.md) and [App lifecycle](app-lifecycle.md).

## `nagarectl task` and `worker`

| Command | Does |
| --- | --- |
| `nagarectl task list [APP] [-n NS]` | List managed CronJobs, optionally for one app; use `-` for app-less tasks. |
| `nagarectl task run APP TASK --run-id ID [--save-plan DIR]` | Create a stable reviewed Job from the accepted CronJob; apply now or save its review. `--dry-run` alone prints a read-only legacy command preview. |
| `nagarectl task logs APP TASK [--follow] [--tail N]` | Show the latest task-run Pod logs. |
| `nagarectl task delete APP TASK --save-plan DIR` | Save the next reviewed CronJob suspension, retention, or collection stage for an accepted task; apply each review before planning the next. Without `--save-plan`, print a read-only preview. |
| `nagarectl worker deploy [-f FILE] [--dry-run]` | An accepted `--image-resource` and explicit tag are required. Deploy publishes and applies a standard reviewed worker change, `--save-plan` saves its review, and `--dry-run` prints the public scope. Publish an image archive first with `app image-plan`. |

These are separate from the finite `Nagare.Dsl.Job` library contract, which has
no `nagarectl job` command. See [Scheduled tasks](scheduled-tasks.md),
[Running workers](workers.md), and [Bounded one-shot jobs](one-shot-jobs.md).

## `nagarectl access`

| Command | Does |
| --- | --- |
| `nagarectl access grant --host HOST --user USER --save-plan DIR` | Review one direct En viewer grant bound to the accepted protected host; USER is the email the person signed up with (resolved to exactly one Shomei user id, or refused) or a `user_…` id; apply with `inventory apply DIR --yes`. |
| `nagarectl access grant --delegation NAME --team TEAM --save-plan DIR` (and `access revoke --delegation …`) | Review the team's viewer grant on a delegation, which opens every protected host in the delegation's namespaces ([Delegation-wide access](access.md#delegation-wide-access)). |
| `nagarectl access revoke --host HOST --user USER --save-plan DIR` | Review removal of that accepted grant, preserving other relationships and scopes. |
| `nagarectl access list --host HOST` | List users whose relationships expand to the host's `access` permission. |
| `nagarectl access portal sync --save-plan DIR` | Review the complete accepted backend/portal settings and a Shomei rollout; apply with `inventory apply DIR --yes`. |

`access list` and the direct grant and revoke forms take `--en-url URL` or
`NAGARE_EN_URL`. Reviewed grants reach the context's En through their own
port-forward and refuse `--en-url`; they need private `NAGARE_EN_API_KEY` for
planning, apply, recovery and status, and an En service supporting atomic
relationship preconditions. Direct forms refuse after
inventory initialization. See [Identity-aware access](access.md).

## `nagarectl delegation`

| Command | Does |
| --- | --- |
| `nagarectl delegation create NAME --namespace NS... --kinds KIND... --image-repository PATH --team TEAM [--host-suffix LABEL...] [--build-namespace NS] [--quota-cpu C --quota-memory M --quota-pods N] --save-plan DIR` | Review scope `platform:delegation-NAME`: the delegated namespaces with a quota and limits each, the optional build namespace, and the record in `nagare-system`. |
| `nagarectl delegation revoke NAME --save-plan DIR` | Review revoking the delegation and its deployer's authority; namespaces and their workloads are kept. |
| `nagarectl delegation credentials NAME --out DIR [--duration D] [--contract 1]` | Issue the deployer's private credential directory: its context, an in-cluster kubeconfig with a bound token, the builder's kubeconfig and the store key. Running it again rotates: earlier tokens and keys are retired once the new directory is written. |
| `nagarectl delegation show NAME [--contract 1]` | Show the accepted delegation from the store alone. |
| `nagarectl inventory history [--limit N] [--contract 1]` | List transactions newest first with state, scopes, actor and source. |

Deploys accept `--source-repository URL`, `--source-run URL` and, where they have no `--source`,
`--source-revision REF`. See [Delegating deployments](delegating-deployments.md).

## `nagarectl site` commands (static & full-stack hosting)

| Command | Does |
| --- | --- |
| `nagarectl site deploy` | Requires `--skip-build`, an accepted `--image-resource`, and an explicit tag. Publishes and applies a reviewed static or server site; `--save-plan` saves its review and `--dry-run` prints the public scope. With `--contract 1`, `--dry-run` prints a `deploy-preview` document and `--save-plan` a `saved-review` document; a live deploy refuses `--contract`. Google CDN requires `--cdn-backend-resource RESOURCE-ID` naming the accepted platform BackendService; Cloudflare requires an accepted platform zone grant selected by `CF_ZONE_ID`. |
| `nagarectl site deploy --dry-run` | Print the canonical public site scope, with its configuration digest and reviewed inputs, after checking accepted dependencies; no mutation. With `--contract 1` it prints the `deploy-preview` document instead. |
| `nagarectl site releases` | List recorded releases (per-site ConfigMap; `*` = live). |
| `nagarectl site list` | List the active context's recorded sites (static and server sites, application web services; previews with `--include-previews`) from its inventory store alone: namespace, name, recorded state (`converged`, `pending`, `never-converged`) and declared hostnames. `-n NS` selects one origin namespace. `--json` or `--contract 1` prints the versioned `site-list` document (`docs/api/README.md`). It inspects no workload, DNS or certificate, so a `converged` site is recorded as deployed, not checked healthy; use `inventory status` and `domains check` for live state. |
| `nagarectl site rollback RELEASE_ID` | Save a review to select an accepted prior release and image publication, then apply it separately. Requires `--image-resource` and `--save-plan`; Google CDN also requires an accepted `--cdn-backend-resource RESOURCE-ID`, while Cloudflare uses its accepted zone selected by `CF_ZONE_ID`. |
| `nagarectl site preview deploy --name NAME` | Requires `--skip-build`, an accepted `--image-resource`, and an explicit tag. Publishes and applies a reviewed static or server preview with accepted overlay stores; `--save-plan` saves its review and `--dry-run` prints the public scope. |
| `nagarectl site preview list` / `delete NAME` | List previews / save a required retirement review for a preview; collect its members in separate reviews. |

See the [Static & full-stack site hosting](static-hosting.md) guide. The webhook
runner `nagared` (`cluster/bootstrap/nagared/`) does Git-triggered deploys.

## `nagarectl broker` commands

| Command | Does |
| --- | --- |
| `nagarectl broker create redpanda NAME` | With all three recovery options, publish and apply a reviewed broker and its topics; `--save-plan` saves the review. Live create requires these inputs in every context. |
| `nagarectl broker create redpanda NAME --dry-run` | Print the broker manifests and topic plan; no cluster changes. |
| `nagarectl broker list` | List managed brokers in a namespace. |
| `nagarectl broker get NAME` | Show provider, version, bootstrap, PVC, readiness, metrics endpoint health, and VictoriaMetrics scrape status. |
| `nagarectl broker restart NAME` | Roll the broker StatefulSet and wait for readiness. |
| `nagarectl broker delete NAME --yes` | Delete the StatefulSet and Service; keep the PVC unless you delete it explicitly. |

See the [Messaging brokers](messaging-brokers.md) guide.

## `nagarectl env` / `nagarectl secret` commands (app env & secrets)

The app identity comes from the loaded config (`-f/--config`, default
`nagare/Config.hs`), not the literal `APP`. Scope defaults to `runtime`
(`--runtime`/`--build`/`--preview` may be combined). Every mutating command takes
`--dry-run` (prints the would-be ConfigMap/Secret manifest; no side effects).

| Command | Does |
| --- | --- |
| `nagarectl env list APP [--all]` | List managed env keys/values (runtime scope; `--all` = all scopes). |
| `nagarectl env set APP KEY VALUE [scope] [--save-plan DIR]` | Review and set one managed env key in the per-app ConfigMap. |
| `nagarectl env delete APP KEY [scope] [--save-plan DIR]` | Review and remove one managed env key. |
| `nagarectl env sync APP --file FILE [--merge \| --reconcile-exact] [scope] [--save-plan DIR]` | Review a dotenv import (`--merge` keeps other keys; `--reconcile-exact` replaces the store). |
| `nagarectl secret set APP KEY [scope] --version TOKEN [--save-plan DIR]` | Review one Secret write; value comes from **stdin**, never argv. |
| `nagarectl secret list APP [--all]` | List secret key **names** only (never values). |
| `nagarectl secret delete APP KEY [scope] --version TOKEN [--save-plan DIR]` | Review removal of one Secret key. |

Managed values live in `nagare-env-<app>-<scope>` (ConfigMap) and
`nagare-secret-<app>-<scope>` (Secret); the running Service reads the runtime pair via
`envFrom`. See the [Environment and secrets](env-and-secrets.md) guide.

## `nagarectl storage` commands (persistent volumes)

App identity comes from the loaded config (`-f/--config`, default
`nagare/Config.hs`), like the `env`/`secret` commands. Volumes are declared in
the typed config (`volumes` field); `nagarectl deploy` provisions one PVC per
volume *before* the Service.

| Command | Does |
| --- | --- |
| `nagarectl storage list APP` | List the app's volumes: volume name, PVC name, size, bound status, storage class, whether it can be copied as a disk snapshot, node path (`MISSING` if a declared volume has no PVC yet). |
| `nagarectl storage csi-status` | Report whether the context's opt-in disk snapshot driver is `disabled`, `pending`, `ready` or `degraded`, with each failed check. Exits 1 when degraded. `doctor` and `server status` show the same result as one line once the context asked for the driver. Also lists Google disks and copies that no cluster object names. |
| `nagarectl storage snapshots APP VOLUME --backend csi [--namespace NS]` | List a volume's accepted disk snapshots: ID, status (`ready`, `pinned`, `unfinished`, `pruned`), age, expiry, restore size and the restores that use each. |
| `nagarectl storage snapshot\|restore\|prune-snapshot … --backend csi [--namespace NS]` | The three commands below for [disk snapshots](persistent-storage.md#disk-snapshots-on-google-cloud) of a `gce-pd` volume, instead of archives. They take no `--bucket` or `--dry-run`. `--namespace` acts on the accepted application without its config. |
| `nagarectl storage pin-snapshot APP VOLUME SNAPSHOT_ID --receipt FILE --quantum SIZE --save-plan DIR [--namespace NS]` | Review [keeping a disk snapshot for Kotei's Forge](persistent-storage.md#disk-snapshots-on-google-cloud). The receipt must match the snapshot's recorded evidence; applying the review approves it. |
| `nagarectl storage unpin-snapshot APP VOLUME SNAPSHOT_ID --save-plan DIR [--namespace NS]` | Review releasing a pinned snapshot, once no claim, Forge request or Google disk made from it is left. |
| `nagarectl storage inspect APP VOLUME` | `kubectl describe` the volume's PVC in detail. |
| `nagarectl storage snapshot APP VOLUME --snapshot-id ID --save-plan DIR [--expires-at UTC] [--bucket B]` | Save a reviewed, create-only archive and checksum receipt Job for an accepted PVC. The default expiry policy is `retain`; `--expires-at` uses `YYYY-MM-DDTHH:MM:SSZ`. Apply with `inventory apply DIR --yes`. `--dry-run` prints a read-only legacy Job preview. |
| `nagarectl storage restore APP VOLUME BACKUP_ID --restore-id ID --save-plan DIR [--bucket B]` | Save a reviewed scratch PVC and Job from an accepted, unexpired snapshot receipt. Apply with `inventory apply DIR --yes`. Live `--into-live` is unavailable; `--dry-run` prints the older read-only preview. |
| `nagarectl storage prune-snapshot APP VOLUME BACKUP_ID --save-plan DIR [--bucket B]` | Save a separate expiry-gated review to delete one accepted snapshot archive and receipt after checking their current hashes and versions. Accepted restore dependencies refuse pruning. Apply with `inventory apply DIR --yes`. |

PVCs are named deterministically `nagare-vol-<app>-<volume>` and labelled
`nagare.dev/managed-by: nagarectl` + `nagare.dev/app=<app>` + `nagare.dev/volume=<volume>`
(the storage commands discover them by these labels). Reviewed snapshots land at
`gs://<backup-bucket>/manual-volumes/<namespace>/<app>/<volume>/<id>.tar.gz` in cloud mode or
`s3://nagare-backups/manual-volumes/<namespace>/<app>/<volume>/<id>.tar.gz` in local mode. A
volume's data lives on the host under `/var/lib/nagare/local-path/` (or the k3d
node's local-path storage in local mode). Restore with
`nagarectl storage restore APP VOLUME BACKUP_ID --restore-id ID --save-plan DIR`
and `inventory apply DIR --yes` (scratch-first).
See the [Persistent storage](persistent-storage.md) guide.

## `nagarectl db` commands (managed databases)

A managed database (Postgres/Redis/ClickHouse) is a separate typed `Database`
resource, not an app field. `db create` generates a password, writes the managed
Secret `nagare-db-<name>`, and provisions a single-replica StatefulSet + ClusterIP
Service + `local-path` PVC (+ a daily backup CronJob). Resources are discovered by
the labels `nagare.dev/managed-by: nagarectl` + `nagare.dev/database=<name>` +
`nagare.dev/engine=<engine>`.

| Command | Does |
| --- | --- |
| `nagarectl db list [-n NS]` | Table of managed databases: name, engine, version, size, status, host. |
| `nagarectl db create ENGINE NAME [--version V] [--size Q] [--memory Q] [--config F] --recovery-backup B --recovery-key-version V` | Publish and apply a reviewed database; `--save-plan` saves the review. |
| `nagarectl db get NAME` | Detail: engine, version, size, in-cluster host, retention, ready, Secret key names. |
| `nagarectl db shell NAME` | New interactive sessions are deferred. Existing admitted sessions retain evidence-bound recovery. |
| `nagarectl db shell NAME --session-id ID --recovery-backup ID --save-plan DIR` | New reviewed maintenance sessions are deferred. |
| `nagarectl db restart NAME` | Roll the StatefulSet and wait for ready. |
| `nagarectl db delete NAME --save-plan DIR` | Save a reviewed retirement that retains provider resources; apply separately. |
| `nagarectl db backup NAME --backup-id ID --save-plan DIR` | Save a reviewed manual backup Job and apply separately. |
| `nagarectl db backup-receipt NAME --backup-id ID --save-plan DIR` | Verify one accepted completed manual backup against stored bytes and save a reviewed durable receipt record; apply separately, then review Job collection separately. |
| `nagarectl db backup-receipts NAME` | List scheduled backup receipts; an exact `--backup-id ID --save-plan DIR` ingests a verified run for review and apply, and `--all --save-plan DIR` ingests every verified, not-yet-ingested run in one review. |
| `nagarectl db escrow-signing-key NAME [--output FILE]` | Write the scheduled-backup signing key, bound to the observed Secret and source UIDs, to a create-only sops-encrypted escrow in operator material. |
| `nagarectl db verify-escrowed-backup NAME --backup-id ID [--escrow FILE]` | Verify one scheduled backup's receipt, source identities and archive hash with only the escrow and the object store; grants no restore authority. |
| `nagarectl db app-database escrow-signing-key NAME [--output FILE]`, `nagarectl db app-database verify-escrowed-backup NAME --backup-id ID [--escrow FILE]` | The same escrow and verification for one app database's scheduled backups. See [Escrow the signing key](backups-and-disaster-recovery.md#escrow-the-signing-key-off-the-cluster). |
| `nagarectl db app-database restore-rebuilt NAME --backup-id ID --restore-id RID --save-plan DIR [--escrow FILE]` | After losing the server: review loading a backup, verified with its escrowed key, into the rebuilt server's empty databases. |
| `nagarectl db prune-scheduled-backups NAME --save-plan DIR` | Review the removal of accepted scheduled runs past the retention policy (every point 48 h, the newest per day 30 days, always the newest). Admission re-evaluates the policy. Deletes are pinned to the reviewed version or GCS generation. |
| `nagarectl db recover-scheduled-prune NAME BACKUP_ID --failed-review DIR --save-plan DIR` | Recover an already-admitted partial prune against its original failed review and exact provider evidence. |
| `nagarectl db restore NAME BACKUP_ID --restore-id ID --save-plan DIR` | Save a reviewed PostgreSQL or ClickHouse scratch restore Job, or Redis scratch Service/PVC/StatefulSet and verification Job; apply separately. |
| `nagarectl db restore NAME SOURCE_ID --into-live --recovery-backup RECOVERY_ID --restore-id ID --save-plan DIR` | New live overwrite reviews are deferred; recover an already-admitted review through its original transaction and fence. |

Database create/backup/restore have read-only legacy Job rendering under
`--dry-run`; reviewed plans show the actual live operations. An app references a database by name
(the `databases` field on `Deployment`) and receives the per-engine connection
env at deploy time. Backups land at
`gs://<backup-bucket>/databases/<name>/<timestamp>.<ext>` in cloud mode or
`s3://nagare-backups/databases/<name>/<timestamp>.<ext>` in local mode. See the
[Managed databases](managed-databases.md) guide.

### App databases on a shared server

| Command | Does |
| --- | --- |
| `nagarectl db app-database plan --config FILE [--save-plan DIR]` | Plan every app database a config declares through `emitAppDatabases`: Secrets, users, databases, grants, reviewed exceptions, limits, and readers. Without `--save-plan`, print the operations or `no operations`. |
| `nagarectl db app-database list [-n NS]` | List accepted app databases with their servers. |
| `nagarectl db app-database rotate NAME --user runtime\|migration\|reader-NAME --save-plan DIR` | Review a new password for one user: the Secret first, then the user. Restart bound workloads afterwards. |
| `nagarectl db app-database quiesce NAME [--users runtime[,migration]] --save-plan DIR` | Review a maintenance window: logins off, the backup schedule paused, then a drain proves no session, scheduled run or ClickHouse mutation remains. |
| `nagarectl db app-database resume NAME --save-plan DIR` | Review the end of a quiesce: exactly the quiesced users log in again and the schedule comes back. |
| `nagarectl db app-database backup NAME [--backup-id ID] --save-plan DIR` | Review an on-demand backup with the schedule's own Job, quiesced or not; ingest it with `backup-receipts --backup-id JOB_UID`. |
| `nagarectl db app-database evidence NAME [-n NS] [--json]` | Print what the last quiesce, backup and resume recorded: server identity, blocked users, drain, transactions, and the ingested receipt. |
| `nagarectl db app-database backup-receipts NAME (--backup-id JOB_UID\|--all) --save-plan DIR` | Review ingestion of verified scheduled runs, the authority a restore consumes. |
| `nagarectl db app-database restore NAME --backup-id JOB_UID --restore-id ID [--rebuilt] --save-plan DIR` | Review a restore into scratch databases, or with `--rebuilt` into the empty declared databases of a rebuilt server; other apps are untouched. |
| `nagarectl db app-database prune-scheduled-backups NAME --save-plan DIR` | Review removal of scheduled runs past the retention policy. |
| `nagarectl db app-database recover-scheduled-prune NAME BACKUP_ID --failed-review DIR --save-plan DIR` | Review deletion of the exact receipt left by an abandoned partial prune. |
| `nagarectl db app-database retire NAME --save-plan DIR` | Review retirement: logins and grants off, databases and Secrets kept. |

Apply each saved review with `nagarectl inventory apply DIR --yes`. See
[Sharing one server between apps](managed-databases.md#sharing-one-server-between-apps).

## `nagarectl cdn` commands

| Command | Does |
| --- | --- |
| `nagarectl cdn list [-n NS] [--all-namespaces]` | List CDN-fronted hostnames, providers, and edge state. |
| `nagarectl cdn status HOST` | Show provider, DNS target, cache config, readiness, and Certificate Manager state. In `prepare`, print the exact map-activation command only after the certificate is `ACTIVE`. |
| `nagarectl cdn purge HOST [--path PATH ...] [--whole-zone] --purge-id ID --save-plan DIR` | Review a Cloudflare hostname or exact URLs; explicit `--whole-zone` uses the platform zone owner and displays its full blast radius. Apply with `inventory apply DIR --yes`. Provider acceptance is durable; uncertain requests never replay automatically. |
| `nagarectl cdn disable HOST --save-plan DIR` | Review the accepted hostname routing back to the origin. Google preserves its exact record; Cloudflare preserves its identity as DNS-only and withdraws only its cache contribution. Apply with `inventory apply DIR --yes`. Legacy direct forms support `--dry-run`. |

See [CDN (edge caching)](cdn.md).

## Platform inspection and cleanup commands

| Command | Does |
| --- | --- |
| `nagarectl server status [--skip-vm]` | Print one-screen VM, host age-key, disk, Kubernetes, ingress, observability, app, database, and backup inventory. Ready is `OK`; confirmed missing/invalid is `FAIL`; an old or unreachable host is `UNKNOWN`. `--skip-vm` avoids the shared IAP/SSH host probe. |
| `nagarectl doctor [--skip-vm]` | Run platform health checks with remediation hints; a confirmed host age-key failure points to `nagarectl host place-age-key --key-file <private-key-file>` and exits 1. `UNKNOWN` remains a warning. |
| `nagarectl cluster certificate-policy` | Fail if a public ACME certificate contains an internal name or a public wildcard belongs to an unlabeled namespace. |
| `nagarectl domains list [-n NS] [--all-namespaces] [--base-domain DOMAIN] [--json]` | Show live public DNS, route, and certificate observations. Partial/unavailable observations still exit successfully; JSON schema version is 1. |
| `nagarectl domains check [-n NS] [--all-namespaces] [--base-domain DOMAIN] [--json]` | Print the same inventory and exit non-zero for missing/mismatched DNS, unavailable or unready routes, or non-ready certificates while TLS is enabled. |
| `nagarectl domains tls HOST [--json] [--renew --yes]` | Show the certificate issuance chain of one DomainMapping host (DomainMapping, Knative Certificate, cert-manager Certificate, latest CertificateRequest, ACME Order, Challenges) with a verdict of `ready`, `issuing`, `failed`, `rate-limited` or `incomplete`, the upstream error, and cert-manager's next retry. Never reads Secrets. `--renew --yes` triggers one re-issuance of an owned host whose verdict is `failed`; see [Certificate did not issue](cluster-bootstrap.md#certificate-did-not-issue). JSON schema version is 1. |
| `nagarectl events list [--first N] [--after CURSOR [--refresh]] [--last N] [--before CURSOR] [--type TYPE]... [--scope KIND:NAME [--member RESOURCE]] [--json \| --contract 1]` | List the context's published lifecycle events (`app.deployed`, `database.backup.completed`, `database.backup.accepted` and the rest of [the event types](lifecycle-events.md)), in publication order, from its feed beside the inventory store: position, publication time, type, scope and stable event ID. `--last 1` prints the newest event; without `--last` or `--before` the list starts at the oldest. Pages hold 50 events by default and 100 at most. `--before` continues backward from the previous page's `startCursor`, which the text output prints as `more: --before CURSOR`; `--last` and `--before` do not combine with `--first`, `--after` or `--refresh`. `--after` continues from the previous page's `endCursor`, which is pinned to the events that existed when the traversal began; `--refresh` with it also reads events published since, which is how a tailing reader polls. Filters are exact, and a filtered page can be empty and still continue. A context whose feed was never enabled refuses with `events_not_enabled`. It reads only; it never publishes or initializes the feed. `--json` or `--contract 1` prints the `event-list` document. |
| `nagarectl events collect-backups --once [--activate] [--bucket BUCKET]` | Run one bounded backup collection cycle, then one feed materialization: list each backup key-space root once, verify new scheduled database and app-database runs at their exact versions with the receipt verifier, and publish `database.backup.completed` for each verified run. It reads accepted inventory, the backup bucket and the schedules' signing Secrets, and writes only the context's lifecycle state; it never ingests, prunes, restores or runs a backup. A run that fails verification is reported as pending with its reason and retried with backoff. `--activate` enables the feed at the journal's tip and collection with the backups present now as already seen. The lifecycle event service runs the same cycle continuously. |
| `nagarectl events webhook create NAME --url URL --type TYPE... [--scope KIND:NAME [--member RESOURCE]] [--allow-host HOST]... --signing-secret NAMESPACE/NAME --signing-key FIELD [--key-id ID] --save-plan DIR` | Review a webhook subscription to the context's lifecycle events, starting after the events published now. See [Lifecycle events and webhooks](lifecycle-events.md). |
| `nagarectl events webhook update NAME [--url URL] [--type TYPE]... [--allow-host HOST]... [--rotate-key NAMESPACE/NAME:FIELD:ID] [--retire-key ID] [--enable] --save-plan DIR` | Review a change of a subscription: a new URL or filter cancels its unsent deliveries, a key rotation does not. |
| `nagarectl events webhook disable\|delete NAME --save-plan DIR` | Review pausing (pending work kept) or deleting (history kept) a subscription. |
| `nagarectl events subscription list\|inspect [NAME] [--contract 1]` | The context's subscriptions and the sender's progress, whatever their transport. |
| `nagarectl events delivery list SUBSCRIPTION [--first N] [--after CURSOR] [--contract 1]`, `events delivery inspect DELIVERY_ID [--contract 1]` | A subscription's deliveries and one delivery's attempts. |
| `nagarectl events delivery replay SUBSCRIPTION --event EVENT_ID --save-plan DIR` | Review a new delivery cycle of one retained event under the subscription's current revision. |
| `nagarectl cleanup [selectors]` | Preview unused-image, stale-preview, and old-release cleanup. It deletes nothing without `--confirm`; confirmed legacy cleanup refuses after substantive resource inventory history exists. |
| `nagarectl cleanup --images --id REQUEST_ID --save-plan DIR` | Review exact unused, unpinned image IDs on the accepted cloud host. Running and stopped container images, every pod sandbox's image and the configured runtime sandbox image are protected; a missing or ambiguous sandbox observation refuses the review. Apply with `inventory apply DIR --yes`; reusing the ID never prunes a later re-pull. Registry artifacts remain retained. |
| `nagarectl cleanup --releases --namespace NS --keep-releases N --save-plan DIR` | Review pruning of accepted application/site release-history records; retain the current record and most recent N. Apply with `inventory apply DIR --yes`. |
| `nagarectl cleanup --previews --namespace NS --preview-ttl-days N --save-plan DIR` | Review retirement of accepted previews older than N days using exact native Service age and UID. After applying, repeat with a fresh output directory to review one eligible retained member's collection at a time; a member whose collection review refuses is reported and skipped, and when none can be collected the stale-preview retirement review still runs. Prior explicit retirement also makes stateless members eligible; durable volumes and members with remaining dependents stay retained. Knative Service and DomainMapping collection reviews their exact controller descendants (a DomainMapping's KIngress and certificate chain); a plain `inventory collect` of a DomainMapping refuses. |

> **Recovery-point rows:** `server status` and `doctor` print one
> `recovery point` row per accepted scheduled database backup, graded from
> freshly verified, accepted signed receipts, never from object timestamps:
> `OK` below 30 minutes, `WARN` from 30 minutes, `FAIL` at one hour or with no
> or a future recovery point, and `UNKNOWN` when receipts cannot be observed.
> Verified uploads that have not been accepted do not count. The `litestream`
> and `volumes` rows still report newest-object age.

`cleanup` selectors are `--images`, `--previews`, and `--releases`; with none,
all three are included. Retention flags are `--preview-ttl-days N` (default 7)
and `--keep-releases N` (default 10), with optional `-n/--namespace` for preview
and release history.

## Bounded Job-run operations

The typed one-shot workload is currently operated at the cluster layer rather
than through `nagarectl`:

| Command | Does |
| --- | --- |
| `just job-runs-bootstrap` | Create/update `personal` and its `nagare-terminating-jobs` ResourceQuota. |
| `just job-runs-status` | Describe quota use, list deadline-bounded Pods, and show quota `FailedCreate` events. |
| `kubectl -n personal logs job/nagare-job-NAME` | Read a run's logs while the Job/Pod still exists. |
| `kubectl -n personal delete serviceaccount,networkpolicy nagare-job-NAME` | Remove the two resources that Job TTL cleanup cannot own. |

See [Bounded one-shot jobs](one-shot-jobs.md).

## Machine-readable contract (`--contract 1`)

A client that drives `nagarectl` (Kotei, a script) passes `--contract 1` and reads one versioned
JSON document from stdout. Schemas, samples, problem codes and the versioning rules are in
[`docs/api/README.md`](../api/README.md); `docs/api/openapi.json` is the generated schema.

| Command | Document |
|---|---|
| `inventory status --contract 1 [--scope KIND:NAME]` | `inventory-status` |
| `inventory publications [--contract 1]` | `publication-list` (a table without the flag) |
| `site list --contract 1` | `site-list` |
| `events list --contract 1` | `event-list` |
| `inventory apply DIR --yes --contract 1`, `inventory resume TX --yes --contract 1` | `transaction-outcome` |
| `app deploy --save-plan DIR --contract 1` | `saved-review` |
| `app deploy --dry-run --contract 1` | `deploy-preview` |
| `app image-plan … --contract 1` | `image-publication-result` |
| `inventory image-references --contract 1` | `image-reference-list` |
| `site publish … --contract 1` | `site-publish-result` (`stage` is `unchanged`, `deployed`, or the last proved stage with `failure` and `resume`; exit 7 after a stage failed) |
| `nix-cache forward --contract 1` | `nix-cache-endpoint` (printed once the cache answers; the command then stays open until interrupted) |
| `nix-cache push … --contract 1` | `nix-cache-push-result` (`outcome` is `pushed` or `failed`; after a failed push the exit code is the Attic client's) |

Exit codes under the flag: 0 success, 2 refused, 3 paused, 4 stopped, 5 ambiguous, 6 closed,
7 interrupted. `nagarectl version --json` lists the supported versions in `contracts`. The
existing `--json` documents are operator-facing and are not part of the contract.

## Domain model

```text
Internal (automatic):  service.namespace.<baseDomain>   e.g. notes.personal.apps.example.com
Public  (optional):    <your-host>                      e.g. notes.example.com  (Knative DomainMapping)
```

Wildcard `*.<baseDomain>` `A` record → static IP, created by Pulumi. Wildcard
TLS via cert-manager DNS-01 (HTTP-01 can't issue wildcards). Only namespaces
labeled `nagare.dev/app-namespace=true` are eligible; internal and cluster-local
certificates remain on `knative-selfsigned-issuer`.

Local bootstrap enables HTTPS for `*.127-0-0-1.sslip.io` and exact
DomainMappings with the `nagare-local-ca` issuer. Automated checks export only
the public CA certificate and use `curl --cacert`.

## Related docs

- Design rationale: [`../initial-spec.md`](https://github.com/shinzui/nagare/blob/0c00498fcc3a332b724c0d0bb767d86c37ce21be/docs/initial-spec.md) (and its
  **Spec Accuracy Corrections** appendix — the corrections win over the prose).
- Build coordination + live status:
  [`../masterplans/1-bootstrap-nagare-personal-paas.md`](../masterplans/1-bootstrap-nagare-personal-paas.md).
- Implementation plans: [`../plans/`](../plans/).
- Project isolation policy: [`../../CLAUDE.md`](../../CLAUDE.md).
