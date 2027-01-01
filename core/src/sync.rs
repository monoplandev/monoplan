//! Sans-IO replica: the protocol state machine in shared Rust.
//!
//! The replica owns no socket, no clock, no thread. The caller (CLI's
//! tokio adapter, the browser's `WebSocket`, mobile's `URLSession` /
//! OkHttp) feeds it transport events via `handle_*` and drains
//! ready-to-send frame bytes via `pop_outbox()` and replica events via
//! `pop_event()`.
//!
//! Two independent responsibilities meet here
//! (`spec/local-storage.md`, `spec/sync-protocol.md`):
//!
//!   - **Local crash recovery** — every commit (local mutation or
//!     applied remote op) is captured into the encrypted WAL through
//!     the [`LocalStorage`] trait; when the WAL crosses the host's
//!     threshold the replica folds it into a fresh full-history
//!     snapshot and prunes the folded prefix. This runs regardless of
//!     online/sync status.
//!   - **Sync by version vector.** A pull says what the doc holds and
//!     gets back what it lacks plus the server's own vector. A push is
//!     every op the doc holds that the server is not known to hold,
//!     described by spans the server checks: each must extend exactly
//!     from where the server stands on that peer. There are no
//!     sequence numbers, no acks of received rows, no push id and no
//!     durable in-flight record; a retry is refused and the pull that
//!     follows shows the ops arrived.
//!
//! ```text
//!                               flush w/ something to send
//!   Disconnected                ┌───────────────┐
//!        │                      │               ▼
//!   handle_connected            │           Pushing ──── PushAck ─────┐
//!        ▼                      │             │  │                    │
//!     Opening                   │      flush  │  │ PushRejected       │
//!        │                      │             ▼  ▼                    │
//!     DocOpened                 │    PushingDirty  (pull again)       │
//!        ▼                      │                  │                  │
//!     Pulling ─── complete ───▶ Idle ◀─────────────┴──────────────────┘
//!        │
//!        └── the fork check fails ──▶ Forked (stops; says so)
//! ```
//!
//! **A replica always completes a pull before its first push on a
//! socket.** The reply's vector is *taken* as what the server holds,
//! not merged: after a server rewind a merged vector keeps claiming
//! ops the server lost.
//!
//! **The fork check** runs when a pull completes, on this device's own
//! peer (`spec/sync-protocol.md` §"Fork check"). The device keeps a
//! chain value over its own ops, one per saved batch; the server says
//! how many of the peer's ops it holds and the chain value there. If
//! they disagree, this device's store went backwards after a push and
//! it has since written different ops under ids its peer already
//! used. It stops syncing the doc, leaves the local copy alone and
//! emits [`Event::Forked`]. A device that only lost ops, and has made
//! none since, takes them back from the reply and carries on.
//!
//! The replica is **doc-scoped**; the connection is not its concern.
//! One socket serves every doc a device has open, and the
//! `Hello` / `HelloAck` version handshake happens once per socket,
//! before any replica goes online. The host owns that step with
//! [`hello_frame`] and [`parse_hello_response`], then calls
//! `handle_connected` on each replica, which binds its doc with
//! `OpenDoc`. Every payload frame in both directions names the doc it
//! is about (`doc_id`); the replica stamps its own on the way out and
//! drops any inbound frame for another doc. The host routes inbound
//! frames to replicas with [`server_frame_doc_id`].

use std::collections::{BTreeMap, VecDeque};

use loro::VersionVector;
use monoplan_protocol::{
    Chain, ClientFrame, Header, Hello, HelloAck, HelloRejected, PROTOCOL_VERSION, PresentAccount,
    Row, ServerFrame, Span, Sv, Vv,
};
use serde::Serialize;

use crate::crypto::{ChainKey, Dek};
use crate::doc::{BlobRange, Doc};
use crate::storage::{BootMeta, ChainHead, DocId, LocalSeq, LocalStorage, StorageError};

/// `Box<dyn LocalStorage>` with a `Send` bound on native targets only.
/// Wasm runs single-threaded and `JsValue`-holding impls are `!Send` by
/// construction, so the bound flips off there. Replica call sites use
/// `self.storage.method()` regardless.
#[cfg(not(target_arch = "wasm32"))]
pub type DynStorage = Box<dyn LocalStorage + Send>;
#[cfg(target_arch = "wasm32")]
pub type DynStorage = Box<dyn LocalStorage>;

/// Replica-emitted notification, drained via `pop_event()`. None of
/// these are fatal on their own — the caller decides whether to
/// disconnect on `Error`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// `online=true` after `handle_connected`; `false` after the replica
    /// transitions to `Disconnected` (caller-driven, rejected handshake,
    /// or fatal frame error).
    ConnStateChanged { online: bool },
    /// A pull finished: the doc holds everything the server did when
    /// it answered. Fires for the first pull on a socket and for the
    /// pull that follows a refused push. From here on, broadcasts
    /// deliver peer updates live.
    PulledInitial,
    /// Our own `PushUpdates` was acked: the server holds those ops.
    Pushed,
    /// A live broadcast from another device was applied (outside a
    /// pull; a pull reports once, with `PulledInitial`). An exchange
    /// with the server completed.
    Received,
    /// Recoverable error — the caller may choose to disconnect or just
    /// log and continue. Fatal errors come paired with a
    /// `ConnStateChanged { online: false }` so the caller knows the
    /// replica is already back to `Disconnected`.
    Error(String),
    /// The server will not serve this doc to this account any more:
    /// `DocRejected` answered our `OpenDoc`, or `DocClosed` unbound the
    /// doc mid-session (membership removed, `spec/sharing-plan.md`
    /// §Member removal). The replica is already `Disconnected` (a
    /// `ConnStateChanged { online: false }` follows). The host should
    /// stop routing this replica and forget the doc's local copy — a
    /// reconnect would only be refused again.
    DocClosed { reason: String },
    /// Who has this doc open on the server right now, this device's
    /// own account included (`ServerFrame::Presence`). Replaces, never
    /// extends, whatever the host showed before; a host should reset
    /// to "only me" when the replica goes offline, since the server
    /// sends nothing to a connection alone on a doc.
    Presence { accounts: Vec<PresentAccount> },
    /// This device's copy of the doc can no longer sync: its store
    /// went backwards after a push and what it holds under its own
    /// peer is not what the server holds. The replica has stopped
    /// (nothing more is pushed, pulled or imported for this doc); the
    /// local copy is untouched and still saved as it changes. Nothing
    /// is repaired automatically. The host tells the user: export this
    /// copy, or reset it from the server (the existing wipe, which
    /// mints a new peer). Emitted again after every reconnect, since
    /// the pull finds the same thing.
    Forked { reason: String },
}

/// Client identity advertised in the `Hello` frame: per connection,
/// not per replica (see [`hello_frame`]).
#[derive(Debug, Clone)]
pub struct EngineOptions {
    pub client_name: String,
    pub client_version: String,
}

