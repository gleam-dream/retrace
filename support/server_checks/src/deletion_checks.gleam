//// Turns of deletion: what one call does, who goes next, and what a failure of
//// one item leaves alone. The store and the host are functions of each check.

import envoy
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import opened
import pog
import released_schema
import retrace
import retrace/wire
import retrace_server as server

pub fn run(db: pog.Connection, store: server.ObjectStore) -> Nil {
  // Earlier checks leave open uploads and objects that are due later. Finish
  // them, so that every turn below belongs to a check in this module.
  time_passes(db, 7200)
  drain(
    db,
    server.Eraser(fn(_) { Ok(Nil) }, fn(_) {
      server.Quiescent("the earlier checks have ended")
    }),
  )
  rows_go_in_bounded_steps(db)
  keys_are_listed_in_bounded_steps(db)
  rows_do_not_wait_for_due_objects(db)
  fences_without_a_session_leave_the_queue(db)
  object_deleted_before_the_fence_is_repeated(db)
  session_fenced_before_its_open_commits_is_erased(db)
  one_session_is_found_by_an_index(db)
  failed_objects_delay_only_themselves(db)
  slow_answers_lose_nothing(db)
  two_workers_finish_together(db)
  rows_of_new_requests_do_not_starve_objects(db)
  neither_new_requests_nor_failures_starve_the_other(db)
  erased_is_final(db)
  replaced_objects_of_a_live_recording(db, store)
  refused_upload_is_over(db)
  fenced_again_repeats(db)
  released_database_is_upgraded(store)
  io.println(
    "PASS deletion turns: bounded row steps, rows that go while many objects fail, fences without a session, one object per call, failed and slow objects that delay only themselves, two workers, fair turns, an erasure that stays finished through an outage and a second migrate, replaced objects, a refused upload, a repeat on demand and the upgrade from 0.2.0",
  )
}

fn removing(
  remove: fn(String) -> Result(Nil, server.StorageError),
) -> server.Eraser {
  server.Eraser(remove, fn(_) { server.MayPublish })
}

/// Call `delete_next` until nothing is due.
fn drain(db: pog.Connection, eraser: server.Eraser) -> List(server.Deletion) {
  drain_within(db, eraser, 2000)
}

fn drain_within(
  db: pog.Connection,
  eraser: server.Eraser,
  most: Int,
) -> List(server.Deletion) {
  case server.delete_next(db, eraser, 3600) {
    _ if most == 0 -> panic as "deletion always finds something due"
    Ok(Some(turn)) -> [turn, ..drain_within(db, eraser, most - 1)]
    Ok(None) -> []
    Error(server.StoreUnanswered(..)) -> drain_within(db, eraser, most - 1)
    Error(server.DatabaseFailed(error)) -> panic as string.inspect(error)
  }
}

fn exec(db: pog.Connection, sql: String) -> Nil {
  let assert Ok(_) = pog.query(sql) |> pog.execute(db)
  Nil
}

fn texts(db: pog.Connection, sql: String) -> List(String) {
  let assert Ok(returned) =
    pog.query(sql)
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(db)
  returned.rows
}

/// Let this much time pass for everything that waits for a turn.
fn time_passes(db: pog.Connection, seconds: Int) -> Nil {
  list.each(
    [
      "UPDATE retrace_deletion_objects SET listed_at=listed_at-$1*interval '1 second',due_at=due_at-$1*interval '1 second'",
      "UPDATE retrace_tombstones SET due_at=due_at-$1*interval '1 second'",
    ],
    fn(sql) {
      let assert Ok(_) =
        pog.query(sql) |> pog.parameter(pog.int(seconds)) |> pog.execute(db)
    },
  )
}

/// A session with this many batches, each uploaded to a key of its own.
fn uploaded(db: pog.Connection, batches: Int, payload: String) -> String {
  let grant = opened.grant(db, "deletion")
  let id = grant.session.id
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  let _ = opened.append(db, grant, recorder, batches, 1, payload)
  let assert Ok(_) =
    pog.query(
      "INSERT INTO retrace_write_attempts(session_id,object_key,state,resolved_at) SELECT session_id,object_key,'completed',now() FROM retrace_chunks WHERE session_id=$1",
    )
    |> pog.parameter(pog.text(id))
    |> pog.execute(db)
  id
}

