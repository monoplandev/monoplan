// `IdbStorage` against an in-memory IndexedDB (`fake-idb.ts`): the
// parts of the web's local store that the mirror-only double in
// `replica-storage.test.ts` cannot see. What reaches the disc, in which
// transaction, what a reopen reads back, when a local batch is reported
// durable, and what the schema upgrade and the wipes do.

import { beforeEach, describe, expect, test } from "bun:test";
import { decode, encode } from "@msgpack/msgpack";

import { Dek, Doc, EncryptedBlob, Replica } from "../wasm/monoplan_core_web.js";
import type { ReplicaStorage } from "../wasm/monoplan_core_web.js";
import { IdbStorage } from "../src/storage/idb-storage.ts";
import {
  _resetMonoplanDbForTests,
  openMonoplanDb,
  wipeMonoplanDb,
} from "../src/storage/web-db.ts";
import { type FakeIndexedDb, installFakeIndexedDb } from "./fake-idb.ts";

const DB = "monoplan-web";
const LIST_MAIN = "inbox";
const DOC_ID = "00000000-0000-0000-0000-000000000000";
const OTHER_DOC_ID = "11111111-2222-7333-8444-555555555555";
const DOC_ID_BYTES = new Uint8Array(16);

let idb: FakeIndexedDb;
beforeEach(() => {
  idb = installFakeIndexedDb();
  _resetMonoplanDbForTests();
});

const bytes = (n: number, fill: number): Uint8Array => new Uint8Array(n).fill(fill);
const chainOf = (fill: number): Uint8Array => bytes(16, fill);

const enc = (v: unknown): Uint8Array => encode(v, { useBigInt64: true });
const dec = (b: Uint8Array): unknown => decode(b, { useBigInt64: true });

/** A replica over `storage`, as the web boot builds one: the doc under
 *  the stored peer, replayed from the store, seeded with its state. */
function bootReplica(storage: IdbStorage, dek: Dek): Replica {
  const rows = storage.bootRows();
  const doc = Doc.emptyWithPeer(storage.peerId());
  const open = (b: { nonce: Uint8Array; ciphertext: Uint8Array }) =>
    dek.open(new EncryptedBlob(b.nonce, b.ciphertext));
  if (rows.snapshot) doc.replayOplogUpdate(open(rows.snapshot));
  for (const r of rows.replay) doc.replayOplogUpdate(open(r));
  doc.finishOplogReplay();
  doc.markPersisted();
  const replica = new Replica(doc, DOC_ID, dek.clone(), storage as unknown as ReplicaStorage);
  replica.seedBoot(
    rows.lastLocalSeq,
    rows.replay.length,
    rows.walBytes,
    rows.serverKnownVv,
    rows.peerChains,
    rows.chainEnd,
    rows.chain,
  );
  return replica;
}

/** OpenDoc → DocOpened → Pull → an empty reply from a server that
 *  holds nothing. */
function goOnline(replica: Replica): void {
  replica.handleConnected();
  replica.popOutbox(); // OpenDoc
  replica.handleServerBytes(enc({ type: "DocOpened", doc_id: DOC_ID_BYTES, epoch: 0 }));
  replica.popOutbox(); // Pull
  replica.handleServerBytes(
    enc({ type: "UpdatesBatch", doc_id: DOC_ID_BYTES, rows: [], complete: true, sv: [] }),
  );
}

function itemTexts(replica: Replica): string[] {
  return (JSON.parse(replica.itemsInListJson(LIST_MAIN, false)) as { text: string }[]).map(
    (i) => i.text,
  );
}

