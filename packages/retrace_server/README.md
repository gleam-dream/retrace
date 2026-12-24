# Retrace server

Upgrading? See the [migration guide](https://github.com/gleam-dream/retrace/blob/main/docs/MIGRATION.md).

[![CI](https://github.com/gleam-dream/retrace/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/retrace/actions/workflows/ci.yml)
[![retrace_server on Hex](https://img.shields.io/hexpm/v/retrace_server?label=Hex%3A%20retrace_server)](https://hex.pm/packages/retrace_server)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

BEAM admission, session indexing and object archival for Retrace recordings. The package
is experimental. Importing it starts no HTTP listener, database pool or
background process.

## Install

Add the server and core packages from Hex to `gleam.toml`:

```toml
[dependencies]
retrace = ">= 0.2.0 and < 0.3.0"
retrace_server = ">= 0.2.0 and < 0.3.0"
```

Commit `gleam.toml` and `manifest.toml` to retain the resolved versions.

## Quick usage

The host supplies a `pog.Connection` and an `ObjectStore(put, get)`, then calls the
operations explicitly:

| Operation                          | Responsibility                                                                                                                       |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `migrate`                          | Create the schema, or upgrade one from 0.1 or 0.2; the host chooses when to run it                                                   |
| `open`                             | Open a session for its metadata and return the server-chosen id with the write token only its writer holds                           |
| `accept`                           | Validate an upload, prove its token against its session, and commit the batch atomically before returning its acknowledgement cursor |
| `sessions`                         | List the latest 100 sessions, optionally filtered by user reference                                                                  |
| `read`                             | Read bounded pages serially in the calling process, validating their contents                                                        |
| `read_concurrent`                  | Read the same ordered pages with an explicitly bounded number of independent adapter calls                                           |
| `archive_next`                     | Legacy compatibility: take one turn that archives one original batch as one object                                                   |
| `archive_segment_next`             | Take one turn that compacts one idle session segment into a verified immutable generation                                            |
| `delete_next`                      | Take one turn of deletion: some rows of a fenced session, or one object                                                              |
| `fence`, `erase`                   | Refuse a session for good on caller authority; take one deletion step for it now                                                     |
| `erasure_status`, `write_attempts` | Read erasure progress, and list a session's upload attempts with their states                                                        |

Authenticate the caller before `open`, and take the user reference from that
authentication where it matters. The token in `open`'s grant is the only proof
that later uploads come from the session's writer; the server stores only its
digest. An upload without the matching token is `Unauthorized` and leaves the
session unchanged, so anyone who can read a session still cannot append to it.

`retrace_server/s3` adapts S3-compatible storage with `bucket.Credentials`, and
`retrace_server/directory` provides local filesystem storage. Supply your own
`ObjectStore` for another provider. The [collector host](../../support/collector/src/retrace_collector.gleam)
shows HTTP wiring and worker ownership, and the
[failure and recovery consumer](../../support/server_checks/src/retrace_server_checks.gleam)
shows executable storage behavior. The contracts are in the
[archive design](../../docs/design/design-layer.pdf).

## Archiving in turns

`archive_next` and `archive_segment_next` each handle one session per call, the one that is due longest. A worker
needs no other rule than the result:

- `Ok(Some(Archival(session_id, outcome)))`: this session had its turn. Call again. Also report `ArchiveRefused` and
  `ArchiveDamaged`: the store refused, for example because the credentials expired, or a stored batch or object is not
  what was recorded. These are not an `Error`.
- `Ok(None)`: nothing is due. Wait.
- `Error(_)`: the store or the database did not answer. Wait. `StoreUnanswered` names the session.

After `ArchiveRefused`, `ArchiveDamaged` or an error the session waits as long as its last batch is old, at least a
minute and at most an hour. After any other outcome it is due again at once. While it waits, it holds back no other
session, and it adds at most one upload attempt per turn. The two operations wait separately, so a segment that cannot
be built does not keep new batches from `archive_next`.

`retrace_server/s3` reads every "not found" answer to a download as a missing object. So a wrong bucket name also gives
`ArchiveDamaged`. Check the name before you look for a lost object.

Two workers take different sessions. Keep a turn faster than a minute, for example with timeouts in your store. A slower
one can overlap with the next turn of its session, which is safe but uploads twice.

While the store is down, each session with a segment to upload keeps a prepared copy of it in PostgreSQL, at most 32 MiB.
Plan disk space for that.

## Erasure and uploads with an unknown outcome

A failed or lost PUT does not prove that the provider stopped. Each upload is recorded as a write
attempt, committed under the session lock before the PUT is dispatched. Its state is only a fact:

- `InFlight`: admitted, with no outcome recorded. The PUT may not have been sent yet, may be on the wire,
  or may have been lost with its caller;
- `Failed`: `put` returned an error. Retrace records when;
- `Completed`: `put` returned success, so the provider finished the write;
- `Quiesced`: it cannot publish later, because the host said so or the provider refused it.

A store that answers `Refused` has stored nothing, so that upload is over. For every other failure the host decides
which attempts can no longer publish. `delete_next` takes an `Eraser(remove, quiesced)`, and before it deletes an object
it calls `quiesced` for each upload to it that might still publish. It answers `MayPublish`, or
`Quiescent(basis)` with the reason, which Retrace records. The function runs outside any
transaction, for one attempt after another, so keep it quick. Two workers can call it at the same time for one object. It receives:

- `state` and `object_key`;
- `since_admission_seconds`, rounded down. A worker can pause after admission and send its PUT arbitrarily
  later, so this bounds no remote write;
- `since_failure_seconds`, rounded down, once `put` returned an error. The request was sent before that
  return, so a maximum request lifetime that your provider has qualified, elapsed since the failure,
  covers a `Failed` attempt.

A conservative policy therefore trusts only `Failed` attempts, and only after your qualified bound has elapsed
since the failure. Resolving an `InFlight` attempt needs two facts: no local dispatch can still happen (the worker is stopped,
or fenced out of sending), and no request it already issued can publish (a provider-qualified bound, or the
provider's own evidence). Terminating the worker or revoking its credentials establishes at most the first. No
clock alone supplies either. Retrace ships no S3 policy: its five-second
timeout abandons the wait, not the request. `directory.quiesced` proves a `Failed` local put, whose write
finishes inside the calling process, and leaves an `InFlight` one unproven.

`fence` only marks the session, so it works at any isolation level of your transaction. `delete_next` does the rest,
one bounded turn at a time: some recording rows, or one object. A worker needs no other rule than its result:

- `Ok(Some(turn))`: one thing was handled, and `turn` names it. Call again. Also report an outcome of `DeleteRefused`:
  the store refused, for example because the credentials expired, and this is not an `Error`.
- `Ok(None)`: nothing is due. Wait.
- `Error(_)`: the store or the database did not answer. Wait.

When rows and objects not yet deleted are both due, each is equally likely to be next. So while the store is down, about
half of the calls still remove rows. The others fail, and your worker waits after each. An object that could not be
deleted is due again after as long as it has been listed, at least a minute and at most an hour. Until then it holds
back nothing else. Objects that a new segment replaced are deleted by the same turns.

To learn whether a request is done, ask `erasure_status`: after `fence`, and later for each request that is still open.
`Erased` means that no recording row is left and every uploaded object is deleted. It is final. A host that proves
nothing leaves the session `AwaitingWriters`, which is honest and safe.

The objects of an erased session are deleted again every `interval_seconds`, which covers a restored backup. To repeat
them at once, fence the session again. `erase` takes one step for one session now, without waiting for its turn.

After `Erased`, PostgreSQL keeps the session id, the time of the fence, the object keys and the upload attempts with the
reason your `quiesced` function gave. Put nothing personal into that reason.

## Schema and database privileges

`migrate` creates the schema, or upgrades one from 0.1 or 0.2. **Stop every process of an older version first.** An
older worker fails on the new tables. An upgrade locks the tables until it ends. It took 11 to about 30 seconds for
1.8 million archive objects and 2 million uploads. A database from before 0.1.0 is refused with `UnsupportedSchema` and
stays unchanged: start from an empty one.

A restricted runtime role needs, on `retrace_tombstones`, `retrace_deletion_objects`, `retrace_sessions`,
`retrace_chunks`, `retrace_archive_objects`, `retrace_archive_deferrals`, `retrace_archive_turns` and `retrace_write_attempts`:
`SELECT`, `INSERT`, `UPDATE` and `DELETE`. It also needs `USAGE` on the sequence
`retrace_write_attempts_attempt_id_seq`, or admitting an attempt fails with `permission denied for sequence`.
The [quiescence checks](../../support/server_checks/src/quiescence_checks.gleam) exercise archival and erasure
under exactly these privileges and are the executable specification;
[ADR 0019](../../docs/adr/0019-complete-erasure-only-after-uploads-quiesce.md) records the decision. `migrate` itself
needs a role that may create and alter tables.
