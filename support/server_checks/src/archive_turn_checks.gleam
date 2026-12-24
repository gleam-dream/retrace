//// Turns of archiving: whose turn is next, and what the failure of one session
//// leaves alone. Objects are files, and a check wraps the store to make it fail.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import opened
import pog
import retrace
import retrace/wire
import retrace_server as server
import retrace_server/directory

type Archive =
  fn(server.ObjectStore) -> Result(Option(server.Archival), server.WorkerError)

pub fn run(db: pog.Connection, root: String) -> Nil {
  let store = directory.store(root)
  let eraser = server.Eraser(directory.remove(root, _), directory.quiesced)
  let batch = server.archive_next(db, _)
  let segment = server.archive_segment_next(db, _, 0)
  // Sessions of other checks must not get the turns below, nor these sessions
  // the turns of later checks.
  fence_all(db)
  // Segments first: a batch that `archive_next` archived is work for a segment.
  list.each([segment, batch], fn(archive) {
    failing_session_delays_only_itself(db, store, archive)
    result_names_the_session(db, store, archive)
    recovered_session_is_archived_after_its_wait(db, store, archive)
    wait_grows_to_an_hour(db, store, archive)
    active_recording_gets_its_turns(db, store, archive)
    two_workers_take_two_sessions(db, store, archive)
    lost_choice_takes_the_next_session(db, store, archive)
    open_upload_does_not_delay_the_others(db, store, archive)
    session_being_deleted_is_skipped(db, store, archive)
    chosen_session_stays_until_its_claim(db, store, eraser, archive)
    turn_does_not_fail_a_host_transaction(db, store, archive)
  })
  fence_all(db)
  damaged_segment_does_not_keep_batches_in_the_database(db, store)
  // Its damaged session would be due again in the checks below.
  fence_all(db)
  late_publication_loses_no_batch(db, store, eraser)
  changed_session_is_due_again_at_once(db, store)
  crashing_read_names_its_object(db, store)
  unfinished_plan_does_not_wait_for_an_idle_session(db, store)
  fence_all(db)
  io.println(
    "PASS archive turns: a failing session is tried once and holds back nobody, results that name the session, recovery after the wait, waits from a minute to an hour, an active recording among new sessions, two workers, a choice that another worker took, an upload in an open host transaction, a deletion that is not committed yet, a deletion between the choice and the claim, a host transaction at repeatable read, separate turns for batches and segments, a publication after another worker's, a session that changed during its turn, a read that crashes and an unfinished plan of an active session",
  )
}

fn fence_all(db: pog.Connection) -> Nil {
  let assert Ok(ids) =
    pog.query("SELECT id FROM retrace_sessions")
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(db)
  list.each(ids.rows, fn(id) {
    let assert Ok(_) = server.fence(db, id)
  })
}

/// Call until nothing is due.
fn drain(
  archive: Archive,
  store: server.ObjectStore,
) -> List(Result(server.Archival, server.WorkerError)) {
  drain_within(archive, store, 300)
}

fn drain_within(
  archive: Archive,
  store: server.ObjectStore,
  most: Int,
) -> List(Result(server.Archival, server.WorkerError)) {
  case archive(store) {
    _ if most == 0 -> panic as "archiving always finds something due"
    Ok(None) -> []
    Ok(Some(turn)) -> [Ok(turn), ..drain_within(archive, store, most - 1)]
    Error(error) -> [Error(error), ..drain_within(archive, store, most - 1)]
  }
}

/// A session with one batch.
fn recording(db: pog.Connection) -> #(wire.Grant, retrace.Recorder) {
  let grant = opened.grant(db, "archive-turns")
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  #(grant, add_batch(db, grant, recorder))
}

fn add_batch(
  db: pog.Connection,
  grant: wire.Grant,
  recorder: retrace.Recorder,
) -> retrace.Recorder {
  opened.append(db, grant, recorder, 1, 1, "1").0
}

fn session(db: pog.Connection) -> String {
  recording(db).0.session.id
}

/// A store that answers uploads for this session with an error.
fn failing(
  store: server.ObjectStore,
  id: String,
  error: server.StorageError,
) -> server.ObjectStore {
  server.ObjectStore(..store, put: fn(key, bytes) {
    case string.contains(key, id) {
      True -> Error(error)
      False -> store.put(key, bytes)
    }
  })
}