fn fenced(db: pog.Connection, objects: Int) -> String {
  let id = uploaded(db, objects, "1")
  let assert Ok(_) = server.fence(db, id)
  id
}

fn is_erased(db: pog.Connection, id: String) -> Bool {
  server.erasure_status(db, id) == Ok(Some(server.Erased))
}

// Rows go first, in steps of 500 batches or 16 MiB, whatever the store does. The
// user reference goes with the first step.
fn rows_go_in_bounded_steps(db: pog.Connection) -> Nil {
  let down = removing(fn(_) { Error(server.Unavailable) })
  list.each([#(1200, "1", 3), #(40, string.repeat("x", 900_000), 3)], fn(size) {
    let #(batches, payload, steps) = size
    let id = uploaded(db, batches, payload)
    let assert Ok(_) = server.fence(db, id)
    let assert Ok(Some(server.RowsCleared(first, server.Erasing))) =
      server.delete_next(db, down, 3600)
    assert first == id
    assert texts(
        db,
        "SELECT user_ref||metadata FROM retrace_sessions WHERE id='"
          <> id
          <> "'",
      )
      == [""]
    let turns = [first, ..rows_turns(db, down)]
    assert turns == list.repeat(id, steps)
    assert texts(
        db,
        "SELECT session_id FROM retrace_chunks WHERE session_id='" <> id <> "'",
      )
      == []
    let _ = drain(db, down)
    exec(
      db,
      "UPDATE retrace_deletion_objects SET deleted_at=now(),due_at='infinity' WHERE session_id='"
        <> id
        <> "'",
    )
  })
}

fn rows_turns(db: pog.Connection, eraser: server.Eraser) -> List(String) {
  case server.delete_next(db, eraser, 3600) {
    Ok(Some(server.RowsCleared(id, _))) -> [id, ..rows_turns(db, eraser)]
    _ -> []
  }
}

// A session with 12000 uploaded keys, and with 11999 rows of each other kind,
// takes three steps. Its row goes with the last, so the erasure cannot end before
// all keys are listed. A second fence makes the objects due again in such steps.
fn keys_are_listed_in_bounded_steps(db: pog.Connection) -> Nil {
  let id = uploaded(db, 1, "1")
  let own = " WHERE session_id='" <> id <> "'"
  list.each(
    [
      // The planner now expects one object in each session.
      "INSERT INTO retrace_deletion_objects SELECT 'small-'||n,'k',now(),now(),'infinity' FROM generate_series(1,2000) n",
      "ANALYZE retrace_deletion_objects",
      "INSERT INTO retrace_archive_objects(object_key,session_id,start_sequence,end_sequence,digest,state) SELECT id||'/'||n,id,n,n+1,'d','current' FROM retrace_sessions,generate_series(1,11999) n WHERE id='"
        <> id
        <> "'",
      "INSERT INTO retrace_archive_deferrals SELECT session_id,start_sequence,end_sequence,0 FROM retrace_archive_objects"
        <> own,
      "INSERT INTO retrace_write_attempts(session_id,object_key,state,resolved_at) SELECT session_id,object_key,'completed',now() FROM retrace_archive_objects"
        <> own,
    ],
    exec(db, _),
  )
  let idle = removing(fn(_) { panic as "no object has its turn here" })
  let assert Ok(_) = server.fence(db, id)
  list.each([5000, 10_000, 12_000], fn(done) {
    assert server.erase(db, idle, id) == Ok(Some(server.Erasing))
    assert count(db, "retrace_deletion_objects" <> own) == done
    let left = int.max(11_999 - done, 0)
    assert count(db, "retrace_archive_objects" <> own) == left
    assert count(db, "retrace_archive_deferrals" <> own) == left
  })
  assert count(db, "retrace_sessions WHERE id='" <> id <> "'") == 0
  let finish =
    "UPDATE retrace_deletion_objects SET deleted_at=now(),due_at='infinity'"
    <> own
  exec(db, finish)
  let assert Ok(_) = server.fence(db, id)
  list.each([5000, 10_000, 12_000], fn(done) {
    assert server.erase(db, idle, id) == Ok(Some(server.Erased))
    assert count(
        db,
        "retrace_deletion_objects" <> own <> " AND due_at<'infinity'",
      )
      == done
  })
  exec(db, finish)
}

