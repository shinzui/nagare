---
id: 296
slug: read-lifecycle-events-newest-first
title: "Read lifecycle events newest first"
kind: exec-plan
created_at: 2026-12-22T04:19:23Z
intention: "intention_01madzjt02ejpsjqswxnsba6xf"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2026-12-22T04:19:23Z
  revisions:
    - model: "claude-opus-5-6"
      harness: "claude-code"
      at: 2026-12-22T05:31:10Z
      mode: "implement"
      note: "Milestones 1 to 3 implemented and verified"
---

# Read lifecycle events newest first

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

An operator opening a busy feed should see the latest publication in one request. In
[IR-67](../improvement-requests/read-lifecycle-events-newest-first.md), reaching it took 92
requests for 9,191 events. After this change, run `nagarectl events list --last 1` or request
`GET /v1/events?last=1`. Ask for a larger page and use its `startCursor` as `before` to work
back toward the beginning. A reader already following the feed forward can keep polling
with its saved cursor.


## Progress

- [x] M1 (2026-12-21). The shared reader can seek to the newest page, stop after four segments and resume at the next older position even when a filter matched nothing. Evidence: the `Events` group passes; the newest 50 of 10,000 events cost four object reads, and a sparse scan of 320 reads four segments.
- [x] M2 (2026-12-21). The admin API walks a fixed publication range backward across concurrent publication, honors filters and accepts existing forward cursors. Evidence: all 50 `nagare-api-server-test` cases pass, covering AC-1 to AC-3 with the v0.33.0 cursor literal, and `just api-hurl` passes 35 requests.
- [x] M3 (2026-12-21). The documented CLI command prints the last publication in a 130-event context, and text and versioned JSON both support continuing backward. Evidence: the isolated run below printed position 129 and all its JSON checks were true; the forward samples are unchanged; `just gate-commit` is green.


## Surprises & Discoveries


## Decision Log

- 2026-12-21. Select the newest **page** first and keep each page in ascending publication
  order. This matches Nagare's other connections. For positions 0 through 6, `last=3`
  returns 4, 5, 6, then `before` the start returns 1, 2, 3, then 0.
- 2026-12-21. Keep the version 1 cursor independent of direction. Its position is an
  exclusive boundary in either direction. Reserve refresh for the existing forward path
  because a backward walk must retain its original upper bound.
- 2026-12-21. Expose backward continuation in the CLI's version 1 document with optional
  fields emitted on backward pages only. This preserves the old forward document and lets
  scripts continue even when there is no matching event to take a cursor from.


## Outcomes & Retrospective

Operators and API clients can open the feed at its newest event in one request and walk back over a
fixed range while events arrive, with exact filters and bounded reads; forward reads, refresh and
cursors issued by v0.33.0 are unchanged. All four of IR-67's criteria are proved locally. What
remains is a release that carries it, and the Labs portal opening on `last`, which is that project's
change. No ADR changed: ADR 33 and ADR 39 still describe the feed, and the cursor rules are in
`docs/api/README.md`. [FRIC-29](../friction-log/29-accepting-a-golden-sample-exits-1-because-most-suite-shards-reject-accept.md),
the documented sample command exiting 1, is resolved by correcting that command.


## Context and Orientation

A context is one named Nagare installation. Its feed is a sequence of published events.
The feed head records a generation of the history (the epoch) and a count. With count N,
positions run from 0 through N minus one. A traversal pins N by carrying it as `upper` in
each cursor, an opaque token the client returns unchanged. Later requests can read a newer
head without admitting newer positions. An event's time and ID do not determine its order.

[MasterPlan 31](../masterplans/31-publish-durable-nagare-lifecycle-events-and-deliver-webhook-subscriptions.md)
delivered the feed and the two readers. This is a standalone follow-up.
[ADR 39](../adr/0039-lifecycle-sources-are-committed-by-the-converged-release.md) explains
how committed changes become eligible for publication. Read only the published feed.
[ADR 33](../adr/0033-lifecycle-delivery-separates-destination-state-from-transport-adapters.md)
separates publication position from identity and each sender's saved progress.
`cli/nagare-core/src/Nagare/Events/Delivery.hs` uses the forward reader to advance that
progress. Preserve it. [ADR 16](../adr/0016-adopt-haskell-jitsurei-for-production-haskell.md)
calls for strict record fields, label-based access and separate CLI options, parsing and
command modules. [ADR 25](../adr/0025-defects-are-found-by-interpreters-and-native-runs-only-confirm.md)
calls for exercising real code against controlled stores first. All four criteria can be
proved locally.

