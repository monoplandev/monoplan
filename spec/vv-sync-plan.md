# VV-native sync

Status: Phases 1 to 3 (wire and server, core, hosts) built 2026-12-08;
the web status UI is not browser-checked and the Apple apps are not
compiled against the new bindings. Phases 4 (specs) and 5 (cutover)
remain. Decided 2026-12-07. Phase 0 (the model) done
the same day: `spec/tla/` `VVSync.tla`, `VVRollup.tla`, `VVRewind.tla`, and on
2026-12-08 `VVFork.tla` (the fork check), run log in
`spec/tla/NOTES.md`. Replaces the server `seq`
coordinate with Loro version vectors on the wire and in the server's
store. The push / pull / broadcast core is the checked model in
`spec/tla/VVSync.tla`; everything else here is to be modelled before it
is built (Phase 0).

Decisions taken (2026-12-07):

- The server reads a plaintext header on every blob. It still never
  reads a blob.
- No per-device acks and no horizon. Compaction is by rollup coverage
  only. History trimming (Loro shallow snapshots) is out of scope and will be
  redesigned later; `trim-minimal.md` and `trim-plan.md` lean on the
  horizon and are stale once this lands.
- Model first.
- A device whose own store went backwards is detected, stopped and told
  (2026-12-08, "Fork check"). No automatic repair.
- Hard cutover: export, reset the server database, import. No migration
  of server rows, no protocol version bump.

## Vocabulary

- **vv**: a version vector, `peer -> counter`. "Holds ops `1..counter`
  of that peer." A missing peer is 0.
- **span**: `{ peer, start, end }`, the ops `start+1..end` of one peer.
- **header**: the plaintext description of a stored blob. An update's
  header is a list of spans. A rollup's header is the vv it ends at
  and, unless it is the head, the vv it starts from.
- **sv**: the server's vv for a doc: everything it holds, in update rows
  or under the rollups.
- **doc vv**: what a device's Loro doc holds. The pull cursor.
- **chain value**: a 16-byte value a device keeps over its own ops,
  one per saved batch, each a keyed hash of the one before plus the
  batch. The value at op n stands for the peer's whole run 1..n. See
  "Fork check".
- **known**: what a device believes the server holds
  (`server_known_vv`, as today). The push base. Always a lower bound on
  `sv`.

### Blobs, and what is done to them

Two Loro encodings, and every stored blob is one or the other:

- **snapshot** (Loro `ExportMode::Snapshot`): state plus the whole op
  history. Loads on its own into an empty doc. Used for the **head**
  (the server's first rollup) and for a device's **local snapshot**.
  Nothing else in this plan is called a snapshot.
- **updates** (Loro `ExportMode::Updates` / `UpdatesInRange`): ops
  only, no state. Imports only into a doc that already holds what those
  ops were built on. Used for a **push** (one update row), a local WAL
  row, and every rollup after the head.

What the server stores for a doc:

- **update row**: one push, as uploaded.
- **rollup**: one blob holding every op between two vvs, exported by a
  device on the server's request. It stands in for the update rows it
  covers. A doc's rollups are an ordered list, each starting at the vv
  where the one before ends. (Not "chain": that word is the fork
  check's.)
- **head**: the first rollup. It starts from nothing, so it is exported
  as a Loro snapshot and loads on its own. Every later rollup is an
  updates blob and loads only on top of the ones before it. These were
  the "full snapshot" and the "delta snapshot".

The operations, by who does them and whether anything is lost:

| Name | Who | What | Loses |
|---|---|---|---|
| **rollup** | a device | merges a vv range of ops into one blob and uploads it | nothing |
| **compaction** | the server | deletes the update rows a new rollup covers | nothing (the ops are in the rollup) |
| **re-head** (not decided) | a device, then the server | a new head at the server's vv replaces every rollup before it | nothing |
| **trim** (not in this build) | a device, then the server | a Loro *shallow* snapshot becomes the head: state plus history from a chosen point on | the ops before that point, for everyone |

The server never merges or rewrites a blob, it cannot read one.
"Compaction" here means only its delete. Merging is always a device's
work (rollup, re-head). Trim is the one lossy step and the only one
that can strand a device holding older ops.

## Protocol

### Push

The device exports every op it holds that `known` does not cover
(`Updates(known)`, as today) and sends it with the spans it contains.
One push in flight per doc.

The server keeps, per peer, the count of ops it holds and the chain
value at that count. A span says where it starts and ends and gives the
chain value at each end. Under the doc's write lock, **every span must
extend exactly from where the server stands on that peer**: `start`
equals the server's count and `from_chain` equals its chain value (a
peer the server has never seen stands at 0 with an empty value). Then
the server stores the row, sets each peer's count and chain value to the
span's `end` and `to_chain`, acks, and broadcasts. Anything else is
refused whole with `PushRejected { sv }` and nothing is stored; the
device pulls and tries again.

All spans are checked before any is stored, so a push lands whole or
not at all. On ack the device merges the pushed spans into `known`.
There is no push id and no durable in-flight record. A retry after a
lost ack no longer extends from where the server stands, so it is
refused, the device pulls, the reply's `sv` shows the ops arrived, and
there is nothing left to send.

Spans are not restricted to the pushing device's own peer. In a star
every unsent op is the device's own, so today each push has one span;
the general form is what lets a device re-upload another device's ops
after a server rewind, which is the only time it holds any the server
lacks. For
a span of another peer the device gives the chain values it recorded
from the server's own headers, so it can only upload such ops up to a
point where it holds one.

### Pull

The device sends its doc vv. The server replies, in this order:

1. the rollups whose vv is not contained in the device's vv, in order
   (always the newest ones: a suffix of the list);
2. the update rows with any span ending past the device's vv, in
   arrival order;
3. `sv`, on the final frame.

Arrival order is a causal order (the server only ever stores a push
whose dependencies it already holds), so imports do not pend. The device
merges each header into `known` as it imports, and takes the reply's
`sv` as `known` when the pull completes. Takes, not merges: after a
server rewind a merged `known` keeps claiming ops the server lost
(`VVRewind.tla`).

On the final frame the device also runs the fork check on its own
peer's entry ("Fork check").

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

### Fork check

The hazard: a device's local store goes backwards after a push (power
loss under sqlite `synchronous=NORMAL`, a restored backup, a browser
dropping IndexedDB writes, a cloned profile running twice). The device
then mints op ids its peer already used, for different ops. Counters
cannot tell that from a retry. The durable-push rule ("Device store")
removes one cause only.

The check (`VVFork.tla`):

- **The chain.** Each time a device saves a batch of its own ops it
  advances a chain: `next = H(key, prev, batch bytes)`, truncated to 16
  bytes, `key` derived from the doc's DEK so the server cannot test
  guesses at content. The head value is stored in the same write as the
  batch, so the two roll back together, and so is a record `(end,
  chain value)` for that batch end; those records are kept, not pruned
  (24 bytes a batch). A push ends at a batch end, and the server may
  stand at any push end the device ever made: the one before last after
  a lost ack, any old one after a rewind (`VVRewindChain.tla`). (As
  built, 2026-12-08. The plan had the record written at push time; a
  store that is durable late could then lose the record and keep the
  batch, which reads as a fork that is not one.) Values are never recomputed from Loro's encoding.
- **Client, when a pull completes.** The reply gives the server's count
  `n` and chain value for the device's own peer; the device holds `m`
  ops of its own.
  - `n <= m` and the device's recorded value at `n` equals the
    server's: fine.
  - `n <= m` and it differs, or the device has no record at `n`:
    forked.
  - `n > m`: the device lost ops. If it has made none of its own since
    (`known` for its peer equals `m`), it takes them back from the
    reply and adopts the server's value at `n`. Otherwise forked. This
    is conservative: the ops it made may be the very ones the server
    holds, and it cannot tell.
- **Server, on push.** The exact-extension rule under "Push". It is an
  equality test on an opaque value. In the model the client check alone
  is enough; the server's is there for what the model leaves out (two
  live copies of one device, client bugs).

