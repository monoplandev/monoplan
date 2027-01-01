//! Replica tests: real replicas against an in-memory model of the
//! server (`spec/sync-protocol.md`). The model keeps the server's rules
//! (exact extension, pull by vector, one rollup lease, compaction) and
//! adds what the real one cannot do: it holds the DEK, so it checks
//! that every blob it stores is the blob its header says it is.

use std::collections::BTreeSet;
use std::sync::Arc;

use monoplan_protocol::EncryptedBlob;

use super::*;
use crate::crypto::AEAD_NONCE_LEN;
use crate::doc::LIST_INBOX;
use crate::storage::{MemCheckpoint, MemStorage, boot_doc};

/// The one doc every test replica syncs.
const DOC: uuid::Uuid = uuid::Uuid::nil();

fn enc<T: Serialize>(value: &T) -> Vec<u8> {
    rmp_serde::to_vec_named(value).unwrap()
}

fn dec<T: serde::de::DeserializeOwned>(bytes: &[u8]) -> T {
    rmp_serde::from_slice(bytes).unwrap()
}

fn opts() -> EngineOptions {
    EngineOptions {
        client_name: "test".into(),
        client_version: "0.0.0".into(),
    }
}

fn same_dek(dek: &Dek) -> Dek {
    dek.clone()
}

/// The range a blob declares, read the way a receiver reads it.
fn blob_range(dek: &Dek, blob: &EncryptedBlob) -> BlobRange {
    assert_eq!(blob.nonce.len(), AEAD_NONCE_LEN);
    let plaintext = dek.open(&blob.ciphertext, &blob.nonce).unwrap();
    let meta = loro::LoroDoc::decode_import_blob_meta(&plaintext, false).unwrap();
    BlobRange {
        snapshot: meta.mode.is_snapshot(),
        start: meta.partial_start_vv,
        end: meta.partial_end_vv,
    }
}

// ---------- the model server ----------

/// Everything the server keeps for the doc: what a rewind takes back.
#[derive(Clone, Default)]
struct Store {
    sv: Known,
    updates: Vec<(Vec<Span>, EncryptedBlob)>,
    rollups: Vec<(Option<Vv>, Vv, EncryptedBlob)>,
}

struct Lease {
    dev: usize,
    base: Option<Vv>,
    up_to: Vv,
    expires: u64,
}

enum To {
    Sender(ServerFrame),
    Others(ServerFrame),
}

struct Server {
    store: Store,
    /// The oracle's key. The real server has none.
    dek: Dek,
    /// Update rows at which a rollup is asked for.
    threshold: usize,
    /// Rows per pull frame, small so pulls span several frames.
    batch_rows: usize,
    lease: Option<Lease>,
    /// Counts handled frames; a lease lasts a while of these.
    clock: u64,
    open: BTreeSet<usize>,
}

impl Server {
    fn new(dek: &Dek, threshold: usize) -> Self {
        Self {
            store: Store::default(),
            dek: same_dek(dek),
            threshold,
            batch_rows: 2,
            lease: None,
            clock: 0,
            open: BTreeSet::new(),
        }
    }

    fn sv(&self) -> Sv {
        sv_from_known(&self.store.sv)
    }

    fn vv(&self) -> VersionVector {
        let mut vv = VersionVector::new();
        for (&p, &(c, _)) in &self.store.sv {
            vv.insert(p, c);
        }
        vv
    }

    fn count(&self, peer: u64) -> i32 {
        self.store.sv.get(&peer).map_or(0, |&(c, _)| c)
    }

    fn close(&mut self, dev: usize) {
        self.open.remove(&dev);
        if self.lease.as_ref().is_some_and(|l| l.dev == dev) {
            self.lease = None;
        }
    }

    fn rollup_request(&mut self, dev: usize) -> Option<To> {
        if self.store.updates.len() < self.threshold || self.store.sv.is_empty() {
            return None;
        }
        let up_to = vv_wire(&self.vv());
        let base = self.store.rollups.last().map(|r| r.1.clone());
        if base.as_ref() == Some(&up_to) {
            return None;
        }
        if self.lease.as_ref().is_some_and(|l| self.clock < l.expires) {
            return None;
        }
        self.lease = Some(Lease {
            dev,
            base: base.clone(),
            up_to: up_to.clone(),
            expires: self.clock + 25,
        });
        Some(To::Sender(ServerFrame::RollupRequest {
            doc_id: DOC,
            base_vv: base,
            up_to_vv: up_to,
        }))
    }

    fn handle(&mut self, dev: usize, frame: ClientFrame) -> Vec<To> {
        self.clock += 1;
        let mut out = Vec::new();
        match frame {
            ClientFrame::OpenDoc { .. } => {
                self.open.insert(dev);
                out.push(To::Sender(ServerFrame::DocOpened {
                    doc_id: DOC,
                    epoch: 0,
                }));
            }
            ClientFrame::PushUpdates { spans, blob, .. } => {
                let mut peers = BTreeSet::new();
                let extends = !spans.is_empty()
                    && spans.iter().all(|s| {
                        let (count, chain) = self
                            .store
                            .sv
                            .get(&s.peer)
                            .copied()
                            .unwrap_or((0, Chain::EMPTY));
                        peers.insert(s.peer)
                            && s.end > s.start
                            && s.start == count
                            && s.from_chain == chain
                    });
                if !extends {
                    out.push(To::Sender(ServerFrame::PushRejected {
                        doc_id: DOC,
                        sv: self.sv(),
                    }));
                    return out;
                }
                let header = Header::Update {
                    spans: spans.clone(),
                };
                assert!(
                    header_matches(&header, &blob_range(&self.dek, &blob)),
                    "a pushed blob is not what its spans say: {spans:?}"
                );
                for s in &spans {
                    self.store.sv.insert(s.peer, (s.end, s.to_chain));
                }
                self.store.updates.push((spans.clone(), blob.clone()));
                out.push(To::Sender(ServerFrame::PushAck { doc_id: DOC, spans }));
                out.push(To::Others(ServerFrame::UpdatesBroadcast {
                    doc_id: DOC,
                    rows: vec![Row { header, blob }],
                }));
                out.extend(self.rollup_request(dev));
            }
            ClientFrame::Pull { vv, .. } => {
                let have = vv_from_wire(&vv);
                let mut rows = Vec::new();
                for (from_vv, vv, blob) in &self.store.rollups {
                    if !have.includes_vv(&vv_from_wire(vv)) {
                        rows.push(Row {
                            header: Header::Rollup {
                                from_vv: from_vv.clone(),
                                vv: vv.clone(),
                            },
                            blob: blob.clone(),
                        });
                    }
                }
                for (spans, blob) in &self.store.updates {
                    if spans.iter().any(|s| s.end > counter(&have, s.peer)) {
                        rows.push(Row {
                            header: Header::Update {
                                spans: spans.clone(),
                            },
                            blob: blob.clone(),
                        });
                    }
                }
                let mut chunks: Vec<Vec<Row>> =
                    rows.chunks(self.batch_rows).map(|c| c.to_vec()).collect();
                if chunks.is_empty() {
                    chunks.push(Vec::new());
                }
                let last = chunks.len() - 1;
                for (i, rows) in chunks.into_iter().enumerate() {
                    out.push(To::Sender(ServerFrame::UpdatesBatch {
                        doc_id: DOC,
                        rows,
                        complete: i == last,
                        sv: (i == last).then(|| self.sv()),
                    }));
                }
                out.extend(self.rollup_request(dev));
            }
            ClientFrame::PushRollup {
                from_vv, vv, blob, ..
            } => {
                if self.lease.as_ref().is_none_or(|l| l.dev != dev) {
                    return out;
                }
                let lease = self.lease.take().expect("checked above");
                let latest = self.store.rollups.last().map(|r| r.1.clone());
                let cut = vv_from_wire(&vv);
                if from_vv != lease.base
                    || vv != lease.up_to
                    || from_vv != latest
                    || !self.vv().includes_vv(&cut)
                {
                    return out;
                }
                let header = Header::Rollup {
                    from_vv: from_vv.clone(),
                    vv: vv.clone(),
                };
                assert!(
                    header_matches(&header, &blob_range(&self.dek, &blob)),
                    "a rollup is not what its header says: {from_vv:?} to {vv:?}"
                );
                self.store.rollups.push((from_vv, vv, blob));
                self.store
                    .updates
                    .retain(|(spans, _)| spans.iter().any(|s| s.end > counter(&cut, s.peer)));
            }
        }
        out
    }

