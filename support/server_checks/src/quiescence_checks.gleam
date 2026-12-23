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
import gleam/result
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
  failed_deletion_delays_only_its_session(db)
  idempotent_fence_and_erasure(db)
  rolled_back_fence(db)
  paused_after_admission(db)
  directory_quiescence_follows_returned_failures()
  elapsed_time_is_floored(db)
  legacy_schema_is_refused(db)
  failed_objects_delay_only_themselves(db)
  slow_failures_lose_nothing(db)
  one_pass_is_bounded(db)
  another_worker_finishes_first(db)
  new_fences_do_not_starve_a_failed_session(db)
  every_kind_of_session_gets_its_turn(db)
  outage_leaves_finished_erasures_finished(db)
  slow_repeat_leaves_a_newer_finish(db)
  fence_from_an_older_view_loses_no_object(db)
  key_missing_from_a_finished_erasure_is_found(db)
  accept_from_an_older_view_is_erased(db)
  database_default_isolation_admits_no_late_upload(db)
  restricted_runtime_role(db)
  io.println(
    "PASS uncertain PUT keeps erasure incomplete until the host proves quiescence, dead and paused workers, multiple attempts and keys, failed deletion that delays only its own object, slow failures that lose nothing, a bounded pass, two workers on one session, a failed session that keeps its turn, finished erasures that an outage or a slow repeat leaves finished, host transactions with an older view, a missing key found again, idempotence, caller rollback, a worker paused after admission, host policy over time since failure, floored elapsed time, refusal of a legacy schema and a restricted runtime role",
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

/// The old signal a host polled. It means definitive completion only.
fn reconciled(db: pog.Connection, id: String) -> Bool {
  let assert Ok(returned) =
    pog.query(
      "SELECT reconciled_at IS NOT NULL FROM retrace_tombstones WHERE session_id=$1",
    )
    |> pog.parameter(pog.text(id))
    |> pog.returning(decode.field(0, decode.bool, decode.success))
    |> pog.execute(db)
  let assert [flag] = returned.rows
  flag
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
  let assert Error(server.Storage(server.Unavailable)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  assert objects(provider) == []
  // The failed return is recorded as a fact and is not proof of quiescence.
  let assert [server.WriteAttempt(state: server.Failed, ..)] =
    attempts(db, session.id)
  let assert Ok(_) = server.fence(db, session.id)
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, unproven(provider), session.id)
  assert !reconciled(db, session.id)
  assert publish_pending(provider) == 1
  assert list.length(objects(provider)) == 1
  // The late PUT landed after that DELETE, and erasure is still not complete.
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, unproven(provider), session.id)
  assert !reconciled(db, session.id)
  assert list.length(objects(provider)) == 1
  let assert Ok(Some(server.AwaitingWriters(1))) =
    server.erasure_status(db, session.id)
  // The host later proves quiescence; the next pass records its basis and
  // deletes the late object.
  opened.erase(db, proven(provider), session.id)
  assert objects(provider) == []
  assert reconciled(db, session.id)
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
  let assert Ok(True) = server.archive_segment_next(db, accepting(provider), 0)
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
  let assert Ok(server.Erased) = server.erase(db, eraser, session.id)
  let assert Error(Nil) = process.receive(asked, 0)
  assert objects(provider) == []
  assert reconciled(db, session.id)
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
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, unproven(provider), session.id)
  assert publish_pending(provider) == 1
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, unproven(provider), session.id)
  opened.erase(db, proven(provider), session.id)
  assert objects(provider) == []
  Nil
}

fn paused_worker_after_fence(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "paused-worker")
  let assert Error(server.Storage(server.Unavailable)) =
    server.archive_segment_next(db, uncertain(provider), 0)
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
  let assert Ok(Error(server.Deleted)) = process.receive(result, 3000)
  assert puts(provider) == first
  let assert Ok(False) = server.archive_segment_next(db, uncertain(provider), 0)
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
  let assert Ok(True) = server.archive_segment_next(db, accepting(provider), 0)
  let recorder = admit(db, grant, recorder)
  let assert Ok(True) = server.archive_segment_next(db, accepting(provider), 0)
  let _ = admit(db, grant, recorder)
  let assert Error(server.Storage(_)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  let assert Error(server.Storage(_)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  assert list.length(objects(provider)) == 2
  let assert Ok(_) = server.fence(db, session.id)
  let assert Ok(server.AwaitingWriters(2)) =
    server.erase(db, unproven(provider), session.id)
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
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, oldest_only, session.id)
  assert list.length(objects(provider)) == 1
  opened.erase(db, proven(provider), session.id)
  assert objects(provider) == []
  Nil
}

