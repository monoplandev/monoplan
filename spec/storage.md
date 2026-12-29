# Storage

Sqlite for now. One database file per server instance. Single-tenant (one account per server) is *not* assumed — the schema is multi-account from day one because the SaaS Postgres path will reuse the same shape.

Every account owns exactly one `docs` row — its **primary doc** (the Home) — and holds an `owner` row for it in `doc_members`. Access to a doc *is* an active `doc_members` row, and the doc's DEK is wrapped per membership (`encryption.md`). The primary membership's wrap is under the password KEK (the Home DEK is the account key); every other membership's wrap is under the Home DEK. See `sharing-plan.md` for what remains (invites, member management).

## Schema (`server/migrations/*.sql`, all applied)

```sql
CREATE TABLE docs (
  id           BLOB PRIMARY KEY,                            -- uuid v7
  epoch        INTEGER NOT NULL DEFAULT 0,                  -- history epoch, reported on DocOpened; reserved, nothing advances it (§Epochs)
  created_at   INTEGER NOT NULL
);
-- Standalone entity; no FK back to accounts. Access is a `doc_members`
-- row (below).

CREATE TABLE accounts (
  id                          BLOB PRIMARY KEY,            -- uuid v7
  email                       TEXT UNIQUE NOT NULL,
  password_hash               BLOB NOT NULL,               -- SHA-256(client auth_secret)
  password_salt               BLOB NOT NULL,               -- master_salt for client KDF
  kdf_m_kib, kdf_t, kdf_p     INTEGER NOT NULL,            -- argon2 params (three columns)
  primary_doc_id              BLOB NOT NULL REFERENCES docs(id),  -- the account's Home doc
  recovery_salt               BLOB,                        -- present iff recovery code opted in
  recovery_auth_hash          BLOB,                        -- SHA-256(client recovery_auth_secret)
  max_file_bytes              INTEGER,                     -- attachment allowance; NULL = the server's max_account_file_bytes
  created_at                  INTEGER NOT NULL             -- unix millis
);
-- Password material only. No key wraps: the DEK is a doc key, held per
-- membership below. The recovery *code* is an account credential (salt +
-- auth hash live here); the wrap it opens is on the primary membership.

CREATE TABLE doc_members (
  doc_id                       BLOB NOT NULL REFERENCES docs(id),
  account_id                   BLOB NOT NULL REFERENCES accounts(id),
  role                         TEXT NOT NULL,              -- 'owner' | 'member'
  wrapped_dek                  BLOB NOT NULL,              -- primary membership: Home DEK under the password KEK; any other: this doc's DEK under the Home DEK
  wrapped_dek_nonce            BLOB NOT NULL,
  recovery_wrapped_dek         BLOB,                       -- primary membership only, iff enrolled: Home DEK under the recovery KEK; NULL elsewhere
  recovery_wrapped_dek_nonce   BLOB,
  added_at                     INTEGER NOT NULL,
  removed_at                   INTEGER,                    -- NULL = active; set = forward-only revocation
  PRIMARY KEY (doc_id, account_id)
);
CREATE INDEX doc_members_account_id_idx ON doc_members (account_id) WHERE removed_at IS NULL;
-- One `owner` row per account for its primary doc, written at signup. An
-- active row is the access decision for `OpenDoc`. The row whose
-- doc_id = accounts.primary_doc_id is the *primary membership*: the only
-- row password change / reset rewrite, and the only row recovery reads.
-- The server cannot tell which key a wrap is under; the primary-doc id
-- is the client's cue (encryption.md §Wrap-states).

CREATE TABLE doc_invites (
  id                        BLOB PRIMARY KEY,              -- HKDF(secret, "monoplan/invite_id/v1"), 32 bytes
  doc_id                    BLOB NOT NULL REFERENCES docs(id),
  issued_by_account_id      BLOB NOT NULL REFERENCES accounts(id),
  wrapped_dek               BLOB NOT NULL,                 -- doc DEK under the invite KEK (sharing-plan.md §Invites)
  wrapped_dek_nonce         BLOB NOT NULL,
  created_at                INTEGER NOT NULL,              -- unix millis
  expires_at                INTEGER NOT NULL,
  consumed_at               INTEGER,                       -- NULL = open; set on accept (single use)
  consumed_by_account_id    BLOB REFERENCES accounts(id)
);
CREATE INDEX doc_invites_doc_id_idx ON doc_invites (doc_id);
-- A sharing link. The link's secret never reaches the server: `id` is a
-- one-way HKDF subkey of it and `wrapped_dek` is under a second subkey, so
-- the row opens nothing on its own. Accept inserts the `doc_members` row
-- and stamps `consumed_at` in one transaction; revoke deletes the row.
-- Never issued for an account's primary doc.

CREATE TABLE recovery_sessions (
  token_hash      BLOB PRIMARY KEY,                        -- SHA-256(token)
  account_id      BLOB NOT NULL REFERENCES accounts(id),
  expires_at      INTEGER NOT NULL,
  consumed_at     INTEGER                                  -- nullable; set on /password/reset success
);
CREATE INDEX recovery_sessions_account_id_idx ON recovery_sessions (account_id);

CREATE TABLE devices (
  id              BLOB PRIMARY KEY,                        -- uuid v7
  account_id      BLOB NOT NULL REFERENCES accounts(id),
  name            TEXT NOT NULL,
  kind            TEXT NOT NULL,                           -- client-reported: web | macos | linux | windows | ios | android
  auth_token_hash BLOB NOT NULL,                           -- SHA-256(device_token bytes)
  last_seen_at    INTEGER NOT NULL,
  last_seen_ip    TEXT,                                    -- client IP at last_seen_at; overwritten, never a history
  created_at      INTEGER NOT NULL
);
CREATE INDEX devices_account_id_idx ON devices (account_id);
CREATE INDEX devices_token_hash_idx ON devices (auth_token_hash);

-- Sync store (sync-protocol.md). The server reads a plaintext header on
-- every blob (which ops of which Loro peers it holds) and never the
-- blob. There is no sequence number and no per-device frontier: a
-- device pulls by saying what its doc holds.

-- Where the server stands on each Loro peer of a doc: how many of the
-- peer's ops it holds (in update rows or under the rollups) and the
-- peer's chain value at that count, an opaque 16 bytes it compares for
-- equality. The latest only, not a log. Written in the push
-- transaction; a push is stored only if every span starts at `counter`
-- with `chain`. The counters of a doc's rows are its vector (`sv`).
CREATE TABLE doc_peers (
  doc_id       BLOB NOT NULL REFERENCES docs(id),
  peer         INTEGER NOT NULL,                           -- Loro peer id (u64 bits in a signed column)
  counter      INTEGER NOT NULL,
  chain        BLOB NOT NULL,                              -- 16 bytes
  PRIMARY KEY (doc_id, peer)
);

-- One row per stored push, as uploaded. `id` is arrival order, which
-- is a causal order (a push is stored only on top of what the server
-- holds); it is private and never on the wire.
CREATE TABLE updates (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  doc_id          BLOB NOT NULL REFERENCES docs(id),
  spans           BLOB NOT NULL,                           -- MessagePack [Span]: the header
  device_id       BLOB,                                    -- originating device (uuid bytes)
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
  from_vv         BLOB,                                    -- MessagePack Vv; NULL = the head
  vv              BLOB NOT NULL,                           -- MessagePack Vv, sorted by peer
  payload         BLOB NOT NULL,
  payload_nonce   BLOB NOT NULL,
  created_at      INTEGER NOT NULL
);
CREATE INDEX rollups_doc_id_idx ON rollups (doc_id, id);

-- One row per stored attachment blob (attachments.md). The bytes sit in
-- the blob store under <doc_id>/<id>, never in sqlite; the row is the
-- record, and a stored object with no row is garbage.
CREATE TABLE doc_files (
  doc_id        BLOB NOT NULL REFERENCES docs(id),
  id            BLOB NOT NULL,              -- 16 bytes, client-chosen
  bytes         INTEGER NOT NULL,           -- stored (ciphertext) size
  device_id     BLOB,                       -- uploader; not surfaced to clients
  created_at    INTEGER NOT NULL,
  deleted_at    INTEGER,                    -- tombstone; purged after the grace period
  PRIMARY KEY (doc_id, id)
);
CREATE INDEX doc_files_bytes_idx ON doc_files (doc_id, bytes);  -- covers the quota's sum
CREATE INDEX doc_files_deleted_at_idx ON doc_files (deleted_at) WHERE deleted_at IS NOT NULL;
```

