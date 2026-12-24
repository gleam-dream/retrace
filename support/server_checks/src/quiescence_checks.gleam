//// Erasure coordination for uploads whose remote outcome is uncertain. A
//// controlled provider keeps an accepted PUT pending after the caller saw a
//// failure, so every schedule below is explicit and none depends on timing.
//// The host decides quiescence through the `quiesced` function it supplies.

import envoy
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import opened
import pog
import retrace
import retrace/wire
import retrace_server as server
import retrace_server/directory

pub type Provider

@external(erlang, "quiescence_checks_ffi", "provider")
fn provider() -> Provider

@external(erlang, "quiescence_checks_ffi", "pend")
fn pend(provider: Provider, key: String, bytes: BitArray) -> Nil

@external(erlang, "quiescence_checks_ffi", "publish")
fn publish(provider: Provider, key: String, bytes: BitArray) -> Nil

@external(erlang, "quiescence_checks_ffi", "publish_pending")
fn publish_pending(provider: Provider) -> Int

@external(erlang, "quiescence_checks_ffi", "get")
fn get(provider: Provider, key: String) -> Result(BitArray, server.StorageError)

@external(erlang, "quiescence_checks_ffi", "remove")
fn remove(provider: Provider, key: String) -> Result(Nil, server.StorageError)

@external(erlang, "quiescence_checks_ffi", "objects")
fn objects(provider: Provider) -> List(String)

@external(erlang, "quiescence_checks_ffi", "puts")
fn puts(provider: Provider) -> Int

/// put retains a pending provider operation and reports Unavailable.
fn uncertain(provider: Provider) -> server.ObjectStore {
  server.ObjectStore(
    fn(key, bytes) {
      pend(provider, key, bytes)
      Error(server.Unavailable)
    },
    get(provider, _),
  )
}

fn accepting(provider: Provider) -> server.ObjectStore {
  server.ObjectStore(
    fn(key, bytes) {
      publish(provider, key, bytes)
      Ok(Nil)
    },
    get(provider, _),
  )
}

/// A host that holds no proof for any attempt.
fn unproven(provider: Provider) -> server.Eraser {
  server.Eraser(remove(provider, _), fn(_) { server.MayPublish })
}

/// A host whose policy proves every attempt quiescent, for the stated reason.
fn proven(provider: Provider) -> server.Eraser {
  server.Eraser(remove(provider, _), fn(_) {
    server.Quiescent("check: provider confirmed")
  })
}

pub fn run(db: pog.Connection) -> Nil {
  regression(db)
  normal_completion(db)
  worker_dies_after_dispatch(db)
  paused_worker_after_fence(db)
  multiple_attempts_and_keys(db)
  failed_deletion_is_retryable(db)
  idempotent_fence_and_erasure(db)
  rolled_back_fence(db)
  paused_after_admission(db)
  directory_quiescence_follows_returned_failures()
  elapsed_time_is_floored(db)
  legacy_schema_is_refused(db)
  fence_from_an_older_view_loses_no_object(db)
  accept_from_an_older_view_is_erased(db)
  database_default_isolation_admits_no_late_upload(db)
  restricted_runtime_role(db)
  io.println(
    "PASS uncertain PUT keeps erasure incomplete until the host proves quiescence, dead and paused workers, multiple attempts and keys, host transactions with an older view, idempotence, caller rollback, a worker paused after admission, host policy over time since failure, floored elapsed time, refusal of a legacy schema and a restricted runtime role",
  )
}

/// Admit one more batch of a session and return its recorder.
fn admit(
  db: pog.Connection,
  grant: wire.Grant,
  recorder: retrace.Recorder,
) -> retrace.Recorder {
  let #(next, _) = opened.append(db, grant, recorder, 1, 1, "1")
  next
}

fn admitted(
  db: pog.Connection,
  label: String,
) -> #(wire.Grant, retrace.Recorder) {
  let grant = opened.grant(db, label)
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  #(grant, admit(db, grant, recorder))
}

