//// Segment lifecycle scenarios cross only the public API and filesystem store.

import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/string
import opened
import pog
import retrace
import retrace/wire
import retrace_server as server
import retrace_server/directory

pub type Counter

@external(erlang, "segment_checks_ffi", "counter")
fn counter() -> Counter

@external(erlang, "segment_checks_ffi", "increment")
fn increment(counter: Counter) -> Int

@external(erlang, "segment_checks_ffi", "count")
fn count(counter: Counter) -> Int

@external(erlang, "segment_checks_ffi", "keys")
fn keys(root: String, id: String) -> List(String)

@external(erlang, "segment_checks_ffi", "gzip_bomb")
fn gzip_bomb() -> BitArray

pub fn run(db: pog.Connection, store: server.ObjectStore, root: String) -> Nil {
  drain(db, store)
  reclaim(db, root)
  let grant = opened.grant(db, "segment-boundaries")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(recorder, first) = opened.append(db, grant, recorder, 999, 128, "1")
  let assert Ok(False) = server.archive_segment_next(db, store, 60)
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  reclaim(db, root)
  assert list.length(keys(root, session.id)) == 1
  let reads = counter()
  let measured = counting(store, reads)
  let assert Ok(restored) =
    server.read_concurrent(db, measured, session.id, 0, 16)
  assert restored == first && count(reads) == 1
  let #(recorder, next) = opened.append(db, grant, recorder, 1, 1, "1")
  // Missing a superseded object retries fresh authoritative pointers once.
  let swapped = counter()
  let swap_store =
    server.ObjectStore(store.put, fn(key) {
      case increment(swapped) {
        1 -> {
          let assert Ok(True) = server.archive_segment_next(db, store, 0)
          reclaim(db, root)
        }
        _ -> Nil
      }
      store.get(key)
    })
  let assert Ok(restored) = server.read(db, swap_store, session.id, 0)
  let expected = list.append(first, next)
  assert restored == expected && count(swapped) == 2
  assert list.length(keys(root, session.id)) == 1
  let #(_, last) = opened.append(db, grant, recorder, 1, 1, "1")
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  reclaim(db, root)
  assert list.length(keys(root, session.id)) == 2
  let reads = counter()
  let measured = counting(store, reads)
  let assert Ok(restored) =
    server.read_concurrent(db, measured, session.id, 0, 16)
  assert restored == list.append(expected, last) && count(reads) == 2
  let assert Ok(original) = list.first(first)
  let assert Ok(128) = server.accept(db, wire.Upload(grant.token, original))
  let changed =
    wire.Batch(
      ..original,
      checkpoint: retrace.Checkpoint(..original.checkpoint, model: "changed"),
    )
  let assert Error(server.Conflict) =
    server.accept(db, wire.Upload(grant.token, changed))
  crossing_batch(db, store, root)
  failed_publication(db, store, root)
  concurrent_publication(db, store, root)
  legacy_upgrade(db, store, root)
  preparation_race(db, store, root)
  inline_integrity(db, store)
  oversized(db, store, root)
  archival_takes_turns(db, store, root)
  batch_archival_takes_turns(db, store, root)
  reclaim_takes_turns(db, store, root)
  io.println(
    "PASS session objects at 999/1000/1001 events, late replacement/reclaim, read pointer refresh, whole crossing batches, durable publication retry/readback, concurrent workers/fence, legacy compaction, oversized Neon fallback and failures that delay only their own session or key",
  )
}

fn drain(db: pog.Connection, store: server.ObjectStore) -> Nil {
  let assert Ok(work) = server.archive_segment_next(db, store, 0)
  case work {
    True -> drain(db, store)
    False -> Nil
  }
}

fn reclaim(db: pog.Connection, root: String) -> Nil {
  let assert Ok(work) =
    server.reclaim_next(db, fn(key) { directory.remove(root, key) }, 86_400)
  case work {
    True -> reclaim(db, root)
    False -> Nil
  }
}

fn eraser(root: String) -> server.Eraser {
  server.Eraser(directory.remove(root, _), fn(_) { server.MayPublish })
}

fn counting(store: server.ObjectStore, reads: Counter) -> server.ObjectStore {
  server.ObjectStore(store.put, fn(key) {
    let _ = increment(reads)
    store.get(key)
  })
}

fn crossing_batch(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "crossing-batch")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(recorder, first) = opened.append(db, grant, recorder, 999, 128, "1")
  let #(_, tail) = opened.append(db, grant, recorder, 128, 128, "1")
  drain(db, store)
  reclaim(db, root)
  assert list.length(keys(root, session.id)) == 2
  let assert Ok(restored) = server.read(db, store, session.id, 0)
  assert restored == list.append(first, tail)
  Nil
}

