//// Segment lifecycle scenarios cross only the public API and filesystem store.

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
  let assert Ok(None) = server.archive_segment_next(db, store, 60)
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, store, 0)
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
          let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
            server.archive_segment_next(db, store, 0)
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
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, store, 0)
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
  io.println(
    "PASS session objects at 999/1000/1001 events, late replacement/reclaim, read pointer refresh, whole crossing batches, durable publication retry/readback, concurrent workers/fence, legacy compaction and oversized Neon fallback",
  )
}

fn drain(db: pog.Connection, store: server.ObjectStore) -> Nil {
  let assert Ok(turn) = server.archive_segment_next(db, store, 0)
  case turn {
    Some(_) -> drain(db, store)
    None -> Nil
  }
}

fn reclaim(db: pog.Connection, root: String) -> Nil {
  case server.delete_next(db, eraser(root), 86_400) {
    Ok(None) -> Nil
    turn -> {
      let assert Ok(Some(_)) = turn
      reclaim(db, root)
    }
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
  let assert Error(server.StoreUnanswered(..)) =
    server.archive_segment_next(db, fail, 0)
  let planned = keys(root, session.id)
  assert list.length(planned) == 1
  let unavailable =
    server.ObjectStore(store.put, fn(_) { Error(server.Unavailable) })
  let assert Ok(restored) = server.read(db, unavailable, session.id, 0)
  assert restored == batches
  opened.time_passes(db, 60)
  let broken_readback = server.ObjectStore(store.put, fn(_) { Ok(<<1, 2, 3>>) })
  let assert Ok(Some(server.Archival(_, server.ArchiveDamaged(_)))) =
    server.archive_segment_next(db, broken_readback, 0)
  let assert Ok(restored) = server.read(db, unavailable, session.id, 0)
  assert restored == batches
  opened.time_passes(db, 60)
  // A fresh worker and freshly constructed directory adapter resume the persisted plan.
  let finished = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(
        finished,
        server.archive_segment_next(db, directory.store(root), 0),
      )
    })
  let assert Ok(Ok(Some(server.Archival(_, server.BatchesArchived)))) =
    process.receive(finished, 3000)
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
  // The put takes longer than the wait. A second worker then takes the session. It
  // neither waits for the in-flight put nor shares its attempt.
  opened.time_passes(db, 60)
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, store, 0)
  // The fence does not wait for the remote call; erasure waits for its attempt.
  let assert Ok(_) = server.fence(db, session.id)
  let assert Error(server.Deleted) = server.read(db, store, session.id, 0)
  assert opened.steps(db, eraser(root), session.id, 5)
    == server.AwaitingWriters(1)
  process.send(release, Nil)
  let assert Ok(Ok(Some(server.Archival(_, server.SessionChanged)))) =
    process.receive(completed, 3000)
  let old_keys = keys(root, session.id)
  opened.erase(db, eraser(root), session.id)
  assert keys(root, session.id) == []
  // Retained deletion inventory removes a late ambiguous generation PUT again.
  let assert Ok(key) = list.first(old_keys)
  let assert Ok(_) = store.put(key, <<1>>)
  let assert Ok(_) = server.fence(db, session.id)
  reclaim(db, root)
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
    let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
      server.archive_next(db, store)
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
  let assert Ok(Ok(Some(server.Archival(_, server.BatchesArchived)))) =
    process.receive(complete, 3000)
  // One GET per legacy source, plus the new generation's readback.
  assert count(calls) == 131
  reclaim(db, root)
  assert list.length(keys(root, session.id)) == 1
  let assert Ok(first) = server.read_concurrent(db, store, session.id, 0, 16)
  let assert Ok(last) = server.read_concurrent(db, store, session.id, 128, 16)
  assert list.append(first, last) == expected
  Nil
}

// The first 33 batches are the whole range of a segment, and too large for one. The
// last batch is another segment, and the next call archives it.
fn oversized(
  db: pog.Connection,
  store: server.ObjectStore,
  root: String,
) -> Nil {
  let grant = opened.grant(db, "oversized-segment")
  let session = grant.session
  let assert Ok(#(recorder, _)) = retrace.start(wire.origin(session), "0")
  let #(_, expected) =
    opened.append(db, grant, recorder, 34 * 30, 30, string.repeat("x", 34_000))
  let assert Ok(Some(server.Archival(_, server.SegmentTooLarge))) =
    server.archive_segment_next(db, store, 0)
  assert keys(root, session.id) == []
  let unavailable =
    server.ObjectStore(store.put, fn(_) { Error(server.Unavailable) })
  let assert Ok(restored) = server.read(db, unavailable, session.id, 0)
  assert restored == expected
  assert server.archive_segment_next(db, store, 0)
    == Ok(Some(server.Archival(session.id, server.BatchesArchived)))
  let assert [key] = keys(root, session.id)
  assert string.contains(key, "990-1020")
  let assert Ok(None) = server.archive_segment_next(db, store, 0)
  let assert Ok(restored) = server.read(db, store, session.id, 0)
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
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, store, 0)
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
  opened.time_passes(db, 60)
  let replacement = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(replacement, server.archive_segment_next(db, store, 0))
    })
  let assert Ok(Ok(Some(server.Archival(_, server.BatchesArchived)))) =
    process.receive(replacement, 3000)
  reclaim(db, root)
  process.send(release, Nil)
  let assert Ok(Ok(Some(server.Archival(_, server.SessionChanged)))) =
    process.receive(complete, 3000)
  assert list.length(keys(root, session.id)) == 1
  let assert Ok(restored) = server.read(db, store, session.id, 0)
  assert restored == list.flatten([first, second, third])
  let assert Ok(None) = server.archive_segment_next(db, store, 0)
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
  let assert Ok(Ok(Some(server.Archival(_, server.SessionChanged)))) =
    process.receive(complete, 3000)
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
  let assert Ok(Some(server.Archival(_, server.ArchiveDamaged(_)))) =
    server.archive_segment_next(db, store, 0)
  // Restore the fixture so later tests cannot select its deliberately bad bytes.
  opened.time_passes(db, 60)
  let assert Ok(_) =
    pog.query(
      "UPDATE retrace_chunks SET payload=rtrim(payload) WHERE session_id=$1",
    )
    |> pog.parameter(pog.text(session.id))
    |> pog.execute(db)
  let assert Ok(Some(server.Archival(_, server.BatchesArchived))) =
    server.archive_segment_next(db, store, 0)
  Nil
}
