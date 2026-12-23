//// Sessions for the checks, opened through the public server API.

import gleam/erlang/process
import gleam/int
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

/// Run erasure passes until the session is erased.
pub fn erase(db: pog.Connection, eraser: server.Eraser, id: String) -> Nil {
  let assert Ok(state) = server.erase(db, eraser, id)
  case state {
    server.Erased -> Nil
    server.Erasing -> erase(db, eraser, id)
    server.AwaitingWriters(_) -> panic as "an unproven writer remains"
  }
}
