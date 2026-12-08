-- Monoplan initial schema. Sqlite-only for now. Multi-account from day one so the
-- SaaS Postgres path can reuse the shape.

-- Each account owns exactly one `docs` row today (its primary doc / Home).
-- The entity exists as a first-class row to make the eventual multi-doc /
-- sharing migration incremental rather than a flag day; see sharing-plan.md.
CREATE TABLE docs (
  id           BLOB PRIMARY KEY,                              -- uuid v7 bytes
  epoch        INTEGER NOT NULL DEFAULT 0,                    -- history epoch, reported on DocOpened; reserved, nothing advances it (no history trimming)
  created_at   INTEGER NOT NULL
);

-- Password material only. Key wraps live on `doc_members`: the DEK is
-- a per-doc key, so the account row never holds one. `recovery_salt` /
-- `recovery_auth_hash` stay here because the recovery *code* is an
-- account credential; the wrap it opens sits on the primary membership.
CREATE TABLE accounts (
  id                          BLOB PRIMARY KEY,                -- uuid v7 bytes
  email                       TEXT UNIQUE NOT NULL
                              CHECK (email = lower(trim(email))), -- canonical form, see server/src/auth/email.rs
  password_hash               BLOB NOT NULL,                   -- SHA-256(client auth_secret)
  password_salt               BLOB NOT NULL,                   -- master_salt for client KDF
  kdf_m_kib                   INTEGER NOT NULL,                -- argon2 memory (KiB)
  kdf_t                       INTEGER NOT NULL,                -- argon2 iterations
  kdf_p                       INTEGER NOT NULL,                -- argon2 parallelism
  primary_doc_id              BLOB NOT NULL REFERENCES docs(id), -- the account's Home doc
  recovery_salt               BLOB,                            -- set at signup (mandatory); NULL only after a future opt-out
  recovery_auth_hash          BLOB,                            -- SHA-256(client recovery_auth_secret)
  created_at                  INTEGER NOT NULL                 -- unix millis
);

-- Membership = access to a doc + this member's copy of the doc's DEK.
-- The row whose doc_id = accounts.primary_doc_id is the member's
-- *primary membership*: its `wrapped_dek` is the Home DEK under the
-- password KEK and `recovery_wrapped_dek` (iff enrolled) the Home DEK
-- under the recovery KEK. On every other row `wrapped_dek` is that
-- doc's DEK under the member's Home DEK and the recovery columns are
-- NULL (spec/encryption.md §Wrap-states). Every account has exactly
-- one `owner` row for its primary doc, inserted at signup; `POST
-- /api/docs` and (later) sharing add rows without touching `accounts`.
-- Password change / reset rewrite the primary membership only; the
-- server cannot tell which key a wrap is under and does not try.
-- `removed_at` is a forward-only revocation marker (sharing-plan.md):
-- the server stops serving the doc, but the member keeps whatever they
-- already pulled.
CREATE TABLE doc_members (
  doc_id                       BLOB NOT NULL REFERENCES docs(id),
  account_id                   BLOB NOT NULL REFERENCES accounts(id),
  role                         TEXT NOT NULL,                  -- 'owner' | 'member'
  wrapped_dek                  BLOB NOT NULL,                  -- primary: Home DEK under password KEK; else: doc DEK under Home DEK
  wrapped_dek_nonce            BLOB NOT NULL,
  recovery_wrapped_dek         BLOB,                           -- primary membership only, iff recovery enrolled
  recovery_wrapped_dek_nonce   BLOB,
  added_at                     INTEGER NOT NULL,               -- unix millis
  removed_at                   INTEGER,                        -- NULL = active
  PRIMARY KEY (doc_id, account_id)
);
CREATE INDEX doc_members_account_id_idx ON doc_members (account_id) WHERE removed_at IS NULL;

-- A sharing link (sharing-plan.md §Invites). The link's 32-byte secret
-- never reaches the server; `id` is an HKDF subkey of it (one-way), and
-- `wrapped_dek` is the doc's DEK under a second, independent subkey, so
-- this row on its own opens nothing. Single use: `consumed_at` is set in
-- the same transaction that inserts the acceptor's `doc_members` row.
-- Revoking deletes the row. Never issued for an account's primary doc.
CREATE TABLE doc_invites (
  id                        BLOB PRIMARY KEY,                -- HKDF(secret, "monoplan/invite_id/v1"), 32 bytes
  doc_id                    BLOB NOT NULL REFERENCES docs(id),
  issued_by_account_id      BLOB NOT NULL REFERENCES accounts(id),
  wrapped_dek               BLOB NOT NULL,                   -- doc DEK under the invite KEK
  wrapped_dek_nonce         BLOB NOT NULL,
  created_at                INTEGER NOT NULL,                -- unix millis
  expires_at                INTEGER NOT NULL,
  consumed_at               INTEGER,                         -- NULL = open
  consumed_by_account_id    BLOB REFERENCES accounts(id)
);
CREATE INDEX doc_invites_doc_id_idx ON doc_invites (doc_id);