// ---------- connection-level handshake ----------
//
// `Hello` / `HelloAck` is per socket, not per doc, so it lives beside
// the replica rather than inside it: a host opens the socket, runs this
// exchange once, and only then brings each doc's replica online.

/// The encoded `Hello` frame to send first on a fresh socket.
pub fn hello_frame(opts: &EngineOptions) -> Vec<u8> {
    let hello = Hello {
        client: opts.client_name.clone(),
        client_version: opts.client_version.clone(),
        supported_protocol_versions: vec![PROTOCOL_VERSION],
    };
    rmp_serde::to_vec_named(&hello).expect("Hello is always encodable")
}

/// Why the server's first frame did not establish a session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HelloError {
    /// `HelloRejected`: the server closes after this.
    Rejected(String),
    /// `HelloAck` named a protocol version this client does not speak.
    VersionMismatch(u32),
    /// Neither `HelloAck` nor `HelloRejected`.
    Malformed,
}

impl std::fmt::Display for HelloError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            HelloError::Rejected(reason) => write!(f, "handshake rejected: {reason}"),
            HelloError::VersionMismatch(v) => write!(
                f,
                "server picked protocol {v} but client speaks {PROTOCOL_VERSION}"
            ),
            HelloError::Malformed => {
                write!(
                    f,
                    "first server frame was neither HelloAck nor HelloRejected"
                )
            }
        }
    }
}

impl std::error::Error for HelloError {}

/// Interpret the first frame the server sends after `Hello`.
/// `Hello{Ack,Rejected}` are bare types, not `ServerFrame` variants,
/// so both decoders are tried against the same buffer.
pub fn parse_hello_response(bytes: &[u8]) -> Result<HelloAck, HelloError> {
    if let Ok(ack) = rmp_serde::from_slice::<HelloAck>(bytes) {
        if ack.protocol_version != PROTOCOL_VERSION {
            return Err(HelloError::VersionMismatch(ack.protocol_version));
        }
        return Ok(ack);
    }
    if let Ok(rej) = rmp_serde::from_slice::<HelloRejected>(bytes) {
        return Err(HelloError::Rejected(rej.reason));
    }
    Err(HelloError::Malformed)
}

/// The doc a post-handshake server frame is about, for a host that
/// routes one socket's frames to several replicas. `None` when the
/// frame is account-scoped ([`is_memberships_changed`], which the host
/// checks first) or the bytes are not a `ServerFrame`; the host should
/// hand the latter to any replica, which will report the decode error
/// as an event.
pub fn server_frame_doc_id(bytes: &[u8]) -> Option<uuid::Uuid> {
    rmp_serde::from_slice::<ServerFrame>(bytes)
        .ok()
        .and_then(|f| f.doc_id())
}

