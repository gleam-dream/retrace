//// Sessions for the checks, opened through the public server API.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/option.{Some}
import pog
import retrace
import retrace/wire
import retrace_server as server

/// Open a session with the checks' counter contract.
pub fn grant(db: pog.Connection, user_ref: String) -> wire.Grant {
  let assert Ok(grant) =
    server.open(
      db,
      wire.Metadata(user_ref, "counter-v1", "counter-v1", "erlang"),
    )
  grant
}

/// The object key of the batch that starts at `start`.
pub fn key(session: wire.Session, start: String) -> String {
  "sessions/" <> session.id <> "/" <> start <> ".json.gz"
}

/// Admit `remaining` events with this payload in batches of at most `size`.
pub fn append(
  db: pog.Connection,
  grant: wire.Grant,
  recorder: retrace.Recorder,
  remaining: Int,
  size: Int,
  payload: String,
) -> #(retrace.Recorder, List(wire.Batch)) {
  case remaining {
    0 -> #(recorder, [])
    _ -> {
      let n = int.min(remaining, size)
      let checkpoint = retrace.checkpoint(recorder, "0")
      let #(next, entries) = record(recorder, n, payload)
      let batch = wire.Batch(grant.session, checkpoint, entries)
      let assert Ok(_) = server.accept(db, wire.Upload(grant.token, batch))
      let #(last, tail) = append(db, grant, next, remaining - n, size, payload)
      #(last, [batch, ..tail])
    }
  }
}

fn record(
  recorder: retrace.Recorder,
  remaining: Int,
  payload: String,
) -> #(retrace.Recorder, List(retrace.Entry(wire.Event))) {
  case remaining {
    0 -> #(recorder, [])
    _ -> {
      let assert Ok(#(next, entry)) =
        retrace.record(recorder, wire.Event("Add", payload), 5)
      let #(last, rest) = record(next, remaining - 1, payload)
      #(last, [entry, ..rest])
    }
  }
}

/// Hold a store call until the check sends to the subject it is given.
pub fn pause(entered: process.Subject(process.Subject(Nil))) -> Nil {
  let release = process.new_subject()
  process.send(entered, release)
  let assert Ok(Nil) = process.receive(release, 5000)
  Nil
}

/// Let this much time pass for every session that waits for a turn of archiving.
pub fn time_passes(db: pog.Connection, seconds: Int) -> Nil {
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_archive_turns SET due_at=due_at-$1*interval '1 second'",
    )
    |> pog.parameter(pog.int(seconds))
    |> pog.execute(db)
  Nil
}

/// Take steps for the session until it is erased.
pub fn erase(db: pog.Connection, eraser: server.Eraser, id: String) -> Nil {
  assert steps(db, eraser, id, 200) == server.Erased
}

/// Take at most `most` steps for a fenced session, and return its state.
pub fn steps(
  db: pog.Connection,
  eraser: server.Eraser,
  id: String,
  most: Int,
) -> server.Erasure {
  let assert Ok(Some(state)) = server.erase(db, eraser, id)
  case state, most > 1 {
    server.Erased, _ | _, False -> state
    _, True -> steps(db, eraser, id, most - 1)
  }
}

/// Wait until another connection waits for a lock that this transaction holds.
pub fn wait_until_blocking(db: pog.Connection, tx: pog.Connection) -> Nil {
  let assert Ok(pog.Returned(rows: [backend], ..)) =
    pog.query("SELECT pg_backend_pid()")
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> pog.execute(tx)
  wait_for_blocked(db, backend, 300)
}

fn wait_for_blocked(db: pog.Connection, backend: Int, tries: Int) -> Nil {
  let assert Ok(blocked) =
    pog.query(
      "SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND $1=ANY(pg_blocking_pids(pid))",
    )
    |> pog.parameter(pog.int(backend))
    |> pog.execute(db)
  case blocked.count, tries {
    0, 0 -> panic as "no connection waits for the transaction"
    0, _ -> {
      process.sleep(10)
      wait_for_blocked(db, backend, tries - 1)
    }
    _, _ -> Nil
  }
}
