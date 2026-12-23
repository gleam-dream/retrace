//// A stored batch that no longer validates is the archive's fault, not the
//// reader's, whether it is still in the database or already an object.

import gleam/io
import opened
import pog
import retrace
import retrace/wire
import retrace_server as server

@external(erlang, "zlib", "gzip")
fn gzip(bytes: BitArray) -> BitArray

pub fn run(db: pog.Connection) -> Nil {
  let grant = opened.grant(db, "damaged-batch")
  let id = grant.session.id
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  let _ = opened.append(db, grant, recorder, 1, 1, "1")
  let store =
    server.ObjectStore(fn(_, _) { Ok(Nil) }, fn(_) { Ok(gzip(<<"{}">>)) })
  // The text matches its digest, so only decoding can find the damage.
  let damage = fn(payload) {
    let assert Ok(_) =
      pog.query(
        "UPDATE retrace_chunks SET payload="
        <> payload
        <> ",digest=upper(encode(sha256('{}'),'hex')) WHERE session_id=$1",
      )
      |> pog.parameter(pog.text(id))
      |> pog.execute(db)
    Nil
  }
  damage("'{}'")
  assert server.read(db, store, id, 0) == Error(server.CorruptArchive)
  damage("NULL")
  assert server.read(db, store, id, 0) == Error(server.CorruptArchive)
  io.println("PASS a damaged stored batch is reported as a corrupt archive")
}
