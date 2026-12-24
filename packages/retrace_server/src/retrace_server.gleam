//// Durable admission, session indexing and archival. The caller owns the pool,
//// object store, migrations and worker lifetime; no process starts on import.

import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog
import retrace/wire.{type Batch, type Session}
import retrace_server/internal/archive
import retrace_server/internal/read_worker
import retrace_server/internal/schema

pub type StorageError {
  /// The provider answered that it did not do what was asked: it stored,
  /// returned or deleted nothing, and will not do so later. A refused upload is
  /// over, so return this only for such an answer, never for a timeout.
  Refused
  /// No answer. The request may still take effect.
  Unavailable
  Missing
  InvalidObject
}

pub type ObjectStore {
  ObjectStore(
    put: fn(String, BitArray) -> Result(Nil, StorageError),
    get: fn(String) -> Result(BitArray, StorageError),
  )
}

pub type Error {
  InvalidBatch(wire.Error)
  Database(pog.QueryError)
  /// `migrate` cannot use the schema in the database and left it unchanged. One
  /// from before 0.1.0 has no upgrade: start from an empty database.
  UnsupportedSchema(String)
  /// The upload does not prove the write capability of an open session: the
  /// session was never opened here, or the token is not the one issued with it.
  /// Nothing was written, and the session is unchanged.
  Unauthorized
  Conflict
  OutOfOrder(expected: Int, received: Int)
  Storage(StorageError)
  CorruptArchive
  Deleted
}

/// Where a recorded upload stands. Only `InFlight` and `Failed` can still
/// publish; neither is proof that it will not.
pub type WriteState {
  /// Admitted, and no outcome recorded. The PUT may not have been sent yet, may
  /// be on the wire, or may have been lost with its caller. No clock bounds it:
  /// a paused worker can still send arbitrarily long after admission. Proving it
  /// quiescent needs two facts: no local dispatch can still happen, and no
  /// request already issued can publish. Stopping the worker or revoking its
  /// credentials establishes at most the first.
  InFlight
  /// `put` returned an error. The provider may still finish the request.
  Failed
  /// `put` returned success, so the provider finished the write.
  Completed
  /// It cannot publish later: the host's `quiesced` function said so, or the
  /// provider refused the upload.
  Quiesced
}

/// One admitted upload dispatch, retained with its session and immutable key.
pub type WriteAttempt {
  WriteAttempt(
    id: Int,
    session_id: String,
    object_key: String,
    state: WriteState,
    /// The host's stated reason once the attempt is `Quiesced`.
    basis: Option(String),
    /// Whole seconds since admission, rounded down, from the database clock.
    /// Admission precedes the PUT by an unbounded pause, so this is not a bound
    /// on any remote write.
    since_admission_seconds: Int,
    /// Whole seconds, rounded down, since `put` returned its error. The request
    /// was sent before that return, so a provider-qualified maximum request
    /// lifetime elapsed since then covers it. `None` until a failure is recorded.
    since_failure_seconds: Option(Int),
  )
}

/// The host's answer to whether an upload can still publish. Retrace never
/// infers it from errors, time or process liveness.
pub type Quiescence {
  MayPublish
  Quiescent(basis: String)
}

/// What deletion needs from the host: object removal, and the host's own
/// decision on each attempt that might still publish. Both run outside any
/// transaction. Two workers can call them at the same time for one object, so
/// both must allow that. `Missing` from `remove` counts as deleted, so return it
/// only when the store says that this object does not exist.
pub type Eraser {
  Eraser(
    remove: fn(String) -> Result(Nil, StorageError),
    quiesced: fn(WriteAttempt) -> Quiescence,
  )
}

/// What is left of a fenced session. `Erased` is final.
pub type Erasure {
  /// No upload can publish later. Recording rows or objects are left.
  Erasing
  /// This many admitted uploads might still publish, so their objects wait.
  AwaitingWriters(unresolved: Int)
  /// No recording row is left, and every object that was ever uploaded is
  /// deleted.
  Erased
}

/// What one turn of `delete_next` did.
pub type Deletion {
  /// The recording rows of a fenced session had a turn: some of them went,
  /// perhaps the last ones, or none was left.
  RowsCleared(session_id: String, erasure: Erasure)
  /// One object had its turn. `erasure` is `None` for a replaced object of a
  /// recording that is not fenced.
  ObjectTried(
    session_id: String,
    object_key: String,
    outcome: DeleteOutcome,
    erasure: Option(Erasure),
  )
}

pub type DeleteOutcome {
  ObjectDeleted
  /// The host could not say that every upload to this key is over, so nothing
  /// was deleted. The object gets another turn.
  UploadStillOpen
  /// The store answered that it did not delete, for example because the
  /// credentials expired. The object gets another turn. Report it: this is no
  /// error, and without a change on your side it can repeat for ever.
  DeleteRefused
}

/// What one turn of `archive_next` or `archive_segment_next` did.
pub type Archival {
  Archival(session_id: String, outcome: ArchiveOutcome)
}

pub type ArchiveOutcome {
  /// A batch or a segment is in the store now, and no longer in PostgreSQL.
  BatchesArchived
  /// The batches of this segment are larger than 32 MiB together. They stay where
  /// they are, and are not tried again until the session gets a new batch.
  SegmentTooLarge
  /// A fence or another worker changed the session during the turn, so this turn
  /// stopped. If the session still has work, it is due again at once.
  SessionChanged
  /// The store answered that it did not store or return this object, for example
  /// because the credentials expired. The session gets another turn. Report it:
  /// this is no error, and without a change on your side it can repeat for ever.
  ArchiveRefused(object_key: String)
  /// The batch or object with this key is missing or is not what was recorded. The
  /// session gets another turn, and its batches stay where they are. Report it.
  /// `retrace_server/s3` also calls an object missing when the bucket does not
  /// exist, so check the bucket name first.
  ArchiveDamaged(object_key: String)
}

/// Why a worker's turn has no result. Wait before the next call. The item has
/// already given up its turn, so waiting does not hold back the others.
pub type WorkerError {
  StoreUnanswered(session_id: String, object_key: String)
  DatabaseFailed(pog.QueryError)
}

pub type Summary {
  Summary(
    session: Session,
    sequence: Int,
    elapsed_ms: Int,
    pending: Int,
    archived: Int,
  )
}

type Head {
  Head(
    sequence: Int,
    elapsed_ms: Int,
    metadata: String,
    write_digest: Option(String),
  )
}

type Chunk {
  Chunk(
    session_id: String,
    start: Int,
    payload: Option(String),
    digest: String,
    object_key: String,
    end: Int,
    format: Int,
    archive_digest: Option(String),
  )
}

/// Create the schema, or upgrade one from 0.1 or 0.2. A database from before
/// 0.1.0, or from a later version than this one, is refused with
/// `UnsupportedSchema` and stays unchanged. Stop every process that runs an older
/// version first: an upgrade locks every table until it ends. Call it on the pool,
/// not in a transaction, which the pool ends after 5 seconds.
pub fn migrate(db: pog.Connection) -> Result(Nil, Error) {
  use found <- result.try(
    pog.query(schema.found)
    |> select(decode.field(0, decode.string, decode.success), db),
  )
  case found {
    ["marked"] -> {
      use versions <- result.try(
        pog.query("SELECT version::text FROM retrace_schema")
        |> select(decode.field(0, decode.string, decode.success), db),
      )
      case versions == [schema.version] {
        True -> Ok(Nil)
        False ->
          Error(UnsupportedSchema(
            "a different version of retrace_server made this schema",
          ))
      }
    }
    ["old"] ->
      Error(UnsupportedSchema(
        "retrace_tombstones predates write attempts and has no upgrade path; migrate an empty database",
      ))
    // One day, in milliseconds. A large database needs minutes, and Pog's own
    // limit of 5 seconds would end every try.
    _ -> pog.query(schema.upgrade) |> pog.timeout(86_400_000) |> run(db)
  }
}

fn head_decoder() -> decode.Decoder(Head) {
  use sequence <- decode.field(0, decode.int)
  use elapsed <- decode.field(1, decode.int)
  use metadata <- decode.field(2, decode.string)
  use write_digest <- decode.field(3, decode.optional(decode.string))
  decode.success(Head(sequence, elapsed, metadata, write_digest))
}

