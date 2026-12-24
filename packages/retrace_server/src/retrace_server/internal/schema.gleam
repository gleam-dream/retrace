//// The stored schema and the one statement that brings a database to it.

/// The version that `upgrade` writes to `retrace_schema`.
pub const version = "1"

/// What a database holds: `marked` once `upgrade` has run, `old` from before
/// 0.1.0, and `open` when `upgrade` can run, so empty or from 0.1 or 0.2.
pub const found =
  "SELECT CASE
  WHEN to_regclass('retrace_schema') IS NOT NULL THEN 'marked'
  WHEN to_regclass('retrace_tombstones') IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid=to_regclass('retrace_tombstones') AND attname='checked_at' AND NOT attisdropped) THEN 'old'
  ELSE 'open' END"

/// Create the schema, or upgrade one from 0.1 or 0.2, and write the marker. It is
/// one statement, so it happens completely or not at all, also when the client
/// stops waiting for it.
pub const upgrade = "DO $retrace$
DECLARE released boolean;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('retrace:migrate',0));
  IF to_regclass('retrace_schema') IS NOT NULL THEN RETURN; END IF;
  released := to_regclass('retrace_tombstones') IS NOT NULL;

  -- due_at: when the recording rows get their next turn, or infinity after the last.
  CREATE TABLE IF NOT EXISTS retrace_tombstones (
    session_id text PRIMARY KEY, fenced_at timestamptz NOT NULL DEFAULT now(),
    due_at timestamptz NOT NULL DEFAULT now());
  -- deleted_at is set once and never cleared. due_at: when the object gets its
  -- next turn, for its first delete or for a repeat.
  CREATE TABLE IF NOT EXISTS retrace_deletion_objects (
    session_id text NOT NULL, object_key text NOT NULL, deleted_at timestamptz,
    listed_at timestamptz NOT NULL DEFAULT now(), due_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(session_id,object_key));
  CREATE TABLE IF NOT EXISTS retrace_write_attempts (
    attempt_id bigserial PRIMARY KEY, session_id text NOT NULL, object_key text NOT NULL,
    state text NOT NULL DEFAULT 'in_flight' CHECK(state IN ('in_flight','failed','completed','quiesced')),
    basis text, admitted_at timestamptz NOT NULL DEFAULT clock_timestamp(), failed_at timestamptz,
    resolved_at timestamptz,
    CHECK((state IN ('in_flight','failed'))=(resolved_at IS NULL)), CHECK(state<>'failed' OR failed_at IS NOT NULL));
  CREATE TABLE IF NOT EXISTS retrace_sessions (
    id text PRIMARY KEY, user_ref text NOT NULL, metadata text NOT NULL,
    sequence bigint NOT NULL DEFAULT 0, elapsed_ms bigint NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
  -- Sessions admitted before server-issued identity have no digest, so no
  -- upload can prove them and they accept no further batches.
  ALTER TABLE retrace_sessions ADD COLUMN IF NOT EXISTS write_digest text;
  CREATE TABLE IF NOT EXISTS retrace_chunks (
    session_id text NOT NULL REFERENCES retrace_sessions(id), start_sequence bigint NOT NULL,
    end_sequence bigint NOT NULL, payload text, digest text NOT NULL, object_key text NOT NULL,
    PRIMARY KEY(session_id, start_sequence));
  ALTER TABLE retrace_chunks ADD COLUMN IF NOT EXISTS archive_format smallint NOT NULL DEFAULT 1 CHECK(archive_format IN (1,2));
  CREATE TABLE IF NOT EXISTS retrace_archive_objects (
    object_key text PRIMARY KEY, session_id text NOT NULL REFERENCES retrace_sessions(id),
    start_sequence bigint NOT NULL, end_sequence bigint NOT NULL, digest text NOT NULL,
    state text NOT NULL CHECK(state IN ('planned','current')), payload text,
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK(end_sequence>start_sequence), CHECK((state='planned')=(payload IS NOT NULL)));
  CREATE TABLE IF NOT EXISTS retrace_archive_deferrals (
    session_id text NOT NULL REFERENCES retrace_sessions(id), start_sequence bigint NOT NULL,
    end_sequence bigint NOT NULL, observed_sequence bigint NOT NULL,
    PRIMARY KEY(session_id,start_sequence));
  -- When a session gets its next turn of `archive_next` (batch) or
  -- `archive_segment_next` (segment). Without a row it has had no turn yet and is due.
  -- Not in retrace_sessions: a host transaction at repeatable read that uploads a
  -- batch would fail after a turn had changed the row that it locks.
  CREATE TABLE IF NOT EXISTS retrace_archive_turns (
    session_id text NOT NULL REFERENCES retrace_sessions(id) ON DELETE CASCADE,
    kind text NOT NULL CHECK(kind IN ('batch','segment')), due_at timestamptz NOT NULL,
    PRIMARY KEY(session_id,kind));

  IF released THEN
    ALTER TABLE retrace_deletion_objects
      DROP CONSTRAINT IF EXISTS retrace_deletion_objects_session_id_fkey,
      ADD COLUMN listed_at timestamptz NOT NULL DEFAULT now(),
      ADD COLUMN due_at timestamptz NOT NULL DEFAULT now();
    -- Since 0.1.0 every upload is recorded, so a key without one has no object.
    DELETE FROM retrace_deletion_objects d WHERE d.deleted_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM retrace_write_attempts a WHERE a.session_id=d.session_id AND a.object_key=d.object_key);
    -- Replaced objects, and every uploaded key of a session fenced already. An
    -- object that was deleted after all its uploads were over counts as deleted. All
    -- are due: 0.2 also took a missing bucket for a deleted object.
    INSERT INTO retrace_deletion_objects(session_id,object_key,deleted_at)
      SELECT a.session_id,a.object_key,CASE WHEN bool_and(coalesce(a.resolved_at<o.last_deleted_at,false)) THEN max(o.last_deleted_at) END
      FROM retrace_write_attempts a LEFT JOIN retrace_archive_objects o ON o.object_key=a.object_key AND o.state='retired'
      WHERE o.object_key IS NOT NULL OR EXISTS (SELECT 1 FROM retrace_tombstones t WHERE t.session_id=a.session_id)
      GROUP BY a.session_id,a.object_key
      ON CONFLICT DO NOTHING;
    DELETE FROM retrace_archive_objects WHERE state='retired';
    ALTER TABLE retrace_archive_objects DROP COLUMN last_deleted_at,
      DROP CONSTRAINT IF EXISTS retrace_archive_objects_state_check,
      ADD CONSTRAINT retrace_archive_objects_state_check CHECK(state IN ('planned','current'));
    UPDATE retrace_sessions SET user_ref='',metadata='',write_digest=NULL
      WHERE id IN (SELECT session_id FROM retrace_tombstones);
    ALTER TABLE retrace_tombstones DROP COLUMN reconciled_at, DROP COLUMN checked_at,
      ADD COLUMN due_at timestamptz NOT NULL DEFAULT now();
    UPDATE retrace_tombstones t SET due_at='infinity'
      WHERE NOT EXISTS (SELECT 1 FROM retrace_sessions s WHERE s.id=t.session_id);
  END IF;

  CREATE INDEX IF NOT EXISTS retrace_tombstones_due ON retrace_tombstones(due_at);
  CREATE INDEX IF NOT EXISTS retrace_deletion_first ON retrace_deletion_objects(due_at) WHERE deleted_at IS NULL;
  CREATE INDEX IF NOT EXISTS retrace_deletion_repeats ON retrace_deletion_objects(due_at) WHERE deleted_at IS NOT NULL;
  CREATE INDEX IF NOT EXISTS retrace_write_attempts_session ON retrace_write_attempts(session_id, state);
  CREATE INDEX IF NOT EXISTS retrace_user_sessions ON retrace_sessions(user_ref, updated_at DESC);
  -- The batches that still have work for `archive_next` or `archive_segment_next`.
  CREATE INDEX IF NOT EXISTS retrace_chunks_unsegmented ON retrace_chunks(session_id) WHERE payload IS NOT NULL OR archive_format=1;
  CREATE INDEX IF NOT EXISTS retrace_archive_session ON retrace_archive_objects(session_id);
  CREATE UNIQUE INDEX IF NOT EXISTS retrace_archive_one_plan ON retrace_archive_objects(session_id) WHERE state='planned';
  CREATE UNIQUE INDEX IF NOT EXISTS retrace_archive_current_segment ON retrace_archive_objects(session_id,start_sequence) WHERE state='current';
  CREATE TABLE retrace_schema (version int NOT NULL);
  INSERT INTO retrace_schema VALUES (" <> version <> ");
END $retrace$"
