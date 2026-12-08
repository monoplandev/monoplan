// The web client drives the replica through a JS-implemented
// `ReplicaStorage`: the in-memory mirror behind `IdbStorage`. This test
// exercises that wasm boundary (`captureLocalOps`, `notifyWalDurable`,
// `seedBoot`, the folds, and every method of the `ReplicaStorage`
// extern) without IndexedDB or a server: a hand-rolled in-memory mirror
// with `core::MemStorage`'s semantics, and server frames built by hand.
// It locks in the contract the real `IdbStorage` satisfies
// (`spec/vv-sync-plan.md` "Device store", "Fork check"):
//
//   - a captured local commit lands as a WAL row together with the
//     chain head over it and a kept record of that head;
//   - nothing of a batch is pushed before `notifyWalDurable` covers it;
//   - the push is derived from what the server is known to hold, as
//     spans that carry the chain value at each end, and the ack
//     persists the advanced sync state;
//   - snapshot folding prunes the WAL prefix regardless of sync state
//     (unsent updates survive inside the full-history snapshot) and
//     leaves the chain alone;
//   - rows the server relays are mirrored via `appendRemoteWal`;
//   - a replica rebuilt from the store carries on from the stored head,
//     and one whose store went backwards surfaces as forked.

import { describe, expect, test } from "bun:test";
import { decode, encode } from "@msgpack/msgpack";

import { Dek, Doc, EncryptedBlob, Replica } from "../wasm/monoplan_core_web.js";
import type { ReplicaStorage } from "../wasm/monoplan_core_web.js";
import { hex, MemReplicaStorage } from "./mem-replica-storage.ts";

const LIST_MAIN = "inbox";
const DOC_ID = "00000000-0000-0000-0000-000000000000";
/** `DOC_ID` as the 16 raw bytes rmp_serde expects for a `Uuid`. */
const DOC_ID_BYTES = new Uint8Array(16);
const PEER = 7n;
const EMPTY_CHAIN = new Uint8Array(16);

interface Span {
  peer: bigint | number;
  start: number;
  end: number;
  from_chain: Uint8Array;
  to_chain: Uint8Array;
}
interface Blob {
  nonce: Uint8Array;
  ciphertext: Uint8Array;
}
interface PushFrame {
  type: string;
  spans: Span[];
  blob: Blob;
}
/** One entry of the server's vector: `(peer, op count, chain value)`. */
type SvEntry = [bigint | number, number, Uint8Array];

// Peer ids are u64: decode them as bigint, and encode bigints back as
// 64-bit integers.
const enc = (v: unknown): Uint8Array => encode(v, { useBigInt64: true });
const dec = (b: Uint8Array): unknown => decode(b, { useBigInt64: true });

function docOpenedBytes(): Uint8Array {
  return enc({ type: "DocOpened", doc_id: DOC_ID_BYTES, epoch: 0 });
}
/** The last frame of a pull: `rows`, then the server's vector. */
function pullReplyBytes(sv: SvEntry[], rows: unknown[] = []): Uint8Array {
  return enc({ type: "UpdatesBatch", doc_id: DOC_ID_BYTES, rows, complete: true, sv });
}
/** A stored push as the server relays it: its spans as the header. */
function rowOf(push: PushFrame): unknown {
  return { header: { type: "Update", spans: push.spans }, blob: push.blob };
}
function broadcastBytes(push: PushFrame): Uint8Array {
  return enc({ type: "UpdatesBroadcast", doc_id: DOC_ID_BYTES, rows: [rowOf(push)] });
}
function pushAckBytes(push: PushFrame): Uint8Array {
  return enc({ type: "PushAck", doc_id: DOC_ID_BYTES, spans: push.spans });
}

/** Pop the next outbox frame, which must be a `PushUpdates`. */
function popPush(eng: Replica): PushFrame {
  const bytes = eng.popOutbox();
  if (!bytes) throw new Error("expected a PushUpdates frame, outbox is empty");
  const frame = dec(bytes) as PushFrame;
  if (frame.type !== "PushUpdates") throw new Error(`expected PushUpdates, got ${frame.type}`);
  return frame;
}