Attachment bytes live outside the database, behind the blob store (`attachments.md` §Server): by default an `attachments` directory beside the database file, one subdirectory per doc. The quota is the doc owner's: the sum of `bytes` over every row, tombstoned ones included, across every doc that account owns, against `accounts.max_file_bytes` or, while that is null, the server's `max_account_file_bytes`. Deleting a doc or an account deletes the rows in the same transaction as everything else under the doc, and the stored bytes right after it.

`doc_peers` has one row per peer the doc has ever seen: one per device per local copy (`peer-id-plan.md`). It is the only place the server's vector lives; nothing recomputes it from the rows, so compaction never has to.

A doc's rollups form one ordered list: the head (`from_vv IS NULL`) followed by zero or more rollups, each linking to the row before it (`from_vv = previous.vv`, enforced in the insert transaction). A fresh device's pull is the whole list in `id` order, then the surviving update rows. See `sync-protocol.md` §"Rollups and compaction".

There is no per-peer index on `updates`. Compaction keeps a doc's update rows to about the rollup threshold, so a pull reads those headers in arrival order and filters in memory.

Nothing is stored per device for sync: no frontier, no ack. `GET /api/devices` reports no sync position.

## Insertion order at signup

`docs` has no FK back to `accounts`, but `accounts.primary_doc_id` references `docs(id)`. The signup transaction is therefore:

