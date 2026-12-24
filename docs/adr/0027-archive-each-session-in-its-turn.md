# Archive each session in its turn

<a id="adr-0027"></a>

Recorded on 2026-12-24. The behavior is exercised by `support/server_checks` (`archive_turn_checks`) through `dev/server-check.sh`. It applies the turns of [ADR 0026](0026-delete-one-object-per-turn-and-compute-the-end.md) to archiving.

## Decision

`archive_next` and `archive_segment_next` take the session that is due longest and has work. The turn is committed before the work, and it already sets the next turn as if the work failed. That is as long from now as the session's last batch is old, at least a minute and at most an hour. A turn that did its work makes the session due again at once.

The result names the session and the outcome. An error means only that the store or the database did not answer.

Each session has two times, one for batches and one for segments. They are in a table of their own, `retrace_archive_turns`, and not in the session's row.

## Rationale

Both operations used to choose the same first session until it succeeded. When its upload was refused or a stored batch was damaged, eight calls gave eight errors, and no other session was archived. So recordings stayed in PostgreSQL, and each try of a failing upload added a row for the attempt.

One time for both operations would hide work. A segment also takes batches that `archive_next` stored before. When one of those objects is damaged, every segment turn of the session fails. A host that calls both operations, segments first, would then spend each turn of the session on the failure, and its new batches would never leave PostgreSQL.

A host can upload a batch in its own transaction at repeatable read. That locks the session's row. If a turn had changed the row since the transaction began, PostgreSQL would end the transaction with the error 40001. A change in another table does not.

The time comes only from turns, never from uploads. So a recording that is still active keeps its place, and new sessions go behind it.

## Consequences

A worker calls again while it gets a result, and waits after `None` or an error, as with `delete_next`. It must report refused and damaged outcomes itself, because they are no errors.

Two workers take different sessions, as long as a turn is faster than the wait. A slower turn can overlap with the next one of its session. That is safe, because a segment is published only while its plan is open, and a batch is uploaded with the same bytes under the same key.

A turn for batches and one for segments can work on the same session at the same time, as before.

While the store is down, each session that has a segment to upload gets a plan, and a plan holds a copy of that segment in PostgreSQL, at most 32 MiB for each session. Before, only the first session got that far.

Every session needs its row in `retrace_archive_turns`. `open` and `migrate` create it, and it goes with the session's row. A session that a process of version 0.2 opens after the upgrade has none and is never archived. So all of them stop before `migrate`.
