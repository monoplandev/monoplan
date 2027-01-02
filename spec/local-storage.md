# Local Storage

Per-doc local persistence, the **same logical model on every client**, behind one Rust trait (`core::LocalStorage`, `core/src/storage.rs`). It holds three things that are kept apart on purpose:

1. **Crash recovery** is snapshot + WAL: one encrypted full-history Loro snapshot plus a bounded encrypted WAL of updates applied after it. Every commit, a local mutation or an applied remote update, appends a WAL row; when the WAL crosses a threshold it is folded into a fresh snapshot and the folded prefix pruned. Folding runs **regardless of online/sync status**.
2. **What to push** is derived from Loro history against `server_known_vv`, what the device believes the server holds, never from which WAL rows still exist. There is no outbox of rows; a full Loro snapshot retains operation history, so even unsent local operations survive folding and re-derive at push time.
3. **The chain** (the fork check, `sync-protocol.md` §Fork check): a 16-byte value over the device's own ops, advanced once per saved batch and stored in the same write as the batch, so the two roll back together.

There is no pull cursor to store. A device pulls by saying what its doc holds, so whatever was not durable at a crash is simply pulled again.

The substrate differs by platform, **native: sqlite on disk; web: IndexedDB on the main thread**, but the schema, boot semantics and fold policy are identical (the replica only ever sees the trait).

## Persisted state (per doc)

- One encrypted full-history **Loro snapshot**.
- A bounded encrypted **WAL** of updates applied after that snapshot.
- **`server_known_vv`** (`known`): what the device believes the server holds, with each peer's chain value there. A MessagePack `Sv` the replica writes, opaque to the store. The push base. It is a lower bound, so it is **not written atomically with anything**: an older value costs one refused push and a pull.
- **`peer_chains`**: for every *other* peer, the latest chain value seen from the server at an op count this device holds (also an `Sv`, opaque). It never goes backwards and a pull does not replace it: after a server rewind `known` falls back to where the server now stands, and this is what lets the device re-upload another device's ops, up to here.
- **The chain head**: how many of the device's own ops are under the chain, and the 16-byte value there.
- **The chain records**: `(batch end, chain value)` for the end of every batch of own ops ever saved, and every value adopted from the server. Kept for good, 24 bytes a batch, and not pruned by a fold: a push ends at a batch end, and after a lost ack or a server rewind the server may stand at any push end this device ever made.
- **`peer_id`**: the device's Loro peer id in this doc, minted with the row and gone with it (`peer-id-plan.md`).

Gone with the move to version vectors (2026-12-08): `last_acked_server_seq`, the durable in-flight push record, `server_seq` on WAL rows, and the durable-ack plumbing (`notify_oplog_durable`).

The in-memory WAL capture cursor is the doc's `last_persisted_vv`: it advances when an update is appended to the WAL, **not** on server acknowledgement. `pending_export` = `Updates(last_persisted_vv)` is the capture delta. The capture cursor and `known` are independent. Imported ops of other peers count as captured; the device's own only up to what the row declared and the doc holds; an import still waiting on a dependency moves nothing.

## Storage substrate

- **Native** (CLI daemon, macOS and iOS apps through the same engine): `SqliteStorage` (`crates/storage-sqlite`, CLI newtype in `crates/engine/src/storage.rs`), a file on disk under the profile dir. Same pragmas as the server (`storage.md` §Sqlite settings). The trait method returns only after the transaction commits.
- **Web**: `IdbStorage` (`js/core/src/storage/idb-storage.ts`), IndexedDB on the **main thread**, behind a wasm-bindgen `ReplicaStorage` extern (`core/web/src/lib.rs`). The trait is synchronous but IDB is async, so `IdbStorage` keeps a synchronous in-memory mirror that the extern methods read and write immediately and flushes the real IDB transaction on a background promise chain. Writes the trait requires to be atomic run as one queued IDB transaction spanning the involved stores. The chain records of a doc are all loaded at open, because `chainAt` must answer synchronously. IndexedDB is **hard-required**: a session that can't open it surfaces a "Failed to start" screen.

The replica sees a single `LocalStorage` trait; storage is mandatory, there is no storage-less replica mode.

### Durable push

**A push carries only ops already durable locally.** A store says whether a batch is on disc by the time `append_local_wal` returns (`local_wal_durable_on_return`). Sqlite says yes. The web says no: the store reports each batch durable once its IDB transaction, and every write queued before it, has committed (`IdbStorage.setOnLocalWalDurable` → `Replica.notifyWalDurable`), and until then the replica pushes none of that batch's ops. After a failed write the web store reports nothing more for the session. So the server never holds an op the device could still lose, which closes the web gap `peer-id-plan.md` recorded.

