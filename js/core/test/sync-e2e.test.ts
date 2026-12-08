// End-to-end: real `monoplan-server` process, two wasm Replicas,
// real msgpack over a real WebSocket. Exercises the server-orchestrated
// rollup path: device A crosses the (test-tuned) rollup threshold, the
// server requests a rollup, A uploads it, and device B, pulling with an
// empty vector, is sent that rollup rather than every update row.
//
// Why this test runs a real server: the Rust integration test in
// `server/tests/sync.rs` already covers the rollup state machine from
// inside the server crate. This test is here to prove the *wasm
// surface* + real WS transport behave the same — catching e.g. a
// regression in `popOutbox()` ordering or `handleServerBytes()` that
// the pure-Rust test can't see.

import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { spawn, type Subprocess } from "bun";
import { Database } from "bun:sqlite";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

import {
  Dek,
  deriveLogin,
  deriveRecovery,
  Doc,
  EncryptedBlob,
  generateRecoveryCode,
  helloFrame,
  parseHelloResponse,
  serverFrameDocId,
  isMembershipsChanged,
  Replica,
  wrapDek,
} from "../wasm/monoplan_core_web.js";
import type { ReplicaStorage } from "../wasm/monoplan_core_web.js";
import { SyncBridge } from "../src/sync-bridge.ts";
import { MemReplicaStorage } from "./mem-replica-storage.ts";

/** HTTP bodies are JSON with byte fields as base64 (spec/auth.md). */
function jsonBody(body: unknown): string {
  return JSON.stringify(body, (_k, v: unknown) =>
    v instanceof Uint8Array ? Buffer.from(v).toString("base64") : v,
  );
}

const REPO_ROOT = resolve(import.meta.dir, "../../..");
const SERVER_BIN = join(REPO_ROOT, "target/debug/monoplan-server");

const LIST_MAIN = "inbox";
const ROLLUP_THRESHOLD = 5;
// Weak Argon2 keeps signup ~ms; matches `server/tests/sync.rs::weak_params`.
const KDF = { m_kib: 8, t: 1, p: 1 } as const;

interface ServerHandle {
  baseUrl: string;
  wsUrl: string;
  dbPath: string;
  proc: Subprocess;
  workDir: string;
}

async function ensureBuilt(): Promise<void> {
  const proc = spawn(["cargo", "build", "-p", "monoplan-server"], {
    cwd: REPO_ROOT,
    stdout: "inherit",
    stderr: "inherit",
  });
  const code = await proc.exited;
  if (code !== 0) throw new Error(`cargo build monoplan-server failed (exit ${code})`);
}

async function startServer(): Promise<ServerHandle> {
  const workDir = mkdtempSync(join(tmpdir(), "monoplan-e2e-"));
  const dbPath = join(workDir, "monoplan.sqlite");
  const proc = spawn([SERVER_BIN, "--bind", "127.0.0.1:0", "--db", dbPath], {
    cwd: workDir,
    env: {
      ...process.env,
      MONOPLAN_ROLLUP_THRESHOLD_BLOBS: String(ROLLUP_THRESHOLD),
      MONOPLAN_SECURE_COOKIES: "false",
      MONOPLAN_LOG_LEVEL: "info",
      // tracing-subscriber emits ANSI even on piped output; off so
      // `readUntilListening`'s regex sees clean bytes.
      NO_COLOR: "1",
    },
    stdout: "pipe",
    stderr: "pipe",
  });
  const addr = await readUntilListening(proc);
  return {
    baseUrl: `http://${addr}`,
    wsUrl: `ws://${addr}`,
    dbPath,
    proc,
    workDir,
  };
}