fn exec(db: pog.Connection, sql: String, id: String) -> Nil {
  let assert Ok(_) =
    pog.query(sql) |> pog.parameter(pog.text(id)) |> pog.execute(db)
  Nil
}

fn archived(id: String) -> Result(server.Archival, server.WorkerError) {
  Ok(server.Archival(id, server.BatchesArchived))
}

/// How many uploads of this session were admitted.
fn attempts(db: pog.Connection, id: String) -> Int {
  let assert Ok(found) = server.write_attempts(db, id, 100)
  list.length(found)
}

// The failing session was there first. It is tried once in all these calls, and
// the healthy sessions are archived.
fn failing_session_delays_only_itself(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  list.each([server.Unavailable, server.Refused], fn(error) {
    let bad = session(db)
    let healthy = [session(db), session(db)]
    let refusing = failing(store, bad, error)
    let turns = list.map(list.repeat(Nil, 8), fn(_) { archive(refusing) })
    assert list.drop(turns, 1)
      == list.append(
        list.map(healthy, fn(id) {
          Ok(Some(server.Archival(id, server.BatchesArchived)))
        }),
        list.repeat(Ok(None), 5),
      )
    assert attempts(db, bad) == 1
    opened.time_passes(db, 60)
    assert drain(archive, store) == [archived(bad)]
  })
}

// Every result names its session: refused, unanswered, damaged and fenced.
fn result_names_the_session(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let id = session(db)
  let assert [Ok(server.Archival(named, server.ArchiveRefused(key)))] =
    drain(archive, failing(store, id, server.Refused))
  assert named == id && string.contains(key, id)
  opened.time_passes(db, 60)
  let assert [Error(server.StoreUnanswered(named, same))] =
    drain(archive, failing(store, id, server.Unavailable))
  assert named == id && same == key
  opened.time_passes(db, 60)
  // The session is fenced while its upload is on the way.
  let fencing =
    server.ObjectStore(..store, put: fn(key, bytes) {
      let assert Ok(_) = server.fence(db, id)
      store.put(key, bytes)
    })
  assert drain(archive, fencing)
    == [Ok(server.Archival(id, server.SessionChanged))]
}

fn recovered_session_is_archived_after_its_wait(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let id = session(db)
  let assert [Error(_)] = drain(archive, failing(store, id, server.Unavailable))
  opened.time_passes(db, 50)
  assert drain(archive, store) == []
  opened.time_passes(db, 10)
  assert drain(archive, store) == [archived(id)]
}

// A session whose last batch is ten minutes old waits ten minutes, and one whose
// last batch is a day old waits an hour.
fn wait_grows_to_an_hour(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  list.each([#("10 minutes", 600), #("1 day", 3600)], fn(waits) {
    let #(age, seconds) = waits
    let id = session(db)
    exec(
      db,
      "UPDATE retrace_sessions SET updated_at=now()-interval '"
        <> age
        <> "' WHERE id=$1",
      id,
    )
    let assert [Error(_)] =
      drain(archive, failing(store, id, server.Unavailable))
    opened.time_passes(db, seconds - 10)
    assert drain(archive, store) == []
    opened.time_passes(db, 20)
    assert drain(archive, store) == [archived(id)]
  })
}

// Before each call the recording uploads a batch and a new session arrives, so
// more work comes than the worker can do. The recording still gets its turns.
fn active_recording_gets_its_turns(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let #(_, turns) =
    list.fold(list.repeat(Nil, 60), #(recorder, []), fn(state, _) {
      let recorder = add_batch(db, grant, state.0)
      let _ = session(db)
      let assert Ok(Some(server.Archival(id, server.BatchesArchived))) =
        archive(store)
      #(recorder, [id, ..state.1])
    })
  assert list.count(turns, fn(id) { id == grant.session.id }) >= 8
  let _ = drain(archive, store)
  Nil
}