    /// Everything the server holds, loaded the way a fresh device
    /// would load it. Panics if it does not load to exactly `sv`.
    fn load(&self) -> Doc {
        let mut doc = Doc::empty();
        let blobs: Vec<&EncryptedBlob> = self
            .store
            .rollups
            .iter()
            .map(|r| &r.2)
            .chain(self.store.updates.iter().map(|u| &u.1))
            .collect();
        if !blobs.is_empty() {
            doc.apply_remote_batch(&self.dek, blobs).unwrap();
        }
        assert_eq!(
            vv_wire(&doc.oplog_vv()),
            vv_wire(&self.vv()),
            "what the server holds does not load to its own vector"
        );
        doc
    }
}

// ---------- the harness ----------

struct Dev {
    peer: u64,
    storage: Arc<MemStorage>,
    replica: Replica,
    /// Frames on their way to the server / to the device.
    up: VecDeque<Vec<u8>>,
    down: VecDeque<Vec<u8>>,
    events: Vec<Event>,
    /// Its store has been put back to an earlier state at least once.
    rewound: bool,
    /// Deferred stores: the store as it was when it last reached disc.
    on_disc: MemCheckpoint,
}

struct Net {
    dek: Dek,
    server: Server,
    devs: Vec<Dev>,
    deferred: bool,
    edits: u64,
    label: String,
    /// `assert_converged` expects every device online (the simulation,
    /// after `quiesce`); otherwise it passes over the ones that are not.
    strict: bool,
}

fn boot(dek: &Dek, storage: &Arc<MemStorage>, peer: u64) -> Replica {
    let (doc, meta) = boot_doc(&**storage, dek, DocId(DOC), Some(peer)).unwrap();
    let mut replica = Replica::new(doc, DocId(DOC), same_dek(dek), Box::new(storage.clone()));
    replica.seed_boot(&meta);
    replica
}

impl Net {
    /// `n` devices on one doc. Device 0 created the doc and holds one
    /// item, saved and unsent; the others start empty.
    fn new(n: usize, threshold: usize, deferred: bool) -> Self {
        let dek = Dek::generate();
        let mut devs = Vec::new();
        for i in 0..n {
            let peer = i as u64 + 1;
            let storage = Arc::new(if deferred {
                MemStorage::with_deferred_durability()
            } else {
                MemStorage::new()
            });
            let replica = if i == 0 {
                Replica::new(
                    Doc::new_with_peer(peer).unwrap(),
                    DocId(DOC),
                    same_dek(&dek),
                    Box::new(storage.clone()),
                )
            } else {
                boot(&dek, &storage, peer)
            };
            let on_disc = storage.checkpoint();
            devs.push(Dev {
                peer,
                storage,
                replica,
                up: VecDeque::new(),
                down: VecDeque::new(),
                events: Vec::new(),
                rewound: false,
                on_disc,
            });
        }
        let mut net = Self {
            server: Server::new(&dek, threshold),
            dek,
            devs,
            deferred,
            edits: 0,
            label: String::new(),
            strict: false,
        };
        net.edit(0);
        net.capture(0);
        net
    }

    fn pump(&mut self, i: usize) {
        let d = &mut self.devs[i];
        while let Some(frame) = d.replica.pop_outbox() {
            d.up.push_back(frame);
        }
        while let Some(event) = d.replica.pop_event() {
            d.events.push(event);
        }
        while d.replica.pop_app_event().is_some() {}
    }

    fn connect(&mut self, i: usize) {
        if !self.devs[i].replica.is_online() {
            self.devs[i].replica.handle_connected();
            self.pump(i);
        }
    }

    /// The socket drops: frames in flight either way are lost.
    fn disconnect(&mut self, i: usize) {
        self.devs[i].replica.handle_disconnected();
        self.devs[i].up.clear();
        self.devs[i].down.clear();
        self.server.close(i);
        self.pump(i);
    }

    /// The server reads one frame from device `i`.
    fn deliver_up(&mut self, i: usize) -> bool {
        let Some(bytes) = self.devs[i].up.pop_front() else {
            return false;
        };
        for to in self.server.handle(i, dec(&bytes)) {
            match to {
                To::Sender(frame) => self.devs[i].down.push_back(enc(&frame)),
                To::Others(frame) => {
                    let bytes = enc(&frame);
                    for &j in &self.server.open {
                        if j != i {
                            self.devs[j].down.push_back(bytes.clone());
                        }
                    }
                }
            }
        }
        true
    }

    /// Device `i` reads one frame from the server.
    fn deliver_down(&mut self, i: usize) -> bool {
        let Some(bytes) = self.devs[i].down.pop_front() else {
            return false;
        };
        self.devs[i].replica.handle_server_bytes(&bytes);
        self.pump(i);
        true
    }

    /// Deliver until nothing is in flight. Each round delivers what
    /// the last one caused, so a healthy exchange is a handful.
    fn run(&mut self) {
        for round in 0.. {
            assert!(
                round < 200,
                "{}: the network never goes quiet (a push and a pull chasing each other)",
                self.label
            );
            let mut moved = false;
            for i in 0..self.devs.len() {
                while self.deliver_up(i) {
                    moved = true;
                }
                while self.deliver_down(i) {
                    moved = true;
                }
            }
            if !moved {
                return;
            }
        }
    }

    /// A local mutation, committed and not yet saved.
    fn edit(&mut self, i: usize) -> String {
        self.edits += 1;
        let text = format!("item {} by {}", self.edits, self.devs[i].peer);
        self.devs[i]
            .replica
            .doc_mut()
            .add_item(LIST_INBOX, &text)
            .unwrap()
    }

    fn capture(&mut self, i: usize) {
        self.devs[i].replica.capture_local_ops().unwrap();
        if !self.deferred {
            self.devs[i].on_disc = self.devs[i].storage.checkpoint();
        }
    }

    /// Save and offer to push: what a host does after a command.
    fn save(&mut self, i: usize) {
        self.capture(i);
        self.devs[i].replica.flush();
        self.pump(i);
        self.capture(i);
    }

    /// Deferred stores: everything written so far reaches disc.
    fn sync_disc(&mut self, i: usize) {
        self.devs[i].on_disc = self.devs[i].storage.checkpoint();
        // The replica saves batches of its own accord too (before a
        // pull, before a push), so ask it for the latest.
        let seq = self.devs[i].replica.last_local_seq;
        self.devs[i].replica.notify_wal_durable(seq);
        self.pump(i);
    }

    /// The process dies and starts again from what is on disc. On a
    /// synchronous store that is everything saved; on a deferred one,
    /// everything up to the last `sync_disc`.
    fn reboot(&mut self, i: usize) {
        self.disconnect(i);
        if self.deferred {
            let on_disc = self.devs[i].on_disc.clone();
            self.devs[i].storage.restore(&on_disc);
        }
        self.devs[i].replica = boot(&self.dek, &self.devs[i].storage, self.devs[i].peer);
    }

    /// The fault: the store goes back to an earlier state and the
    /// device carries on from it.
    fn rewind(&mut self, i: usize, checkpoint: &MemCheckpoint) {
        self.disconnect(i);
        self.devs[i].storage.restore(checkpoint);
        self.devs[i].on_disc = checkpoint.clone();
        self.devs[i].replica = boot(&self.dek, &self.devs[i].storage, self.devs[i].peer);
        self.devs[i].rewound = true;
    }

    /// The server goes back to an earlier state; every socket drops.
    fn server_rewind(&mut self, store: &Store) {
        for i in 0..self.devs.len() {
            self.disconnect(i);
        }
        self.server.store = store.clone();
        self.server.lease = None;
    }

    fn own_count(&self, i: usize) -> i32 {
        counter(&self.devs[i].replica.doc().oplog_vv(), self.devs[i].peer)
    }

    fn take_events(&mut self, i: usize) -> Vec<Event> {
        std::mem::take(&mut self.devs[i].events)
    }

    fn errors(&self, i: usize) -> Vec<&Event> {
        self.devs[i]
            .events
            .iter()
            .filter(|e| matches!(e, Event::Error(_)))
            .collect()
    }

    /// Everyone online, everything saved, nothing in flight.
    fn quiesce(&mut self) {
        for _ in 0..6 {
            for i in 0..self.devs.len() {
                self.connect(i);
                self.save(i);
                if self.deferred {
                    self.sync_disc(i);
                }
            }
            self.run();
        }
    }