fn failed_deletion_is_retryable(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "failed-delete")
  let assert Ok(True) = server.archive_segment_next(db, accepting(provider), 0)
  let assert Ok(_) = server.fence(db, session.id)
  let failing =
    server.Eraser(fn(_) { Error(server.Unavailable) }, fn(_) {
      server.MayPublish
    })
  let assert Error(server.Storage(server.Unavailable)) =
    server.erase(db, failing, session.id)
  assert !reconciled(db, session.id)
  let assert Ok(Some(server.Erasing)) = server.erasure_status(db, session.id)
  assert list.length(objects(provider)) == 1
  opened.erase(db, unproven(provider), session.id)
  assert objects(provider) == []
  Nil
}

// One object that cannot be deleted must not keep other recordings from being
// erased: a pass that fails still gives up its turn.
fn failed_deletion_delays_only_its_session(db: pog.Connection) -> Nil {
  let provider = provider()
  let fenced = fn(label) {
    let #(wire.Grant(session:, ..), _) = admitted(db, label)
    let assert Ok(True) =
      server.archive_segment_next(db, accepting(provider), 0)
    let assert Ok(_) = server.fence(db, session.id)
    session.id
  }
  let undeletable = fenced("undeletable")
  let healthy = [fenced("healthy"), fenced("healthy")]
  let refusing =
    server.Eraser(
      fn(key) {
        case string.contains(key, undeletable) {
          True -> Error(server.Unavailable)
          False -> remove(provider, key)
        }
      },
      fn(_) { server.MayPublish },
    )
  // Earlier checks leave fenced sessions behind, so allow each of them a turn.
  let results =
    list.map(list.repeat(Nil, 20), fn(_) {
      server.erase_next(db, refusing, 3600)
    })
  assert list.contains(results, Error(server.Storage(server.Unavailable)))
  assert list.map(healthy, server.erasure_status(db, _))
    == [Ok(Some(server.Erased)), Ok(Some(server.Erased))]
  let assert Ok(Some(server.Erasing)) = server.erasure_status(db, undeletable)
  opened.erase(db, unproven(provider), undeletable)
  assert objects(provider) == []
  Nil
}

fn idempotent_fence_and_erasure(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "idempotent")
  let assert Ok(True) = server.archive_segment_next(db, accepting(provider), 0)
  let assert Ok(_) = server.fence(db, session.id)
  let assert Ok(_) = server.fence(db, session.id)
  opened.erase(db, unproven(provider), session.id)
  let assert Ok(_) = server.fence(db, session.id)
  let assert Ok(server.Erased) =
    server.erase(db, unproven(provider), session.id)
  let assert Ok(server.Erased) =
    server.erase(db, unproven(provider), session.id)
  let assert Ok(Some(server.Erased)) = server.erasure_status(db, session.id)
  assert list.length(attempts(db, session.id)) == 1
  let assert Ok(False) = server.archive_segment_next(db, accepting(provider), 0)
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
  let assert Ok(True) = server.archive_segment_next(db, accepting(provider), 0)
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
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, recipe(0), session.id)
  // The worker resumes after the fence and sends the PUT it had admitted.
  process.send(release, Nil)
  let assert Ok(Error(server.Storage(server.Unavailable))) =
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
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, recipe(900), session.id)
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

// A fenced session whose chunks list this many object keys.
fn fenced_with(db: pog.Connection, label: String, objects: Int) -> String {
  let grant = opened.grant(db, label)
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  let _ = opened.append(db, grant, recorder, objects, 1, "1")
  let assert Ok(_) = server.fence(db, grant.session.id)
  grant.session.id
}

