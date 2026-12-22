# Nagare's public document contract

This directory is Nagare's machine-readable contract, version 1. `nagarectl` prints these documents
under `--contract 1`, and the read-only admin API serves the read documents' items. Clients such as
Kotei copy this directory at their pinned Nagare revision and validate against it.

- `openapi.json` is generated from the admin API's route types (`cli/nagare-api`) and the contract
  types (`cli/nagare-contract`). Never edit it by hand. Its `components.schemas` are JSON Schema 2020-12 (OpenAPI 3.1), so any standard validator
  or `openapi-hs`'s `validateJSON` can check a document against `#/components/schemas/<Name>`.
- `samples/` holds one golden document per shape, produced by the test suite from the real types
  and, for read documents, the real projection code.

Regenerate and review after changing a contract type, from the repository root:

```bash
cabal run --project-dir=cli/nagarectl nagare-api-openapi
git diff docs/api/openapi.json
```

`nagare-api-server-test` fails while the checked-in document differs from the generated one, and
`nagarectl-test` while a sample differs from what the code produces. Accept changed samples with tasty-golden's `--accept`
(`NAGARE_SUITE_SHARDS=1 cabal test nagarectl-test --test-options='-p /Contract/ --accept'` from
`cli/nagarectl`; without the variable, shards holding no sample refuse `--accept`), then
review `git diff docs/api/samples`.

## Documents

| Document (`document`) | Schema | Class | Produced by |
|---|---|---|---|
| `inventory-status` | `InventoryStatusReport` | read | `nagarectl inventory status --contract 1 [--scope KIND:NAME]` |
| `publication-list` | `PublicationList` | read | `nagarectl inventory publications --contract 1` |
| `image-reference-list` | `ImageReferenceList` | read | `nagarectl inventory image-references --contract 1` |
| `site-list` | `SiteList` | read | `nagarectl site list --contract 1` |
| `event-list` | `EventList` | read | `nagarectl events list --contract 1`; its items are `GET /v1/events` |
| `delegation` | `DelegationDocument` | read | `nagarectl delegation show NAME --contract 1` |
| `transaction-history` | `TransactionHistory` | read | `nagarectl inventory history [--limit N] --contract 1` |
| (discovery) | `VersionInfo` | read | `nagarectl version --json` |
| `platform-versions` | `PlatformVersions` | read | `nagarectl platform versions --contract 1` and `GET /v1/platform/versions` |
| `transaction-outcome` | `TransactionOutcome` | operation | `nagarectl inventory apply|resume … --contract 1` |
| `saved-review` | `SavedReview` | operation | `nagarectl app deploy --save-plan DIR --contract 1` and `nagarectl site deploy --save-plan DIR --contract 1` |
| `image-publication-result` | `ImagePublicationResult` | operation | `nagarectl app image-plan … --contract 1` |
| `site-publish-result` | `SitePublishResult` | operation | `nagarectl site publish … --contract 1` |
| `nix-cache-endpoint` | `NixCacheEndpoint` | operation | `nagarectl nix-cache forward --contract 1` |
| `nix-cache-push-result` | `NixCachePushResult` | operation | `nagarectl nix-cache push … --contract 1` |
| `deploy-preview` | `DeployPreview` | operation | `nagarectl app deploy --dry-run --contract 1` and `nagarectl site deploy --dry-run --contract 1` |
| `rendered-application` | `RenderedConfiguration` | input | `nagarectl app render`; consumed by `app check|deploy --rendered` |
| `rendered-worker` | `RenderedConfiguration` | input | `nagarectl worker render`; consumed by `worker deploy --rendered` |
| `rendered-site` | `RenderedConfiguration` | input | `nagarectl site render`; consumed by `site deploy|preview deploy --rendered` |

