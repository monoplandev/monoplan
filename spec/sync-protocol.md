# Sync Protocol

WebSocket per device. Frames are binary, MessagePack-encoded (`rmp-serde`). Each frame is a tagged enum (serde-internal-tag style) so the discriminator is part of the encoded value.

## Vocabulary

**Status:** Implemented (2026-12-08). Sync is by Loro version vector. There is no server sequence number, no per-device ack and no compaction horizon; all three went with the cutover (decided 2026-12-07). The design was model-checked before it was built (§Verification).

- **vv**: a version vector, `peer -> counter`. "Holds ops `1..counter` of that peer." A missing peer is 0.
- **span**: `{ peer, start, end }`, the ops `start+1..end` of one peer.
- **header**: the plaintext description of a stored blob. An update's header is a list of spans. A rollup's header is the vv it ends at and, unless it is the head, the vv it starts from. The server reads headers. It still never reads a blob.
- **sv**: the server's vv for a doc: everything it holds, in update rows or under the rollups.
- **doc vv**: what a device's Loro doc holds. The pull cursor.
- **chain value**: a 16-byte value a device keeps over its own ops, one per saved batch, each a keyed hash of the one before plus the batch. The value at op n stands for the peer's whole run 1..n. See §Fork check.
- **known**: what a device believes the server holds (`server_known_vv`). The push base. Always a lower bound on `sv`.

### Blobs, and what is done to them

Two Loro encodings, and every stored blob is one or the other:

