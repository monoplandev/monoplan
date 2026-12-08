// Web implementation of the Rust `LocalStorage` trait
// (`core/src/storage.rs`, plan in `spec/vv-sync-plan.md` "Device store").
//
// The replica's trait is **synchronous** — `appendLocalWal` must return
// a `localSeq` immediately — but IndexedDB is async. We bridge the gap
// with an in-memory mirror: the synchronous methods read/write the
// mirror and return at once, while the underlying IDB write is queued
// onto a background flush chain. The mirror is not the disc, so the
// replica treats a local batch as not yet durable and pushes none of
// its ops until the host calls `replica.notifyWalDurable(localSeq)`.
// `setOnLocalWalDurable` is how the host learns when: the callback
// fires once the IDB transaction holding a local batch, and every write
// queued before it, has committed.
//
// Writes the trait requires to be atomic each run as ONE queued IDB
// transaction spanning the involved stores: a local batch with the
// chain head and the kept chain record that cover it (they must roll
// back together: a store that lost the batch must also have lost the
// chain value over it); an adopted chain head with its record; a
// snapshot replace with its prefix prune.
//
// This object is handed to the wasm `Replica` constructor as the
// `ReplicaStorage` — its method names line up with the extern interface
// declared in `core/web/src/lib.rs`. Encrypted payloads cross as
// `(ciphertext, nonce)` byte pairs; a chain head as `(end, chain)`, the
// op count and the 16-byte value; the two sync vectors as opaque byte
// arrays. Everything stays opaque (the DEK never crosses this boundary:
// the replica seals/opens before/after).

import {
  type ChainRow,
  type DocRow,
  type OpRow,
  openMonoplanDb,
  type SnapshotRow,
  STORE_CHAIN,
  STORE_DOCS,
  STORE_OPS,
  STORE_SNAPSHOTS,
} from "./web-db.ts";

/** In-memory mirror WAL row. */
interface MirrorOp {
  localSeq: number;
  ciphertext: Uint8Array;
  nonce: Uint8Array;
  createdAt: number;
}

/** What the host needs to rebuild the `Doc` and seed the replica before
 *  constructing it: the snapshot (if any), every WAL row after it, and
 *  the persisted sync state (`replica.seedBoot`). */
export interface ReplicaBootRows {
  snapshot: { ciphertext: Uint8Array; nonce: Uint8Array } | null;
  replay: { ciphertext: Uint8Array; nonce: Uint8Array }[];
  /** Highest `localSeq` ever assigned (max of the snapshot's high-water
   *  and the WAL). */
  lastLocalSeq: number;
  /** What the device believes the server holds: opaque bytes the
   *  replica wrote (empty = never synced). */
  serverKnownVv: Uint8Array;
  /** The chain values seen from the server for other peers: opaque
   *  bytes the replica wrote (empty = none seen). */
  peerChains: Uint8Array;
  /** The chain head over this device's own ops: `chainEnd` ops, with
   *  the 16-byte value `chain` (empty with `chainEnd` 0 = a peer that
   *  has written nothing). */
  chainEnd: number;
  chain: Uint8Array;
  /** Payload bytes across the surviving WAL rows; with `replay.length`,
   *  the replica's fold-threshold statistics. */
  walBytes: number;
}

const HEX: string[] = Array.from({ length: 256 }, (_, i) =>
  i.toString(16).padStart(2, "0"),
);

function bytesToHex(bytes: Uint8Array): string {
  let s = "";
  for (let i = 0; i < bytes.length; i++) s += HEX[bytes[i]];
  return s;
}

// wasm-bindgen passes `&[u8]` args as a Uint8Array that is a *view*
// into wasm linear memory, valid only for the duration of the
// synchronous call. We retain these bytes (in the mirror and in a
// deferred IDB write), so we must copy them into a JS-owned buffer
// immediately — otherwise wasm reuses that memory and we persist
// garbage (which then fails to decrypt on the next boot).
function copyBytes(view: Uint8Array): Uint8Array {
  return view.slice();
}