fn attempts(db: pog.Connection, id: String) -> List(server.WriteAttempt) {
  let assert Ok(found) = server.write_attempts(db, id, 100)
  found
}

// The reproduced schedule: PUT fails while the provider retains it, a DELETE
// succeeds, then the PUT publishes. Erasure must not have reported completion.
fn regression(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "uncertain-put")
  let assert Error(server.StoreUnanswered(..)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  assert objects(provider) == []
  // The failed return is recorded as a fact and is not proof of quiescence.
  let assert [server.WriteAttempt(state: server.Failed, ..)] =
    attempts(db, session.id)
  let assert Ok(_) = server.fence(db, session.id)
  assert opened.steps(db, unproven(provider), session.id, 5)
    == server.AwaitingWriters(1)
  assert publish_pending(provider) == 1
  assert list.length(objects(provider)) == 1
  // The late PUT landed after that DELETE, and erasure is still not complete.
  assert opened.steps(db, unproven(provider), session.id, 5)
    == server.AwaitingWriters(1)
  assert list.length(objects(provider)) == 1
  let assert Ok(Some(server.AwaitingWriters(1))) =
    server.erasure_status(db, session.id)
  // The host later proves quiescence; the next pass records its basis and
  // deletes the late object.
  opened.erase(db, proven(provider), session.id)
  assert objects(provider) == []
  let assert [
    server.WriteAttempt(
      state: server.Quiesced,
      basis: Some("check: provider confirmed"),
      ..,
    ),
  ] = attempts(db, session.id)
  let assert Ok(Some(server.Erased)) = server.erasure_status(db, session.id)
  Nil
}

fn normal_completion(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "normal-archive")
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, accepting(provider), 0)
  assert list.length(objects(provider)) == 1
  let assert [server.WriteAttempt(state: server.Completed, ..)] =
    attempts(db, session.id)
  let assert Ok(_) = server.fence(db, session.id)
  // A completed attempt needs no host decision.
  let asked = process.new_subject()
  let eraser =
    server.Eraser(remove(provider, _), fn(attempt) {
      process.send(asked, attempt)
      server.MayPublish
    })
  opened.erase(db, eraser, session.id)
  let assert Error(Nil) = process.receive(asked, 0)
  assert objects(provider) == []
  Nil
}

fn worker_dies_after_dispatch(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "dead-worker")
  let entered = process.new_subject()
  let hanging =
    server.ObjectStore(
      fn(key, bytes) {
        pend(provider, key, bytes)
        process.send(entered, Nil)
        process.sleep_forever()
        Error(server.Unavailable)
      },
      get(provider, _),
    )
  let worker =
    process.spawn_unlinked(fn() {
      let _ = server.archive_segment_next(db, hanging, 0)
      Nil
    })
  let assert Ok(Nil) = process.receive(entered, 3000)
  // Dispatched and not returned: in flight, whether alive or dead.
  let assert [server.WriteAttempt(state: server.InFlight, ..)] =
    attempts(db, session.id)
  process.kill(worker)
  // A restart sees the same durable schema and the same attempt.
  let assert Ok(_) = server.migrate(db)
  let assert [server.WriteAttempt(state: server.InFlight, ..)] =
    attempts(db, session.id)
  let assert Ok(_) = server.fence(db, session.id)
  assert opened.steps(db, unproven(provider), session.id, 5)
    == server.AwaitingWriters(1)
  assert publish_pending(provider) == 1
  assert opened.steps(db, unproven(provider), session.id, 5)
    == server.AwaitingWriters(1)
  opened.erase(db, proven(provider), session.id)
  assert objects(provider) == []
  Nil
}

