//! Local-storage trait shared by every Monoplan client.
//!
//! Local persistence and outbound sync are **separate concerns**
//! (`spec/vv-wal-separation.md`, `spec/vv-sync-plan.md` §"Device store"):
//!
//!   - Crash recovery is snapshot + WAL: one encrypted full-history
//!     Loro snapshot per doc plus a bounded encrypted WAL of updates
//!     applied after it. Every commit — local mutation or applied
//!     remote op — is appended to the WAL; when the WAL crosses the
//!     host's threshold the replica folds it into a fresh snapshot and
//!     prunes the folded prefix. This happens regardless of
//!     online/sync status; a full Loro snapshot retains operation
//!     history, so unsent local operations survive folding and can be
//!     re-derived later.
//!   - What needs uploading is derived from Loro history against
//!     `server_known_vv` — what the device believes the server holds —
//!     never from which WAL rows still exist. It is a lower bound: an
//!     older value costs one refused push and a pull, so it is not
//!     written atomically with anything.
//!   - There is no pull cursor to store. A device pulls by saying what
//!     its doc holds, so whatever was not durable at a crash is simply
//!     pulled again.
//!   - The chain (the fork check): a 16-byte value over the device's
//!     own ops, advanced once per saved batch and stored **in the same
//!     write as the batch**, so the two roll back together. The value
//!     at the end of every batch is kept for good, in that same write.
//!
//! Two implementations satisfy the trait:
//!
//!   - `SqliteStorage` (CLI, native apps) — `rusqlite` against a file
//!     on disk. Writes are synchronously durable: the trait method
//!     returns only after the SQL transaction commits.
//!   - `IdbStorage` (web) — IndexedDB behind a wasm-bindgen `extern`
//!     interface. Writes update an in-memory mirror synchronously (so
//!     the trait method can return immediately) and the underlying IDB
//!     transaction flushes in the background. The replica learns a
//!     local batch is really on disc through
//!     `Replica::notify_wal_durable`, and pushes nothing before that.
//!
//! Both impls live outside `core/`: native in
//! `crates/storage-sqlite`, web in `js/core/src/storage/idb-storage.ts`
//! plus `core/web/src/lib.rs`. `MemStorage` (this file) is the
//! in-memory test double used by `core` unit tests.

use monoplan_protocol::{Chain, EncryptedBlob, Sv};
use serde::{Deserialize, Serialize};
use std::sync::{Arc, Mutex};
use uuid::Uuid;

use crate::crypto::Dek;
use crate::doc::{Doc, DocError};

// ---------- newtypes ----------

/// Server-assigned doc identifier. UUID v7 bytes; matches
/// `server/spec/storage.md`'s `docs.id`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct DocId(pub Uuid);

/// Storage-assigned monotonic id within a doc's WAL. Dense (no gaps),
/// strictly increasing per insert. Native impls source this from the
/// sqlite primary key; web mints it from an in-memory counter.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
pub struct LocalSeq(pub u64);

/// The chain over a device's own ops in a doc: the value at op `end`
/// stands for the whole run `1..=end` as this device saved it. The
/// default (0 ops, the empty value) is a peer that has written nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ChainHead {
    pub end: i32,
    pub chain: Chain,
}

// ---------- row types ----------

/// One surviving WAL row, used only on boot to replay the doc up to
/// current state. Provenance (local vs remote) is irrelevant for
/// replay — both decrypt the same way via the DEK.
#[derive(Debug, Clone)]
pub struct WalRow {
    pub local_seq: LocalSeq,
    pub payload: EncryptedBlob,
}

/// The persisted snapshot, if any. `up_to_local_seq` is **not** a
/// replay cutoff — it's the local-counter high-water at the moment the
/// snapshot was written, kept only so `append_*` keeps minting
/// monotonic `local_seq`s after a prune deletes the rows that carried
/// the previous maximum. Every surviving WAL row is replayed on boot
/// regardless of its `local_seq`; `write_snapshot` already pruned
/// exactly the prefix the `payload` contains.
#[derive(Debug, Clone)]
pub struct SnapshotRow {
    pub up_to_local_seq: LocalSeq,
    pub payload: EncryptedBlob,
}