Sqlite runs with `synchronous=NORMAL`, so "committed" can still be lost to power failure. That case is what the fork check is for.

## Schema (sqlite; the IDB stores mirror it)

`crates/storage-sqlite/migrations/001_init.sql`:

```sql
CREATE TABLE docs (
  id                    BLOB PRIMARY KEY,           -- uuid v7, matches server-side docs.id
  created_at            INTEGER NOT NULL,
  server_known_vv       BLOB,                       -- MessagePack Sv; NULL = never synced
  peer_chains           BLOB,                       -- MessagePack Sv of other peers' chain values; NULL = none seen
  chain_end             INTEGER NOT NULL DEFAULT 0, -- own ops under the chain
  chain                 BLOB,                       -- 16 bytes; NULL = no own ops yet (the empty chain)
  last_sync_at          INTEGER,                    -- unix millis of last ONLINE sync; observability only
  peer_id               INTEGER NOT NULL DEFAULT (random() & 9223372036854775807)
);

CREATE TABLE wal (
  doc_id        BLOB    NOT NULL REFERENCES docs(id),
  local_seq     INTEGER NOT NULL,                   -- storage-assigned, dense, per doc
  payload       BLOB    NOT NULL,                   -- encrypted Loro update bytes (DEK)
  payload_nonce BLOB    NOT NULL,
  created_at    INTEGER NOT NULL,
  PRIMARY KEY (doc_id, local_seq)
);

CREATE TABLE snapshots (
  doc_id          BLOB    PRIMARY KEY REFERENCES docs(id),
  up_to_local_seq INTEGER NOT NULL,                 -- local-counter high-water at write time; NOT a replay cutoff
  payload         BLOB    NOT NULL,                 -- encrypted full-history Loro snapshot (DEK)
  payload_nonce   BLOB    NOT NULL,
  created_at      INTEGER NOT NULL
);

CREATE TABLE chain_ends (
  doc_id   BLOB NOT NULL REFERENCES docs(id),
  ends_at  INTEGER NOT NULL,                        -- own op count the value stands for
  chain    BLOB NOT NULL,                           -- 16 bytes
  PRIMARY KEY (doc_id, ends_at)
) WITHOUT ROWID;
```

Notes:

- `local_seq` is local bookkeeping only: append / replay order and the snapshot-fold cutoff. Not a sync coordinate. It is the only sequence number left anywhere.
- A WAL row does not say where it came from. Local and server-delivered rows replay the same way.
- One snapshot row per doc, replaced on each fold.
- Web (`js/core/src/storage/web-db.ts`, database `monoplan-web` version 12): `docs` rows carry `peerIdHex`, `serverKnownVv`, `peerChains`, `chainEnd`, `chain`; `ops` is the WAL keyed `[docId, localSeq]`; `snapshots` keyed `docId`; `chain` holds the records keyed `[docId, end]`.

## Write paths

Local mutation (replica `capture_local_ops`):

1. Commit the Loro mutation.
2. Export `Updates(last_persisted_vv)`, encrypt with the DEK.
3. Advance the chain over the sealed batch and append the row, the new head and its record in one write (`append_local_wal(payload, head)`).
4. Advance `last_persisted_vv` to the pre-export oplog VV.
5. `known` is untouched.

Rows from the server (a pull batch or a broadcast; replica `apply_rows`):

1. Capture anything written and not yet saved first, so an import that declares the same op ids cannot mark the device's own unsaved ops as saved.
2. Decrypt, check each header against the range the blob declares, import (`Doc::apply_remote_checked`).
3. Learn from the headers: raise `known`, and `peer_chains` for other peers' ops the doc now holds. From the header, not from what the import applied: a duplicate import is a no-op but still proves the server holds those ops.
4. Append to the WAL each row that brought something the doc did not hold (`append_remote_wal`). Not keyed by anything and not idempotent: a row lost to a crash is pulled again. A failed append is reported and not fatal, for the same reason.
5. Persist `known` and `peer_chains` if they moved (`write_sync_state`), on its own.

Rollups are the exception to step 4: a pull that brought one keeps it, and the rows after it, out of the WAL and ends with a fold (below).

## Fold (local snapshot) policy