fn paused_worker_after_fence(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "paused-worker")
  let assert Error(server.StoreUnanswered(..)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  opened.time_passes(db, 60)
  let first = puts(provider)
  // The worker reads the persisted plan, then waits on the session lock that
  // the uncommitted fence holds. It resumes only after the fence commits.
  let result = process.new_subject()
  let assert Ok(Nil) =
    pog.transaction(db, fn(tx) {
      let assert Ok(_) = server.fence_in_transaction(tx, session.id)
      let _ =
        process.spawn(fn() {
          process.send(
            result,
            server.archive_segment_next(db, uncertain(provider), 0),
          )
        })
      wait_for_lock_waiter(db, 200)
      Ok(Nil)
    })
  let assert Ok(Ok(Some(server.Archival(_, server.SessionChanged)))) =
    process.receive(result, 3000)
  assert puts(provider) == first
  let assert Ok(None) = server.archive_segment_next(db, uncertain(provider), 0)
  assert puts(provider) == first
  let assert [_] = attempts(db, session.id)
  Nil
}

fn wait_for_lock_waiter(db: pog.Connection, left: Int) -> Nil {
  let assert Ok(returned) =
    pog.query(
      "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND NOT granted",
    )
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> pog.execute(db)
  case returned.rows, left {
    [0], 0 -> panic as "the worker never reached the session lock"
    [0], _ -> {
      process.sleep(10)
      wait_for_lock_waiter(db, left - 1)
    }
    _, _ -> Nil
  }
}

// Two attempts on a planned key plus a current and retired generation: every
// key stays accounted for and is deleted once its own attempts are proven.
fn multiple_attempts_and_keys(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(grant, recorder) = admitted(db, "many-keys")
  let session = grant.session
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, accepting(provider), 0)
  let recorder = admit(db, grant, recorder)
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, accepting(provider), 0)
  let _ = admit(db, grant, recorder)
  let assert Error(server.StoreUnanswered(..)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  opened.time_passes(db, 60)
  let assert Error(server.StoreUnanswered(..)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  assert list.length(objects(provider)) == 2
  let assert Ok(_) = server.fence(db, session.id)
  assert opened.steps(db, unproven(provider), session.id, 5)
    == server.AwaitingWriters(2)
  // Only the planned key is held back: both published generations are gone.
  assert objects(provider) == []
  assert publish_pending(provider) == 2
  assert list.length(objects(provider)) == 1
  // The host proves only the older attempt; the key stays until both are proven.
  let assert [first, second] =
    list.filter(attempts(db, session.id), fn(a) { a.state == server.Failed })
  assert first.object_key == second.object_key
  let oldest_only =
    server.Eraser(remove(provider, _), fn(attempt) {
      case attempt.id == first.id {
        True -> server.Quiescent("first only")
        False -> server.MayPublish
      }
    })
  assert opened.steps(db, oldest_only, session.id, 5)
    == server.AwaitingWriters(1)
  assert list.length(objects(provider)) == 1
  opened.erase(db, proven(provider), session.id)
  assert objects(provider) == []
  Nil
}

fn failed_deletion_is_retryable(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "failed-delete")
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, accepting(provider), 0)
  let assert Ok(_) = server.fence(db, session.id)
  let failing =
    server.Eraser(fn(_) { Error(server.Unavailable) }, fn(_) {
      server.MayPublish
    })
  let assert Ok(Some(server.Erasing)) = server.erase(db, failing, session.id)
  let assert Error(server.StoreUnanswered(..)) =
    server.erase(db, failing, session.id)
  let assert Ok(Some(server.Erasing)) = server.erasure_status(db, session.id)
  assert list.length(objects(provider)) == 1
  opened.erase(db, unproven(provider), session.id)
  assert objects(provider) == []
  Nil
}

fn idempotent_fence_and_erasure(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "idempotent")
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, accepting(provider), 0)
  let assert Ok(_) = server.fence(db, session.id)
  let assert Ok(_) = server.fence(db, session.id)
  opened.erase(db, unproven(provider), session.id)
  let assert Ok(_) = server.fence(db, session.id)
  assert server.erase(db, unproven(provider), session.id)
    == Ok(Some(server.Erased))
  assert server.erase(db, unproven(provider), session.id)
    == Ok(Some(server.Erased))
  let assert Ok(Some(server.Erased)) = server.erasure_status(db, session.id)
  assert list.length(attempts(db, session.id)) == 1
  let assert Ok(None) = server.archive_segment_next(db, accepting(provider), 0)
  assert objects(provider) == []
  Nil
}