A forked device stops syncing that doc (replica state `Forked`, an
`Event::Forked`), keeps its local copy untouched, and every client says
so: this device's copy of the workspace can no longer sync; export it,
or reset it from the server. Reset is the existing wipe (sign out and
in, `db clear`), which mints a new peer. Nothing is repaired or
re-applied automatically.

The server's copy wins only in this sense: it is the one other devices
already hold. It is not otherwise authoritative: after a server rewind
it is the devices that restore the server (`VVRewind.tla`).

### Rollups and compaction

- The list: the head, then rollups, each linked to the one before by
  vv (`from_vv` equals the previous rollup's `vv`).
- Trigger: the count of update rows exceeds the threshold (500, as
  today) and a connection has the doc open.
- Request: `RollupRequest { base_vv, up_to_vv }`, where `up_to_vv` is
  the server's `sv` at that moment. **The server names the cut, not the
  producer.** `known` alone is not a safe cut: after a lost ack and a
  broadcast it can name an op without that op's dependencies. `sv` is
  closed under dependencies by construction.
- The producer answers only if its doc holds all of `up_to_vv`, and
  exports exactly at it (the head: a snapshot of `fork_at`; any other:
  the id spans between `base_vv` and `up_to_vv`). Otherwise it declines and the lease moves
  on, as today.
- Acceptance: `from_vv` matches the latest rollup, `vv` equals the
  requested `up_to_vv`, and the request is the current lease.
- Compaction: in the same transaction, delete every update row whose
  spans all sit under the new rollup's vv. Rollups are never deleted.

Consequence of dropping the horizon: a device behind the newest
rollup downloads it whole, and a device behind the head's vv
downloads the head. The second happens once per doc per device (the
head is written once), and import is idempotent.

### Wire (edit in place)

| Frame | Dir | Shape |
|---|---|---|
| `PushUpdates` | c→s | `{ doc_id, spans: [Span], blob }`, `Span = { peer, start, end, from_chain, to_chain }` |
| `PushAck` | s→c | `{ doc_id, spans: [Span] }` |
| `PushRejected` | s→c | `{ doc_id, sv: Sv }` |
| `Pull` | c→s | `{ doc_id, vv: Vv }` |
| `UpdatesBatch` | s→c | `{ doc_id, rows: [Row], complete, sv: Option<Sv> }` (`sv` on the last frame) |
| `UpdatesBroadcast` | s→c | `{ doc_id, rows: [Row] }` |
| `RollupRequest` | s→c | `{ doc_id, base_vv: Option<Vv>, up_to_vv: Vv }` |
| `PushRollup` | c→s | `{ doc_id, from_vv: Option<Vv>, vv: Vv, blob }` |

`Row = { header: Update { spans } | Rollup { from_vv, vv }, blob }`.
`Vv = [(peer: u64, counter: i32)]`; `Sv` is the same with each peer's
chain value, `[(peer, counter, chain: [u8; 16])]`. Removed: `Ack`, `UpdatesAck`,
`PullUpdates`, `PullSnapshot`, `Snapshot`, `SnapshotRequired`,
`PushBlob`, `StoredBlob.seq`, `SnapshotBase`. Renamed:
`SnapshotRequest` and `PushSnapshot`, to the two rollup frames above. `OpenDoc`, `DocOpened`
(the reserved `epoch` stays), `DocRejected`, `DocClosed`, `Presence`,
`MembershipsChanged` are untouched.

### Server store

```sql
doc_peers (doc_id, peer, counter, chain,  -- where the server stands on each peer: the latest only, not a log
           PRIMARY KEY (doc_id, peer))    -- written in the push transaction; `sv` is the counters
updates   (id INTEGER PK AUTOINCREMENT,   -- arrival order; private, never on the wire
           doc_id, spans BLOB, device_id, payload, payload_nonce, created_at)
rollups   (id INTEGER PK AUTOINCREMENT, doc_id, from_vv BLOB NULL, vv BLOB,
           payload, payload_nonce, created_at)
```

Gone: `doc_sequences.next_seq`, `device_doc_frontiers`,
`updates.seq` / `push_id` and its index, `snapshots.up_to_seq` /
`from_seq` / `compaction_floor_seq` / sealed `up_to_vv` (the
`snapshots` table is renamed `rollups`).

No per-peer index. Compaction keeps a doc's update rows to about the
rollup threshold, so a pull reads those headers in arrival order and
filters in memory. `doc_peers` has one row per peer the doc has ever
seen (one per device per local copy, `peer-id-plan.md`).

### Device store

Stays: local snapshot, WAL, `server_known_vv`, `peer_id`. New: the
chain head (with the doc's row), a table of `(batch end, chain value)`
for the device's own peer, and the chain value last seen from the
server for every other peer. Goes:
`last_acked_server_seq`, the in-flight push record, `server_seq` on
remote WAL rows, the durable-ack plumbing (`notify_oplog_durable`).

`known` no longer needs to be persisted atomically with anything: an
older `known` is still a lower bound, and costs one refused push and a
pull. The
pull cursor is the doc itself, so whatever was not durable at a crash is
simply pulled again.

New rule: **a push carries only ops already durable locally** (export
up to `last_persisted_vv`, not the live oplog). This closes the web gap
recorded in `peer-id-plan.md`, where the server could hold ops the local
copy lost.

## What the server learns

Per doc: each Loro peer id (random, per device per local copy), how
many ops each push and rollup holds, and each peer's chain value (a
keyed hash; it reveals nothing without the DEK). It already sees the device, the
timing and blob sizes. To be recorded in `encryption.md`.

A header is asserted by the client and the server cannot check it. A
receiver compares each header to the range Loro decodes from the blob
and reports a mismatch as an error.

## Peer to peer

Not part of this work, and not a goal of it. Devices handing ops to
each other directly is a distant ambition at most, and would be its own
project. Version vectors do not rule it out (a vv means the same thing
to every holder, where a seq only meant something to the server), but
the fork check does not carry over: it relies on the server as the one
witness of which version of a peer's ops got out first, and between two
devices there is no such witness, so an innocent device can end up
holding the losing version of someone else's ops. Nothing below should
be designed, modelled or built with it in mind. The model's `Gossip`
action stays as a record of why a push uploads everything the server
lacks; the reason that matters in this build is recovery after a server
rewind.

## Phases

**0. Model** (`spec/tla/`). Done 2026-12-07, d on 2026-12-08. Every module has mutation
runs recorded in `NOTES.md`: a property counts once a broken copy has
been seen to fail it.

- a. General push and direct hand-off, in `VVSync.tla`. Exhaustive at
  3 devices x 1 op and 2 x 3; 3 x 2 no longer finishes and is sampled.
- b. Rollups and compaction, `VVRollup.tla`. Confirmed: a cut at the
  producer's `known` yields a rollup nobody can load.
- c. Forgetting and server rewind, `VVRewind.tla`. Confirmed: merging
  on pull, or pushing before pulling, breaks after a rewind.

- d. A device's store going backwards, `VVFork.tla`. Confirmed: with
  the client check, nothing is ever laid over a different run of a
  peer's ops, a device that only lost ops heals, and nobody is stopped
  without a real rollback; without it, or healing a device that has
  edited since, the fork lands.

- e. Server rewind under the exact-extension rule,
  `VVRewindChain.tla`. Confirmed: every device can still state the
  chain values its push needs, nobody is told they forked, and what the
  server lost comes back. A device that keeps only its latest chain
  value is wrongly cooked after one lost ack, with no rewind at all.

Not modelled: a device's store going backwards together with a server
rewind or with compaction; two live copies of one device; trim.

**1. Protocol and server.** `crates/protocol`, `server/migrations/001_init.sql`,
`server/src/sync/{queries,ws,snapshot,sessions}.rs` (`snapshot.rs`
becomes `rollup.rs`, and the config key `rollup_threshold_blobs`; `doc_peers`, the
exact-extension rule), devices API (the per-device frontier field
goes), `server/tests/sync.rs`.

Built 2026-12-08. As built, where the text above leaves room:

- The empty chain value is 16 zero bytes (`Chain::EMPTY`).
- A push with no spans, a peer named twice, or a span that does not
  run forwards is refused with `PushRejected` like any other.
- The rollup trigger is evaluated for the connection that has just had
  a push acked or a pull completed, the request going out after that
  reply. At the threshold counts as due (`>=`, as the code did before).
  A device that declines sends nothing; the request times out (5
  minutes) or is freed when its connection drops. Any `PushRollup` from
  the holder spends the request, taken or not.
- `insert_rollup` checks, under the write, the link to the latest
  rollup and that the rollup's vv is within `sv` and reaches past
  `from_vv`. Compaction is in that transaction.
- A pull plans what to send in one read (row ids, headers and `sv`),
  then fetches payloads a frame at a time: a rollup alone in its frame,
  update rows up to 500 or 256 KiB. If a rollup lands in between and
  takes planned rows, the pull plans again and skips what it has sent.
  That loop is not covered by a socket-level test (the store contract
  under it is).
- `epoch` moved to `docs.epoch` (`doc_sequences` is gone); still
  reserved, always 0.
- There was no per-device frontier field on the devices API to remove.
- `server/tests/sync.rs` was checked the model's way: six broken copies
  of the server (chain value ignored on push; compaction by span start;
  pull without rollups; pull needing all of a row's spans past the vv;
  any cut taken from the lease holder; a stale release freeing the
  current lease), each failed by at least one test.

**2. Core.** `core/src/sync.rs` (states: Disconnected, Opening,
Pulling, Idle, Pushing, PushingDirty), `core/src/storage.rs` trait and
`MemStorage`, header check on import, durable-push export in
`core/src/doc.rs`, the chain (keyed hash in `core/src/crypto`, listed in
`crypto.md`), the fork check and the `Forked` state. The replica tests are mostly rewritten. Add a
randomised simulation test: several real replicas and an in-memory
server, random edits / drops / lost acks / reconnects, asserting the
model's invariants (the model checks the design, this checks the code
and real Loro against it).

