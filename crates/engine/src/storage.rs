//! CLI local persistence.
//!
//! The generic doc storage — the `wal` / `snapshots` log and the
//! `LocalStorage` trait impl — now lives in `monoplan-storage-sqlite` so
//! the FFI / native app builds can share it. This module is the thin
//! CLI-specific layer on top: it adds the singleton `account` identity
//! row and the per-doc sync-cursor columns to the *same* db file, and
//! re-exports the DEK-holding boot/seed/load glue (which lives beside the
//! `LocalStorage` trait in `monoplan-core`).
//!
//! `SqliteStorage` here is a newtype over the shared backend. It carries
//! the CLI's inherent account/cursor queries (which reach the shared
//! connection directly) and forwards the `LocalStorage` trait to the
//! backend, so the replica and every command keep the same API they had
//! when this type was defined in-crate.

use std::sync::Arc;
use std::sync::Mutex;

use monoplan_core::{BootState, ChainHead, DocId, LocalSeq, LocalStorage, StorageError};
use monoplan_protocol::{Chain, EncryptedBlob};
use monoplan_storage_sqlite::SqliteStorage as SqliteBackend;
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

use crate::config::{Profile, Secrets};
use crate::keystore::{dek_for_doc, parse_doc_id};
use monoplan_api::workspace::{Candidate, resolve};

pub use monoplan_core::{BootError, boot_doc, has_unsynced_ops, load_doc, seed_snapshot};
pub use monoplan_storage_sqlite::DbError;

/// Ledger name for the device store's extra migration (`crates/engine/migrations/001_init.sql`).
/// Distinct from the storage crate's own `"001_init"` so both can live in
/// the one shared `_migrations` table without colliding.
const CLI_MIGRATION_NAME: &str = "001_cli";
const CLI_MIGRATION_SQL: &str = include_str!("../migrations/001_init.sql");

/// The doc this install runs and, when it has one, the account + device
/// identity behind it. Persisted as the singleton `account` row (see
/// `001_init.sql`); written at first use / signup / login / recover,
/// read by every command that needs the doc id or the identity.
#[derive(Debug, Clone)]
pub struct Account {
    /// The primary (Home) doc. Server-assigned at login / recover;
    /// minted locally for a local-only workspace and kept when signup
    /// adopts it.
    pub primary_doc_id: DocId,
    /// `None` for a local-only workspace: no server account, nothing
    /// to sync to. `Some` once this install is a device of an account.
    pub identity: Option<Identity>,
}

/// The server-side identity of an install that has an account.
/// `Default` is the empty identity a local-only workspace reports
/// where a shape needs one (`daemon::SessionInfo`).
#[derive(Debug, Clone, Default)]
pub struct Identity {
    pub account_id: String,
    pub email: String,
    pub device_id: String,
}

impl Account {
    /// The identity, or the typed "no account" error for commands that
    /// need a server behind them.
    pub fn identity(&self) -> Result<&Identity, crate::config::ConfigError> {
        self.identity
            .as_ref()
            .ok_or(crate::config::ConfigError::NoAccount)
    }

    pub fn is_local_only(&self) -> bool {
        self.identity.is_none()
    }
}

/// Per-doc sync stamp (the `last_sync_at` column on `docs`): unix
/// millis of the last successful online flush (`None` = never). There
/// is no pull cursor to report: a device pulls by saying what its doc
/// holds (`spec/sync-protocol.md`).
#[derive(Debug, Clone, Copy)]
pub struct SyncCursor {
    pub last_sync_at: Option<i64>,
}

/// Native `LocalStorage` over a per-profile sqlite file — a CLI newtype
/// around the shared [`SqliteBackend`].
///
/// `Clone` is shallow: clones share one connection (see the backend's
/// `Clone`), so the replica and the owning `Engine` can both hold a
/// handle to the *same* db without a second file open.
#[derive(Clone)]
pub struct SqliteStorage(SqliteBackend);