fn rolled_back_fence(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "rolled-back-fence")
  let assert Error(pog.TransactionRolledBack(Nil)) =
    pog.transaction(db, fn(tx) {
      let assert Ok(_) = server.fence_in_transaction(tx, session.id)
      Error(Nil)
    })
  let assert Ok(None) = server.erasure_status(db, session.id)
  // The rolled-back fence left no tombstone, so archival still proceeds.
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, accepting(provider), 0)
  let assert Ok(_) = server.read(db, accepting(provider), session.id, 0)
  Nil
}

// A worker can pause after its attempt is admitted and before it sends the
// PUT, so no time since admission bounds a remote write. The conservative
// recipe only trusts time since a failure that was actually returned.
fn paused_after_admission(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "paused-after-admission")
  let entered = process.new_subject()
  let finished = process.new_subject()
  let paused =
    server.ObjectStore(
      fn(key, bytes) {
        opened.pause(entered)
        pend(provider, key, bytes)
        Error(server.Unavailable)
      },
      get(provider, _),
    )
  let _ =
    process.spawn(fn() {
      process.send(finished, server.archive_segment_next(db, paused, 0))
    })
  // The attempt is admitted and the PUT is not sent yet.
  let assert Ok(release) = process.receive(entered, 3000)
  let assert [
    server.WriteAttempt(state: server.InFlight, since_failure_seconds: None, ..),
  ] = attempts(db, session.id)
  assert objects(provider) == [] && puts(provider) == 0
  // The worker has been paused for an hour since admission.
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_write_attempts SET admitted_at=admitted_at-interval '3600 seconds' WHERE session_id=$1",
    )
    |> pog.parameter(pog.text(session.id))
    |> pog.execute(db)
  let assert Ok(_) = server.fence(db, session.id)
  let recipe = fn(limit) {
    server.Eraser(remove(provider, _), fn(attempt) {
      case attempt.state, attempt.since_failure_seconds {
        server.Failed, Some(elapsed) if elapsed >= limit ->
          server.Quiescent("the failure returned long enough ago")
        _, _ -> server.MayPublish
      }
    })
  }
  assert opened.steps(db, recipe(0), session.id, 5) == server.AwaitingWriters(1)
  // The worker resumes after the fence and sends the PUT it had admitted.
  process.send(release, Nil)
  let assert Ok(Error(server.StoreUnanswered(..))) =
    process.receive(finished, 3000)
  assert puts(provider) == 1
  // The two clocks differ: an hour since admission, moments since the failure.
  let assert [
    server.WriteAttempt(
      state: server.Failed,
      since_admission_seconds: admitted,
      since_failure_seconds: Some(failed),
      ..,
    ),
  ] = attempts(db, session.id)
  assert admitted >= 3600 && failed < 600
  assert publish_pending(provider) == 1
  // A 900 second provider bound has not elapsed since the failure, though
  // far more than 900 seconds have passed since admission.
  assert opened.steps(db, recipe(900), session.id, 5)
    == server.AwaitingWriters(1)
  assert list.length(objects(provider)) == 1
  opened.erase(db, recipe(0), session.id)
  assert objects(provider) == []
  Nil
}

fn directory_quiescence_follows_returned_failures() -> Nil {
  // The directory adapter finishes writes inside the calling process, so a
  // returned failure is quiescent and a call that never returned is not.
  let at = fn(state) {
    server.WriteAttempt(
      id: 1,
      session_id: "s",
      object_key: "k",
      state: state,
      basis: None,
      since_admission_seconds: 0,
      since_failure_seconds: None,
    )
  }
  let assert server.Quiescent(_) = directory.quiesced(at(server.Failed))
  let assert server.MayPublish = directory.quiesced(at(server.InFlight))
  Nil
}

