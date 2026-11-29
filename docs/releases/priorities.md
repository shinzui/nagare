# Priorities

Dated 2026-11-29, after v0.31.0. This file ranks the unfinished work by what it moves toward the
operator's requirement: developers deploy and log in, and the operator changes and upgrades Nagare
without losing data. It replaces [priorities after v0.6.3](priorities-after-v0.6.3.md) and
[near-complete plans](near-complete-plans.md). It was built from `mina docket status`, the
[findings register](../audits/mp23-findings.md), every unfinished plan, and the release run
directories. Refresh it when a tier changes, not per commit.

The same day's bookkeeping sweep closed or voided EP-71, 116, 117, 195, 200, 201, 202, 204, 206,
207, 208 and 219, reconciled EP-279 with what v0.28.0 shipped, and closed IR-37 and IR-39.

## 1. Read-only closers on the intranet

Each needs one read on the intranet, now on v0.31.0, and then a tick:

- [EP-224](../plans/224-make-a-platform-transition-take-minutes-and-keep-its-cost-traced.md) M3:
  run `nagare-harness transition-cost collect` and `check` over the stage traces every release run
  already keeps (`~/.local/state/nagare/releases/vX.Y.Z/<rev>/intranet/stage-*.trace.json`).
  v0.30.0's stage 1 applied for about 8.5 minutes, so the 300 s activation budget probably fails;
  if it does, tier 4 owns the follow-up.
- [EP-239](../plans/239-deliver-rotated-session-cookies-before-waiting-on-the-upstream.md) M5: a
  307 on session rotation in the gateway log, then close IR-41.
- [EP-211](../plans/211-keep-protected-site-sessions-across-concurrent-refreshes-and-shomei-outages.md):
  a day of `shomei_auth_events` with no `refresh_token_reuse_detected`.
- [EP-273](../plans/273-annotate-every-accepted-protected-route-during-the-release-transition.md) M3:
  no unannotated protected route, and an anonymous WebSocket answered 302.
- [EP-272](../plans/272-make-inventory-status-s-artifact-lane-answer-in-seconds.md) M3:
  `time nagarectl --context intranet inventory status` under 60 s on the release that carries it.

## 2. Data safety

- [EP-183](../plans/183-close-the-intranet-gaps-left-by-v0-4-0-https-login-volume-backups-retention-and-service-rebuild.md),
  volume backups. The code shipped in v0.5.0. Left: on a local context, the retention warning and a
  prune, a scheduled volume backup restored byte-identical, and a timed rebuild after deleting the
  cluster; then one cloud VM-loss rebuild with a volume in it. Two operator decisions: the 30-day
  noncurrent GCS window, and whether volumes of standalone services and workers are in or out.
  Volumes are the last store outside the hourly recovery objective.
- [EP-101](../plans/101-alerting-and-backup-freshness-monitoring.md) M1, alert delivery. It starts
  with a Pushover account and application (operator). Then the context's Alertmanager secret goes
  through the inventory (`ObservabilitySecrets`), Alertmanager is enabled, and a synthetic alert
  reaches the phone. Today a stale backup is seen only by running `server status`.

## 3. Daily speed for developers and the operator (pure code, local)

- BUG-8: a one-person access change takes about two minutes because each plan reloads inventory
  history one object at a time.
- [EP-216](../plans/216-reach-en-through-the-api-server-s-service-proxy-instead-of-a-port-forward.md):
  its trigger fired with En `5bb3f80d` (EP-262), which accepts `X-En-Api-Key`; M0's read of En's
  OpenAPI document on the intranet confirms it.
- [EP-223](../plans/223-show-accepted-inventory-history-without-contacting-providers.md), an offline
  `inventory show` (IR-34).
- [EP-194](../plans/194-add-bash-zsh-and-fish-shell-completion-to-nagarectl.md), shell completion.

## 4. Intranet health

- [EP-238](../plans/238-size-observability-per-context-drop-duplicate-kubelet-metrics-and-stagger-scheduled-backups.md)
  M1, M2 and M4: per-context observability values, the duplicate kubelet metrics, and the
  intranet's VMSingle overlay (IR-40). M3 shipped in v0.28.0.
- [EP-281](../plans/281-bound-the-lifecycle-worker-s-memory-with-a-heap-profile-and-streamed-backup-reads.md):
  a heap profile, then streamed S3 reads (`Store/S3.hs` still writes a whole object at once), then a
  lower limit than 2Gi.
- EP-224's activation time, if tier 1's check fails the budget.

## 5. Kotei's requests

- One operator decision first: [EP-271](../plans/271-package-a-render-only-nagarectl-for-credential-free-build-images.md)
  (a render-only `nagarectl`, IR-48) or
  [EP-275](../plans/275-compile-typed-static-site-configurations-and-package-their-rendered-documents-without-ghc.md)
  (site configuration without GHC, IR-49). Both answer the 6.7 GB build image.
- IR-50 (CI deployer reviews static-site previews), IR-51 (`client_id` in platform OAuth tokens)
  and IR-53 (admit an existing image by digest) have no plan yet.
- [EP-220](../plans/220-run-reviewed-local-bootstrap-on-native-apple-container-kubernetes.md),
  local bootstrap on Apple container (IR-6). Large.

## 6. Cloud runs, approved once as one bounded sequence

EP-96's destructive cache key rotation and its network probe (disposable context), EP-230 M4
(`nagarectl nix-cache push` and the smoke Pod), EP-244 D6 (onboarding from the page alone on a
fresh project), EP-279's offline fixture proof and M4 IAM matrix, then EP-243's move of the
intranet onto the tunnel with its inbound ports closed.

## Held, with triggers

- **MasterPlan 21, replacement upgrades** (EP-122 to EP-127). Trigger: the team cannot tolerate
  in-place upgrade downtime. On resumption it needs re-planning, not resuming: its plans rely on
  MasterPlan 25 pieces that are no longer planned and on compatibility tables.
- **MasterPlan 25, teardown** (EP-164 to EP-167). Trigger: the operator reopens it. It is to be
  re-chartered as one reviewed destroy-to-zero transaction, and its open review (2026-10-22) flags
  a teardown run aimed at the intranet's project.
- [EP-268](../plans/268-move-nagare-s-own-postgresql-databases-to-a-new-major-version.md): when a
  new PostgreSQL major is wanted.
- [EP-274](../plans/274-simplify-recovery-for-stateless-kubernetes-applies.md) D2b: when one
  engineer's apply is blocked by another's stopped stateless apply.
- [EP-205](../plans/205-quiesce-one-app-database-and-back-it-up-on-demand.md)'s last item and
  [EP-210](../plans/210-make-a-release-a-short-unattended-run-that-never-waits-on-the-operator-or-blocks-their-work.md)
  M4 wait on downstream use: Kansoku kept its two restarts, and a release still builds its harness
  from the main checkout.
- IR-1, IR-25 and IR-26 do not move the requirement.
