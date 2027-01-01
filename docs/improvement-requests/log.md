# Bundle Update Log

## 2027-01-01

* **Update**: Linked [IR-70](select-a-scopes-resources-by-owner-not-by-id-prefix.md) to ExecPlan 301 for transaction close, scoped status and deployment events.

* **Addition**: Filed [IR-70](select-a-scopes-resources-by-owner-not-by-id-prefix.md) from mori://tan/tan-ng-labs. `inventory status --scope` selects resources by ID prefix, so hanmoto-ui, whose resources kept their `standalone:` IDs through an ownership transfer, reports no findings and Kotei cannot confirm its releases.

## 2026-12-27
* **Update**: Audit: [IR-68](keep-failing-backup-receipts-from-starving-the-collector.md) stays in-progress. A Planning section records the cause ExecPlan 297 found and the later fixes in v0.35.2 and v0.36.0; AC-5's intranet proof is open.
* **Update**: Audit: [IR-56](make-scheduled-database-backups-incremental.md) stays in-progress. Its Planning section now records EP-292's cost measurement, VM-loss drill and v0.33.0 rollout; AC-6's day of Labs figures is open.
* **Update**: Audit: [IR-53](review-an-existing-application-image-by-registry-digest.md) moved from proposed to completed (2026-11-23). Commit 9b9b0b4a, released in v0.28.0, delivered it under mori://shinzui/kotei/plans/185-deploy-a-verified-oci-image-by-digest, whose digest-review evidence covers the criteria. No Nagare plan owns it, so it has no targetPlan.
* **Update**: Audit: [IR-69](make-managed-redpanda-brokers-durable.md) moved from proposed to completed (2026-12-25) and its targetPlan set to mori://shinzui/nagare/plans/298-make-managed-redpanda-brokers-durable. v0.35.0 carries the opt-in durable mode; the local drill proved a new broker and an in-place migration.

## 2026-12-24
* **Addition**: Filed [IR-69](make-managed-redpanda-brokers-durable.md) from mori://tan/tan-ng-labs. Every managed Redpanda starts in dev-container mode, with `--unsafe-bypass-fsync=true` and write caching on, so the intranet's `labs-events` acknowledges `meibo.v1` records it never writes to disk.

## 2026-12-22
* **Update**: [IR-63](bound-clickhouse-system-logs-on-small-servers.md) moved from in-progress to completed. v0.34.0 carries it, and `labs-clickhouse` ran an hour on the bounded logs with no new memory refusal.
* **Update**: [IR-67](read-lifecycle-events-newest-first.md) is released in v0.34.0, and the Labs portal opens on the newest events.
* **Update**: [IR-68](keep-failing-backup-receipts-from-starving-the-collector.md) moved from proposed to in-progress and its targetPlan set to mori://shinzui/nagare/plans/297-keep-failing-backup-receipts-from-starving-the-collector. v0.34.0 carries the fix and the intranet publishes backup events again; AC-5 waits for 63 of the 64 `kotei-pg` runs.

## 2026-12-21
* **Update**: [IR-63](bound-clickhouse-system-logs-on-small-servers.md) moved from accepted to in-progress. mori://shinzui/nagare/plans/294-bound-clickhouse-system-logs-and-profilers-on-managed-servers implements the bounded defaults and the per-server `clickhouse` field; the request completes with the intranet rollout.
* **Update**: [IR-67](read-lifecycle-events-newest-first.md) moved from proposed to completed and its targetPlan set to mori://shinzui/nagare/plans/296-read-lifecycle-events-newest-first. All four criteria are proved by local tests; no release carries it yet.
* **Addition**: Filed [IR-67](read-lifecycle-events-newest-first.md) from mori://tan/tan-ng-labs. The event feed pages forward only, so the Labs portal opens on the oldest of 9,191 events and looked as if publication had stopped on 2026-11-23.
* **Addition**: Filed [IR-68](keep-failing-backup-receipts-from-starving-the-collector.md) from mori://tan/tan-ng-labs. 64 failing `kotei-pg` receipts with 3.7 to 5.0 GiB archives take every cycle of the backup collector, and the intranet has published no `database.backup.completed` event since 2026-12-07.
* **Update**: [IR-66](retire-the-pods-of-superseded-pre-deploy-hooks.md) moved from proposed to in-progress and its targetPlan set to mori://shinzui/nagare/plans/295-retire-the-pods-of-superseded-pre-deploy-hooks-after-a-converged-deploy. The deletion is implemented and tested; AC-1 and AC-3 still need a run through the CLI on a disposable context.
* **Addition**: Filed [IR-66](retire-the-pods-of-superseded-pre-deploy-hooks.md) from mori://tan/tan-ng-labs. Succeeded Pods of completed pre-deploy hook Jobs pin every past release image against both image prunes; on the intranet 53 of them held 51 images (32.8G), which the operator recovered by deleting the Pods by hand.