impl SqliteStorage {
    /// Open (creating + migrating if needed) the sqlite file at `path`,
    /// applying the shared doc-storage schema plus the CLI's `account`
    /// table.
    pub fn open(path: &std::path::Path) -> Result<Self, DbError> {
        let backend =
            SqliteBackend::open_with_extra(path, &[(CLI_MIGRATION_NAME, CLI_MIGRATION_SQL)])?;
        Ok(Self(backend))
    }

    /// The shared connection, for the CLI's own (non-doc) queries.
    fn conn(&self) -> &Arc<Mutex<Connection>> {
        self.0.connection()
    }

    /// Read the singleton account row. Errors if there is none (callers
    /// gate on `Profile::require_active` first, so a missing row means
    /// a corrupt/half-written profile).
    pub fn read_account(&self) -> Result<Account, StorageError> {
        let conn = self.conn().lock().expect("SqliteStorage mutex poisoned");
        let row = conn
            .query_row(
                "SELECT account_id, email, device_id, primary_doc_id FROM account WHERE id = 1",
                [],
                |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, Vec<u8>>(3)?,
                    ))
                },
            )
            .optional()
            .map_err(backend)?;
        let (account_id, email, device_id, doc_bytes) =
            row.ok_or_else(|| StorageError::Backend("account row missing".into()))?;
        // The schema's CHECK keeps the three together; a partial row
        // can only be a hand edit, and is reported rather than read as
        // local-only.
        let identity = match (account_id, email, device_id) {
            (None, None, None) => None,
            (Some(account_id), Some(email), Some(device_id)) => Some(Identity {
                account_id,
                email,
                device_id,
            }),
            _ => {
                return Err(StorageError::Backend(
                    "account row has a partial identity".into(),
                ));
            }
        };
        Ok(Account {
            primary_doc_id: DocId(uuid_from_slice(&doc_bytes)?),
            identity,
        })
    }

    /// Upsert the singleton account row.
    pub fn write_account(&self, account: &Account) -> Result<(), StorageError> {
        let conn = self.conn().lock().expect("SqliteStorage mutex poisoned");
        let identity = account.identity.as_ref();
        conn.execute(
            "INSERT INTO account (id, account_id, email, device_id, primary_doc_id)
             VALUES (1, ?1, ?2, ?3, ?4)
             ON CONFLICT(id) DO UPDATE SET
               account_id     = excluded.account_id,
               email          = excluded.email,
               device_id      = excluded.device_id,
               primary_doc_id = excluded.primary_doc_id",
            params![
                identity.map(|i| i.account_id.as_str()),
                identity.map(|i| i.email.as_str()),
                identity.map(|i| i.device_id.as_str()),
                account.primary_doc_id.0.as_bytes().to_vec(),
            ],
        )
        .map_err(backend)?;
        Ok(())
    }

    /// This device's stable Loro peer id for `doc_id` (the `docs.peer_id`
    /// column, `spec/peer-id-plan.md`), creating the doc's row, and so
    /// minting the id, if it has none yet. Every doc is constructed
    /// under it. Only one live instance of a profile's docs may exist
    /// at a time: the caller holds `engine.lock` (`crate::host`).
    pub fn doc_peer_id(&self, doc_id: DocId) -> Result<u64, StorageError> {
        let conn = self.conn().lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        ensure_doc(&conn, &id)?;
        let peer: i64 = conn
            .query_row("SELECT peer_id FROM docs WHERE id = ?1", [&id], |r| {
                r.get(0)
            })
            .map_err(backend)?;
        Ok(peer as u64)
    }

    /// Read the per-doc sync stamp. `None` for a doc with no row yet.
    pub fn read_sync_cursor(&self, doc_id: DocId) -> Result<SyncCursor, StorageError> {
        let conn = self.conn().lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        let last_sync_at = conn
            .query_row("SELECT last_sync_at FROM docs WHERE id = ?1", [&id], |r| {
                r.get::<_, Option<i64>>(0)
            })
            .optional()
            .map_err(backend)?
            .flatten();
        Ok(SyncCursor { last_sync_at })
    }

    /// Persist the observability timestamp only — the "Last sync" shown
    /// by `monoplan workspace status`. A CLI-only stamp nothing in the
    /// sync path reads. (Creates the `docs` row if the first write
    /// lands before any op.)
    pub fn write_last_sync_at(&self, doc_id: DocId, at_millis: i64) -> Result<(), StorageError> {
        let conn = self.conn().lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        ensure_doc(&conn, &id)?;
        conn.execute(
            "UPDATE docs SET last_sync_at = ?2 WHERE id = ?1",
            params![id, at_millis],
        )
        .map_err(backend)?;
        Ok(())
    }

    /// Delete every local row of a doc this install may no longer open
    /// (`DocClosed`, `spec/sharing-plan.md` §Member removal). Never the
    /// primary: callers guard that.
    pub fn forget_doc(&self, doc_id: DocId) -> Result<(), StorageError> {
        let mut conn = self.conn().lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        let tx = conn.transaction().map_err(backend)?;
        for sql in [
            "DELETE FROM wal WHERE doc_id = ?1",
            "DELETE FROM snapshots WHERE doc_id = ?1",
            "DELETE FROM chain_ends WHERE doc_id = ?1",
            "DELETE FROM docs WHERE id = ?1",
        ] {
            tx.execute(sql, [&id]).map_err(backend)?;
        }
        tx.commit().map_err(backend)?;
        Ok(())
    }

    /// Drop the doc store (WAL + snapshot) and everything known about
    /// the server, keeping account identity. Backs `monoplan db clear`,
    /// which is also the reset for a forked copy: the next sync pulls
    /// the doc whole. The peer id is re-minted with it, and its chain
    /// goes with it: the old peer's history is gone from this device,
    /// and a write made while the pull is still in flight would reuse
    /// op ids the server already holds under it.
    pub fn clear_db(&self, doc_id: DocId) -> Result<(), StorageError> {
        let mut conn = self.conn().lock().expect("SqliteStorage mutex poisoned");
        let id = doc_id.0.as_bytes().to_vec();
        let tx = conn.transaction().map_err(backend)?;
        tx.execute("DELETE FROM wal WHERE doc_id = ?1", [&id])
            .map_err(backend)?;
        tx.execute("DELETE FROM snapshots WHERE doc_id = ?1", [&id])
            .map_err(backend)?;
        tx.execute("DELETE FROM chain_ends WHERE doc_id = ?1", [&id])
            .map_err(backend)?;
        tx.execute(
            "UPDATE docs SET server_known_vv = NULL, peer_chains = NULL,
                             chain_end = 0, chain = NULL,
                             last_sync_at = NULL,
                             peer_id = (random() & 9223372036854775807)
             WHERE id = ?1",
            [&id],
        )
        .map_err(backend)?;
        tx.commit().map_err(backend)?;
        Ok(())
    }
}