**Input documents** are handed to `nagarectl` rather than printed by it (EP-249). A rendered
configuration carries a config program's exact stdout as the JSON string `config`, so its UTF-8 bytes
after outer decoding are exactly what the program printed; `configDigest` is the lower-case hex SHA-256
of those bytes, never of a re-serialized value. `nagarectl` refuses an unknown member, a wrong `kind`
or `document`, a `contractVersion` other than 1, a digest mismatch and a document whose `nagareVersion`
is a newer minor version than its own. The `config` string's own schema is the DSL's, versioned by
`nagareVersion`. Decoding a document runs nothing and reads no path it names.

**A deployment's preview and saved review** let a client apply what it inspected (EP-263).
`deploy-preview.application` is the deployment's primary scope: the application's for `app deploy`,
and for `site deploy` the site's `standalone:site-NAME`, with `hooks` empty
([sample](samples/deploy-preview-site.json)). Its `configDigest` is the SHA-256 of the canonical JSON
of the typed configuration as decoded, before the context qualifies the image, so one rendered
document has one digest in every context. Its `overrides` are the public command inputs the scope
records; a site's are `tag`, `imageResource` and, when it was given, `baseDomain`. The
`saved-review` of the same deploy lists that scope in `scopes`, and after `inventory apply` the
accepted scope carries the same digest and inputs. Under a deployer the accepted scope also carries
`delegation.deployer`, which planning adds after the preview. `--contract` on either deploy needs
`--dry-run` or `--save-plan`; a live deploy has no contract document.

**What a review takes away.** A `saved-review` whose review removes something a workload relies on
lists it in `effects`, one `RESOURCE: sentence` string per loss, in the order the review prints them
under `This review removes:` ([sample](samples/saved-review-retirement.json)). The field is absent
when the review takes nothing away.

The item types `ScopeState`, `Finding` and `Publication` are shared by the CLI documents and the
admin API's paginated responses, so an item has one shape everywhere.

**Read documents** describe recorded state. They keep what the inventory store recorded (accepted
and converged scope revisions) apart from what a provider observed (`findings`), and say when an
observation is partial (`observationComplete: false`). Recorded convergence means a revision's
execution completed; it is not a live health check. Nothing in a read document needs operator
credentials to be meaningful. **Operation documents** describe a change; only the CLI emits them,
and the read-only API never will.

Every document except the discovery document carries `contractVersion: 1` and a constant
`document` member. `VersionInfo` lists the versions a build emits in `contracts` and describes the
binary, not what a context has installed.

## Platform versions

`platform-versions` reports what one context has installed and runs: the Nagare release its
cluster stamp records beside the build serving the admin API, the host's NixOS identity beside its
running kernel and k3s, every accepted platform component's declared version, chart and images
beside the image digests its pods run, and every managed database server's declared engine
version beside the version the server reports. A database server is any accepted StatefulSet
labelled with its engine, whether the platform, a shared standalone server or an application owns
it; it is listed once, under `databases`, never as a component, and never its tenant databases.
Instances and workloads are the pods the workload controls.

Every value is a fact: `value` (a string or `null`), `sourceKind` (`recorded` for written-down
state such as the stamp, an accepted declaration or the host identity ConfigMap; `observed` for
what a running provider answered), `source`, `observedAt` and `reason`. `observedAt` is when that
source was read or the read was attempted, never the request time. `reason` is set exactly when
`value` is `null`. Identity keys (`node`, `uid`, `scope`, `pod`, `podUid`) carry no envelope.
`workloads` and `instances` list every running pod, so a rollout shows each version it runs; a
declared engine version is the declared literal, such as the moving tag `18`.

The document is assembled from a snapshot that `nagarectl platform versions refresh` collects
(within 60 seconds) and that a converged `inventory apply` or `platform bootstrap apply` touching a
`platform:` or `standalone:` scope refreshes for up to 20 seconds. Observations are as of
`snapshot.completedAt`; there is no schedule and no freshness promise, so refresh before relying on
them. `snapshot.inventoryRevision` names the accepted head the declarations were read from. The
API never runs a provider. `nagare.servingBuild.image` is the image reference the server's
Deployment passes it, by digest. The image is reused by every release that does not change it, so it
carries no release version. `nagare.comparison` sets that image beside the `nagare-admin-api`
image of the accepted declaration: `match` when their digests are equal, `different` when they differ,
and `unknown` when either is missing. Through the CLI `servingBuild` is `null`, because the CLI is
not the serving binary. A host activated before its identity ConfigMap existed reports
`not_recorded` until its next `just host-switch`; an older stamp reports `payloadId` as
`not_recorded`.

