# Archive each session in its turn

<a id="adr-0027"></a>

Recorded on 2026-12-24. The behavior is exercised by `support/server_checks` (`archive_turn_checks`) through `dev/server-check.sh`. It applies the turns of [ADR 0026](0026-delete-one-object-per-turn-and-compute-the-end.md) to archiving.

## Decision

`archive_next` and `archive_segment_next` take the session that is due longest and has work. The turn is committed before the work, and it already sets the next turn as if the work failed. That is as long from now as the session's last batch is old, at least a minute and at most an hour. After a refusal, damage or an error that time stays. After any other outcome the session is due again at once, also when a fence or another worker changed it during the turn.

The result names the session and the outcome. An error means only that the store or the database did not answer.

Each session has two times, one for batches and one for segments. They are in a table of their own, `retrace_archive_turns`, and not in the session's row. A session without such a time has had no turn yet, and it is due since it was opened. Only a turn writes the times.

## Rationale

Both operations used to choose the same first session until it succeeded. When its upload was refused or a stored batch was damaged, eight calls gave eight errors, and no other session was archived. So recordings stayed in PostgreSQL, and each try of a failing upload added a row for the attempt.

One time for both operations would hide work. A segment also takes batches that `archive_next` stored before. When one of those objects is damaged, every segment turn of the session fails. A host that calls both operations, segments first, would then spend each turn of the session on the failure, and its new batches would never leave PostgreSQL.

A host can upload a batch in its own transaction at repeatable read. That locks the session's row. If a turn had changed the row since the transaction began, PostgreSQL would end the transaction with the error 40001. A change in another table does not.

A session without a time is due, so no process can create a session that is never archived. If `open` had to write the time, a process that did not do so would create one, and nobody would notice.

The first turn of a session inserts a row that refers to the session's row. A choice therefore locks that row with `FOR KEY SHARE SKIP LOCKED` in the same statement. It skips a session that is being deleted, and a chosen session cannot be deleted before its turn is written. Without the lock the insert could fail, and the call returned an error although another session was due.

A batch upload in a host's transaction locks the session's row until the host commits. It takes the lock `FOR NO KEY UPDATE`, which excludes other changes of the row but not the lock of a choice. So a session with an open upload is not skipped, and no choice waits for it.

When two workers choose the same session at the same time, one of them gets it. The other chooses again, so `None` means that nothing was due. Only a session whose row a host's own transaction locks with `FOR UPDATE` is skipped although it is due. It keeps its place, and a later call takes it after that transaction has ended. With a very large backlog, choosing takes longer than claiming, and several workers repeat each other's choice. More workers then do not make archiving faster.

A session that changed during its turn can be due at once without an endless loop. Only a fence or the progress of another worker changes it.

The time comes only from turns, never from uploads. So a recording that is still active keeps its place, and new sessions go behind it.

## Consequences

A worker calls again while it gets a result, and waits after `None` or an error, as with `delete_next`. It must report refused and damaged outcomes itself, because they are no errors.

Two workers take different sessions, as long as a turn is faster than the wait. A slower turn can overlap with the next one of its session. That is safe, because a segment is published only while its plan is open, and a batch is uploaded with the same bytes under the same key. The plan is checked again in the transaction that changes the batches. Without that check, a late worker could point batches at an object that was replaced and deleted.

A turn for batches and one for segments can work on the same session at the same time, as before.

While the store is down, each session that has a segment to upload gets a plan, and a plan holds a copy of that segment in PostgreSQL, at most 32 MiB for each session. Before, only the first session got that far.

A choice looks at every session with work, to find the one that is due longest. Before, `archive_next` stopped at the first pending batch. The partial index `retrace_chunks_unsegmented` holds only the batches that are in no segment yet. With 10,000 sessions and a million batches, of which 20 were pending, both choices took about 3 ms, and 18 to 76 ms before this decision. With all of them pending, `archive_next` takes about 26 ms instead of 1 ms, and `archive_segment_next` about 650 ms, as before. A host that never calls `archive_segment_next` keeps every batch in the index. There the choice of `archive_next` takes about 62 ms instead of about 30 ms.