fn deleted_keys(db: pog.Connection, id: String) -> List(String) {
  let assert Ok(returned) =
    pog.query(
      "SELECT object_key FROM retrace_deletion_objects WHERE session_id=$1 AND deleted_at IS NOT NULL",
    )
    |> pog.parameter(pog.text(id))
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(db)
  returned.rows
}

// More undeletable objects than one pass takes, and an upload of unknown
// outcome: every other object still goes, and the host's proof is kept.
fn failed_objects_delay_only_themselves(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "uncertain-upload")
  let assert Error(server.Storage(server.Unavailable)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  let assert Ok(_) = server.fence(db, session.id)
  let refusing =
    server.Eraser(
      fn(_) { Error(server.Unavailable) },
      proven(provider).quiesced,
    )
  let assert Error(server.Storage(server.Unavailable)) =
    server.erase(db, refusing, session.id)
  let assert [server.WriteAttempt(state: server.Quiesced, ..)] =
    attempts(db, session.id)
  opened.erase(db, proven(provider), session.id)

  let id = fenced_with(db, "undeletable-objects", 20)
  let assert Ok(keys) =
    pog.query(
      "SELECT object_key FROM retrace_chunks WHERE session_id=$1 ORDER BY object_key",
    )
    |> pog.parameter(pog.text(id))
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(db)
  let bad = list.take(keys.rows, 9)
  let eraser =
    server.Eraser(
      fn(key) {
        case list.contains(bad, key) {
          True -> Error(server.Unavailable)
          False -> Ok(Nil)
        }
      },
      fn(_) { server.MayPublish },
    )
  list.each(list.repeat(Nil, 60), fn(_) { server.erase(db, eraser, id) })
  assert list.sort(deleted_keys(db, id), string.compare)
    == list.drop(keys.rows, 9)
  opened.erase(db, unproven(provider), id)
}

// The database pool drops a connection held for 5 seconds, which is also how
// long the S3 adapter waits. A slow host and a slow failed delete must lose
// neither the host's proof nor any deletion that worked.
fn slow_failures_lose_nothing(db: pog.Connection) -> Nil {
  let provider = provider()
  let grant = opened.grant(db, "slow-failure")
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  let _ = opened.append(db, grant, recorder, 5, 1, "1")
  let id = grant.session.id
  let assert Error(server.Storage(server.Unavailable)) =
    server.archive_segment_next(db, uncertain(provider), 0)
  let assert Ok(_) = server.fence(db, id)
  let removed = process.new_subject()
  let eraser =
    server.Eraser(
      fn(key) {
        case string.contains(key, "/segments/") {
          True -> {
            process.sleep(5200)
            Error(server.Unavailable)
          }
          False -> {
            process.send(removed, key)
            Ok(Nil)
          }
        }
      },
      fn(_) {
        process.sleep(5200)
        server.Quiescent("check: provider confirmed")
      },
    )
  assert server.erase(db, eraser, id)
    == Error(server.Storage(server.Unavailable))
  let assert [server.WriteAttempt(state: server.Quiesced, ..)] =
    attempts(db, id)
  assert list.sort(deleted_keys(db, id), string.compare)
    == list.sort(received(removed, []), string.compare)
  opened.erase(db, proven(provider), id)
}

fn received(subject: process.Subject(a), found: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> received(subject, [value, ..found])
    Error(_) -> found
  }
}

// A pass tries at most eight keys, starts no delete after 5 seconds, and
// returns the first of its errors.
fn one_pass_is_bounded(db: pog.Connection) -> Nil {
  let id = fenced_with(db, "bounded-pass", 12)
  let tried = process.new_subject()
  let failing = fn(wait) {
    server.Eraser(
      fn(key) {
        process.sleep(wait)
        process.send(tried, key)
        Error(server.InvalidObject)
      },
      fn(_) { server.MayPublish },
    )
  }
  let assert Error(_) = server.erase(db, failing(0), id)
  assert list.length(received(tried, [])) == 8
  let assert Error(_) = server.erase(db, failing(5200), id)
  assert list.length(received(tried, [])) == 1

  let errors = process.new_subject()
  process.send(errors, server.Missing)
  let distinct =
    server.Eraser(
      fn(_) {
        Error(process.receive(errors, 0) |> result.unwrap(server.Unavailable))
      },
      fn(_) { server.MayPublish },
    )
  assert server.erase(db, distinct, id) == Error(server.Storage(server.Missing))
  opened.erase(db, unproven(provider()), id)
}