// While one worker waits for the store, every call of another gets other sessions.
fn two_workers_take_two_sessions(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let first = session(db)
  let second = session(db)
  let entered = process.new_subject()
  let done = process.new_subject()
  let slow =
    server.ObjectStore(..store, put: fn(key, bytes) {
      opened.pause(entered)
      store.put(key, bytes)
    })
  let _ = process.spawn(fn() { process.send(done, archive(slow)) })
  let assert Ok(release) = process.receive(entered, 3000)
  assert drain(archive, store) == [archived(second)]
  process.send(release, Nil)
  assert process.receive(done, 3000)
    == Ok(Ok(Some(server.Archival(first, server.BatchesArchived))))
  assert attempts(db, first) == 1
  // Eight workers that start together upload each of 40 sessions once.
  let ids = list.map(list.repeat(Nil, 40), fn(_) { session(db) })
  list.each(list.repeat(Nil, 8), fn(_) {
    process.spawn(fn() {
      let _ = drain(archive, store)
      process.send(done, Ok(None))
    })
  })
  list.each(list.repeat(Nil, 8), fn(_) {
    let assert Ok(_) = process.receive(done, 10_000)
  })
  assert list.map(ids, attempts(db, _)) == list.repeat(1, 40)
}

// Two workers choose the same session at the same time. The one that comes second
// takes the next session. `None` would say that nothing is due.
fn lost_choice_takes_the_next_session(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let first = session(db)
  let second = session(db)
  let done = process.new_subject()
  let assert Ok(Nil) =
    pog.transaction(db, fn(tx) {
      exec(
        tx,
        "INSERT INTO retrace_archive_turns SELECT $1,kind,now()+interval '1 minute' FROM (VALUES('batch'),('segment')) kinds(kind)",
        first,
      )
      let _ = process.spawn(fn() { process.send(done, archive(store)) })
      // The worker has chosen the first session and waits for this transaction.
      opened.wait_until_blocking(db, tx)
      Ok(Nil)
    })
  assert process.receive(done, 3000)
    == Ok(Ok(Some(server.Archival(second, server.BatchesArchived))))
  opened.time_passes(db, 60)
  assert drain(archive, store) == [archived(first)]
}