function eventKinds(eng: Replica): string[] {
  const out: string[] = [];
  for (;;) {
    const ev = eng.popEvent();
    if (!ev) return out;
    out.push(ev.kind);
  }
}

function itemTexts(eng: Replica): string[] {
  return (JSON.parse(eng.itemsInListJson(LIST_MAIN, false)) as { text: string }[]).map(
    (i) => i.text,
  );
}

/** OpenDoc → DocOpened → Pull → the reply, with `sv` as the server's
 *  vector. (The `Hello` handshake is the host's, per socket.) */
function goOnline(eng: Replica, sv: SvEntry[] = [], rows: unknown[] = []): void {
  eng.handleConnected();
  expect((dec(eng.popOutbox()!) as { type: string }).type).toBe("OpenDoc");
  eng.handleServerBytes(docOpenedBytes());
  expect((dec(eng.popOutbox()!) as { type: string }).type).toBe("Pull");
  eng.handleServerBytes(pullReplyBytes(sv, rows));
}

function newReplica(storage: MemReplicaStorage, dek: Dek, doc: Doc): Replica {
  return new Replica(doc, DOC_ID, dek.clone(), storage as unknown as ReplicaStorage);
}

/** Rebuild a replica from what the store holds, the way the web boot
 *  does: replay the snapshot and the WAL under the stored peer, then
 *  seed the replica with the persisted state. */
function reopen(storage: MemReplicaStorage, dek: Dek): Replica {
  const doc = Doc.emptyWithPeer(PEER);
  const open = (b: Blob) => dek.open(new EncryptedBlob(b.nonce, b.ciphertext));
  if (storage.snapshot) doc.replayOplogUpdate(open(storage.snapshot));
  const rows = storage.ops.slice().sort((a, b) => a.localSeq - b.localSeq);
  for (const r of rows) doc.replayOplogUpdate(open(r));
  doc.finishOplogReplay();
  doc.markPersisted();
  const eng = newReplica(storage, dek, doc);
  eng.seedBoot(
    storage.nextLocalSeq,
    rows.length,
    rows.reduce((n, r) => n + r.ciphertext.length + r.nonce.length, 0),
    storage.serverKnownVv,
    storage.peerChains,
    storage.chainEnd,
    storage.chain,
  );
  return eng;
}

/** Add an item, save it, report it durable, and take the push. */
function commitAndPush(eng: Replica, storage: MemReplicaStorage, text: string): PushFrame {
  eng.addItem(LIST_MAIN, text);
  eng.captureLocalOps();
  storage.markDurable(eng);
  return popPush(eng);
}