    /// The server's rows load to its vector, and every device that has
    /// not forked holds exactly what the server holds.
    fn assert_converged(&self) {
        let label = &self.label;
        let server = self.server.load();
        let want = server.export_json_string();
        for (i, d) in self.devs.iter().enumerate() {
            if d.replica.is_forked() || (!self.strict && !d.replica.is_online()) {
                continue;
            }
            assert!(
                d.replica.is_idle(),
                "{label}: device {i} is not idle ({:?}); last events {:?}",
                d.replica.state,
                &d.events[d.events.len().saturating_sub(6)..]
            );
            assert!(
                !d.replica.has_unsynced_ops(),
                "{label}: device {i} still holds ops the server lacks: doc {:?}, known {:?}, \
                 durable {:?}, server {:?}; last events {:?}",
                vv_wire(&d.replica.doc().oplog_vv()),
                vv_wire(&d.replica.server_known_vv()),
                d.replica.durable,
                vv_wire(&self.server.vv()),
                &d.events[d.events.len().saturating_sub(6)..]
            );
            assert_eq!(
                vv_wire(&d.replica.doc().oplog_vv()),
                vv_wire(&self.server.vv()),
                "{label}: device {i} and the server hold different ops"
            );
            assert_eq!(
                d.replica.doc().export_json_string(),
                want,
                "{label}: device {i} and the server hold different docs"
            );
        }
    }
}

/// One device, online, with its first item pushed.
fn solo() -> Net {
    let mut net = Net::new(1, usize::MAX, false);
    net.connect(0);
    net.run();
    assert!(net.devs[0].replica.is_idle());
    net
}

/// A bare replica over a doc with one item, for tests that feed frames
/// by hand.
fn bare() -> Replica {
    let doc = Doc::new().unwrap();
    doc.add_item(LIST_INBOX, "first").unwrap();
    Replica::new(
        doc,
        DocId(DOC),
        Dek::generate(),
        Box::new(MemStorage::new()),
    )
}

fn drain_events(replica: &mut Replica) -> Vec<Event> {
    let mut out = Vec::new();
    while let Some(e) = replica.pop_event() {
        out.push(e);
    }
    out
}

/// Take a connected `bare` replica to idle on an empty server: open,
/// empty pull, and ack its first push.
fn bare_to_idle(replica: &mut Replica) {
    replica.handle_connected();
    let _open = replica.pop_outbox().expect("OpenDoc");
    replica.handle_server_bytes(&enc(&ServerFrame::DocOpened {
        doc_id: DOC,
        epoch: 0,
    }));
    let _pull = replica.pop_outbox().expect("Pull");
    replica.handle_server_bytes(&enc(&ServerFrame::UpdatesBatch {
        doc_id: DOC,
        rows: vec![],
        complete: true,
        sv: Some(vec![]),
    }));
    let push: ClientFrame = dec(&replica.pop_outbox().expect("the first push"));
    let ClientFrame::PushUpdates { spans, .. } = push else {
        panic!("expected PushUpdates, got {push:?}")
    };
    replica.handle_server_bytes(&enc(&ServerFrame::PushAck { doc_id: DOC, spans }));
    assert!(replica.is_idle());
    drain_events(replica);
}

// ---------- the connection handshake ----------

#[test]
fn hello_frame_advertises_client_and_protocol_version() {
    let hello: Hello = dec(&hello_frame(&opts()));
    assert_eq!(hello.supported_protocol_versions, vec![PROTOCOL_VERSION]);
    assert_eq!(hello.client, "test");
    assert_eq!(hello.client_version, "0.0.0");
}

#[test]
fn parse_hello_response_accepts_matching_version_only() {
    let ack = parse_hello_response(&enc(&HelloAck {
        server_version: "s".into(),
        protocol_version: PROTOCOL_VERSION,
    }))
    .unwrap();
    assert_eq!(ack.server_version, "s");
    assert_eq!(
        parse_hello_response(&enc(&HelloAck {
            server_version: "s".into(),
            protocol_version: 9999,
        }))
        .unwrap_err(),
        HelloError::VersionMismatch(9999)
    );
    assert_eq!(
        parse_hello_response(&enc(&HelloRejected {
            reason: "no overlap".into(),
        }))
        .unwrap_err(),
        HelloError::Rejected("no overlap".into())
    );
    assert_eq!(
        parse_hello_response(&enc(&ServerFrame::DocOpened {
            doc_id: DOC,
            epoch: 0
        }))
        .unwrap_err(),
        HelloError::Malformed
    );
}

#[test]
fn server_frame_doc_id_routes_payload_frames_and_rejects_handshake_frames() {
    let other = uuid::Uuid::from_u128(0xBEEF);
    assert_eq!(
        server_frame_doc_id(&enc(&ServerFrame::PushAck {
            doc_id: other,
            spans: vec![]
        })),
        Some(other)
    );
    assert_eq!(
        server_frame_doc_id(&enc(&HelloAck {
            server_version: "s".into(),
            protocol_version: PROTOCOL_VERSION,
        })),
        None
    );
    assert_eq!(server_frame_doc_id(b"\x00\x01"), None);
}

#[test]
fn memberships_changed_names_no_doc_and_a_replica_ignores_it() {
    let nudge = enc(&ServerFrame::MembershipsChanged);
    assert!(is_memberships_changed(&nudge));
    assert_eq!(server_frame_doc_id(&nudge), None);
    assert!(!is_memberships_changed(&enc(&ServerFrame::DocOpened {
        doc_id: DOC,
        epoch: 0
    })));
    assert!(!is_memberships_changed(b"\x00\x01"));

    let mut replica = bare();
    replica.handle_connected();
    drain_events(&mut replica);
    replica.handle_server_bytes(&nudge);
    assert!(drain_events(&mut replica).is_empty());
}

// ---------- open, pull, push ----------

#[test]
fn open_then_pull_by_vector_then_the_first_push_extends_from_nothing() {
    let mut net = Net::new(1, usize::MAX, false);
    let own = net.own_count(0);
    assert!(own > 0);

    net.connect(0);
    let open: ClientFrame = dec(&net.devs[0].up[0]);
    assert!(matches!(open, ClientFrame::OpenDoc { doc_id } if doc_id == DOC));
    assert_eq!(net.devs[0].up.len(), 1, "nothing before DocOpened");
    assert!(!net.devs[0].replica.is_idle());

    net.deliver_up(0);
    net.deliver_down(0);
    assert_eq!(net.devs[0].replica.server_epoch(), Some(0));
    // The pull says what the doc holds: there is no cursor.
    let pull: ClientFrame = dec(&net.devs[0].up[0]);
    let ClientFrame::Pull { vv, .. } = pull else {
        panic!("expected Pull, got {pull:?}")
    };
    assert_eq!(vv, vec![(1, own)]);
    assert_eq!(net.devs[0].up.len(), 1, "no push before the pull completes");

    net.deliver_up(0);
    net.deliver_down(0);
    // Pull complete: the server holds nothing, so everything goes up,
    // from 0 and the empty chain value to the device's chain head.
    let head = net.devs[0].storage.boot(DocId(DOC)).unwrap().chain_head;
    assert_eq!(head.end, own);
    let push: ClientFrame = dec(&net.devs[0].up[0]);
    let ClientFrame::PushUpdates { spans, .. } = push else {
        panic!("expected PushUpdates, got {push:?}")
    };
    assert_eq!(
        spans,
        vec![Span {
            peer: 1,
            start: 0,
            end: own,
            from_chain: Chain::EMPTY,
            to_chain: head.chain,
        }]
    );
    assert!(net.devs[0].replica.has_unsynced_ops());

    net.run();
    assert!(net.devs[0].replica.is_idle());
    assert!(!net.devs[0].replica.has_unsynced_ops());
    assert_eq!(net.server.sv(), vec![(1, own, head.chain)]);
    // What the server holds is saved, chain values included.
    let saved: Sv = dec(&net.devs[0].storage.server_known_vv());
    assert_eq!(saved, vec![(1, own, head.chain)]);
    let events = net.take_events(0);
    assert_eq!(
        events,
        vec![
            Event::ConnStateChanged { online: true },
            Event::PulledInitial,
            Event::Pushed
        ]
    );
    assert!(net.devs[0].replica.is_settled());
}

