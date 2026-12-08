//! Native sqlite `LocalStorage` for Monoplan.
//!
//! `SqliteStorage` is the native implementation of `monoplan_core::LocalStorage`:
//! plain `rusqlite` behind a `Mutex`, synchronously durable (the trait
//! method returns only after the `INSERT`/`UPDATE` commits). The generic
//! schema is `migrations/001_init.sql` — an encrypted `wal` log plus one
//! `snapshots` row per doc, what the device believes the server holds
//! (`server_known_vv`, `peer_chains`), and the fork-check chain (the
//! head on the doc's row, `chain_ends` for the value at every batch
//! end), keyed by `doc_id`. See `spec/vv-wal-separation.md` and
//! `spec/vv-sync-plan.md` §"Device store" for the model.
//!
//! This crate was hoisted out of the CLI so an FFI build (Apple, future
//! native clients) can share the exact same storage without pulling in
//! the CLI. It stays deliberately client-agnostic: it owns only the
//! shared doc-storage tables and the `_migrations` ledger. A caller that
//! needs its own tables (the CLI's singleton `account` identity row)
//! supplies them as *extra* migrations via [`SqliteStorage::open_with_extra`],
//! so identity and the doc cache share one db file and one transactional
//! store. Boot / seed / load glue lives in `monoplan_core::storage` — it is
//! generic over the trait and DEK-holding, so it belongs beside the trait,
//! not here.
//!
//! `core/` must stay wasm-clean, so this crate — not `monoplan-core` — is
//! where `rusqlite` lands.

use std::path::Path;
use std::sync::{Arc, Mutex};

use monoplan_core::{
    BootState, ChainHead, DocId, LocalSeq, LocalStorage, SnapshotRow, StorageError, WalRow,
};
use monoplan_protocol::{Chain, EncryptedBlob};
use rusqlite::{Connection, OptionalExtension, params};

const MIGRATION_001: &str = include_str!("../migrations/001_init.sql");

#[derive(Debug, thiserror::Error)]
pub enum DbError {
    #[error("sqlite: {0}")]
    Sqlite(#[from] rusqlite::Error),
}

/// Native `LocalStorage` over a sqlite file.
///
/// `Clone` is shallow: clones share one `Connection` behind the
/// `Arc<Mutex>`, so a replica and its owning session can both hold a
/// handle to the *same* db without a second file open. WAL + the `Mutex`
/// serialise their accesses.
#[derive(Clone)]
pub struct SqliteStorage {
    conn: Arc<Mutex<Connection>>,
}

impl SqliteStorage {
    /// Open (creating + migrating if needed) the sqlite file at `path`,
    /// applying only the generic doc-storage schema.
    pub fn open(path: &Path) -> Result<Self, DbError> {
        Self::open_with_extra(path, &[])
    }

    /// As [`open`](Self::open), but also apply caller-supplied extra
    /// migrations against the same db file after the core schema. Each
    /// entry is `(ledger_name, sql)`; `ledger_name` must be distinct from
    /// the core `"001_init"` and from every other extra migration, since
    /// the shared `_migrations` table dedupes by name. Used by the CLI to
    /// add its `account` table to the same file (see spec/cli.md).
    pub fn open_with_extra(path: &Path, extra: &[(&str, &str)]) -> Result<Self, DbError> {
        let mut conn = Connection::open(path)?;
        apply_pragmas(&conn)?;
        run_migrations(&mut conn, extra)?;
        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
        })
    }

    /// Wrap an already-open, already-migrated connection. Lets a caller
    /// that opened the db another way (or wants a second `SqliteStorage`
    /// view over an existing handle) reuse it — the shared connection is
    /// the single serialisation point.
    pub fn from_connection(conn: Arc<Mutex<Connection>>) -> Self {
        Self { conn }
    }

    /// The shared connection handle. Exposed so callers can run their own
    /// (non-doc) queries — e.g. the CLI's `account` / sync-cursor rows —
    /// against the same transactional store the trait writes to.
    pub fn connection(&self) -> &Arc<Mutex<Connection>> {
        &self.conn
    }
}

fn apply_pragmas(conn: &Connection) -> Result<(), DbError> {
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=NORMAL;
         PRAGMA busy_timeout=5000;
         PRAGMA foreign_keys=ON;",
    )?;
    Ok(())
}

fn run_migrations(conn: &mut Connection, extra: &[(&str, &str)]) -> Result<(), DbError> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS _migrations (
           name        TEXT PRIMARY KEY,
           applied_at  INTEGER NOT NULL
         );",
    )?;
    apply_migration(conn, "001_init", MIGRATION_001)?;
    for (name, sql) in extra {
        apply_migration(conn, name, sql)?;
    }
    Ok(())
}

fn apply_migration(c: &mut Connection, name: &str, sql: &str) -> Result<(), DbError> {
    if migration_applied(c, name)? {
        return Ok(());
    }
    let tx = c.transaction()?;
    tx.execute_batch(sql)?;
    tx.execute(
        "INSERT INTO _migrations (name, applied_at) VALUES (?, ?)",
        params![name, now_millis()],
    )?;
    tx.commit()?;
    Ok(())
}