- **snapshot** (Loro `ExportMode::Snapshot`): state plus the whole op history. Loads on its own into an empty doc. Used for the **head** (the server's first rollup) and for a device's **local snapshot** (`local-storage.md`). Nothing else in the sync specs is called a snapshot.
- **updates** (Loro `ExportMode::Updates` / `UpdatesInRange`): ops only, no state. Imports only into a doc that already holds what those ops were built on. Used for a **push** (one update row), a local WAL row, and every rollup after the head.

What the server stores for a doc:

- **update row**: one push, as uploaded. One row is one push cycle of one device, not one user action: a user who types 1000 characters and flushes once makes one row.
- **rollup**: one blob holding every op between two vvs, exported by a device on the server's request. It stands in for the update rows it covers. A doc's rollups are an ordered list, each starting at the vv where the one before ends. (Not "chain": that word is the fork check's.)
- **head**: the first rollup. It starts from nothing, so it is exported as a Loro snapshot and loads on its own. Every later rollup is an updates blob and loads only on top of the ones before it.

The operations, by who does them and whether anything is lost:

| Name | Who | What | Loses |
|---|---|---|---|
| **rollup** | a device | merges a vv range of ops into one blob and uploads it | nothing |
| **compaction** | the server | deletes the update rows a new rollup covers | nothing (the ops are in the rollup) |
| **re-head** (not decided, not built) | a device, then the server | a new head at the server's vv replaces every rollup before it | nothing |
| **trim** (not built) | a device, then the server | a Loro *shallow* snapshot becomes the head: state plus history from a chosen point on | the ops before that point, for everyone |

The server never merges or rewrites a blob, it cannot read one. "Compaction" means only its delete. Merging is always a device's work. Trim is the one lossy step and the only one that can strand a device holding older ops; it is not designed (§Not built).

Before 2026-12-08 rollups were called "snapshots" (a "full snapshot" and "delta snapshots"); older documents and git history use that name.

## Version handshake

**Status:** Implemented.

First frame on every WS connection, before any payload exchange:

- Client → Server: `Hello { client: "monoplan-cli", client_version: "0.1.0", supported_protocol_versions: [1] }`
- Server → Client: `HelloAck { server_version: "0.1.0", protocol_version: 1 }` — server picks the highest version it shares with the client. If no overlap → `HelloRejected { reason }` and connection closes.

All subsequent frames are interpreted under the agreed `protocol_version`. Belt-and-braces against breaking changes; MessagePack handles additive evolution within a version on its own. `HelloAck` is connection-scoped: anything about a particular doc arrives on `DocOpened`.

The handshake is the **host's**, not the replica's: a socket serves every doc the device has open, so the host (CLI `sync::Engine`, web `SyncBridge`) sends `Hello` once per socket and reads the reply with core's `hello_frame` / `parse_hello_response`, then brings each doc's `Replica` online. A replica never sees `Hello` / `HelloAck`; its first frame out is `OpenDoc`.

Note: the per-list order-container CRDT schema (`spec/data-model.md` "Schema versioning & compatibility") shipped without a wire bump — the frames are identical and update blobs are opaque to the protocol. The doc layouts are mutually incompatible, but pre-release with a single user the cutover is handled operationally (export JSON → wipe → import), not fenced at the handshake. If a schema break ever needs to coexist with live old clients, bump this version then.

## Doc binding

**Status:** Implemented.

A connection is bound to `(account, device)` at upgrade; docs are bound per frame. After the version handshake the client sends `OpenDoc { doc_id }` for the doc it wants to sync. The server checks the device's account has an active `doc_members` row for the doc (the check lives in one place, `can_open`), subscribes the connection to the doc's broadcasts, and replies `DocOpened { doc_id, epoch }`. `epoch` is the doc's history epoch (`storage.md` §Epochs): reserved for history trimming, which is not built, so it is always 0.

Rules:

- Every payload frame in both directions carries the `doc_id` it is about. Clients stamp their own on the way out and drop any inbound frame for another doc; a host that multiplexes several docs over one socket routes by the field.
- A payload frame for a doc that is not open on the connection is a protocol violation: the server closes the connection. Same for a doc the account may not access.
- `OpenDoc` for a doc the account may not access is answered with `DocRejected { doc_id, reason }` and the connection closes.
- The server subscribes **before** replying `DocOpened`, so once a client sees `DocOpened` there is no window in which a peer's push could slip past unregistered.
- Re-opening an already-open doc is idempotent (another `DocOpened`, no second subscription).
- A connection holds **any number** of open docs (multiplexing, `spec/sharing-plan.md`): one broadcast subscription and one rollup-request slot per open doc, the session loop polling every subscription. Which docs a connection opens is the client's choice; the server never assumes the full membership set is open. A closed broadcast channel on any one open doc (slow consumer) ends the whole session, and the client pulls every doc again on reconnect. On disconnect every open doc's subscription is dropped and any rollup request it held is freed.
- Clients route inbound frames to the right replica by `doc_id` (core's `server_frame_doc_id`); a frame for a doc the client has no replica for is dropped and reported, never applied.
- Membership is checked at `OpenDoc`; a membership removed mid-session is revoked live. `DELETE /api/docs/:doc_id/members/:account_id` drops the removed account's subscriptions on the doc and sends each of its open connections `DocClosed { doc_id, reason }`; the server unbinds the doc from that connection (a rollup request it held is freed) and keeps serving its other docs. A later payload frame naming the closed doc ends the session like any frame for an unopened doc; a reconnect's `OpenDoc` is refused. A member leaving (the same route, naming themself) is the same revocation with reason `left`, sent to the calling device's sessions too. Clients treat `DocClosed` and `DocRejected` alike: stop routing the doc and drop the local copy (`sharing-plan.md` §Member removal). The window between the membership commit and the frame's delivery is the only time a removed member can still push or receive on the doc.
- **Revocation (built 2026-11-11).** The token is checked at upgrade only, so a revoke ends the device's sockets itself: `POST /api/account/logout` and `DELETE /api/devices/:id` close every live connection that authenticated with the revoked device (each tab of a browser shares the cookie and so the device), and `DELETE /api/account` closes every connection of every device of the account. The server sends a WS close with code `4401` (reason `device revoked`) and serves nothing further, including frames that raced the revoke and any `DocClosed` queued for the same connection. No new frame: the client's ordinary reconnect is refused with 401 at upgrade, which is the signal it already handles (web: `probeAuth` → `onAuthFailed`, forgetting keys without wiping; CLI daemon: stays offline in backoff). Connections are registered per device before the handshake and the token is re-checked after registering, so a revoke racing an upgrade is refused rather than missed.

## Presence

**Status:** Implemented (2026-10-28).

The subscriber registry (`sessions.rs`) is also the source of truth for who has a doc open: every subscription carries the connection's account id and email (looked up with the device token at upgrade), and a doc's **present set** is the distinct accounts among its subscribers. One account on several devices or tabs counts once. The server announces the set with `Presence { doc_id, accounts }`, the receiver's own account included, from the registry's own mutations, so it can never disagree with the broadcast fan-out:

- **An account's first open on a doc** (the set grows): every subscriber of the doc, the newcomer included, gets the new set.
- **A further connection of an already-present account** while others are present: only that connection gets the set (the rest already have it).
- **An account's last close on a doc** (the set shrinks — a dropped socket, or live revocation via `DELETE .../members/:account_id`): every remaining subscriber gets the new set, even when that leaves one account alone, so its clients fall back to "only me".
- **One account present**, however many connections: nothing is sent. A connection alone on a doc hears nothing, and "only me" is the client's default.

The frame is a live signal only: not persisted, not acked, not a stored row, and ignored by the sync state machine (the core replica surfaces it as `Event::Presence` in any connected state). Delivery is best-effort on the same per-subscriber channel as broadcasts; a full channel drops the frame rather than the subscriber (the next update broadcast polices slow consumers, and that session's eventual unsubscribe announces the change). Ordering: a `Presence` queued for a connection during its own `OpenDoc` is delivered after `DocOpened`, but it can land before or after the reply to any *later* client frame, so clients must accept it at any point. Clients reset to "only me" for every doc when the socket drops and when a doc is closed or forgotten; a reconnect's `OpenDoc` yields a fresh set if others are present. Emails are already visible to every member via `GET /api/docs/:doc_id/members`, so the frame reveals nothing new; Home is never shared, so it only ever lists its owner and is never announced.

The web client shows the *other* present accounts as avatars beside the workspace name in the sidebar (`nav.tsx`, `Avatar.tsx`), capped at three plus a "+N" disc. The engine loop (`crates/engine/src/host.rs`) keeps the other accounts per doc in `DaemonStatus::present`, cleared when the socket drops, and tells its watchers (`WatchEvent::Presence`); `EngineObserver.presence` carries the sets to the Apple apps, and the Mac shows the same avatars on the sidebar's workspace rows (`PresenceAvatars`, 2027-01-02, not yet run in the app). iOS and the CLI's commands do not show them.

## Client → Server

**Status:** Implemented.

| Type | Body | Purpose |
|---|---|---|
| `OpenDoc` | `{ doc_id: uuid }` | Bind a doc to the connection; see §Doc binding. Must precede any payload frame for that doc. |
| `PushUpdates` | `{ doc_id, spans: [Span], blob: EncryptedBlob }` | Upload every op the device holds that the server is not known to hold, as one Loro updates blob, with the spans it contains. Stored whole or not at all; see §Push. |
| `Pull` | `{ doc_id, vv: Vv }` | "Here is what my doc holds." See §Pull. |
| `PushRollup` | `{ doc_id, from_vv: Option<Vv>, vv: Vv, blob: EncryptedBlob }` | In response to `RollupRequest`: every op between `from_vv` and `vv` in one blob. Both are echoed from the request. No reply. See §Rollups and compaction. |

## Server → Client

**Status:** Implemented.

| Type | Body | Purpose |
|---|---|---|
| `DocOpened` | `{ doc_id, epoch: u64 }` | Response to `OpenDoc`; see §Doc binding. |
| `DocRejected` | `{ doc_id, reason: string }` | Response to an `OpenDoc` the account may not access (or the connection cannot take on). Connection closes after. |
| `DocClosed` | `{ doc_id, reason: string }` | The doc has been unbound from this connection mid-session (membership removed, the member left, or the doc was deleted). Nothing further is served for it; the connection stays up for its other docs. |
| `PushAck` | `{ doc_id, spans: [Span] }` | The push was stored. Echoes its spans. |
| `PushRejected` | `{ doc_id, sv: Sv }` | The push was refused whole and nothing was stored. `sv` is where the server stands. |
| `UpdatesBatch` | `{ doc_id, rows: [Row], complete: bool, sv: Option<Sv> }` | Part of the reply to a `Pull`, in import order; may chunk. `sv` is set on the last frame (`complete`). |
| `UpdatesBroadcast` | `{ doc_id, rows: [Row] }` | Sent when another connection with the doc open stores a push. |
| `RollupRequest` | `{ doc_id, base_vv: Option<Vv>, up_to_vv: Vv }` | The server asks this connection for a rollup ending at `up_to_vv`. `base_vv: None` asks for the head. |
| `Presence` | `{ doc_id, accounts: [PresentAccount] }` | Who has the doc open right now; see §Presence. `PresentAccount = { account_id: uuid, email: string }`. |
| `MembershipsChanged` | none | The account gained a membership (joined through an invite, or created a doc) on some device; see §Membership nudge. The only frame scoped to the account, not a doc. |

Shared types (`crates/protocol/src/sync.rs`):

- `EncryptedBlob = { nonce: bytes, ciphertext: bytes }`.
- `Span = { peer: u64, start: i32, end: i32, from_chain: Chain, to_chain: Chain }`: the ops `start+1..end` of one peer, with the peer's chain value at each end.
- `Chain`: 16 opaque bytes (MessagePack `bin`). The server stores them and compares them for equality, nothing more. The empty value, where a peer the server has never seen stands, is 16 zero bytes (`Chain::EMPTY`).
- `Vv = [(peer: u64, counter: i32)]`. A peer left out is at 0; order carries no meaning.
- `Sv = [(peer, counter, chain)]`: a vv with each peer's chain value at its count.
- `Row = { header, blob }`, `header = Update { spans } | Rollup { from_vv: Option<Vv>, vv }`.

Wire frames are edited in place while pre-release: the move to version vectors shipped without a protocol version bump (a hard cutover: export, reset the server database, import).

## Push

**Status:** Implemented.

The device exports every op it holds that `known` does not cover and sends it with the spans it contains. One push in flight per doc, and never before the first pull on a socket has completed (§Pull).

The server keeps, per peer, the count of ops it holds and the chain value at that count (`doc_peers`, `storage.md`). A span says where it starts and ends and gives the chain value at each end. Under the doc's write lock, **every span must extend exactly from where the server stands on that peer**: `start` equals the server's count and `from_chain` equals its chain value (a peer the server has never seen stands at 0 with the empty value). Then the server stores the row, sets each peer's count and chain value to the span's `end` and `to_chain`, replies `PushAck`, and broadcasts. Anything else is refused whole with `PushRejected { sv }` and nothing is stored: a span that does not extend exactly, a push with no spans, a peer named twice, a span that does not run forwards.

All spans are checked before any is stored, so a push lands whole or not at all. On `PushAck` the device merges the pushed spans into `known`. On `PushRejected` it pulls (which replaces `known` and runs the fork check) and then pushes whatever is left; the `sv` on the rejection is not used, because the pull's reply carries one that matches the rows it sends.

There is no push id and no durable in-flight record. A retry after a lost ack no longer extends from where the server stands, so it is refused, the device pulls, the reply's `sv` shows the ops arrived, and there is nothing left to send. A disconnect drops the in-flight push from memory; the pull on the next socket says whether it landed.

**A push carries only ops already durable locally.** A device's own ops go up to the last batch its store has confirmed on disc, not the live oplog (`local-storage.md` §Durable push). The server therefore never holds an op the device could still lose to a crash.

Spans are not restricted to the pushing device's own peer. In a star every unsent op is the device's own, so a push normally has one span; the general form is what lets a device re-upload another device's ops after a server rewind, which is the only time it holds any the server lacks. For a span of another peer the device gives the chain values it recorded from the server's own headers, so it can only upload such ops up to a count for which it has seen the server's chain value. A device holding ops of another peer beyond that pushes nothing (its own ops may be built on them, and the server must never hold an op without what it was built on) and says so once (`Event::Error`); see §Not built.

`UpdatesBroadcast` is post-commit only: the server fans a row out to the doc's other connections after the push is durable in storage.

## Pull

**Status:** Implemented.

The device sends its doc vv. The server replies with `UpdatesBatch` frames holding, in this order:

1. the rollups whose vv is not contained in the device's vv, in order (always the newest ones: a suffix of the list);
2. the update rows with any span ending past the device's vv, in arrival order;
3. `sv`, on the final frame.

Arrival order is a causal order (the server only ever stores a push whose dependencies it already holds), so imports do not pend. The device checks every header against its blob (§Headers are checked by the receiver), merges each header into `known` as it imports, and takes the reply's `sv` as `known` when the pull completes. **Takes, not merges**: after a server rewind a merged `known` keeps claiming ops the server lost.

On the final frame the device also runs the fork check on its own peer's entry (§Fork check). To make the verdict come before any import, a device that has written ops of its own holds a pull's rows until the last frame (importing the server's run over a different run of the same peer fails in Loro, `UsedOpID`). A device with no ops of its own imports rows as they arrive, which is the case where a pull can be large. Broadcasts that land during a pull join the held rows.

**A device always pulls before its first push on a new socket.** The server's exact-extension check cannot stand in for this: it looks at the spans a push holds, and says nothing about the ops the device left out because it wrongly believes the server has them. A server rewind drops every socket, so pull-first is what corrects `known` in time.

There is no separate bootstrap. A fresh device is a pull with an empty vv: it gets the head, the rollups after it, and the update rows after those. A device behind the newest rollup downloads that rollup whole, and a device behind the head's vv downloads the head; the second happens once per doc per device (the head is written once), and import is idempotent.

A pull that brought a rollup does not write the rollup to the local WAL (a head can be tens of MiB). It ends with a local snapshot instead: one full-history export of the merged doc, server state plus any unsent local work (`local-storage.md` §Fold).

## Broadcast

**Status:** Implemented.

Stored rows fan out post-commit to the doc's other connections. The device imports what it can; the header proves the server holds those ops whether or not the import applied, so `known` advances either way.

One exception: a broadcast that names ops of this device's own peer which the device does not hold, or holds under a different chain value, is not imported. Only a pull's reply says where the server stands, so the device pulls before it pushes anything more, and the pull decides (§Fork check).

## Headers are checked by the receiver

**Status:** Implemented.

A header is asserted by the client that uploaded the blob, and the server cannot check it against a blob it cannot read. Every receiver does: it compares each header to the range Loro decodes from the decrypted blob (an update's spans against the blob's declared per-peer ranges; a rollup's `from_vv` / `vv` against them, and the head must be a Loro snapshot while every other rollup must not be). A row whose header does not describe its blob is dropped and reported; in a pull that ends the connection, so the server's vector is never taken as `known` over a doc that lacks what it covers.

## Fork check

**Status:** Implemented (2026-12-08). Model: `spec/tla/VVFork.tla`, `VVRewindChain.tla`.

The hazard: a device's local store goes backwards after a push (power loss under sqlite `synchronous=NORMAL`, a restored backup, a browser dropping IndexedDB writes, a cloned profile running twice). The device then mints op ids its peer already used, for different ops. Counters cannot tell that from a retry. The durable-push rule (§Push) removes one cause only.

- **The chain.** Each time a device saves a batch of its own ops it advances a chain: HMAC-SHA256 under an HKDF subkey of the doc's DEK (`monoplan/chain/v1`), over the previous value, the batch's end count and the sealed batch (nonce and ciphertext), cut to 16 bytes (`core/src/crypto/chain.rs`, `crypto.md` §9). The key comes from the DEK so the server cannot test guesses at content. The new head is stored in the same write as the batch, so the two roll back together, and so is a record `(end, chain value)` for that batch end. Those records are kept, not pruned (24 bytes a batch): a push ends at a batch end, and the server may stand at any push end the device ever made, the one before last after a lost ack, any old one after a rewind. A device that kept only its latest value would be wrongly stopped after one lost ack. Values are never recomputed from Loro's encoding.
- **Client, when a pull completes.** The reply gives the server's count `n` and chain value for the device's own peer; the device holds `m` ops of its own.
  - `n <= m` and the device's recorded value at `n` equals the server's: fine.
  - `n <= m` and it differs, or the device has no record at `n`: forked.
  - `n > m`: the device lost ops. If it has made none of its own since (`known` for its peer equals `m`, and nothing written during the pull), it takes them back from the reply and adopts the server's value at `n`. Otherwise forked. This is conservative: the ops it made may be the very ones the server holds, and it cannot tell.
- **Server, on push.** The exact-extension rule under §Push. It is an equality test on an opaque value. In the model the client check alone is enough; the server's is there for what the model leaves out (two live copies of one device, client bugs).

A forked device stops syncing that doc: replica state `Forked`, an `Event::Forked` (emitted again after every reconnect, since the pull finds the same thing). Nothing more is pushed, pulled or imported for the doc; the local copy is untouched and still saved as it changes. Every client says so: this device's copy of the workspace can no longer sync; export it, or reset it from the server. Reset is the existing wipe (sign out and in, `db clear`), which mints a new peer. Nothing is repaired or re-applied automatically.

Where it shows: CLI `SyncStatus.forked` (doc ids) on the socket and one notice line wherever the offline notice prints (`cli.md`); FFI `SyncState.forked`, shown in the sync line on macOS and iOS; web status `forked` ("Can't sync"), which outranks offline in the nav, with the notice in the status popover. A forked doc is not pending and does not stamp `last_sync_at`.

The server's copy wins only in this sense: it is the one other devices already hold. It is not otherwise authoritative: after a server rewind it is the devices that restore the server (`VVRewind.tla`).

## Replica states

**Status:** Implemented (`core/src/sync.rs`).

`Disconnected` → `Opening` (`OpenDoc` sent) → `Pulling` (`Pull` sent) → `Idle`. From `Idle`, a flush with something to send goes to `Pushing`; a flush while pushing marks `PushingDirty`, and the ack sends the next push. `PushRejected` goes back to `Pulling`. A failed fork check goes to `Forked`, which is online and does nothing.

Events the host drains: `ConnStateChanged`, `PulledInitial` (after every completed pull, the first on a socket and the one after a refused push), `Pushed` (a push was acked), `Received` (a live broadcast was applied), `Forked`, `DocClosed`, `Presence`, `Error`. `Replica::is_settled` is idle or forked: what a host that drives an exchange to its end waits for.

## Commit origin tagging

**Status:** Implemented. `apply_remote` and oplog replay set origin `"remote"`; notes delta writes set `"notes:<item id>"`; `reconcile` sets `"sweep"`; display-setting writes set `"view"`; `UndoManager` excludes all four prefixes.

Every Loro commit carries an origin string. The replica uses five values:

- **`""`** (Loro default) — local mutations from the user. No explicit tag needed; `LoroDoc::commit()` already passes empty.
- **`"remote"`** — updates applied via `apply_remote()` after decrypting an inbound `UpdatesBatch`/`UpdatesBroadcast`. Set with `LoroDoc::import_with(bytes, "remote")`.
- **`"notes:<item id>"`** — `Doc::apply_notes_delta`, the open notes editor's per-keystroke writes (`spec/notes-plan.md` Phase 2). Excluded from workspace undo so typing never lands on the undo stack; the editor's own history owns notes undo while it is focused, and the web store records one session-level step at blur (`spec/notes-plan.md` "Undo consequence"). Clients write all notes this way, whole-value writes included, so no notes commit carries the default origin.
- **`"sweep"`** — `Doc::reconcile`, the explicit maintenance sweep (`data-model.md` "Reconciliation"). It changes no visible projection, so it is excluded from workspace undo: Ctrl-Z after a sweep reverses the user's last edit, never the sweep. Local and pushed like any user commit; only the undo policy differs. Today it runs only on demand (`monoplan workspace reconcile`); a scheduled sweep would carry the same origin.
- **`"view"`** — display settings: `Doc::set_default_view` (a list's or Inbox's saved default view), `set_calendar_doc_hidden`. They change how the workspace is shown, not what is in it, so they are excluded from workspace undo: Ctrl-Z after "Save as default" reverses the user's last edit, never the view, and the write does not clear redo. Local and pushed like any user commit. The web store matches by recording no undo entry for these writes (`mutateView`).

This exists so a future `UndoManager` can `exclude_origin_prefixes(["remote"])` and undo only the local user's edits, not concurrent remote ones. Origins are not synced; they're a local-only event filter (cf. Loro `set_next_commit_origin` docs). New non-local sources (schema migrations, etc.) get their own prefix as they appear — keep them disjoint from `"remote"` so undo policy can target them independently.

## Backpressure

**Status:** Implemented. Chunk caps are `MAX_UPDATES_PER_BATCH` / `MAX_BYTES_PER_BATCH` in `server/src/sync/queries.rs`.

`UpdatesBatch` frames are sent **fire-and-forget**: the server emits them back-to-back without waiting for the client. WebSocket sits on TCP, which has its own flow control: if the client can't drain its receive buffer fast enough (slow decrypt, low memory, paused tab), the TCP window closes and the server's `send` blocks. No application-level pacing, and no RTT paid per chunk on catch-up.

Nothing is acked. The pull cursor is the device's doc itself, so a pull cut short by a disconnect is simply asked again with what the doc holds by then, and whatever was not durable at a crash is pulled again.

**Framing:** a rollup travels alone in its frame; update rows go up to **500 rows or 256 KiB** per frame, whichever hits first. A rollup is a single WS message: byte-level fragmentation of one blob is not done, so the head's size is bounded only by trimming (not built) and whatever message cap sits in front of the server.

The server plans a pull in one read (row ids, headers and `sv`), then fetches payloads a frame at a time. If a rollup lands in between and compaction takes rows the plan named, the pull plans again and skips what it has already sent. That loop is not covered by a socket-level test (the store contract under it is).

## Rollups and compaction

**Status:** Implemented. `RollupCoordinator` (`server/src/sync/rollup.rs`) holds the trigger and the lease; `insert_rollup` (`queries.rs`) holds the acceptance checks and the compaction, in one transaction.

Rollups are **server-orchestrated, best-effort, and must never wedge sync**. They exist to bound what a pull reads and what a fresh device downloads, not to gate normal operation.

- **The list.** The head, then rollups, each linked to the one before by vv (`from_vv` equals the previous rollup's `vv`). There is no periodic fold back to a new head (re-head is not decided): the list is one head plus one rollup per threshold crossing. A rollup costs O(new ops) to export, upload and store, where a new head each time would cost O(doc).
- **Trigger.** The doc's count of update rows is at or over the threshold (`rollup_threshold_blobs`, default 500, env `MONOPLAN_ROLLUP_THRESHOLD_BLOBS`) and a connection has the doc open. It is evaluated for the connection that has just had a push acked or a pull completed, and the request goes out after that reply. The threshold counts rows (pushes), not user actions or bytes; a single fat row is still one row.
- **Request.** `RollupRequest { base_vv, up_to_vv }`. `base_vv` is where the latest rollup ends (`None` asks for the head) and `up_to_vv` is the server's `sv` at that moment. **The server names the cut, not the producer.** A producer's `known` alone is not a safe cut: after a lost ack and a broadcast it can name an op without that op's dependencies (`VVRollup.tla`). `sv` is closed under dependencies by construction.
- **Production.** The producer answers only if its doc holds all of `up_to_vv`, and exports exactly at it, never the doc as it stands, which may hold unsent local ops that must not leak into a blob other devices load. The head is a Loro snapshot of a `fork_at` the cut (`Doc::snapshot_blob_at`); any other rollup is the id spans between `base_vv` and `up_to_vv` (`Doc::delta_blob_between`). A device that cannot answer sends nothing.
- **Acceptance.** `PushRollup` is taken only if it is the answer to the doc's current request: `from_vv` and `vv` equal the requested `base_vv` and `up_to_vv`. Under the write, `insert_rollup` also checks the link to the latest stored rollup and that the rollup's vv is within `sv` and reaches past `from_vv`. Anything else is ignored and nothing is written. A mislinked rollup would break every later fresh pull, which is why these are hard checks.
- **Compaction.** In the same transaction, the server deletes every update row whose spans all sit under the new rollup's vv. Rollups are never deleted.

One request per doc at a time (a lease):

- A request is issued only when none is in flight for the doc. Orchestration is per doc; one stuck or slow doc does not block others.
- Any `PushRollup` from the holder spends the request, taken or not.
- A device that declines sends nothing. The request times out (5 minutes) or is freed when its connection drops or the doc is closed on it; the next trigger may then ask again, of whichever connection trips it.
- A late or unsolicited `PushRollup` (no request in flight, or not the current one) is ignored.
- Inability to get a rollup delays compaction and nothing else. Push and pull carry on.

A corrupt blob anywhere in the list breaks a fresh pull for every device that needs it. The server cannot validate blob contents; this is the same trust placed in each update row, over a larger range. Receivers check the header against the blob (§Headers are checked by the receiver).

## Membership nudge

**Status:** Implemented (2026-11-16).

Which docs a device opens is its own choice, made from the key set it holds (§Doc binding), and that set was only refreshed at sign-in (and, on the web, at page load). A device that stayed signed in never learned of a doc the account joined or created elsewhere. Two triggers now close that, both ending in the same client routine: `GET /api/docs`, unwrap every membership the device lacks under the Home DEK, store the key, boot the doc empty and send `OpenDoc` on the live socket (`spec/sharing-plan.md` §Learning about memberships).

- **`MembershipsChanged`.** After `POST /api/docs` or `POST /api/invites/:id/accept` commits, the server nudges every live connection of that account (`SyncSessions::notify_memberships_changed`), whatever docs it has open. The frame has no payload: it carries no doc id and no wrap, so there is one key-delivery path (the list endpoint) and the server stays dumb. The acting device's connections are nudged too, because its other tabs need it; a client that already holds the doc finds nothing new. Nudges that land while a session is busy collapse into one frame. Not persisted, not acked.
- **Every connect.** After `HelloAck` the client runs the same routine, which covers a device that was offline or asleep when the nudge went out, and a nudge lost with a dropped socket.

The routine only adds. A membership that went away is `DocClosed` on a live connection and `DocRejected` on the next `OpenDoc`. Clients run one list request at a time; a second trigger, or a doc forgotten while a request is in flight, discards that reply and asks again, so a list fetched before a removal cannot bring the doc back.

## Reconnect

**Status:** Implemented. Capped exponential backoff with jitter on the web (`js/core/src/sync-bridge.ts`) and in the daemon (`crates/engine/src/host.rs`), which the Apple apps run in-process.

On reconnect: WS upgrade with token → `Hello` / `HelloAck` → `OpenDoc` / `DocOpened` → `Pull { vv: doc vv }` → the fork check → push whatever the server lacks. Nothing about the previous socket is remembered except `known`, and the pull replaces that. Beside that, each connect re-lists the account's memberships and opens any doc the device lacks (§Membership nudge).

## What the server learns

Per doc: each Loro peer id (random, per device per local copy), how many ops each push and rollup holds, and each peer's chain value (a keyed hash; it reveals nothing without the DEK). It already saw the device, the timing and the blob sizes. Recorded in `encryption.md` §What the server sees.

## Verification

**Status:** Done for the cases listed; the gaps are named.

The design was modelled in TLA+ before it was built (`spec/tla/`, run log and numbers in `spec/tla/NOTES.md`). Every module has mutation runs recorded there: a property counts once a broken copy has been seen to fail it. **Change the model before changing the protocol.**

| Module | What it checks | Confirmed by breaking it |
|---|---|---|
| `VVSync.tla` | push, pull, broadcast, direct hand-off | exhaustive at 3 devices x 1 op and 2 x 3; 3 x 2 is sampled |
| `VVRollup.tla` | rollups and compaction | a cut at the producer's `known` yields a rollup nobody can load |
| `VVRewind.tla` | a device forgetting, a server rewind | merging `sv` on pull, or pushing before pulling, breaks after a rewind |
| `VVFork.tla` | a device's store going backwards | with the client check nothing is ever laid over a different run of a peer's ops, a device that only lost ops heals, and nobody is stopped without a real rollback; without it, or healing a device that has edited since, the fork lands |
| `VVRewindChain.tla` | a server rewind under the exact-extension rule | every device can still state the chain values its push needs, nobody is told they forked, and what the server lost comes back; a device that keeps only its latest chain value is wrongly stopped after one lost ack |

The model checks the design; the tests check the code and real Loro against it:

- `server/tests/sync.rs`. Checked the model's way: six broken copies of the server (chain value ignored on push; compaction by span start; pull without rollups; pull needing all of a row's spans past the vv; any cut taken from the lease holder; a stale release freeing the current lease), each failed by at least one test.
- `core/src/sync/tests.rs`: a model server (exact extension, rollups with a lease, compaction, an oracle that opens every blob against its header), scripted tests, and four randomised simulations of three real replicas (lost frames, restarts and rollups; stores that reach disc late; server rewinds; device stores going backwards), 60 seeds of 400 steps each. Sixteen broken copies of the replica, doc and store were each failed by at least one test. One break was not failed and is left: dropping the capture that precedes an import, which the chain check on broadcasts covers.
- `crates/storage-sqlite/tests/wal.rs` and `js/core/test/*` for the two stores (`local-storage.md` §Testing).

Not modelled and not simulated: a device's store going backwards together with a server rewind or with compaction; two live copies of one device; trim.

## Not built

- **History trimming, and any horizon.** Loro shallow snapshots would make a trimmed head; nothing here does. `DocOpened.epoch` and `docs.epoch` are reserved for it and always 0. `trim-minimal.md` and `trim-plan.md` were written against the seq horizon and are stale in their mechanics; the Loro facts in `trim-plan.md` still hold.
- **Re-head.** Replacing the rollup list with a new head at the server's vv. Lossless; not decided.
- **Repairing a forked device.** Finding which of its edits never reached the server and re-applying them as new ops. The device is stopped and told; the user exports or resets. The item-level diff and replay this needs is the same machinery the trim plan wanted for stranded changes.
- **A device-to-device transport.** Not part of this work and not a goal of it. Version vectors do not rule it out (a vv means the same thing to every holder), but the fork check does not carry over: it relies on the server as the one witness of which version of a peer's ops got out first, and between two devices there is no such witness, so an innocent device can end up holding the losing version of someone else's ops. Nothing here should be designed, modelled or built with it in mind. The model's `Gossip` action stays as a record of why a push uploads everything the server lacks; the reason that matters in this build is recovery after a server rewind.

Known gaps in what is built:

- **A third device holding orphaned ops.** A device left holding ops of a peer whose own device and server copies are both gone has no chain value to push them under. It pushes nothing, says so once, and stays pending. Needs a device store and the server both going backwards.
- **A web tab without the single-tab lock.** Such a tab writes under a random peer and keeps its chain in memory (`IdbStorage.detachChain`), but its batches go to the shared WAL. If it closes with ops unsent, the next session holds ops of a peer it has no chain value for and pushes nothing (the case above). Reachable only where `navigator.locks` is missing or the tab gate is bypassed. To decide: such a tab keeps nothing on disc, or is read-only.