fn count(db: pog.Connection, from: String) -> Int {
  list.length(texts(db, "SELECT '' FROM " <> from))
}

// Many replaced objects were due before the request came, and the store is down.
fn rows_do_not_wait_for_due_objects(db: pog.Connection) -> Nil {
  exec(
    db,
    "INSERT INTO retrace_deletion_objects(session_id,object_key,due_at) SELECT 'backlog','backlog/'||n,now()-interval '1 hour' FROM generate_series(1,300) n",
  )
  let id = fenced(db, 1)
  let down = removing(fn(_) { Error(server.Unavailable) })
  // Each call takes the rows with a chance of one half.
  let turns =
    list.map(list.repeat(Nil, 50), fn(_) { server.delete_next(db, down, 3600) })
  assert list.contains(turns, Ok(Some(server.RowsCleared(id, server.Erasing))))
  exec(db, "DELETE FROM retrace_deletion_objects WHERE session_id='backlog'")
  let _ = drain(db, removing(fn(_) { Ok(Nil) }))
  time_passes(db, 3600)
  let _ = drain(db, removing(fn(_) { Ok(Nil) }))
  assert is_erased(db, id)
}

fn fences_without_a_session_leave_the_queue(db: pog.Connection) -> Nil {
  let working = removing(fn(_) { Ok(Nil) })
  list.each(["absent-1", "absent-2", "absent-3"], fn(id) {
    let assert Ok(_) = server.fence(db, id)
  })
  assert list.length(drain(db, working)) == 3
  assert count(db, "retrace_tombstones WHERE due_at<'infinity'") == 0
}