## 2026-12-18
* **Addition**: Filed [IR-65](change-a-store-key-the-config-references-from-the-store.md) from mori://tan/tan-platform/plans/53-automatically-deploy-platform-hub-to-labs-with-kotei-ci. `secret set` and `secret sync` refuse a key the Config reads from the same managed store through `secretKeyRef`, which blocks the Labs Kotei GitHub App allowlist change.

## 2026-12-04
* **Update**: [IR-63](bound-clickhouse-system-logs-on-small-servers.md) moved from proposed to accepted and its targetPlan set to mori://shinzui/nagare/plans/294-bound-clickhouse-system-logs-and-profilers-on-managed-servers.
* **Addition**: Filed [IR-64](retire-a-cloud-catalog-entry-a-context-accepted.md): a release cannot drop a cloud catalog entry an existing context accepted; the intranet refused the v0.33.0 candidate on the admin API reader's custom roles, and 55a9b4ac was reverted.
* **Addition**: Filed [IR-63](bound-clickhouse-system-logs-on-small-servers.md) from mori://tan/tan-ng-labs/plans/30-enable-kansoku-view-analytics-for-hanmoto-and-its-console-on-labs. The managed ClickHouse server's unbounded, trace-level system logs reached 9 GiB on the intranet, and their merges hit the 1.5 GiB cap about 2,500 times a day.

## 2026-12-03
* **Update**: Audit: IR-56 moved from proposed to in-progress and its targetPlan set to mori://shinzui/nagare/masterplans/40-make-scheduled-database-backups-incremental. MasterPlan 40 takes IR-56's criteria as its own; EP-288 to EP-291 are complete and EP-292 (VM-loss drill, intranet rollout) is not started. IR-40 moved from accepted to in-progress: ExecPlan 238 M3 (staggered hourly backup schedules, commit f250fb94) is implemented; M1, M2 and M4 remain.

## 2026-12-02
* **Addition**: Filed five requests from mori://tan/tan-ng-labs after fixing `server status` there on v0.32.0. [IR-57](probe-only-the-backup-prefixes-a-context-uses.md): stop probing the hard-coded `litestream` prefix. [IR-58](prune-scheduled-backups-past-policy-without-ingesting-every-run.md): prune runs past policy without ingesting every run first, split out of IR-56. [IR-59](grade-recovery-points-across-a-schedule-change-without-walking-the-history.md): accept receipts signed under an earlier converged schedule revision in status, and bound the walk. [IR-60](make-server-status-finish-in-seconds.md): bring status from about five minutes to under one. [IR-61](keep-a-reviewed-restart-when-re-planning-a-database.md): keep a reviewed restart stamp when re-planning a database.
* **Update**: Point [IR-56](make-scheduled-database-backups-incremental.md)'s section "Pruning must work at this scale" to IR-58.
* **Addition**: Filed [IR-56](make-scheduled-database-backups-incremental.md) from mori://tan/tan-ng-labs to make scheduled database backups incremental. A 5.6 GB app database's full 15-minute dumps used 2 to 4 cores for about 11 minutes of every 15 and wrote 3.13 TiB in about 12 days.