`cli/nagare-core/src/Nagare/Events/Layout.hs` locates segments, immutable blocks of at
most 64 events, by position. `readPageAt` in `cli/nagare-core/src/Nagare/Events/Read.hs`
scans forward from `after + 1`. It records the last position examined as `scannedTo`,
including rejected entries. `queryEventsAt` in `cli/nagare-core/src/Nagare/Events/Query.hs`
allows four segments per request. It checks the cursor against context, epoch, filters
and count and returns per-event cursors plus a forward continuation, `endCursor`.

`cli/nagare-api/src/Nagare/Api/Events/Routes.hs` already accepts all four arguments via
`cli/nagare-api/src/Nagare/Api/Page.hs`. A connection wraps each item and its cursor in an
edge, with navigation fields in `pageInfo`. The expected ordering is visible in `pageOf`
in `cli/nagare-api-server/src/Nagare/Api/Server/Pagination.hs`. Its general list helper
needs a full list and uses a different cursor format. The event handler currently refuses
both backward arguments. The CLI reads the same store directly through
`cli/nagarectl/src/Nagare/Events/Target.hs` and uses a separate `event-list` document.


## Plan of Work

### M1. Seek directly to a bounded page of older events

Start in `cli/nagarectl/test/EventsStoreSpec.hs` with the existing `growingInventory`,
`pageOf` and counter fixtures. Extend `cli/nagare-core/src/Nagare/Events/Read.hs` with a backward counterpart to
`readPageAt` taking an explicit optional exclusive position. Share segment loading,
matching and the stop conditions. Keep `readRequest` and `readPageAt` forward by default
so delivery remains unchanged.

For a backward read, let B be the lesser of the pinned upper bound and the current count.
Let H be the lesser of B and the supplied position, defaulting to B. If H is zero, return
an exhausted empty page without looking up a segment. Otherwise begin at segment
`(H - 1) div segmentCapacity`. Assign positions in storage order before reversing the
eligible entries below H. Visit progressively lower segments, stopping at position zero,
the match limit or the segment budget, whichever comes first. Keep the existing exact
kind, scope and member predicate. Reverse the selected entries once for output. Never
list objects or read all preceding pages to find the tail.

In `cli/nagare-core/src/Nagare/Events/Query.hs`, keep `EventQuery.size` and `after` for existing callers and add
`lastSize` and `before`, both absent in `eventQuery`. Adapt the positional constructors
in the handler and CLI to use the default record with named updates, leaving their
external behavior unchanged until M2 and M3. Normalize the four arguments in one place
before cursor decoding. Either backward argument selects backward, including `before`
alone. Reject any mix of families and backward refresh as `InvalidPage`. Default to 50,
accept 1 through 100, and identify the offending size in errors. The shared route allows
zero for some lists, but the feed already rejects zero and needs progress on every scan.
Preserve all forward refresh behavior.

Reuse `decodeCursor`, `filterFingerprint` and the existing validation for both directions.
An absent `before` starts at the head. A supplied cursor must retain its own upper bound
on every edge and continuation. Treat a null cursor position from an empty forward read
as the beginning of history for `before`. Reject out-of-range backward positions with
`InvalidCursor`. Keep the existing forward representation, including its empty-page
`endCursor`, so tailing readers can still refresh.

Have `EventPage` carry direction, `hasPrevious` and an optional `startCursor` alongside
the existing fields. For backward pages, `more` means the lowest position examined is
greater than zero. Map that to `hasPreviousPage`. Encode that lowest position as
`startCursor` even on an empty filtered scan. If no position was examined there is no
start cursor. For `hasNextPage` use whether newer positions were excluded by the
boundary (H < B). Use the last returned edge for `endCursor` on a nonempty backward
page. On an empty backward page use the highest examined position as the forward
resume point. When nothing was examined, encode a null position in the existing
version 1 end token so a forward read can start at zero. Flags describe remaining
positions in the pinned range. A bounded reader cannot promise another match.