// The host's transaction does not see that an object was deleted after its first
// statement. The object must still get the repeats of a fenced session.
fn object_deleted_before_the_fence_is_repeated(db: pog.Connection) -> Nil {
  let id = uploaded(db, 1, "1")
  exec(
    db,
    "INSERT INTO retrace_deletion_objects(session_id,object_key) SELECT session_id,object_key FROM retrace_write_attempts WHERE session_id='"
      <> id
      <> "'",
  )
  let working = removing(fn(_) { Ok(Nil) })
  let assert Ok(_) =
    pog.transaction(db, fn(tx) {
      exec(tx, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
      assert count(tx, "retrace_deletion_objects WHERE deleted_at IS NULL") == 1
      let assert [server.ObjectTried(erasure: None, ..)] =
        own(drain(db, working), id)
      server.fence_in_transaction(tx, id)
    })
  let _ = drain(db, working)
  time_passes(db, 3600)
  let assert [server.ObjectTried(erasure: Some(server.Erased), ..)] =
    own(drain(db, working), id)
  Nil
}

// The host opens a session in its own transaction. Another connection fences it and
// takes every turn that is due, if it can, before the host commits.
fn session_fenced_before_its_open_commits_is_erased(db: pog.Connection) -> Nil {
  let working = removing(fn(_) { Ok(Nil) })
  let done = process.new_subject()
  let assert Ok(#(id, early)) =
    pog.transaction(db, fn(tx) {
      let id = opened.grant(tx, "uncommitted").session.id
      process.spawn(fn() {
        let assert Ok(_) = server.fence(db, id)
        let _ = drain(db, working)
        process.send(done, Nil)
      })
      Ok(#(id, process.receive(done, 300)))
    })
  let assert Ok(_) = case early {
    Ok(_) -> early
    Error(_) -> process.receive(done, 5000)
  }
  assert is_erased(db, id)
}

/// The object turns of this session.
fn own(turns: List(server.Deletion), id: String) -> List(server.Deletion) {
  list.filter(turns, fn(turn) {
    case turn {
      server.ObjectTried(session_id:, ..) -> session_id == id
      server.RowsCleared(..) -> False
    }
  })
}

// The last row step and its foreign-key check look for one session's objects.
fn one_session_is_found_by_an_index(db: pog.Connection) -> Nil {
  let assert Error(pog.TransactionRolledBack(plan)) =
    pog.transaction(db, fn(tx) {
      list.each(
        [
          "INSERT INTO retrace_sessions(id,user_ref,metadata) SELECT 'many-'||n,'','' FROM generate_series(1,3000) n",
          "INSERT INTO retrace_archive_objects(object_key,session_id,start_sequence,end_sequence,digest,state) SELECT id||'/0',id,0,1,'d','current' FROM retrace_sessions WHERE id LIKE 'many-%'",
          "ANALYZE retrace_archive_objects",
        ],
        exec(tx, _),
      )
      Error(texts(
        tx,
        "EXPLAIN SELECT 1 FROM retrace_archive_objects WHERE session_id='many-7'",
      ))
    })
  assert !list.any(plan, string.contains(_, "Seq Scan"))
}

// Every other object goes, each call handles one, and each result names it.
fn failed_objects_delay_only_themselves(db: pog.Connection) -> Nil {
  let id = fenced(db, 20)
  let other = fenced(db, 1)
  let key = fn(n) { "sessions/" <> id <> "/" <> n <> ".json.gz" }
  let tried = process.new_subject()
  let failing =
    removing(fn(object) {
      process.send(tried, object)
      case object {
        _ if object == "sessions/" <> id <> "/0.json.gz" -> Error(server.Refused)
        _ if object == "sessions/" <> id <> "/1.json.gz" ->
          Error(server.Unavailable)
        _ -> Ok(Nil)
      }
    })
  let turns = drain(db, failing)
  assert list.length(received(tried)) == 21
  assert list.contains(
    turns,
    server.ObjectTried(id, key("0"), server.DeleteRefused, Some(server.Erasing)),
  )
  assert list.length(
      list.filter(turns, fn(turn) {
        case turn {
          server.ObjectTried(outcome: server.ObjectDeleted, ..) -> True
          _ -> False
        }
      }),
    )
    == 19
  assert is_erased(db, other)
  assert server.erasure_status(db, id) == Ok(Some(server.Erasing))
  // An hour later both get their turn again and the store answers.
  time_passes(db, 3600)
  let done = removing(fn(_) { Ok(Nil) })
  let turns = drain(db, done)
  assert list.contains(
      turns,
      server.ObjectTried(
        id,
        key("1"),
        server.ObjectDeleted,
        Some(server.Erased),
      ),
    )
    || list.contains(
      turns,
      server.ObjectTried(
        id,
        key("0"),
        server.ObjectDeleted,
        Some(server.Erased),
      ),
    )
  // An object that is already gone counts as deleted.
  let id = fenced(db, 1)
  let _ = drain(db, removing(fn(_) { Error(server.Missing) }))
  assert is_erased(db, id)
}

fn received(subject: process.Subject(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> [value, ..received(subject)]
    Error(_) -> []
  }
}

// The pool drops a connection held for 5 seconds. A slower host and a slower
// store must both keep their answers.
fn slow_answers_lose_nothing(db: pog.Connection) -> Nil {
  let id = fenced(db, 1)
  exec(
    db,
    "UPDATE retrace_write_attempts SET state='failed',failed_at=now(),resolved_at=NULL WHERE session_id='"
      <> id
      <> "'",
  )
  let slow =
    server.Eraser(
      fn(_) {
        process.sleep(5200)
        Ok(Nil)
      },
      fn(_) {
        process.sleep(5200)
        server.Quiescent("check: slow proof")
      },
    )
  let assert [
    server.RowsCleared(_, server.AwaitingWriters(1)),
    server.ObjectTried(_, _, server.ObjectDeleted, Some(server.Erased)),
  ] = drain(db, slow)
  let assert Ok([server.WriteAttempt(basis: Some("check: slow proof"), ..)]) =
    server.write_attempts(db, id, 10)
  Nil
}

// The last two objects are deleted at the same time. Each worker asks after its
// own commit, so the one that ends last sees the end.
fn two_workers_finish_together(db: pog.Connection) -> Nil {
  let id = fenced(db, 2)
  let quick = removing(fn(_) { Ok(Nil) })
  let assert Ok(Some(server.RowsCleared(..))) =
    server.delete_next(db, quick, 3600)
  let slow =
    removing(fn(_) {
      let assert Ok(Some(server.ObjectTried(
        _,
        _,
        server.ObjectDeleted,
        Some(server.Erasing),
      ))) = server.delete_next(db, quick, 3600)
      Ok(Nil)
    })
  let assert Ok(Some(server.ObjectTried(
    _,
    _,
    server.ObjectDeleted,
    Some(server.Erased),
  ))) = server.delete_next(db, slow, 3600)
  assert is_erased(db, id)
}

// More requests arrive than the worker has calls for: each needs two calls, for
// its rows and its object, and gets one. Objects still get turns between rows.
fn rows_of_new_requests_do_not_starve_objects(db: pog.Connection) -> Nil {
  let working = removing(fn(_) { Ok(Nil) })
  let _ = drain(db, working)
  let turns =
    list.map(list.repeat(Nil, 60), fn(_) {
      time_passes(db, 10)
      let _ = fenced(db, 1)
      server.delete_next(db, working, 3600)
    })
  let objects =
    list.count(turns, fn(turn) {
      case turn {
        Ok(Some(server.ObjectTried(..))) -> True
        _ -> False
      }
    })
  assert objects >= 10 && objects <= 50
  let _ = drain(db, working)
  Nil
}

// Every ten seconds a new request arrives and the worker makes the two calls it
// needs. A session whose object fails still gets its turns, new requests still
// finish, and the repeats come when the worker has a call to spare.
fn neither_new_requests_nor_failures_starve_the_other(
  db: pog.Connection,
) -> Nil {
  let stuck = fenced(db, 1)
  let repeated = fenced(db, 1)
  let tried = process.new_subject()
  let eraser =
    removing(fn(key) {
      case string.contains(key, stuck), string.contains(key, repeated) {
        True, _ -> {
          process.send(tried, stuck)
          Error(server.Unavailable)
        }
        _, True -> {
          process.send(tried, repeated)
          Ok(Nil)
        }
        _, _ -> Ok(Nil)
      }
    })
  let _ = drain(db, eraser)
  let _ = received(tried)
  let requests =
    list.map(list.repeat(Nil, 60), fn(_) {
      time_passes(db, 10)
      let id = fenced(db, 1)
      list.each([1, 2], fn(_) { server.delete_next(db, eraser, 300) })
      id
    })
  // Ten minutes: tries at about 1, 2, 4 and 8 minutes.
  let turns = list.count(received(tried), fn(id) { id == stuck })
  assert turns >= 3 && turns <= 5
  let unfinished = list.count(requests, fn(id) { !is_erased(db, id) })
  assert unfinished <= 5
  // Repeats of finished sessions wait for a free call, and then come.
  time_passes(db, 3600)
  let _ = drain(db, eraser)
  assert list.contains(received(tried), repeated)
  exec(
    db,
    "UPDATE retrace_deletion_objects SET deleted_at=now(),due_at='infinity' WHERE session_id='"
      <> stuck
      <> "'",
  )
}

// Neither an outage, nor a repeat over many objects, nor `migrate` makes a
// finished erasure unfinished.
fn erased_is_final(db: pog.Connection) -> Nil {
  let id = fenced(db, 10)
  let working = removing(fn(_) { Ok(Nil) })
  let _ = drain(db, working)
  assert is_erased(db, id)
  time_passes(db, 7200)
  let down = removing(fn(_) { Error(server.Unavailable) })
  let assert Error(server.StoreUnanswered(..)) =
    server.delete_next(db, down, 3600)
  assert is_erased(db, id)
  let assert Ok(Some(server.ObjectTried(erasure: Some(server.Erased), ..))) =
    server.delete_next(db, working, 3600)
  let assert Ok(_) = server.migrate(db)
  let assert Ok(_) = server.migrate(db)
  assert is_erased(db, id)
  let _ = drain(db, working)
  // An id that was never opened is erased with its fence.
  let assert Ok(_) = server.fence(db, "never-opened")
  assert is_erased(db, "never-opened")
  assert server.erase(db, working, "never-fenced") == Ok(None)
}

// A segment replaces an object whose upload timed out. The recording goes on; the
// object waits for the host's word, goes once, and is repeated only after a fence.
fn replaced_objects_of_a_live_recording(
  db: pog.Connection,
  store: server.ObjectStore,
) -> Nil {
  let id = uploaded(db, 2, "1")
  let one = "sessions/" <> id <> "/0.json.gz"
  let two = "sessions/" <> id <> "/1.json.gz"
  exec(
    db,
    "UPDATE retrace_write_attempts SET state='failed',failed_at=now(),resolved_at=NULL WHERE object_key='"
      <> one
      <> "'",
  )
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, store, 0)
  let removed = process.new_subject()
  let remove = fn(key) {
    case string.contains(key, id) {
      True -> process.send(removed, key)
      False -> Nil
    }
    Ok(Nil)
  }
  let turns = drain(db, removing(remove))
  assert list.contains(
    turns,
    server.ObjectTried(id, one, server.UploadStillOpen, None),
  )
  assert received(removed) == [two]
  time_passes(db, 7200)
  let proving = server.Eraser(remove, fn(_) { server.Quiescent("check") })
  assert own(drain(db, proving), id)
    == [server.ObjectTried(id, one, server.ObjectDeleted, None)]
  assert received(removed) == [one]
  time_passes(db, 7200)
  assert own(drain(db, proving), id) == []
  let assert Ok([_, _]) = server.read(db, store, id, 0)
  let assert Ok(_) = server.fence(db, id)
  let _ = drain(db, proving)
  assert list.length(list.unique(received(removed))) == 3
  assert is_erased(db, id)
}

// The provider answered that it stored nothing, so nobody has to vouch for it.
fn refused_upload_is_over(db: pog.Connection) -> Nil {
  let id = uploaded(db, 1, "1")
  let refusing =
    server.ObjectStore(fn(_, _) { Error(server.Refused) }, fn(_) {
      Error(server.Missing)
    })
  let assert Ok(Some(server.Archival(_, server.ArchiveRefused(_)))) =
    server.archive_segment_next(db, refusing, 0)
  let assert Ok(_) = server.fence(db, id)
  let _ = drain(db, removing(fn(_) { Ok(Nil) }))
  assert is_erased(db, id)
}

fn fenced_again_repeats(db: pog.Connection) -> Nil {
  let id = fenced(db, 3)
  let working = removing(fn(_) { Ok(Nil) })
  let _ = drain(db, working)
  assert drain(db, working) == []
  let assert Ok(_) = server.fence(db, id)
  // The turn of the rows, and then each object.
  assert list.length(drain(db, working)) == 4
  assert is_erased(db, id)
}

/// Every column, constraint and index of the schema in use.
fn shape(db: pog.Connection) -> List(String) {
  texts(
    db,
    "SELECT x FROM (
      SELECT table_name||'.'||column_name||' '||data_type||' '||is_nullable||' '||coalesce(regexp_replace(column_default,'[a-z_]+\\.',''),'') AS x FROM information_schema.columns WHERE table_schema=current_schema()
      UNION ALL SELECT conrelid::regclass::text||' '||conname||' '||pg_get_constraintdef(oid) FROM pg_constraint WHERE connamespace=current_schema()::regnamespace
      UNION ALL SELECT replace(indexdef,current_schema()||'.','') FROM pg_indexes WHERE schemaname=current_schema()
    ) shape ORDER BY x",
  )
}

/// A connection whose tables are in a schema of their own.
fn separate(name: String) -> pog.Connection {
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let assert Ok(config) = pog.url_config(process.new_name(name), url)
  let assert Ok(started) =
    config
    |> pog.connection_parameter("search_path", name)
    |> pog.start
  exec(started.data, "DROP SCHEMA IF EXISTS " <> name <> " CASCADE")
  exec(started.data, "CREATE SCHEMA " <> name)
  started.data
}

/// Keep `migrate` waiting for longer than the 5 seconds that Pog gives a query.
fn hold_upgrade(db: pog.Connection) -> Nil {
  let entered = process.new_subject()
  process.spawn(fn() {
    process.send(entered, Nil)
    let assert Ok(_) =
      pog.query(
        "SELECT pg_sleep(5.3)::text FROM pg_advisory_xact_lock(hashtextextended('retrace:migrate',0))",
      )
      |> pog.timeout(10_000)
      |> pog.execute(db)
  })
  let assert Ok(Nil) = process.receive(entered, 1000)
  process.sleep(100)
}

// A 0.2.0 database gets the same schema as a new one, however long that takes.
// Finished erasures stay finished, unless an uploaded key was never listed.
fn released_database_is_upgraded(store: server.ObjectStore) -> Nil {
  let new = separate("new_schema")
  let assert Ok(_) = server.migrate(new)
  let old = separate("released_schema")
  list.each(released_schema.statements, exec(old, _))
  list.each(
    [
      "INSERT INTO retrace_sessions(id,user_ref,metadata) VALUES('open','person','{}'),('fenced','person','{}')",
      "INSERT INTO retrace_chunks(session_id,start_sequence,end_sequence,payload,digest,object_key) VALUES('fenced',0,1,'x','d','fenced/0')",
      "INSERT INTO retrace_archive_objects(object_key,session_id,start_sequence,end_sequence,digest,state) VALUES('open/current','open',0,2,'d','current'),('open/replaced','open',0,1,'d','retired'),('open/never-uploaded','open',1,2,'d','retired')",
      "INSERT INTO retrace_archive_objects(object_key,session_id,start_sequence,end_sequence,digest,state,last_deleted_at) SELECT 'open/'||k,'open',0,1,'d','retired',now() FROM unnest(ARRAY['gone','late-upload','open-upload']) k",
      "INSERT INTO retrace_tombstones(session_id,reconciled_at) VALUES('fenced',NULL),('finished',now()),('missed-a-key',now())",
      "INSERT INTO retrace_deletion_objects VALUES('fenced','fenced/0',NULL),('fenced','fenced/uploaded',NULL),('finished','finished/0',now()),('missed-a-key','missed-a-key/0',now())",
      "INSERT INTO retrace_write_attempts(session_id,object_key,state,resolved_at) SELECT split_part(k,'/',1),k,'completed',now() FROM unnest(ARRAY['open/current','open/replaced','open/gone','open/late-upload','open/open-upload','fenced/uploaded','finished/0','missed-a-key/0','missed-a-key/1']) k",
    ],
    exec(old, _),
  )
  list.each(
    [
      "UPDATE retrace_write_attempts SET resolved_at=now()-interval '1 hour' WHERE object_key='open/gone'",
      "UPDATE retrace_write_attempts SET resolved_at=now()+interval '1 hour' WHERE object_key='open/late-upload'",
      "UPDATE retrace_write_attempts SET state='failed',failed_at=now(),resolved_at=NULL WHERE object_key='open/open-upload'",
    ],
    exec(old, _),
  )
  hold_upgrade(old)
  let assert Ok(_) = server.migrate(old)
  let assert Ok(_) = server.migrate(old)
  assert shape(old) == shape(new)
  assert texts(
      old,
      "SELECT object_key FROM retrace_deletion_objects WHERE deleted_at IS NULL ORDER BY object_key",
    )
    == [
      "fenced/uploaded", "missed-a-key/1", "open/late-upload",
      "open/open-upload", "open/replaced",
    ]
  // An erasure without rows waits for nothing.
  assert texts(
      old,
      "SELECT session_id FROM retrace_tombstones WHERE due_at='infinity' ORDER BY 1",
    )
    == ["finished", "missed-a-key"]
  assert texts(old, "SELECT id||user_ref FROM retrace_sessions ORDER BY id")
    == ["fenced", "openperson"]
  assert is_erased(old, "finished")
  assert !is_erased(old, "missed-a-key") && !is_erased(old, "fenced")
  // 0.2.0 also took a missing bucket for a deleted object. So what it recorded as
  // deleted is deleted once more, after the first deletes and until the store agrees.
  let tried = process.new_subject()
  let answering = fn(answer) {
    removing(fn(key) {
      process.send(tried, key)
      answer
    })
  }
  let _ = drain(old, answering(Error(server.Refused)))
  let #(first, repeated) = list.split(received(tried), 4)
  assert !list.contains(first, "open/gone")
  assert list.sort(repeated, string.compare)
    == ["finished/0", "missed-a-key/0", "open/gone"]
  time_passes(old, 7200)
  let _ = drain(old, answering(Ok(Nil)))
  assert list.contains(received(tried), "open/gone")
  assert is_erased(old, "missed-a-key") && is_erased(old, "fenced")
  time_passes(old, 7200)
  let _ = drain(old, answering(Ok(Nil)))
  assert !list.contains(received(tried), "open/gone")
  // The sessions of 0.2.0 get their turns of archiving too.
  exec(
    old,
    "INSERT INTO retrace_chunks(session_id,start_sequence,end_sequence,payload,digest,object_key) VALUES('open',2,3,'x','d','open/2')",
  )
  assert server.archive_next(old, store)
    == Ok(Some(server.Archival("open", server.BatchesArchived)))
  exec(old, "UPDATE retrace_schema SET version=version+1")
  let assert Error(server.UnsupportedSchema(_)) = server.migrate(old)
  exec(new, "DROP SCHEMA new_schema CASCADE")
  exec(old, "DROP SCHEMA released_schema CASCADE")
}
