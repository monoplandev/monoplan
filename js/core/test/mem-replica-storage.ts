// Shared in-memory `ReplicaStorage` test double. Same shape the wasm
// extern calls, same semantics as `core::MemStorage`. Method names line
// up with the `ReplicaStorage` interface generated into the wasm `.d.ts`.
//
// Every test that constructs a `Replica` must hand it a real
// storage — WAL capture, snapshots, the sync vectors and the chain all
// flow through it. Cast to `ReplicaStorage` at the call site with `as
// unknown as ReplicaStorage` (the wasm interface is structural; the
// cast keeps each test pinned to its own wasm import).
//
// The wasm side treats every JS storage as not durable on return (the
// real one is IndexedDB behind a mirror), so a replica over this double
// pushes nothing until the test calls `replica.notifyWalDurable(seq)`.
// `lastLocalWalSeq` is the highest local batch handed out, including
// the captures the replica makes on its own (before a pull, before a
// push, when importing); `markDurable(replica)` is the usual call.
//
// ⚠️ Byte args (`ciphertext` / `nonce` / chain values / the vectors)
// arrive as `Uint8Array` **views into wasm linear memory**, valid only
// for the synchronous extern call. Because this mirror retains them
// past that call, it MUST copy on entry — exactly like the real
// `IdbStorage` (`copyBytes` = `.slice()`). Without the copy, bytes
// read back after the wasm allocator reuses that memory are garbage.

interface MirrorOp {
  localSeq: number;
  /** True for a batch of this device's own ops. */
  local: boolean;
  ciphertext: Uint8Array;
  nonce: Uint8Array;
}

function copy(bytes: Uint8Array): Uint8Array {
  return bytes.slice();
}

/** Everything a `MemReplicaStorage` held at one moment. */
export interface MemCheckpoint {
  nextLocalSeq: number;
  lastLocalWalSeq: number;
  ops: MirrorOp[];
  snapshot: MemReplicaStorage["snapshot"];
  serverKnownVv: Uint8Array;
  peerChains: Uint8Array;
  chainEnd: number;
  chain: Uint8Array;
  chainRecords: [number, Uint8Array][];
}

export class MemReplicaStorage {
  nextLocalSeq = 0;
  /** Highest `localSeq` handed out for a local batch. */
  lastLocalWalSeq = 0;
  ops: MirrorOp[] = [];
  snapshot: { upToLocalSeq: number; ciphertext: Uint8Array; nonce: Uint8Array } | null = null;
  serverKnownVv: Uint8Array = new Uint8Array(0);
  peerChains: Uint8Array = new Uint8Array(0);
  chainEnd = 0;
  chain: Uint8Array = new Uint8Array(0);
  chainRecords = new Map<number, Uint8Array>();

  appendLocalWal(
    ciphertext: Uint8Array,
    nonce: Uint8Array,
    chainEnd: number,
    chain: Uint8Array,
  ): number {
    const localSeq = ++this.nextLocalSeq;
    this.lastLocalWalSeq = localSeq;
    this.ops.push({ localSeq, local: true, ciphertext: copy(ciphertext), nonce: copy(nonce) });
    this.chainEnd = chainEnd;
    this.chain = copy(chain);
    this.chainRecords.set(chainEnd, this.chain);
    return localSeq;
  }

  appendRemoteWal(ciphertext: Uint8Array, nonce: Uint8Array): number {
    const localSeq = ++this.nextLocalSeq;
    this.ops.push({ localSeq, local: false, ciphertext: copy(ciphertext), nonce: copy(nonce) });
    return localSeq;
  }

  writeSnapshot(cutoff: number, ciphertext: Uint8Array, nonce: Uint8Array): void {
    // High-water = the counter, not the cutoff (see IdbStorage). Prune
    // the whole prefix: unsent ops survive inside the full-history
    // snapshot and re-derive from serverKnownVv. The vectors, the chain
    // head and the chain records are left alone.
    this.snapshot = { upToLocalSeq: this.nextLocalSeq, ciphertext: copy(ciphertext), nonce: copy(nonce) };
    this.ops = this.ops.filter((o) => o.localSeq > cutoff);
  }

  writeSyncState(serverKnownVv: Uint8Array, peerChains: Uint8Array): void {
    this.serverKnownVv = copy(serverKnownVv);
    this.peerChains = copy(peerChains);
  }

  chainAt(end: number): Uint8Array | undefined {
    return this.chainRecords.get(end);
  }

  adoptChain(end: number, chain: Uint8Array): void {
    this.chainEnd = end;
    this.chain = copy(chain);
    this.chainRecords.set(end, this.chain);
  }

  // ---------- test hooks ----------

  /** Tell `replica` that every local batch handed out so far is on
   *  disc. The caller drains the outbox after. */
  markDurable(replica: { notifyWalDurable(localSeq: number): void }): void {
    replica.notifyWalDurable(this.lastLocalWalSeq);
  }

  /** Copy the whole store. */
  checkpoint(): MemCheckpoint {
    return {
      nextLocalSeq: this.nextLocalSeq,
      lastLocalWalSeq: this.lastLocalWalSeq,
      ops: this.ops.slice(),
      snapshot: this.snapshot,
      serverKnownVv: this.serverKnownVv,
      peerChains: this.peerChains,
      chainEnd: this.chainEnd,
      chain: this.chain,
      chainRecords: [...this.chainRecords],
    };
  }

  /** Put a copy back, losing everything written since it was taken:
   *  the store going backwards. */
  restore(c: MemCheckpoint): void {
    this.nextLocalSeq = c.nextLocalSeq;
    this.lastLocalWalSeq = c.lastLocalWalSeq;
    this.ops = c.ops.slice();
    this.snapshot = c.snapshot;
    this.serverKnownVv = c.serverKnownVv;
    this.peerChains = c.peerChains;
    this.chainEnd = c.chainEnd;
    this.chain = c.chain;
    this.chainRecords = new Map(c.chainRecords);
  }
}

export function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

export function unhex(s: string): Uint8Array {
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.slice(i * 2, i * 2 + 2), 16);
  return out;
}
