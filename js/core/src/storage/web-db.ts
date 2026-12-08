// The web client's IndexedDB schema — one database, every store.
//
// All persistent-at-rest browser state for monoplan lives in the single
// `monoplan-web` database. Two layers share it:
//
//   Config plane (small, stable):
//     - `vault`  store  — wrapped DEK            (`dek-vault.ts`)
//     - `device` store  — device identity + `lastSyncAt` (`device-store.ts`)
//     - `prefs`  store  — per-account UI preferences (`@monoplan/web`)
//
//   Replica data plane (high-churn op log): the web implementation of
//   the Rust `LocalStorage` trait (`core/src/storage.rs`), consumed by
//   `idb-storage.ts`:
//     - `docs`      store: one row per doc; the peer id, what the server
//                          is believed to hold, and the chain head
//     - `ops`       store: the crash-recovery WAL keyed `(docId, localSeq)`
//     - `snapshots` store: one local Loro snapshot per doc
//     - `chain`     store: the chain value at the end of every saved
//                          batch of own ops, keyed `(docId, end)`; kept
//                          for good (`spec/sync-protocol.md` "Fork check")
//
// The two layers can't share an IDB transaction across *databases*, so
// they live in one database here: a single version line, a single
// `onupgradeneeded`, and the option of an atomic write spanning both
// planes if we ever need it. This module is the single source of truth
// for the schema; every caller goes through `openMonoplanDb()`.

const DB_NAME = "monoplan-web";
// v1 to v11 built up the config stores and several generations of the
// data plane (an op log on OPFS, a separate `monoplan-engine` database,
// server-seq cursors and a durable in-flight push). v12 is the cutover
// to sync by version vector (`spec/sync-protocol.md`): the data-plane
// stores are dropped and recreated in the shape below, and what they
// held is discarded. A signed-in device pulls its docs again, each under
// a peer id minted with its new `docs` row. The config stores are left
// as they are.
const DB_VERSION = 12;
/** The version at which the data plane took its current shape. An
 *  upgrade from anything older drops and recreates it. */
const DATA_PLANE_VERSION = 12;

// Config-plane stores.
export const STORE_VAULT = "vault";
export const STORE_DEVICE = "device";
export const STORE_PREFS = "prefs";

// Replica-data-plane stores.
export const STORE_DOCS = "docs";
export const STORE_OPS = "ops";
export const STORE_SNAPSHOTS = "snapshots";
export const STORE_CHAIN = "chain";
const DATA_PLANE_STORES = [STORE_DOCS, STORE_OPS, STORE_SNAPSHOTS, STORE_CHAIN];

// Retired stores, deleted on upgrade if present: the pre-v7 oplog/OPFS
// `snapshot_meta`, the v10 `peer_slots` and the v9 to v11 `inflight`
// (the durable in-flight push, which sync by version vector has no use
// for).
const LEGACY_STORES = ["snapshot_meta", "peer_slots", "inflight"];

// The retired separate replica database (v7 only). Deleted best-effort
// after the consolidated DB opens so it doesn't linger as an orphan.
const RETIRED_ENGINE_DB = "monoplan-engine";

/** One WAL row in the replica `ops` store: a batch of this device's
 *  own ops, or a blob the server delivered. Pure crash recovery: pruned
 *  whenever a snapshot contains it. What needs uploading is derived
 *  from `serverKnownVv`, never from these rows. */
export interface OpRow {
  docId: string;
  localSeq: number;
  ciphertext: Uint8Array;
  nonce: Uint8Array;
  createdAt: number;
}

export interface SnapshotRow {
  docId: string;
  upToLocalSeq: number;
  ciphertext: Uint8Array;
  nonce: Uint8Array;
  createdAt: number;
}

/** One row in the `docs` store. */
export interface DocRow {
  id: string;
  createdAt: number;
  /** This browser's Loro peer id in this doc: the u64 as 16 lowercase
   *  hex digits (IDB numbers can't hold a u64). Minted when the row is
   *  created and gone when the row is, so the peer never outlives the
   *  local history it wrote (`spec/peer-id-plan.md`). */
  peerIdHex: string;
  /** What this device believes the server holds, with each peer's
   *  chain value there. Opaque bytes the replica wrote; absent until
   *  the doc has synced. An older value is still a lower bound, so it
   *  is not written atomically with anything. */
  serverKnownVv?: Uint8Array;
  /** The latest chain value seen from the server for each other peer.
   *  Opaque bytes the replica wrote, replaced together with
   *  `serverKnownVv`. */
  peerChains?: Uint8Array;
  /** The chain head: the chain over this device's own ops stands at
   *  `chainEnd` ops with the 16-byte value `chain`. Written in the
   *  transaction that appends the batch it covers, so the two roll back
   *  together. `chainEnd` 0 with no `chain` is a peer that has written
   *  nothing. */
  chainEnd: number;
  chain?: Uint8Array;
}

/** One kept chain record (`chain` store, keyed `(docId, end)`): the
 *  chain value at exactly `end` own ops. Written with the batch that
 *  ends there (or when a head is adopted from the server) and never
 *  pruned, not by a snapshot either: after a lost ack or a server
 *  rewind the server may stand at any push end this device ever made. */
