//// The tables that retrace_server 0.2.0 creates, for the upgrade check.

pub const statements = [
  "CREATE TABLE retrace_tombstones (session_id text PRIMARY KEY, fenced_at timestamptz NOT NULL DEFAULT now(), reconciled_at timestamptz, checked_at timestamptz)",
  "CREATE TABLE retrace_deletion_objects (session_id text NOT NULL REFERENCES retrace_tombstones(session_id), object_key text NOT NULL, deleted_at timestamptz, PRIMARY KEY(session_id,object_key))",
  "CREATE TABLE retrace_write_attempts (
      attempt_id bigserial PRIMARY KEY, session_id text NOT NULL, object_key text NOT NULL,
      state text NOT NULL DEFAULT 'in_flight' CHECK(state IN ('in_flight','failed','completed','quiesced')),
      basis text, admitted_at timestamptz NOT NULL DEFAULT clock_timestamp(), failed_at timestamptz,
      resolved_at timestamptz,
      CHECK((state IN ('in_flight','failed'))=(resolved_at IS NULL)), CHECK(state<>'failed' OR failed_at IS NOT NULL))",
  "CREATE INDEX retrace_write_attempts_session ON retrace_write_attempts(session_id, state)",
  "CREATE TABLE retrace_sessions (
      id text PRIMARY KEY, user_ref text NOT NULL, metadata text NOT NULL,
      sequence bigint NOT NULL DEFAULT 0, elapsed_ms bigint NOT NULL DEFAULT 0,
      created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now())",
  "ALTER TABLE retrace_sessions ADD COLUMN write_digest text",
  "CREATE INDEX retrace_user_sessions ON retrace_sessions(user_ref, updated_at DESC)",
  "CREATE TABLE retrace_chunks (
      session_id text NOT NULL REFERENCES retrace_sessions(id), start_sequence bigint NOT NULL,
      end_sequence bigint NOT NULL, payload text, digest text NOT NULL, object_key text NOT NULL,
      PRIMARY KEY(session_id, start_sequence))",
  "ALTER TABLE retrace_chunks ADD COLUMN archive_format smallint NOT NULL DEFAULT 1 CHECK(archive_format IN (1,2))",
  "CREATE TABLE retrace_archive_objects (
      object_key text PRIMARY KEY, session_id text NOT NULL REFERENCES retrace_sessions(id),
      start_sequence bigint NOT NULL, end_sequence bigint NOT NULL, digest text NOT NULL,
      state text NOT NULL CHECK(state IN ('planned','current','retired')), payload text,
      created_at timestamptz NOT NULL DEFAULT now(), last_deleted_at timestamptz,
      CHECK(end_sequence>start_sequence), CHECK((state='planned')=(payload IS NOT NULL)))",
  "CREATE UNIQUE INDEX retrace_archive_one_plan ON retrace_archive_objects(session_id) WHERE state='planned'",
  "CREATE UNIQUE INDEX retrace_archive_current_segment ON retrace_archive_objects(session_id,start_sequence) WHERE state='current'",
  "CREATE TABLE retrace_archive_deferrals (
      session_id text NOT NULL REFERENCES retrace_sessions(id), start_sequence bigint NOT NULL,
      end_sequence bigint NOT NULL, observed_sequence bigint NOT NULL,
      PRIMARY KEY(session_id,start_sequence))",
]