// `monoplan-server` logs `monoplan-server listening addr=…` via tracing;
// we tee both streams to our own stderr so the test output stays
// useful when something blows up mid-handshake. We keep both
// consumers running for the life of the process so the server's
// stdio doesn't back-pressure — but the first match resolves.
async function readUntilListening(proc: Subprocess): Promise<string> {
  const re = /addr=(\d+\.\d+\.\d+\.\d+:\d+)/;
  const stripAnsi = (s: string) => s.replace(/\x1b\[[0-9;]*m/g, "");
  const decoder = new TextDecoder();
  let buf = "";
  let resolved = false;

  return new Promise((resolveOk, rejectOk) => {
    const consume = async (
      stream: ReadableStream<Uint8Array> | null,
    ): Promise<void> => {
      if (!stream) return;
      try {
        // Bun's ReadableStream is async-iterable; DOM types don't say so.
        for await (const chunk of stream as unknown as AsyncIterable<Uint8Array>) {
          const text = decoder.decode(chunk);
          process.stderr.write(text);
          if (resolved) continue;
          buf += stripAnsi(text);
          const m = buf.match(re);
          if (m) {
            resolved = true;
            resolveOk(m[1]);
          }
        }
      } catch {
        // Stream ended; the Promise.all .then() below handles the
        // "exited without listening" case.
      }
    };
    Promise.all([
      consume(proc.stderr as unknown as ReadableStream<Uint8Array> | null),
      consume(proc.stdout as unknown as ReadableStream<Uint8Array> | null),
    ]).then(() => {
      if (!resolved) {
        rejectOk(new Error("server exited before logging listen addr"));
      }
    });
  });
}

async function stopServer(s: ServerHandle): Promise<void> {
  s.proc.kill();
  await s.proc.exited;
  rmSync(s.workDir, { recursive: true, force: true });
}

interface Account {
  accountId: string;
  deviceToken: string;
  primaryDocId: string;
}

/** Signup enrols a recovery code unconditionally; this suite never
 *  redeems it, so only the material is built. */
function enrolRecovery(dek: Dek) {
  const code = generateRecoveryCode();
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const d = deriveRecovery(code, salt, KDF.m_kib, KDF.t, KDF.p);
  const w = wrapDek(d.recoveryKek, dek);
  return {
    recovery_salt: salt,
    recovery_auth_secret: d.recoveryAuthSecret,
    recovery_wrapped_dek: w.ciphertext,
    recovery_wrapped_dek_nonce: w.nonce,
  };
}

async function signup(s: ServerHandle, dekForWrap: Dek): Promise<Account> {
  const masterSalt = crypto.getRandomValues(new Uint8Array(16));
  const derived = deriveLogin(
    "test-password",
    masterSalt,
    KDF.m_kib,
    KDF.t,
    KDF.p,
  );
  const wrapped = wrapDek(derived.kek, dekForWrap);
  const email = `e2e-${crypto.randomUUID()}@example.com`;
  const body = jsonBody({
    email,
    master_salt: masterSalt,
    kdf_params: KDF,
    auth_secret: derived.authSecret,
    wrapped_dek: wrapped.ciphertext,
    wrapped_dek_nonce: wrapped.nonce,
    recovery: enrolRecovery(dekForWrap),
    device_name: "device-a",
    device_kind: "web",
  });
  const resp = await fetch(`${s.baseUrl}/api/account/signup`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body,
  });
  if (!resp.ok) {
    throw new Error(`signup failed: ${resp.status} ${await resp.text()}`);
  }
  const decoded = (await resp.json()) as {
    account_id: string;
    device_token: string;
    device_id: string;
    primary_doc_id: string;
  };
  return {
    accountId: decoded.account_id,
    deviceToken: decoded.device_token,
    primaryDocId: decoded.primary_doc_id,
  };
}

