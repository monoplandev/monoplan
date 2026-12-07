# VV-native sync

Status: plan, not built. Decided 2026-12-07. Phase 0 (the model) done
the same day: `spec/tla/` `VVSync.tla`, `VVSnap.tla`, `VVRewind.tla`,
run log in `spec/tla/NOTES.md`. Replaces the server `seq`
coordinate with Loro version vectors on the wire and in the server's
store. The push / pull / broadcast core is the checked model in
`spec/tla/VVSync.tla`; everything else here is to be modelled before it
is built (Phase 0).

Decisions taken (2026-12-07):

- The server reads a plaintext header on every blob. It still never
  reads a blob.
- No per-device acks and no horizon. Compaction is by snapshot coverage
  only. History trimming (shallow snapshots) is out of scope and will be
  redesigned later; `trim-minimal.md` and `trim-plan.md` lean on the
  horizon and are stale once this lands.
- Model first.
- Hard cutover: export, reset the server database, import. No migration
  of server rows, no protocol version bump.

## Vocabulary

- **vv**: a version vector, `peer -> counter`. "Holds ops `1..counter`
  of that peer." A missing peer is 0.
- **span**: `{ peer, start, end }`, the ops `start+1..end` of one peer.
- **header**: the plaintext description of a stored blob. An update's
  header is a list of spans. A snapshot's header is a vv (and, for a
  delta, the vv it starts from).
- **sv**: the server's vv for a doc: everything it holds, in update rows
  or under the snapshot chain.
- **doc vv**: what a device's Loro doc holds. The pull cursor.
- **known**: what a device believes the server holds
  (`server_known_vv`, as today). The push base. Always a lower bound on
  `sv`.

## Protocol

### Push

The device exports every op it holds that `known` does not cover
(`Updates(known)`, as today) and sends it with the spans it contains.
One push in flight per doc.

The server, per span, under the doc's write lock:

- `start > sv[peer]`: a gap. Refuse the whole push with `PushRejected
  { sv }`; nothing is stored. The device takes `sv` as its new `known`
  and pushes again.
- every span has `end <= sv[peer]`: a duplicate. Store nothing, ack.
- otherwise: store the row, advance `sv`, ack, broadcast.

All spans of a push are checked before any is stored, so a push lands
whole or not at all. On ack the device merges the pushed spans into
`known`. There is no push id and no durable in-flight record: a retry
after a lost ack is a duplicate by its header, and the next pull's `sv`
repairs `known` anyway.

Spans are not restricted to the pushing device's own peer. In a star
every unsent op is the device's own, so today each push has one span;
the general form is what lets a device upload ops it received some
other way (see "Peer to peer") and re-upload after a server rewind.

### Pull

The device sends its doc vv. The server replies, in this order:

1. the snapshot chain rows whose vv is not contained in the device's vv
   (always a suffix of the chain);
2. the update rows with any span ending past the device's vv, in
   arrival order;
3. `sv`, on the final frame.

Arrival order is a causal order (the server only ever stores a push
whose dependencies it already holds), so imports do not pend. The device
merges each header into `known` as it imports, and takes the reply's
`sv` as `known` when the pull completes. Takes, not merges: after a
server rewind a merged `known` keeps claiming ops the server lost
(`VVRewind.tla`).

**A device always pulls before its first push on a new socket.** The
server's gap check cannot stand in for this: it looks at the spans a
push holds, and says nothing about the ops the device left out because
it wrongly believes the server has them. A rewind drops every socket,
so pull-first is what corrects `known` in time.

There is no separate bootstrap. A fresh device is a pull with an empty
vv. `SnapshotRequired`, `PullSnapshot`, `Snapshot` and the
`Bootstrapping` state go.

### Broadcast

Unchanged in shape: stored rows fan out post-commit to the doc's other
connections. The device imports what it can; the header proves the
server holds those ops whether or not the import applied, so `known`
advances either way.

### Snapshots and compaction