CREATE TABLE recovery_sessions (
  token_hash      BLOB PRIMARY KEY,                            -- SHA-256(token)
  account_id      BLOB NOT NULL REFERENCES accounts(id),
  expires_at      INTEGER NOT NULL,
  consumed_at     INTEGER                                      -- nullable; set on /password/reset success
);
CREATE INDEX recovery_sessions_account_id_idx ON recovery_sessions (account_id);

CREATE TABLE devices (
  id                  BLOB PRIMARY KEY,                        -- uuid v7 bytes
  account_id          BLOB NOT NULL REFERENCES accounts(id),
  name                TEXT NOT NULL,
  kind                TEXT NOT NULL,                           -- client-reported: web | macos | linux | windows | ios | android
  auth_token_hash     BLOB NOT NULL,                           -- SHA-256(device_token bytes)
  last_seen_at        INTEGER NOT NULL,
  last_seen_ip        TEXT,                                    -- client IP at last_seen_at; overwritten, never a history
  created_at          INTEGER NOT NULL
);
CREATE INDEX devices_account_id_idx ON devices (account_id);
CREATE INDEX devices_token_hash_idx ON devices (auth_token_hash);

-- Sync store (spec/sync-protocol.md). The server reads a plaintext
-- header on every blob (which ops of which Loro peers it holds) and
-- never the blob. There is no sequence number and no per-device
-- frontier: a device pulls by saying what its doc holds.

-- Where the server stands on each Loro peer of a doc: how many of the
-- peer's ops it holds (in update rows or under the rollups) and the
-- peer's chain value at that count, an opaque 16 bytes it compares for
-- equality. The latest only, not a log. Written in the push
-- transaction; a push is stored only if every span starts at `counter`
-- with `chain`. The counters of a doc's rows are its vector (`sv`).
CREATE TABLE doc_peers (
  doc_id       BLOB NOT NULL REFERENCES docs(id),
  peer         INTEGER NOT NULL,                              -- Loro peer id (u64 bits in a signed column)
  counter      INTEGER NOT NULL,
  chain        BLOB NOT NULL,                                 -- 16 bytes
  PRIMARY KEY (doc_id, peer)
);

-- One row per stored push, as uploaded. `id` is arrival order, which
-- is a causal order (a push is stored only on top of what the server
-- holds); it is private and never on the wire. No per-peer index:
-- compaction keeps a doc to about the rollup threshold of rows, so a
-- pull reads those headers in order and filters in memory.
CREATE TABLE updates (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  doc_id          BLOB NOT NULL REFERENCES docs(id),
  spans           BLOB NOT NULL,                               -- MessagePack [Span]: the header
  device_id       BLOB,                                        -- originating device (uuid bytes)
  payload         BLOB NOT NULL,
  payload_nonce   BLOB NOT NULL,
  created_at      INTEGER NOT NULL
);
CREATE INDEX updates_doc_id_idx ON updates (doc_id, id);

-- A doc's rollups, in order: each holds every op between two vectors
-- in one blob and stands in for the update rows it covers, which are
-- deleted in the transaction that inserts it. The first (`from_vv`
-- NULL) is the head, a Loro snapshot that loads on its own; each later
-- one starts where the one before ends (`from_vv` = its `vv`). Never
-- deleted.
CREATE TABLE rollups (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  doc_id          BLOB NOT NULL REFERENCES docs(id),
  from_vv         BLOB,                                        -- MessagePack Vv; NULL = the head
  vv              BLOB NOT NULL,                               -- MessagePack Vv, sorted by peer
  payload         BLOB NOT NULL,
  payload_nonce   BLOB NOT NULL,
  created_at      INTEGER NOT NULL
);
CREATE INDEX rollups_doc_id_idx ON rollups (doc_id, id);

-- One row per stored attachment blob (spec/attachments.md). The row is
-- the record: the bytes sit in the blob store under <doc_id>/<id>, and
-- a stored object with no row is garbage. The server cannot read the
-- doc, so it never knows whether a blob is still referenced; clients
-- tombstone (`deleted_at`) and the purge task removes the row and the
-- bytes after the grace period. Quota sums `bytes` over live rows.
CREATE TABLE doc_files (
  doc_id        BLOB NOT NULL REFERENCES docs(id),
  id            BLOB NOT NULL,                                 -- 16 bytes, client-chosen
  bytes         INTEGER NOT NULL,                              -- stored (ciphertext) size
  device_id     BLOB,                                          -- uploader; not surfaced to clients
  created_at    INTEGER NOT NULL,
  deleted_at    INTEGER,                                       -- tombstone; purged after the grace period
  PRIMARY KEY (doc_id, id)
);
CREATE INDEX doc_files_deleted_at_idx ON doc_files (deleted_at) WHERE deleted_at IS NOT NULL;