fn migration_applied(c: &Connection, name: &str) -> Result<bool, DbError> {
    let found = c
        .query_row("SELECT 1 FROM _migrations WHERE name = ?", [name], |r| {
            r.get::<_, i64>(0)
        })
        .map(|_| true)
        .or_else(|e| match e {
            rusqlite::Error::QueryReturnedNoRows => Ok(false),
            other => Err(other),
        })?;
    Ok(found)
}

fn now_millis() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

impl LocalStorage for SqliteStorage {
    fn boot(&self, doc_id: DocId) -> Result<BootState, StorageError> {
        let conn = self.conn.lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();

        let snapshot = conn
            .query_row(
                "SELECT up_to_local_seq, payload, payload_nonce FROM snapshots WHERE doc_id = ?1",
                [&id],
                |r| {
                    Ok(SnapshotRow {
                        up_to_local_seq: LocalSeq(r.get::<_, i64>(0)? as u64),
                        payload: blob_from(r.get(1)?, r.get(2)?),
                    })
                },
            )
            .optional()
            .map_err(backend)?;

        // Replay every surviving row: `write_snapshot` already pruned
        // the prefix the snapshot contains.
        let mut wal_bytes = 0u64;
        let replay = {
            let mut stmt = conn
                .prepare(
                    "SELECT local_seq, payload, payload_nonce FROM wal
                     WHERE doc_id = ?1 ORDER BY local_seq",
                )
                .map_err(backend)?;
            let rows = stmt
                .query_map(params![id], |r| {
                    Ok(WalRow {
                        local_seq: LocalSeq(r.get::<_, i64>(0)? as u64),
                        payload: blob_from(r.get(1)?, r.get(2)?),
                    })
                })
                .map_err(backend)?;
            let rows = rows
                .collect::<rusqlite::Result<Vec<_>>>()
                .map_err(backend)?;
            for row in &rows {
                wal_bytes += (row.payload.ciphertext.len() + row.payload.nonce.len()) as u64;
            }
            rows
        };

        let last_local_seq = LocalSeq(max_local_seq(&conn, &id)?);
        // Read from the doc's row, never derived from the WAL rows
        // (which folding prunes).
        type DocCols = (Option<Vec<u8>>, Option<Vec<u8>>, i64, Option<Vec<u8>>);
        let (server_known_vv, peer_chains, chain_end, chain): DocCols = conn
            .query_row(
                "SELECT server_known_vv, peer_chains, chain_end, chain
                 FROM docs WHERE id = ?1",
                [&id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
            .map_err(backend)?
            .unwrap_or((None, None, 0, None));
        let chain_head = ChainHead {
            end: chain_end as i32,
            chain: match chain {
                Some(bytes) => chain_from(&bytes)?,
                None => Chain::EMPTY,
            },
        };

        Ok(BootState {
            snapshot,
            replay,
            last_local_seq,
            server_known_vv: server_known_vv.unwrap_or_default(),
            peer_chains: peer_chains.unwrap_or_default(),
            chain_head,
            wal_bytes,
        })
    }

    fn append_local_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
        head: ChainHead,
    ) -> Result<LocalSeq, StorageError> {
        let mut conn = self.conn.lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        // One transaction: the batch, the chain head over it and the
        // kept record of the value at its end roll back together.
        let tx = conn.transaction().map_err(backend)?;
        ensure_doc(&tx, &id)?;
        let next = max_local_seq(&tx, &id)? + 1;
        tx.execute(
            "INSERT INTO wal (doc_id, local_seq, payload, payload_nonce, created_at)
             VALUES (?1, ?2, ?3, ?4, unixepoch())",
            params![id, next as i64, payload.ciphertext, payload.nonce],
        )
        .map_err(backend)?;
        set_chain(&tx, &id, head)?;
        tx.commit().map_err(backend)?;
        Ok(LocalSeq(next))
    }

    fn append_remote_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
    ) -> Result<LocalSeq, StorageError> {
        let conn = self.conn.lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        ensure_doc(&conn, &id)?;
        let next = max_local_seq(&conn, &id)? + 1;
        conn.execute(
            "INSERT INTO wal (doc_id, local_seq, payload, payload_nonce, created_at)
             VALUES (?1, ?2, ?3, ?4, unixepoch())",
            params![id, next as i64, payload.ciphertext, payload.nonce],
        )
        .map_err(backend)?;
        Ok(LocalSeq(next))
    }