async function registerDevice(
  s: ServerHandle,
  primaryToken: string,
  name: string,
): Promise<string> {
  const body = jsonBody({ name, kind: "web" });
  const resp = await fetch(`${s.baseUrl}/api/devices`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${primaryToken}`,
    },
    body,
  });
  if (!resp.ok) {
    throw new Error(`register device failed: ${resp.status} ${await resp.text()}`);
  }
  const decoded = (await resp.json()) as {
    device_token: string;
  };
  return decoded.device_token;
}

/** `POST /api/docs`: a second doc the account owns. The wrap (nominally
 *  the doc's DEK under the Home DEK) is opaque to the server, so random
 *  bytes do for a test that keeps the DEK in memory. */
async function createDoc(s: ServerHandle, token: string): Promise<string> {
  const body = jsonBody({
    wrapped_dek: crypto.getRandomValues(new Uint8Array(48)),
    wrapped_dek_nonce: crypto.getRandomValues(new Uint8Array(24)),
  });
  const resp = await fetch(`${s.baseUrl}/api/docs`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${token}`,
    },
    body,
  });
  if (!resp.ok) {
    throw new Error(`create doc failed: ${resp.status} ${await resp.text()}`);
  }
  const decoded = (await resp.json()) as {
    doc_id: string;
  };
  return decoded.doc_id;
}

// Construct a bridge over `replicas` with a bearer-header socket
// factory and resolve once it's seen "online" at least once. Tests
// then drive mutations and let the bridge's own onmessage pump push
// outbox bytes; explicit `pumpOutbox()` calls cover the case where
// local mutations happen between server frames. Any bridge-level
// error (bad handshake, unroutable frame) fails the test loudly.
function attachReplicas(
  s: ServerHandle,
  token: string,
  replicas: Replica[],
  onMembershipsChanged?: () => void,
): Promise<SyncBridge> {
  return new Promise((resolveOk, rejectOk) => {
    let resolved = false;
    const bridge = new SyncBridge({
      replicas,
      codec: { helloFrame, parseHelloResponse, serverFrameDocId, isMembershipsChanged },
      clientName: "monoplan-e2e",
      clientVersion: "0.0.0",
      // Bun extends `new WebSocket` with an options object that
      // supports `headers`; the stdlib type sig only knows about
      // subprotocols.
      socketFactory: () =>
        new WebSocket(`${s.wsUrl}/api/sync`, {
          headers: { Authorization: `Bearer ${token}` },
        } as unknown as string[]),
      onChange: (kind) => {
        if (kind === "online" && !resolved) {
          resolved = true;
          resolveOk(bridge);
        }
      },
      onMembershipsChanged,
      onError: (message) => rejectOk(new Error(`bridge error: ${message}`)),
      onReplicaEvent: (ev, docId) => {
        if (ev.kind === "error") {
          rejectOk(new Error(`replica error on doc ${docId}: ${ev.message}`));
        }
      },
      reconnectBackoff: { baseMs: 50, maxMs: 50, jitter: 0 },
    });
    bridge.start();
  });
}

function itemTexts(replica: Replica): string[] {
  const items = JSON.parse(replica.itemsInListJson(LIST_MAIN, false)) as Array<{
    text: string;
  }>;
  return items.map((i) => i.text).sort();
}

async function waitFor(
  predicate: () => boolean | Promise<boolean>,
  label: string,
  timeoutMs = 5000,
): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (await predicate()) return;
    await new Promise((r) => setTimeout(r, 25));
  }
  throw new Error(`waitFor(${label}) timed out after ${timeoutMs}ms`);
}

function rollupCount(dbPath: string): number {
  const db = new Database(dbPath, { readonly: true });
  try {
    const row = db.query("SELECT COUNT(*) as n FROM rollups").get() as {
      n: number;
    };
    return row.n;
  } finally {
    db.close();
  }
}

/** A replica with the in-memory store it was built over. */
interface Device {
  replica: Replica;
  storage: MemReplicaStorage;
}

function device(doc: Doc, docId: string, dek: Dek): Device {
  const storage = new MemReplicaStorage();
  const replica = new Replica(doc, docId, dek.clone(), storage as unknown as ReplicaStorage);
  return { replica, storage };
}

/** The web host's rhythm after a local mutation: save it, report the
 *  batch durable (this store has no disc to wait for), flush, pump. */
function commit(d: Device, bridge: SyncBridge): void {
  d.replica.captureLocalOps();
  d.storage.markDurable(d.replica);
  d.replica.flush();
  bridge.pumpOutbox();
}