/// Forward the whole `LocalStorage` trait to the shared backend — the
/// replica only ever sees the trait, so the newtype is transparent to it.
impl LocalStorage for SqliteStorage {
    fn boot(&self, doc_id: DocId) -> Result<BootState, StorageError> {
        self.0.boot(doc_id)
    }
    fn append_local_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
        head: ChainHead,
    ) -> Result<LocalSeq, StorageError> {
        self.0.append_local_wal(doc_id, payload, head)
    }
    fn append_remote_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
    ) -> Result<LocalSeq, StorageError> {
        self.0.append_remote_wal(doc_id, payload)
    }
    fn write_snapshot(
        &self,
        doc_id: DocId,
        cutoff: LocalSeq,
        payload: EncryptedBlob,
    ) -> Result<(), StorageError> {
        self.0.write_snapshot(doc_id, cutoff, payload)
    }
    fn write_sync_state(
        &self,
        doc_id: DocId,
        server_known_vv: &[u8],
        peer_chains: &[u8],
    ) -> Result<(), StorageError> {
        self.0
            .write_sync_state(doc_id, server_known_vv, peer_chains)
    }
    fn chain_at(&self, doc_id: DocId, end: i32) -> Result<Option<Chain>, StorageError> {
        self.0.chain_at(doc_id, end)
    }
    fn adopt_chain(&self, doc_id: DocId, head: ChainHead) -> Result<(), StorageError> {
        self.0.adopt_chain(doc_id, head)
    }
}

fn backend(e: rusqlite::Error) -> StorageError {
    StorageError::Backend(e.to_string())
}