/// Everything the replica needs at startup to reconstruct in-memory
/// state for one doc. Empty for a brand-new doc (`Default`).
#[derive(Debug, Clone, Default)]
pub struct BootState {
    /// Persisted snapshot, if one has been written.
    pub snapshot: Option<SnapshotRow>,
    /// Every surviving WAL row, in ascending `local_seq` order. The
    /// snapshot (if any) already pruned the prefix it contains, so the
    /// replica replays all of these on top of the snapshot. Empty for a
    /// fresh doc. Replica decrypts each and feeds the plaintext through
    /// Loro.
    pub replay: Vec<WalRow>,
    /// Highest `local_seq` ever assigned for this doc. The next
    /// append returns `LocalSeq(this + 1)`.
    pub last_local_seq: LocalSeq,
    /// What the device believes the server holds, with each peer's
    /// chain value there: a MessagePack `Sv`, written by the replica
    /// and opaque to the storage. Empty when the doc has never synced.
    pub server_known_vv: Vec<u8>,
    /// The latest chain value seen from the server for each other
    /// peer, at an op count this device holds: a MessagePack `Sv`,
    /// opaque to the storage. Empty when none has been seen.
    pub peer_chains: Vec<u8>,
    /// The chain over this device's own ops, as stored with the last
    /// local WAL batch (or adopted from the server).
    pub chain_head: ChainHead,
    /// Total payload bytes across the surviving WAL rows — with
    /// `replay.len()`, seeds the replica's snapshot-threshold stats.
    pub wal_bytes: u64,
}

/// The replica-facing subset of [`BootState`] — everything except the
/// blobs the host already replayed into the `Doc`. Hosts hand this to
/// [`crate::Replica::seed_boot`] so the replica starts with the
/// persisted vectors, chain head and WAL statistics.
#[derive(Debug, Clone, Default)]
pub struct BootMeta {
    pub last_local_seq: LocalSeq,
    pub server_known_vv: Vec<u8>,
    pub peer_chains: Vec<u8>,
    pub chain_head: ChainHead,
    pub wal_rows: u64,
    pub wal_bytes: u64,
}

impl BootState {
    /// Split off the replica-facing metadata (see [`BootMeta`]).
    pub fn meta(&self) -> BootMeta {
        BootMeta {
            last_local_seq: self.last_local_seq,
            server_known_vv: self.server_known_vv.clone(),
            peer_chains: self.peer_chains.clone(),
            chain_head: self.chain_head,
            wal_rows: self.replay.len() as u64,
            wal_bytes: self.wal_bytes,
        }
    }
}

// ---------- errors ----------

#[derive(Debug, thiserror::Error)]
pub enum StorageError {
    /// Backend-specific failure (sqlite error, IDB transaction abort,
    /// JS exception across the wasm boundary). Stringified at the
    /// boundary so the trait stays portable.
    #[error("storage backend: {0}")]
    Backend(String),
    /// Caller asked for a doc the storage has never seen. Replica
    /// treats this as "fresh doc, empty BootState."
    #[error("doc not found: {0:?}")]
    DocNotFound(DocId),
}

// ---------- trait ----------

/// Per-doc local persistence. Methods take `&self` so impls can use
/// interior mutability (sqlite `Mutex<Connection>`, JS handle held by
/// reference) — caller doesn't need `&mut`.
///
/// All methods are synchronous. Native impls are also synchronously
/// durable; the web impl returns from an in-memory mirror and flushes
/// IDB in the background (see [`LocalStorage::local_wal_durable_on_return`]).
pub trait LocalStorage {
    /// Load everything the replica needs to bring a doc back to its
    /// last-persisted state. For a doc the storage has never seen,
    /// returns `Ok(BootState::default())` — not `Err(DocNotFound)` —
    /// so the first-boot path is a single happy path.
    fn boot(&self, doc_id: DocId) -> Result<BootState, StorageError>;