Built 2026-12-08. As built, where the text above leaves room:

- The chain: HMAC-SHA256 under an HKDF subkey of the DEK
  (`monoplan/chain/v1`), over the previous value, the batch's end count
  and the sealed batch (nonce and ciphertext), cut to 16 bytes
  (`core/src/crypto/chain.rs`, `crypto.md` section 9).
- The store trait: `append_local_wal` takes the new chain head and
  writes row, head and record at once; `chain_at(end)`; `adopt_chain`;
  `write_sync_state` (the device's `known` and the per-peer values
  seen from the server, two msgpack `Sv`s, not atomic with anything);
  `local_wal_durable_on_return` and `Replica::notify_wal_durable` for a
  store that reaches disc late. A new doc's baseline snapshot
  (`seed_snapshot`) is its first batch and starts the chain, so the doc
  must be made under the peer stored for it.
- A pull's rows are held until its last frame, so the fork verdict
  comes before any import (importing the server's run over a different
  one of the same peer fails in Loro, `UsedOpID`). A device with no ops
  of its own imports as rows arrive. Broadcasts during a pull join the
  held rows.
- A broadcast that names ops of this device's own peer which it does
  not hold, or holds under a different chain value, is not imported:
  the device pulls before it pushes anything more, and the pull
  decides.
