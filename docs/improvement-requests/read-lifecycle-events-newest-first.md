---
type: Improvement Request
title: Read lifecycle events newest first
description: Let the event feed page backward with last and before, in the admin API and nagarectl events list, so a reader can open on the most recent change instead of walking the whole history.
generated:
  by: process:claude-code/claude-opus-5-6
  at: "2026-12-22T03:23:54Z"
requestId: IR-67
status: completed
acceptedAt: "2026-12-22T05:31:34Z"
completedAt: "2026-12-22T05:31:34Z"
resolution: "ExecPlan 296 adds last and before to GET /v1/events and nagarectl events list. A backward walk keeps its original bound while events are published, honours the filters, and continues from startCursor when a page matched nothing; forward cursors issued by v0.33.0 still resume. Handler, reader, Hurl and isolated CLI checks prove the four criteria. Not yet in a release."
targetPlan: mori://shinzui/nagare/plans/296-read-lifecycle-events-newest-first
origin: mori://tan/tan-ng-labs
acceptanceCriteria:
  - id: AC-1
    statement: GET /v1/events with last and no cursor returns the most recently published events, and following before from each page reaches the first event with none repeated or skipped, including while new events are published during the walk.
    verification: A handler test over a feed longer than three pages walks backward, publishes an event between pages, and compares the collected positions with a forward walk of the original bound.
  - id: AC-2
    statement: Backward pages honour the type, scope and member filters, and a page with no matches but more history still returns a cursor that continues.
    verification: A handler test filters for a kind that appears only at the start of a feed longer than one read's scan bound and reaches it by following before.
  - id: AC-3
    statement: Forward paging, refresh and previously issued forward cursors behave as before; mixing first or after with last or before is still invalid_page.
    verification: The existing event query and handler tests pass unchanged except for the test that refuses last and before, and a cursor encoded by v0.33.0 still resumes.
  - id: AC-4
    statement: nagarectl events list can print the most recent events in one command.
    verification: On a context with more than 100 events, one documented command prints the event published last.
---

# Improvement Request: read lifecycle events newest first

**Created:** 2026-12-21, while investigating an events page in `mori://tan/tan-ng-labs` that appeared
to stop on 2026-11-23 (v0.33.0).

## Why

The feed pages forward only, from the oldest event. `eventsServer`
(`cli/nagare-api-server/src/Nagare/Api/Events/Handler.hs`) refuses `last` and `before` with
"the event feed pages forward only; use first and after", although the OpenAPI document lists both
parameters for `/v1/events`. `nagarectl events list` has only `--first` and `--after`.

On the intranet on 2026-12-21 the feed held 9,191 events, from 2026-11-23 to that day. The Labs
portal shows the feed 50 events at a time in the order the API gives. Its first two pages are
entirely from 2026-11-23, and the current day is about 184 pages away. The operator reasonably
concluded that publication had stopped. Finding the newest event took 92 CLI requests at the
maximum page size.

Filters shorten the walk but do not fix it. 8,510 of those events are `database.backup.completed`;
the other 681 still start at the oldest, and the API has no way to exclude a type. A client cannot
sort its way out either, because it does not hold the recent events until it has read everything.

## Requested change

Support `last` and `before` on `/v1/events` with the meaning the other connections already give
them. `last` alone starts at the feed's current bound. Keep the traversal bound in the cursor, so a
backward walk is stable while events arrive, and report `hasPreviousPage` and `startCursor`
truthfully (`paged` currently always reports no previous page). Bound the scan of a filtered
backward read as the forward read is bounded.

Give `nagarectl events list` the matching options, and update the paragraph in `docs/api/README.md`
that documents the forward-only rule. The portal will then open on the newest page.