- Chain: one full head, then deltas, each linked to the previous row by
  vv (`from_vv` equals the previous row's `vv`).
- Trigger: the count of update rows exceeds the threshold (500, as
  today) and a connection has the doc open.
- Request: `SnapshotRequest { base_vv, up_to_vv }`, where `up_to_vv` is
  the server's `sv` at that moment. **The server names the cut, not the
  producer.** `known` alone is not a safe cut: after a lost ack and a
  broadcast it can name an op without that op's dependencies. `sv` is
  closed under dependencies by construction.
- The producer answers only if its doc holds all of `up_to_vv`, and
  exports exactly at it (full: `fork_at`; delta: the id spans between
  `base_vv` and `up_to_vv`). Otherwise it declines and the lease moves
  on, as today.
- Acceptance: `from_vv` matches the latest chain row, `vv` equals the
  requested `up_to_vv`, and the request is the current lease.
- Compaction: in the same transaction, delete every update row whose
  spans all sit under the new row's vv. Chain rows are never deleted.

Consequence of dropping the horizon: a device behind the newest chain
row downloads that delta whole, and a device behind the head's vv
downloads the full head. The second happens once per doc per device (the
head is written once), and import is idempotent.

### Wire (edit in place)

| Frame | Dir | Shape |
|---|---|---|
| `PushUpdates` | c→s | `{ doc_id, spans: [Span], blob }` |
| `PushAck` | s→c | `{ doc_id, spans: [Span] }` |
| `PushRejected` | s→c | `{ doc_id, sv: Vv }` |
| `Pull` | c→s | `{ doc_id, vv: Vv }` |
| `UpdatesBatch` | s→c | `{ doc_id, rows: [Row], complete, sv: Option<Vv> }` (`sv` on the last frame) |
| `UpdatesBroadcast` | s→c | `{ doc_id, rows: [Row] }` |
| `SnapshotRequest` | s→c | `{ doc_id, base_vv: Option<Vv>, up_to_vv: Vv }` |
| `PushSnapshot` | c→s | `{ doc_id, from_vv: Option<Vv>, vv: Vv, blob }` |

`Row = { header: Update { spans } | Snapshot { from_vv, vv }, blob }`.
`Vv = [(peer: u64, counter: i32)]`. Removed: `Ack`, `UpdatesAck`,
`PullUpdates`, `PullSnapshot`, `Snapshot`, `SnapshotRequired`,
`PushBlob`, `StoredBlob.seq`, `SnapshotBase`. `OpenDoc`, `DocOpened`
(the reserved `epoch` stays), `DocRejected`, `DocClosed`, `Presence`,
`MembershipsChanged` are untouched.

### Server store

```sql
doc_state (doc_id PK, sv BLOB)            -- encoded vv, rewritten in the push / snapshot transaction
updates   (id INTEGER PK AUTOINCREMENT,   -- arrival order; private, never on the wire
           doc_id, spans BLOB, device_id, payload, payload_nonce, created_at)
snapshots (id INTEGER PK AUTOINCREMENT, doc_id, from_vv BLOB NULL, vv BLOB,
           payload, payload_nonce, created_at)
```

Gone: `doc_sequences.next_seq`, `device_doc_frontiers`,
`updates.seq` / `push_id` and its index, `snapshots.up_to_seq` /
`from_seq` / `compaction_floor_seq` / sealed `up_to_vv`.

No per-peer index. Compaction keeps a doc's update rows to about the
snapshot threshold, so a pull reads those headers in arrival order and
filters in memory. `sv` has one entry per peer the doc has ever seen
(one per device per local copy, `peer-id-plan.md`), about 12 bytes each.

### Device store

Stays: local snapshot, WAL, `server_known_vv`, `peer_id`. Goes:
`last_acked_server_seq`, the in-flight push record, `server_seq` on
remote WAL rows, the durable-ack plumbing (`notify_oplog_durable`).

`known` no longer needs to be persisted atomically with anything: an
older `known` is still a lower bound, and costs one duplicate push. The
pull cursor is the doc itself, so whatever was not durable at a crash is
simply pulled again.

New rule: **a push carries only ops already durable locally** (export
up to `last_persisted_vv`, not the live oplog). This closes the web gap
recorded in `peer-id-plan.md`, where the server could hold ops the local
copy lost.

## What the server learns

Per doc: each Loro peer id (random, per device per local copy) and how
many ops each push and snapshot holds. It already sees the device, the
timing and blob sizes. To be recorded in `encryption.md`.

A header is asserted by the client and the server cannot check it. A
receiver compares each header to the range Loro decodes from the blob
and reports a mismatch as an error.

## Peer to peer

Not built, and nothing here adds a device-to-device transport. What this
design keeps open:

- A vv means the same thing to every party, so the pull negotiation
  ("here is my vv, send what I lack") works between any two holders of
  the doc. A seq only meant something to the server.
- A device that received another device's ops directly can upload them:
  spans are not tied to the pusher's peer, and a push is atomic, so the
  server still never holds an op without its dependencies.
- Two devices uploading the same ops is a duplicate by header.

## Phases

**0. Model** (`spec/tla/`). Done 2026-12-07. Every module has mutation
runs recorded in `NOTES.md`: a property counts once a broken copy has
been seen to fail it.

- a. General push and direct hand-off, in `VVSync.tla`. Exhaustive at
  3 devices x 1 op and 2 x 3; 3 x 2 no longer finishes and is sampled.
- b. Snapshots and compaction, `VVSnap.tla`. Confirmed: a cut at the
  producer's `known` yields a snapshot nobody can load.
- c. Forgetting and server rewind, `VVRewind.tla`. Confirmed: merging
  on pull, or pushing before pulling, breaks after a rewind.

Not modelled: rewind together with compaction; a device losing ops it
already pushed (excluded by the durable-push rule); trim.

**1. Protocol and server.** `crates/protocol`, `server/migrations/001_init.sql`,
`server/src/sync/{queries,ws,snapshot,sessions}.rs`, devices API (the
per-device frontier field goes), `server/tests/sync.rs`.

**2. Core.** `core/src/sync.rs` (states: Disconnected, Opening,
Pulling, Idle, Pushing, PushingDirty), `core/src/storage.rs` trait and
`MemStorage`, header check on import, durable-push export in
`core/src/doc.rs`. The replica tests are mostly rewritten. Add a
randomised simulation test: several real replicas and an in-memory
server, random edits / drops / lost acks / reconnects, asserting the
model's invariants (the model checks the design, this checks the code
and real Loro against it).