- Other peers' ops are pushed only up to a count for which the device
  has seen the server's chain value. Holding more than that, it pushes
  nothing and says so once (`Event::Error`).
- `Event::PulledInitial` fires after every completed pull,
  `Event::Received` after a broadcast is applied (`FrontierAdvanced` is
  gone), `Event::Forked` once; `Replica::is_settled` is idle or forked.
- Rollup rows are not written to the WAL; a pull that brought one ends
  with a local snapshot.
- The capture cursor: imported ops of other peers count as saved, the
  device's own only up to what the row declared and the doc holds. An
  import that is still waiting on a dependency moves nothing.
- `core/src/sync/tests.rs`: a model server (exact extension, rollups
  with a lease, compaction, an oracle that opens every blob against
  its header), scripted tests, and four simulations (lost frames,
  restarts and rollups; stores that reach disc late; server rewinds;
  device stores going backwards), 60 seeds of 400 steps each, three
  devices. Sixteen broken copies of the replica, doc and store were each
  failed by at least one test (pull merging `sv`; no fork check when
  the server is behind; taking ops back after writing; pushing from
  the saved chain, not the durable one; pushing own ops only; a rollup
  head of the doc as it stands; a rollup without holding the cut;
  headers unchecked; only the latest chain value kept; rows imported
  before the verdict; the capture cursor past pending imports; no pull
  forced by a broadcast of lost own ops, or of a different run; the
  chain ignoring the batch; a push during a pull; a seeded snapshot
  with no chain). One break was not failed and is left: dropping the
  capture that precedes an import, which the chain check on broadcasts
  now covers.