// While one worker waits for its delete, another finishes the whole session.
// The first worker's late result changes nothing, whether it worked or failed.
fn another_worker_finishes_first(db: pog.Connection) -> Nil {
  let other = unproven(provider())
  list.each([Ok(Nil), Error(server.Unavailable)], fn(late) {
    let id = fenced_with(db, "two-workers", 3)
    let eraser =
      server.Eraser(
        fn(_) {
          assert server.erase(db, other, id) == Ok(server.Erased)
          late
        },
        fn(_) { server.MayPublish },
      )
    assert server.erase(db, eraser, id)
      == late
      |> result.map_error(server.Storage)
      |> result.replace(server.Erased)
    assert server.erasure_status(db, id) == Ok(Some(server.Erased))
  })
}

fn new_fences_do_not_starve_a_failed_session(db: pog.Connection) -> Nil {
  let id = fenced_with(db, "failed-session", 1)
  let turns = process.new_subject()
  let eraser =
    server.Eraser(
      fn(key) {
        case string.contains(key, id) {
          True -> {
            process.send(turns, Nil)
            Error(server.Unavailable)
          }
          False -> Ok(Nil)
        }
      },
      fn(_) { server.MayPublish },
    )
  let assert Error(_) = server.erase(db, eraser, id)
  let assert Ok(Nil) = process.receive(turns, 0)
  list.each(list.repeat(Nil, 30), fn(_) {
    let _ = fenced_with(db, "new-request", 1)
    let _ = server.erase_next(db, eraser, 3600)
    time_passes(db, 10)
  })
  assert process.receive(turns, 0) == Ok(Nil)
  assert process.receive(turns, 0) == Ok(Nil)
  opened.erase(db, unproven(provider()), id)
}

fn time_passes(db: pog.Connection, seconds: Int) -> Nil {
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_tombstones SET fenced_at=fenced_at-($1*interval '1 second'),checked_at=checked_at-($1*interval '1 second'),reconciled_at=reconciled_at-($1*interval '1 second')",
    )
    |> pog.parameter(pog.int(seconds))
    |> pog.execute(db)
  Nil
}