fn uuid_from_slice(bytes: &[u8]) -> Result<Uuid, StorageError> {
    Uuid::from_slice(bytes).map_err(|e| StorageError::Backend(format!("invalid uuid bytes: {e}")))
}

fn ensure_doc(conn: &Connection, id: &[u8]) -> Result<(), StorageError> {
    conn.execute(
        "INSERT OR IGNORE INTO docs (id, created_at) VALUES (?1, unixepoch())",
        [id],
    )
    .map_err(backend)?;
    Ok(())
}

/// Open the profile's `SqliteStorage`.
pub fn open_storage(profile: &Profile) -> Result<SqliteStorage, DbError> {
    SqliteStorage::open(&profile.db_path())
}

/// Resolve a selector without a daemon: load each doc this install
/// holds a key for just far enough to read its name. Read-only, so it
/// is safe beside a running daemon; used by the verbs that never start
/// one (`workspace status`, `workspace share …`).
pub fn resolve_offline(
    storage: &SqliteStorage,
    secrets: &Secrets,
    account: &Account,
    selector: Option<&str>,
) -> anyhow::Result<DocId> {
    let primary = account.primary_doc_id;
    let home_only = [Candidate {
        doc_id: primary,
        name: None,
    }];
    // Cheap paths first: no selector or a Home alias.
    if let Ok(id) = resolve(primary, &home_only, selector) {
        return Ok(id);
    }
    let mut candidates = home_only.to_vec();
    for key in secrets.docs.keys() {
        let Ok(doc_id) = parse_doc_id(key) else {
            continue;
        };
        if doc_id == primary {
            continue;
        }
        // An id we hold: no need to load anything.
        if let Some(sel) = selector
            && uuid::Uuid::parse_str(sel.trim()).is_ok_and(|u| u == doc_id.0)
        {
            return Ok(doc_id);
        }
        let dek = dek_for_doc(secrets, doc_id)?;
        let doc = load_doc(storage, &dek, doc_id)?;
        candidates.push(Candidate {
            doc_id,
            name: doc.get_settings().doc_name,
        });
    }
    Ok(resolve(primary, &candidates, selector)?)
}

#[cfg(test)]
mod peer_id_tests {
    use super::*;

    fn store(dir: &std::path::Path) -> SqliteStorage {
        SqliteStorage::open(&dir.join("doc.sqlite")).unwrap()
    }

    fn doc() -> DocId {
        DocId(uuid::Uuid::new_v4())
    }

    #[test]
    fn a_doc_keeps_its_peer_across_opens_and_docs_differ() {
        let dir = tempfile::tempdir().unwrap();
        let (a, b) = (doc(), doc());
        let (peer_a, peer_b) = {
            let s = store(dir.path());
            (s.doc_peer_id(a).unwrap(), s.doc_peer_id(b).unwrap())
        };
        assert_ne!(peer_a, peer_b);
        assert_ne!(peer_a, u64::MAX, "Loro reserves u64::MAX");
        let s = store(dir.path());
        assert_eq!(s.doc_peer_id(a).unwrap(), peer_a);
        assert_eq!(s.doc_peer_id(b).unwrap(), peer_b);
    }

    /// The peer must not outlive the local history it wrote: a doc that
    /// comes back after either wipe starts on a new one.
    #[test]
    fn dropping_a_docs_history_drops_its_peer() {
        let dir = tempfile::tempdir().unwrap();
        let s = store(dir.path());
        let (forgotten, cleared, kept) = (doc(), doc(), doc());
        let before_forgotten = s.doc_peer_id(forgotten).unwrap();
        let before_cleared = s.doc_peer_id(cleared).unwrap();
        let before_kept = s.doc_peer_id(kept).unwrap();

        s.forget_doc(forgotten).unwrap();
        s.clear_db(cleared).unwrap();

        assert_ne!(s.doc_peer_id(forgotten).unwrap(), before_forgotten);
        assert_ne!(s.doc_peer_id(cleared).unwrap(), before_cleared);
        assert_eq!(s.doc_peer_id(kept).unwrap(), before_kept);
    }
}