// A host uploads a batch in its own transaction, which is still open. A worker
// that takes this session waits for it. Another worker archives the next session.
fn open_upload_does_not_delay_the_others(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let other = session(db)
  let waiting = process.new_subject()
  let done = process.new_subject()
  let assert Ok(#(_, entry)) =
    retrace.record(recorder, wire.Event("Add", "1"), 5)
  let assert Ok(2) =
    pog.transaction(db, fn(tx) {
      let accepted =
        server.accept_in_transaction(
          tx,
          wire.Upload(
            grant.token,
            wire.Batch(grant.session, retrace.checkpoint(recorder, "0"), [entry]),
          ),
        )
      let _ = process.spawn(fn() { process.send(waiting, archive(store)) })
      opened.wait_until_blocking(db, tx)
      let _ = process.spawn(fn() { process.send(done, archive(store)) })
      assert process.receive(done, 2000)
        == Ok(Ok(Some(server.Archival(other, server.BatchesArchived))))
      accepted
    })
  assert process.receive(waiting, 3000)
    == Ok(Ok(Some(server.Archival(grant.session.id, server.BatchesArchived))))
  let _ = drain(archive, store)
  Nil
}

// The rows of a session are deleted, but the transaction is still open. A worker
// takes the next session and does not wait for the end of the deletion.
fn session_being_deleted_is_skipped(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let deleted = session(db)
  let other = session(db)
  let done = process.new_subject()
  let assert Ok(Nil) =
    pog.transaction(db, fn(tx) {
      let assert Ok(_) = server.fence_in_transaction(tx, deleted)
      exec(tx, "DELETE FROM retrace_chunks WHERE session_id=$1", deleted)
      exec(tx, "DELETE FROM retrace_sessions WHERE id=$1", deleted)
      let _ = process.spawn(fn() { process.send(done, archive(store)) })
      assert process.receive(done, 2000)
        == Ok(Ok(Some(server.Archival(other, server.BatchesArchived))))
      Ok(Nil)
    })
  assert drain(archive, store) == []
}

// A worker has chosen a session, and a trigger stops it before it writes the turn.
// Now the session is fenced and erased. The erasure waits for the claim, so the
// claim does not refer to a session that is gone.
fn chosen_session_stays_until_its_claim(
  db: pog.Connection,
  store: server.ObjectStore,
  eraser: server.Eraser,
  archive: Archive,
) -> Nil {
  let erased = session(db)
  let other = session(db)
  let claimed = process.new_subject()
  let erasure = process.new_subject()
  run_sql(
    db,
    "CREATE FUNCTION hold_claim() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN PERFORM pg_advisory_xact_lock_shared(27); RETURN NEW; END'",
  )
  run_sql(
    db,
    "CREATE TRIGGER hold_claim BEFORE INSERT ON retrace_archive_turns FOR EACH ROW EXECUTE FUNCTION hold_claim()",
  )
  let assert Ok(Nil) =
    pog.transaction(db, fn(tx) {
      run_sql(tx, "SELECT 1 FROM pg_advisory_xact_lock(27)")
      let _ = process.spawn(fn() { process.send(claimed, archive(store)) })
      opened.wait_until_blocking(db, tx)
      let assert Ok(_) = server.fence(db, erased)
      let _ =
        process.spawn(fn() {
          process.send(erasure, server.erase(db, eraser, erased))
        })
      wait_until_done_or_blocked(db, erasure, 300)
      Ok(Nil)
    })
  assert process.receive(claimed, 3000)
    == Ok(Ok(Some(server.Archival(erased, server.SessionChanged))))
  assert process.receive(erasure, 3000) == Ok(Ok(Some(server.Erased)))
  run_sql(db, "DROP TRIGGER hold_claim ON retrace_archive_turns")
  run_sql(db, "DROP FUNCTION hold_claim()")
  assert drain(archive, store) == [archived(other)]
}

/// Wait until the erasure has answered, or waits for a lock besides the worker.
/// An answer stays in the mailbox.
fn wait_until_done_or_blocked(
  db: pog.Connection,
  erasure: process.Subject(answer),
  tries: Int,
) -> Nil {
  let assert Ok(blocked) =
    pog.query(
      "SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND cardinality(pg_blocking_pids(pid))>0",
    )
    |> pog.execute(db)
  case process.receive(erasure, 10) {
    Ok(answer) -> process.send(erasure, answer)
    Error(Nil) if blocked.count >= 2 -> Nil
    Error(Nil) if tries == 0 -> panic as "the erasure neither ends nor waits"
    Error(Nil) -> wait_until_done_or_blocked(db, erasure, tries - 1)
  }
}

fn run_sql(db: pog.Connection, sql: String) -> Nil {
  let assert Ok(_) = pog.query(sql) |> pog.execute(db)
  Nil
}

// A turn commits between the first statement of a host's transaction and its
// upload. At repeatable read, a change to the session's row would end it with 40001.
fn turn_does_not_fail_a_host_transaction(
  db: pog.Connection,
  store: server.ObjectStore,
  archive: Archive,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let assert Ok(#(_, entry)) =
    retrace.record(recorder, wire.Event("Add", "1"), 5)
  let upload =
    wire.Upload(
      grant.token,
      wire.Batch(grant.session, retrace.checkpoint(recorder, "0"), [entry]),
    )
  let assert Ok(2) =
    pog.transaction(db, fn(tx) {
      let assert Ok(_) =
        pog.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        |> pog.execute(tx)
      exec(tx, "SELECT 1 FROM retrace_sessions WHERE id=$1", grant.session.id)
      assert drain(archive, store) == [archived(grant.session.id)]
      server.accept_in_transaction(tx, upload)
    })
  assert drain(archive, store) == [archived(grant.session.id)]
}

// The host runs both kinds of turn, segments first. A session has a damaged object
// that no segment can take. Its new batches still leave the database.
fn damaged_segment_does_not_keep_batches_in_the_database(
  db: pog.Connection,
  store: server.ObjectStore,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let id = grant.session.id
  assert drain(server.archive_next(db, _), store) == [archived(id)]
  let assert Ok(_) = store.put(opened.key(grant.session, "0"), <<"damaged">>)
  let _ = add_batch(db, grant, recorder)
  assert drain(server.archive_segment_next(db, _, 0), store)
    == [
      Ok(server.Archival(
        id,
        server.ArchiveDamaged(opened.key(grant.session, "0")),
      )),
    ]
  assert drain(server.archive_next(db, _), store) == [archived(id)]
}

// A worker has read its segment back and stops for longer than the wait. Another
// worker publishes the same plan, a late batch replaces that segment, and the
// replaced object is deleted. The first worker must not point batches at it.
fn late_publication_loses_no_batch(
  db: pog.Connection,
  store: server.ObjectStore,
  eraser: server.Eraser,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let id = grant.session.id
  let recorder = add_batch(db, grant, recorder)
  let archive = server.archive_segment_next(db, _, 0)
  let entered = process.new_subject()
  let done = process.new_subject()
  let slow =
    server.ObjectStore(..store, get: fn(key) {
      let bytes = store.get(key)
      opened.pause(entered)
      bytes
    })
  let _ = process.spawn(fn() { process.send(done, archive(slow)) })
  let assert Ok(release) = process.receive(entered, 3000)
  opened.time_passes(db, 60)
  assert drain(archive, store) == [archived(id)]
  let _ = add_batch(db, grant, recorder)
  assert drain(archive, store) == [archived(id)]
  delete_all(db, eraser)
  process.send(release, Nil)
  assert process.receive(done, 3000)
    == Ok(Ok(Some(server.Archival(id, server.SessionChanged))))
  let assert Ok(batches) = server.read(db, store, id, 0)
  assert list.map(batches, fn(batch) { batch.checkpoint.sequence }) == [0, 1, 2]
}

fn delete_all(db: pog.Connection, eraser: server.Eraser) -> Nil {
  case server.delete_next(db, eraser, 3600) {
    Ok(None) -> Nil
    Ok(Some(_)) -> delete_all(db, eraser)
    Error(_) -> panic as "the store deletes every object"
  }
}

// While a segment turn reads a stored batch, `archive_next` archives the other
// one. The segment turn stops, and the next call builds the segment.
fn changed_session_is_due_again_at_once(
  db: pog.Connection,
  store: server.ObjectStore,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let id = grant.session.id
  assert drain(server.archive_next(db, _), store) == [archived(id)]
  let _ = add_batch(db, grant, recorder)
  let changing =
    server.ObjectStore(..store, get: fn(key) {
      assert server.archive_next(db, store)
        == Ok(Some(server.Archival(id, server.BatchesArchived)))
      store.get(key)
    })
  assert server.archive_segment_next(db, changing, 0)
    == Ok(Some(server.Archival(id, server.SessionChanged)))
  assert drain(server.archive_segment_next(db, _, 0), store) == [archived(id)]
}

// A segment turn reads two stored batches at the same time. The store crashes on
// the second one, with an exception or with its process. The error names that one.
fn crashing_read_names_its_object(
  db: pog.Connection,
  store: server.ObjectStore,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let id = grant.session.id
  let _ = add_batch(db, grant, recorder)
  assert drain(server.archive_next(db, _), store)
    == [archived(id), archived(id)]
  let second = opened.key(grant.session, "1")
  let crashes = [
    fn() { panic as "the store crashed" },
    fn() { process.kill(process.self()) },
  ]
  list.each(crashes, fn(crash) {
    let crashing =
      server.ObjectStore(..store, get: fn(key) {
        case key == second {
          True -> crash()
          False -> Nil
        }
        store.get(key)
      })
    assert drain(server.archive_segment_next(db, _, 0), crashing)
      == [Error(server.StoreUnanswered(id, second))]
    opened.time_passes(db, 60)
  })
  assert drain(server.archive_segment_next(db, _, 0), store) == [archived(id)]
}

// The upload of a segment failed, and the recording went on. The next turn
// publishes that segment, although the session is not idle.
fn unfinished_plan_does_not_wait_for_an_idle_session(
  db: pog.Connection,
  store: server.ObjectStore,
) -> Nil {
  let #(grant, recorder) = recording(db)
  let id = grant.session.id
  let assert [Error(server.StoreUnanswered(..))] =
    drain(
      server.archive_segment_next(db, _, 0),
      failing(store, id, server.Unavailable),
    )
  let _ = add_batch(db, grant, recorder)
  opened.time_passes(db, 60)
  assert drain(server.archive_segment_next(db, _, 3600), store)
    == [archived(id)]
}