#[test]
fn a_new_docs_seeded_snapshot_starts_the_chain_so_its_first_push_goes() {
    // What signup does: the onboarding doc, written as the baseline
    // snapshot with no WAL row, then booted.
    let dek = Dek::generate();
    let storage = Arc::new(MemStorage::new());
    let doc = Doc::new_with_peer(1).unwrap();
    let id = doc.add_item(LIST_INBOX, "welcome").unwrap();
    crate::storage::seed_snapshot(&*storage, &dek, DocId(DOC), &doc).unwrap();
    let own = counter(&doc.oplog_vv(), 1);
    let head = storage.boot(DocId(DOC)).unwrap().chain_head;
    assert_eq!(head.end, own);
    assert_ne!(head.chain, Chain::EMPTY);

    let mut net = Net::new(1, usize::MAX, false);
    net.dek = dek.clone();
    net.server = Server::new(&dek, usize::MAX);
    net.devs[0].storage = storage.clone();
    net.devs[0].replica = boot(&dek, &storage, 1);
    net.connect(0);
    net.run();
    assert_eq!(net.server.sv(), vec![(1, own, head.chain)]);
    assert!(net.server.load().get_item(&id).is_some());
    net.assert_converged();

    // An empty doc (a device that will pull everything) starts none.
    let empty = MemStorage::new();
    crate::storage::seed_snapshot(&empty, &dek, DocId(DOC), &Doc::empty()).unwrap();
    assert_eq!(
        empty.boot(DocId(DOC)).unwrap().chain_head,
        ChainHead::default()
    );
}

#[test]
fn flush_with_nothing_new_sends_nothing() {
    let mut net = solo();
    net.save(0);
    assert!(net.devs[0].up.is_empty());
    assert!(net.devs[0].replica.is_idle());
}

#[test]
fn each_push_extends_exactly_from_the_last() {
    let mut net = solo();
    let first = net.server.sv()[0];
    net.edit(0);
    net.save(0);
    let push: ClientFrame = dec(&net.devs[0].up[0]);
    let ClientFrame::PushUpdates { spans, .. } = push else {
        panic!("expected PushUpdates")
    };
    assert_eq!(spans.len(), 1);
    assert_eq!((spans[0].start, spans[0].from_chain), (first.1, first.2));
    assert_eq!(spans[0].end, net.own_count(0));
    net.run();
    assert_eq!(net.server.store.updates.len(), 2);
    assert!(net.errors(0).is_empty());
    net.assert_converged();
}

#[test]
fn edits_made_while_a_push_is_in_flight_go_in_the_next_one() {
    let mut net = solo();
    net.edit(0);
    net.save(0);
    assert_eq!(net.devs[0].up.len(), 1);
    // In flight. Two more edits: one flushed, one not.
    net.edit(0);
    net.save(0);
    net.edit(0);
    assert_eq!(net.devs[0].up.len(), 1, "one push in flight per doc");
    net.run();
    // The ack sends the rest in one push, the unflushed edit included.
    assert_eq!(net.server.store.updates.len(), 3);
    assert_eq!(net.server.count(1), net.own_count(0));
    net.assert_converged();
}

#[test]
fn flush_during_the_pull_pushes_when_it_completes() {
    let mut net = solo();
    net.reboot(0);
    net.connect(0);
    net.deliver_up(0);
    net.deliver_down(0);
    // Pulling.
    net.edit(0);
    net.save(0);
    assert_eq!(net.devs[0].up.len(), 1, "only the Pull is queued");
    net.run();
    assert_eq!(net.server.count(1), net.own_count(0));
    assert!(net.errors(0).is_empty());
}

#[test]
fn a_second_device_pulls_everything_and_broadcasts_keep_both_current() {
    let mut net = Net::new(2, usize::MAX, false);
    net.connect(0);
    net.run();
    for _ in 0..5 {
        net.edit(0);
        net.save(0);
        net.run();
    }
    // Six rows, two to a frame: the pull spans several frames and the
    // device is idle only after the last.
    net.connect(1);
    net.deliver_up(1);
    net.deliver_down(1);
    net.deliver_up(1);
    net.deliver_down(1);
    assert!(!net.devs[1].replica.is_idle());
    net.run();
    net.assert_converged();
    assert_eq!(net.devs[1].storage.wal_len(), 6, "one WAL row per row");

    // Live from here: each side's push reaches the other by broadcast.
    let id = net.edit(1);
    net.save(1);
    net.run();
    assert!(net.devs[0].replica.doc().get_item(&id).is_some());
    net.edit(0);
    net.save(0);
    net.run();
    net.assert_converged();
    assert!(net.devs[0].events.contains(&Event::Received));
    // A broadcast teaches what the server holds, chain value and all.
    assert_eq!(
        vv_wire(&net.devs[0].replica.server_known_vv()),
        vv_wire(&net.server.vv())
    );
    // And what arrived is on disc: it survives a restart offline.
    net.reboot(0);
    assert!(net.devs[0].replica.doc().get_item(&id).is_some());
    assert!(net.errors(0).is_empty() && net.errors(1).is_empty());
}

#[test]
fn a_duplicate_broadcast_is_not_saved_twice() {
    let mut net = Net::new(2, usize::MAX, false);
    net.connect(0);
    net.connect(1);
    net.run();
    net.edit(0);
    net.save(0);
    net.run();
    let rows = net.devs[1].storage.wal_len();
    let (spans, blob) = net.server.store.updates.last().unwrap().clone();
    net.devs[1]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::UpdatesBroadcast {
            doc_id: DOC,
            rows: vec![Row {
                header: Header::Update { spans },
                blob,
            }],
        }));
    assert_eq!(net.devs[1].storage.wal_len(), rows);
    net.assert_converged();
}

// ---------- a push carries only what is on disc ----------

#[test]
fn nothing_is_pushed_until_the_store_says_it_is_on_disc() {
    let mut net = Net::new(1, usize::MAX, true);
    net.connect(0);
    net.run();
    // Pull complete; the first item is saved but not yet on disc.
    assert!(net.devs[0].replica.is_idle());
    assert!(net.devs[0].replica.has_unsynced_ops());
    assert!(net.server.store.updates.is_empty());

    net.sync_disc(0);
    net.run();
    let first = net.own_count(0);
    assert_eq!(net.server.count(1), first);

    // A push goes up to the last batch on disc and no further.
    net.edit(0);
    net.save(0);
    net.sync_disc(0);
    let on_disc = net.own_count(0);
    net.edit(0);
    net.save(0);
    net.run();
    assert_eq!(net.server.count(1), on_disc);
    assert!(net.own_count(0) > on_disc);

    // So a crash that loses the unsynced batch loses nothing the
    // server holds, and the device is not told it forked.
    net.reboot(0);
    assert_eq!(net.own_count(0), on_disc);
    net.connect(0);
    net.run();
    assert!(!net.devs[0].replica.is_forked());
    net.edit(0);
    net.save(0);
    net.sync_disc(0);
    net.run();
    assert!(net.errors(0).is_empty());
    net.assert_converged();
}

// ---------- lost acks and refused pushes ----------

#[test]
fn a_lost_ack_is_settled_by_the_next_pull_not_by_a_retry() {
    let mut net = solo();
    net.edit(0);
    net.save(0);
    net.deliver_up(0);
    // Stored; the ack is in flight when the socket drops.
    net.disconnect(0);
    assert_eq!(net.server.count(1), net.own_count(0));
    assert!(net.devs[0].replica.has_unsynced_ops());
    let rows = net.server.store.updates.len();

    net.connect(0);
    net.run();
    assert!(!net.devs[0].replica.has_unsynced_ops());
    assert_eq!(net.server.store.updates.len(), rows, "nothing sent twice");
    assert!(!net.devs[0].replica.is_forked());
    assert!(net.errors(0).is_empty());
}

/// The trace `spec/tla/NOTES.md` phase 0e found without a rewind: push,
/// lose the ack, edit, reconnect. The server stands at the end of the
/// push before last, and the device must still hold the chain value
/// there.
#[test]
fn a_lost_ack_then_an_edit_finds_the_server_at_an_older_push_end() {
    let mut net = solo();
    net.edit(0);
    net.save(0);
    net.deliver_up(0);
    net.disconnect(0);
    let stood = net.server.sv()[0];

    net.edit(0);
    net.save(0);
    assert!(net.own_count(0) > stood.1);
    net.connect(0);
    net.deliver_up(0);
    net.deliver_down(0);
    net.deliver_up(0);
    net.deliver_down(0);
    let push: ClientFrame = dec(&net.devs[0].up[0]);
    let ClientFrame::PushUpdates { spans, .. } = push else {
        panic!("expected PushUpdates, got {push:?}")
    };
    assert_eq!((spans[0].start, spans[0].from_chain), (stood.1, stood.2));
    net.run();
    assert!(!net.devs[0].replica.is_forked());
    assert!(net.errors(0).is_empty());
    net.assert_converged();
}

