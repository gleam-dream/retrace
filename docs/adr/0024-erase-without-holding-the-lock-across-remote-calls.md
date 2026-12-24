# Erase without holding the lock across remote calls

<a id="adr-0024"></a>

Recorded on 2026-12-23. The behavior is exercised by `support/server_checks` (`quiescence_checks`) through `dev/server-check.sh`. It supersedes the statement in [ADR 0019](0019-complete-erasure-only-after-uploads-quiesce.md) that `quiesced` runs inside the session lock.

[ADR 0026](0026-delete-one-object-per-turn-and-compute-the-end.md) replaced a part of this before any release. A turn handles one object, so there is no pass of eight keys and no limit of five seconds. No transaction completes a session, and no repeat reopens one. What remains is that no transaction and no lock is held while the host or the store is asked, and that each answer of the host is recorded by itself.

## Decision

An erasure pass asks the host and deletes objects outside any transaction. Each answer of the host is recorded by itself, before the first deletion. After the deletions, one short transaction under the session lock marks the deleted keys, counts what is left and completes the session when nothing is.

A pass tries at most eight keys and starts no deletion after five seconds.

## Rationale

The database pool drops a connection that is held for five seconds, which is also how long the S3 adapter waits. One deletion that timed out therefore lost every other result of its pass, including the host's answers.

The lock protected nothing during the deletions. A fence is permanent and admits no upload, so a key that is safe to delete stays safe. Deleting it twice is harmless. Only the mark must be exact.

## Consequences

When a worker dies between a deletion and its mark, the key is deleted again. Two workers can delete the same key; both mark it, and the lock makes them count in turn, so one of them sees the end. A repeat reopens a finished session only if its finish time is still the one the repeat saw at its start, so a slow repeat cannot undo a newer finish.

Calls of `quiesced` and `remove` for one session can overlap, so the host's functions must allow it.

`quiesced` may now take time, but a pass calls it for each open attempt in turn.