**3. Hosts.** `crates/storage-sqlite`, `cli/src/{sync,storage,daemon}.rs`
and `commands/status.rs`, `core/web` bindings, `js/core` (IndexedDB
schema bump, bridge), `js/web` status strings, `core/ffi`.

**4. Specs.** Rewrite `sync-protocol.md`, `storage.md`,
`local-storage.md`; mark `vv-wal-separation.md` superseded where it
names seqs; flag the trim specs stale; note in `encryption.md`; fold
this plan into them and delete it.

**5. Cutover.** Export, reset the production database, deploy, import.
Every device signs out and in (local schema edited in place).

Phases 1 to 3 land together: the wire breaks at 1.

## Not in this build

- History trimming and any horizon.
- A device-to-device transport.
- **Open, decide before Phase 1 (it may add a header field):** a device
  whose local store goes backwards after a push (power loss under
  sqlite `synchronous=NORMAL`, a restored backup, a browser dropping
  IndexedDB writes). The durable-push rule removes one cause only
  (sending before the local write landed); it does nothing for a store
  that loses a write it had. Such a device mints op ids its peer already
  used on the server. Two cases:
  - it pulls before editing: the reply holds its own lost ops (the
    server is ahead of it on its own peer) and it heals;
  - it edits first: its push is a duplicate by header, the server acks
    and stores nothing, and the device and the server now hold different
    ops under the same ids. Nothing detects this. Later ops built on the
    device's version are stored and reach other devices.
  The seq engine has the same hazard (`peer-id-plan.md` rule 2); this
  design does not add it and does not yet remove it. Not modelled:
  `VVRewind.tla` assumes `doc` never shrinks.