    fn write_snapshot(
        &self,
        doc_id: DocId,
        cutoff: LocalSeq,
        payload: EncryptedBlob,
    ) -> Result<(), StorageError> {
        let mut conn = self.conn.lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        let tx = conn.transaction().map_err(backend)?;
        ensure_doc(&tx, &id)?;
        // Record the current high-water (before pruning drops the rows
        // carrying it) so post-prune appends stay monotonic.
        let high_water = max_local_seq(&tx, &id)? as i64;
        tx.execute(
            "INSERT INTO snapshots
               (doc_id, up_to_local_seq, payload, payload_nonce, created_at)
             VALUES (?1, ?2, ?3, ?4, unixepoch())
             ON CONFLICT(doc_id) DO UPDATE SET
               up_to_local_seq = excluded.up_to_local_seq,
               payload         = excluded.payload,
               payload_nonce   = excluded.payload_nonce,
               created_at      = excluded.created_at",
            params![id, high_water, payload.ciphertext, payload.nonce],
        )
        .map_err(backend)?;
        // Prune the folded prefix unconditionally — the full-history
        // snapshot provably contains every row at or below the cutoff,
        // including unsent local operations (upload is VV-derived, not
        // row-derived). Rows appended after the cutoff survive.
        tx.execute(
            "DELETE FROM wal WHERE doc_id = ?1 AND local_seq <= ?2",
            params![id, cutoff.0 as i64],
        )
        .map_err(backend)?;
        tx.commit().map_err(backend)?;
        Ok(())
    }

    fn write_sync_state(
        &self,
        doc_id: DocId,
        server_known_vv: &[u8],
        peer_chains: &[u8],
    ) -> Result<(), StorageError> {
        let conn = self.conn.lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        ensure_doc(&conn, &id)?;
        conn.execute(
            "UPDATE docs SET server_known_vv = ?2, peer_chains = ?3 WHERE id = ?1",
            params![id, server_known_vv, peer_chains],
        )
        .map_err(backend)?;
        Ok(())
    }

    fn chain_at(&self, doc_id: DocId, end: i32) -> Result<Option<Chain>, StorageError> {
        let conn = self.conn.lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        conn.query_row(
            "SELECT chain FROM chain_ends WHERE doc_id = ?1 AND ends_at = ?2",
            params![id, end],
            |r| r.get::<_, Vec<u8>>(0),
        )
        .optional()
        .map_err(backend)?
        .map(|bytes| chain_from(&bytes))
        .transpose()
    }

    fn adopt_chain(&self, doc_id: DocId, head: ChainHead) -> Result<(), StorageError> {
        let mut conn = self.conn.lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        let tx = conn.transaction().map_err(backend)?;
        ensure_doc(&tx, &id)?;
        set_chain(&tx, &id, head)?;
        tx.commit().map_err(backend)?;
        Ok(())
    }
}

/// Set the doc's chain head and record its value at `head.end`. Call
/// inside the transaction that saves what the value covers.
fn set_chain(conn: &Connection, id: &[u8], head: ChainHead) -> Result<(), StorageError> {
    conn.execute(
        "UPDATE docs SET chain_end = ?2, chain = ?3 WHERE id = ?1",
        params![id, head.end, head.chain.0.to_vec()],
    )
    .map_err(backend)?;
    conn.execute(
        "INSERT INTO chain_ends (doc_id, ends_at, chain) VALUES (?1, ?2, ?3)
         ON CONFLICT(doc_id, ends_at) DO UPDATE SET chain = excluded.chain",
        params![id, head.end, head.chain.0.to_vec()],
    )
    .map_err(backend)?;
    Ok(())
}

fn chain_from(bytes: &[u8]) -> Result<Chain, StorageError> {
    let arr: [u8; 16] = bytes
        .try_into()
        .map_err(|_| StorageError::Backend(format!("chain value of {} bytes", bytes.len())))?;
    Ok(Chain(arr))
}

fn backend(e: rusqlite::Error) -> StorageError {
    StorageError::Backend(e.to_string())
}

fn blob_from(ciphertext: Vec<u8>, nonce: Vec<u8>) -> EncryptedBlob {
    EncryptedBlob { nonce, ciphertext }
}

fn ensure_doc(conn: &Connection, id: &[u8]) -> Result<(), StorageError> {
    conn.execute(
        "INSERT OR IGNORE INTO docs (id, created_at) VALUES (?1, unixepoch())",
        [id],
    )
    .map_err(backend)?;
    Ok(())
}

/// `max(snapshot.up_to_local_seq, max wal.local_seq)` — the highest
/// `local_seq` ever assigned for this doc. The snapshot term (its stored
/// high-water) matters after a prune deletes the rows carrying the max:
/// otherwise the next append would restart `local_seq` and collide
/// with a surviving row.
fn max_local_seq(conn: &Connection, id: &[u8]) -> Result<u64, StorageError> {
    let n: i64 = conn
        .query_row(
            "SELECT MAX(
                 COALESCE((SELECT MAX(local_seq)      FROM wal       WHERE doc_id = ?1), 0),
                 COALESCE((SELECT up_to_local_seq     FROM snapshots WHERE doc_id = ?1), 0)
             )",
            [id],
            |r| r.get(0),
        )
        .map_err(backend)?;
    Ok(n as u64)
}