#[test]
fn a_refused_push_pulls_and_extends_from_where_the_server_stands() {
    let mut net = solo();
    let early = net.server.store.clone();
    net.edit(0);
    net.save(0);
    net.run();
    // The server falls back under a live socket (it would drop it; the
    // point here is the refusal). The device's idea of it is now ahead.
    net.server.store = early;
    net.edit(0);
    net.save(0);
    net.deliver_up(0);
    let refused: ServerFrame = dec(&net.devs[0].down[0]);
    assert!(matches!(refused, ServerFrame::PushRejected { .. }));
    assert_eq!(net.server.store.updates.len(), 1, "refused whole");
    net.deliver_down(0);
    let pull: ClientFrame = dec(&net.devs[0].up[0]);
    assert!(matches!(pull, ClientFrame::Pull { .. }));
    net.run();
    // The pull's vector was taken, and the next push covered both edits.
    assert_eq!(net.server.count(1), net.own_count(0));
    assert_eq!(net.server.store.updates.len(), 2);
    assert!(!net.devs[0].replica.is_forked());
    net.assert_converged();
}

// ---------- server rewind ----------

#[test]
fn after_a_server_rewind_the_devices_put_back_what_it_lost() {
    let mut net = Net::new(2, usize::MAX, false);
    net.connect(0);
    net.connect(1);
    net.run();
    let early = net.server.store.clone();
    let a = net.edit(0);
    net.save(0);
    net.run();
    let b = net.edit(1);
    net.save(1);
    net.run();
    let full = vv_wire(&net.server.vv());

    net.server_rewind(&early);
    // Only device 1 comes back. It holds device 0's ops too, and the
    // chain value it saw for them, so it uploads both peers' runs.
    net.connect(1);
    net.run();
    assert_eq!(vv_wire(&net.server.vv()), full);
    let (spans, _) = net.server.store.updates.last().unwrap();
    assert_eq!(spans.len(), 2, "one push, both peers: {spans:?}");
    let restored = net.server.load();
    assert!(restored.get_item(&a).is_some() && restored.get_item(&b).is_some());

    // Device 0 finds the server where it left it: no fork, nothing to do.
    net.connect(0);
    net.run();
    for i in 0..2 {
        assert!(!net.devs[i].replica.is_forked());
        assert!(net.errors(i).is_empty(), "{:?}", net.errors(i));
    }
    net.assert_converged();
}

#[test]
fn a_pull_takes_the_servers_vector_and_does_not_merge_it() {
    let mut net = solo();
    let early = net.server.store.clone();
    net.edit(0);
    net.save(0);
    net.run();
    let before = net.own_count(0);
    net.server_rewind(&early);
    net.connect(0);
    net.deliver_up(0);
    net.deliver_down(0);
    net.deliver_up(0);
    net.deliver_down(0);
    // Pull complete: what the device believes fell back with the server.
    let push: ClientFrame = dec(&net.devs[0].up[0]);
    let ClientFrame::PushUpdates { spans, .. } = push else {
        panic!("expected PushUpdates, got {push:?}")
    };
    assert!(spans[0].start < before);
    assert_eq!(spans[0].end, before);
    net.run();
    net.assert_converged();
}

// ---------- the fork check ----------

/// Push, lose the store back to before the push, write something else.
fn rewound_after_a_push(edit_after: bool) -> (Net, i32) {
    let mut net = solo();
    let checkpoint = net.devs[0].storage.checkpoint();
    net.edit(0);
    net.save(0);
    net.run();
    let pushed = net.server.count(1);
    net.rewind(0, &checkpoint);
    assert!(net.own_count(0) < pushed);
    if edit_after {
        net.edit(0);
        net.save(0);
    }
    net.take_events(0);
    (net, pushed)
}

#[test]
fn a_store_that_went_backwards_and_carried_on_is_forked() {
    let (mut net, pushed) = rewound_after_a_push(true);
    let local = net.devs[0].replica.doc().export_json_string();
    let rows = net.server.store.updates.len();

    net.connect(0);
    net.run();
    let d = &net.devs[0];
    assert!(d.replica.is_forked());
    assert!(
        d.events.iter().any(|e| matches!(e, Event::Forked { .. })),
        "{:?}",
        d.events
    );
    // It stops: nothing reached the server, nothing was imported.
    assert_eq!(net.server.store.updates.len(), rows);
    assert_eq!(net.server.count(1), pushed);
    assert_eq!(d.replica.doc().export_json_string(), local);
    assert!(d.replica.is_online() && !d.replica.is_idle());

    // The local copy still takes edits and still saves them; none go out.
    let id = net.edit(0);
    net.save(0);
    assert!(net.devs[0].up.is_empty());
    net.run();
    assert_eq!(net.server.store.updates.len(), rows);

    // Not healed by a restart: the next pull finds the same thing.
    net.reboot(0);
    assert!(net.devs[0].replica.doc().get_item(&id).is_some());
    net.take_events(0);
    net.connect(0);
    net.run();
    assert!(net.devs[0].replica.is_forked());
    assert!(
        net.devs[0]
            .events
            .iter()
            .any(|e| matches!(e, Event::Forked { .. }))
    );
}

#[test]
fn a_forked_device_ignores_broadcasts_and_rollup_requests() {
    let (mut net, _) = rewound_after_a_push(true);
    net.connect(0);
    net.run();
    assert!(net.devs[0].replica.is_forked());
    let local = net.devs[0].replica.doc().export_json_string();
    net.take_events(0);
    let (spans, blob) = net.server.store.updates[0].clone();
    for frame in [
        ServerFrame::UpdatesBroadcast {
            doc_id: DOC,
            rows: vec![Row {
                header: Header::Update { spans },
                blob,
            }],
        },
        ServerFrame::RollupRequest {
            doc_id: DOC,
            base_vv: None,
            up_to_vv: vec![(1, 1)],
        },
    ] {
        net.devs[0].replica.handle_server_bytes(&enc(&frame));
    }
    net.pump(0);
    assert!(net.devs[0].up.is_empty());
    assert!(net.devs[0].events.is_empty(), "{:?}", net.devs[0].events);
    assert_eq!(net.devs[0].replica.doc().export_json_string(), local);
    // Leaving still works.
    net.devs[0]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::DocClosed {
            doc_id: DOC,
            reason: "membership removed".into(),
        }));
    assert!(!net.devs[0].replica.is_online());
}

#[test]
fn a_store_that_went_backwards_and_wrote_nothing_takes_its_ops_back() {
    let (mut net, pushed) = rewound_after_a_push(false);
    net.connect(0);
    net.run();
    assert!(!net.devs[0].replica.is_forked());
    assert_eq!(net.own_count(0), pushed);
    // It adopted the server's chain value there, and builds on it.
    let stood = net.server.sv()[0];
    assert_eq!(
        net.devs[0].storage.boot(DocId(DOC)).unwrap().chain_head,
        ChainHead {
            end: pushed,
            chain: stood.2
        }
    );
    net.edit(0);
    net.save(0);
    net.run();
    assert!(net.server.count(1) > pushed);
    assert!(net.errors(0).is_empty());
    net.assert_converged();
    // And it survives a restart as an ordinary device.
    net.reboot(0);
    net.connect(0);
    net.run();
    assert!(!net.devs[0].replica.is_forked());
    net.assert_converged();
}

#[test]
fn an_edit_made_during_the_pull_that_would_take_ops_back_is_a_fork() {
    let (mut net, _) = rewound_after_a_push(false);
    net.connect(0);
    net.deliver_up(0);
    net.deliver_down(0);
    // The pull is out. The device writes before the reply lands.
    net.edit(0);
    net.run();
    assert!(net.devs[0].replica.is_forked());
}