// Elapsed time never rounds up: 899.6 seconds is 899, so a 900 second bound
// has not yet passed.
fn elapsed_time_is_floored(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "floored-time")
  let assert Error(_) = server.archive_segment_next(db, uncertain(provider), 0)
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_write_attempts SET admitted_at=clock_timestamp()-interval '899.6 seconds', failed_at=clock_timestamp()-interval '899.6 seconds' WHERE session_id=$1",
    )
    |> pog.parameter(pog.text(session.id))
    |> pog.execute(db)
  let assert [
    server.WriteAttempt(
      since_admission_seconds: 899,
      since_failure_seconds: Some(899),
      ..,
    ),
  ] = attempts(db, session.id)
  // Leave no pending plan for the global archive worker of later checks.
  let assert Ok(_) = server.fence(db, session.id)
  opened.erase(db, proven(provider), session.id)
  Nil
}

// A schema from before write attempts cannot be adopted in place: migrate must
// refuse it before changing anything.
fn legacy_schema_is_refused(db: pog.Connection) -> Nil {
  let exists = fn(tx, name) {
    let assert Ok(returned) =
      pog.query("SELECT to_regclass($1) IS NOT NULL")
      |> pog.parameter(pog.text(name))
      |> pog.returning(decode.field(0, decode.bool, decode.success))
      |> pog.execute(tx)
    returned.rows == [True]
  }
  let assert Error(pog.TransactionRolledBack(Nil)) =
    pog.transaction(db, fn(tx) {
      let exec = fn(sql) {
        let assert Ok(_) = pog.query(sql) |> pog.execute(tx)
        Nil
      }
      exec("CREATE SCHEMA legacy_check")
      exec("SET LOCAL search_path TO legacy_check")
      exec(
        "CREATE TABLE retrace_tombstones (session_id text PRIMARY KEY, fenced_at timestamptz NOT NULL DEFAULT now(), reconciled_at timestamptz)",
      )
      let assert Error(server.UnsupportedSchema(_)) = server.migrate(tx)
      assert !exists(tx, "retrace_write_attempts")
      assert !exists(tx, "retrace_sessions")
      Error(Nil)
    })
  Nil
}

/// Run a host transaction whose view of the database is older than `meanwhile`.
fn with_older_view(
  db: pog.Connection,
  isolation: String,
  meanwhile: fn() -> Nil,
  work: fn(pog.Connection) -> a,
) -> a {
  let assert Ok(value) =
    pog.transaction(db, fn(tx) {
      let assert Ok(_) =
        pog.query("SET TRANSACTION ISOLATION LEVEL " <> isolation)
        |> pog.execute(tx)
      let assert Ok(_) =
        pog.query("SELECT count(*) FROM retrace_sessions") |> pog.execute(tx)
      meanwhile()
      Ok(work(tx))
    })
  value
}

// The host's transaction does not see a batch that was archived after its first
// statement. Its fence must still lead to the deletion of that object.
fn fence_from_an_older_view_loses_no_object(db: pog.Connection) -> Nil {
  list.each(["READ COMMITTED", "REPEATABLE READ", "SERIALIZABLE"], fn(level) {
    let provider = provider()
    let #(wire.Grant(session:, ..), _) = admitted(db, "older-view")
    let assert Ok(_) =
      with_older_view(
        db,
        level,
        fn() {
          let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
            server.archive_segment_next(db, accepting(provider), 0)
          Nil
        },
        server.fence_in_transaction(_, session.id),
      )
    assert list.length(objects(provider)) == 1
    opened.erase(db, unproven(provider), session.id)
    assert objects(provider) == []
  })
}