Trigger: WAL row count ≥ threshold (native: 100, evaluated after every command's append and once at boot so an interrupted fold self-heals; web hot pulse: 250, plus an idle / hidden-tab full fold) **or** WAL payload bytes over a safety cap (native 4 MiB, web 8 MiB). And once at the end of any pull that brought a rollup.

Procedure (replica `snapshot_if_wal_exceeds` / `force_snapshot` → storage `write_snapshot`, one transaction):

1. Capture any uncommitted mutations to the WAL first (so the export provably contains every row at or below the cutoff).
2. Cutoff = current `last_local_seq`.
3. Export a full `ExportMode::Snapshot`, encrypt.
4. Atomically replace the snapshot row (recording the local-counter high-water as `up_to_local_seq`) and delete every WAL row with `local_seq ≤ cutoff`.
5. Everything else survives: the vectors, the chain head, the chain records, and rows appended after the cutoff.

The snapshot intentionally contains both unsent local operations and server-originated operations: full Loro snapshots retain history, so unsent operations re-derive later from `known`. **There is no "pending rows cannot be pruned" rule.**

For a multi-row pull, the host applies and appends the whole reply first and evaluates the fold at most once afterwards.

## Outbound sync

The protocol is `sync-protocol.md` §Push. What the store contributes:

1. Always pull before pushing on a new socket. The pull replaces `known`.
2. Capture pending commits to the WAL, then export the spans `known` does not cover: own ops up to the **durable** chain head, with the chain values at each end read from `known` and the head.
3. Nothing is persisted before the send. On the ack the pushed spans are merged into `known` and written (`write_sync_state`).
4. A disconnect mid-push leaves nothing behind. The next socket's pull says whether the ops landed; if they did there is nothing left to send, and if they did not the same ops are exported again.

## Local snapshots vs the server's rollups

- **Local snapshot** (this spec): the current full document, including unsent work. Crash-recovery baseline.
- **Rollup** (produced on `RollupRequest`, `sync-protocol.md` §"Rollups and compaction"): exactly the ops between two of the server's vectors. The producer exports at the requested cut, never the current doc: unsent local operations must not leak into a blob other devices load.

A pull that brings a rollup imports it, then writes the local checkpoint as a fresh full export of the **merged** doc with a full-prefix prune. The server's blob alone is not a valid local checkpoint: it lacks any unsent local work the pruned WAL rows carried.

A new doc's baseline snapshot on native (`seed_snapshot`) is its first batch and starts the chain, so the doc must be made under the peer stored for it. The web writes no baseline snapshot, so a new doc's chain starts with its first capture.

## Replay / boot

Per doc: read the snapshot row (if any), decrypt and import; then decrypt and import every surviving WAL row in `local_seq` order; `finish_oplog_replay` once. Boot replays **every surviving row** with no cutoff: the fold already pruned exactly what the snapshot contains. The imports advance `last_persisted_vv`, so a booted doc reports `has_uncaptured_ops() == false`. `BootState` also hands back `server_known_vv`, `peer_chains`, the chain head and the WAL row / byte statistics; the replica seeds from them (`seed_boot`). Whatever the store holds at boot is on disc, so the durable chain starts at the stored head.

The same path covers a fresh account (no rows at all), pure-WAL recovery (no snapshot yet), and the steady-state snapshot + tail case.

## Failure semantics

- **Crash during any append / fold**: each is one transaction, either fully visible or not. No torn rows, and a batch never survives without its chain value or the other way round.
- **Crash between WAL append and push**: the ops are in the WAL (or the snapshot); the next session derives them from `known` and pushes.
- **Crash or disconnect after a push was sent, before its ack**: `known` is behind. The next push is refused or, after the pull every new socket starts with, there is nothing left to send.
- **Crash after a remote row was imported but before it reached disc**: the doc is behind the server; the next pull brings the row again.
- **Stale `known` on disc**: still a lower bound. One refused push and a pull.
- **Crash before a fold's transaction commits**: old snapshot + full WAL remain valid. **After** it commits: new snapshot + the surviving tail are valid.
- **The store goes backwards** (power loss under `synchronous=NORMAL`, a restored backup, a browser dropping writes, a cloned profile): the fork check. If the device only lost ops and has written none since, the next pull brings them back and it adopts the server's chain value (`adopt_chain`). If it has written since, it is forked: it stops syncing the doc and says so (`sync-protocol.md` §Fork check).

## Why IDB on web (not sqlite / Worker / OPFS)

An earlier spike (`spike/shared-worker`) ran sqlite-wasm on the OPFS-SAH-pool VFS inside a SharedWorker, with the replica off the main thread. It worked end-to-end and was abandoned. The reasons are durable design constraints, not incidental:

1. **`createSyncAccessHandle` is `DedicatedWorkerGlobalScope`-only by spec** — not a vendor bug. A SharedWorker therefore *cannot* host OPFS-backed sqlite in any browser. ([MDN](https://developer.mozilla.org/en-US/docs/Web/API/FileSystemFileHandle/createSyncAccessHandle), [wa-sqlite #79](https://github.com/rhashimoto/wa-sqlite/discussions/79)). Don't propose this combination again.
2. **sqlite-wasm buys nothing here.** We store opaque encrypted blobs, not queryable data, so we never use SQL's query power — but we'd pay ~1 MB of bundle plus the COOP/COEP header requirement. IDB is exactly the right shape (ordered keyed store with transactions) and ships in every browser for free.
3. **The replica must stay on the main thread.** Moving it into a Worker adds a postMessage round-trip to every mutation; the lag is perceptible in tight UI loops (typing, drag-reorder). Multi-tab coherence and Argon2id-off-main are real wins but not worth that regression.
4. **The trait is the prize, not a unified storage technology.** "Same Rust replica, same boot semantics, same WAL, same fold policy" is the value. sqlite on one side and IDB on the other satisfy it identically — the replica never knows which.

### Web boot + the bytes-copy gotcha

Web boot is **host-driven in JS** and mirrors the native `boot_doc` (it does *not* use `Doc.load`): `Doc.empty()` → replay the decrypted snapshot and every surviving WAL row (`bootRows`, in `local_seq` order) through `replayOplogUpdate` → call `finishOplogReplay()` once → `markPersisted()` so the capture cursor covers the replayed ops. Rebuilding after every row is forbidden: with N items and R replay rows it turns refresh into O(N×R); keeping R small is the fold threshold's job. The host then seeds the replica from `bootRows` in one call (`seedBoot`: last local seq, WAL statistics, `serverKnownVv`, `peerChains`, the chain head).

Initial attachment is not a live mutation stream. The web store materializes once from `workspaceSnapshotJson`; live bulk / opaque changes emit one `FullResync` control event and use the same one-shot materialization path.

A tab that does not hold the single-tab lock writes under a random peer, not the stored one, and must call `IdbStorage.detachChain()` before `bootRows`: it starts from an empty chain kept in memory only, so it can never overwrite the head or the records of the peer that owns them. Its batches still go to the shared WAL, which is an open problem (`sync-protocol.md` §Not built).

⚠️ Any JS-side `ReplicaStorage` impl that **retains** wasm-passed `&[u8]` bytes must copy them on entry (`.slice()`). wasm-bindgen hands `&[u8]` as a `Uint8Array` view into wasm linear memory valid only for that synchronous call; `IdbStorage` defers the IDB write, so without a copy it persists reused / garbage memory and the next boot fails to decrypt. This cost a real bug and is invisible to synchronous mock tests: only a real browser reload catches it. This applies to payloads, vector encodings and chain values alike.

## Migration

Incremental since 2026-12-29, as on the server (`storage.md` "Migrations"): test users have devices holding data, so a schema change is a new migration that keeps it (sqlite: a new file and ledger name; IndexedDB: a `DB_VERSION` step that leaves the stores standing), and a shipped one is never edited. What follows about old layouts is from before that, when the one file was edited in place.

- **Native**: `crates/storage-sqlite/migrations/001_init.sql` (+ the CLI's `001_cli` account table). The move to version vectors edited it in place, and the `_migrations` ledger skips a migration name it has already applied, so a profile from before 2026-12-08 keeps the old tables and does not work with this build. Sign out and in (the wipe removes the database). `db clear` is not enough: it keeps the file. A local-only workspace has no server copy, so export it with the old build first.
- **Web**: the replica stores live in the single `monoplan-web` IDB database alongside the config stores. The v12 upgrade drops the data-plane stores (`docs` / `ops` / `snapshots` / `chain`, and the retired `inflight`) and recreates them: a signed-in browser pulls its docs again, each under a peer id minted with its new `docs` row; an anonymous session starts over with a fresh doc. From v12 on those stores must survive upgrades.

## Testing

Coverage lives in `core/src/sync/tests.rs` (replica semantics against a model server, and the randomised simulations: `sync-protocol.md` §Verification), `crates/storage-sqlite/tests/wal.rs` (bounded WAL over thousands of offline mutations, exact restart, fold / reopen consistency, the batch and its chain value in one write, kept chain records), `server/tests/sync.rs`, and `js/core/test/*` (the same contract over the `ReplicaStorage` mirror). Sqlite and IndexedDB must satisfy identical semantics.

## History

The split between crash recovery and what to push was `spec/vv-wal-separation.md` (superseded where it names server seqs, push ids and the durable in-flight push). The move from server seqs to version vectors was planned in `spec/vv-sync-plan.md`, now folded into this file, `sync-protocol.md` and `storage.md`; the plan itself is in git history.

## Out of scope

- **Multi-tab coherence on web.** One replica, one tab; the `navigator.locks` single-tab gate stays.
- **Replica in a Worker.** Stays on the main thread, see *Why IDB on web* §3.
- **Argon2id off the main thread.** Solvable later with a dedicated Worker just for the KDF.
- **sqlite on web.** Not happening unless the OPFS-SAH spec changes, see *Why IDB on web* §1.
- **History trimming.** Not built (`sync-protocol.md` §Not built).