/// A broadcast that carries ops of this device's own peer that it does
/// not hold. Only a pull can say what that means, so the row is left,
/// a pull goes out, and nothing is pushed until it completes. (It takes
/// two faults to get here: this device lost pushed ops, and someone
/// else is putting them back on a server that had lost them too.)
#[test]
fn a_broadcast_of_own_ops_this_device_lacks_forces_a_pull_before_any_push() {
    let mut net = solo();
    let early_server = net.server.store.clone();
    let early_store = net.devs[0].storage.checkpoint();
    net.edit(0);
    net.save(0);
    net.run();
    let pushed = net.server.count(1);
    let full_server = net.server.store.clone();
    let (spans, blob) = full_server.updates.last().unwrap().clone();

    // Both go back to before that push; the device comes up level
    // with the server and idle.
    net.rewind(0, &early_store);
    net.server.store = early_server;
    net.connect(0);
    net.run();
    assert!(net.devs[0].replica.is_idle());
    let held = net.own_count(0);
    assert!(held < pushed);

    // The server gets the row back, and broadcasts it.
    net.server.store = full_server;
    net.devs[0]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::UpdatesBroadcast {
            doc_id: DOC,
            rows: vec![Row {
                header: Header::Update { spans },
                blob,
            }],
        }));
    net.pump(0);
    assert_eq!(
        net.own_count(0),
        held,
        "not imported on a broadcast's say-so"
    );
    assert_eq!(net.devs[0].up.len(), 1);
    let pull: ClientFrame = dec(&net.devs[0].up[0]);
    assert!(matches!(pull, ClientFrame::Pull { .. }), "{pull:?}");
    // Asked to push meanwhile: nothing goes until the pull is done.
    net.save(0);
    assert_eq!(net.devs[0].up.len(), 1);

    // It had written nothing since, so the pull hands the ops back.
    net.run();
    assert!(!net.devs[0].replica.is_forked());
    assert_eq!(net.own_count(0), pushed);
    net.assert_converged();
}

/// The same two faults, but the device has written again since: its
/// doc counts as many ops of its peer as the broadcast row names, and
/// they are different ones. The count alone would let the row through
/// and teach the device that the server holds "its" ops; the chain
/// value says otherwise, and the pull that follows stops the device.
#[test]
fn a_broadcast_of_a_different_run_of_own_ops_is_left_for_a_pull_which_finds_the_fork() {
    let mut net = solo();
    let early_server = net.server.store.clone();
    let early_store = net.devs[0].storage.checkpoint();
    net.edit(0);
    net.save(0);
    net.run();
    let pushed = net.server.count(1);
    let full_server = net.server.store.clone();
    let (spans, blob) = full_server.updates.last().unwrap().clone();

    net.rewind(0, &early_store);
    net.server.store = early_server;
    net.connect(0);
    net.run();
    assert!(net.devs[0].replica.is_idle());
    // It writes other ops under the same ids, saved and not yet pushed.
    while net.own_count(0) < pushed {
        net.edit(0);
    }
    net.capture(0);
    assert!(net.devs[0].up.is_empty());
    let fp = net.devs[0].replica.doc().fingerprint();
    let known_before = net.devs[0].replica.server_known_vv();

    // The server gets its rows back, and broadcasts the last.
    net.server.store = full_server;
    net.devs[0]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::UpdatesBroadcast {
            doc_id: DOC,
            rows: vec![Row {
                header: Header::Update { spans },
                blob,
            }],
        }));
    net.pump(0);
    assert_eq!(net.devs[0].replica.doc().fingerprint(), fp);
    assert_eq!(net.devs[0].replica.server_known_vv(), known_before);
    let pull: ClientFrame = dec(&net.devs[0].up[0]);
    assert!(matches!(pull, ClientFrame::Pull { .. }), "{pull:?}");
    net.run();
    assert!(net.devs[0].replica.is_forked());
    assert_eq!(
        net.server.count(1),
        pushed,
        "nothing laid over the server's run"
    );
}

#[test]
fn a_rewind_that_lost_only_unpushed_ops_is_not_a_fork() {
    let mut net = solo();
    let checkpoint = net.devs[0].storage.checkpoint();
    net.disconnect(0);
    net.edit(0);
    net.save(0);
    net.rewind(0, &checkpoint);
    net.edit(0);
    net.save(0);
    net.connect(0);
    net.run();
    assert!(!net.devs[0].replica.is_forked());
    net.assert_converged();
}

// ---------- headers are checked against blobs ----------

/// A real row (device 0's first push) and a fresh device to feed it to.
fn a_row_and_a_reader() -> (Net, Vec<Span>, EncryptedBlob) {
    let mut net = Net::new(2, usize::MAX, false);
    net.connect(0);
    net.run();
    let (spans, blob) = net.server.store.updates[0].clone();
    (net, spans, blob)
}

#[test]
fn a_broadcast_row_whose_header_lies_is_dropped() {
    let (mut net, mut spans, blob) = a_row_and_a_reader();
    net.connect(1);
    net.run();
    let held = vv_wire(&net.devs[1].replica.doc().oplog_vv());
    net.edit(0);
    net.save(0);
    net.deliver_up(0);
    // Swap the broadcast for one with the first push's blob under the
    // new row's spans.
    let real: ServerFrame = dec(&net.devs[1].down.pop_front().unwrap());
    let ServerFrame::UpdatesBroadcast { rows, .. } = real else {
        panic!("expected a broadcast")
    };
    let Header::Update { spans: new_spans } = &rows[0].header else {
        panic!("expected an update row")
    };
    spans.clone_from(new_spans);
    net.devs[1]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::UpdatesBroadcast {
            doc_id: DOC,
            rows: vec![Row {
                header: Header::Update { spans },
                blob,
            }],
        }));
    net.pump(1);
    assert!(
        matches!(net.errors(1).as_slice(), [Event::Error(s)] if s.contains("does not describe")),
        "{:?}",
        net.devs[1].events
    );
    assert_eq!(vv_wire(&net.devs[1].replica.doc().oplog_vv()), held);
    // Nothing was learned from it either.
    assert_eq!(vv_wire(&net.devs[1].replica.server_known_vv()), held);
    assert!(net.devs[1].replica.is_idle());
}

#[test]
fn a_pull_row_whose_header_lies_ends_the_pull_without_its_vector() {
    let (mut net, mut spans, blob) = a_row_and_a_reader();
    net.connect(1);
    net.deliver_up(1);
    net.deliver_down(1);
    net.devs[1].up.clear();
    spans[0].end += 1;
    net.devs[1]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::UpdatesBatch {
            doc_id: DOC,
            rows: vec![Row {
                header: Header::Update { spans },
                blob,
            }],
            complete: true,
            sv: Some(net.server.sv()),
        }));
    net.pump(1);
    assert!(!net.devs[1].replica.is_online());
    assert!(net.devs[1].replica.server_known_vv().is_empty());
    assert!(net.devs[1].replica.doc().oplog_vv().is_empty());
}

#[test]
fn a_rollup_header_must_match_too() {
    let (_net, spans, blob) = a_row_and_a_reader();
    let dek = &_net.dek;
    let range = blob_range(dek, &blob);
    let end = spans[0].end;
    // An updates blob is never the head, and a rollup from 0 is not a
    // head unless it is a snapshot.
    assert!(header_matches(&Header::Update { spans }, &range));
    assert!(!header_matches(
        &Header::Rollup {
            from_vv: None,
            vv: vec![(1, end)]
        },
        &range
    ));
    assert!(header_matches(
        &Header::Rollup {
            from_vv: Some(vec![]),
            vv: vec![(1, end)]
        },
        &range
    ));
    assert!(!header_matches(
        &Header::Rollup {
            from_vv: Some(vec![]),
            vv: vec![(1, end), (2, 3)]
        },
        &range
    ));
}

// ---------- rollups ----------