    /// Append a batch of this device's own ops to the WAL **and** store
    /// `head`, the chain after that batch, in the same write (one
    /// transaction on sqlite, one IDB transaction on web): as the new
    /// chain head, and as a kept record of the value at `head.end`
    /// (see [`chain_at`](LocalStorage::chain_at)). They must roll back
    /// together: a store that lost the batch must also have lost the
    /// chain value that covers it. Returns the
    /// freshly-assigned `LocalSeq`. The replica calls this from
    /// `capture_local_ops` and advances the doc's `last_persisted_vv`
    /// only after this returns.
    fn append_local_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
        head: ChainHead,
    ) -> Result<LocalSeq, StorageError>;

    /// Append a server-delivered blob to the WAL. Not idempotent and
    /// keyed by nothing: the replica appends only blobs that brought
    /// something its doc did not hold, and a row lost to a crash is
    /// pulled again.
    fn append_remote_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
    ) -> Result<LocalSeq, StorageError>;

    /// Replace the snapshot row for this doc and prune every WAL row
    /// with `local_seq <= cutoff`, atomically. The snapshot `payload`
    /// is a full-history export taken after every current commit was
    /// WAL-appended, so the pruned prefix is provably contained —
    /// including unsent local operations (upload is derived from Loro
    /// history via `server_known_vv`, not from WAL rows). Rows
    /// appended after `cutoff` must survive, and so must everything
    /// else: the vectors, the chain head, the chain records. Impls must
    /// record the current local-counter high-water as the row's
    /// `up_to_local_seq` so post-prune appends keep `local_seq`
    /// monotonic.
    fn write_snapshot(
        &self,
        doc_id: DocId,
        cutoff: LocalSeq,
        payload: EncryptedBlob,
    ) -> Result<(), StorageError>;

    /// Persist what the device believes the server holds
    /// (`server_known_vv`) and the chain values it has seen for other
    /// peers (`peer_chains`), replacing both. Opaque bytes, returned
    /// verbatim in [`BootState`]. Need not be atomic with anything: an
    /// older value is still a lower bound.
    fn write_sync_state(
        &self,
        doc_id: DocId,
        server_known_vv: &[u8],
        peer_chains: &[u8],
    ) -> Result<(), StorageError>;

    /// The chain value recorded at exactly `end` own ops, if any. A
    /// record exists for the end of every batch ever saved
    /// ([`append_local_wal`](LocalStorage::append_local_wal)) and every
    /// adopted head. They are kept, never pruned, not by a snapshot
    /// either (24 bytes a batch): a push ends at a batch end, and
    /// after a lost ack or a server rewind the server may stand at any
    /// push end the device ever made.
    fn chain_at(&self, doc_id: DocId, end: i32) -> Result<Option<Chain>, StorageError>;

    /// Set the chain head to `head` and record its value at
    /// `head.end`, in one write. Used when a device that lost ops of
    /// its own (and has made none since) takes them back from the
    /// server and adopts the server's value.
    fn adopt_chain(&self, doc_id: DocId, head: ChainHead) -> Result<(), StorageError>;

    /// Whether a batch is on disc by the time [`append_local_wal`]
    /// returns. `true` for every synchronous store. A store that
    /// returns `false` (web) must have its host call
    /// `Replica::notify_wal_durable` with the batch's `LocalSeq` once
    /// it is; until then the replica pushes none of those ops, so the
    /// server never holds an op this device could still lose.
    ///
    /// [`append_local_wal`]: LocalStorage::append_local_wal
    fn local_wal_durable_on_return(&self) -> bool {
        true
    }
}

/// Lets tests share one MemStorage between the replica (via
/// `Box<Arc<MemStorage>>`) and the test body (via the original `Arc`)
/// without inventing a per-storage adapter type. Production impls
/// don't need this — they're constructed once and owned by the replica.
impl<T: LocalStorage + ?Sized> LocalStorage for Arc<T> {
    fn boot(&self, doc_id: DocId) -> Result<BootState, StorageError> {
        (**self).boot(doc_id)
    }
    fn append_local_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
        head: ChainHead,
    ) -> Result<LocalSeq, StorageError> {
        (**self).append_local_wal(doc_id, payload, head)
    }
    fn append_remote_wal(
        &self,
        doc_id: DocId,
        payload: EncryptedBlob,
    ) -> Result<LocalSeq, StorageError> {
        (**self).append_remote_wal(doc_id, payload)
    }
    fn write_snapshot(
        &self,
        doc_id: DocId,
        cutoff: LocalSeq,
        payload: EncryptedBlob,
    ) -> Result<(), StorageError> {
        (**self).write_snapshot(doc_id, cutoff, payload)
    }
    fn write_sync_state(
        &self,
        doc_id: DocId,
        server_known_vv: &[u8],
        peer_chains: &[u8],
    ) -> Result<(), StorageError> {
        (**self).write_sync_state(doc_id, server_known_vv, peer_chains)
    }
    fn chain_at(&self, doc_id: DocId, end: i32) -> Result<Option<Chain>, StorageError> {
        (**self).chain_at(doc_id, end)
    }
    fn adopt_chain(&self, doc_id: DocId, head: ChainHead) -> Result<(), StorageError> {
        (**self).adopt_chain(doc_id, head)
    }
    fn local_wal_durable_on_return(&self) -> bool {
        (**self).local_wal_durable_on_return()
    }
}