describe("IdbStorage", () => {
  test("a fresh doc gets a row with a peer id and an empty chain", async () => {
    const storage = await IdbStorage.open(DOC_ID);
    const rows = storage.bootRows();
    expect(rows.snapshot).toBeNull();
    expect(rows.replay).toEqual([]);
    expect(rows.lastLocalSeq).toBe(0);
    expect(rows.serverKnownVv.length).toBe(0);
    expect(rows.peerChains.length).toBe(0);
    expect(rows.chainEnd).toBe(0);
    expect(rows.chain.length).toBe(0);
    const docs = idb.dump(DB, "docs") as { id: string; peerIdHex: string; chainEnd: number }[];
    expect(docs.length).toBe(1);
    expect(docs[0]!.id).toBe(DOC_ID);
    expect(docs[0]!.peerIdHex).toMatch(/^[0-9a-f]{16}$/);
    expect(docs[0]!.chainEnd).toBe(0);
    // The same peer on every later open.
    expect((await IdbStorage.open(DOC_ID)).peerId()).toBe(storage.peerId());
  });

  test("a local batch, its chain head and its record are one transaction, and survive a reopen", async () => {
    const dek = Dek.generate();
    const storage = await IdbStorage.open(DOC_ID);
    const replica = bootReplica(storage, dek);
    idb.commits = [];

    replica.addItem(LIST_MAIN, "kept");
    expect(replica.captureLocalOps()).toBe(1);
    replica.addItem(LIST_MAIN, "kept too");
    expect(replica.captureLocalOps()).toBe(2);
    await storage.whenFlushed();

    // Each batch: the WAL row, the doc row (the head) and the chain
    // record, together.
    expect(idb.commits.length).toBe(2);
    for (const writes of idb.commits) {
      expect(writes.map((w) => `${w.op} ${w.store}`).sort()).toEqual([
        "put chain",
        "put docs",
        "put ops",
      ]);
    }
    const records = idb.dump(DB, "chain") as { docId: string; end: number; chain: Uint8Array }[];
    expect(records.length).toBe(2);
    const head = (idb.dump(DB, "docs") as { chainEnd: number; chain: Uint8Array }[])[0]!;
    expect(head.chainEnd).toBe(records[1]!.end);
    expect(head.chain).toEqual(records[1]!.chain);
    expect(head.chain.length).toBe(16);

    // Reopen: a new mirror, read from the disc.
    const reopened = await IdbStorage.open(DOC_ID);
    const rows = reopened.bootRows();
    expect(rows.replay.length).toBe(2);
    expect(rows.lastLocalSeq).toBe(2);
    expect(rows.chainEnd).toBe(head.chainEnd);
    expect(rows.chain).toEqual(head.chain);
    for (const r of records) expect(reopened.chainAt(r.end)).toEqual(r.chain);
    expect(reopened.chainAt(records[1]!.end + 1)).toBeUndefined();
    // And the replica rebuilt from it holds the ops under the same peer.
    const again = bootReplica(reopened, dek);
    expect(itemTexts(again).sort()).toEqual(["kept", "kept too"]);
    expect(again.hasUncapturedOps()).toBe(false);
  });

  test("the durability hook fires once the batch's transaction has committed, and only then is it pushed", async () => {
    const dek = Dek.generate();
    const storage = await IdbStorage.open(DOC_ID);
    const replica = bootReplica(storage, dek);
    const durable: number[] = [];
    storage.setOnLocalWalDurable((seq) => {
      durable.push(seq);
      replica.notifyWalDurable(seq);
    });
    goOnline(replica);

    replica.addItem(LIST_MAIN, "to push");
    const seq = replica.captureLocalOps();
    replica.flush();
    // In the mirror, not on disc: no hook yet, nothing on the wire.
    expect(durable).toEqual([]);
    expect(idb.dump(DB, "ops")).toEqual([]);
    expect(replica.popOutbox()).toBeUndefined();

    await storage.whenFlushed();
    expect(durable).toEqual([seq!]);
    expect(idb.dump(DB, "ops").length).toBe(1);
    const frame = dec(replica.popOutbox()!) as { type: string; spans: { end: number }[] };
    expect(frame.type).toBe("PushUpdates");
    expect(frame.spans[0]!.end).toBe(storage.bootRows().chainEnd);
  });

  test("a failed write takes the batch and its chain value back together, and durability stops", async () => {
    const dek = Dek.generate();
    const storage = await IdbStorage.open(DOC_ID);
    const replica = bootReplica(storage, dek);
    const durable: number[] = [];
    storage.setOnLocalWalDurable((seq) => durable.push(seq));
    const logged: unknown[] = [];
    const realError = console.error;
    console.error = (...args: unknown[]) => void logged.push(args);
    try {
      replica.addItem(LIST_MAIN, "first");
      replica.captureLocalOps();
      await storage.whenFlushed();
      expect(durable).toEqual([1]);

      idb.failNextWrite();
      replica.addItem(LIST_MAIN, "lost");
      replica.captureLocalOps();
      await storage.whenFlushed();
      // The later batch does land, but it cannot vouch for the lost one.
      replica.addItem(LIST_MAIN, "after");
      replica.captureLocalOps();
      await storage.whenFlushed();
    } finally {
      console.error = realError;
    }
    expect(logged.length).toBe(1);
    expect(durable).toEqual([1]);

    // On disc: batches 1 and 3. The lost batch left no WAL row, no
    // chain record, and at the moment it failed the head was the first
    // batch's (the third then moved it on).
    const ops = idb.dump(DB, "ops") as { localSeq: number }[];
    expect(ops.map((o) => o.localSeq)).toEqual([1, 3]);
    expect(idb.dump(DB, "chain").length).toBe(2);
  });

  test("a rolled-back batch leaves the stored head where it was", async () => {
    const storage = await IdbStorage.open(DOC_ID);
    storage.appendLocalWal(bytes(8, 1), bytes(12, 1), 2, chainOf(0xa));
    await storage.whenFlushed();
    const realError = console.error;
    console.error = () => {};
    try {
      idb.failNextWrite();
      storage.appendLocalWal(bytes(8, 2), bytes(12, 2), 5, chainOf(0xb));
      await storage.whenFlushed();
    } finally {
      console.error = realError;
    }
    const reopened = await IdbStorage.open(DOC_ID);
    const rows = reopened.bootRows();
    expect(rows.replay.length).toBe(1);
    expect(rows.chainEnd).toBe(2);
    expect(rows.chain).toEqual(chainOf(0xa));
    expect(reopened.chainAt(2)).toEqual(chainOf(0xa));
    expect(reopened.chainAt(5)).toBeUndefined();
  });

  test("a snapshot prunes the WAL prefix and nothing else", async () => {
    const storage = await IdbStorage.open(DOC_ID);
    expect(storage.appendLocalWal(bytes(8, 1), bytes(12, 1), 1, chainOf(1))).toBe(1);
    // Remote rows share the counter and leave the chain alone.
    expect(storage.appendRemoteWal(bytes(8, 9), bytes(12, 9))).toBe(2);
    expect(storage.appendLocalWal(bytes(8, 3), bytes(12, 3), 3, chainOf(3))).toBe(3);
    storage.writeSyncState(bytes(5, 0x51), bytes(6, 0x52));
    storage.writeSnapshot(2, bytes(20, 0xff), bytes(12, 0xff));
    await storage.whenFlushed();

    const reopened = await IdbStorage.open(DOC_ID);
    const rows = reopened.bootRows();
    expect(rows.snapshot!.ciphertext).toEqual(bytes(20, 0xff));
    expect(rows.replay.length).toBe(1);
    expect(rows.replay[0]!.ciphertext).toEqual(bytes(8, 3));
    // The counter carries on past the pruned rows.
    expect(rows.lastLocalSeq).toBe(3);
    expect(reopened.appendRemoteWal(bytes(8, 4), bytes(12, 4))).toBe(4);
    expect(rows.serverKnownVv).toEqual(bytes(5, 0x51));
    expect(rows.peerChains).toEqual(bytes(6, 0x52));
    expect(rows.chainEnd).toBe(3);
    expect(rows.chain).toEqual(chainOf(3));
    expect(reopened.chainAt(1)).toEqual(chainOf(1));
    expect(reopened.chainAt(3)).toEqual(chainOf(3));
    expect(rows.walBytes).toBe(20);

    // A fold of everything keeps the high-water too.
    reopened.writeSnapshot(4, bytes(20, 0xee), bytes(12, 0xee));
    await reopened.whenFlushed();
    const folded = (await IdbStorage.open(DOC_ID)).bootRows();
    expect(folded.replay).toEqual([]);
    expect(folded.lastLocalSeq).toBe(4);
    expect(folded.chainEnd).toBe(3);
  });

  test("an adopted chain head is stored with its record, in one transaction", async () => {
    const storage = await IdbStorage.open(DOC_ID);
    idb.commits = [];
    storage.adoptChain(9, chainOf(9));
    expect(storage.chainAt(9)).toEqual(chainOf(9));
    await storage.whenFlushed();
    expect(idb.commits.map((w) => w.map((x) => `${x.op} ${x.store}`).sort())).toEqual([
      ["put chain", "put docs"],
    ]);
    const reopened = await IdbStorage.open(DOC_ID);
    expect(reopened.bootRows().chainEnd).toBe(9);
    expect(reopened.bootRows().chain).toEqual(chainOf(9));
    expect(reopened.chainAt(9)).toEqual(chainOf(9));
  });

  test("rewriting the sync state keeps the peer id and the chain head", async () => {
    const storage = await IdbStorage.open(DOC_ID);
    const peer = storage.peerId();
    storage.appendLocalWal(bytes(8, 1), bytes(12, 1), 4, chainOf(4));
    storage.writeSyncState(bytes(3, 1), bytes(3, 2));
    storage.writeSyncState(bytes(4, 3), new Uint8Array(0));
    await storage.whenFlushed();
    const reopened = await IdbStorage.open(DOC_ID);
    expect(reopened.peerId()).toBe(peer);
    const rows = reopened.bootRows();
    expect(rows.serverKnownVv).toEqual(bytes(4, 3));
    expect(rows.peerChains.length).toBe(0);
    expect(rows.chainEnd).toBe(4);
    expect(rows.chain).toEqual(chainOf(4));
  });

  test("wipe drops the doc's rows, chain records included, and only that doc's", async () => {
    const a = await IdbStorage.open(DOC_ID);
    const b = await IdbStorage.open(OTHER_DOC_ID);
    const peerA = a.peerId();
    for (const s of [a, b]) {
      s.appendLocalWal(bytes(8, 1), bytes(12, 1), 1, chainOf(1));
      s.appendLocalWal(bytes(8, 2), bytes(12, 2), 2, chainOf(2));
      s.writeSnapshot(1, bytes(20, 7), bytes(12, 7));
      s.writeSyncState(bytes(3, 1), bytes(3, 2));
    }
    await Promise.all([a.whenFlushed(), b.whenFlushed()]);
    expect(idb.dump(DB, "chain").length).toBe(4);

    await IdbStorage.wipe(DOC_ID);
    const left = (store: string) =>
      (idb.dump(DB, store) as { docId?: string; id?: string }[]).map((r) => r.docId ?? r.id);
    expect(left("docs")).toEqual([OTHER_DOC_ID]);
    expect(left("ops")).toEqual([OTHER_DOC_ID]);
    expect(left("snapshots")).toEqual([OTHER_DOC_ID]);
    expect(left("chain")).toEqual([OTHER_DOC_ID, OTHER_DOC_ID]);

    // The doc coming back starts from nothing, on a new peer.
    const back = await IdbStorage.open(DOC_ID);
    expect(back.peerId()).not.toBe(peerA);
    expect(back.bootRows().chainEnd).toBe(0);
    expect(back.chainAt(1)).toBeUndefined();
    expect(back.chainAt(2)).toBeUndefined();
    // The other doc is as it was.
    const other = await IdbStorage.open(OTHER_DOC_ID);
    expect(other.bootRows().chainEnd).toBe(2);
    expect(other.chainAt(1)).toEqual(chainOf(1));
  });

  test("the sign-out wipe empties every store", async () => {
    const storage = await IdbStorage.open(DOC_ID);
    storage.appendLocalWal(bytes(8, 1), bytes(12, 1), 1, chainOf(1));
    await storage.whenFlushed();
    await wipeMonoplanDb();
    for (const store of idb.storeNames(DB)) expect(idb.dump(DB, store)).toEqual([]);
    expect((await IdbStorage.open(DOC_ID)).chainAt(1)).toBeUndefined();
  });

  test("a session off the stored peer never writes chain state", async () => {
    const owner = await IdbStorage.open(DOC_ID);
    owner.appendLocalWal(bytes(8, 1), bytes(12, 1), 6, chainOf(6));
    await owner.whenFlushed();

    // A tab without the single-tab lock: its doc runs on a random peer.
    const guest = await IdbStorage.open(DOC_ID);
    guest.detachChain();
    expect(guest.bootRows().chainEnd).toBe(0);
    expect(guest.bootRows().chain.length).toBe(0);
    expect(guest.chainAt(6)).toBeUndefined();
    // Its own chain works for the session, from the mirror.
    const durable: number[] = [];
    guest.setOnLocalWalDurable((seq) => durable.push(seq));
    const seq = guest.appendLocalWal(bytes(8, 2), bytes(12, 2), 3, chainOf(0x33));
    guest.adoptChain(4, chainOf(0x44));
    guest.writeSyncState(bytes(3, 1), bytes(3, 2));
    expect(guest.chainAt(3)).toEqual(chainOf(0x33));
    expect(guest.chainAt(4)).toEqual(chainOf(0x44));
    await guest.whenFlushed();
    expect(durable).toEqual([seq]);

    // On disc: the guest's WAL row and sync state, and the owner's
    // chain exactly as it was.
    const after = await IdbStorage.open(DOC_ID);
    const rows = after.bootRows();
    expect(rows.replay.length).toBe(2);
    expect(rows.serverKnownVv).toEqual(bytes(3, 1));
    expect(rows.chainEnd).toBe(6);
    expect(rows.chain).toEqual(chainOf(6));
    expect(after.chainAt(6)).toEqual(chainOf(6));
    expect(after.chainAt(3)).toBeUndefined();
    expect(after.chainAt(4)).toBeUndefined();
  });
});