/// Whether a post-handshake server frame is `MembershipsChanged`: the
/// account joined or created a doc somewhere. It belongs to no replica;
/// the host re-lists `GET /api/docs` and opens the docs it lacks.
pub fn is_memberships_changed(bytes: &[u8]) -> bool {
    matches!(
        rmp_serde::from_slice::<ServerFrame>(bytes),
        Ok(ServerFrame::MembershipsChanged)
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ConnState {
    Disconnected,
    /// `OpenDoc` sent, awaiting `DocOpened`.
    Opening,
    /// `Pull` sent, awaiting the `UpdatesBatch` marked `complete`.
    Pulling,
    Idle,
    Pushing,
    PushingDirty,
    /// The fork check failed. Online, and doing nothing.
    Forked,
}

/// A vector with each peer's chain value at its count: the shape of
/// the server's `Sv`, keyed for lookup. Peers at 0 are left out.
type Known = BTreeMap<u64, (i32, Chain)>;

fn known_from_sv(sv: &Sv) -> Known {
    sv.iter()
        .filter(|&&(_, c, _)| c > 0)
        .map(|&(p, c, ch)| (p, (c, ch)))
        .collect()
}

fn sv_from_known(known: &Known) -> Sv {
    known.iter().map(|(&p, &(c, ch))| (p, c, ch)).collect()
}

fn counter(vv: &VersionVector, peer: u64) -> i32 {
    vv.get(&peer).copied().unwrap_or(0)
}

/// Loro vector to the wire form, sorted by peer, zeroes dropped.
fn vv_wire(vv: &VersionVector) -> Vv {
    let mut out: Vv = vv
        .iter()
        .filter(|&(_, &c)| c > 0)
        .map(|(&p, &c)| (p, c))
        .collect();
    out.sort_unstable();
    out
}

fn vv_from_wire(vv: &Vv) -> VersionVector {
    let mut out = VersionVector::new();
    for &(peer, c) in vv {
        if c > counter(&out, peer) {
            out.insert(peer, c);
        }
    }
    out
}

/// Does the header the server relayed describe the blob? The server
/// cannot check a header against a blob it cannot read, so the
/// receiver does, against the range Loro decodes from the plaintext.
fn header_matches(header: &Header, range: &BlobRange) -> bool {
    // The `(start, end)` the blob declares per peer, empty runs dropped.
    let declared: BTreeMap<u64, (i32, i32)> = range
        .end
        .iter()
        .filter_map(|(&p, &e)| {
            let s = counter(&range.start, p);
            (e > s).then_some((p, (s, e)))
        })
        .collect();
    match header {
        Header::Update { spans } => {
            !range.snapshot
                && spans.len() == declared.len()
                && spans
                    .iter()
                    .all(|s| declared.get(&s.peer) == Some(&(s.start, s.end)))
        }
        Header::Rollup { from_vv, vv } => {
            let from = from_vv.as_ref().map(vv_from_wire).unwrap_or_default();
            let expect: BTreeMap<u64, (i32, i32)> = vv_from_wire(vv)
                .iter()
                .filter_map(|(&p, &e)| {
                    let s = counter(&from, p);
                    (e > s).then_some((p, (s, e)))
                })
                .collect();
            // The head is a Loro snapshot, everything after it updates.
            range.snapshot == from_vv.is_none() && declared == expect
        }
    }
}

/// What a pull needs to remember from its start to run the fork check
/// at its end.
#[derive(Debug, Clone, Copy, Default)]
struct PullCtx {
    /// How many of this device's own ops the server was believed to
    /// hold when the pull was sent.
    known_own: i32,
    /// Where this device's chain stood when the pull was sent: every
    /// op it had written (or adopted) was under it.
    chain_end: i32,
    /// A rollup brought ops this doc did not hold. The rollup is not
    /// WAL-logged (a head can be tens of MiB); the pull ends with a
    /// local snapshot instead, and the rows after it skip the WAL too.
    saw_rollup: bool,
}

pub struct Replica {
    doc: Doc,
    dek: Dek,
    chain_key: ChainKey,
    /// Identifies which doc this replica syncs. Passed verbatim to every
    /// `storage.*` call so the trait can scope rows by doc.
    doc_id: DocId,
    /// Per-doc local persistence (`SqliteStorage` on the CLI,
    /// `IdbStorage` on web). Load-bearing: every commit is WAL-captured
    /// through it, snapshots fold through it, and the vectors and the
    /// chain persist through it.
    storage: DynStorage,
    /// `known`: what this device believes the server holds, with each
    /// peer's chain value there. The push base. Always a lower bound
    /// on the server's vector while the socket is up: taken whole from
    /// the reply when a pull completes, then advanced by the header of
    /// every row the server relays and by every acked push.
    known: Known,
    /// For every *other* peer, the latest chain value seen from the
    /// server at an op count this doc holds. Never goes backwards and
    /// is not replaced by a pull: after a server rewind `known` falls
    /// back to where the server now stands, and this is what lets the
    /// device re-upload another device's ops, up to here.
    seen: Known,
    /// The chain over this device's own ops as saved to the WAL.
    chain: ChainHead,
    /// The chain at the last batch known to be on disc. A push carries
    /// own ops up to here and no further. Equal to `chain` on a
    /// synchronously durable store.
    durable: ChainHead,
    /// Batches saved but not yet confirmed on disc (asynchronous
    /// stores only), oldest first.
    awaiting_durable: VecDeque<(LocalSeq, ChainHead)>,
    /// The spans of the one push awaiting its ack. In memory only: a
    /// disconnect drops it and the next pull says whether it landed.
    in_flight: Option<Vec<Span>>,
    /// Highest `local_seq` the storage has assigned for this doc.
    /// Seeded from `BootMeta` and advanced by every WAL append. The
    /// snapshot cutoff.
    last_local_seq: LocalSeq,
    /// Surviving WAL rows / payload bytes past the last snapshot —
    /// the snapshot-threshold statistics. Seeded from `BootMeta`,
    /// bumped on append, reset on fold. `wal_bytes` counts ciphertext +
    /// nonce, matching `BootState::wal_bytes`.
    wal_rows: u64,
    wal_bytes: u64,
    state: ConnState,
    pull: PullCtx,
    /// Rows of the pull in progress, held back until its last frame:
    /// the fork check needs the server's vector, and a device that has
    /// forked must import nothing (rows built on the server's version
    /// of its ops do not belong in its copy, and Loro refuses some of
    /// them outright). `None` on a device that has written nothing in
    /// this doc: it cannot have forked, and its first pull is the one
    /// that may be large, so that one is imported as it arrives.
    held_rows: Option<Vec<Row>>,
    /// A broadcast showed the server holding ops of this device's own
    /// peer that the doc does not hold. Only a pull can say what that
    /// means (the fork check), so one must complete before anything
    /// else is pushed: a push built on `known` advanced past the
    /// device's own run would upload different ops under ids the
    /// server already holds.
    repull: bool,
    /// The peer whose ops this device holds and cannot push (no chain
    /// value seen for them), once that has been reported.
    stuck_on: Option<u64>,
    /// The doc's history epoch as reported by the server on the last
    /// `DocOpened`. `None` until the first successful handshake.
    /// Reserved: always 0 today.
    server_epoch: Option<u64>,
    outbox: VecDeque<Vec<u8>>,
    events: VecDeque<Event>,
}

fn blob_len(blob: &monoplan_protocol::EncryptedBlob) -> u64 {
    (blob.ciphertext.len() + blob.nonce.len()) as u64
}

impl Replica {
    /// Build a fresh replica. `storage` is mandatory: WAL capture,
    /// snapshots, the vectors and the chain all flow through it. Hosts
    /// with persisted state follow up with [`seed_boot`](Self::seed_boot)
    /// before going online.
    pub fn new(doc: Doc, doc_id: DocId, dek: Dek, storage: DynStorage) -> Self {
        let chain_key = ChainKey::derive(&dek).expect("HKDF to 32 bytes cannot fail");
        Self {
            doc,
            dek,
            chain_key,
            doc_id,
            storage,
            known: Known::new(),
            seen: Known::new(),
            chain: ChainHead::default(),
            durable: ChainHead::default(),
            awaiting_durable: VecDeque::new(),
            in_flight: None,
            last_local_seq: LocalSeq(0),
            wal_rows: 0,
            wal_bytes: 0,
            state: ConnState::Disconnected,
            pull: PullCtx::default(),
            held_rows: None,
            repull: false,
            stuck_on: None,
            server_epoch: None,
            outbox: VecDeque::new(),
            events: VecDeque::new(),
        }
    }

    pub fn doc(&self) -> &Doc {
        &self.doc
    }

    /// The doc this replica syncs: the routing key a multiplexing host
    /// matches [`server_frame_doc_id`] against.
    pub fn doc_id(&self) -> DocId {
        self.doc_id
    }

    pub fn doc_mut(&mut self) -> &mut Doc {
        &mut self.doc
    }

    /// Seed everything persisted from a [`BootMeta`] in one call — the
    /// host-side pairing of `boot_doc`. Call once right after
    /// construction, before going online. Whatever the store holds at
    /// boot is on disc, so the durable chain starts at the stored head.
    ///
    /// A vector that fails to decode surfaces as an `Event::Error` and
    /// is left empty: the first pull replaces `known` anyway.
    pub fn seed_boot(&mut self, meta: &BootMeta) {
        self.last_local_seq = meta.last_local_seq;
        self.wal_rows = meta.wal_rows;
        self.wal_bytes = meta.wal_bytes;
        self.chain = meta.chain_head;
        self.durable = meta.chain_head;
        for (name, bytes, slot) in [
            ("server_known_vv", &meta.server_known_vv, &mut self.known),
            ("peer_chains", &meta.peer_chains, &mut self.seen),
        ] {
            if bytes.is_empty() {
                continue;
            }
            match rmp_serde::from_slice::<Sv>(bytes) {
                Ok(sv) => *slot = known_from_sv(&sv),
                Err(e) => self
                    .events
                    .push_back(Event::Error(format!("decode {name}: {e}"))),
            }
        }
    }

    /// What this device believes the server holds, as a vector.
    pub fn server_known_vv(&self) -> VersionVector {
        let mut vv = VersionVector::new();
        for (&peer, &(c, _)) in &self.known {
            vv.insert(peer, c);
        }
        vv
    }

    /// True when the doc holds operations the server is not known to
    /// hold: some peer's ops beyond `known`, or a push still awaiting
    /// its ack. The UI's "pending changes" indicator.
    pub fn has_unsynced_ops(&self) -> bool {
        self.in_flight.is_some()
            || self
                .doc
                .oplog_vv()
                .iter()
                .any(|(&peer, &c)| c > self.known_count(peer))
    }

    /// True once the fork check has failed on this connection: see
    /// [`Event::Forked`].
    pub fn is_forked(&self) -> bool {
        matches!(self.state, ConnState::Forked)
    }

    /// Surviving WAL rows past the last snapshot.
    pub fn wal_rows(&self) -> u64 {
        self.wal_rows
    }

    /// Payload bytes across the surviving WAL rows.
    pub fn wal_bytes(&self) -> u64 {
        self.wal_bytes
    }

    fn known_count(&self, peer: u64) -> i32 {
        self.known.get(&peer).map_or(0, |&(c, _)| c)
    }

    /// Capture any locally-committed mutations into the WAL as a
    /// single encrypted row (the merged delta since the doc's
    /// `last_persisted_vv`), and advance the chain over it: the new
    /// chain head is stored in the same write as the row. Synchronously
    /// durable on `SqliteStorage`, so the CLI calls this after every
    /// command. Returns the freshly-assigned `LocalSeq`, or `None` when
    /// the doc had nothing uncaptured. Advances the capture cursor
    /// (`Doc::last_persisted_vv`) so the same commits aren't
    /// re-captured. Does **not** touch `known`.
    pub fn capture_local_ops(&mut self) -> Result<Option<LocalSeq>, StorageError> {
        if !self.doc.has_uncaptured_ops() {
            return Ok(None);
        }
        // Snapshot the oplog VV *before* export so a mutation committed
        // between here and the cursor advance stays uncaptured for the
        // next capture.
        let vv = self.doc.oplog_vv();
        let blob = match self.doc.pending_export(&self.dek) {
            Ok(Some(b)) => b,
            // `has_uncaptured_ops` was true, so `None` shouldn't happen;
            // treat it as "nothing to capture" rather than erroring.
            Ok(None) => return Ok(None),
            Err(e) => return Err(StorageError::Backend(format!("pending_export: {e}"))),
        };
        let bytes = blob_len(&blob);
        let end = counter(&vv, self.doc.peer_id());
        let head = ChainHead {
            end,
            chain: self.chain_key.advance(&self.chain.chain, end, &blob),
        };
        let local_seq = self.storage.append_local_wal(self.doc_id, blob, head)?;
        self.chain = head;
        if self.storage.local_wal_durable_on_return() {
            self.durable = head;
        } else {
            self.awaiting_durable.push_back((local_seq, head));
        }
        self.last_local_seq = local_seq;
        self.wal_rows += 1;
        self.wal_bytes += bytes;
        self.doc.mark_persisted_at(vv);
        Ok(Some(local_seq))
    }

    /// Host signal, for stores where
    /// [`LocalStorage::local_wal_durable_on_return`] is `false`: every
    /// local batch up to and including `local_seq` (as returned by
    /// `capture_local_ops`) is now on disc. Those ops may be pushed
    /// from here on, and are if the replica is idle. A no-op on
    /// synchronously durable stores. Caller must `pop_outbox()` after.
    pub fn notify_wal_durable(&mut self, local_seq: LocalSeq) {
        let mut advanced = false;
        while let Some(&(seq, head)) = self.awaiting_durable.front() {
            if seq > local_seq {
                break;
            }
            self.durable = head;
            self.awaiting_durable.pop_front();
            advanced = true;
        }
        if advanced {
            self.try_start_push();
        }
    }

    /// Fold the WAL into a fresh full-history snapshot when it has
    /// crossed either threshold: at least `max_rows` rows, or more
    /// than `max_bytes` payload bytes. Captures any uncommitted
    /// mutations first so the snapshot provably contains every pruned
    /// row. Runs regardless of online/sync status — a full Loro
    /// snapshot retains operation history, so unsent local operations
    /// survive the fold and the next push still derives them from
    /// `known`. Returns whether a snapshot was written.
    ///
    /// Snapshot export is O(doc) (tens of ms at ~10k lifetime items,
    /// more under wasm), so interactive hosts must NOT pass a tiny
    /// `max_rows` on their hot pulse — pass a real threshold there and
    /// `1` from an idle/exit hook so short sessions still fold down.
    /// Boot replay stays bounded by the threshold either way.
    pub fn snapshot_if_wal_exceeds(
        &mut self,
        max_rows: u64,
        max_bytes: u64,
    ) -> Result<bool, StorageError> {
        self.capture_local_ops()?;
        if self.wal_rows < max_rows.max(1) && self.wal_bytes <= max_bytes {
            return Ok(false);
        }
        self.write_local_snapshot()
    }

    /// Unconditionally fold any non-empty WAL into a fresh snapshot.
    /// `Ok(false)` when the WAL is already empty (nothing has advanced
    /// since the last fold). Exit/hide hook material.
    pub fn force_snapshot(&mut self) -> Result<bool, StorageError> {
        self.capture_local_ops()?;
        if self.wal_rows == 0 {
            return Ok(false);
        }
        self.write_local_snapshot()
    }

    fn write_local_snapshot(&mut self) -> Result<bool, StorageError> {
        // Every current commit is WAL-captured (capture ran above), so
        // the full-state export contains every row at or below the
        // cutoff — including unsent local updates, which Loro's
        // full-history snapshot preserves for later VV-derived export.
        let cutoff = self.last_local_seq;
        let blob = self
            .doc
            .snapshot_blob(&self.dek)
            .map_err(|e| StorageError::Backend(format!("snapshot_blob: {e}")))?;
        self.storage.write_snapshot(self.doc_id, cutoff, blob)?;
        self.wal_rows = 0;
        self.wal_bytes = 0;
        Ok(true)
    }

    /// The doc's history epoch from the last `DocOpened`, or `None`
    /// before the first successful handshake.
    pub fn server_epoch(&self) -> Option<u64> {
        self.server_epoch
    }

    /// True if the replica is past `Disconnected` — caller can treat
    /// this as "socket should be open."
    pub fn is_online(&self) -> bool {
        !matches!(self.state, ConnState::Disconnected)
    }

    /// True iff the replica has finished a pull and isn't pushing.
    /// Useful for tests; callers usually don't need it.
    pub fn is_idle(&self) -> bool {
        matches!(self.state, ConnState::Idle)
    }

    /// Nothing more will happen on this socket without new input: the
    /// replica is idle, or it has forked and stopped. What a host that
    /// drives an exchange to its end waits for.
    pub fn is_settled(&self) -> bool {
        matches!(self.state, ConnState::Idle | ConnState::Forked)
    }

    /// Drain the next frame to write to the wire. Returns `None` when
    /// the outbox is empty. Caller is responsible for pacing — usually
    /// "drain to empty after every `handle_*` call."
    pub fn pop_outbox(&mut self) -> Option<Vec<u8>> {
        self.outbox.pop_front()
    }

    /// Drain the next replica event. Returns `None` when the event queue
    /// is empty.
    pub fn pop_event(&mut self) -> Option<Event> {
        self.events.pop_front()
    }

    /// Drain the next domain-level change event from the underlying
    /// doc. Pair with `pop_event` — the replica emits protocol events
    /// (`ConnStateChanged`, `Pushed`, `Error`, ...), the doc emits
    /// `AppEvent`s (item / list lifecycle).
    pub fn pop_app_event(&self) -> Option<crate::events::AppEvent> {
        self.doc.pop_event()
    }

    /// Caller has a socket whose version handshake succeeded (see
    /// [`hello_frame`] / [`parse_hello_response`]). Replica binds its
    /// doc with `OpenDoc`, transitions to `Opening`, and awaits
    /// `DocOpened`, which starts the pull.
    pub fn handle_connected(&mut self) {
        if !matches!(self.state, ConnState::Disconnected) {
            self.events.push_back(Event::Error(
                "handle_connected called while already connected".into(),
            ));
            return;
        }
        self.state = ConnState::Opening;
        self.events
            .push_back(Event::ConnStateChanged { online: true });
        let frame = ClientFrame::OpenDoc {
            doc_id: self.doc_id.0,
        };
        self.send(&frame, "OpenDoc");
    }

    /// Caller's socket dropped (clean close, network error, tab closed).
    /// Replica returns to `Disconnected`; outbox is cleared (those bytes
    /// will be re-derived on reconnect).
    pub fn handle_disconnected(&mut self) {
        if matches!(self.state, ConnState::Disconnected) {
            return;
        }
        self.go_disconnected();
    }

    /// Caller's tick. Escalates the `OpenDoc` timeout (idempotent in
    /// other states); a no-op otherwise. Hosts call this periodically
    /// (e.g., every ~1s via setInterval / tokio::time::interval).
    pub fn handle_timeout(&mut self) {
        if matches!(self.state, ConnState::Opening) {
            self.events
                .push_back(Event::Error("handshake timed out".into()));
        }
    }

    /// One frame's worth of bytes from the server.
    pub fn handle_server_bytes(&mut self, bytes: &[u8]) {
        if matches!(self.state, ConnState::Disconnected) {
            self.events.push_back(Event::Error(
                "received server bytes while disconnected".into(),
            ));
            return;
        }
        self.handle_server_frame(bytes);
    }

    /// Caller signal: "user committed local mutations." If we're idle
    /// and there's something to ship, push. Otherwise the replica
    /// re-checks on the next transition into `Idle`, so flushing during
    /// `Pulling` / `Opening` / `Disconnected` is safe and just queues
    /// the intent.
    pub fn flush(&mut self) {
        match self.state {
            ConnState::Idle => self.settle(),
            ConnState::Pushing => self.state = ConnState::PushingDirty,
            ConnState::PushingDirty
            | ConnState::Pulling
            | ConnState::Opening
            | ConnState::Disconnected
            | ConnState::Forked => {
                // Nothing to send right now — the next Idle transition
                // re-derives what the server lacks from `known`.
            }
        }
    }

    // ---------- internals ----------

    fn handle_server_frame(&mut self, bytes: &[u8]) {
        let frame = match rmp_serde::from_slice::<ServerFrame>(bytes) {
            Ok(f) => f,
            Err(e) => {
                self.events
                    .push_back(Event::Error(format!("decode ServerFrame: {e}")));
                return;
            }
        };
        // Every payload frame names its doc. This replica drives exactly
        // one, so anything else is a routing error upstream — surface
        // it and leave the state machine untouched.
        // The account-scoped nudge is the host's to act on; one that
        // reaches a replica anyway is ignored rather than an error.
        let Some(frame_doc) = frame.doc_id() else {
            return;
        };
        if frame_doc != self.doc_id.0 {
            self.events.push_back(Event::Error(format!(
                "frame for doc {} but this replica syncs {}",
                frame_doc, self.doc_id.0
            )));
            return;
        }
        // A forked replica has stopped: only the frames that are about
        // the connection, not the doc's contents, still mean anything.
        if matches!(self.state, ConnState::Forked)
            && !matches!(
                frame,
                ServerFrame::DocRejected { .. }
                    | ServerFrame::DocClosed { .. }
                    | ServerFrame::Presence { .. }
            )
        {
            return;
        }
        match frame {
            ServerFrame::DocOpened { doc_id: _, epoch } => {
                if !matches!(self.state, ConnState::Opening) {
                    self.unexpected("DocOpened");
                    return;
                }
                self.server_epoch = Some(epoch);
                self.start_pull();
            }
            ServerFrame::DocRejected { doc_id: _, reason } => {
                // The server closes the connection after this; nothing
                // on it can succeed, so go down now rather than wait
                // for the socket to drop. Access was refused, so the
                // host should forget the doc rather than retry.
                self.events.push_back(Event::DocClosed {
                    reason: format!("doc rejected: {reason}"),
                });
                self.go_disconnected();
            }
            ServerFrame::DocClosed { doc_id: _, reason } => {
                // The connection stays up for the other docs; this one
                // is gone from it. Same host contract as a rejection.
                self.events.push_back(Event::DocClosed {
                    reason: format!("doc closed: {reason}"),
                });
                self.go_disconnected();
            }
            // Live signal for the host; the sync state machine is not
            // involved, so it is accepted in every connected state.
            ServerFrame::Presence {
                doc_id: _,
                accounts,
            } => {
                self.events.push_back(Event::Presence { accounts });
            }
            ServerFrame::UpdatesBatch {
                doc_id: _,
                rows,
                complete,
                sv,
            } => {
                if !matches!(self.state, ConnState::Pulling) {
                    self.unexpected("UpdatesBatch");
                    return;
                }
                self.hold_rows_once_written();
                match &mut self.held_rows {
                    Some(held) => held.extend(rows),
                    None => {
                        if !self.apply_rows(rows, true) {
                            return;
                        }
                    }
                }
                if complete {
                    match sv {
                        Some(sv) => self.finish_pull(sv),
                        None => {
                            self.events.push_back(Event::Error(
                                "the last UpdatesBatch carried no server vector".into(),
                            ));
                            self.go_disconnected();
                        }
                    }
                }
            }
            ServerFrame::UpdatesBroadcast { doc_id: _, rows } => {
                if matches!(self.state, ConnState::Opening) {
                    self.unexpected("UpdatesBroadcast");
                    return;
                }
                self.hold_rows_once_written();
                match &mut self.held_rows {
                    // Mid-pull, behind the rows already held: they may
                    // be what these were built on.
                    Some(held) => held.extend(rows),
                    None => {
                        if self.apply_rows(rows, false) {
                            self.events.push_back(Event::Received);
                        }
                    }
                }
            }
            ServerFrame::PushAck { doc_id: _, spans } => {
                if !matches!(self.state, ConnState::Pushing | ConnState::PushingDirty) {
                    self.unexpected("PushAck");
                    return;
                }
                if self.in_flight.take().as_ref() != Some(&spans) {
                    // The server's word on what it stored is what
                    // counts; say so and carry on with it.
                    self.events.push_back(Event::Error(
                        "PushAck does not echo the spans that were pushed".into(),
                    ));
                }
                let own = self.doc.peer_id();
                for s in &spans {
                    self.learn_known(s.peer, s.end, s.to_chain);
                    if s.peer != own {
                        self.learn_seen(s.peer, s.end, s.to_chain);
                    }
                }
                self.persist_sync_state();
                self.events.push_back(Event::Pushed);
                self.state = ConnState::Idle;
                // If the doc moved on while the push was in flight
                // (PushingDirty, or a mutation that never flushed), send
                // the next one now — a no-op when nothing is pending.
                self.settle();
            }
            ServerFrame::PushRejected { doc_id: _, sv: _ } => {
                if !matches!(self.state, ConnState::Pushing | ConnState::PushingDirty) {
                    self.unexpected("PushRejected");
                    return;
                }
                // Some span did not extend from where the server
                // stands: `known` was stale (a lost ack, a rewind).
                // Nothing was stored. Pull, which replaces `known` and
                // runs the fork check, then push whatever is left. The
                // vector on this frame is not used: the pull's reply
                // carries one that matches the rows it sends.
                self.in_flight = None;
                self.start_pull();
            }
            ServerFrame::RollupRequest {
                doc_id: _,
                base_vv,
                up_to_vv,
            } => self.answer_rollup_request(base_vv, up_to_vv),
            // Names no doc, so it returned above.
            ServerFrame::MembershipsChanged => {}
        }
    }

    fn unexpected(&mut self, frame: &str) {
        self.events.push_back(Event::Error(format!(
            "{frame} received in unexpected state {:?}",
            self.state
        )));
    }

    /// Send `Pull` with what the doc holds and remember where this
    /// device's own run stood, for the fork check at the other end.
    fn start_pull(&mut self) {
        // Everything written so far goes under the chain first, so
        // "has it written anything since" is a question about the
        // chain alone when the reply arrives.
        if let Err(e) = self.capture_local_ops() {
            self.events
                .push_back(Event::Error(format!("storage.append_local_wal: {e}")));
            self.go_disconnected();
            return;
        }
        self.pull = PullCtx {
            known_own: self.known_count(self.doc.peer_id()),
            chain_end: self.chain.end,
            saw_rollup: false,
        };
        self.repull = false;
        self.held_rows = (self.chain.end > 0).then(Vec::new);
        self.state = ConnState::Pulling;
        let frame = ClientFrame::Pull {
            doc_id: self.doc_id.0,
            vv: vv_wire(&self.doc.oplog_vv()),
        };
        self.send(&frame, "Pull");
    }

    /// A pull that started on a device with no ops of its own imports
    /// rows as they arrive. If the device writes its first ops while
    /// that pull is still running, the rest are held like any other
    /// device's, for the same reason.
    fn hold_rows_once_written(&mut self) {
        if matches!(self.state, ConnState::Pulling)
            && self.held_rows.is_none()
            && (self.chain.end > 0 || self.doc.has_uncaptured_ops())
        {
            self.held_rows = Some(Vec::new());
        }
    }

    /// Has this device written nothing of its own since the pull in
    /// progress was sent, and was everything it had written then
    /// already known to be on the server? The condition for taking
    /// lost ops back.
    fn untouched_since_pull(&self) -> bool {
        self.pull.known_own == self.pull.chain_end
            && self.chain.end == self.pull.chain_end
            && !self.doc.has_uncaptured_ops()
    }

    /// Import rows the server sent (a pull batch or a broadcast),
    /// checking each header against its blob, and learn from the
    /// headers what the server holds. Returns `false` if the replica
    /// left the state it was in (forked, or dropped the connection).
    fn apply_rows(&mut self, mut rows: Vec<Row>, from_pull: bool) -> bool {
        if rows.is_empty() {
            return true;
        }
        // Put anything written and not yet saved under the chain first.
        // The check below is about what this device has written, and
        // an import that declared the same op ids would otherwise mark
        // unsaved ops of its own as saved.
        if let Err(e) = self.capture_local_ops() {
            self.events
                .push_back(Event::Error(format!("storage.append_local_wal: {e}")));
            if from_pull {
                self.go_disconnected();
            }
            return !from_pull;
        }
        let own = self.doc.peer_id();
        let before = self.doc.oplog_vv();

        // First, anything that would put ops of this device's own peer
        // into the doc that the doc does not hold. The server holding
        // more of this peer's ops than the device does means the
        // device's store went backwards.
        let mut own_held = counter(&before, own);
        for i in 0..rows.len() {
            let (own_end, own_span) = match &rows[i].header {
                Header::Update { spans } => match spans.iter().find(|s| s.peer == own) {
                    Some(s) => (s.end, Some(s)),
                    None => (0, None),
                },
                Header::Rollup { vv, .. } => (counter(&vv_from_wire(vv), own), None),
            };
            if own_end <= own_held {
                // Ops of this peer that the doc already counts. On a
                // broadcast, they must be the ones this device wrote:
                // the same run, by the chain. If they are not (or it
                // cannot tell), the row is left for a pull to judge.
                let same_run = own_span.is_none_or(|s| {
                    matches!(self.storage.chain_at(self.doc_id, s.end), Ok(Some(c)) if c == s.to_chain)
                });
                if !from_pull && !same_run {
                    rows.truncate(i);
                    self.repull = true;
                    break;
                }
                continue;
            }
            if !from_pull {
                // Only a pull's reply says where the server stands, so
                // only a pull can decide this. Leave the row and what
                // follows it, and pull before pushing anything more:
                // the reply brings them again and runs the fork check.
                rows.truncate(i);
                self.repull = true;
                break;
            }
            // Take them back only if this device has written nothing
            // since, and, where the row starts exactly at the end of
            // this device's run, only if it continues that very run.
            let continues = own_span
                .is_none_or(|s| s.start != self.chain.end || s.from_chain == self.chain.chain);
            if !(self.untouched_since_pull() && continues) {
                self.set_forked(
                    "the server holds operations under this device's id that this device \
                     does not, and this device has written others since",
                );
                return false;
            }
            own_held = own_end;
        }
        if self.repull && matches!(self.state, ConnState::Idle) {
            self.start_pull();
        }
        if rows.is_empty() {
            return true;
        }

        let accepted = match self.doc.apply_remote_checked(
            &self.dek,
            rows.iter().map(|r| &r.blob),
            |i, range| header_matches(&rows[i].header, range),
        ) {
            Ok(a) => a,
            Err(e) => {
                self.events
                    .push_back(Event::Error(format!("apply remote blob: {e}")));
                if from_pull {
                    // A pull that could not be imported must not end
                    // with the server's vector taken as known.
                    self.go_disconnected();
                    return false;
                }
                return true;
            }
        };
        let after = self.doc.oplog_vv();

        let mut learned = false;
        let mut mismatch = false;
        for (row, ok) in rows.iter().zip(accepted) {
            if !ok {
                mismatch = true;
                self.events.push_back(Event::Error(
                    "a row's header does not describe its blob; dropped".into(),
                ));
                continue;
            }
            // Did the row hold anything the doc lacked? Decided from
            // the vector before the batch, so a blob whose ops are
            // pending on a missing dependency still counts.
            let brings = match &row.header {
                Header::Update { spans } => {
                    for s in spans {
                        // The header proves the server holds these ops
                        // whether or not the import applied.
                        learned |= self.learn_known(s.peer, s.end, s.to_chain);
                        if s.peer != own && counter(&after, s.peer) >= s.end {
                            learned |= self.learn_seen(s.peer, s.end, s.to_chain);
                        }
                    }
                    spans.iter().any(|s| s.end > counter(&before, s.peer))
                }
                Header::Rollup { vv, .. } => {
                    // A rollup's header has no chain values; the pull's
                    // last frame supplies them.
                    let brings = !before.includes_vv(&vv_from_wire(vv));
                    self.pull.saw_rollup |= brings;
                    brings
                }
            };
            // Mirror what was new into the WAL, in wire order, which is
            // also the order boot replay needs. Not once a rollup has
            // come in on this pull: the pull then ends with a snapshot.
            if brings && !(from_pull && self.pull.saw_rollup) {
                match self
                    .storage
                    .append_remote_wal(self.doc_id, row.blob.clone())
                {
                    Ok(local_seq) => {
                        self.last_local_seq = local_seq;
                        self.wal_rows += 1;
                        self.wal_bytes += blob_len(&row.blob);
                    }
                    // Don't bail: the doc holds the ops, and whatever
                    // is not on disc at a crash is pulled again.
                    Err(e) => self
                        .events
                        .push_back(Event::Error(format!("storage.append_remote_wal: {e}"))),
                }
            }
        }
        if learned {
            self.persist_sync_state();
        }
        if mismatch && from_pull {
            // As for an import error: the doc may now lack ops the
            // server's vector covers.
            self.go_disconnected();
            return false;
        }
        true
    }

    /// The pull's last frame arrived: run the fork check on this
    /// device's own peer, take the server's vector as `known`, and go
    /// idle (which pushes whatever the server lacks).
    fn finish_pull(&mut self, sv: Sv) {
        // Anything written during the pull goes under the chain, so
        // the check sees it.
        if let Err(e) = self.capture_local_ops() {
            self.events
                .push_back(Event::Error(format!("storage.append_local_wal: {e}")));
            self.go_disconnected();
            return;
        }
        let own = self.doc.peer_id();
        let server = known_from_sv(&sv);
        let (n, server_chain) = server.get(&own).copied().unwrap_or((0, Chain::EMPTY));
        let m = self.pull.chain_end;

        // The verdict first, the held rows after.
        let take_back = n > m;
        if take_back {
            // The server holds more of this peer's ops than this
            // device had written: it lost some. It may take them back
            // only if it has written nothing since (it cannot tell
            // whether ops it wrote are the very ones the server holds,
            // so that case is a fork).
            if !self.untouched_since_pull() {
                self.set_forked(
                    "the server holds operations under this device's id that this device \
                     does not, and this device has written others since",
                );
                return;
            }
        } else {
            // The server stands at or behind this device's run. It can
            // only stand at the end of a push this device made (the
            // last one, the one before after a lost ack, any older one
            // after a rewind). A push ends at the end of a saved batch,
            // and the device keeps the chain value at every one of
            // those, written with the batch.
            let recorded = if n == 0 {
                Ok(Some(Chain::EMPTY))
            } else {
                self.storage.chain_at(self.doc_id, n)
            };
            match recorded {
                Ok(Some(chain)) if chain == server_chain => {}
                Ok(_) => {
                    self.set_forked(
                        "the operations the server holds under this device's id are not \
                         the ones this device holds",
                    );
                    return;
                }
                Err(e) => {
                    self.events
                        .push_back(Event::Error(format!("storage.chain_at: {e}")));
                    self.go_disconnected();
                    return;
                }
            }
        }

        if let Some(rows) = self.held_rows.take()
            && !self.apply_rows(rows, true)
        {
            return;
        }

        if take_back {
            // The reply brought the lost ops back. Adopt the server's
            // chain value there.
            if counter(&self.doc.oplog_vv(), own) != n || self.chain.end != m {
                self.events.push_back(Event::Error(
                    "the pull did not bring back the operations the server says it holds".into(),
                ));
                self.go_disconnected();
                return;
            }
            let head = ChainHead {
                end: n,
                chain: server_chain,
            };
            if let Err(e) = self.storage.adopt_chain(self.doc_id, head) {
                self.events
                    .push_back(Event::Error(format!("storage.adopt_chain: {e}")));
                self.go_disconnected();
                return;
            }
            self.chain = head;
            self.durable = head;
            self.awaiting_durable.clear();
        }

        // Takes, not merges.
        self.known = server;
        let held = self.doc.oplog_vv();
        for &(peer, c, chain) in &sv {
            if peer != own && c > 0 && counter(&held, peer) >= c {
                self.learn_seen(peer, c, chain);
            }
        }
        self.persist_sync_state();

        if self.pull.saw_rollup {
            // The rollups (and the rows after them) were kept out of
            // the WAL. One full-history export of the merged doc
            // (server state plus any unsent local work) covers them and
            // everything in the WAL before them.
            let folded = self
                .capture_local_ops()
                .and_then(|_| self.write_local_snapshot());
            if let Err(e) = folded {
                self.events
                    .push_back(Event::Error(format!("snapshot after rollup: {e}")));
                self.go_disconnected();
                return;
            }
            self.pull.saw_rollup = false;
        }

        self.state = ConnState::Idle;
        self.events.push_back(Event::PulledInitial);
        self.settle();
    }

    /// Just became idle (or was asked to flush while idle): pull again
    /// if a broadcast asked for it, else push whatever the server lacks.
    fn settle(&mut self) {
        if self.repull {
            self.start_pull();
        } else {
            self.try_start_push();
        }
    }

    /// The server asks for a rollup ending at its own vector. Answer
    /// only if the doc holds all of it, and export exactly it: never
    /// the doc as it stands, which may hold unsent local ops. Anything
    /// else is declined by saying nothing; the request times out.
    fn answer_rollup_request(&mut self, base_vv: Option<Vv>, up_to_vv: Vv) {
        if !matches!(
            self.state,
            ConnState::Idle | ConnState::Pushing | ConnState::PushingDirty
        ) {
            return;
        }
        let to = vv_from_wire(&up_to_vv);
        if !self.doc.oplog_vv().includes_vv(&to) {
            return;
        }
        let produced = match &base_vv {
            // The head: a Loro snapshot that loads on its own.
            None => self.doc.snapshot_blob_at(&self.dek, &to),
            Some(base) => self
                .doc
                .delta_blob_between(&self.dek, &vv_from_wire(base), &to),
        };
        let blob = match produced {
            Ok(b) => b,
            Err(e) => {
                self.events
                    .push_back(Event::Error(format!("rollup export: {e}")));
                return;
            }
        };
        let frame = ClientFrame::PushRollup {
            doc_id: self.doc_id.0,
            from_vv: base_vv,
            vv: up_to_vv,
            blob,
        };
        if let Err(e) = self.encode_into_outbox(&frame) {
            self.events
                .push_back(Event::Error(format!("encode PushRollup: {e}")));
        }
    }

    /// Raise what the server is known to hold of `peer`. Returns
    /// whether it moved.
    fn learn_known(&mut self, peer: u64, end: i32, chain: Chain) -> bool {
        let slot = self.known.entry(peer).or_insert((0, Chain::EMPTY));
        if end > slot.0 {
            *slot = (end, chain);
            true
        } else {
            false
        }
    }

    fn learn_seen(&mut self, peer: u64, end: i32, chain: Chain) -> bool {
        let slot = self.seen.entry(peer).or_insert((0, Chain::EMPTY));
        if end > slot.0 {
            *slot = (end, chain);
            true
        } else {
            false
        }
    }

    fn persist_sync_state(&mut self) {
        let encoded = rmp_serde::to_vec(&sv_from_known(&self.known))
            .and_then(|known| Ok((known, rmp_serde::to_vec(&sv_from_known(&self.seen))?)));
        let result = match encoded {
            Ok((known, seen)) => self
                .storage
                .write_sync_state(self.doc_id, &known, &seen)
                .map_err(|e| e.to_string()),
            Err(e) => Err(e.to_string()),
        };
        if let Err(e) = result {
            // Not fatal: an older `known` is still a lower bound.
            self.events
                .push_back(Event::Error(format!("storage.write_sync_state: {e}")));
        }
    }

    /// Push every op the doc holds that the server is not known to
    /// hold, if there is any and nothing is in flight.
    ///
    /// Own ops go up to the last batch on disc. Another peer's ops go
    /// only after a server rewind (the one time a device holds any the
    /// server lacks), and only up to an op count this device has a
    /// chain value for. If the doc holds ops of another peer beyond
    /// that, nothing is pushed: this device's own ops may be built on
    /// them, and the server must never hold an op without what it was
    /// built on.
    fn try_start_push(&mut self) {
        if !matches!(self.state, ConnState::Idle) {
            return;
        }
        // Bind pending commits to disk before they can reach the wire —
        // the WAL append is the local durability point.
        if let Err(e) = self.capture_local_ops() {
            self.events
                .push_back(Event::Error(format!("storage.append_local_wal: {e}")));
            return;
        }
        let own = self.doc.peer_id();
        let held = self.doc.oplog_vv();
        let mut spans = Vec::new();
        let (own_known, own_chain) = self.known.get(&own).copied().unwrap_or((0, Chain::EMPTY));
        if self.durable.end > own_known {
            spans.push(Span {
                peer: own,
                start: own_known,
                end: self.durable.end,
                from_chain: own_chain,
                to_chain: self.durable.chain,
            });
        }
        let mut others: Vec<(u64, i32)> = held
            .iter()
            .filter(|&(&p, _)| p != own)
            .map(|(&p, &c)| (p, c))
            .collect();
        others.sort_unstable();
        for (peer, held_count) in others {
            let (known, known_chain) = self.known.get(&peer).copied().unwrap_or((0, Chain::EMPTY));
            if held_count <= known {
                continue;
            }
            match self.seen.get(&peer) {
                Some(&(end, chain)) if end == held_count => spans.push(Span {
                    peer,
                    start: known,
                    end,
                    from_chain: known_chain,
                    to_chain: chain,
                }),
                _ => {
                    // Said once, not on every attempt: hosts drop the
                    // socket on an error, and this one does not pass
                    // by reconnecting.
                    if self.stuck_on != Some(peer) {
                        self.stuck_on = Some(peer);
                        self.events.push_back(Event::Error(format!(
                            "holding operations of peer {peer} that the server lacks, with no \
                             chain value to upload them under; not pushing"
                        )));
                    }
                    return;
                }
            }
        }
        self.stuck_on = None;
        if spans.is_empty() {
            return;
        }
        let ranges: Vec<(u64, i32, i32)> = spans.iter().map(|s| (s.peer, s.start, s.end)).collect();
        let blob = match self.doc.export_spans(&self.dek, &ranges) {
            Ok(b) => b,
            Err(e) => {
                self.events
                    .push_back(Event::Error(format!("export_spans: {e}")));
                return;
            }
        };
        let frame = ClientFrame::PushUpdates {
            doc_id: self.doc_id.0,
            spans: spans.clone(),
            blob,
        };
        if let Err(e) = self.encode_into_outbox(&frame) {
            self.events
                .push_back(Event::Error(format!("encode PushUpdates: {e}")));
            return;
        }
        self.in_flight = Some(spans);
        self.state = ConnState::Pushing;
    }

    /// The fork check failed. Stop: nothing more is sent or imported
    /// for this doc. The local copy stays as it is and keeps being
    /// saved; `known` is left alone too.
    fn set_forked(&mut self, reason: &str) {
        self.state = ConnState::Forked;
        self.in_flight = None;
        self.held_rows = None;
        self.events.push_back(Event::Forked {
            reason: reason.into(),
        });
    }

    fn go_disconnected(&mut self) {
        self.state = ConnState::Disconnected;
        self.held_rows = None;
        // Nothing of a push survives the socket: on reconnect the pull
        // comes first and its reply says whether the ops landed.
        self.in_flight = None;
        self.outbox.clear();
        // Who is here is the socket's too: an undrained set must not
        // be read as news on the next one.
        self.events.retain(|e| !matches!(e, Event::Presence { .. }));
        self.events
            .push_back(Event::ConnStateChanged { online: false });
    }

    /// Queue a frame; an encode failure takes the replica offline.
    fn send<T: Serialize>(&mut self, frame: &T, name: &str) {
        if let Err(e) = self.encode_into_outbox(frame) {
            self.events
                .push_back(Event::Error(format!("encode {name}: {e}")));
            self.go_disconnected();
        }
    }

    fn encode_into_outbox<T: Serialize>(
        &mut self,
        value: &T,
    ) -> Result<(), rmp_serde::encode::Error> {
        let bytes = rmp_serde::to_vec_named(value)?;
        self.outbox.push_back(bytes);
        Ok(())
    }
}

#[cfg(test)]
mod tests;
