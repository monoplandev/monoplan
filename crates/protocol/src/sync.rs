//! Wire types for the WebSocket sync surface.
//!
//! Frames are MessagePack-encoded tagged enums (`#[serde(tag = "type")]`)
//! so the discriminator travels in-band — belt and braces against
//! someone wiring the wrong serializer to the wrong endpoint. The
//! protocol version is negotiated on connect via the `Hello` /
//! `HelloAck` exchange before any payload frame is exchanged.
//!
//! A connection is bound to `(account, device)` at upgrade; docs are
//! bound per frame. Every payload frame carries the `doc_id` it is
//! about, and a doc must be opened (`OpenDoc` → `DocOpened`) before
//! any payload frame names it. Today an account has exactly one doc
//! (its primary / Home doc), so a connection opens exactly one doc;
//! the field is the routing key multi-doc sharing will multiplex on
//! (`spec/sharing-plan.md`).

use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// Current wire protocol version. Bump on breaking change; for purely
/// additive evolution rely on MessagePack's tagged-map semantics.
///
/// Note: the v2 per-list order-container CRDT schema
/// (`spec/data-model.md`) shipped *without* a wire bump — frames are
/// unchanged and the doc layout inside the encrypted blobs is opaque
/// to the protocol. Pre-release, single-user: the schema cutover is
/// handled operationally (export JSON → wipe → import), not fenced at
/// the handshake. Likewise `doc_id` landing on every frame and the
/// `OpenDoc` exchange went in without a bump.
pub const PROTOCOL_VERSION: u32 = 1;

/// Encrypted update or rollup payload. Server-side these are opaque
/// blobs — only the client (with the DEK) can decrypt.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EncryptedBlob {
    #[serde(with = "serde_bytes")]
    pub nonce: Vec<u8>,
    #[serde(with = "serde_bytes")]
    pub ciphertext: Vec<u8>,
}

/// A peer's chain value at some op count: an opaque 16 bytes the
/// server stores and compares for equality, never interprets
/// (`spec/sync-protocol.md` §"Fork check"). All zeroes is the empty
/// value, where a peer the server has never seen stands. Travels as
/// MessagePack `bin`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct Chain(pub [u8; 16]);

impl Chain {
    pub const EMPTY: Chain = Chain([0; 16]);
}

impl Serialize for Chain {
    fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_bytes(&self.0)
    }
}

impl<'de> Deserialize<'de> for Chain {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let bytes = serde_bytes::ByteBuf::deserialize(d)?;
        let arr: [u8; 16] = bytes
            .as_slice()
            .try_into()
            .map_err(|_| serde::de::Error::invalid_length(bytes.len(), &"a 16-byte chain value"))?;
        Ok(Chain(arr))
    }
}

/// The ops `start+1..=end` of one Loro peer, with the peer's chain
/// value at each end. A push is stored only if every one of its spans
/// extends exactly from where the server stands on that peer: `start`
/// is the server's count and `from_chain` its chain value.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Span {
    pub peer: u64,
    pub start: i32,
    pub end: i32,
    pub from_chain: Chain,
    pub to_chain: Chain,
}

/// A version vector, `(peer, counter)`: "holds ops `1..=counter` of
/// that peer". A peer left out is at 0. Order carries no meaning.
pub type Vv = Vec<(u64, i32)>;

/// The server's vector for a doc, with each peer's chain value at its
/// count: `(peer, counter, chain)`.
pub type Sv = Vec<(u64, i32, Chain)>;

/// The plaintext description of a stored blob. Asserted by the client
/// that uploaded it; the server cannot check it against the blob, a
/// receiver does.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "type")]
pub enum Header {
    /// One push, as uploaded: a Loro updates blob holding these spans.
    Update { spans: Vec<Span> },
    /// Every op between two vectors in one blob. `from_vv: None` is
    /// the head, a Loro snapshot that loads on its own; any other is
    /// an updates blob that loads on top of the rollups before it.
    Rollup { from_vv: Option<Vv>, vv: Vv },
}

/// One stored blob with its header, as a pull or a broadcast carries it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Row {
    pub header: Header,
    pub blob: EncryptedBlob,
}

// ---------- handshake ----------

/// First frame on every WS connection (client → server).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Hello {
    /// Free-form client identifier ("monoplan-cli", "monoplan-web", ...).
    pub client: String,
    pub client_version: String,
    /// Versions the client can speak. Server picks the highest shared.
    pub supported_protocol_versions: Vec<u32>,
}

/// Server's positive response to `Hello`. Connection-scoped only:
/// anything about a particular doc (its epoch, for one) arrives on
/// `DocOpened`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HelloAck {
    pub server_version: String,
    pub protocol_version: u32,
}

/// Server's negative response to `Hello`. Connection closes after.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HelloRejected {
    pub reason: String,
}

// ---------- client → server frames ----------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum ClientFrame {
    /// Bind a doc to this connection. Must precede any payload frame
    /// naming `doc_id`. The server checks the device's account may
    /// access the doc (today: it is the account's primary doc),
    /// subscribes the connection to the doc's broadcasts, and replies
    /// `DocOpened` — or `DocRejected`, after which the connection
    /// closes. Re-opening an already-open doc is idempotent.
    OpenDoc { doc_id: Uuid },
    /// Upload every op the device holds that the server is not known
    /// to hold, as one Loro updates blob, with the spans it contains.
    /// Stored whole (`PushAck`) or not at all (`PushRejected`). One
    /// push in flight per doc, and never before the first pull on a
    /// socket has completed.
    PushUpdates {
        doc_id: Uuid,
        spans: Vec<Span>,
        blob: EncryptedBlob,
    },
    /// "Here is what my doc holds." Answered with one or more
    /// `UpdatesBatch` frames: the rollups the vector does not contain,
    /// then the update rows with a span ending past it, then the
    /// server's vector on the last frame. A fresh device pulls with an
    /// empty vector; there is no separate bootstrap.
    Pull { doc_id: Uuid, vv: Vv },
    /// Response to a `RollupRequest`: every op between `from_vv` and
    /// `vv` in one blob. Both are echoed from the request (`base_vv`,
    /// `up_to_vv`); the server accepts nothing else. No reply.
    PushRollup {
        doc_id: Uuid,
        from_vv: Option<Vv>,
        vv: Vv,
        blob: EncryptedBlob,
    },
}

