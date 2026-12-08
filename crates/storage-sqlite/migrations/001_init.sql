-- Shared local doc storage (spec/local-storage.md): snapshot + WAL
-- crash recovery, what the device believes the server holds, and the
-- fork-check chain, per spec/vv-wal-separation.md and
-- spec/vv-sync-plan.md "Device store". This is the generic, client-agnostic
-- portion of the schema; callers that need their own tables (e.g. the
-- CLI's `account` identity row) supply them as extra migrations
-- through `open_with_extra`, sharing the same db file and
-- `_migrations` ledger.

CREATE TABLE docs (
  id                    BLOB PRIMARY KEY,    -- uuid v7 bytes; matches server-side docs.id
  created_at            INTEGER NOT NULL,    -- unix seconds (unixepoch())
  -- What the device believes the server holds: a MessagePack `Sv`
  -- (per peer: op count and the peer's chain value there), written by
  -- the replica and opaque here. The push base. A lower bound, so it
  -- is not written atomically with anything: an older value costs one
  -- refused push and a pull. NULL = never synced. There is no pull
  -- cursor: a device pulls by saying what its doc holds.
  server_known_vv       BLOB,
  -- The latest chain value seen from the server for each other peer,
  -- at an op count this device holds (a MessagePack `Sv`, opaque
  -- here). What lets this device re-upload another device's ops after
  -- a server rewind. NULL = none seen.
  peer_chains           BLOB,
  -- The chain over this device's own ops in this doc (the fork check):
  -- how many of them are under it, and the 16-byte value there. Written
  -- in the same transaction as the WAL row of every batch of own ops,
  -- so a store that loses the batch loses the value with it. NULL
  -- value = no own ops yet (the empty chain).
  chain_end             INTEGER NOT NULL DEFAULT 0,
  chain                 BLOB,
  -- Unix millis of the last successful online flush; NULL = never.
  -- Observability only — nothing in the sync path reads it.
  last_sync_at          INTEGER,
  -- This device's Loro peer id in this doc (spec/peer-id-plan.md): a
  -- random 63-bit value minted with the row, so every boot commits
  -- under the same peer and the doc's version vector does not grow per
  -- process start. It lives on this row on purpose: the peer is only
  -- safe to mint under while this device holds every op it has written
  -- to the doc, so it must go when the local history goes — with the
  -- row, or re-minted by whatever clears the history and keeps the row.
  -- 63 bits keeps it clear of u64::MAX, which Loro reserves.
  peer_id               INTEGER NOT NULL DEFAULT (random() & 9223372036854775807)
);

-- The local WAL: encrypted Loro updates applied after the snapshot,
-- replayed in `local_seq` order on boot. Pure crash recovery — rows
-- are pruned whenever a snapshot contains them (full Loro snapshots
-- retain history, so even unsent local operations survive folding and
-- re-derive from `server_known_vv`).
CREATE TABLE wal (
  doc_id        BLOB NOT NULL REFERENCES docs(id),
  local_seq     INTEGER NOT NULL,          -- dense, per-doc, storage-assigned
  payload       BLOB NOT NULL,              -- EncryptedBlob.ciphertext (DEK-sealed)
  payload_nonce BLOB NOT NULL,              -- EncryptedBlob.nonce
  created_at    INTEGER NOT NULL,
  PRIMARY KEY (doc_id, local_seq)
);

CREATE TABLE snapshots (
  doc_id          BLOB PRIMARY KEY REFERENCES docs(id),
  up_to_local_seq INTEGER NOT NULL,         -- local-counter high-water at write time (keeps local_seq monotonic after a prune); NOT a replay cutoff
  payload         BLOB NOT NULL,            -- EncryptedBlob.ciphertext (full-history snapshot)
  payload_nonce   BLOB NOT NULL,
  created_at      INTEGER NOT NULL
);

-- The chain value at the end of every batch of own ops ever saved
-- (and every value adopted from the server), written with the batch.
-- Kept for good, 24 bytes a row, and not pruned by a snapshot: a push
-- ends at a batch end, and after a lost ack or a server rewind the
-- server may stand at any push end this device ever made. The fork
-- check looks up the value at the count the server reports.
CREATE TABLE chain_ends (
  doc_id   BLOB NOT NULL REFERENCES docs(id),
  ends_at  INTEGER NOT NULL,                -- own op count the value stands for
  chain    BLOB NOT NULL,                   -- 16 bytes
  PRIMARY KEY (doc_id, ends_at)
) WITHOUT ROWID;