/** Loro reserves `u64::MAX` (`set_peer_id` rejects it). */
const RESERVED_PEER_HEX = "ffffffffffffffff";

/** Random u64 peer id as 16 hex digits, never the reserved one. */
function mintPeerIdHex(): string {
  for (;;) {
    const hex = bytesToHex(crypto.getRandomValues(new Uint8Array(8)));
    if (hex !== RESERVED_PEER_HEX) return hex;
  }
}

const EMPTY = new Uint8Array(0);

export class IdbStorage {
  private nextLocalSeq = 0;
  private snapshot: SnapshotRow | null = null;
  private ops: MirrorOp[] = [];
  private serverKnownVv: Uint8Array = EMPTY;
  private peerChains: Uint8Array = EMPTY;
  // The chain head and every kept chain record of this doc. The records
  // are all loaded at open (24 bytes each) because `chainAt` must
  // answer synchronously.
  private chainEnd = 0;
  private chain: Uint8Array = EMPTY;
  private chainRecords = new Map<number, Uint8Array>();
  // False for a session that does not write under the doc's stored peer
  // (`detachChain`): its chain values stay in the mirror, and doc-row
  // rewrites carry the stored peer's head (`stored*`) through untouched.
  private persistChain = true;
  private storedChainEnd = 0;
  private storedChain: Uint8Array = EMPTY;
  // Preserved across doc-row rewrites so updating the sync state
  // doesn't clobber the original creation time.
  private docCreatedAt = 0;
  // The doc's stable Loro peer id (`DocRow.peerIdHex`). Carried through
  // every doc-row rewrite for the same reason as `docCreatedAt`.
  private peerIdHex = "";
  // Background IDB writes are serialised through this chain so on-disk
  // order matches mirror order. Per-segment errors are logged and
  // swallowed to keep the chain alive (a poisoned chain would stall
  // every future write); `whenFlushed()` resolves once it settles.
  private flushChain: Promise<void> = Promise.resolve();
  // Local-batch durability. A batch is reported durable when its
  // transaction, and every write queued before it, has committed. Once
  // any queued write fails nothing more is reported for the life of
  // this object: a later batch on disc proves nothing about the one
  // that was lost, and the replica must not push what a reload would
  // not bring back.
  private writeFailed = false;
  private onLocalWalDurable: ((localSeq: number) => void) | null = null;

  private constructor(
    private readonly db: IDBDatabase,
    private readonly docId: string,
  ) {}

  /** Open the database, ensure the `docs` row, and load this doc's
   *  full WAL, snapshot, sync state and chain into the mirror. */
  static async open(docId: string): Promise<IdbStorage> {
    const db = await openMonoplanDb();
    const storage = new IdbStorage(db, docId);
    await storage.load();
    return storage;
  }

