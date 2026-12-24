# Delete one object per turn and compute the end

<a id="adr-0026"></a>

Recorded on 2026-12-23. The behavior is exercised by `support/server_checks` (`deletion_checks`, `quiescence_checks`) through `dev/server-check.sh`. It supersedes the clearing order of [ADR 0015](0015-erase-sessions-through-caller-driven-fences.md), the pass of eight keys in [ADR 0024](0024-erase-without-holding-the-lock-across-remote-calls.md), the listing at each pass in [ADR 0025](0025-list-object-keys-after-the-fence-commits.md), and the statement in [ADR 0019](0019-complete-erasure-only-after-uploads-quiesce.md) that every failed upload stays open.

## Decision

One turn of `delete_next` does one bounded thing: it removes some recording rows of a fenced session, or tries one object. Its result names the session, the object and what happened. An error means only that the store or the database did not answer.

Replaced objects of live recordings and objects of fenced sessions are in one list, with one time each at which the object is due.

Whether a session is erased is not stored. It is erased when it is fenced, its session row is gone and every listed object has been deleted once. The session row goes last, when every key that has an upload is listed.

Rows go before the session's objects, at most 500 batches and 16 MiB per turn. When no batch is left, a turn lists at most 5000 keys and removes at most 5000 rows of each other kind.

When rows and first deletes are both due, each is equally likely to be next. Within a kind, the one due longest goes first. Repeats come when neither is due.

Every fence gives the session a turn for its rows, also a second fence and one for an unknown session. That turn makes the objects that were deleted before due for a repeat.

`open` takes the session lock that a fence takes. So a fence waits until the transaction that opens the session has ended, and the turns after it see the session row.

An upload that the store refused is over. The host is not asked about it.

`migrate` recognizes its schema by a version in `retrace_schema`, and an upgrade is one statement that ends by writing it. `migrate` waits up to a day for it, because the 5 seconds that Pog waits by default are too few for a large database.

## Rationale

A call that picks an item and reports about the call cannot say which item failed. So each queue needed its own order, its own rule for retries and a rule for the caller to remember.

A stored flag for "finished" has to be set by one particular step. That step can be missed, can race with another and can be undone. Each fact behind the question is final by itself: a fence is permanent, a listed key gets no new upload, and `deleted_at` is set once. So the answer computed from them is final too.

Rows depend on no object store, so they need not wait for one. One transaction for all rows does not fit: a recording of about 1 GB took 8 to 25 seconds, and the pool drops a connection after five.

An object that could not be deleted is due again after as long as it has been listed, between a minute and an hour. So failing objects do not hold back other objects.

One common order for rows and first deletes was tried first. With the store down, 300 replaced objects that were due earlier failed one after another before the first rows of a new request went. With equal chances, each kind gets about half of the turns while both are due, however many are due. So with the store down, about half of the calls fail, and a worker that waits after each failure removes rows more slowly. This needs no stored state and no further database privilege.

## Consequences

A worker calls `delete_next` again while it returns a result. A worker that calls it once per second falls behind when more than one object per second is replaced.

A host asks `erasure_status` whether a request is done. The result of a turn is lost when the host stops before it reads it.

A successful upload under a key without an upload record would be missed. Every upload has one since 0.1.0, and `migrate` refuses older databases.

The upgrade locks the tables until it ends. It took 11 to about 30 seconds for 1.8 million archive objects, 2 million uploads and 200,000 fences.

An older worker fails on the new tables: its transaction that publishes a segment and its deletion queries end in an error. So all of them stop before `migrate`.

A 404 to a delete counts as deleted only with the S3 code `NoSuchKey`. A missing bucket is a 404 too, and a wrong bucket name must not end an erasure. 0.2 accepted every 404. So the upgrade keeps what 0.2 recorded as deleted, and each of these deletes is repeated once.