1. `INSERT INTO docs(id, created_at) …` — mint the primary doc id.
2. `INSERT INTO accounts(…, primary_doc_id = <doc id from step 1>)`.
3. `INSERT INTO doc_members(doc_id, account_id, role = 'owner', wrapped_dek, …, recovery_wrapped_dek, …)` — the wraps the client posted (both of the Home DEK).
4. `INSERT INTO devices(…)` for the signup device.

All in one tx with `BEGIN IMMEDIATE`. The invariant "`accounts.primary_doc_id` always points to a real `docs` row" is enforced by the FK; "every doc has at least one owner membership" is held by application code.

## Compaction

Compaction is the server's delete, and it happens in the transaction that inserts a rollup (`insert_rollup`), not on a timer:

1. Delete every `updates` row of the doc whose spans all sit under the new rollup's `vv`. Those ops are in the rollup, so nothing is lost.
2. Rollup rows are never deleted. The list is one head plus every rollup since; replacing it (re-head, or a trimmed head) is not built, and the pruning rule will be written with it.

There is no horizon and no per-device state in the decision. A device behind the newest rollup downloads it whole on its next pull; a device behind the head downloads the head, once.

`doc_peers` is not touched by compaction: the server still holds those ops, under the rollup.

## Epochs

Reserved. An **epoch** would be a span of a doc's history that shares one Loro root, advancing only when a *trimmed* (Loro shallow) head is accepted, the one lossy step in the storage story. History trimming is not built or designed against this store (`sync-protocol.md` §Not built), so `docs.epoch` is 0 everywhere and nothing advances it. It is reported on `DocOpened` and the replica keeps it (`Replica::server_epoch`); no row is stamped with it.


## Sqlite settings

- WAL mode (`PRAGMA journal_mode=WAL`).
- `PRAGMA synchronous=NORMAL` for write throughput; durability is per-WAL-checkpoint.
- `PRAGMA busy_timeout=5000`.
- `PRAGMA foreign_keys=ON`.

## Migrations

Incremental since 2026-12-29: the hosted server holds test users' data, and it is E2EE, so a wiped database cannot be rebuilt for them.

- Files in `server/migrations/`, numbered, listed in order in `MIGRATIONS` (`server/src/db.rs`). Startup applies each one the `_migrations` ledger does not name, in its own transaction with its ledger row.
- A schema change is a new file. A file that has been deployed is never edited: the ledger goes by name, so existing databases would skip the edit. One not yet deployed may still be edited.
- They are to be squashed into a single `001_init.sql` for the release server, which starts on a fresh database.

## Open questions

- Backup story for self-hosted (online backup via `VACUUM INTO`? out of scope for now).