fn failed_publication(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "failed-publication")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(_, batches) = opened.append(db, grant, recorder, 12, 1, "1")
  let fail =
    server.ObjectStore(
      fn(key, bytes) {
        let assert Ok(_) = store.put(key, bytes)
        Error(server.Unavailable)
      },
      store.get,
    )
  let assert Error(server.Storage(server.Unavailable)) =
    server.archive_segment_next(db, fail, 0)
  let planned = keys(root, session.id)
  assert list.length(planned) == 1
  let unavailable =
    server.ObjectStore(store.put, fn(_) { Error(server.Unavailable) })
  let assert Ok(restored) = server.read(db, unavailable, session.id, 0)
  assert restored == batches
  let broken_readback = server.ObjectStore(store.put, fn(_) { Ok(<<1, 2, 3>>) })
  let assert Error(server.CorruptArchive) =
    server.archive_segment_next(db, broken_readback, 0)
  let assert Ok(restored) = server.read(db, unavailable, session.id, 0)
  assert restored == batches
  // A fresh worker and freshly constructed directory adapter resume the persisted plan.
  let finished = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(
        finished,
        server.archive_segment_next(db, directory.store(root), 0),
      )
    })
  let assert Ok(Ok(True)) = process.receive(finished, 3000)
  reclaim(db, root)
  assert keys(root, session.id) == planned
  let assert Ok(restored) = server.read_concurrent(db, store, session.id, 0, 16)
  assert restored == batches
  let bomb = server.ObjectStore(store.put, fn(_) { Ok(gzip_bomb()) })
  let assert Error(server.CorruptArchive) = server.read(db, bomb, session.id, 0)
  Nil
}

fn concurrent_publication(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "concurrent-publication")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(_, _) = opened.append(db, grant, recorder, 8, 1, "1")
  let entered = process.new_subject()
  let completed = process.new_subject()
  let blocking =
    server.ObjectStore(
      fn(key, bytes) {
        opened.pause(entered)
        store.put(key, bytes)
      },
      store.get,
    )
  let _ =
    process.spawn(fn() {
      process.send(completed, server.archive_segment_next(db, blocking, 0))
    })
  let assert Ok(release) = process.receive(entered, 3000)
  // A second worker neither waits for the in-flight put nor shares its attempt.
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  // The fence does not wait for the remote call; erasure waits for its attempt.
  let assert Ok(_) = server.fence(db, session.id)
  let assert Error(server.Deleted) = server.read(db, store, session.id, 0)
  let assert Ok(server.AwaitingWriters(1)) =
    server.erase(db, eraser(root), session.id)
  process.send(release, Nil)
  let assert Ok(Error(server.Deleted)) = process.receive(completed, 3000)
  let old_keys = keys(root, session.id)
  opened.erase(db, eraser(root), session.id)
  assert keys(root, session.id) == []
  // Retained deletion inventory removes a late ambiguous generation PUT again.
  let assert Ok(key) = list.first(old_keys)
  let assert Ok(_) = store.put(key, <<1>>)
  opened.erase(db, eraser(root), session.id)
  assert keys(root, session.id) == []
  Nil
}

fn legacy_upgrade(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "legacy-upgrade")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(_, expected) = opened.append(db, grant, recorder, 130, 1, "1")
  list.each(list.repeat(Nil, 130), fn(_) {
    let assert Ok(True) = server.archive_next(db, store)
  })
  assert list.length(keys(root, session.id)) == 130
  let assert Ok(before) = server.read(db, store, session.id, 0)
  assert before == list.take(expected, 128)
  let entered = process.new_subject()
  let complete = process.new_subject()
  let calls = counter()
  let measured =
    server.ObjectStore(store.put, fn(key) {
      case increment(calls) <= 16 {
        True -> {
          opened.pause(entered)
        }
        False -> Nil
      }
      store.get(key)
    })
  let _ =
    process.spawn(fn() {
      process.send(complete, server.archive_segment_next(db, measured, 0))
    })
  let releases =
    list.map(list.repeat(Nil, 16), fn(_) {
      let assert Ok(release) = process.receive(entered, 3000)
      release
    })
  // The first window occupies every worker; no seventeenth GET starts.
  assert count(calls) == 16
  process.sleep(50)
  assert count(calls) == 16
  list.each(releases, fn(release) { process.send(release, Nil) })
  let assert Ok(Ok(True)) = process.receive(complete, 3000)
  // One GET per legacy source, plus the new generation's readback.
  assert count(calls) == 131
  reclaim(db, root)
  assert list.length(keys(root, session.id)) == 1
  let assert Ok(first) = server.read_concurrent(db, store, session.id, 0, 16)
  let assert Ok(last) = server.read_concurrent(db, store, session.id, 128, 16)
  assert list.append(first, last) == expected
  Nil
}