  /** Drop every row of `docId` from the data plane: the `docs` row
   *  (and with it the peer id and the chain head), its WAL, snapshot
   *  and chain records. For a doc deleted on the server (or no longer
   *  listed for this account). Any live `IdbStorage` for the doc must
   *  be abandoned first; this does not touch the vault or prefs. */
  static async wipe(docId: string): Promise<void> {
    const db = await openMonoplanDb();
    await new Promise<void>((resolve, reject) => {
      const tx = db.transaction(
        [STORE_DOCS, STORE_OPS, STORE_SNAPSHOTS, STORE_CHAIN],
        "readwrite",
      );
      tx.objectStore(STORE_DOCS).delete(docId);
      tx.objectStore(STORE_OPS).delete(
        IDBKeyRange.bound([docId, 0], [docId, Number.MAX_SAFE_INTEGER]),
      );
      tx.objectStore(STORE_SNAPSHOTS).delete(docId);
      tx.objectStore(STORE_CHAIN).delete(
        IDBKeyRange.bound([docId, 0], [docId, Number.MAX_SAFE_INTEGER]),
      );
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error);
      tx.onabort = () => reject(tx.error);
    });
  }

  private load(): Promise<void> {
    return new Promise((resolve, reject) => {
      const tx = this.db.transaction(
        [STORE_DOCS, STORE_OPS, STORE_SNAPSHOTS, STORE_CHAIN],
        "readwrite",
      );
      const docs = tx.objectStore(STORE_DOCS);
      const docGet = docs.get(this.docId);
      // The peer id is minted in the transaction that creates the row,
      // so two racing opens converge on one id.
      let row: DocRow | null = null;
      docGet.onsuccess = () => {
        const existing = docGet.result as DocRow | undefined;
        row = existing ?? {
          id: this.docId,
          createdAt: Date.now(),
          peerIdHex: mintPeerIdHex(),
          chainEnd: 0,
        };
        if (!existing) docs.put(row);
      };
      const range = IDBKeyRange.bound(
        [this.docId, 0],
        [this.docId, Number.MAX_SAFE_INTEGER],
      );
      const opsReq = tx.objectStore(STORE_OPS).getAll(range);
      const snapReq = tx.objectStore(STORE_SNAPSHOTS).get(this.docId);
      const chainReq = tx.objectStore(STORE_CHAIN).getAll(range);
      tx.oncomplete = () => {
        const rows = (opsReq.result as OpRow[]) ?? [];
        this.ops = rows.map(toMirror);
        this.snapshot = (snapReq.result as SnapshotRow) ?? null;
        // `upToLocalSeq` is the snapshot's stored high-water, not a replay
        // cutoff — take the max with the surviving rows so a prune that
        // deleted the row carrying the old max doesn't reset the counter.
        const highWater = this.snapshot?.upToLocalSeq ?? 0;
        const maxOp = rows.reduce((m, r) => Math.max(m, r.localSeq), 0);
        this.nextLocalSeq = Math.max(highWater, maxOp);
        // The sync state and the chain head come from the docs row,
        // never from the WAL rows, which snapshot folding prunes. The
        // replica is the authority; we just hand back what it last
        // wrote.
        const docRow = row!;
        this.docCreatedAt = docRow.createdAt;
        this.peerIdHex = docRow.peerIdHex;
        this.serverKnownVv = docRow.serverKnownVv ?? EMPTY;
        this.peerChains = docRow.peerChains ?? EMPTY;
        this.chainEnd = docRow.chainEnd ?? 0;
        this.chain = docRow.chain ?? EMPTY;
        this.chainRecords = new Map(
          ((chainReq.result as ChainRow[]) ?? []).map((r) => [r.end, r.chain]),
        );
        resolve();
      };
      tx.onerror = () => reject(tx.error);
      tx.onabort = () => reject(tx.error ?? new Error("idb load aborted"));
    });
  }

  // ---------- host-facing ----------

  /** This browser's stable Loro peer id for the doc, for
   *  `Doc.createWithPeer` / `Doc.emptyWithPeer`. It lives on the `docs`
   *  row: minted with it, wiped with it (`wipe`), so a doc that comes
   *  back after its local copy was dropped starts on a new peer and
   *  cannot re-mint op ids the old one already used.
   *
   *  Binding a doc to it is only safe for the one live instance of the
   *  doc in this browser (today: the tab holding the single-tab Web
   *  Lock). Two live docs on one peer mint duplicate `(peer, counter)`
   *  op ids — unrecoverable. No lock → use a random peer instead, and
   *  call `detachChain`. */
  peerId(): bigint {
    return BigInt(`0x${this.peerIdHex}`);
  }

  /** For a session whose doc does not write under the stored peer (a
   *  tab without the single-tab lock, on a random peer). The stored
   *  chain is the stored peer's: such a session starts from an empty
   *  chain and keeps its own chain values in memory only, so it can
   *  never overwrite the head or the records of the peer that owns
   *  them. Call before `bootRows`. */
  detachChain(): void {
    if (!this.persistChain) return;
    this.persistChain = false;
    this.storedChainEnd = this.chainEnd;
    this.storedChain = this.chain;
    this.chainEnd = 0;
    this.chain = EMPTY;
    this.chainRecords = new Map();
  }

  /** Snapshot + post-snapshot WAL rows for boot, plus the persisted
   *  state the replica seeds from. Read straight from the mirror loaded
   *  by `open()`. */
  bootRows(): ReplicaBootRows {
    // Replay every surviving row: `writeSnapshot` already pruned the
    // prefix the snapshot contains.
    const replay = this.ops
      .slice()
      .sort((a, b) => a.localSeq - b.localSeq)
      .map((o) => ({ ciphertext: o.ciphertext, nonce: o.nonce }));
    const walBytes = this.ops.reduce(
      (n, o) => n + o.ciphertext.length + o.nonce.length,
      0,
    );
    return {
      snapshot: this.snapshot
        ? { ciphertext: this.snapshot.ciphertext, nonce: this.snapshot.nonce }
        : null,
      replay,
      lastLocalSeq: this.nextLocalSeq,
      serverKnownVv: this.serverKnownVv,
      peerChains: this.peerChains,
      chainEnd: this.chainEnd,
      chain: this.chain,
      walBytes,
    };
  }

  /** Resolves once every IDB write queued so far has settled. */
  whenFlushed(): Promise<void> {
    return this.flushChain;
  }

  /** Register the host's durability hook: called with a local batch's
   *  `localSeq` once the IDB transaction holding it, and every write
   *  queued before it, has committed. The host passes it straight to
   *  `replica.notifyWalDurable` and pumps the outbox; until then the
   *  replica pushes none of that batch's ops. Not called again after a
   *  queued write has failed. */
  setOnLocalWalDurable(cb: ((localSeq: number) => void) | null): void {
    this.onLocalWalDurable = cb;
  }

  // ---------- synchronous LocalStorage surface (called from wasm) ----------

  appendLocalWal(
    ciphertext: Uint8Array,
    nonce: Uint8Array,
    chainEnd: number,
    chain: Uint8Array,
  ): number {
    const localSeq = ++this.nextLocalSeq;
    const row: OpRow = {
      docId: this.docId,
      localSeq,
      ciphertext: copyBytes(ciphertext),
      nonce: copyBytes(nonce),
      createdAt: Date.now(),
    };
    this.ops.push(toMirror(row));
    const record = this.setChainHead(chainEnd, chain);
    const docRow = this.docRow();
    const persistChain = this.persistChain;
    // One transaction: the batch, the chain head over it and the kept
    // record of that head commit or roll back together.
    this.enqueue(
      [STORE_OPS, STORE_DOCS, STORE_CHAIN],
      (tx) => {
        tx.objectStore(STORE_OPS).put(row);
        if (persistChain) {
          tx.objectStore(STORE_DOCS).put(docRow);
          tx.objectStore(STORE_CHAIN).put(record);
        }
      },
      () => this.onLocalWalDurable?.(localSeq),
    );
    return localSeq;
  }

  appendRemoteWal(ciphertext: Uint8Array, nonce: Uint8Array): number {
    const localSeq = ++this.nextLocalSeq;
    const row: OpRow = {
      docId: this.docId,
      localSeq,
      ciphertext: copyBytes(ciphertext),
      nonce: copyBytes(nonce),
      createdAt: Date.now(),
    };
    this.ops.push(toMirror(row));
    this.enqueuePut(STORE_OPS, row);
    return localSeq;
  }

  writeSnapshot(cutoff: number, ciphertext: Uint8Array, nonce: Uint8Array): void {
    // High-water is the local counter, not the cutoff — pruning may
    // delete the row carrying the current max localSeq, so stamp the
    // counter to keep future appends monotonic.
    this.snapshot = {
      docId: this.docId,
      upToLocalSeq: this.nextLocalSeq,
      ciphertext: copyBytes(ciphertext),
      nonce: copyBytes(nonce),
      createdAt: Date.now(),
    };
    // Prune the folded prefix unconditionally — the full-history
    // snapshot provably contains every row at or below the cutoff,
    // including unsent local ops (upload is VV-derived, not
    // row-derived). Rows appended after the cutoff survive, and so
    // does everything else: the sync state, the chain head and every
    // chain record.
    const pruned = this.ops.filter((o) => o.localSeq <= cutoff);
    this.ops = this.ops.filter((o) => o.localSeq > cutoff);
    const snap = this.snapshot;
    const docId = this.docId;
    this.enqueue([STORE_OPS, STORE_SNAPSHOTS], (tx) => {
      tx.objectStore(STORE_SNAPSHOTS).put(snap);
      const ops = tx.objectStore(STORE_OPS);
      for (const o of pruned) ops.delete([docId, o.localSeq]);
    });
  }

  writeSyncState(serverKnownVv: Uint8Array, peerChains: Uint8Array): void {
    this.serverKnownVv = copyBytes(serverKnownVv);
    this.peerChains = copyBytes(peerChains);
    this.enqueuePut(STORE_DOCS, this.docRow());
  }

  chainAt(end: number): Uint8Array | undefined {
    return this.chainRecords.get(end);
  }

  adoptChain(end: number, chain: Uint8Array): void {
    const record = this.setChainHead(end, chain);
    if (!this.persistChain) return;
    const docRow = this.docRow();
    // One transaction: the head and its record.
    this.enqueue([STORE_DOCS, STORE_CHAIN], (tx) => {
      tx.objectStore(STORE_DOCS).put(docRow);
      tx.objectStore(STORE_CHAIN).put(record);
    });
  }

  // ---------- IDB flush plumbing ----------

  /** Move the mirror's chain head and record it; returns the record. */
  private setChainHead(end: number, chain: Uint8Array): ChainRow {
    const value = copyBytes(chain);
    this.chainEnd = end;
    this.chain = value;
    this.chainRecords.set(end, value);
    return { docId: this.docId, end, chain: value };
  }

  /** The doc row as the mirror stands. For a session detached from the
   *  stored chain (`detachChain`) the row keeps the stored peer's head
   *  as loaded: the session's own head lives in the mirror only. */
  private docRow(): DocRow {
    const row: DocRow = {
      id: this.docId,
      createdAt: this.docCreatedAt,
      peerIdHex: this.peerIdHex,
      chainEnd: this.persistChain ? this.chainEnd : this.storedChainEnd,
    };
    const chain = this.persistChain ? this.chain : this.storedChain;
    if (chain.length > 0) row.chain = chain;
    if (this.serverKnownVv.length > 0) row.serverKnownVv = this.serverKnownVv;
    if (this.peerChains.length > 0) row.peerChains = this.peerChains;
    return row;
  }

  private enqueuePut(store: string, value: unknown): void {
    this.enqueue([store], (tx) => {
      tx.objectStore(store).put(value);
    });
  }

  private enqueue(
    stores: string[],
    body: (tx: IDBTransaction) => void,
    committed?: () => void,
  ): void {
    this.flushChain = this.flushChain
      .then(
        () =>
          new Promise<void>((resolve, reject) => {
            const tx = this.db.transaction(stores, "readwrite");
            body(tx);
            tx.oncomplete = () => resolve();
            tx.onerror = () => reject(tx.error);
            tx.onabort = () => reject(tx.error ?? new Error("idb tx aborted"));
          }),
      )
      .then(
        () => {
          if (this.writeFailed || !committed) return;
          try {
            committed();
          } catch (e) {
            // The write itself landed; a throwing hook must not poison
            // the chain.
            console.error("[idb-storage] durability hook failed:", e);
          }
        },
        (e) => {
          // Every write after this one may still land, but none of
          // them can vouch for this one: local batches stop being
          // reported durable, so the replica stops pushing.
          this.writeFailed = true;
          console.error("[idb-storage] flush failed:", e);
        },
      );
  }
}

function toMirror(row: OpRow): MirrorOp {
  return {
    localSeq: row.localSeq,
    ciphertext: row.ciphertext,
    nonce: row.nonce,
    createdAt: row.createdAt,
  };
}