// A host transaction with an older view does not see the fence, so its batch is
// accepted as if it came before. The erasure waits for it and removes it too.
fn accept_from_an_older_view_is_erased(db: pog.Connection) -> Nil {
  let eraser = unproven(provider())
  let #(grant, recorder) = admitted(db, "older-accept")
  let id = grant.session.id
  let checkpoint = retrace.checkpoint(recorder, "0")
  let assert Ok(#(_, entry)) =
    retrace.record(recorder, wire.Event("Add", "late"), 5)
  let upload =
    wire.Upload(grant.token, wire.Batch(grant.session, checkpoint, [entry]))
  let finished = process.new_subject()
  with_older_view(
    db,
    "REPEATABLE READ",
    fn() {
      let assert Ok(_) = server.fence(db, id)
      Nil
    },
    fn(tx) {
      let assert Ok(_) = server.accept_in_transaction(tx, upload)
      process.spawn(fn() {
        process.send(finished, server.erase(db, eraser, id))
      })
      wait_for_lock_waiter(db, 300)
    },
  )
  assert process.receive(finished, 3000) == Ok(Ok(Some(server.Erased)))
  let assert Ok(chunks) =
    pog.query("SELECT 1 FROM retrace_chunks WHERE session_id=$1")
    |> pog.parameter(pog.text(id))
    |> pog.execute(db)
  assert chunks.count == 0
}

fn archive_everything(db: pog.Connection) -> Nil {
  case server.archive_next(db, accepting(provider())) {
    Ok(Some(_)) -> archive_everything(db)
    result -> {
      let assert Ok(None) = result
      Nil
    }
  }
}

// A database can make REPEATABLE READ its default. A worker that waited for the
// fence must still see it, and must not upload after the keys were listed.
fn database_default_isolation_admits_no_late_upload(db: pog.Connection) -> Nil {
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(process.new_name("repeatable"), url)
  let assert Ok(started) =
    config
    |> pog.connection_parameter(
      "default_transaction_isolation",
      "repeatable read",
    )
    |> pog.start
  // `archive_next` takes any session, so batches of earlier checks go first.
  archive_everything(db)
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "default-isolation")
  let finished = process.new_subject()
  let assert Ok(_) =
    pog.transaction(db, fn(tx) {
      let assert Ok(_) = server.fence_in_transaction(tx, session.id)
      process.spawn(fn() {
        process.send(
          finished,
          server.archive_next(started.data, accepting(provider)),
        )
      })
      wait_for_lock_waiter(db, 300)
      Ok(Nil)
    })
  let assert Ok(_) = process.receive(finished, 3000)
  assert puts(provider) == 0
  opened.erase(db, unproven(provider), session.id)
}

// The documented runtime privileges are enough, and the attempt sequence is
// one of them.
fn restricted_runtime_role(db: pog.Connection) -> Nil {
  let exec = fn(sql) {
    let assert Ok(_) = pog.query(sql) |> pog.execute(db)
    Nil
  }
  exec(
    "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='retrace_runtime') THEN CREATE ROLE retrace_runtime LOGIN; END IF; END $$",
  )
  exec(
    "GRANT SELECT,INSERT,UPDATE,DELETE ON retrace_tombstones,retrace_deletion_objects,retrace_sessions,retrace_chunks,retrace_archive_objects,retrace_archive_deferrals,retrace_archive_turns,retrace_write_attempts TO retrace_runtime",
  )
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) =
    pog.url_config(
      process.new_name("restricted"),
      string.replace(url, "retrace@", "retrace_runtime@"),
    )
  let assert Ok(started) = pog.start(config)
  let runtime = started.data
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "restricted-runtime")
  // Without sequence USAGE the attempt cannot be admitted.
  let assert Error(server.DatabaseFailed(_)) =
    server.archive_segment_next(runtime, accepting(provider), 0)
  exec(
    "GRANT USAGE ON SEQUENCE retrace_write_attempts_attempt_id_seq TO retrace_runtime",
  )
  opened.time_passes(db, 60)
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(runtime, accepting(provider), 0)
  let assert Ok(_) = server.fence(runtime, session.id)
  opened.erase(runtime, proven(provider), session.id)
  assert objects(provider) == []
  Nil
}