fn oversized(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "oversized-segment")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(_, expected) =
    opened.append(db, grant, recorder, 38, 1, string.repeat("x", 900_000))
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  assert keys(root, session.id) == []
  let assert Ok(False) = server.archive_segment_next(db, store, 0)
  let unavailable =
    server.ObjectStore(store.put, fn(_) { Error(server.Unavailable) })
  let assert Ok(restored) = server.read(db, unavailable, session.id, 0)
  assert restored == expected
  Nil
}

// The first preparation reads an old segment outside the database lock. New
// admission and a second replacement complete before the first read resumes.
fn preparation_race(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "preparation-race")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(recorder, first) = opened.append(db, grant, recorder, 100, 100, "1")
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  let #(recorder, second) = opened.append(db, grant, recorder, 100, 100, "1")
  let entered = process.new_subject()
  let complete = process.new_subject()
  let calls = counter()
  let blocked =
    server.ObjectStore(store.put, fn(key) {
      case increment(calls) {
        1 -> {
          opened.pause(entered)
        }
        _ -> Nil
      }
      store.get(key)
    })
  let _ =
    process.spawn(fn() {
      process.send(complete, server.archive_segment_next(db, blocked, 0))
    })
  let assert Ok(release) = process.receive(entered, 3000)
  let admitted = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(admitted, opened.append(db, grant, recorder, 100, 100, "1"))
    })
  let assert Ok(#(recorder, third)) = process.receive(admitted, 1000)
  let replacement = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(replacement, server.archive_segment_next(db, store, 0))
    })
  let assert Ok(Ok(True)) = process.receive(replacement, 3000)
  reclaim(db, root)
  process.send(release, Nil)
  let assert Ok(Ok(False)) = process.receive(complete, 3000)
  assert list.length(keys(root, session.id)) == 1
  let assert Ok(restored) = server.read(db, store, session.id, 0)
  assert restored == list.flatten([first, second, third])
  let assert Ok(False) = server.archive_segment_next(db, store, 0)
  // A fence also completes while preparation is waiting on a remote read.
  let #(_, _) = opened.append(db, grant, recorder, 100, 100, "1")
  let fenced_read = counter()
  let blocked =
    server.ObjectStore(store.put, fn(key) {
      case increment(fenced_read) {
        1 -> {
          opened.pause(entered)
        }
        _ -> Nil
      }
      store.get(key)
    })
  let _ =
    process.spawn(fn() {
      process.send(complete, server.archive_segment_next(db, blocked, 0))
    })
  let assert Ok(release) = process.receive(entered, 3000)
  let fenced = process.new_subject()
  let _ =
    process.spawn(fn() { process.send(fenced, server.fence(db, session.id)) })
  let assert Ok(Ok(_)) = process.receive(fenced, 1000)
  process.send(release, Nil)
  let assert Ok(Error(server.Deleted)) = process.receive(complete, 3000)
  opened.erase(db, eraser(root), session.id)
  Nil
}

fn inline_integrity(db: pog.Connection, store: server.ObjectStore) -> Nil {
  let grant = opened.grant(db, "inline-integrity")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(_, _) = opened.append(db, grant, recorder, 1, 1, "1")
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_chunks SET payload=payload || ' ' WHERE session_id=$1",
    )
    |> pog.parameter(pog.text(session.id))
    |> pog.execute(db)
  let assert Error(server.CorruptArchive) =
    server.read(db, store, session.id, 0)
  let assert Error(server.CorruptArchive) =
    server.archive_segment_next(db, store, 0)
  // Restore the fixture so later tests cannot select its deliberately bad bytes.
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_chunks SET payload=rtrim(payload) WHERE session_id=$1",
    )
    |> pog.parameter(pog.text(session.id))
    |> pog.execute(db)
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  Nil
}

// A session whose upload is refused, or whose stored batch is damaged, must not
// keep other sessions from being archived.
fn archival_takes_turns(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  // A retry waits behind the sessions already due, not behind later arrivals.
  drain(db, store)
  let failed = one_batch(db, "failed")
  let assert Error(server.Storage(server.Unavailable)) =
    server.archive_segment_next(db, refusing(store, failed), 0)
  let later = one_batch(db, "later")
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  assert pending(db, "failed") == 0 && pending(db, "later") == 1
  held_session_does_not_block(db, store)
  let refused = one_batch(db, "refused")
  let damaged = one_batch(db, "damaged")
  let healthy = [one_batch(db, "healthy"), one_batch(db, "healthy")]
  let assert Ok(_) =
    pog.query("UPDATE retrace_chunks SET payload='{}' WHERE session_id=$1")
    |> pog.parameter(pog.text(damaged))
    |> pog.execute(db)
  let refusing = refusing(store, refused)
  let results =
    list.map(list.repeat(Nil, 8), fn(_) {
      server.archive_segment_next(db, refusing, 0)
    })
  assert list.contains(results, Error(server.Storage(server.Unavailable)))
  assert list.contains(results, Error(server.CorruptArchive))
  assert pending(db, "healthy") == 0
  // The refused session keeps its plan and finishes once uploads work again,
  // without waiting to be idle.
  assert pending(db, "refused") == 1
  let assert Ok(True) = server.archive_segment_next(db, store, 3600)
  assert pending(db, "refused") == 0
  erase_all(db, root, [failed, later, refused, damaged, ..healthy])
}