describe("replica ↔ ReplicaStorage", () => {
  test("a local batch is saved with its chain head, and pushed only once durable", () => {
    const dek = Dek.generate();
    const storage = new MemReplicaStorage();
    const replica = newReplica(storage, dek, Doc.createWithPeer(PEER));
    goOnline(replica);
    expect(replica.isIdle()).toBe(true);
    expect(eventKinds(replica)).toEqual(["connStateChanged", "pulledInitial"]);

    // A local mutation, captured as one WAL row. The same write stores
    // the chain head over it and a kept record of that head.
    replica.addItem(LIST_MAIN, "task one");
    const seq = replica.captureLocalOps();
    expect(seq).toBe(1);
    expect(storage.ops.length).toBe(1);
    expect(storage.ops[0]!.local).toBe(true);
    expect(replica.hasUncapturedOps()).toBe(false);
    const end1 = storage.chainEnd;
    const chain1 = storage.chain;
    expect(end1).toBeGreaterThan(0);
    expect(chain1.length).toBe(16);
    expect(chain1).not.toEqual(EMPTY_CHAIN);
    expect(storage.chainAt(end1)).toEqual(chain1);

    // The row is in the mirror, not yet on disc: nothing goes out.
    replica.flush();
    expect(replica.popOutbox()).toBeUndefined();
    expect(replica.hasUnsyncedOps()).toBe(true);

    // On disc: the batch is pushed, as one span from where the server
    // stands on this peer (nowhere) to the chain head.
    replica.notifyWalDurable(seq!);
    const push = popPush(replica);
    expect(push.spans.length).toBe(1);
    expect(BigInt(push.spans[0]!.peer)).toBe(PEER);
    expect(push.spans[0]!.start).toBe(0);
    expect(push.spans[0]!.end).toBe(end1);
    expect(push.spans[0]!.from_chain).toEqual(EMPTY_CHAIN);
    expect(push.spans[0]!.to_chain).toEqual(chain1);
    expect(replica.popOutbox()).toBeUndefined();

    // The ack advances what the server is known to hold, and that is
    // persisted (the pull stored the server's empty vector).
    const knownBefore = hex(storage.serverKnownVv);
    replica.handleServerBytes(pushAckBytes(push));
    expect(eventKinds(replica)).toEqual(["pushed"]);
    expect(hex(storage.serverKnownVv)).not.toBe(knownBefore);
    expect(storage.serverKnownVv.length).toBeGreaterThan(16);
    expect(replica.hasUnsyncedOps()).toBe(false);
    expect(JSON.parse(replica.serverKnownVvJson())).toEqual({ "0000000000000007": end1 });

    // Nothing further to push.
    replica.flush();
    expect(replica.popOutbox()).toBeUndefined();

    // A second batch, with the first one's durability reported again:
    // still nothing. Only its own seq releases it, and the span then
    // starts where the server stands.
    replica.addItem(LIST_MAIN, "task two");
    const seq2 = replica.captureLocalOps();
    expect(seq2).toBe(2);
    replica.notifyWalDurable(seq!);
    expect(replica.popOutbox()).toBeUndefined();
    replica.notifyWalDurable(seq2!);
    const push2 = popPush(replica);
    expect(push2.spans[0]!.start).toBe(end1);
    expect(push2.spans[0]!.end).toBe(storage.chainEnd);
    expect(push2.spans[0]!.from_chain).toEqual(chain1);
    expect(push2.spans[0]!.to_chain).toEqual(storage.chain);
    replica.handleServerBytes(pushAckBytes(push2));

    // WAL row count 2 ≥ threshold 1 → fold; prunes the whole prefix and
    // leaves the chain head and every record alone.
    const end2 = storage.chainEnd;
    expect(replica.snapshotIfWalExceeds(1, Number.MAX_SAFE_INTEGER)).toBe(true);
    expect(storage.snapshot).not.toBeNull();
    expect(storage.snapshot!.upToLocalSeq).toBe(2);
    expect(storage.ops.length).toBe(0);
    expect(storage.chainEnd).toBe(end2);
    expect(storage.chainAt(end1)).toEqual(chain1);
    expect(storage.chainAt(end2)).toEqual(storage.chain);
    expect(storage.serverKnownVv.length).toBeGreaterThan(16);

    // A second fold with nothing new is a no-op.
    expect(replica.snapshotIfWalExceeds(1, Number.MAX_SAFE_INTEGER)).toBe(false);
  });

  test("an op the replica captured on its own waits for durability too", () => {
    const dek = Dek.generate();
    const storage = new MemReplicaStorage();
    const replica = newReplica(storage, dek, Doc.createWithPeer(PEER));
    goOnline(replica);

    // No `captureLocalOps` from the host: `flush` makes the replica
    // save the batch itself, and it still does not push it.
    replica.addItem(LIST_MAIN, "uncaptured");
    replica.flush();
    expect(storage.ops.length).toBe(1);
    expect(storage.lastLocalWalSeq).toBe(1);
    expect(replica.popOutbox()).toBeUndefined();

    storage.markDurable(replica);
    expect(popPush(replica).spans[0]!.end).toBe(storage.chainEnd);
  });

  test("folding an UNSENT op still pushes it (VV-derived upload)", () => {
    const dek = Dek.generate();
    const storage = new MemReplicaStorage();
    const replica = newReplica(storage, dek, Doc.createWithPeer(PEER));

    // Offline: mutate, capture, force-fold. The pending WAL row is
    // pruned into the snapshot.
    replica.addItem(LIST_MAIN, "offline work");
    replica.captureLocalOps();
    expect(replica.forceSnapshot()).toBe(true);
    expect(storage.ops.length).toBe(0);

    // Going online derives the unsent op from Loro history, once the
    // batch that held it is durable.
    goOnline(replica);
    expect(replica.popOutbox()).toBeUndefined();
    storage.markDurable(replica);
    const push = popPush(replica);
    expect(push.spans[0]!.start).toBe(0);
    expect(push.spans[0]!.end).toBe(storage.chainEnd);
  });

  test("rows the server relays are mirrored via appendRemoteWal", () => {
    const dek = Dek.generate();

    // A writer, to produce a real push (spans + blob) for the server to
    // relay.
    const writerStore = new MemReplicaStorage();
    const writer = newReplica(writerStore, dek, Doc.createWithPeer(PEER));
    goOnline(writer);
    const push = commitAndPush(writer, writerStore, "from-peer");

    // A live broadcast.
    const storage = new MemReplicaStorage();
    const replica = newReplica(storage, dek, Doc.empty());
    goOnline(replica);
    eventKinds(replica);
    replica.handleServerBytes(broadcastBytes(push));
    expect(eventKinds(replica)).toEqual(["received"]);
    expect(storage.ops.length).toBe(1);
    expect(storage.ops[0]!.local).toBe(false);
    // The header proves the server holds those ops: persisted, with the
    // writer's chain value as one seen for another peer.
    expect(storage.serverKnownVv.length).toBeGreaterThan(16);
    expect(storage.peerChains.length).toBeGreaterThan(16);
    expect(JSON.parse(replica.serverKnownVvJson())).toEqual({
      "0000000000000007": push.spans[0]!.end,
    });
    // A reader writes no chain of its own.
    expect(storage.chainEnd).toBe(0);
    expect(storage.chainRecords.size).toBe(0);

    // The remote op materialised into the doc, and nothing pends: the
    // remote history is server-known, so a flush ships nothing.
    expect(itemTexts(replica)).toContain("from-peer");
    expect(replica.hasUnsyncedOps()).toBe(false);
    replica.flush();
    expect(replica.popOutbox()).toBeUndefined();

    // The same row arriving in a pull instead.
    const storage2 = new MemReplicaStorage();
    const replica2 = newReplica(storage2, dek, Doc.empty());
    const span = push.spans[0]!;
    goOnline(replica2, [[span.peer, span.end, span.to_chain]], [rowOf(push)]);
    expect(replica2.isIdle()).toBe(true);
    expect(itemTexts(replica2)).toContain("from-peer");
    expect(storage2.ops.length).toBe(1);
  });

  test("a replica rebuilt from the store carries on from the stored chain", () => {
    const dek = Dek.generate();
    const storage = new MemReplicaStorage();
    const first = newReplica(storage, dek, Doc.createWithPeer(PEER));
    goOnline(first);
    const push1 = commitAndPush(first, storage, "one");
    first.handleServerBytes(pushAckBytes(push1));
    const end1 = storage.chainEnd;
    const chain1 = storage.chain;
    // A second batch that never reaches the server.
    first.addItem(LIST_MAIN, "two");
    first.captureLocalOps();
    const end2 = storage.chainEnd;
    const chain2 = storage.chain;
    expect(end2).toBeGreaterThan(end1);
    first.handleDisconnected();

    // Reload. The server stands at the first push: the fork check finds
    // the recorded value there (`chainAt`), and what the store held at
    // boot counts as durable, so the second batch goes out at once.
    const second = reopen(storage, dek);
    expect(itemTexts(second).sort()).toEqual(["one", "two"]);
    goOnline(second, [[PEER, end1, chain1]]);
    expect(second.isForked()).toBe(false);
    const push2 = popPush(second);
    expect(push2.spans[0]!.start).toBe(end1);
    expect(push2.spans[0]!.end).toBe(end2);
    expect(push2.spans[0]!.from_chain).toEqual(chain1);
    expect(push2.spans[0]!.to_chain).toEqual(chain2);
  });

  test("a store that went backwards and was written to since surfaces as forked", () => {
    const dek = Dek.generate();
    const storage = new MemReplicaStorage();
    const first = newReplica(storage, dek, Doc.createWithPeer(PEER));
    goOnline(first);
    const push1 = commitAndPush(first, storage, "one");
    first.handleServerBytes(pushAckBytes(push1));
    const backup = storage.checkpoint();
    const push2 = commitAndPush(first, storage, "two");
    first.handleServerBytes(pushAckBytes(push2));
    const serverEnd = storage.chainEnd;
    const serverChain = storage.chain;
    first.handleDisconnected();

    // The store loses the second batch (a restored profile, a dropped
    // IndexedDB write), and the device writes something else under the
    // op ids the server already holds.
    storage.restore(backup);
    const second = reopen(storage, dek);
    expect(itemTexts(second)).toEqual(["one"]);
    second.addItem(LIST_MAIN, "something else");
    second.captureLocalOps();
    storage.markDurable(second);
    eventKinds(second);

    goOnline(second, [[PEER, serverEnd, serverChain]]);
    const events: { kind: string; message?: string }[] = [];
    for (;;) {
      const ev = second.popEvent();
      if (!ev) break;
      events.push({ kind: ev.kind, message: ev.message });
    }
    expect(events.map((e) => e.kind)).toEqual(["connStateChanged", "forked"]);
    expect(events[1]!.message!.length).toBeGreaterThan(0);
    // Stopped: online, settled, never idle, and nothing is sent.
    expect(second.isForked()).toBe(true);
    expect(second.isSettled()).toBe(true);
    expect(second.isIdle()).toBe(false);
    expect(second.isOnline()).toBe(true);
    expect(second.popOutbox()).toBeUndefined();
    second.flush();
    expect(second.popOutbox()).toBeUndefined();
    // The local copy is untouched and still editable.
    expect(itemTexts(second).sort()).toEqual(["one", "something else"]);
    second.addItem(LIST_MAIN, "still mine");
    expect(second.captureLocalOps()).toBeDefined();

    // The state is the connection's: it clears with the socket, and the
    // next pull finds the same thing.
    second.handleDisconnected();
    expect(second.isForked()).toBe(false);
    eventKinds(second);
    goOnline(second, [[PEER, serverEnd, serverChain]]);
    expect(eventKinds(second)).toEqual(["connStateChanged", "forked"]);
  });

  test("a store that only lost ops takes them back and adopts the server's chain", () => {
    const dek = Dek.generate();
    const storage = new MemReplicaStorage();
    const first = newReplica(storage, dek, Doc.createWithPeer(PEER));
    goOnline(first);
    const push1 = commitAndPush(first, storage, "one");
    first.handleServerBytes(pushAckBytes(push1));
    const backup = storage.checkpoint();
    const push2 = commitAndPush(first, storage, "two");
    first.handleServerBytes(pushAckBytes(push2));
    const serverEnd = storage.chainEnd;
    const serverChain = storage.chain;
    first.handleDisconnected();

    // The store loses the second batch and nothing is written since:
    // the pull brings the lost ops back, and the head is adopted
    // (`adoptChain`) with a record at its end.
    storage.restore(backup);
    expect(storage.chainEnd).toBeLessThan(serverEnd);
    const second = reopen(storage, dek);
    goOnline(second, [[PEER, serverEnd, serverChain]], [rowOf(push2)]);
    expect(eventKinds(second)).toEqual(["connStateChanged", "pulledInitial"]);
    expect(second.isIdle()).toBe(true);
    expect(itemTexts(second).sort()).toEqual(["one", "two"]);
    expect(storage.chainEnd).toBe(serverEnd);
    expect(storage.chain).toEqual(serverChain);
    expect(storage.chainAt(serverEnd)).toEqual(serverChain);
    expect(second.popOutbox()).toBeUndefined();
  });
});
