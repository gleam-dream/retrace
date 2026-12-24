# List object keys after the fence commits

<a id="adr-0025"></a>

Recorded on 2026-12-23. The behavior is exercised by `support/server_checks` (`quiescence_checks`) through `dev/server-check.sh`. It supersedes the statement in [ADR 0015](0015-erase-sessions-through-caller-driven-fences.md) that the fence inventories the object keys.

[ADR 0026](0026-delete-one-object-per-turn-and-compute-the-end.md) replaced a part of this before any release. The keys are listed once, by the steps that remove the last recording rows, and not by each pass. A finished session never becomes unfinished. The upgrade itself lists the keys that an earlier version missed, and afterwards a worker of an earlier version cannot report `Erased`, because its queries fail on the new tables.

## Decision

A fence records only that the session is fenced. Every erasure pass begins with one statement that adds the object keys which are not listed yet. When it finds a new key in a finished session, that session is unfinished again.

Transactions that Retrace opens itself run at `READ COMMITTED`, whatever the database's default is.

## Rationale

A fence can run in the host's transaction. At `REPEATABLE READ` or `SERIALIZABLE` that transaction does not see a segment that was archived after its first statement. The fence then listed too few keys, and erasure reported `Erased` with an object left in the store that no repeat could find.

A statement that sees the committed fence also sees every key. Admission, archiving and the fence take the same session lock, so earlier work has committed before the fence, and the fence admits none after it. This needs each of Retrace's own transactions to see the fence after waiting for the lock, which `REPEATABLE READ` prevents.

Refusing other isolation levels was the alternative. It would put a rule on the host that listing later makes unnecessary.

## Consequences

A host transaction with an older view can still accept a batch after the fence commits. The batch counts as if it came before the fence: it is never archived, and the erasure waits for that transaction and removes the batch.

Each pass reads the session's keys. With 100,000 stored batches that took 0.07 seconds per pass, after 0.8 seconds for the first.

A worker of an earlier version expects the fence to list the keys. It would report `Erased` without deleting anything, so all of them must stop before the first new fence. A later repeat by a new worker finds such objects through their upload records.