// A host transaction that is still admitting a batch holds its session, not the
// archive worker.
fn held_session_does_not_block(
  db: pog.Connection,
  store: server.ObjectStore,
) -> Nil {
  drain(db, store)
  let grant = opened.grant(db, "held")
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  let #(recorder, _) = opened.append(db, grant, recorder, 1, 1, "1")
  let checkpoint = retrace.checkpoint(recorder, "1")
  let assert Ok(#(_, entry)) =
    retrace.record(recorder, wire.Event("Add", "1"), 5)
  let next =
    wire.Upload(grant.token, wire.Batch(grant.session, checkpoint, [entry]))
  let assert Error(pog.TransactionRolledBack(Nil)) =
    pog.transaction(db, fn(tx) {
      let assert Ok(_) = server.accept_in_transaction(tx, next)
      assert server.archive_segment_next(db, store, 0) == Ok(False)
      assert server.archive_next(db, store) == Ok(False)
      Error(Nil)
    })
  assert server.archive_segment_next(db, store, 0) == Ok(True)
  Nil
}

fn batch_archival_takes_turns(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let ids =
    list.map(list.repeat(Nil, 3), fn(_) { one_batch(db, "single") })
    |> list.sort(string.compare)
  let assert [refused, ..] = ids
  let refusing = refusing(store, refused)
  let results =
    list.map(list.repeat(Nil, 6), fn(_) { server.archive_next(db, refusing) })
  assert list.contains(results, Error(server.Storage(server.Unavailable)))
  assert pending(db, "single") == 1
  erase_all(db, root, ids)
}

fn reclaim_takes_turns(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "reclaim-turns")
  let id = grant.session.id
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  let _ = opened.append(db, grant, recorder, 10, 1, "1")
  list.each(list.repeat(Nil, 10), fn(_) {
    let assert Ok(True) = server.archive_next(db, store)
  })
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  let undeletable = opened.key(grant.session, "0")
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_archive_objects SET created_at=now()-interval '1 day' WHERE object_key=$1",
    )
    |> pog.parameter(pog.text(undeletable))
    |> pog.execute(db)
  let remove = fn(key) {
    case key == undeletable {
      True -> Error(server.Unavailable)
      False -> directory.remove(root, key)
    }
  }
  let results =
    list.map(list.repeat(Nil, 4), fn(_) {
      server.reclaim_next(db, remove, 86_400)
    })
  // Keys retired after the failed try do not go ahead of the retry.
  let later = opened.grant(db, "reclaim-later")
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(later.session), "0")
  let _ = opened.append(db, later, recorder, 10, 1, "1")
  list.each(list.repeat(Nil, 10), fn(_) {
    let assert Ok(True) = server.archive_next(db, store)
  })
  let assert Ok(True) = server.archive_segment_next(db, store, 0)
  let assert Error(server.Storage(server.Unavailable)) =
    server.reclaim_next(db, remove, 86_400)
  assert list.contains(results, Error(server.Storage(server.Unavailable)))
  // Only the current segment and the undeletable key are left.
  assert list.length(keys(root, id)) == 2
  reclaim(db, root)
  assert list.length(keys(root, id)) == 1
  erase_all(db, root, [id, later.session.id])
}

fn one_batch(db: pog.Connection, label: String) -> String {
  let grant = opened.grant(db, label)
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(grant.session), "0")
  let _ = opened.append(db, grant, recorder, 1, 1, "1")
  grant.session.id
}

fn refusing(store: server.ObjectStore, id: String) -> server.ObjectStore {
  server.ObjectStore(
    fn(key, bytes) {
      case string.contains(key, id) {
        True -> Error(server.Unavailable)
        False -> store.put(key, bytes)
      }
    },
    store.get,
  )
}

fn pending(db: pog.Connection, label: String) -> Int {
  let assert Ok(summaries) = server.sessions(db, label)
  list.fold(summaries, 0, fn(total, summary) { total + summary.pending })
}

fn erase_all(db: pog.Connection, root: String, ids: List(String)) -> Nil {
  let proving =
    server.Eraser(directory.remove(root, _), fn(_) {
      server.Quiescent("the refusing store never sent the upload")
    })
  list.each(ids, fn(id) {
    let assert Ok(_) = server.fence(db, id)
    opened.erase(db, proving, id)
  })
}