Prove this with the Events tests below. Cover an enabled empty feed, one event, exact
and partial segments, `before` at 0, 64 and 65, and a full page stopping inside a
segment. On a fresh reader over 10,000 entries, the newest 50 must be 9950 through
9999 using the same four object reads as the existing late-page test. Count segment
reads on a sparse scan and ensure there is no fifth read. Include a partial page with
unmatched older positions so resuming from the first match would repeat scanned work.


### M2. Walk the feed through the running admin API

In `cli/nagare-api-server/src/Nagare/Api/Events/Handler.hs`, remove the refusal in
`eventsServer`, pass all four arguments through `validated`, and project the page's
navigation fields in `paged`. Pair each ascending entry with its own cursor. Preserve
the forward start cursor and flags. Keep `serveFeed` in
`cli/nagare-api-server/src/Nagare/Api/Server/Serve.hs` reading one head, and include
direction, boundary, size, refresh, filters and current feed revision in the cache key.
A repeated identical request with its response validator (`ETag`) should return 304.
On the same head, `first=1` and `last=1` must select different events on a multi-event feed.

Exercise a three-event round trip through `withEvents` in
`cli/nagare-api-server/test/Nagare/Api/Server/Test/Events.hs` first. Preserve the
existing forward assertions and replace the backward rejection with a successful
`last=1` and a `before` using the returned start cursor. In
`cli/nagare-api-server/hurl/events.hurl`, replace the same obsolete expectation, capture
the start cursor, fetch the preceding page and retain an `invalid_page` check using
mixed arguments. Hurl runs these HTTP requests against the built server.

For the longer handler tests, factor the existing `seedFeed` loop into a helper that
retains the inventory, journal sequence and prior digest and accepts typed candidates.
Expose a test callback to append and run `materializeOnce` on the same enabled feed
between requests. This publishes the new facts into that feed. Keep the original
`seedFeed` interface for other fixtures. Use unique keys and verify the count after
seeding. Run the server tests and Hurl checks below against the AC-1 through AC-3
examples before proceeding.


### M3. Expose backward navigation to operators and scripts

Add optional `lastSize` and `before` to `EventsListOpts` in
`cli/nagarectl/app/Nagare/Cli/Options/Events.hs`. Wire `--last N` and `--before CURSOR`
in `cli/nagarectl/app/Nagare/Cli/Parser/Events.hs`, including examples in help. In
`cli/nagarectl/app/Nagare/Cli/Commands/Events.hs`, pass both through `queryFrom` to the
shared query, retaining the existing problem mapping and read-only store. Have
`renderEvents` print `more: --before TOKEN` when older positions remain, even without
rows. On backward pages suppress the forward hint even when newer positions exist.
Leave forward output unchanged.

In `cli/nagare-contract/src/Nagare/Contract/Events.hs`, extend `EventPageInfo` with
`hasPreviousPage :: Maybe Bool` and `startCursor :: Maybe Text`. Omit absent fields
using the local encoding pattern in `cli/nagare-contract/src/Nagare/Contract/V1.hs`.
Keep required `hasNextPage` and nullable `endCursor`. Populate both optional fields
from backward results in `eventList`, omitting the start when nothing was examined.
Update the sample constructors in `cli/nagarectl/test/Nagare/Test/Contract.hs` and
`cli/nagarectl/test/Nagare/Test/EventData.hs` with absent values for forward reads.
Add a backward sample to the former's `samples` as
`docs/api/samples/event-list-backward.json`. The sample tests compare saved output,
validate its schema and decode it back. Keep the existing forward samples byte-identical.