/** How many ops of all peers the device believes the server holds. */
function serverKnownOps(replica: Replica): number {
  const vv = JSON.parse(replica.serverKnownVvJson()) as Record<string, number>;
  return Object.values(vv).reduce((n, c) => n + c, 0);
}

/** The server has acked everything this replica holds. */
function synced(replica: Replica): boolean {
  return replica.isIdle() && !replica.hasUnsyncedOps();
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

describe("e2e rollup + second-device pull", () => {
  let server: ServerHandle;

  beforeAll(async () => {
    await ensureBuilt();
    server = await startServer();
  }, 600_000);

  afterAll(async () => {
    if (server) await stopServer(server);
  });

  test("device B converges with device A through a rollup", async () => {
    const seedDek = Dek.generate();
    const account = await signup(server, seedDek.clone());

    const a = device(Doc.create(), account.primaryDocId, seedDek);
    const bridgeA = await attachReplicas(server, account.deviceToken, [a.replica]);
    await waitFor(() => a.replica.isIdle(), "A opened and pulled");

    // Cross the threshold (5) by a margin so we get a RollupRequest
    // without ambiguity about off-by-one in the eligibility check.
    // Push one item at a time and wait for the server ack between
    // each: the replica bundles co-pending mutations into a single
    // push (= one update row), so a tight batch wouldn't accumulate
    // enough rows to cross the threshold.
    const ITEMS = ROLLUP_THRESHOLD + 3;
    for (let i = 0; i < ITEMS; i++) {
      a.replica.addItem(LIST_MAIN, `item ${i}`);
      expect(a.replica.hasUnsyncedOps()).toBe(true);
      commit(a, bridgeA);
      await waitFor(() => synced(a.replica), `push ${i + 1} acked by server`);
    }

    // The rollup row landing in sqlite is the cleanest "the whole
    // server-orchestrated path completed" signal: the server received
    // PushRollup from the replica and committed it.
    await waitFor(() => rollupCount(server.dbPath) > 0, "rollup row", 10_000);

    // Device B comes online fresh and pulls with an empty vector. The
    // reply is the head rollup (a Loro snapshot) and whatever update
    // rows it does not cover.
    const tokenB = await registerDevice(server, account.deviceToken, "device-b");
    const b = device(Doc.empty(), account.primaryDocId, seedDek);
    const bridgeB = await attachReplicas(server, tokenB, [b.replica]);

    await waitFor(
      () => hex(a.replica.fingerprint()) === hex(b.replica.fingerprint()),
      "fingerprint convergence",
      10_000,
    );

    expect(hex(b.replica.fingerprint())).toBe(hex(a.replica.fingerprint()));
    expect(itemTexts(b.replica)).toEqual(
      Array.from({ length: ITEMS }, (_, i) => `item ${i}`).sort(),
    );
    // B took the server's vector as what the server holds: the same
    // ops A knows it pushed, and nothing of B's own to send.
    await waitFor(() => b.replica.isIdle(), "B idle after its pull");
    expect(b.replica.serverKnownVvJson()).toBe(a.replica.serverKnownVvJson());
    expect(b.replica.hasUnsyncedOps()).toBe(false);
    // A rollup that brought ops is folded into a local snapshot, not
    // written to the WAL row by row.
    expect(b.storage.snapshot).not.toBeNull();

    bridgeA.stop();
    bridgeB.stop();
  }, 30_000);

  test("nothing reaches the server before the batch is reported durable", async () => {
    const dek = Dek.generate();
    const account = await signup(server, dek.clone());
    const a = device(Doc.create(), account.primaryDocId, dek);
    const bridgeA = await attachReplicas(server, account.deviceToken, [a.replica]);
    await waitFor(() => a.replica.isIdle(), "A opened and pulled");
    const tokenB = await registerDevice(server, account.deviceToken, "device-b");
    const b = device(Doc.empty(), account.primaryDocId, dek);
    const bridgeB = await attachReplicas(server, tokenB, [b.replica]);
    await waitFor(() => b.replica.isIdle(), "B opened and pulled");

    // Saved to the mirror and flushed, but not reported durable.
    a.replica.addItem(LIST_MAIN, "held back");
    a.replica.captureLocalOps();
    a.replica.flush();
    bridgeA.pumpOutbox();
    await new Promise((r) => setTimeout(r, 300));
    expect(a.replica.hasUnsyncedOps()).toBe(true);
    expect(serverKnownOps(a.replica)).toBe(0);
    expect(itemTexts(b.replica)).toEqual([]);

    // Reported durable: pushed, acked, broadcast.
    a.storage.markDurable(a.replica);
    bridgeA.pumpOutbox();
    await waitFor(() => synced(a.replica), "push acked once durable");
    await waitFor(() => itemTexts(b.replica).includes("held back"), "broadcast reaches B");

    bridgeA.stop();
    bridgeB.stop();
  }, 30_000);

  // Two private docs on one account, one socket per device. Proves the
  // whole multiplexed path end to end: one `Hello` per socket, an
  // `OpenDoc` per replica, inbound frames routed by `doc_id`, per-doc
  // vectors and acks, and no bleed between docs — on the real server,
  // the real wasm surface, and the real transport.
  test("two private docs sync over one connection per device without bleed", async () => {
    const dekHome = Dek.generate();
    const dekSide = Dek.generate();
    const account = await signup(server, dekHome.clone());
    const sideDocId = await createDoc(server, account.deviceToken);
    expect(sideDocId).not.toBe(account.primaryDocId);

    const homeA = device(Doc.create(), account.primaryDocId, dekHome);
    const sideA = device(Doc.create(), sideDocId, dekSide);
    const bridgeA = await attachReplicas(server, account.deviceToken, [
      homeA.replica,
      sideA.replica,
    ]);
    expect(bridgeA.docIds()).toEqual([account.primaryDocId, sideDocId]);
    // "online" fires once the handshake is done and each replica has
    // sent its OpenDoc; the per-doc open + pull completes after.
    await waitFor(
      () => homeA.replica.isIdle() && sideA.replica.isIdle(),
      "both docs open and pulled",
    );

    // Interleave mutations across the two docs over the one socket.
    const plan: Array<[Device, string]> = [
      [homeA, "home 0"],
      [sideA, "side 0"],
      [homeA, "home 1"],
      [sideA, "side 1"],
    ];
    for (const [d, text] of plan) {
      const before = serverKnownOps(d.replica);
      d.replica.addItem(LIST_MAIN, text);
      commit(d, bridgeA);
      await waitFor(() => synced(d.replica), `${text} acked`);
      expect(serverKnownOps(d.replica)).toBeGreaterThan(before);
    }
    // Each doc counted on its own: one peer each (this device's), and
    // each doc's peer is its own.
    const knownHome = JSON.parse(homeA.replica.serverKnownVvJson()) as Record<string, number>;
    const knownSide = JSON.parse(sideA.replica.serverKnownVvJson()) as Record<string, number>;
    expect(Object.keys(knownHome).length).toBe(1);
    expect(Object.keys(knownSide).length).toBe(1);
    expect(Object.keys(knownHome)).not.toEqual(Object.keys(knownSide));

    // Device B pulls both docs over its own single socket.
    const tokenB = await registerDevice(server, account.deviceToken, "device-b");
    const homeB = device(Doc.empty(), account.primaryDocId, dekHome);
    const sideB = device(Doc.empty(), sideDocId, dekSide);
    const bridgeB = await attachReplicas(server, tokenB, [homeB.replica, sideB.replica]);
    await waitFor(
      () =>
        hex(homeA.replica.fingerprint()) === hex(homeB.replica.fingerprint()) &&
        hex(sideA.replica.fingerprint()) === hex(sideB.replica.fingerprint()),
      "both docs converge",
      10_000,
    );
    expect(itemTexts(homeB.replica)).toEqual(["home 0", "home 1"]);
    expect(itemTexts(sideB.replica)).toEqual(["side 0", "side 1"]);

    // Live broadcast after the pull, in both directions, stays on its
    // own doc.
    await waitFor(
      () => homeB.replica.isIdle() && sideB.replica.isIdle(),
      "B idle on both docs",
    );
    sideB.replica.addItem(LIST_MAIN, "side 2");
    commit(sideB, bridgeB);
    await waitFor(
      () => itemTexts(sideA.replica).includes("side 2"),
      "side broadcast reaches A",
    );
    homeA.replica.addItem(LIST_MAIN, "home 2");
    commit(homeA, bridgeA);
    await waitFor(
      () => itemTexts(homeB.replica).includes("home 2"),
      "home broadcast reaches B",
    );
    expect(itemTexts(homeA.replica)).toEqual(["home 0", "home 1", "home 2"]);
    expect(itemTexts(homeB.replica)).toEqual(["home 0", "home 1", "home 2"]);
    expect(itemTexts(sideA.replica)).toEqual(["side 0", "side 1", "side 2"]);
    expect(itemTexts(sideB.replica)).toEqual(["side 0", "side 1", "side 2"]);

    bridgeA.stop();
    bridgeB.stop();
  }, 30_000);

  test("a doc created mid-session is routed by addReplica and reaches a second device", async () => {
    const dekHome = Dek.generate();
    const dekNew = Dek.generate();
    const account = await signup(server, dekHome.clone());
    const homeA = device(Doc.create(), account.primaryDocId, dekHome);
    const bridgeA = await attachReplicas(server, account.deviceToken, [homeA.replica]);
    await waitFor(() => homeA.replica.isIdle(), "home open and pulled");

    // The web client's create-doc flow: `POST /api/docs`, then a fresh
    // seeded replica handed to the already-open bridge.
    const newDocId = await createDoc(server, account.deviceToken);
    const newA = device(Doc.create(), newDocId, dekNew);
    bridgeA.addReplica(newA.replica);
    expect(bridgeA.docIds()).toEqual([account.primaryDocId, newDocId]);
    expect(() => bridgeA.addReplica(newA.replica)).toThrow();
    await waitFor(() => newA.replica.isIdle(), "new doc opened on the live socket");
    newA.replica.addItem(LIST_MAIN, "fresh 0");
    commit(newA, bridgeA);
    await waitFor(() => synced(newA.replica), "fresh 0 acked");
    expect(serverKnownOps(newA.replica)).toBeGreaterThan(0);
    // Home is untouched by the new doc's traffic.
    expect(serverKnownOps(homeA.replica)).toBe(0);

    const tokenB = await registerDevice(server, account.deviceToken, "device-b");
    const newB = device(Doc.empty(), newDocId, dekNew);
    const bridgeB = await attachReplicas(server, tokenB, [newB.replica]);
    await waitFor(
      () => hex(newA.replica.fingerprint()) === hex(newB.replica.fingerprint()),
      "new doc converges on B",
      10_000,
    );
    expect(itemTexts(newB.replica)).toEqual(["fresh 0"]);

    // The delete-doc flow's bridge half: the doc leaves the routing
    // table and its replica goes offline; Home keeps syncing.
    expect(bridgeA.removeReplica(newDocId)).toBe(true);
    expect(bridgeA.removeReplica(newDocId)).toBe(false);
    expect(bridgeA.docIds()).toEqual([account.primaryDocId]);
    homeA.replica.addItem(LIST_MAIN, "home still live");
    commit(homeA, bridgeA);
    await waitFor(() => synced(homeA.replica), "home push acked after removal");
    expect(serverKnownOps(homeA.replica)).toBeGreaterThan(0);

    bridgeA.stop();
    bridgeB.stop();
  }, 30_000);

  // The fork check against the real server: a device whose store went
  // backwards after a push, and that has written since, is told so on
  // its next pull, stops, and leaves the server's copy alone.
  test("a device whose store went backwards after a push surfaces as forked", async () => {
    const dek = Dek.generate();
    const account = await signup(server, dek.clone());
    const peer = 0x0123456789abcdefn;
    const a = device(Doc.createWithPeer(peer), account.primaryDocId, dek);
    const bridgeA = await attachReplicas(server, account.deviceToken, [a.replica]);
    await waitFor(() => a.replica.isIdle(), "A opened and pulled");
    a.replica.addItem(LIST_MAIN, "one");
    commit(a, bridgeA);
    await waitFor(() => synced(a.replica), "one acked");
    const backup = a.storage.checkpoint();
    a.replica.addItem(LIST_MAIN, "two");
    commit(a, bridgeA);
    await waitFor(() => synced(a.replica), "two acked");
    bridgeA.stop();

    // The store loses the second batch; the device boots from what is
    // left and writes something else.
    a.storage.restore(backup);
    const doc = Doc.emptyWithPeer(peer);
    for (const row of a.storage.ops) {
      doc.replayOplogUpdate(dek.open(new EncryptedBlob(row.nonce, row.ciphertext)));
    }
    doc.finishOplogReplay();
    doc.markPersisted();
    const again = new Replica(
      doc,
      account.primaryDocId,
      dek.clone(),
      a.storage as unknown as ReplicaStorage,
    );
    again.seedBoot(
      a.storage.nextLocalSeq,
      a.storage.ops.length,
      0,
      a.storage.serverKnownVv,
      a.storage.peerChains,
      a.storage.chainEnd,
      a.storage.chain,
    );
    expect(itemTexts(again)).toEqual(["one"]);
    again.addItem(LIST_MAIN, "something else");
    again.captureLocalOps();
    a.storage.markDurable(again);

    const forked: string[] = [];
    const bridge = new SyncBridge({
      replicas: [again],
      codec: { helloFrame, parseHelloResponse, serverFrameDocId, isMembershipsChanged },
      clientName: "monoplan-e2e",
      clientVersion: "0.0.0",
      socketFactory: () =>
        new WebSocket(`${server.wsUrl}/api/sync`, {
          headers: { Authorization: `Bearer ${account.deviceToken}` },
        } as unknown as string[]),
      onReplicaEvent: (ev) => {
        if (ev.kind === "forked") forked.push(ev.message ?? "");
      },
      reconnectBackoff: { baseMs: 50, maxMs: 50, jitter: 0 },
    });
    bridge.start();
    await waitFor(() => forked.length > 0, "forked event");
    expect(again.isForked()).toBe(true);
    expect(again.isIdle()).toBe(false);
    expect(again.isOnline()).toBe(true);
    // The local copy is as the device left it.
    expect(itemTexts(again).sort()).toEqual(["one", "something else"]);
    bridge.stop();

    // The server still holds what was pushed first: a fresh device
    // pulls "one" and "two", and none of the forked device's ops.
    const tokenB = await registerDevice(server, account.deviceToken, "device-b");
    const b = device(Doc.empty(), account.primaryDocId, dek);
    const bridgeB = await attachReplicas(server, tokenB, [b.replica]);
    await waitFor(() => itemTexts(b.replica).length === 2, "B pulled the server's copy");
    expect(itemTexts(b.replica)).toEqual(["one", "two"]);
    bridgeB.stop();
  }, 30_000);

  test("a doc created on another device nudges a live bridge", async () => {
    const dekHome = Dek.generate();
    const account = await signup(server, dekHome.clone());
    const homeA = device(Doc.create(), account.primaryDocId, dekHome);
    let nudges = 0;
    const bridgeA = await attachReplicas(server, account.deviceToken, [homeA.replica], () => {
      nudges += 1;
    });
    await waitFor(() => homeA.replica.isIdle(), "home open and pulled");
    expect(nudges).toBe(0);

    // Device B creates a doc over HTTP; A's open socket hears about it
    // as `MembershipsChanged`, which is the host's cue to re-list
    // `GET /api/docs`. No replica sees the frame and nothing errors
    // (`attachReplicas` rejects on any bridge or replica error).
    const tokenB = await registerDevice(server, account.deviceToken, "device-b");
    await createDoc(server, tokenB);
    await waitFor(() => nudges === 1, "membership nudge reaches device A");
    expect(bridgeA.docIds()).toEqual([account.primaryDocId]);

    bridgeA.stop();
  }, 30_000);
});