- Not handled, and outside the model: a device's store and the server
  both going backwards. The simulations do not combine them. One case
  is known: a third device left holding ops of a peer whose device and
  server copies are both gone has no chain value to push them under
  (the "says so once" above), and stays pending.

**3. Hosts.** `crates/storage-sqlite`, `cli/src/{sync,storage,daemon}.rs`
and `commands/status.rs`, `core/web` bindings, `js/core` (IndexedDB
schema bump, bridge), `js/web` status strings, `core/ffi`. The forked
message on every client (CLI status, web, iOS, macOS; the Apple strings
catalogs need it in both languages).

Built 2026-12-08. As built:

- sqlite: `docs` gains `peer_chains`, `chain_end`, `chain`; a
  `chain_ends` table; `in_flight_push`, `last_acked_server_seq` and
  `wal.server_seq` are gone (`001_init.sql`, edited in place).
- CLI: `SyncStatus.forked` (doc ids) on the socket, one notice line
  wherever the offline notice prints, `DaemonStatus.forked` and
  `remote_applied`; a forked doc is not pending and does not stamp
  `last_sync_at`. `status` no longer prints a seq.
- FFI: `SyncState.forked`. macOS and iOS show the message in the sync
  line ("This device's copy can no longer sync. Export it, or reset it
  from the server."), in both catalogs; compiled against nothing yet:
  the Swift bindings are generated by `build:apple`, not run here.

- Web: IndexedDB `monoplan-web` version 12. `docs` rows carry
  `serverKnownVv`, `peerChains`, `chainEnd`, `chain`; a `chain` store
  keyed `[docId, end]`; `inflight` and `ops.serverSeq` are gone. The
  upgrade drops the doc stores (a signed-in browser pulls again; an
  anonymous session starts over with a fresh doc). A local batch, the
  head and its record are one transaction; the store reports each
  batch durable when its transaction has committed
  (`setOnLocalWalDurable` to `Replica.notifyWalDurable`), and after a
  failed write reports nothing more for the session. The web writes no
  baseline snapshot, so a new doc's chain starts with its first
  capture. Status `forked` ("Can't sync") outranks offline in the nav,
  with the notice in the status popover; typechecked and unit-tested,
  not looked at in a browser. `openNewDoc` now replays a local copy if
  one exists.
- Open: a tab without the single-tab lock writes under a random peer
  and keeps its chain in memory (`IdbStorage.detachChain`), but its
  batches go to the shared WAL. If it closes with ops unsent, the next
  session holds ops of a peer it has no chain value for and pushes
  nothing (the stuck case under Phase 2). Reachable only where
  `navigator.locks` is missing or the tab gate is bypassed. To decide:
  such a tab keeps nothing on disc, or is read-only.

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
- Repairing a forked device: finding which of its edits never reached
  the server and re-applying them as new ops. The device is stopped and
  told; the user exports or resets. The item-level diff and replay this
  needs is the same machinery the trim plan wanted for stranded changes.
