# Retrace server

> **Version 0.2.0 is a breaking release.** See the [migration guide](https://github.com/gleam-dream/retrace/blob/main/docs/MIGRATION.md).
>
> - Sessions are opened with `retrace_server.open`, which returns a write token that only
>   the writer holds.
> - `accept` and `accept_in_transaction` take a `wire.Upload` instead of a `wire.Batch`, and an
>   upload that does not prove its session is `Unauthorized`.
> - Sessions stored by 0.1.x accept no further batches; run `migrate` to add the token column.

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

| Operation                          | Responsibility                                                                                                                           |
| ---------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `migrate`                          | Create the initial schema; the host chooses when to run it                                                                               |
| `open`                             | Open a session for its metadata and return the server-chosen id with the write token only its writer holds                               |
| `accept`                           | Validate an upload, prove its token against its session, and commit the batch atomically before returning its acknowledgement cursor     |
| `sessions`                         | List the latest 100 sessions, optionally filtered by user reference                                                                      |
| `read`                             | Read bounded pages serially in the calling process, validating their contents                                                            |
| `read_concurrent`                  | Read the same ordered pages with an explicitly bounded number of independent adapter calls                                               |
| `archive_next`                     | Legacy compatibility: archive one original batch per object                                                                              |
| `archive_segment_next`             | Compact one idle session segment into a verified immutable generation                                                                    |
| `reclaim_next`                     | Delete at most eight unreferenced retired generations                                                                                    |
| `fence`, `erase`                   | Refuse a session, then delete its objects and recording rows on caller authority; the result is `Erasing`, `AwaitingWriters` or `Erased` |
| `erasure_status`, `write_attempts` | Read erasure progress, and list a session's upload attempts with their states                                                            |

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

## Erasure and uploads with an unknown outcome

A failed or lost PUT does not prove that the provider stopped. Each upload is recorded as a write
attempt, committed under the session lock before the PUT is dispatched. Its state is only a fact:

- `InFlight`: admitted, with no outcome recorded. The PUT may not have been sent yet, may be on the wire,
  or may have been lost with its caller;
- `Failed`: `put` returned an error. Retrace records when;
- `Completed`: `put` returned success, so the provider finished the write;
- `Quiesced`: the host proved that it cannot publish later.

The host decides which attempts can no longer publish. `erase` takes an `Eraser(remove, quiesced)`, and on every
pass calls `quiesced` for each attempt that might still publish. It answers `MayPublish`, or
`Quiescent(basis)` with the reason, which Retrace records. The function runs inside the session lock, so it
answers from local state and makes no remote calls. It receives:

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

`erase_next`, `archive_segment_next`, `archive_next` and `reclaim_next` each take the session or key that waited
longest. When it fails, for example because one object cannot be deleted, the call returns the error, and the
failed one waits behind the others. Continue after an error, but pause first: every try of a refused upload adds a
row to `retrace_write_attempts`. The error does not say which session or key failed.

`erase` and `erase_next` return the typed `Erasure`, and `reconciled_at` is set only on `Erased`;
`erasure_status` reads it later. A host that proves nothing leaves the session `AwaitingWriters`, which is
honest and safe.

## Schema and database privileges

`migrate` creates the schema and adds the columns that later versions need. Run it before you start a new version;
the [migration guide](https://github.com/gleam-dream/retrace/blob/main/docs/MIGRATION.md) says what an older schema still supports. It has no upgrade path from earlier drafts, and it refuses a database that holds
tombstones from before write attempts with `UnsupportedSchema`, changing nothing. Start from an empty database,
and run every worker on this version before enabling retention, because an older worker records no attempts.

A restricted runtime role needs, on `retrace_tombstones`, `retrace_deletion_objects`, `retrace_sessions`,
`retrace_chunks`, `retrace_archive_objects`, `retrace_archive_deferrals` and `retrace_write_attempts`:
`SELECT`, `INSERT`, `UPDATE` and `DELETE`. It also needs `USAGE` on the sequence
`retrace_write_attempts_attempt_id_seq`, or admitting an attempt fails with `permission denied for sequence`.
The [quiescence checks](../../support/server_checks/src/quiescence_checks.gleam) exercise archival and erasure
under exactly these privileges and are the executable specification;
[ADR 0019](../../docs/adr/0019-complete-erasure-only-after-uploads-quiesce.md) records the decision.