fn transaction(
  db: pog.Connection,
  work: fn(pog.Connection) -> Result(value, Error),
) -> Result(value, Error) {
  read_committed(db, Database, work)
}

/// Retrace's own transactions. After waiting for the session lock they must see
/// what the previous holder committed, whatever the database's default is.
fn read_committed(
  db: pog.Connection,
  database: fn(pog.QueryError) -> error,
  work: fn(pog.Connection) -> Result(value, error),
) -> Result(value, error) {
  pog.transaction(db, fn(tx) {
    use _ <- result.try(
      pog.query("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
      |> execute(tx)
      |> result.map_error(database),
    )
    work(tx)
  })
  |> result.map_error(fn(error) {
    case error {
      pog.TransactionQueryError(error) -> database(error)
      pog.TransactionRolledBack(error) -> error
    }
  })
}

/// What ends a turn of archiving before its last step.
type Stop {
  Ended(ArchiveOutcome)
  Unanswered(WorkerError)
}

/// One transaction of a turn of archiving, under the session lock. It commits also
/// when `work` returns a `Stop`. A session that was fenced meanwhile ends the turn.
fn live_transaction(
  db: pog.Connection,
  id: String,
  work: fn(pog.Connection) -> Result(Result(value, Stop), pog.QueryError),
) -> Result(value, Stop) {
  read_committed(db, fn(error) { error }, fn(tx) {
    use _ <- result.try(lock_query(id) |> execute(tx))
    use fence <- result.try(
      pog.query("SELECT session_id FROM retrace_tombstones WHERE session_id=$1")
      |> pog.parameter(pog.text(id))
      |> first(decode.field(0, decode.string, decode.success), tx),
    )
    case fence {
      None -> work(tx)
      Some(_) -> Ok(Error(Ended(SessionChanged)))
    }
  })
  |> result.map_error(fn(error) { Unanswered(DatabaseFailed(error)) })
  |> result.flatten
}

fn run(query: pog.Query(row), db: pog.Connection) -> Result(Nil, Error) {
  execute(query, db) |> result.map_error(Database)
}

fn select(
  query: pog.Query(ignored),
  row: decode.Decoder(row),
  db: pog.Connection,
) -> Result(List(row), Error) {
  rows(query, row, db) |> result.map_error(Database)
}

fn execute(
  query: pog.Query(row),
  db: pog.Connection,
) -> Result(Nil, pog.QueryError) {
  pog.execute(query, db) |> result.replace(Nil)
}

fn rows(
  query: pog.Query(ignored),
  row: decode.Decoder(row),
  db: pog.Connection,
) -> Result(List(row), pog.QueryError) {
  pog.returning(query, row)
  |> pog.execute(db)
  |> result.map(fn(returned) { returned.rows })
}

fn first(
  query: pog.Query(ignored),
  row: decode.Decoder(row),
  db: pog.Connection,
) -> Result(Option(row), pog.QueryError) {
  rows(query, row, db)
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

/// Open a session for the stated metadata. The server chooses the session id
/// and a write token, and stores only a digest of the token. Authenticate the
/// caller first and choose `user_ref` from that authentication where it matters:
/// every later batch of the session must present the token, so whoever opens a
/// session is its only writer.
pub fn open(
  db: pog.Connection,
  metadata: wire.Metadata,
) -> Result(wire.Grant, Error) {
  use _ <- result.try(
    wire.validate_metadata(metadata) |> result.map_error(InvalidBatch),
  )
  let session = wire.session(random_token(16), metadata)
  let token = random_token(32)
  // The session lock, so that a fence waits for the end of the caller's transaction.
  // Otherwise its row turns could end before they can see this row.
  use _ <- result.try(
    pog.query(
      "INSERT INTO retrace_sessions(id,user_ref,metadata,write_digest) SELECT $1,$2,$3,$4 FROM pg_advisory_xact_lock("
      <> lock_key
      <> ")",
    )
    |> pog.parameter(pog.text(session.id))
    |> pog.parameter(pog.text(session.user_ref))
    |> pog.parameter(pog.text(wire.session_json(session) |> json.to_string))
    |> pog.parameter(pog.text(digest(token)))
    |> run(db),
  )
  Ok(wire.Grant(session, token))
}

/// Atomically admit one immutable batch of an open session. Exact retries return
/// its end cursor, including after archival; overlapping or differently chunked
/// input conflicts. An upload whose token does not match the session's is
/// `Unauthorized` and changes nothing.
pub fn accept(db: pog.Connection, upload: wire.Upload) -> Result(Int, Error) {
  transaction(db, fn(tx) { accept_in_transaction(tx, upload) })
}

/// Compose host authorization/accounting in the same caller-owned transaction.
/// The connection MUST already be inside a transaction; this function does not
/// start or commit one. Never nest pog.transaction (Pog 4 commits nested BEGIN).
///
/// Return every database error from your callback, or run a statement that may
/// fail inside a savepoint. After an ignored error PostgreSQL rolls everything
/// back, but Pog 4 still returns `Ok`, and the batch is lost.
pub fn accept_in_transaction(
  tx: pog.Connection,
  upload: wire.Upload,
) -> Result(Int, Error) {
  let batch = upload.batch
  use _ <- result.try(wire.validate(batch) |> result.map_error(InvalidBatch))
  let token_digest = digest(upload.token)
  let payload = wire.encode(batch)
  let digest = digest(payload)
  let metadata = wire.session_json(batch.session) |> json.to_string
  use _ <- result.try(lock_session(tx, batch.session.id))
  use _ <- result.try(require_live(tx, batch.session.id))
  use heads <- result.try(
    pog.query(
      "SELECT sequence,elapsed_ms,metadata,write_digest FROM retrace_sessions WHERE id=$1 FOR NO KEY UPDATE",
    )
    |> pog.parameter(pog.text(batch.session.id))
    |> select(head_decoder(), tx),
  )
  use head <- result.try(case heads {
    [Head(write_digest: Some(expected), ..) as head] ->
      case same_digest(token_digest, expected) {
        True -> Ok(head)
        False -> Error(Unauthorized)
      }
    _ -> Error(Unauthorized)
  })
  let duplicate_decoder = {
    use digest <- decode.field(0, decode.string)
    use sequence <- decode.field(1, decode.int)
    decode.success(#(digest, sequence))
  }
  use duplicates <- result.try(
    pog.query(
      "SELECT digest,end_sequence FROM retrace_chunks WHERE session_id=$1 AND start_sequence=$2",
    )
    |> pog.parameter(pog.text(batch.session.id))
    |> pog.parameter(pog.int(batch.checkpoint.sequence))
    |> select(duplicate_decoder, tx),
  )
  case duplicates {
    [#(existing, end), ..] ->
      case existing == digest {
        True -> Ok(end)
        False -> Error(Conflict)
      }
    [] ->
      case head.sequence == batch.checkpoint.sequence {
        False -> Error(OutOfOrder(head.sequence, batch.checkpoint.sequence))
        True ->
          case
            head.metadata == metadata
            && head.elapsed_ms == batch.checkpoint.elapsed_ms
          {
            False -> Error(Conflict)
            True -> {
              let key =
                "sessions/"
                <> batch.session.id
                <> "/"
                <> int.to_string(batch.checkpoint.sequence)
                <> ".json.gz"
              use _ <- result.try(
                pog.query(
                  "INSERT INTO retrace_chunks(session_id,start_sequence,end_sequence,payload,digest,object_key) VALUES($1,$2,$3,$4,$5,$6)",
                )
                |> pog.parameter(pog.text(batch.session.id))
                |> pog.parameter(pog.int(batch.checkpoint.sequence))
                |> pog.parameter(pog.int(wire.end_sequence(batch)))
                |> pog.parameter(pog.text(payload))
                |> pog.parameter(pog.text(digest))
                |> pog.parameter(pog.text(key))
                |> run(tx),
              )
              use _ <- result.try(
                pog.query(
                  "UPDATE retrace_sessions SET sequence=$2,elapsed_ms=$3,updated_at=now() WHERE id=$1",
                )
                |> pog.parameter(pog.text(batch.session.id))
                |> pog.parameter(pog.int(wire.end_sequence(batch)))
                |> pog.parameter(pog.int(wire.end_time(batch)))
                |> run(tx),
              )
              Ok(wire.end_sequence(batch))
            }
          }
      }
  }
}

fn chunk_decoder() -> decode.Decoder(Chunk) {
  use id <- decode.field(0, decode.string)
  use start <- decode.field(1, decode.int)
  use payload <- decode.field(2, decode.optional(decode.string))
  use digest <- decode.field(3, decode.string)
  use key <- decode.field(4, decode.string)
  use end <- decode.field(5, decode.int)
  use format <- decode.field(6, decode.int)
  use archive_digest <- decode.field(7, decode.optional(decode.string))
  decode.success(Chunk(
    id,
    start,
    payload,
    digest,
    key,
    end,
    format,
    archive_digest,
  ))
}

const chunk_select =
  "SELECT c.session_id,c.start_sequence,c.payload,c.digest,c.object_key,c.end_sequence,c.archive_format,a.digest FROM retrace_chunks c LEFT JOIN retrace_archive_objects a ON a.object_key=c.object_key"

/// Take one turn: archive one pending batch of the session that is due longest.
/// Call it again while it returns `Some`, and wait after `None` or an error. `None`
/// means that nothing is due, or only a session whose row a transaction of yours
/// locks with `FOR UPDATE`. That one keeps its place.
///
/// After `ArchiveRefused`, `ArchiveDamaged` or an error the session waits as long as
/// its last batch is old, at least a minute and at most an hour, so it holds back no
/// other session. After any other outcome it is due again at once. It waits
/// separately for `archive_segment_next`.
///
/// The upload is admitted durably before dispatch and outside the lock, so a failed
/// or lost put leaves an attempt that keeps erasure incomplete until the host proves
/// it quiescent. Two workers take different sessions. If a turn is slower than the
/// wait, a second worker can take the same session. That is safe: both upload the
/// same immutable bytes to the same key.
pub fn archive_next(
  db: pog.Connection,
  store: ObjectStore,
) -> Result(Option(Archival), WorkerError) {
  use id <- archive_turn(
    db,
    "batch",
    "SELECT session_id FROM retrace_chunks WHERE payload IS NOT NULL",
    [],
  )
  use #(attempt, chunk, payload) <- result.try(
    live_transaction(db, id, fn(tx) {
      use pending <- result.try(
        pog.query(
          chunk_select
          <> " WHERE c.session_id=$1 AND c.payload IS NOT NULL ORDER BY c.start_sequence LIMIT 1",
        )
        |> pog.parameter(pog.text(id))
        |> first(chunk_decoder(), tx),
      )
      case pending {
        Some(Chunk(payload: Some(payload), ..) as chunk) -> {
          use attempt <- result.try(admit_write(tx, id, chunk.object_key))
          Ok(Ok(#(attempt, chunk, payload)))
        }
        _ -> Ok(Error(Ended(SessionChanged)))
      }
    }),
  )
  use _ <- result.try(dispatch(
    db,
    store,
    attempt,
    id,
    chunk.object_key,
    compress(payload),
  ))
  use tx <- live_transaction(db, id)
  pog.query(
    "UPDATE retrace_chunks SET payload=NULL WHERE session_id=$1 AND start_sequence=$2 AND digest=$3",
  )
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(chunk.start))
  |> pog.parameter(pog.text(chunk.digest))
  |> execute(tx)
  |> result.replace(Ok(BatchesArchived))
}

/// Take the turn of this kind, `batch` or `segment`, of the session that is due
/// longest among those that `waiting` selects. The turn commits before the work,
/// and already sets the next one as if the work failed. The values for `waiting`
/// start at `$2`.
fn archive_turn(
  db: pog.Connection,
  kind: String,
  waiting: String,
  parameters: List(pog.Value),
  work: fn(String) -> Result(ArchiveOutcome, Stop),
) -> Result(Option(Archival), WorkerError) {
  use claimed <- database(claim_archive(db, kind, waiting, parameters))
  case claimed {
    None -> Ok(None)
    Some(id) -> {
      use outcome <- result.try(case work(id) {
        Ok(outcome) | Error(Ended(outcome)) -> Ok(outcome)
        Error(Unanswered(error)) -> Error(error)
      })
      use _ <- database(case outcome {
        BatchesArchived | SegmentTooLarge | SessionChanged ->
          pog.query(
            "UPDATE retrace_archive_turns SET due_at=now() WHERE session_id=$1 AND kind=$2",
          )
          |> pog.parameter(pog.text(id))
          |> pog.parameter(pog.text(kind))
          |> execute(db)
        ArchiveRefused(_) | ArchiveDamaged(_) -> Ok(Nil)
      })
      Ok(Some(Archival(id, outcome)))
    }
  }
}

/// `None` means that no session is due. When another worker claims the chosen
/// session first, choose again. The choice skips a session that is being deleted,
/// and its lock keeps the chosen one until the turn that refers to it is written.
fn claim_archive(
  db: pog.Connection,
  kind: String,
  waiting: String,
  parameters: List(pog.Value),
) -> Result(Option(String), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use claimed <- decode.field(1, decode.bool)
    decode.success(#(id, claimed))
  }
  use chosen <- result.try(
    pog.query("WITH chosen AS MATERIALIZED (
        SELECT s.id,now()+least(greatest(now()-s.updated_at,interval '1 minute'),interval '1 hour') AS next
        FROM retrace_sessions s LEFT JOIN retrace_archive_turns t ON t.session_id=s.id AND t.kind=$1
        WHERE coalesce(t.due_at,s.created_at)<=now() AND s.id IN (" <> waiting <> ") AND NOT EXISTS (SELECT 1 FROM retrace_tombstones f WHERE f.session_id=s.id)
        ORDER BY coalesce(t.due_at,s.created_at) LIMIT 1
        FOR KEY SHARE OF s SKIP LOCKED
      ), claimed AS (
        INSERT INTO retrace_archive_turns AS t(session_id,kind,due_at) SELECT id,$1,next FROM chosen
        ON CONFLICT(session_id,kind) DO UPDATE SET due_at=EXCLUDED.due_at WHERE t.due_at<=now()
        RETURNING t.session_id
      ) SELECT id,EXISTS(SELECT 1 FROM claimed) FROM chosen")
    |> pog.parameter(pog.text(kind))
    |> list.fold(parameters, _, pog.parameter)
    |> first(decoder, db),
  )
  case chosen {
    None -> Ok(None)
    Some(#(id, True)) -> Ok(Some(id))
    Some(#(_, False)) -> claim_archive(db, kind, waiting, parameters)
  }
}

/// Record, inside the session lock and a committed transaction, that an upload
/// is about to be dispatched. The caller has already checked the fence.
fn admit_write(
  tx: pog.Connection,
  session_id: String,
  key: String,
) -> Result(Int, pog.QueryError) {
  use admitted <- result.try(
    pog.query(
      "INSERT INTO retrace_write_attempts(session_id,object_key) VALUES($1,$2) RETURNING attempt_id",
    )
    |> pog.parameter(pog.text(session_id))
    |> pog.parameter(pog.text(key))
    |> first(decode.field(0, decode.int, decode.success), tx),
  )
  option.to_result(admitted, pog.UnexpectedResultType([]))
}

/// Call put for an admitted attempt, then record what the outcome shows. A
/// returned success means the provider finished the write.
fn dispatch(
  db: pog.Connection,
  store: ObjectStore,
  attempt: Int,
  session_id: String,
  key: String,
  body: BitArray,
) -> Result(Nil, Stop) {
  case store.put(key, body) {
    Ok(_) ->
      settle_write(db, attempt, "completed", Some("put returned success"))
      |> result.map_error(fn(error) { Unanswered(DatabaseFailed(error)) })
    Error(error) -> {
      // Best effort: if recording fails the attempt stays in flight, which is
      // equally unproven.
      let _ = case error {
        Refused ->
          settle_write(db, attempt, "quiesced", Some("the provider refused it"))
        _ -> settle_write(db, attempt, "failed", None)
      }
      Error(case error {
        Unavailable -> Unanswered(StoreUnanswered(session_id, key))
        Refused | Missing | InvalidObject -> Ended(ArchiveRefused(key))
      })
    }
  }
}

/// Move an attempt that might still publish to a state of the given name.
fn settle_write(
  db: pog.Connection,
  attempt: Int,
  state: String,
  basis: Option(String),
) -> Result(Nil, pog.QueryError) {
  pog.query(
    "UPDATE retrace_write_attempts SET state=$2,basis=$3,resolved_at=CASE WHEN $2 IN ('completed','quiesced') THEN clock_timestamp() END,failed_at=CASE WHEN $2='failed' THEN clock_timestamp() ELSE failed_at END WHERE attempt_id=$1 AND state IN ('in_flight','failed')",
  )
  |> pog.parameter(pog.int(attempt))
  |> pog.parameter(pog.text(state))
  |> pog.parameter(pog.nullable(pog.text, basis))
  |> execute(db)
}

fn attempt_decoder() -> decode.Decoder(WriteAttempt) {
  use id <- decode.field(0, decode.int)
  use session <- decode.field(1, decode.string)
  use key <- decode.field(2, decode.string)
  use state <- decode.field(3, decode.string)
  use basis <- decode.field(4, decode.optional(decode.string))
  use admitted <- decode.field(5, decode.int)
  use failed <- decode.field(6, decode.optional(decode.int))
  let state = case state {
    "failed" -> Failed
    "completed" -> Completed
    "quiesced" -> Quiesced
    _ -> InFlight
  }
  decode.success(WriteAttempt(id, session, key, state, basis, admitted, failed))
}

const attempt_select =
  "SELECT attempt_id,session_id,object_key,state,basis,floor(extract(epoch FROM clock_timestamp()-admitted_at))::bigint,floor(extract(epoch FROM clock_timestamp()-failed_at))::bigint FROM retrace_write_attempts"

/// List up to `limit` write attempts of a session, oldest first, with their
/// states and the basis the host gave for each quiescent one.
pub fn write_attempts(
  db: pog.Connection,
  id: String,
  limit: Int,
) -> Result(List(WriteAttempt), Error) {
  pog.query(
    attempt_select <> " WHERE session_id=$1 ORDER BY attempt_id LIMIT $2",
  )
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(int.max(limit, 0)))
  |> select(attempt_decoder(), db)
}

/// Lock a session until the transaction ends, also when it has no row yet. Hash
/// collisions only serialize work.
fn lock_session(db: pog.Connection, id: String) -> Result(Nil, Error) {
  lock_query(id) |> run(db)
}

const lock_key = "hashtextextended('retrace:' || $1, 0)"

fn lock_query(id: String) -> pog.Query(Nil) {
  pog.query("SELECT 1 FROM pg_advisory_xact_lock(" <> lock_key <> ")")
  |> pog.parameter(pog.text(id))
}

fn require_live(db: pog.Connection, id: String) -> Result(Nil, Error) {
  use rows <- result.try(
    pog.query("SELECT session_id FROM retrace_tombstones WHERE session_id=$1")
    |> pog.parameter(pog.text(id))
    |> select(decode.field(0, decode.string, decode.success), db),
  )
  case rows {
    [] -> Ok(Nil)
    _ -> Error(Deleted)
  }
}

/// Commit a permanent fence: the session admits, reads and archives nothing any
/// more. `delete_next` then removes its rows and objects. Confirm the end with
/// `erasure_status`. The caller owns authorization and retention deadlines.
///
/// Fencing an erased session again makes its objects due for a repeated delete,
/// for example after a backup of the store was restored.
pub fn fence(db: pog.Connection, id: String) -> Result(Nil, Error) {
  transaction(db, fn(tx) { fence_in_transaction(tx, id) })
}

/// As fence, within a caller-owned transaction. Does not begin/commit it. Any
/// isolation level will do.
///
/// Return every database error from your callback, or run a statement that may
/// fail inside a savepoint. After an ignored error PostgreSQL rolls everything
/// back, but Pog 4 still returns `Ok`, and the fence does not exist. After your
/// commit, confirm it by calling `erasure_status` on the pool, not on `tx`:
/// `None` means the fence does not exist.
pub fn fence_in_transaction(
  tx: pog.Connection,
  id: String,
) -> Result(Nil, Error) {
  use _ <- result.try(lock_session(tx, id))
  pog.query(
    "INSERT INTO retrace_tombstones(session_id) VALUES($1) ON CONFLICT(session_id) DO UPDATE SET due_at=now()",
  )
  |> pog.parameter(pog.text(id))
  |> run(tx)
}

/// Report what is left of a session: erased, erasing, or waiting for uploads that
/// might still publish. `None` means the session has no fence. Ask at any time;
/// once it is `Erased` it stays so.
pub fn erasure_status(
  db: pog.Connection,
  id: String,
) -> Result(Option(Erasure), Error) {
  erasure(db, id) |> result.map_error(Database)
}

fn erasure(
  db: pog.Connection,
  id: String,
) -> Result(Option(Erasure), pog.QueryError) {
  let decoder = {
    use unresolved <- decode.field(0, decode.int)
    use left <- decode.field(1, decode.bool)
    decode.success(case unresolved, left {
      0, False -> Erased
      0, True -> Erasing
      _, _ -> AwaitingWriters(unresolved)
    })
  }
  pog.query(
    "SELECT (SELECT count(*) FROM retrace_write_attempts a WHERE a.session_id=t.session_id AND a.state IN ('in_flight','failed')),
      EXISTS(SELECT 1 FROM retrace_sessions s WHERE s.id=t.session_id)
      OR EXISTS(SELECT 1 FROM retrace_deletion_objects d WHERE d.session_id=t.session_id AND d.deleted_at IS NULL)
    FROM retrace_tombstones t WHERE t.session_id=$1",
  )
  |> pog.parameter(pog.text(id))
  |> first(decoder, db)
}

/// Take one turn of deletion, for whatever is due: some recording rows of a
/// fenced session, or one object. Call it again while it returns `Some`. `None`
/// means that nothing is due, and an error that you should wait.
///
/// When rows and first deletes are both due, each is equally likely to be next. So
/// while the store is down and first deletes are due, about half of the calls still
/// remove rows, and the others fail. Within a kind the one due longest goes first.
/// Repeats come when neither is due. An object that could not be deleted is
/// due again after as long as it has been listed, at least a minute and at most an
/// hour, so it holds back no other.
///
/// The objects of a fenced session are deleted again every `interval_seconds`,
/// which covers a restored backup and an upload that the host wrongly called over.
pub fn delete_next(
  db: pog.Connection,
  eraser: Eraser,
  interval_seconds: Int,
) -> Result(Option(Deletion), WorkerError) {
  // A turn that is lost comes again after a minute.
  let rows = fn() {
    pog.query(
      "UPDATE retrace_tombstones SET due_at=now()+interval '1 minute' WHERE session_id=(SELECT session_id FROM retrace_tombstones WHERE due_at<=now() ORDER BY due_at LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING session_id",
    )
    |> first(
      decode.field(0, decode.string, fn(id) { decode.success(Rows(id)) }),
      db,
    )
  }
  let new = fn() {
    claim_object(db, "deleted_at IS NULL AND due_at<=now() ORDER BY due_at", [])
  }
  let repeat = fn() {
    claim_object(
      db,
      "deleted_at IS NOT NULL AND due_at<=now() ORDER BY due_at",
      [],
    )
  }
  let order = case int.random(2) {
    0 -> [rows, new, repeat]
    _ -> [new, rows, repeat]
  }
  use claimed <- database(
    list.fold(order, Ok(None), fn(found, claim) {
      case found {
        Ok(None) -> claim()
        _ -> found
      }
    }),
  )
  case claimed {
    None -> Ok(None)
    Some(Rows(id)) -> {
      use _ <- database(clear_rows(db, id))
      use state <- database(erasure(db, id))
      Ok(Some(RowsCleared(id, option.unwrap(state, Erasing))))
    }
    Some(Object(id, key)) -> {
      let interval = Some(int.max(interval_seconds, 1))
      use outcome <- result.try(delete_object(db, eraser, id, key, interval))
      use state <- database(erasure(db, id))
      Ok(Some(ObjectTried(id, key, outcome, state)))
    }
  }
}

/// Take one step for this fenced session now, due or not, and report what is
/// left. `None` means the session has no fence. Once the session is erased, each
/// call repeats the delete of one object.
pub fn erase(
  db: pog.Connection,
  eraser: Eraser,
  id: String,
) -> Result(Option(Erasure), WorkerError) {
  use state <- database(erasure(db, id))
  use _ <- result.try(case state {
    None -> Ok(Nil)
    Some(_) -> {
      use cleared <- database(clear_rows(db, id))
      case cleared {
        True -> Ok(Nil)
        False -> {
          use claimed <- database(
            claim_object(
              db,
              "session_id=$1 ORDER BY deleted_at IS NOT NULL,due_at",
              [id],
            ),
          )
          case claimed {
            Some(Object(_, key)) ->
              delete_object(db, eraser, id, key, None) |> result.replace(Nil)
            _ -> Ok(Nil)
          }
        }
      }
    }
  })
  use state <- database(erasure(db, id))
  Ok(state)
}

fn database(
  result: Result(a, pog.QueryError),
  next: fn(a) -> Result(b, WorkerError),
) -> Result(b, WorkerError) {
  result |> result.map_error(DatabaseFailed) |> result.try(next)
}

/// Remove at most 500 batches and 16 MiB of a fenced session's rows. Once no batch
/// is left, handle at most 5000 rows of each other kind. So a step stays far below
/// the 5 seconds a pooled connection is held. `False` means that no turn was open.
///
/// The session row goes last, when every object key that has an upload is listed.
/// So a fenced session without that row has no other rows, and all its keys are
/// listed. The fence itself cannot list them: its transaction may belong to the
/// host and may not see every upload. For the same reason the objects deleted
/// before the fence become due for their repeats here.
fn clear_rows(db: pog.Connection, id: String) -> Result(Bool, pog.QueryError) {
  use tx <- read_committed(db, fn(error) { error })
  // Run one statement and return how many rows it handled. PostgreSQL's statistics
  // may be older than a large session. So a limited list is an array, and new keys
  // come from EXCEPT: both read their rows once, not again for every other row.
  let step = fn(sql) {
    pog.query(sql)
    |> pog.parameter(pog.text(id))
    |> pog.execute(tx)
    |> result.map(fn(returned) { returned.count })
  }
  use _ <- result.try(lock_query(id) |> execute(tx))
  use open <- result.try(step(
    "SELECT 1 FROM retrace_tombstones WHERE session_id=$1 AND due_at<'infinity'",
  ))
  use <- bool.guard(open == 0, Ok(False))
  use _ <- result.try(step(
    "UPDATE retrace_sessions SET user_ref='',metadata='',write_digest=NULL WHERE id=$1 AND metadata<>''",
  ))
  use _ <- result.try(step(
    "DELETE FROM retrace_chunks WHERE session_id=$1 AND start_sequence=ANY(ARRAY(
      SELECT start_sequence FROM (
        SELECT start_sequence,row_number() OVER (ORDER BY start_sequence) AS n,
          sum(coalesce(octet_length(payload),0)) OVER (ORDER BY start_sequence) AS bytes
        FROM (SELECT start_sequence,payload FROM retrace_chunks WHERE session_id=$1 ORDER BY start_sequence LIMIT 500) few
      ) sized WHERE n=1 OR bytes<=16777216))",
  ))
  use batches <- result.try(step(
    "SELECT 1 FROM retrace_chunks WHERE session_id=$1 LIMIT 1",
  ))
  // A statement that reaches its limit may leave some.
  use more <- result.try(case batches {
    0 ->
      list.try_map(
        [
          "INSERT INTO retrace_deletion_objects(session_id,object_key) SELECT session_id,object_key FROM retrace_write_attempts WHERE session_id=$1 EXCEPT SELECT session_id,object_key FROM retrace_deletion_objects WHERE session_id=$1 LIMIT 5000",
          "UPDATE retrace_deletion_objects SET due_at=now() WHERE session_id=$1 AND object_key=ANY(ARRAY(SELECT object_key FROM retrace_deletion_objects WHERE session_id=$1 AND deleted_at IS NOT NULL AND due_at>now() LIMIT 5000))",
          "DELETE FROM retrace_archive_objects WHERE object_key=ANY(ARRAY(SELECT object_key FROM retrace_archive_objects WHERE session_id=$1 LIMIT 5000))",
          "DELETE FROM retrace_archive_deferrals WHERE session_id=$1 AND start_sequence=ANY(ARRAY(SELECT start_sequence FROM retrace_archive_deferrals WHERE session_id=$1 LIMIT 5000))",
        ],
        step,
      )
      |> result.map(list.contains(_, 5000))
    _ -> Ok(True)
  })
  use _ <- result.try(list.try_each(
    case more {
      True -> ["UPDATE retrace_tombstones SET due_at=now() WHERE session_id=$1"]
      False -> [
        "DELETE FROM retrace_sessions WHERE id=$1",
        "UPDATE retrace_tombstones SET due_at='infinity' WHERE session_id=$1",
      ]
    },
    step,
  ))
  Ok(True)
}

/// What one call takes a turn for.
type Claim {
  Rows(session_id: String)
  Object(session_id: String, key: String)
}

/// Take the turn of one object. It commits before the host or the store is
/// asked, and already sets the next turn as if this one failed.
fn claim_object(
  db: pog.Connection,
  which: String,
  parameters: List(String),
) -> Result(Option(Claim), pog.QueryError) {
  let decoder = {
    use session <- decode.field(0, decode.string)
    use key <- decode.field(1, decode.string)
    decode.success(Object(session, key))
  }
  pog.query(
    "UPDATE retrace_deletion_objects SET due_at=now()+least(greatest(now()-listed_at,interval '1 minute'),interval '1 hour') WHERE (session_id,object_key)=(SELECT session_id,object_key FROM retrace_deletion_objects WHERE "
    <> which
    <> " LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING session_id,object_key",
  )
  |> list.fold(parameters, _, fn(query, value) {
    pog.parameter(query, pog.text(value))
  })
  |> first(decoder, db)
}

/// Delete one claimed object, with no connection held while the host or the store
/// is asked: the pool drops one that is held for 5 seconds. A listed key never
/// gets a new upload, so it stays safe to delete, also by two workers.
fn delete_object(
  db: pog.Connection,
  eraser: Eraser,
  session_id: String,
  key: String,
  interval: Option(Int),
) -> Result(DeleteOutcome, WorkerError) {
  use uploads <- database(
    pog.query(
      attempt_select
      <> " WHERE session_id=$1 AND object_key=$2 AND state IN ('in_flight','failed') ORDER BY attempt_id",
    )
    |> pog.parameter(pog.text(session_id))
    |> pog.parameter(pog.text(key))
    |> rows(attempt_decoder(), db),
  )
  use over <- database(
    list.try_map(uploads, fn(upload) {
      case eraser.quiesced(upload) {
        MayPublish -> Ok(False)
        Quiescent(basis) ->
          settle_write(db, upload.id, "quiesced", Some(basis))
          |> result.replace(True)
      }
    }),
  )
  use <- bool.guard(list.contains(over, False), Ok(UploadStillOpen))
  case eraser.remove(key) {
    Ok(_) | Error(Missing) -> {
      // Only the objects of a fenced session are deleted again.
      use _ <- database(
        pog.query(
          "UPDATE retrace_deletion_objects SET deleted_at=coalesce(deleted_at,now()),due_at=CASE WHEN EXISTS(SELECT 1 FROM retrace_tombstones WHERE session_id=$1) THEN coalesce(now()+$3*interval '1 second',due_at) ELSE 'infinity' END WHERE session_id=$1 AND object_key=$2",
        )
        |> pog.parameter(pog.text(session_id))
        |> pog.parameter(pog.text(key))
        |> pog.parameter(pog.nullable(pog.int, interval))
        |> execute(db),
      )
      Ok(ObjectDeleted)
    }
    Error(Refused) | Error(InvalidObject) -> Ok(DeleteRefused)
    Error(Unavailable) -> Error(StoreUnanswered(session_id, key))
  }
}

/// Read at most 128 batches after an absolute cursor. Use the last returned
/// entry's sequence for the next page. Archive payload integrity is checked.
pub fn read(
  db: pog.Connection,
  store: ObjectStore,
  id: String,
  after: Int,
) -> Result(List(Batch), Error) {
  read_page(db, store, id, after, None)
}

/// Read the same ordered, verified page as `read`, with independent adapter calls
/// bounded to `concurrency` (clamped to 1..16). The adapter must be safe to invoke
/// from different processes and bound its external I/O. All read-owned workers
/// terminate before return or when the caller dies; borrowed resources are never
/// stopped. An adapter exception becomes `Storage(Unavailable)`. A deletion
/// fence committed while the page was loading refuses the result.
pub fn read_concurrent(
  db: pog.Connection,
  store: ObjectStore,
  id: String,
  after: Int,
  concurrency: Int,
) -> Result(List(Batch), Error) {
  read_page(db, store, id, after, Some(concurrency))
}

fn read_concurrent_values(
  values: List(a),
  concurrency: Int,
  read: fn(a) -> Result(b, Error),
) -> Result(List(b), Error) {
  read_worker.run(values, concurrency, read, fn(_) { Storage(Unavailable) })
}

fn read_page(
  db: pog.Connection,
  store: ObjectStore,
  id: String,
  after: Int,
  concurrency: Option(Int),
) -> Result(List(Batch), Error) {
  use chunks <- result.try(read_chunks(db, id, after))
  let loaded = load_chunks(store, chunks, concurrency)
  let loaded = case loaded {
    Error(Storage(Missing)) -> {
      use current <- result.try(read_chunks(db, id, after))
      case sources(chunks) != sources(current) {
        True -> load_chunks(store, current, concurrency)
        False -> loaded
      }
    }
    _ -> loaded
  }
  use batches <- result.try(loaded)
  use _ <- result.try(require_live(db, id))
  Ok(batches)
}

fn sources(chunks: List(Chunk)) -> List(#(Int, String, Int)) {
  list.map(chunks, fn(chunk) { #(chunk.start, chunk.object_key, chunk.format) })
}

fn read_chunks(
  db: pog.Connection,
  id: String,
  after: Int,
) -> Result(List(Chunk), Error) {
  use _ <- result.try(require_live(db, id))
  pog.query(
    chunk_select
    <> " WHERE c.session_id=$1 AND c.end_sequence>$2 ORDER BY c.start_sequence LIMIT 128",
  )
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(after))
  |> select(chunk_decoder(), db)
}

fn load_chunks(
  store: ObjectStore,
  chunks: List(Chunk),
  concurrency: Option(Int),
) -> Result(List(Batch), Error) {
  let objects =
    chunks
    |> list.filter(fn(chunk) { chunk.payload == None })
    |> list.map(fn(chunk) { #(chunk.object_key, chunk) })
    |> dict.from_list
    |> dict.values
  let fetch = fn(chunk) {
    use batches <- result.try(read_object(store, chunk))
    Ok(#(chunk.object_key, batches))
  }
  use loaded <- result.try(case concurrency {
    None -> list.try_map(objects, fetch)
    Some(limit) -> read_concurrent_values(objects, limit, fetch)
  })
  let loaded = dict.from_list(loaded)
  list.try_map(chunks, fn(chunk) { batch_for_chunk(chunk, loaded) })
}

fn batch_for_chunk(
  chunk: Chunk,
  loaded: dict.Dict(String, List(Batch)),
) -> Result(Batch, Error) {
  use batch <- result.try(case chunk.payload {
    Some(payload) ->
      case digest(payload) == chunk.digest {
        True ->
          wire.decode_batch(payload) |> result.replace_error(CorruptArchive)
        False -> Error(CorruptArchive)
      }
    None -> {
      use batches <- result.try(
        dict.get(loaded, chunk.object_key)
        |> result.replace_error(CorruptArchive),
      )
      list.find(batches, fn(batch) { batch.checkpoint.sequence == chunk.start })
      |> result.replace_error(CorruptArchive)
    }
  })
  case
    batch.session.id == chunk.session_id
    && wire.end_sequence(batch) == chunk.end
    && digest(wire.encode(batch)) == chunk.digest
  {
    True -> Ok(batch)
    False -> Error(CorruptArchive)
  }
}

fn read_object(store: ObjectStore, chunk: Chunk) -> Result(List(Batch), Error) {
  use body <- result.try(
    store.get(chunk.object_key) |> result.map_error(Storage),
  )
  case chunk.format {
    1 -> {
      use text <- result.try(
        decompress_bounded(body, wire.max_bytes)
        |> result.replace_error(CorruptArchive),
      )
      case digest(text) == chunk.digest {
        True ->
          wire.decode_batch(text)
          |> result.map(fn(batch) { [batch] })
          |> result.replace_error(CorruptArchive)
        False -> Error(CorruptArchive)
      }
    }
    2 -> {
      use text <- result.try(
        decompress_bounded(body, archive.max_bytes)
        |> result.replace_error(CorruptArchive),
      )
      case chunk.archive_digest == Some(digest(text)) {
        True -> archive.decode(text) |> result.replace_error(CorruptArchive)
        False -> Error(CorruptArchive)
      }
    }
    _ -> Error(CorruptArchive)
  }
}

@external(erlang, "retrace_server_ffi", "decompress_bounded")
fn decompress_bounded(body: BitArray, limit: Int) -> Result(String, Nil)

/// Exact user-reference filtering; empty filter lists the 100 latest sessions.
/// Authorization and tenant scoping belong to the hosting service.
pub fn sessions(
  db: pog.Connection,
  user_ref: String,
) -> Result(List(Summary), Error) {
  let decoder = {
    use metadata <- decode.field(0, decode.string)
    use sequence <- decode.field(1, decode.int)
    use elapsed <- decode.field(2, decode.int)
    use pending <- decode.field(3, decode.int)
    use archived <- decode.field(4, decode.int)
    case json.parse(metadata, wire.session_decoder()) {
      Ok(session) ->
        decode.success(Summary(session, sequence, elapsed, pending, archived))
      Error(_) ->
        decode.failure(
          Summary(wire.Session("", "", "", "", ""), 0, 0, 0, 0),
          "session metadata",
        )
    }
  }
  pog.query(
    "SELECT s.metadata,s.sequence,s.elapsed_ms,
    (SELECT count(*) FROM retrace_chunks c WHERE c.session_id=s.id AND c.payload IS NOT NULL),
    (SELECT count(*) FROM retrace_chunks c WHERE c.session_id=s.id AND c.payload IS NULL)
    FROM retrace_sessions s WHERE ($1='' OR s.user_ref=$1) AND s.sequence>0 AND NOT EXISTS (SELECT 1 FROM retrace_tombstones t WHERE t.session_id=s.id) ORDER BY s.updated_at DESC LIMIT 100",
  )
  |> pog.parameter(pog.text(user_ref))
  |> select(decoder, db)
}

@external(erlang, "retrace_server_ffi", "digest")
fn digest(input: String) -> String

/// Compares two digests in time independent of where they differ.
@external(erlang, "retrace_server_ffi", "same_digest")
fn same_digest(given: String, expected: String) -> Bool

/// URL-safe base64 of this many cryptographically strong random bytes.
@external(erlang, "retrace_server_ffi", "random_token")
fn random_token(bytes: Int) -> String

@external(erlang, "retrace_server_ffi", "compress")
fn compress(input: String) -> BitArray

// The plan payload and every generation key commit before any remote write.
// One plan per session bounds temporary duplicate PostgreSQL storage to 32 MiB.
type ArchivePlan {
  ArchivePlan(
    id: String,
    key: String,
    start: Int,
    end: Int,
    digest: String,
    payload: String,
  )
}

fn plan_decoder() -> decode.Decoder(ArchivePlan) {
  use id <- decode.field(0, decode.string)
  use key <- decode.field(1, decode.string)
  use start <- decode.field(2, decode.int)
  use end <- decode.field(3, decode.int)
  use digest <- decode.field(4, decode.string)
  use payload <- decode.field(5, decode.string)
  decode.success(ArchivePlan(id, key, start, end, digest, payload))
}

/// The chunks `c` of sessions `s` that are in no segment yet, without those of a
/// segment that was too large and has no new batch since.
const unsegmented =
  " FROM retrace_chunks c JOIN retrace_sessions s ON s.id=c.session_id WHERE (c.payload IS NOT NULL OR c.archive_format=1) AND NOT EXISTS(SELECT 1 FROM retrace_archive_deferrals d WHERE d.session_id=c.session_id AND d.observed_sequence=s.sequence AND c.start_sequence>=d.start_sequence AND c.end_sequence<=d.end_sequence)"

/// Take one turn: compact one range of the idle session that is due longest into a
/// verified immutable generation containing at most 1000 events in whole original
/// batches. A late arrival replaces its partially filled segment. The batches of a
/// segment that is too large stay readable and unchanged instead of splitting a
/// small session. An unfinished plan of the session is resumed first, also when the
/// session is not idle.
///
/// Use the result as that of `archive_next`. Sessions wait by the same rule. The
/// host owns scheduling (usually 60s idle).
pub fn archive_segment_next(
  db: pog.Connection,
  store: ObjectStore,
  idle_seconds: Int,
) -> Result(Option(Archival), WorkerError) {
  use id <- archive_turn(
    db,
    "segment",
    "SELECT session_id FROM retrace_archive_objects WHERE state='planned' UNION ALL SELECT c.session_id"
      <> unsegmented
      <> " AND s.updated_at<=now()-($2 * interval '1 second')",
    [pog.int(int.max(idle_seconds, 0))],
  )
  use plan <- result.try(prepare_segment(db, store, id))
  publish_plan(db, store, plan)
}

type Snapshot {
  Snapshot(id: String, start: Int, end: Int, head: Int, chunks: List(Chunk))
}

type Preparation {
  Planned(ArchivePlan)
  Gather(Snapshot)
}

fn prepare_segment(
  db: pog.Connection,
  store: ObjectStore,
  id: String,
) -> Result(ArchivePlan, Stop) {
  use preparation <- result.try(snapshot_segment(db, id))
  case preparation {
    Planned(plan) -> Ok(plan)
    Gather(snapshot) -> {
      // Remote reads never hold the admission lock or a database connection.
      let gathered = gather_archive(store, snapshot.chunks, dict.new(), [], 0)
      use tx <- live_transaction(db, id)
      use existing <- result.try(planned_for(tx, id))
      use unchanged <- result.try(snapshot_unchanged(tx, snapshot))
      case existing, unchanged, gathered {
        Some(plan), _, _ -> Ok(Ok(plan))
        None, False, _ -> Ok(Error(Ended(SessionChanged)))
        None, True, Error(stop) -> Ok(Error(stop))
        None, True, Ok(loaded) ->
          case option.to_result(loaded, Nil) |> result.try(archive.encode) {
            Error(_) ->
              defer_segment(tx, id, snapshot.start, snapshot.end, snapshot.head)
            Ok(payload) -> reserve_plan(tx, snapshot, payload)
          }
      }
    }
  }
}

fn planned_for(
  db: pog.Connection,
  id: String,
) -> Result(Option(ArchivePlan), pog.QueryError) {
  pog.query(
    "SELECT session_id,object_key,start_sequence,end_sequence,digest,payload FROM retrace_archive_objects WHERE session_id=$1 AND state='planned'",
  )
  |> pog.parameter(pog.text(id))
  |> first(plan_decoder(), db)
}

fn snapshot_segment(
  db: pog.Connection,
  id: String,
) -> Result(Preparation, Stop) {
  live_transaction(db, id, fn(tx) {
    use existing <- result.try(planned_for(tx, id))
    case existing {
      Some(plan) -> Ok(Ok(Planned(plan)))
      None -> {
        let candidate_decoder = {
          use start <- decode.field(0, decode.int)
          use end <- decode.field(1, decode.int)
          use head <- decode.field(2, decode.int)
          decode.success(#(start, end, head))
        }
        // A competing worker may already have compacted them all.
        use pending <- result.try(
          pog.query(
            "SELECT c.start_sequence,c.end_sequence,s.sequence"
            <> unsegmented
            <> " AND c.session_id=$1 ORDER BY c.start_sequence LIMIT 1",
          )
          |> pog.parameter(pog.text(id))
          |> first(candidate_decoder, tx),
        )
        case pending {
          None -> Ok(Error(Ended(SessionChanged)))
          Some(#(candidate_start, candidate_end, head)) -> {
            use preceding <- result.try(
              pog.query(
                "SELECT start_sequence FROM retrace_archive_objects WHERE session_id=$1 AND state='current' AND end_sequence=$2 AND $3-start_sequence<=$4 ORDER BY start_sequence DESC LIMIT 1",
              )
              |> pog.parameter(pog.text(id))
              |> pog.parameter(pog.int(candidate_start))
              |> pog.parameter(pog.int(candidate_end))
              |> pog.parameter(pog.int(archive.max_events))
              |> first(decode.field(0, decode.int, decode.success), tx),
            )
            let start = option.unwrap(preceding, candidate_start)
            let bounds_decoder = {
              use end <- decode.field(0, decode.int)
              use bytes <- decode.field(1, decode.int)
              decode.success(#(end, bytes))
            }
            use bounds <- result.try(
              pog.query(
                "SELECT coalesce(max(end_sequence),$2),coalesce(sum(octet_length(payload)),0)::bigint FROM retrace_chunks WHERE session_id=$1 AND start_sequence>=$2 AND end_sequence<=$2+$3",
              )
              |> pog.parameter(pog.text(id))
              |> pog.parameter(pog.int(start))
              |> pog.parameter(pog.int(archive.max_events))
              |> first(bounds_decoder, tx),
            )
            let bound = option.unwrap(bounds, #(start, 0))
            case bound.0 <= start, bound.1 > archive.max_batch_bytes {
              True, _ -> Ok(Error(Ended(SessionChanged)))
              False, True -> defer_segment(tx, id, start, bound.0, head)
              False, False -> {
                use chunks <- result.try(
                  pog.query(
                    chunk_select
                    <> " WHERE c.session_id=$1 AND c.start_sequence>=$2 AND c.end_sequence<=$3 ORDER BY c.start_sequence LIMIT $4",
                  )
                  |> pog.parameter(pog.text(id))
                  |> pog.parameter(pog.int(start))
                  |> pog.parameter(pog.int(bound.0))
                  |> pog.parameter(pog.int(archive.max_events))
                  |> rows(chunk_decoder(), tx),
                )
                Ok(Ok(Gather(Snapshot(id, start, bound.0, head, chunks))))
              }
            }
          }
        }
      }
    }
  })
}

fn snapshot_unchanged(
  db: pog.Connection,
  snapshot: Snapshot,
) -> Result(Bool, pog.QueryError) {
  let decoder = {
    use start <- decode.field(0, decode.int)
    use end <- decode.field(1, decode.int)
    use key <- decode.field(2, decode.string)
    use format <- decode.field(3, decode.int)
    use hash <- decode.field(4, decode.string)
    use inline <- decode.field(5, decode.bool)
    decode.success(#(start, end, key, format, hash, inline))
  }
  use current <- result.try(
    pog.query(
      "SELECT start_sequence,end_sequence,object_key,archive_format,digest,payload IS NOT NULL FROM retrace_chunks WHERE session_id=$1 AND start_sequence>=$2 AND end_sequence<=$3 ORDER BY start_sequence LIMIT $4",
    )
    |> pog.parameter(pog.text(snapshot.id))
    |> pog.parameter(pog.int(snapshot.start))
    |> pog.parameter(pog.int(snapshot.end))
    |> pog.parameter(pog.int(archive.max_events))
    |> rows(decoder, db),
  )
  use overlap <- result.try(
    pog.query(
      "SELECT object_key FROM retrace_archive_objects WHERE session_id=$1 AND state='current' AND start_sequence<$3 AND end_sequence>$2 AND (start_sequence<$2 OR end_sequence>$3) LIMIT 1",
    )
    |> pog.parameter(pog.text(snapshot.id))
    |> pog.parameter(pog.int(snapshot.start))
    |> pog.parameter(pog.int(snapshot.end))
    |> rows(decode.field(0, decode.string, decode.success), db),
  )
  let original =
    list.map(snapshot.chunks, fn(c) {
      #(c.start, c.end, c.object_key, c.format, c.digest, c.payload != None)
    })
  Ok(current == original && overlap == [])
}

fn defer_segment(
  db: pog.Connection,
  id: String,
  start: Int,
  end: Int,
  head: Int,
) -> Result(Result(value, Stop), pog.QueryError) {
  use _ <- result.try(
    pog.query(
      "INSERT INTO retrace_archive_deferrals(session_id,start_sequence,end_sequence,observed_sequence) VALUES($1,$2,$3,$4) ON CONFLICT(session_id,start_sequence) DO UPDATE SET end_sequence=EXCLUDED.end_sequence,observed_sequence=EXCLUDED.observed_sequence",
    )
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.int(start))
    |> pog.parameter(pog.int(end))
    |> pog.parameter(pog.int(head))
    |> execute(db),
  )
  Ok(Error(Ended(SegmentTooLarge)))
}

fn reserve_plan(
  db: pog.Connection,
  snapshot: Snapshot,
  payload: String,
) -> Result(Result(ArchivePlan, Stop), pog.QueryError) {
  let hash = digest(payload)
  // Random, so that a key listed for deletion is never planned again.
  let key =
    "sessions/"
    <> snapshot.id
    <> "/segments/"
    <> int.to_string(snapshot.start)
    <> "-"
    <> int.to_string(snapshot.end)
    <> "-"
    <> random_token(16)
    <> ".ndjson.gz"
  let plan =
    ArchivePlan(snapshot.id, key, snapshot.start, snapshot.end, hash, payload)
  use _ <- result.try(
    pog.query(
      "INSERT INTO retrace_archive_objects(session_id,object_key,start_sequence,end_sequence,digest,state,payload) VALUES($1,$2,$3,$4,$5,'planned',$6)",
    )
    |> pog.parameter(pog.text(snapshot.id))
    |> pog.parameter(pog.text(key))
    |> pog.parameter(pog.int(snapshot.start))
    |> pog.parameter(pog.int(snapshot.end))
    |> pog.parameter(pog.text(hash))
    |> pog.parameter(pog.text(payload))
    |> execute(db),
  )
  Ok(Ok(plan))
}

fn gather_archive(
  store: ObjectStore,
  chunks: List(Chunk),
  cached: dict.Dict(String, List(Batch)),
  accumulated: List(Batch),
  bytes: Int,
) -> Result(Option(List(Batch)), Stop) {
  case chunks {
    [] -> Ok(Some(list.reverse(accumulated)))
    [chunk, ..rest] -> {
      case chunk.payload == None && chunk.format == 1 {
        True -> {
          // Per-batch objects inflate to at most 1 MiB each. Bound each window,
          // then discard its cache before fetching more remote objects.
          let window =
            chunks
            |> list.take(16)
            |> list.take_while(fn(c) { c.payload == None && c.format == 1 })
          use batches <- result.try(
            read_worker.run(
              window,
              16,
              fn(c) {
                read_object(store, c)
                |> result.try(fn(loaded) {
                  batch_for_chunk(c, dict.from_list([#(c.object_key, loaded)]))
                })
                |> result.map_error(unreadable(c, _))
              },
              unreadable(_, Storage(Unavailable)),
            ),
          )
          let next_bytes =
            bytes
            + list.fold(batches, 0, fn(total, batch) {
              total + string.byte_size(wire.encode(batch)) + 1
            })
          case next_bytes > archive.max_batch_bytes {
            True -> Ok(None)
            False ->
              gather_archive(
                store,
                list.drop(chunks, list.length(window)),
                cached,
                list.append(list.reverse(batches), accumulated),
                next_bytes,
              )
          }
        }
        False -> {
          // A format-2 object may itself be 32 MiB: read one at a time.
          use available <- result.try(
            case chunk.payload, dict.get(cached, chunk.object_key) {
              Some(_), _ -> Ok(cached)
              None, Ok(_) -> Ok(cached)
              None, Error(_) -> {
                use batches <- result.try(
                  read_object(store, chunk)
                  |> result.map_error(unreadable(chunk, _)),
                )
                Ok(dict.insert(cached, chunk.object_key, batches))
              }
            },
          )
          use batch <- result.try(
            batch_for_chunk(chunk, available)
            |> result.map_error(unreadable(chunk, _)),
          )
          let next_bytes = bytes + string.byte_size(wire.encode(batch)) + 1
          case next_bytes > archive.max_batch_bytes {
            True -> Ok(None)
            False ->
              gather_archive(
                store,
                rest,
                available,
                [batch, ..accumulated],
                next_bytes,
              )
          }
        }
      }
    }
  }
}

/// How the turn ends when a batch cannot be read.
fn unreadable(chunk: Chunk, error: Error) -> Stop {
  unreadable_object(chunk.session_id, chunk.object_key, error)
}

fn unreadable_object(session_id: String, key: String, error: Error) -> Stop {
  case error {
    Storage(Unavailable) -> Unanswered(StoreUnanswered(session_id, key))
    Storage(Refused) -> Ended(ArchiveRefused(key))
    _ -> Ended(ArchiveDamaged(key))
  }
}

fn plan_is_planned(
  tx: pog.Connection,
  plan: ArchivePlan,
) -> Result(Bool, pog.QueryError) {
  use active <- result.try(
    pog.query(
      "SELECT object_key FROM retrace_archive_objects WHERE object_key=$1 AND state='planned'",
    )
    |> pog.parameter(pog.text(plan.key))
    |> rows(decode.field(0, decode.string, decode.success), tx),
  )
  Ok(active != [])
}

// Admission commits before the put, and the put and readback run outside the
// lock, so a fence never waits on a remote call and never mistakes an uncertain
// put for a settled one. Pointers change only after a locked recheck.
fn publish_plan(
  db: pog.Connection,
  store: ObjectStore,
  plan: ArchivePlan,
) -> Result(ArchiveOutcome, Stop) {
  use attempt <- result.try(
    live_transaction(db, plan.id, fn(tx) {
      use active <- result.try(plan_is_planned(tx, plan))
      case active {
        False -> Ok(Error(Ended(SessionChanged)))
        True -> admit_write(tx, plan.id, plan.key) |> result.map(Ok)
      }
    }),
  )
  use _ <- result.try(dispatch(
    db,
    store,
    attempt,
    plan.id,
    plan.key,
    compress(plan.payload),
  ))
  use _ <- result.try(
    store.get(plan.key)
    |> result.map_error(Storage)
    |> result.try(fn(stored) {
      case
        decompress_bounded(stored, archive.max_bytes) == Ok(plan.payload)
        && digest(plan.payload) == plan.digest
      {
        True -> Ok(Nil)
        False -> Error(CorruptArchive)
      }
    })
    |> result.map_error(unreadable_object(plan.id, plan.key, _)),
  )
  use tx <- live_transaction(db, plan.id)
  use active <- result.try(plan_is_planned(tx, plan))
  case active {
    False -> Ok(Error(Ended(SessionChanged)))
    True -> {
      // List every replaced object before changing pointers. A key without
      // an upload has no object.
      use _ <- result.try(
        pog.query(
          "INSERT INTO retrace_deletion_objects(session_id,object_key) SELECT DISTINCT session_id,object_key FROM retrace_chunks WHERE session_id=$1 AND start_sequence>=$2 AND end_sequence<=$3 AND object_key IN (SELECT object_key FROM retrace_write_attempts WHERE session_id=$1)",
        )
        |> pog.parameter(pog.text(plan.id))
        |> pog.parameter(pog.int(plan.start))
        |> pog.parameter(pog.int(plan.end))
        |> execute(tx),
      )
      use _ <- result.try(
        pog.query(
          "DELETE FROM retrace_archive_objects WHERE session_id=$1 AND state='current' AND object_key IN (SELECT object_key FROM retrace_chunks WHERE session_id=$1 AND start_sequence>=$2 AND end_sequence<=$3)",
        )
        |> pog.parameter(pog.text(plan.id))
        |> pog.parameter(pog.int(plan.start))
        |> pog.parameter(pog.int(plan.end))
        |> execute(tx),
      )
      use _ <- result.try(
        pog.query(
          "UPDATE retrace_chunks SET payload=NULL,archive_format=2,object_key=$4 WHERE session_id=$1 AND start_sequence>=$2 AND end_sequence<=$3",
        )
        |> pog.parameter(pog.text(plan.id))
        |> pog.parameter(pog.int(plan.start))
        |> pog.parameter(pog.int(plan.end))
        |> pog.parameter(pog.text(plan.key))
        |> execute(tx),
      )
      use _ <- result.try(
        pog.query(
          "UPDATE retrace_archive_objects SET state='current',payload=NULL WHERE object_key=$1 AND state='planned'",
        )
        |> pog.parameter(pog.text(plan.key))
        |> execute(tx),
      )
      Ok(Ok(BatchesArchived))
    }
  }
}