The published schema currently includes `LifecycleEvent` but omits the CLI wrapper
`EventList` named in the contract guide. Declare `EventList` in `contractSchemas` in
`cli/nagare-contract/src/Nagare/Contract/OpenApi.hs` so consumers can see the optional
fields. Regenerate the document and check the HTTP response still uses the existing
connection. Replace the forward-only paragraph in `docs/api/README.md` and update
`docs/user/reference.md` and `docs/user/lifecycle-events.md`. Show the one-command
read, within-page order, size limits, exact filters, empty continuations, direction
rules and forward refresh. Verify AC-4 with the local command sequence below.


## Concrete Steps

Run each block from the repository root in the development environment (`nix develop`
if needed). Cabal builds and tests the Haskell packages together from
`cli/nagarectl/cabal.project`. Run the first command for M1 and the next two for M2.
The test summaries should show passing cases for the named groups. Hurl needs local
port 18085 free and the recipe manages its own server.

```bash
(cd cli/nagarectl && cabal test nagarectl-test --test-options='-p /Events/' --test-show-details=direct)
(cd cli/nagarectl && cabal test nagare-api-server-test --test-show-details=direct)
just api-hurl
```

For M3, generate the schema and the new sample. Review the diff and the new file,
then rerun without accepting changes. Expect only the intended component additions
and a passing document comparison, contract tests and CLI build.

```bash
cabal run --project-dir=cli/nagarectl nagare-api-openapi
(cd cli/nagarectl && NAGARE_SUITE_SHARDS=1 cabal test nagarectl-test --test-options='-p /event-list-backward/ --accept')
git diff -- docs/api/openapi.json docs/api/samples
cat docs/api/samples/event-list-backward.json
jq '.components.schemas.EventPageInfo' docs/api/openapi.json
(cd cli/nagarectl && cabal test nagarectl-test --test-options='-p /Contract/')
(cd cli/nagarectl && cabal test nagare-api-server-test && cabal build exe:nagarectl)
```

For a repeatable CLI check, extend the test-only `NAGARE_API_FIXTURE` branch in
`cli/nagare-api-server/test/Main.hs` with `NAGARE_API_FIXTURE_EVENTS` alongside the
existing site count option. When unset keep `seededKeys` exactly as they are. For
130 create unique keys `fixture-0` through `fixture-129` in numeric order, one
publication per key. Use a new temporary state directory on each run. This script
uses the same local file layout as the HTTP fixture and selects the newly built CLI.

```bash
(
  set -eu
  cd cli/nagarectl
  cli=$(cabal list-bin -v0 exe:nagarectl)
  seed=$(cabal list-bin -v0 test:nagare-api-server-test)
  work=$(mktemp -d)
  echo "$work"
  export XDG_CONFIG_HOME="$work/config" XDG_STATE_HOME="$work/state" XDG_CACHE_HOME="$work/cache"
  # The environment outranks the context, and `.envrc` exports the operator's target.
  unset $(env | sed -n 's/^\(\(NAGARE\|CLOUDSDK\)_[A-Z_]*\)=.*/\1/p')
  "$cli" context create fixture --mode local --project project --inventory-store local \
    --registry-host k3d-registry.localhost:5000 --base-domain 127-0-0-1.sslip.io --use
  NAGARE_API_FIXTURE="$work/state/nagare/fixture/inventory" NAGARE_API_FIXTURE_EVENTS=130 "$seed"
  "$cli" events list --last 1
  "$cli" events list --last 1 --json > "$work/latest.json"
  jq -e '[.events[].position] == [129] and .events[0].event.data.release == "fixture-129" and .pageInfo.hasPreviousPage' "$work/latest.json"
  cursor=$(jq -er '.pageInfo.startCursor' "$work/latest.json")
  "$cli" events list --before "$cursor" --last 2 --contract 1 > "$work/older.json"
  jq -e '[.events[].position] == [127,128]' "$work/older.json"
  "$cli" events list --json > "$work/first.json"
  jq -e '.events[0].position == 0 and (.events | length) == 50' "$work/first.json"
  if "$cli" events list --first 1 --last 1 --contract 1 > "$work/error.json"; then
    exit 1
  else
    test "$?" -eq 2
  fi
  jq -se 'length == 1 and .[0].code == "invalid_page"' "$work/error.json"
)
```