export interface ChainRow {
  docId: string;
  end: number;
  chain: Uint8Array;
}

let cached: Promise<IDBDatabase> | null = null;
let cleanedUpRetiredDb = false;

/**
 * Open (or return the cached) `monoplan-web` database with every known
 * store materialised. The handle is shared across modules in the same
 * tab; a `versionchange` event from a peer tab triggering an upgrade
 * closes our handle and clears the cache so the next call opens a fresh
 * one.
 */
export function openMonoplanDb(): Promise<IDBDatabase> {
  if (!cached) {
    cached = openOnce().then((db) => {
      db.onversionchange = () => {
        db.close();
        cached = null;
      };
      dropRetiredEngineDb();
      return db;
    });
  }
  return cached;
}

function openOnce(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION);
    req.onupgradeneeded = (ev) => {
      const db = req.result;
      // Hard cutover: an upgrade from before the current data plane
      // drops its stores whole, whatever shape they had, and they are
      // recreated below. From `DATA_PLANE_VERSION` on they MUST survive
      // upgrades.
      const dropDataPlane = ev.oldVersion < DATA_PLANE_VERSION;
      for (const name of dropDataPlane
        ? [...LEGACY_STORES, ...DATA_PLANE_STORES]
        : LEGACY_STORES) {
        if (db.objectStoreNames.contains(name)) {
          db.deleteObjectStore(name);
        }
      }
      // Config-plane stores — each created only if missing so a DB at
      // any prior version converges to the current shape.
      if (!db.objectStoreNames.contains(STORE_VAULT)) {
        db.createObjectStore(STORE_VAULT);
      }
      if (!db.objectStoreNames.contains(STORE_DEVICE)) {
        // Device config keyed per account — devices belong to accounts,
        // not docs (one account, possibly many docs). The device row
        // carries `primaryDocId` as a field so it points at the
        // account's Home doc without needing a separate lookup.
        db.createObjectStore(STORE_DEVICE, { keyPath: "account_id" });
      }
      if (!db.objectStoreNames.contains(STORE_PREFS)) {
        // UI preferences keyed per account, deliberately separate from
        // `device` so view-change writes don't churn the device row
        // and vice versa.
        db.createObjectStore(STORE_PREFS, { keyPath: "account_id" });
      }
      // Replica-data-plane stores. The logical model mirrors
      // `SqliteStorage` (CLI): one `docs` row per doc, a WAL (`ops`)
      // keyed by `(docId, localSeq)`, one `snapshots` row per doc, and
      // the kept chain records keyed by `(docId, end)`.
      if (!db.objectStoreNames.contains(STORE_DOCS)) {
        db.createObjectStore(STORE_DOCS, { keyPath: "id" });
      }
      if (!db.objectStoreNames.contains(STORE_OPS)) {
        db.createObjectStore(STORE_OPS, { keyPath: ["docId", "localSeq"] });
      }
      if (!db.objectStoreNames.contains(STORE_SNAPSHOTS)) {
        db.createObjectStore(STORE_SNAPSHOTS, { keyPath: "docId" });
      }
      if (!db.objectStoreNames.contains(STORE_CHAIN)) {
        db.createObjectStore(STORE_CHAIN, { keyPath: ["docId", "end"] });
      }
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
    req.onblocked = () =>
      reject(new Error("monoplan-web open blocked by another tab"));
  });
}

/** Empty every store in the database: every doc's local copy (its
 *  peer id included, which lives on the `docs` row), and the vault,
 *  device and prefs rows of every account. The user's sign-out. One
 *  transaction, so a crash leaves either all of it or none. Clears
 *  rather than `deleteDatabase`, which the open handle (ours, cached)
 *  would block. */
export async function wipeMonoplanDb(): Promise<void> {
  const db = await openMonoplanDb();
  const names = [...db.objectStoreNames];
  if (names.length === 0) return;
  await new Promise<void>((resolve, reject) => {
    const tx = db.transaction(names, "readwrite");
    for (const name of names) tx.objectStore(name).clear();
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
    tx.onabort = () => reject(tx.error ?? new Error("wipe tx aborted"));
  });
}

/** Best-effort, once-per-session cleanup of the retired `monoplan-engine`
 *  database (the v7-only separate op-log DB, now folded into
 *  `monoplan-web`). Fire-and-forget: a peer tab on old code may block the
 *  delete, in which case it lands when that tab closes; either way boot
 *  never waits on it. */
function dropRetiredEngineDb(): void {
  if (cleanedUpRetiredDb) return;
  cleanedUpRetiredDb = true;
  try {
    indexedDB.deleteDatabase(RETIRED_ENGINE_DB);
  } catch {
    // Ignore — orphan DB is harmless, just untidy.
  }
}

/** Test-seam: forget the cached handle so a fresh `openMonoplanDb`
 *  re-acquires it. Don't use in product code. */
export function _resetMonoplanDbForTests(): void {
  cached = null;
}