// ---------- boot / seed / load glue ----------

/// Failure reconstructing (or seeding) a live `Doc` from a `LocalStorage`.
/// Wraps the two error sources these helpers touch — the storage backend
/// and Loro import/export — so callers get one `?`-able error.
#[derive(Debug, thiserror::Error)]
pub enum BootError {
    #[error(transparent)]
    Storage(#[from] StorageError),
    #[error(transparent)]
    Doc(#[from] DocError),
}

/// Reconstruct the live `Doc` from persisted state: load the snapshot
/// (if any) and replay every WAL row past it. `apply_remote_batch`
/// decrypts and imports each blob and advances `last_persisted_vv` to
/// cover them, so the returned doc reports `has_uncaptured_ops() ==
/// false` — every stored op is already captured. Returns the doc and
/// the [`BootMeta`] to seed `Replica::new` with.
///
/// A doc the storage has never seen yields `BootState::default()`, so the
/// result is a fresh empty `Doc` — the first-boot happy path.
///
/// `peer_id` is this device's stored peer for the doc (`None` = Loro's
/// default random peer, one fresh peer per construction). Set before the
/// replay import, so Loro resumes that peer's counter from the imported
/// oplog high-water and new commits extend it. The caller must guarantee
/// one live instance of the doc under that peer, and that the storage
/// holds every op the peer has written — see `spec/peer-id-plan.md`.
pub fn boot_doc<S: LocalStorage + ?Sized>(
    storage: &S,
    dek: &Dek,
    doc_id: DocId,
    peer_id: Option<u64>,
) -> Result<(Doc, BootMeta), BootError> {
    let boot = storage.boot(doc_id)?;
    let meta = boot.meta();
    let mut doc = match peer_id {
        Some(peer) => Doc::empty_with_peer(peer)?,
        None => Doc::empty(),
    };
    let mut blobs: Vec<EncryptedBlob> = Vec::with_capacity(1 + boot.replay.len());
    if let Some(snap) = boot.snapshot {
        blobs.push(snap.payload);
    }
    blobs.extend(boot.replay.into_iter().map(|r| r.payload));
    if !blobs.is_empty() {
        doc.apply_remote_batch(dek, blobs.iter())?;
    }
    // Replaying historical state shouldn't surface as live UI changes —
    // drop the AppEvents the import emitted.
    while doc.pop_event().is_some() {}
    Ok((doc, meta))
}

/// As [`boot_doc`], but discards the metadata — for read-only callers.
pub fn load_doc<S: LocalStorage + ?Sized>(
    storage: &S,
    dek: &Dek,
    doc_id: DocId,
) -> Result<Doc, BootError> {
    Ok(boot_doc(storage, dek, doc_id, None)?.0)
}

/// Decode a persisted `server_known_vv` (a MessagePack `Sv`; empty =
/// never synced).
pub fn decode_sv(bytes: &[u8]) -> Result<Sv, StorageError> {
    if bytes.is_empty() {
        return Ok(Sv::new());
    }
    rmp_serde::from_slice(bytes)
        .map_err(|e| StorageError::Backend(format!("decode server_known_vv: {e}")))
}

/// True when the local doc holds operations the server is not known
/// to hold: some peer's ops beyond `server_known_vv`. Needs the DEK
/// because the answer is derived from the decrypted Loro history, not
/// from which WAL rows exist (folded rows may carry unsent ops).
pub fn has_unsynced_ops<S: LocalStorage + ?Sized>(
    storage: &S,
    dek: &Dek,
    doc_id: DocId,
) -> Result<bool, BootError> {
    let (doc, meta) = boot_doc(storage, dek, doc_id, None)?;
    let known = decode_sv(&meta.server_known_vv)?;
    Ok(doc.oplog_vv().iter().any(|(peer, &counter)| {
        let held = known
            .iter()
            .find(|(p, _, _)| p == peer)
            .map_or(0, |&(_, c, _)| c);
        counter > held
    }))
}

/// Write `doc`'s full state as the doc's baseline snapshot, pruning
/// nothing (`cutoff` 0). Used at signup / login / recover to lay down
/// an initial snapshot.
///
/// If the doc holds ops of its own peer (the onboarding doc a new
/// account starts with), the snapshot is their first saved batch: the
/// chain is started over it, so the first push can state where the
/// device's run stands. `doc` must therefore be under the peer the
/// doc will be booted with (`Doc::new_with_peer` of the stored peer);
/// ops under any other peer would be ones this device holds, the
/// server lacks, and nobody has a chain value for.
pub fn seed_snapshot<S: LocalStorage + ?Sized>(
    storage: &S,
    dek: &Dek,
    doc_id: DocId,
    doc: &Doc,
) -> Result<(), BootError> {
    let blob = doc.snapshot_blob(dek)?;
    let own = doc.oplog_vv().get(&doc.peer_id()).copied().unwrap_or(0);
    let head = (own > 0)
        .then(|| {
            crate::crypto::ChainKey::derive(dek).map(|key| ChainHead {
                end: own,
                chain: key.advance(&Chain::EMPTY, own, &blob),
            })
        })
        .transpose()
        .map_err(DocError::from)?;
    storage.write_snapshot(doc_id, LocalSeq(0), blob)?;
    if let Some(head) = head {
        storage.adopt_chain(doc_id, head)?;
    }
    Ok(())
}

// ---------- in-memory impl ----------

/// In-memory `LocalStorage` for `core` unit tests. Single doc per
/// instance is fine — tests construct a fresh `MemStorage` per case.
/// Not durable, not crash-safe, not for production use.
///
/// It can stand in for a store that goes backwards: [`MemStorage::checkpoint`]
/// copies everything it holds and [`MemStorage::restore`] puts a copy
/// back, which is a restored backup or a lost write as far as the
/// replica booted from it can tell.
#[derive(Debug, Default)]
pub struct MemStorage {
    inner: Mutex<MemInner>,
    /// `false` makes this an asynchronously durable store, like the
    /// web's: see [`LocalStorage::local_wal_durable_on_return`].
    deferred_durability: bool,
}

#[derive(Debug, Default, Clone)]
struct MemInner {
    next_local_seq: u64,
    snapshot: Option<SnapshotRow>,
    /// Surviving WAL rows past the most recent snapshot, in insertion
    /// (== `local_seq`) order.
    wal: Vec<WalRow>,
    server_known_vv: Vec<u8>,
    peer_chains: Vec<u8>,
    chain_head: ChainHead,
    chain_ends: std::collections::BTreeMap<i32, Chain>,
}

/// A copy of everything a [`MemStorage`] held at one moment.
#[derive(Debug, Clone)]
pub struct MemCheckpoint(MemInner);

impl MemStorage {
    pub fn new() -> Self {
        Self::default()
    }

    /// A store whose local batches are not durable until the host says
    /// so (`Replica::notify_wal_durable`).
    pub fn with_deferred_durability() -> Self {
        Self {
            inner: Mutex::default(),
            deferred_durability: true,
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, MemInner> {
        self.inner.lock().expect("MemStorage mutex poisoned")
    }

    /// Test hook: the persisted `server_known_vv` bytes.
    pub fn server_known_vv(&self) -> Vec<u8> {
        self.lock().server_known_vv.clone()
    }

    /// Test hook: surviving WAL row count.
    pub fn wal_len(&self) -> usize {
        self.lock().wal.len()
    }

    /// Test hook: every recorded chain value, ascending by end.
    pub fn chain_ends(&self) -> Vec<(i32, Chain)> {
        self.lock()
            .chain_ends
            .iter()
            .map(|(&e, &c)| (e, c))
            .collect()
    }

    /// Test hook: copy the whole store.
    pub fn checkpoint(&self) -> MemCheckpoint {
        MemCheckpoint(self.lock().clone())
    }

    /// Test hook: put a copy back, losing everything written since it
    /// was taken. The store going backwards.
    pub fn restore(&self, checkpoint: &MemCheckpoint) {
        *self.lock() = checkpoint.0.clone();
    }
}

impl LocalStorage for MemStorage {
    fn boot(&self, _doc_id: DocId) -> Result<BootState, StorageError> {
        let inner = self.lock();
        Ok(BootState {
            snapshot: inner.snapshot.clone(),
            replay: inner.wal.clone(),
            last_local_seq: LocalSeq(inner.next_local_seq),
            server_known_vv: inner.server_known_vv.clone(),
            peer_chains: inner.peer_chains.clone(),
            chain_head: inner.chain_head,
            wal_bytes: inner
                .wal
                .iter()
                .map(|r| (r.payload.ciphertext.len() + r.payload.nonce.len()) as u64)
                .sum(),
        })
    }

    fn append_local_wal(
        &self,
        _doc_id: DocId,
        payload: EncryptedBlob,
        head: ChainHead,
    ) -> Result<LocalSeq, StorageError> {
        let mut inner = self.lock();
        inner.next_local_seq += 1;
        let local_seq = LocalSeq(inner.next_local_seq);
        inner.wal.push(WalRow { local_seq, payload });
        inner.chain_head = head;
        inner.chain_ends.insert(head.end, head.chain);
        Ok(local_seq)
    }

    fn append_remote_wal(
        &self,
        _doc_id: DocId,
        payload: EncryptedBlob,
    ) -> Result<LocalSeq, StorageError> {
        let mut inner = self.lock();
        inner.next_local_seq += 1;
        let local_seq = LocalSeq(inner.next_local_seq);
        inner.wal.push(WalRow { local_seq, payload });
        Ok(local_seq)
    }

    fn write_snapshot(
        &self,
        _doc_id: DocId,
        cutoff: LocalSeq,
        payload: EncryptedBlob,
    ) -> Result<(), StorageError> {
        let mut inner = self.lock();
        // High-water is the counter, not the cutoff: pruning may delete
        // the rows carrying the current max local_seq, so record it here
        // to keep appends monotonic.
        inner.snapshot = Some(SnapshotRow {
            up_to_local_seq: LocalSeq(inner.next_local_seq),
            payload,
        });
        inner.wal.retain(|r| r.local_seq > cutoff);
        Ok(())
    }

    fn write_sync_state(
        &self,
        _doc_id: DocId,
        server_known_vv: &[u8],
        peer_chains: &[u8],
    ) -> Result<(), StorageError> {
        let mut inner = self.lock();
        inner.server_known_vv = server_known_vv.to_vec();
        inner.peer_chains = peer_chains.to_vec();
        Ok(())
    }

    fn chain_at(&self, _doc_id: DocId, end: i32) -> Result<Option<Chain>, StorageError> {
        Ok(self.lock().chain_ends.get(&end).copied())
    }

    fn adopt_chain(&self, _doc_id: DocId, head: ChainHead) -> Result<(), StorageError> {
        let mut inner = self.lock();
        inner.chain_head = head;
        inner.chain_ends.insert(head.end, head.chain);
        Ok(())
    }

    fn local_wal_durable_on_return(&self) -> bool {
        !self.deferred_durability
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn blob(byte: u8) -> EncryptedBlob {
        EncryptedBlob {
            nonce: vec![byte; 12],
            ciphertext: vec![byte; 8],
        }
    }

    fn doc_id() -> DocId {
        DocId(Uuid::nil())
    }

    fn head(end: i32, byte: u8) -> ChainHead {
        ChainHead {
            end,
            chain: Chain([byte; 16]),
        }
    }

    #[test]
    fn empty_boot_state_for_fresh_storage() {
        let s = MemStorage::new();
        let boot = s.boot(doc_id()).unwrap();
        assert!(boot.snapshot.is_none());
        assert!(boot.replay.is_empty());
        assert_eq!(boot.last_local_seq, LocalSeq(0));
        assert!(boot.server_known_vv.is_empty());
        assert!(boot.peer_chains.is_empty());
        assert_eq!(boot.chain_head, ChainHead::default());
        assert_eq!(boot.chain_head.chain, Chain::EMPTY);
        assert_eq!(boot.wal_bytes, 0);
    }

    #[test]
    fn local_append_stores_the_chain_head_with_the_batch() {
        let s = MemStorage::new();
        assert_eq!(
            s.append_local_wal(doc_id(), blob(1), head(2, 0xA)).unwrap(),
            LocalSeq(1)
        );
        // Remote rows share the counter and leave the chain alone.
        assert_eq!(s.append_remote_wal(doc_id(), blob(9)).unwrap(), LocalSeq(2));
        assert_eq!(
            s.append_local_wal(doc_id(), blob(2), head(5, 0xB)).unwrap(),
            LocalSeq(3)
        );
        let boot = s.boot(doc_id()).unwrap();
        assert_eq!(boot.replay.len(), 3);
        assert_eq!(boot.chain_head, head(5, 0xB));
    }

    #[test]
    fn write_snapshot_prunes_prefix_and_keeps_everything_else() {
        let s = MemStorage::new();
        for i in 1..=3u8 {
            s.append_local_wal(doc_id(), blob(i), head(i as i32, i))
                .unwrap();
        }
        s.write_sync_state(doc_id(), b"known", b"seen").unwrap();
        s.write_snapshot(doc_id(), LocalSeq(2), blob(0xff)).unwrap();

        let boot = s.boot(doc_id()).unwrap();
        let snap = boot.snapshot.unwrap();
        // up_to_local_seq is the high-water (3 rows appended), not the cutoff.
        assert_eq!(snap.up_to_local_seq, LocalSeq(3));
        assert_eq!(boot.replay.len(), 1);
        assert_eq!(boot.replay[0].local_seq, LocalSeq(3));
        // next_local_seq is preserved across snapshot — new rows continue
        // from where they left off.
        assert_eq!(boot.last_local_seq, LocalSeq(3));
        assert_eq!(boot.server_known_vv, b"known");
        assert_eq!(boot.peer_chains, b"seen");
        assert_eq!(boot.chain_head, head(3, 3));
        // The chain value at every batch end outlives the fold.
        for i in 1..=3u8 {
            assert_eq!(
                s.chain_at(doc_id(), i as i32).unwrap(),
                Some(Chain([i; 16]))
            );
        }
    }

    #[test]
    fn chain_values_are_kept_per_batch_end_and_looked_up_by_exact_end() {
        let s = MemStorage::new();
        s.append_local_wal(doc_id(), blob(3), head(3, 3)).unwrap();
        s.append_local_wal(doc_id(), blob(7), head(7, 7)).unwrap();
        assert_eq!(s.chain_at(doc_id(), 3).unwrap(), Some(Chain([3; 16])));
        assert_eq!(s.chain_at(doc_id(), 7).unwrap(), Some(Chain([7; 16])));
        assert_eq!(s.chain_at(doc_id(), 5).unwrap(), None);
        // Adopting sets the head and records the end in one go.
        s.adopt_chain(doc_id(), head(9, 9)).unwrap();
        assert_eq!(s.boot(doc_id()).unwrap().chain_head, head(9, 9));
        assert_eq!(s.chain_at(doc_id(), 9).unwrap(), Some(Chain([9; 16])));
    }

    #[test]
    fn restore_takes_the_batch_and_its_chain_value_back_together() {
        let s = MemStorage::new();
        s.append_local_wal(doc_id(), blob(1), head(1, 1)).unwrap();
        let at_one = s.checkpoint();
        s.append_local_wal(doc_id(), blob(2), head(2, 2)).unwrap();
        s.restore(&at_one);
        let boot = s.boot(doc_id()).unwrap();
        assert_eq!(boot.replay.len(), 1);
        assert_eq!(boot.chain_head, head(1, 1));
        assert_eq!(s.chain_at(doc_id(), 1).unwrap(), Some(Chain([1; 16])));
        assert_eq!(s.chain_at(doc_id(), 2).unwrap(), None);
    }
}