impl ClientFrame {
    /// The doc this frame is about.
    pub fn doc_id(&self) -> Uuid {
        match self {
            ClientFrame::OpenDoc { doc_id }
            | ClientFrame::PushUpdates { doc_id, .. }
            | ClientFrame::Pull { doc_id, .. }
            | ClientFrame::PushRollup { doc_id, .. } => *doc_id,
        }
    }
}

/// One account with the doc open on at least one live connection, as
/// listed by `ServerFrame::Presence`. `account_id` matches the ids in
/// `Member` / item attribution; `email` is display.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PresentAccount {
    pub account_id: Uuid,
    pub email: String,
}

// ---------- server → client frames ----------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum ServerFrame {
    /// Response to `OpenDoc`: the doc is bound to this connection and
    /// its broadcasts are flowing. `epoch` is the doc's current
    /// history epoch. Reserved: nothing advances it (history trimming
    /// is not built).
    DocOpened { doc_id: Uuid, epoch: u64 },
    /// Response to an `OpenDoc` the account may not access (or that
    /// this connection cannot take on). The connection closes after.
    DocRejected { doc_id: Uuid, reason: String },
    /// The server has unbound an open doc from this connection
    /// mid-session: the account's membership was removed (or the doc
    /// deleted) while the doc was open. No further frame for it is
    /// served; a later payload frame naming it ends the session. The
    /// rest of the connection carries on. The client should drop its
    /// local copy of the doc (`spec/sharing-plan.md` §Member removal).
    DocClosed { doc_id: Uuid, reason: String },
    /// The push was stored. `spans` echoes it; the device merges them
    /// into what it knows the server holds.
    PushAck { doc_id: Uuid, spans: Vec<Span> },
    /// The push was refused whole and nothing was stored: some span
    /// did not extend exactly from where the server stands on its
    /// peer. `sv` is where it stands. The device pulls and tries
    /// again; a retry after a lost ack lands here, and the pull shows
    /// there is nothing left to send.
    PushRejected { doc_id: Uuid, sv: Sv },
    /// Part of the reply to a `Pull`, in import order. `sv` is set on
    /// the last frame (`complete`), and the device takes it as what
    /// the server holds: takes, not merges.
    UpdatesBatch {
        doc_id: Uuid,
        rows: Vec<Row>,
        complete: bool,
        sv: Option<Sv>,
    },
    /// Sent when another connection with the doc open stores a push.
    /// The headers say what the server now holds whether or not the
    /// receiver can import the blobs yet.
    UpdatesBroadcast { doc_id: Uuid, rows: Vec<Row> },
    /// The server asks this connection for a rollup ending at
    /// `up_to_vv`, its own vector at the moment of asking: the server
    /// names the cut, not the producer. `base_vv: None` asks for the
    /// head (a Loro snapshot at `up_to_vv`); otherwise the ops between
    /// `base_vv`, where the latest rollup ends, and `up_to_vv`. A
    /// device whose doc does not hold all of `up_to_vv` sends nothing
    /// and the request times out.
    RollupRequest {
        doc_id: Uuid,
        base_vv: Option<Vv>,
        up_to_vv: Vv,
    },
    /// Who has the doc open right now: every account with at least one
    /// live connection subscribed to `doc_id`, the receiver's own
    /// included, one entry per account however many devices or tabs it
    /// has. Sent whenever that set changes (an account's first open, its
    /// last close) to every subscriber of the doc, and to a connection
    /// that opens a doc others already have open. A connection alone on
    /// a doc hears nothing and should assume "only me". Not persisted,
    /// not acked: presence is a live signal only, and a reconnect
    /// starts from "only me" until the next frame.
    Presence {
        doc_id: Uuid,
        accounts: Vec<PresentAccount>,
    },
    /// The account's set of memberships grew: it joined a doc through
    /// an invite, or created one, on some device. A nudge with no
    /// payload, sent to every live connection of the account (the
    /// acting device's included, which finds nothing new); the client
    /// re-lists `GET /api/docs` and opens whatever it lacks. The only
    /// frame scoped to the account rather than a doc. Best-effort: a
    /// client that misses it reconciles the same way on its next
    /// connect. Shrinking is `DocClosed`'s job, not this frame's.
    MembershipsChanged,
}

impl ServerFrame {
    /// The doc this frame is about; `None` for the account-scoped
    /// `MembershipsChanged`.
    pub fn doc_id(&self) -> Option<Uuid> {
        match self {
            ServerFrame::DocOpened { doc_id, .. }
            | ServerFrame::DocRejected { doc_id, .. }
            | ServerFrame::DocClosed { doc_id, .. }
            | ServerFrame::PushAck { doc_id, .. }
            | ServerFrame::PushRejected { doc_id, .. }
            | ServerFrame::UpdatesBatch { doc_id, .. }
            | ServerFrame::UpdatesBroadcast { doc_id, .. }
            | ServerFrame::RollupRequest { doc_id, .. }
            | ServerFrame::Presence { doc_id, .. } => Some(*doc_id),
            ServerFrame::MembershipsChanged => None,
        }
    }
}