## 2026-11-29
* **Update**: Complete [IR-39](publish-release-images-for-the-auth-plane-and-admin-api.md) through ExecPlan 237, released in v0.15.0; F134 (AC-1's clean rebuild from the tag) remains the caveat.
* **Update**: Link [IR-52](enable-lifecycle-events-through-the-standard-cloud-rollout.md) to ExecPlan 279 (docs/plans/279-enable-lifecycle-events-on-an-existing-cloud-context-through-the-standard-reviewed-rollout.md) and move it to in-progress: v0.28.0 shipped the worker's own-transport listing, early probe listener, feed prefix fix and En tenant rendering; the admin API feed binding, the offline proofs and the native IAM matrix remain.
* **Update**: Withdraw [IR-37](profile-the-complete-image-publication-and-site-deployment-path.md) with ExecPlan 219, never implemented: its tracing shipped through ExecPlan 224 and the publication path's profiling through ExecPlan 222.

## 2026-11-26
* **Update**: Complete [IR-55](provision-app-object-storage-isolated-content-domains-and-rotating-signing-keys.md) through docs/masterplans/39-provision-app-object-storage-isolated-content-domains-and-rotating-signing-keys.md (commit 9fa0b262): app object buckets with keyless per-workload cloud identities, isolated wildcard content domains, and rotating signing key sets.

## 2026-11-24
* **Update**: Complete [IR-54](resume-inventory-transactions-in-the-configured-local-object-store.md) through docs/plans/282-resume-inventory-transactions-in-the-configured-local-object-store.md (commit 27b3a468): resume opens a local context's object store.
* **Addition**: Filed [IR-55](provision-app-object-storage-isolated-content-domains-and-rotating-signing-keys.md) from mori://shinzui/hanmoto for app object storage with per-workload access, an isolated wildcard content domain, and rotating signing keys.
* **Update**: Accept [IR-54](resume-inventory-transactions-in-the-configured-local-object-store.md) and record its target plan: docs/plans/282-resume-inventory-transactions-in-the-configured-local-object-store.md.
* **Addition**: Filed [IR-54](resume-inventory-transactions-in-the-configured-local-object-store.md) to resume local object-store transactions, promoted from mori://shinzui/kotei/okf/friction-log/concepts/FRIC-108.

## 2026-11-23

* **Addition**: Filed [IR-53](review-an-existing-application-image-by-registry-digest.md) for reviewed deployment of an existing registry digest.

* **Add**: Record [IR-52](enable-lifecycle-events-through-the-standard-cloud-rollout.md) from mori://tan/tan-ng-labs/plans/24-show-nagare-change-events-in-the-portal-admin to bring the context review, GCS permissions and worker startup fixes into the standard Nagare cloud rollout.

## 2026-11-22

* **Update**: IR-36 (accepted → completed), IR-38 (proposed → completed) and IR-44 (accepted → completed). ExecPlan 222 records the packaging drill, ExecPlan 236 records the v0.14.1 live version comparisons, and mori://shinzui/kotei/plans/135-package-and-run-kotei-as-a-nagare-application records the native AC-5 confirmation for IR-44.
* **Update**: IR-39, IR-41 and IR-42 moved from accepted to in-progress. ExecPlan 237 leaves the AC-1 clean rebuild deferred as F134, and the native AC-4 override used nagare-access. ExecPlan 239 leaves the intranet renewal observation open. MasterPlan 34 and the Kotei hosting evidence leave the hosted AC-5 handoff open.
* **Update**: Linked implementation plans for IR-24 (MasterPlan 23), IR-37 (ExecPlan 219), IR-38 (236), IR-40 (238), IR-42 (MasterPlan 34), IR-43 (MasterPlan 35), IR-44 (ExecPlan 261) and IR-49 (275). Recorded the canonical target identities of the ten requests delivered by archived ExecPlans 134–139. Their Status sections retain the plan files at 940c1481.
* **Update**: Corrected the source of IR-1 to mori://shinzui/kikan/okf/use-cases/concepts/UC-5 and of IR-2–5 and IR-7–23 to mori://tan/tan-infrastructure/docs/nagare-labs-domain-delegation, whose rollout record identifies the reports it filed. Recorded the source plans for IR-24 (ExecPlan 96), IR-34 (204), IR-36 (mori://shinzui/tan-os/plans/77-deploy-the-network-explorer-to-the-labs-intranet-as-a-login-protected-static-site), and requests already attributed to a specific source plan.
* **Update**: Clarified the planned Apple bootstrap in IR-6. Updated IR-45 and IR-46 with their first published releases, v0.24.0 and v0.23.0, from the tags containing db88471e and 112380c0.
* Added [IR-51](include-the-registered-client-in-platform-oauth-access-tokens.md) to request a signed `client_id` claim in platform OAuth access tokens.
* Repaired ten archived plan references and restored the completion timestamps for IR-24 and IR-43 from their MasterPlan close-out records.

## 2026-11-20

* **Created**: Add IR-50 from mori://shinzui/kotei/masterplans/30-preview-nagare-sites-from-pull-requests-and-promote-the-tested-release for versioned, delegated preview deployment and data-only retirement of a rendered static site.

* **Created**: Add IR-48 from mori://shinzui/kotei/plans/148-deploy-rendered-apps-and-static-sites-through-a-delegated-nagare-deployer: a render-only nagarectl flake output for Kotei's credential-free build image, which runs only site render and site package and today carries a 6.7 GB nagarectl closure. Accepted and planned in ExecPlan 271 (docs/plans/271-package-a-render-only-nagarectl-for-credential-free-build-images.md), with its docs-free GHC taken from mori://shinzui/haskell-nix-dev at the operator's direction; nothing is implemented yet.
* **Created**: Add IR-49 from mori://shinzui/kotei/masterplans/26-let-any-engineer-onboard-a-repository-and-deploy-on-push-through-a-kotei-hosted-on-nagare: render a site's configuration without GHC, through a precompiled evaluator or a data format for simple sites; proposed, needs a design discussion and an ADR before any plan.

## 2026-11-18
* **Update**: IR-45 completed by ExecPlan 263, on master, unreleased: site deploy --contract 1 prints a deploy-preview for --dry-run and a saved-review for --save-plan, the site scope records its configuration digest and reviewed inputs, confirmed natively under a delegated deployer on a disposable local context; mori://shinzui/kotei/plans/148-deploy-rendered-apps-and-static-sites-through-a-delegated-nagare-deployer adopts it.
* **Update**: IR-46 completed by ExecPlan 269, landed on master at 1790e63f (code 112380c0), unreleased: a release-only Task trigger whose CronJob is accepted suspended with a never-firing schedule, reviewed as hookTrigger/TASK on the application scope, confirmed natively on a disposable local context; mori://shinzui/kotei/plans/135-package-and-run-kotei-as-a-nagare-application qualifies that revision.
* **Update**: IR-46 links ExecPlan 269 (docs/plans/269-declare-release-only-migration-hooks-that-no-schedule-can-run.md), which plans its four acceptance criteria; nothing is implemented yet.

## 2026-11-17
* **Created**: Add IR-47 from mori://shinzui/mori/plans/302-migrate-the-shared-registry-from-legacy-tokens-to-shomei-and-en-with-a-team-pilot: let a context give the auth plane's Shomei an absolute https issuer with OIDC enabled, shared by Shomei and nagare-access, and publicly serve its discovery, signing-key, authorize and token endpoints, so native clients and services sign in with the intranet identity.

## 2026-11-13
* **Update**: IR-46 records successful reviewed task suspension and the next app review restoring the original unsuspended CronJob.

## 2026-11-12

* **Update**: IR-46 requests release-only migration hooks after Kotei live inspection found an active maintenance CronJob.


* **Update**: IR-44: record Kotei consumer AC-5 confirmation on native ARM64 with the a314e7a9 candidate, separated live Secret references and migration-gated serving readiness.

* **Created**: Add IR-45 from mori://shinzui/kotei/plans/148-deploy-rendered-apps-and-static-sites-through-a-delegated-nagare-deployer: expose contract-1 DeployPreview and SavedReview for site deploy so a CI client can verify rendered static-site reviews before applying them.

## 2026-11-11
* **Created**: Add IR-44 from mori://shinzui/kotei/plans/135-package-and-run-kotei-as-a-nagare-application after a live local apply: every web service and task inherits the app's whole managed Runtime Secret through envFrom (a worker one named after itself that the CLI cannot write), so per-key references cannot keep a migration credential from serving workloads; request a per-workload opt-out that keeps explicit references, with Kotei's hosted application as the acceptance case. Soft-depends on IR-43.
* **Created**: Add IR-43 from mori://shinzui/kotei/plans/135-package-and-run-kotei-as-a-nagare-application, at the operator's direction that an app owns its database: an opt-in owner credential with CREATEROLE manages the app's roles, logins, ownership and grants with the app's own SQL, Nagare enforces only isolation between apps, backups carry app-created roles, and tasks and pre-deploy hooks can bind the owner credential under a chosen variable name.

## 2026-11-10
* **Update**: IR-42: v0.18.0 meets AC-1 to AC-4, AC-6 and AC-7; AC-5 stays open with residuals AC5-R1 to AC5-R3.

## 2026-11-09
* **Accept**: Plan the narrowed IR-42 controls in [MasterPlan 34](../masterplans/34-extend-application-workloads-with-independent-health-checks-explicit-pod-policy-and-a-native-arm64-sdk.md) and ExecPlans 253, 254 and 256, extending the existing Application and inventory journal. AC-5 remains a delivery audit with explicit residual gaps; implementation and release acceptance are pending.
* **Added**: IR-42 requests a native ARM64 configuration SDK and explicit reviewed worker readiness, web probes, lifecycle/token and hosting delivery contracts for mori://shinzui/kotei/plans/135-package-and-run-kotei-as-a-nagare-application.

## 2026-11-02
* **Update**: IR-39 is implemented in v0.15.0 and running on the intranet; acceptance evidence recorded, with AC-1's clean rebuild from the tag deferred as F134.

## 2026-11-01
* **Update**: Accept IR-41 and link its implementation to ExecPlan 239: docs/plans/239-deliver-rotated-session-cookies-before-waiting-on-the-upstream.md. Implementation and acceptance verification remain pending.
* **Created**: Add IR-41 from `mori://tan/tan-ng-labs` to deliver rotated session cookies before waiting on the upstream, so a dropped request cannot lose a spent refresh token's replacement and end the session.

## 2026-10-31
* **Created**: Add IR-40 from `mori://tan/tan-ng-labs`: per-context overrides for observability resources (the intranet wants VMSingle at 1Gi), no duplicate apiserver and etcd series from the k3s kubelet scrape, and staggered hourly backup CronJobs. The intranet's VMSingle was OOM-killed 29 times at 512Mi, 21 of 27 times since 2026-10-19 within seconds of the quarter-hour backup burst.
* **Update**: IR-39 no longer publishes to GitHub (operator, 2026-11-01); ExecPlan 237 moves the images through the Nix binary cache into each context's GCP Artifact Registry.
* **Update**: Accept IR-39 and link its implementation to ExecPlan 237: docs/plans/237-publish-release-images-for-the-auth-plane-and-admin-api.md. Implementation and acceptance verification remain pending.
* **Created**: Add IR-39 from `mori://tan/tan-ng-labs` to publish Nix-built en, Shōmei, nagare-access and admin API images with each release and roll them with the platform.
* **Created**: Add IR-38 from `mori://tan/tan-ng-labs` to report the installed Nagare version, host OS, component and database engine versions through the admin API.

## 2026-10-29
* **Accept**: Accept IR-34 and link ExecPlan 223 (docs/plans/223-show-accepted-inventory-history-without-contacting-providers.md) for read-only accepted inventory inspection; implementation remains pending.
* **Accept**: Accept IR-36 and link ExecPlan 222 (docs/plans/222-package-and-publish-static-site-updates-through-a-fast-repeatable-workflow.md) for static-site packaging and fast repeat publication; implementation remains pending.

## 2026-10-28
* **Accept**: Accept IR-6 and target ExecPlan 220 (docs/plans/220-run-reviewed-local-bootstrap-on-native-apple-container-kubernetes.md).
* **IR-6**: Refresh the existing Apple request for native Kubernetes and reviewed substrate/registry/kubeconfig bootstrap; retain k3d temporarily without blocking Kotei Plan 84.

## 2026-10-23
* **Created**: Add IR-37 to profile the full image publication and protected site deployment sequence, extending existing store traces and accounting separately for operator gaps.

## 2026-10-22
* **Addition**: Propose IR-36 from mori://shinzui/tan-os/plans/77-deploy-the-network-explorer-to-the-labs-intranet-as-a-login-protected-static-site: a nagarectl command that packages a StaticSite's build context or Docker archive for app image-plan, so an operator repository no longer copies the Nginx renderer and Dockerfile or digs the typed-config GHC out of the nagarectl wrapper.

## 2026-10-20
* **Update**: Complete IR-35 in ExecPlan 208, released in Nagare 0.9.0, which the work intranet runs: Kansoku's PostgreSQL app database declares `createIn = [pgmq]` and its server creates its queue at startup as the runtime user.
* **Add**: Propose IR-35 from `mori://tan/tan-ng-labs/plans/2-deploy-kansoku-to-the-intranet-as-a-shared-analytics-service-for-nagare-apps`: let an app database declare its runtime's privileges inside its own databases (PostgreSQL schema CREATE with migration membership in the runtime role, open ClickHouse own-database privileges, and owner bindings for apps that migrate at startup), so recurring patterns such as creating a PGMQ queue at startup need a config change rather than a release. A local PostgreSQL 18.6 rehearsal with Kansoku 9127c47 shows schema CREATE plus membership is the smallest grant that keeps backups and later migrations working.
* **Update**: Complete IR-30 and IR-32 in ExecPlan 204, IR-31 in ExecPlan 205 and IR-33 in ExecPlan 206, all released in Nagare 0.8.0, which the work intranet runs: reviewed grant exceptions and per-user limits, a quiesced maintenance window with an on-demand backup and its evidence, and read-only reader users bound by declared consumer apps.

## 2026-10-19
* **Add**: Propose IR-34 from `mori://shinzui/nagare`: a read-only `nagarectl inventory show` that lists accepted scopes and prints one scope's accepted declaration from the selected store, local or GCS, with no provider contact, lock or write. Found while reviewing ExecPlan 204, which assumed the command existed; every current reader of accepted history observes providers, exports the whole store, or covers one domain. Built in one commit when an operator first needs it, no ExecPlan.
* **Update**: Accept IR-30, IR-31, IR-32 and IR-33 and plan them: IR-30 and IR-32 share ExecPlan 204 (allow-listed grant exceptions and per-user limits on the same user members), IR-31 targets ExecPlan 205 (tenant-scoped quiesce, on-demand backup and resume), and IR-33 targets ExecPlan 206 (read-only consumer users, after ExecPlan 204's limits land).
* **Update**: Tighten IR-33's PostgreSQL scope: role-level read-only and timeout settings are overridable defaults, so the boundary is grants plus a connection limit; flag `security_invoker` views and guard readers against `SECURITY DEFINER` functions (new AC-9).
* **Add**: Propose IR-33 from `mori://tan/tan-ng-labs/plans/2-deploy-kansoku-to-the-intranet-as-a-shared-analytics-service-for-nagare-apps`: reviewed read-only consumer users for app databases, limited to declared tables or views under a constrained profile, with their own Secret, rotation, retirement and cross-app binding by the owner's declaration. Kansoku's reader role needs access management that a shared server must not grant, and v0.7.0 reports any extra user or table grant as drift.
* **Add**: Propose IR-30, IR-31 and IR-32 together from `mori://tan/tan-ng-labs/plans/2-deploy-kansoku-to-the-intranet-as-a-shared-analytics-service-for-nagare-apps`, after a full privilege audit of Kansoku 9127c47 against v0.7.0 app databases. IR-30 lets an app database declare allow-listed exceptions to its fixed grants (own-row ClickHouse system tables, storage metadata, arbitrary temporary tables, PostgreSQL `pg_monitor` grants from PGMQ), which v0.7.0 reports as drift. IR-31 adds a tenant-scoped quiesce, schedule pause and on-demand backup so app maintenance no longer restarts a shared server. IR-32 adds per-app query and connection limits. Kansoku-side changes are filed as `mori://shinzui/kansoku/okf/improvement-requests/concepts/IR-1` and `mori://shinzui/kansoku/okf/improvement-requests/concepts/IR-2`.
* **Update**: Complete IR-29 in ExecPlan 202: app databases are reviewed tenants of a shared PostgreSQL or ClickHouse server with per-app users, grants, runtime-only bindings, rotation, retirement and per-app backups; `just local-app-database-smoke` passes on a local context.
* **Add**: Propose IR-29 from `mori://tan/tan-ng-labs/plans/2-deploy-kansoku-to-the-intranet-as-a-shared-analytics-service-for-nagare-apps`: host many app databases on one shared PostgreSQL server and one shared ClickHouse server, with per-app users, grants, bindings and backups. v0.6.6 gives each server one shared credential and backs up only its initial database.

## 2026-10-13
* **Update**: Complete IR-28 in ExecPlan 191: `nagarectl domains tls HOST` diagnoses one host's issuance chain, `--renew --yes` triggers one re-issuance of an owned failed certificate, and a deploy that stops on a certificate names the verdict and the command.
* **Update**: Complete IR-27 in ExecPlan 190: access observation causes reach plan errors and status, and apply and resume refuse a missing NAGARE\_EN\_API\_KEY before admission.
* **Update**: Accept IR-27 and IR-28 after validating both against master; plan them in ExecPlans 190 and 191.
* **Add**: Propose IR-27 for early private-access credential preflight and safe cause-preserving observation diagnostics, and IR-28 for actionable certificate-issuance diagnostics and scoped supported recovery. Both originate from `mori://shinzui/keiro-runtime-docs/plans/49-deploy-the-docs-to-the-labs-intranet-with-local-bun-builds`. The first-class protected-site gap is already implemented by the site-access initiative and receives no duplicate request.

## 2026-10-03
* **Add**: Record IR-26 as proposed to migrate local object storage from MinIO to RustFS, covering pinned artifacts, conditional S3 writes, backup and inventory recovery, retained-data migration, and rollback.

## 2026-09-25
* **Add**: Record IR-25 as proposed for optional Coraza and OWASP CRS support on Nagare's direct ingress, informed by research RES-2.

## 2026-09-16
* **Add**: Record IR-24 as proposed after the unreleased 0.4.0 Attic rehearsal exposed conflicting ownership of one Kubernetes Service. Generalize the request into a versioned resource inventory spanning cloud, host, cluster, data, secrets, artifacts, and releases, with collision-free identity, explicit ownership and lifecycle, dependency-aware resumable reconciliation, drift evidence, safe adoption, and guarded garbage collection.

## 2026-09-14
* **Completed**: Correct boot-disk-size guidance and CLI help, and add a packaged regression check that rejects future in-place claims while preserving data-disk growth guidance.
* **Update**: Complete IR-18 with verified post-boot host age-key delivery.
* **Update**: Complete IR-22 and IR-23: keep internal Knative certificates on the self-signed issuer, scope public wildcards to labeled app namespaces, and ship a reproducibly patched latest net-certmanager controller inside the immutable platform payload.
* **Update**: Complete IR-19. The formatter is ordered before the generated fsck unit, a recovered mount pulls layout and k3s back in without weakening their hard dependencies, five independent blank-disk VMs reach one Ready node under the original boot ID, and the online-growth regression remains green.
* **Update**: Move IR-19 to in-progress to match MasterPlan 22 and ExecPlan 137 implementation coordination; completion remains pending first-boot acceptance evidence.
* **Update**: Audit all 23 requests against project scope, linked plans, implementation evidence, and lifecycle state; record approving content-and-metadata review provenance and OKF verification for each current revision.
* **Update**: Complete IR-15 and IR-17. Infrastructure apply now consumes an immutable context-bound reviewed plan without a second preview, upgrades retain it across resume, teardown is guarded, and host-image explicitly selects a visible context-owned builder with named foreign-project opt-in. ADRs 18 and 9 record the durable boundaries.
* **Update**: Complete IR-12 and IR-16. Init and every cloud guard now validate token-safe ADC quota evidence before Pulumi, and status plus a guarded re-pin distinguish confirmed absence from legacy or unreachable deployments. ADR 9 records the credential boundary; ADR 6 records deployment-state and pre-deployment pin semantics.
* **Update**: Complete IR-10 and IR-20. Public operator packages now exclude Haskell `lib/links`, the full package carries `socat`, a project-confined command atomically installs normalized per-context kubeconfigs, and a reusable Kubernetes identity guard runs before cloud cluster mutation recipes. ADRs 4 and 7 record the durable state and package boundaries.
* **Update**: Complete IR-21. Cloud and local bootstrap now wait for Knative admission webhooks with explicit deadlines, retry idempotent ConfigMap merge patches within a bounded window, and pass the first invocation on a new disposable k3d cluster.
* **Update**: Accept the remaining first-cluster GCP bootstrap requests under MasterPlan 22: IR-10 and IR-20 target ExecPlan 134; IR-12 and IR-16 target ExecPlan 135; IR-15 and IR-17 target ExecPlan 136; IR-19 targets ExecPlan 137; IR-22 and IR-23 target ExecPlan 138; and IR-11 targets the final integration ExecPlan 139. Other requests remain unchanged.
* **Update**: Accept IR-18 and target it at docs/plans/133-deliver-the-host-age-key-after-first-boot.md.
* **Update**: Accept IR-21 and record its target plan: docs/plans/132-make-cluster-bootstrap-wait-for-knative-webhooks.md.
* **Add**: Record IR-22 and IR-23 as proposed, from proving staging and production TLS on tan-ng-labs with v0.2.2: config-certmanager sets only issuerRef, so Knative's system-internal routing-serving-certs is sent to Let's Encrypt and rejected on every bootstrap (IR-22); and namespace-wildcard-cert-selector {} issues public wildcards for every namespace, including kube-system and kube-node-lease (IR-23).
* **Update**: Complete IR-14. Host init now derives the NixOS and Tailscale name as `<context>-nagare`, keeps the project-scoped VM instance name independent, refuses implicit collisions found in sibling generated flakes, preserves explicit recovery, and documents the two identities. Decision amended in ADR 5.
* **Update**: Complete IR-9. The context guard now distinguishes a missing Pulumi executable, command failures with stderr, invalid output, and a genuinely absent project; every refusal names its stack/backend, and hermetic human/JSON command checks cover the missing-tool and fake-Pulumi outcomes. Decision amended in ADR 9.
* **Add**: Record IR-17 through IR-21 as proposed, from booting the tan-ng-labs host and cluster on v0.2.2: host-image builds on a workstation remote builder whose proxy can start a VM in another GCP project (IR-17); the host age key has no delivery path before a GCE first boot (IR-18); the first-boot data-disk mkfs races systemd-fsck and leaves k3s failed until a reboot (IR-19); no command fetches a per-context kubeconfig, and the documented steps address nagare-01 on a multi-cluster tailnet (IR-20); and cluster-bootstrap patches Knative ConfigMaps before the Knative webhook is ready (IR-21).
* **Update**: Accept IR-9 and record its target plan: docs/plans/129-make-context-guard-diagnose-pulumi-project-probe-failures.md.
* **Update**: Accept IR-14 and record its target plan: docs/plans/130-give-every-context-a-distinct-default-host-name.md.
* **Add**: Record IR-15 and IR-16 as proposed, from the tan-ng-labs rollout on v0.2.2: infra-up ends in a bare pulumi up, so it cannot run without a TTY and the only workaround applies a recomputed rather than a reviewed plan (IR-15); and a never-deployed context moved to the next patch release reports legacy-unknown because its absent host and cluster outrank the patch skew, with no supported way to re-pin it (IR-16).
* **Update**: Complete IR-13, IR-7 and IR-8 in signed Nagare v0.2.2 at 248e5f9. Host init again renders the declared hostName option; named init is isolated from the active context and refuses foreign derived buckets; and the operator package carries its tested Pulumi with pre-side-effect tool checks and clone-free recovery guidance. Decisions amended in ADR 9 and ADR 7.
* **Update**: Accept IR-13, IR-7 and IR-8 for Nagare 0.2.2 and record their target plan: docs/plans/128-isolate-init-from-the-active-context-ship-pulumi-with-the-operator-package-and-release-nagare-0-2-2.md. IR-13's fix is already in 3a107d3.

## 2026-09-13
* **Add**: Record IR-13 and IR-14 as proposed, from the tan-ng-labs rollout on v0.2.1: host init renders nagare.host.name, which the module does not declare, so no new host flake can be generated since a8918f9 (IR-13); and the default host name is the per-project-fixed instance name, so a second cluster collides on the tailnet (IR-14).
* **Add**: Record IR-7 through IR-12 as proposed, from the tan-ng-labs rollout on v0.2.1: init inherits derived fields from the active context (IR-7); the operator package ships no pulumi and init fails after side effects with misleading recovery hints (IR-8); the context guard misreports a missing pulumi as an unprojected stack (IR-9); the package's lib/links collides with home-manager on install (IR-10); the docs still call a boot-disk size change in-place (IR-11); and no check covers the ADC account or quota project (IR-12).
* **Add**: Record IR-6 as proposed and undecided: run the local cluster as k3s directly on Apple Container instead of k3d on Colima. A spike showed k3s reaches Ready with a /proc/sys remount and serves DNS and Service traffic; image builds still depend on Docker.
* **Update**: Complete IR-2. Every cloud-mutating path now asserts the active context's project: foreign-owned buckets are refused, the auth image builds lost their gcloud-config fallback, infra-up and infra-preview run nagarectl context guard, and the launcher exports the context's Pulumi environment. Decision recorded as ADR 9.
* **Update**: Complete IR-4: init seeds the VM shape keys and infra-up refuses an instance-replacing plan.

## 2026-09-12
* **Update**: Deliver IR-5: the data disk grows itself (ordering-cycle fix proven by a VM test), the procedure is documented with recorded previews and a live grow on nagare-01, and the DiskUsageHigh alert points at it.
* **Update**: IR-5 is in progress: docs/plans/111-automate-and-document-growing-the-data-disk.md implements the data-disk grow.
* **Update**: Complete IR-3. The ACME contact and directory endpoint are now context fields with no built-in default, the issuer renderer fails closed instead of inventing an identity, and a CI guard keeps personal defaults out of cluster/bootstrap/. Decision recorded as ADR 10.
* **Update**: Accept IR-2 and record its target plan: docs/plans/113-confine-every-cloud-mutating-path-to-the-active-context-s-project.md.
* **Update**: Accept IR-3 and record its target plan: docs/plans/112-make-the-acme-identity-context-owned-and-remove-the-personal-fallback-defaults.md.
* **Update**: Accept IR-5 and target it at docs/plans/111-automate-and-document-growing-the-data-disk.md.
* **Update**: Accept IR-4 and record its target plan: docs/plans/110-seed-and-pin-the-vm-shape-keys-at-init-and-guard-instance-replacing-applies.md.
* **Add**: Record IR-2 through IR-5 from the pre-flight isolation and readiness audit of v0.1.0: project confinement for cloud-mutating paths, context-owned ACME identity, seeded VM shape keys, and a real data-disk grow procedure.

## 2026-08-23
* **Migration**: Repin to okf-profiles v0.12.0 and record catalog review provenance; the new
dependency and acceptance-criteria fields are optional, so request semantics are unchanged.

## 2026-08-04
* **Migration**: Repin to okf-profiles v0.8.0 and move the bundle to OKF v0.2.

## 2026-07-30
* **Move**: Accept the diagnostics deployment-profile request from Kikan.
* **Migrate**: Assign `IR-1` and adopt the shared typed improvement-request profile.