// Sessions that cannot finish and finished ones that are due for a repeat both
// get turns, however often the host calls.
fn every_kind_of_session_gets_its_turn(db: pog.Connection) -> Nil {
  let eraser = unproven(provider())
  list.each([0, 10, 60, 300], fn(seconds_between_calls) {
    let finished =
      list.map([1, 2, 3], fn(_) {
        let id = fenced_with(db, "due-for-repeat", 1)
        opened.erase(db, eraser, id)
        id
      })
    let stuck =
      list.map([1, 2, 3, 4, 5, 6], fn(_) {
        let #(wire.Grant(session:, ..), _) = admitted(db, "cannot-finish")
        let assert Error(_) =
          server.archive_segment_next(db, uncertain(provider()), 0)
        let assert Ok(_) = server.fence(db, session.id)
        session.id
      })
    time_passes(db, 7200)
    // Earlier checks leave finished sessions behind, and each takes a turn.
    let turns =
      list.map(list.repeat(Nil, 500), fn(_) {
        let assert Ok(Some(#(id, _))) = server.erase_next(db, eraser, 3600)
        time_passes(db, seconds_between_calls)
        id
      })
    assert list.all(finished, list.contains(turns, _))
    assert list.all(stuck, list.contains(turns, _))
    list.each(stuck, opened.erase(db, proven(provider()), _))
  })
}

// The repeat deletes of a finished session fail during an outage. That must not
// reopen the deletion request.
fn outage_leaves_finished_erasures_finished(db: pog.Connection) -> Nil {
  let id = fenced_with(db, "finished", 3)
  opened.erase(db, unproven(provider()), id)
  let down =
    server.Eraser(fn(_) { Error(server.Unavailable) }, fn(_) {
      server.MayPublish
    })
  let assert Error(server.Storage(server.Unavailable)) =
    server.erase(db, down, id)
  assert server.erasure_status(db, id) == Ok(Some(server.Erased))

  // Repeating until Erased deletes every object again, over several passes.
  let id = fenced_with(db, "repeated", 10)
  opened.erase(db, unproven(provider()), id)
  let again = process.new_subject()
  let repeating =
    server.Eraser(
      fn(key) {
        process.send(again, key)
        Ok(Nil)
      },
      fn(_) { server.MayPublish },
    )
  assert server.erase(db, repeating, id) == Ok(server.Erasing)
  opened.erase(db, repeating, id)
  assert list.length(list.unique(received(again, []))) == 10
  assert server.erase(db, repeating, "never-fenced") == Error(server.Conflict)
}

// A slow repeat that ends after another repeat finished must not reopen the
// session, also with more objects than one pass takes.
fn slow_repeat_leaves_a_newer_finish(db: pog.Connection) -> Nil {
  let id = fenced_with(db, "slow-repeat", 10)
  let quick = unproven(provider())
  opened.erase(db, quick, id)
  let first = process.new_subject()
  process.send(first, Nil)
  let slow =
    server.Eraser(
      fn(_) {
        case process.receive(first, 0) {
          Ok(_) -> {
            assert server.erase(db, quick, id) == Ok(server.Erasing)
            opened.erase(db, quick, id)
          }
          Error(_) -> Nil
        }
        Ok(Nil)
      },
      fn(_) { server.MayPublish },
    )
  assert server.erase(db, slow, id) == Ok(server.Erased)
  assert server.erasure_status(db, id) == Ok(Some(server.Erased))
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
          let assert Ok(True) =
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

// An earlier version could finish an erasure without listing every key. The
// next repeat finds the key through its upload, and says that it is not done.
fn key_missing_from_a_finished_erasure_is_found(db: pog.Connection) -> Nil {
  let provider = provider()
  let #(wire.Grant(session:, ..), _) = admitted(db, "missing-key")
  let assert Ok(True) = server.archive_segment_next(db, accepting(provider), 0)
  let assert [key] = objects(provider)
  let assert Ok(_) = server.fence(db, session.id)
  opened.erase(db, unproven(provider), session.id)
  publish(provider, key, <<>>)
  let assert Ok(_) =
    pog.query("DELETE FROM retrace_deletion_objects WHERE object_key=$1")
    |> pog.parameter(pog.text(key))
    |> pog.execute(db)
  let down =
    server.Eraser(fn(_) { Error(server.Unavailable) }, fn(_) {
      server.MayPublish
    })
  let assert Error(_) = server.erase(db, down, session.id)
  assert server.erasure_status(db, session.id) == Ok(Some(server.Erasing))
  opened.erase(db, unproven(provider), session.id)
  assert objects(provider) == []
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
  assert process.receive(finished, 3000) == Ok(Ok(server.Erased))
  let assert Ok(chunks) =
    pog.query("SELECT 1 FROM retrace_chunks WHERE session_id=$1")
    |> pog.parameter(pog.text(id))
    |> pog.execute(db)
  assert chunks.count == 0
}

fn archive_everything(db: pog.Connection) -> Nil {
  case server.archive_next(db, accepting(provider())) {
    Ok(True) -> archive_everything(db)
    result -> {
      let assert Ok(False) = result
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
    "GRANT SELECT,INSERT,UPDATE,DELETE ON retrace_tombstones,retrace_deletion_objects,retrace_sessions,retrace_chunks,retrace_archive_objects,retrace_archive_deferrals,retrace_write_attempts TO retrace_runtime",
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
  let assert Error(server.Database(_)) =
    server.archive_segment_next(runtime, accepting(provider), 0)
  exec(
    "GRANT USAGE ON SEQUENCE retrace_write_attempts_attempt_id_seq TO retrace_runtime",
  )
  let assert Ok(True) =
    server.archive_segment_next(runtime, accepting(provider), 0)
  let assert Ok(_) = server.fence(runtime, session.id)
  opened.erase(runtime, proven(provider), session.id)
  assert objects(provider) == []
  Nil
}