#[test]
fn rollups_are_cut_at_the_servers_vector_and_a_late_device_loads_them() {
    let mut net = Net::new(3, 3, false);
    net.connect(0);
    net.run();
    net.edit(0);
    net.save(0);
    net.run();
    // The third row makes the doc due. Deliver the push, then edit
    // again before the ack and the request are read: the ack sends the
    // new edit, so when the request is answered the doc holds an op the
    // server does not. The rollup must stop short of it (the model
    // server checks every blob against its header).
    net.edit(0);
    net.save(0);
    net.deliver_up(0);
    let cut = vv_wire(&net.server.vv());
    net.edit(0);
    net.run();
    assert_eq!(net.server.store.rollups.len(), 1);
    assert_eq!(net.server.store.rollups[0].0, None, "the first is the head");
    assert_eq!(net.server.store.rollups[0].1, cut);
    assert_eq!(
        net.server.store.updates.len(),
        1,
        "the rows under it are gone"
    );
    assert!(net.server.count(1) > cut[0].1);

    // A new device: the head, then the row after it. The head is not
    // WAL-logged; the pull ends with a local snapshot instead.
    net.connect(1);
    net.run();
    net.assert_converged();
    let boot = net.devs[1].storage.boot(DocId(DOC)).unwrap();
    assert!(boot.snapshot.is_some());
    assert!(boot.replay.is_empty());
    net.reboot(1);
    net.connect(1);
    net.run();
    net.assert_converged();

    // More rows, a second rollup: it starts where the head ends.
    for _ in 0..2 {
        net.edit(1);
        net.save(1);
        net.run();
    }
    assert_eq!(net.server.store.rollups.len(), 2);
    assert_eq!(net.server.store.rollups[1].0, Some(cut));
    assert_eq!(
        net.server.store.rollups[1].1,
        vv_wire(&net.server.vv()),
        "cut at the server's vector"
    );
    assert!(net.server.store.updates.is_empty());

    // A device with nothing loads head and rollup in order.
    net.connect(2);
    net.run();
    net.assert_converged();
    for i in 0..3 {
        assert!(net.errors(i).is_empty(), "{:?}", net.errors(i));
    }
}

#[test]
fn a_rollup_request_is_declined_in_silence_by_a_device_that_lacks_the_cut() {
    let mut net = solo();
    let own = net.own_count(0);
    net.take_events(0);
    net.devs[0]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::RollupRequest {
            doc_id: DOC,
            base_vv: None,
            up_to_vv: vec![(1, own), (9, 4)],
        }));
    net.pump(0);
    assert!(net.devs[0].up.is_empty());
    assert!(net.devs[0].events.is_empty());

    // One it can answer, with a base: exactly the ops between.
    net.edit(0);
    net.save(0);
    net.run();
    let now = net.own_count(0);
    net.devs[0]
        .replica
        .handle_server_bytes(&enc(&ServerFrame::RollupRequest {
            doc_id: DOC,
            base_vv: Some(vec![(1, own)]),
            up_to_vv: vec![(1, now)],
        }));
    net.pump(0);
    let answer: ClientFrame = dec(&net.devs[0].up[0]);
    let ClientFrame::PushRollup {
        from_vv, vv, blob, ..
    } = answer
    else {
        panic!("expected PushRollup, got {answer:?}")
    };
    assert_eq!(
        (from_vv.clone(), vv.clone()),
        (Some(vec![(1, own)]), vec![(1, now)])
    );
    assert!(header_matches(
        &Header::Rollup { from_vv, vv },
        &blob_range(&net.dek, &blob)
    ));
}

// ---------- local persistence ----------

#[test]
fn every_saved_batch_advances_the_chain_in_the_same_write() {
    let mut net = Net::new(1, usize::MAX, false);
    let first = net.devs[0].storage.boot(DocId(DOC)).unwrap().chain_head;
    assert_eq!(first.end, net.own_count(0));
    assert_ne!(first.chain, Chain::EMPTY);
    net.edit(0);
    net.save(0);
    let second = net.devs[0].storage.boot(DocId(DOC)).unwrap().chain_head;
    assert_eq!(second.end, net.own_count(0));
    assert_ne!(second.chain, first.chain);
    assert_eq!(
        net.devs[0].storage.chain_ends(),
        vec![(first.end, first.chain), (second.end, second.chain)]
    );
    // Saving nothing writes nothing.
    net.save(0);
    assert_eq!(net.devs[0].storage.wal_len(), 2);
}

#[test]
fn folding_the_wal_keeps_unsent_ops_and_the_chain() {
    let mut net = solo();
    net.disconnect(0);
    let id = net.edit(0);
    net.save(0);
    assert!(net.devs[0].replica.wal_rows() > 0);
    // A threshold gates the hot path; the forced fold does not wait.
    assert!(
        !net.devs[0]
            .replica
            .snapshot_if_wal_exceeds(64, u64::MAX)
            .unwrap()
    );
    assert!(net.devs[0].replica.force_snapshot().unwrap());
    assert_eq!(net.devs[0].storage.wal_len(), 0);
    assert_eq!(net.devs[0].replica.wal_bytes(), 0);
    assert!(!net.devs[0].replica.force_snapshot().unwrap());

    net.reboot(0);
    assert!(net.devs[0].replica.doc().get_item(&id).is_some());
    assert!(net.devs[0].replica.has_unsynced_ops());
    net.connect(0);
    net.run();
    assert!(net.server.load().get_item(&id).is_some());
    assert!(!net.devs[0].replica.is_forked());
    net.assert_converged();
}

#[test]
fn the_byte_threshold_folds_too() {
    let mut net = solo();
    net.edit(0);
    net.save(0);
    assert!(
        net.devs[0]
            .replica
            .snapshot_if_wal_exceeds(u64::MAX, 1)
            .unwrap()
    );
    assert_eq!(net.devs[0].storage.wal_len(), 0);
}

// ---------- frames that are not about syncing ----------

#[test]
fn doc_rejected_disconnects_with_doc_closed() {
    let mut replica = bare();
    replica.handle_connected();
    drain_events(&mut replica);
    let _open = replica.pop_outbox().expect("OpenDoc");
    assert!(replica.pop_outbox().is_none(), "no Pull before DocOpened");
    replica.handle_server_bytes(&enc(&ServerFrame::DocRejected {
        doc_id: DOC,
        reason: "not a member".into(),
    }));
    assert!(!replica.is_online());
    let events = drain_events(&mut replica);
    assert!(
        matches!(events[0], Event::DocClosed { ref reason } if reason.contains("not a member"))
    );
    assert!(matches!(
        events.last(),
        Some(Event::ConnStateChanged { online: false })
    ));
}

#[test]
fn doc_closed_mid_session_disconnects_with_doc_closed() {
    let mut replica = bare();
    bare_to_idle(&mut replica);
    replica.handle_server_bytes(&enc(&ServerFrame::DocClosed {
        doc_id: DOC,
        reason: "membership removed".into(),
    }));
    assert!(!replica.is_online());
    assert!(replica.pop_outbox().is_none());
    let events = drain_events(&mut replica);
    assert!(
        matches!(events[0], Event::DocClosed { ref reason } if reason.contains("membership removed")),
        "{events:?}"
    );
    assert!(matches!(
        events.last(),
        Some(Event::ConnStateChanged { online: false })
    ));
}

#[test]
fn presence_surfaces_as_event_without_touching_sync_state() {
    let mut replica = bare();
    replica.handle_connected();
    let _open = replica.pop_outbox().expect("OpenDoc");
    replica.handle_server_bytes(&enc(&ServerFrame::DocOpened {
        doc_id: DOC,
        epoch: 0,
    }));
    let _pull = replica.pop_outbox().expect("Pull");
    drain_events(&mut replica);
    let who = vec![PresentAccount {
        account_id: uuid::Uuid::from_u128(7),
        email: "a@example.com".into(),
    }];
    // Mid-pull: accepted, nothing goes out, the pull continues.
    replica.handle_server_bytes(&enc(&ServerFrame::Presence {
        doc_id: DOC,
        accounts: who.clone(),
    }));
    assert_eq!(
        drain_events(&mut replica),
        vec![Event::Presence { accounts: who }]
    );
    assert!(replica.pop_outbox().is_none());
    assert!(replica.is_online() && !replica.is_idle());
}

#[test]
fn undrained_presence_goes_with_the_socket() {
    let mut replica = bare();
    replica.handle_connected();
    replica.handle_server_bytes(&enc(&ServerFrame::DocOpened {
        doc_id: DOC,
        epoch: 0,
    }));
    drain_events(&mut replica);
    replica.handle_server_bytes(&enc(&ServerFrame::Presence {
        doc_id: DOC,
        accounts: vec![PresentAccount {
            account_id: uuid::Uuid::from_u128(7),
            email: "a@example.com".into(),
        }],
    }));
    replica.handle_disconnected();
    assert_eq!(
        drain_events(&mut replica),
        vec![Event::ConnStateChanged { online: false }]
    );
}

#[test]
fn handle_timeout_while_opening_emits_error() {
    let mut replica = bare();
    replica.handle_connected();
    let _open = replica.pop_outbox().unwrap();
    drain_events(&mut replica);
    replica.handle_timeout();
    let events = drain_events(&mut replica);
    assert!(matches!(events.as_slice(), [Event::Error(s)] if s.contains("timed out")));
    assert!(
        replica.is_online(),
        "timeout only reports; the host decides"
    );
}