| `reason` | Meaning |
|---|---|
| `not_recorded` | The source exists but never recorded this value (a legacy stamp's payload ID, a host without its identity ConfigMap) |
| `not_applicable` | The value does not apply (NixOS facts of a non-NixOS node, a chart version of a plain workload) |
| `unreadable` | The source could not be read or parsed |
| `denied` | The source refused the read |
| `probe_failed` | The engine's version statement failed or answered nothing recognizable, or the pod was not running |
| `probe_unsupported` | The engine or the accepted member's shape is not one the collector reads; it is reported, never dropped |
| `identity_changed` | The pod was replaced while it was probed |
| `collection_deadline` | The read could not start or finish within the collection budget |
| `inventory_changed` | The accepted head changed during collection twice; the sections are empty |
| `snapshot_missing` | No snapshot has been published |
| `snapshot_invalid` | The snapshot is malformed or of an unknown snapshot schema |
| `snapshot_oversized` | The snapshot is over 1 MiB |
| `snapshot_foreign` | The snapshot is bound to another context or project |
| `snapshot_unavailable` | The store read or its ownership check failed, or ran out of the request deadline |

A `snapshot_*` reason sets `snapshot.available: false`, empties the sections and fills
`hostsReason`, `componentsReason` and `databasesReason`; the response is still a 200 with the
serving build. A section reason without an unavailable snapshot means only that section could not
be read; an available empty list means there is nothing to report. A new reason is an additive
catalog entry, as a problem code is.

## Exit codes

Under `--contract 1`, stdout holds exactly one document and human progress lines go to stderr.

| Exit | Meaning |
|---|---|
| 0 | the document describes success: a read document, a saved review, a preview, or `converged` |
| 2 | `refused`: nothing was touched; the problem says why |
| 3 | `paused` at review barriers |
| 4 | `stopped` with a classified failure |
| 5 | `ambiguous`: the outcome cannot be proved; `detail` says what to do |
| 6 | `closed` |
| 7 | `interrupted` after execution began; read `inventory status` or run `inventory resume` |

A read command refuses with a bare `ProblemDetails` document. An operation command refuses with a
`transaction-outcome` whose `outcome` is `refused` and whose `problem` says why, so a client tells
the two apart by `document`. Without `--contract`, every command keeps its human output and exits
0 or 1.

## Problems

Every refusal is an RFC 9457 problem document (`ProblemDetails`): a read command prints it as its
document, a `refused` transaction outcome carries it as `problem`, and the admin API answers it as
`application/problem+json`. `type` is always `about:blank`, so `title` is the HTTP status phrase;
branch on `code`, never on `title` or `detail`. `status` is the HTTP status the API answers with;
the CLI keeps its exit codes and ignores it. `retryable` is true only when the unchanged request
can succeed later, except `review_stale`: another change landed first, so plan again and apply the
new review. The access gateway adds the optional extension members `error` and `login`.

| `code` | `status` | `retryable` |
|---|---|---|
| `unknown_scope` | 404 | false |
| `unsupported_contract_version` | 400 | false |
| `wrong_context` | 409 | false |
| `review_changed` | 409 | false |
| `admission_refused` | 409 | false |
| `review_stale` | 409 | true |
| `store_unavailable` | 503 | true |
| `reauthentication_required` | 503 | false |
| `workspace_not_prepared` | 409 | false |
| `unclassified` | 500 | false |
| `bad_request` | 400 | false |
| `invalid_page` | 400 | false |
| `invalid_cursor` | 400 | false |
| `not_found` | 404 | false |
| `method_not_allowed` | 405 | false |
| `not_acceptable` | 406 | false |
| `internal_error` | 500 | false |
| `store_timeout` | 503 | true |
| `store_invalid` | 503 | false |
| `store_credentials_unavailable` | 503 | true |
| `server_busy` | 503 | true |
| `unauthenticated` | 401 | false |
| `forbidden` | 403 | false |
| `authorization_unavailable` | 503 | true |
| `authentication_unavailable` | 503 | true |
| `upstream_unavailable` | 502 | true |
| `upstream_timeout` | 504 | true |
| `events_not_enabled` | 404 | false |
| `unknown_event` | 404 | false |

`unclassified` carries any CLI refusal not yet given its own code, with the CLI's existing message
in `detail`. The admin API's own codes follow it: `server_busy` carries `Retry-After`, and every
error response is `Cache-Control: no-store`. The access gateway's codes come last: it answers them
on the admin host's `/v1` paths before the server is reached, a 401 with `WWW-Authenticate: Bearer`
and, for compatibility, the `error` and `login` members. A new code is an additive catalog entry.

## The admin API

`https://admin.<base domain>/v1/…` serves the read documents' items to a signed-in person (session
cookie) or a Shomei service account (bearer token) with a grant on that hostname. Lists are Relay
connections (`first`/`after`, `last`/`before`; 50 by default, at most 100; an invalid page is a
problem, not a clamp). A cursor is bound to its context, list and filters; across head changes the
next page is the items after the cursor in the new head, so compare `Nagare-Head-Revision` and
restart for a consistent walk. Every 200 carries a strong `ETag` of its exact bytes and
`Cache-Control: private, no-cache`; send it back in `If-None-Match` for a bodyless 304. Its build
routes, `/v1/platform/version` (the serving image) and `/v1/platform/versions` (installed beside
serving, see [Platform versions](#platform-versions)), carry no `Nagare-Head-Revision`.

`/v1/events` and `/v1/events/{eventId}` read the context's lifecycle event feed, never the
inventory (EP-231). They carry the feed's `Nagare-Events-Revision` instead of
`Nagare-Head-Revision`; the two are not one snapshot. `/v1/events?last=1` is the newest event:
`last` selects from the newest end and `first` from the oldest, 1 to 100 (50 by default), and
either way a page lists its events in publication order. Walk back by sending each page's
`startCursor` as `before` until `hasPreviousPage` is false, or forward by sending `endCursor` as
`after` until `hasNextPage` is false. `first` or `after` with `last` or `before` is
`invalid_page`. A cursor binds the context, the feed epoch, the filters (`type`, repeatable, and
`scope` with optional `member`, all exact) and the publication bound its traversal began with, so
a walk in either direction finishes while events arrive; it is not bound to a direction.
`refresh=true` with `after` keeps the cursor's position and reads up to the current bound, which
is how a tailing client polls; a backward read refuses `refresh`, so start again with `last`. One
request examines at most four segments of 64 events, so a filtered page can be short or empty and
still continue: follow the flags and cursors, not the number of edges. The `event-list` document
carries `hasPreviousPage` and `startCursor` only on a page read with `--last` or `--before`. An event's `id` is stable across retries and restarts, and its position is feed
metadata beside it, not part of the event. A context whose feed was never enabled answers
`events_not_enabled`, never an empty list.

## Versioning

- An additive change keeps major version 1: a new optional field, a new document, a new problem
  code.
- A new enum value (`outcome`, `failureClass`, `category`, `health`) is additive only when version
  1 defines a decoding rule for unknown values and both sides prove it. Version 1 defines none, so
  a new enum value is version 2.
- Any other change to an existing field or document is version 2. `nagarectl` then keeps emitting
  version 1 behind `--contract 1` for at least one release. This rule is not implemented until a
  version 2 exists.
- Every new field or enum value gets a golden sample in the same change.