describe("monoplan-web schema", () => {
  test("a fresh database has the config stores and the data plane", async () => {
    await openMonoplanDb();
    expect(idb.storeNames(DB)).toEqual([
      "chain",
      "device",
      "docs",
      "ops",
      "prefs",
      "snapshots",
      "vault",
    ]);
  });

  test("upgrading from v11 drops the old data plane and keeps the config stores", async () => {
    // A v11 database, as the previous build left it.
    await new Promise<void>((resolve) => {
      const req = idb.open(DB, 11);
      req.onupgradeneeded = () => {
        const db = req.result;
        db.createObjectStore("vault");
        db.createObjectStore("device", { keyPath: "account_id" });
        db.createObjectStore("prefs", { keyPath: "account_id" });
        db.createObjectStore("docs", { keyPath: "id" });
        db.createObjectStore("ops", { keyPath: ["docId", "localSeq"] }).createIndex();
        db.createObjectStore("snapshots", { keyPath: "docId" });
        db.createObjectStore("inflight", { keyPath: "docId" });
      };
      req.onsuccess = () => {
        const tx = req.result.transaction(
          ["vault", "device", "prefs", "docs", "ops", "snapshots", "inflight"],
          "readwrite",
        );
        tx.objectStore("vault").put({ wrapped: bytes(4, 1) }, "session");
        tx.objectStore("device").put({ account_id: "acct", deviceId: "dev" });
        tx.objectStore("prefs").put({ account_id: "acct", theme: "dark" });
        tx.objectStore("docs").put({
          id: DOC_ID,
          createdAt: 1,
          lastAckedServerSeq: 41,
          peerIdHex: "00000000000000aa",
        });
        tx.objectStore("ops").put({ docId: DOC_ID, localSeq: 1, serverSeq: 41 });
        tx.objectStore("snapshots").put({ docId: DOC_ID, upToLocalSeq: 1 });
        tx.objectStore("inflight").put({ docId: DOC_ID, pushId: "ab" });
        tx.oncomplete = () => resolve();
      };
    });

    const storage = await IdbStorage.open(DOC_ID);
    expect(idb.storeNames(DB)).toEqual([
      "chain",
      "device",
      "docs",
      "ops",
      "prefs",
      "snapshots",
      "vault",
    ]);
    // Config plane untouched.
    expect(idb.dump(DB, "vault")).toEqual([{ wrapped: bytes(4, 1) }]);
    expect(idb.dump(DB, "device")).toEqual([{ account_id: "acct", deviceId: "dev" }]);
    expect(idb.dump(DB, "prefs")).toEqual([{ account_id: "acct", theme: "dark" }]);
    // Data plane discarded: the doc starts from nothing, on a new peer.
    expect(idb.dump(DB, "ops")).toEqual([]);
    expect(idb.dump(DB, "snapshots")).toEqual([]);
    expect(idb.dump(DB, "chain")).toEqual([]);
    const rows = storage.bootRows();
    expect(rows.snapshot).toBeNull();
    expect(rows.replay).toEqual([]);
    expect(rows.lastLocalSeq).toBe(0);
    expect(storage.peerId()).not.toBe(0xaan);
    const docs = idb.dump(DB, "docs") as Record<string, unknown>[];
    expect(docs.length).toBe(1);
    expect("lastAckedServerSeq" in docs[0]!).toBe(false);
  });
});