#[test]
fn frame_for_another_doc_is_ignored() {
    let mut replica = bare();
    bare_to_idle(&mut replica);
    let other = uuid::Uuid::from_u128(0xDEAD_BEEF);
    // Garbage ciphertext: the frame must be refused on its doc id
    // before anything tries to decrypt it.
    replica.handle_server_bytes(&enc(&ServerFrame::UpdatesBroadcast {
        doc_id: other,
        rows: vec![Row {
            header: Header::Update { spans: vec![] },
            blob: EncryptedBlob {
                nonce: vec![0; 24],
                ciphertext: vec![0; 16],
            },
        }],
    }));
    let events = drain_events(&mut replica);
    assert!(
        matches!(events.as_slice(), [Event::Error(s)] if s.contains("this replica syncs")),
        "expected a single routing error, got {events:?}"
    );
    assert!(replica.is_idle());
    assert!(replica.pop_outbox().is_none());
}

#[test]
fn frames_out_of_place_are_errors_and_change_nothing() {
    let mut replica = bare();
    replica.handle_server_bytes(b"anything");
    assert!(matches!(
        drain_events(&mut replica).as_slice(),
        [Event::Error(s)] if s.contains("while disconnected")
    ));

    bare_to_idle(&mut replica);
    replica.handle_connected();
    assert!(matches!(
        drain_events(&mut replica).as_slice(),
        [Event::Error(s)] if s.contains("already connected")
    ));

    replica.handle_server_bytes(b"\xff\xff\xff");
    assert!(matches!(
        drain_events(&mut replica).as_slice(),
        [Event::Error(s)] if s.contains("decode ServerFrame")
    ));

    for frame in [
        ServerFrame::PushAck {
            doc_id: DOC,
            spans: vec![],
        },
        ServerFrame::PushRejected {
            doc_id: DOC,
            sv: vec![],
        },
        ServerFrame::UpdatesBatch {
            doc_id: DOC,
            rows: vec![],
            complete: true,
            sv: Some(vec![]),
        },
        ServerFrame::DocOpened {
            doc_id: DOC,
            epoch: 0,
        },
    ] {
        replica.handle_server_bytes(&enc(&frame));
        assert!(
            matches!(
                drain_events(&mut replica).as_slice(),
                [Event::Error(s)] if s.contains("unexpected state")
            ),
            "{frame:?}"
        );
        assert!(replica.is_idle());
        assert!(replica.pop_outbox().is_none());
    }
}

#[test]
fn a_pull_that_ends_without_the_servers_vector_drops_the_connection() {
    let mut replica = bare();
    replica.handle_connected();
    let _open = replica.pop_outbox().expect("OpenDoc");
    replica.handle_server_bytes(&enc(&ServerFrame::DocOpened {
        doc_id: DOC,
        epoch: 0,
    }));
    replica.handle_server_bytes(&enc(&ServerFrame::UpdatesBatch {
        doc_id: DOC,
        rows: vec![],
        complete: true,
        sv: None,
    }));
    assert!(!replica.is_online());
}

// ---------- the randomised simulation ----------

struct Rng(u64);

impl Rng {
    fn below(&mut self, n: u64) -> u64 {
        // xorshift64*
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        (self.0.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 33) % n
    }
}

#[derive(Clone, Copy, Debug)]
struct Faults {
    /// The server falls back to an earlier state of itself.
    server_rewind: bool,
    /// A device's store falls back to an earlier state of itself.
    store_rewind: bool,
    /// Stores that reach disc late (the web's): a crash loses whatever
    /// had not reached it.
    deferred: bool,
}

/// Several real replicas and the model server under random edits,
/// lost frames, dropped sockets, restarts, WAL folds, rollups and the
/// faults asked for. Checks the model's invariants (`spec/tla/`):
///
///   - what the server holds always loads, to exactly its vector
///     (`ServerClosed`), and every blob is what its header says;
///   - nobody is told they forked unless their store really went
///     backwards (`NoFalseAlarm`);
///   - every device that has not forked ends up holding exactly what
///     the server holds (`NoForkStored`, `EventuallyConverged`), which,
///     docs never shrinking otherwise, means everything a server
///     rewind lost came back.
fn simulate(seed: u64, faults: Faults, steps: usize) {
    const DEVS: usize = 3;
    let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
    let mut net = Net::new(DEVS, 4, faults.deferred);
    net.label = format!("seed {seed} {faults:?}");
    net.strict = true;
    if faults.deferred {
        net.sync_disc(0);
    }
    let mut server_states: Vec<Store> = Vec::new();
    let mut store_states: Vec<Vec<MemCheckpoint>> = vec![Vec::new(); DEVS];

    for step in 0..steps {
        let i = rng.below(DEVS as u64) as usize;
        match rng.below(100) {
            0..=24 => {
                // A device that has pulled nothing yet has nothing to
                // add to.
                if !net.devs[i].replica.doc().oplog_vv().is_empty() {
                    net.edit(i);
                    if rng.below(4) != 0 {
                        net.save(i);
                    }
                }
            }
            25..=44 => {
                net.deliver_up(i);
            }
            45..=69 => {
                net.deliver_down(i);
            }
            70..=77 => net.connect(i),
            78..=82 => net.disconnect(i),
            83..=85 => net.reboot(i),
            86..=88 => {
                net.capture(i);
                net.devs[i].replica.snapshot_if_wal_exceeds(1, 0).unwrap();
            }
            89..=91 => {
                if faults.deferred {
                    net.sync_disc(i);
                } else {
                    net.save(i);
                }
            }
            92..=93 if faults.server_rewind => server_states.push(net.server.store.clone()),
            94..=95 if faults.server_rewind && !server_states.is_empty() => {
                let k = rng.below(server_states.len() as u64) as usize;
                let state = server_states[k].clone();
                net.server_rewind(&state);
            }
            96..=97 if faults.store_rewind => {
                store_states[i].push(net.devs[i].storage.checkpoint());
            }
            98..=99 if faults.store_rewind && !store_states[i].is_empty() => {
                let k = rng.below(store_states[i].len() as u64) as usize;
                let state = store_states[i][k].clone();
                net.rewind(i, &state);
            }
            _ => {}
        }
        // The server's rows load at every step, not only at rest.
        if step % 16 == 0 {
            net.server.load();
        }
        if step % 120 == 119 {
            net.quiesce();
            net.assert_converged();
        }
    }
    net.quiesce();
    net.assert_converged();

    for (i, d) in net.devs.iter().enumerate() {
        if d.replica.is_forked() {
            assert!(
                d.rewound,
                "{}: device {i} was told it forked and its store never went backwards: {:?}; \
                 chain {:?}, recorded {:?}, server {:?}",
                net.label,
                d.events.iter().rfind(|e| matches!(e, Event::Forked { .. })),
                d.replica.chain,
                d.storage
                    .chain_ends()
                    .iter()
                    .map(|e| e.0)
                    .collect::<Vec<_>>(),
                net.server.store.sv.get(&d.peer).map(|e| e.0),
            );
        }
        if !faults.server_rewind && !faults.store_rewind {
            assert!(
                net.errors(i).is_empty(),
                "{}: device {i} reported {:?}",
                net.label,
                net.errors(i)
            );
        }
    }
}

const NO_FAULTS: Faults = Faults {
    server_rewind: false,
    store_rewind: false,
    deferred: false,
};

#[test]
fn simulation_lost_frames_restarts_and_rollups() {
    for seed in 0..60 {
        simulate(seed, NO_FAULTS, 400);
    }
}

#[test]
fn simulation_stores_that_reach_disc_late() {
    for seed in 0..60 {
        simulate(
            seed,
            Faults {
                deferred: true,
                ..NO_FAULTS
            },
            400,
        );
    }
}

#[test]
fn simulation_server_rewinds() {
    for seed in 0..60 {
        simulate(
            seed,
            Faults {
                server_rewind: true,
                ..NO_FAULTS
            },
            400,
        );
    }
}

/// A device's store going backwards together with a server rewind is
/// not run: the model does not check the two together
/// (`spec/tla/NOTES.md`, "Still not checked together"), and the plan
/// does not claim it.
#[test]
fn simulation_device_stores_going_backwards() {
    for seed in 0..60 {
        simulate(
            seed,
            Faults {
                store_rewind: true,
                ..NO_FAULTS
            },
            400,
        );
    }
}