The human output starts with position 129, the publication time, `app.deployed`,
`application:notes` and its stable ID, followed by the backward hint. All four JSON checks
print `true`. Run the repository's change checks from the root before each
implementation commit. Expect a clean whitespace check and a successful gate.

```bash
git diff --check
just gate-commit
```


## Validation and Acceptance

**AC-1.** In the HTTP suite, collect a forward baseline of 130 positions with multiple
requests. Request `last=32`, publish position 130, then follow each `startCursor` as
`before` with the same size until `hasPreviousPage` is false. Check the five pages
are 98–129, 66–97, 34–65, 2–33 and 0–1, in that order. Prepend whole pages and
compare exactly with the baseline. Assert every token still carries upper 130,
including after the representation revision changes. The initial page has no next page,
subsequent pages have newer positions, and a fresh `last=1` returns 130.

**AC-2.** Seed 320 positions with the only `app.stopped` at zero and
`app.deployed` elsewhere. Build the rare payload with `AppStoppedPayload` and
`AppStop` from `cli/nagare-core/src/Nagare/Events/Source/Facts.hs`. Request
`last=10&type=app.stopped`. Segments 4 through 1 cover 319 down to 64. Expect zero
edges, `hasPreviousPage=true` and a start token for 64. With that `before` and the
same filter, expect only position zero and no earlier page. Separately mix same-type
candidates with different scopes, different members and no member. Verify scope alone,
scope plus member and repeated types select exactly the expected positions across
pages. Changing any bound filter must return 400 `invalid_cursor`. A member without
a scope remains a bad request.

**AC-3.** Keep all previous forward, refresh, disabled-feed, conditional read and
lookup checks except the two obsolete backward refusals. On the unfiltered three-event
`fixture` feed in epoch `fixture-epoch`, use this literal as `after` and expect positions
1 and 2. It is the end cursor for `first=1` with the v0.33.0 encoder. The tagged
`cli/nagare-core/src/Nagare/Events/Query.hs` and canonical JSON implementation in
`cli/nagare-dsl/src/Nagare/Resource/Canonical.hs` match the pre-change tree. Do not
generate the expected token with the code under test.

```text
eyJjb250ZXh0IjoiZml4dHVyZSIsImVwb2NoIjoiZml4dHVyZS1lcG9jaCIsImZpbHRlcnMiOiJkMThmOTk1MWE2Yzg0Yjc1IiwicG9zaXRpb24iOjAsInVwcGVyIjozLCJ2IjoxfQ
```

Check all four mixed pairs (`first/last`, `first/before`, `after/last`,
`after/before`), backward refresh and sizes outside 1–100 return 400
`invalid_page`. Check malformed, foreign-context, wrong-epoch and future-bound
`before` tokens return 400 `invalid_cursor`. Verify `before` alone takes up to 50.

**AC-4.** The isolated run above must print the newest event using the documented
`nagarectl events list --last 1` invocation alone. Confirm no options still start at
zero. Try `--first 1 --last 1 --contract 1` in the same temporary context and require
exit 2 with a single `invalid_page` problem on standard output. Check that the
backward hint is absent on the oldest page.


## Idempotence and Recovery

The server tests use disposable stores. Rebuild the test binary after changing fixture
code and seed a fresh directory on retry. Remove only the temporary directory printed by
the subshell after inspecting the evidence. If Hurl's port is occupied, leave the
existing listener alone and retry when free. Regenerate schemas from source and inspect
unexpected differences before accepting samples. No production writes, history migration
or deployment are involved. An older binary can continue forward with the original
cursor format. It will reject backward requests, so clients can return to forward reads.


## Interfaces and Dependencies

Keep the shared reader in `Nagare.Events.Read` and all cursor semantics in
`Nagare.Events.Query`. The HTTP boundary continues to serve `Paged LifecycleFeedEntry`
with `Connection`, `Edge` and `PageInfo` from
`mori://shinzui/relay-pagination/packages/relay-pagination`. Keep these types out of
the core reader. The CLI returns `Nagare.Contract.Events.EventList` under both
`--json` and `--contract 1`. No new dependency, storage format, endpoint, delivery
behavior, portal change or collector work is required.
