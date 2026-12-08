// The imperative runtime behind the workspace: it owns one `Replica`
// + synced store + op-log persistence per booted doc, the device-row
// writes, and the single WebSocket sync bridge that multiplexes every
// doc's replica for one booted session. `MainApp` calls this
// once during setup and renders the returned `app` / `view` — all the
// lifecycle (effects, `onCleanup`, the visibility handler) registers
// against the calling component's reactive owner, so this must be
// invoked synchronously from a component body, not an async callback.

import {
  createEffect,
  createSignal,
  getOwner,
  onCleanup,
  runWithOwner,
} from "solid-js";
import { Dek, Doc, EncryptedBlob, Replica, wrapDekWithDek } from "@monoplan/core/wasm";
import { IdbStorage, putDevice } from "@monoplan/core";
import { api } from "../api.ts";
import { type Prefs } from "../prefs.ts";
import { type Session } from "../Login.tsx";
import { dekVault } from "./dekVault.ts";
import { unwrapNewMemberships } from "./docKeys.ts";
import { createDocsLayer, type DocsLayer } from "./docs.ts";
import { createFilesHost } from "./files.ts";
import { createHomeApp, createSyncedApp, type DocApp, type HomeApp } from "./store.ts";
import { createSyncBridge, SyncBridge } from "./sync.ts";
import { createViewState } from "./viewState.ts";

/** One account with a doc open on the server right now, as the server
 *  announces it (`ServerFrame::Presence`, `spec/sync-protocol.md`
 *  §Presence). `accountId` is the hyphenated uuid `Session.accountId`
 *  and `Member.account_id` use; `email` is display. */
export type PresentAccount = { accountId: string; email: string };

/** One doc rebuilt from its op log by `BootGate`: the doc and the
 *  opened store. The replica is seeded from the store itself
 *  (`IdbStorage.bootRows`: the `localSeq` counter, the WAL statistics,
 *  what the server is believed to hold, the chain head). */
export type DocBoot = {
  docId: string;
  /** The doc's DEK as held by the session (not consumed; the replica
   *  gets a clone). */
  dek: Dek;
  doc: Doc;
  /** Replica op-log store (the replica stores of IndexedDB `monoplan-web`).
   *  Mandatory — the
   *  replica has no storage-less mode; if IDB can't be opened the boot
   *  fails hard (see `BootGate`) rather than running without local
   *  persistence. */
  storage: IdbStorage;
  /** True when the doc was freshly created (`Doc.create()`) and its
   *  seeded built-ins still need an initial `captureLocalOps`. */
  seeded: boolean;
};

/** Open a doc's local store and rebuild the doc from it, the way the
 *  CLI's `boot_doc` does: bind the peer, load the snapshot (a bare Loro
 *  snapshot), replay every WAL row after it via the deferred replay
 *  API, finalize indexes once, then `markPersisted()` so the WAL
 *  capture cursor covers the replayed ops (what still needs *uploading*
 *  is derived separately, from what the server is known to hold).
 *
 *  With `stablePeer` the doc commits under the peer id stored on its
 *  `docs` row, and the stored chain is that peer's. Without it (no
 *  single-tab lock) the doc runs on a random peer, which has no chain
 *  yet: the store is detached from the stored one so this session can
 *  neither read nor overwrite it.
 *
 *  `whenEmpty` says what a store with nothing in it starts as: `create`
 *  for a doc this device is the first to write (its seeded built-ins
 *  then need a first capture: `seeded`), `empty` for one the server
 *  will fill. A store that holds anything is always replayed: the
 *  stored peer must never restart from an empty doc over its own
 *  saved ops. */
export async function openStoredDoc(
  docId: string,
  dek: Dek,
  opts: { stablePeer: boolean; whenEmpty: "create" | "empty" },
): Promise<{ storage: IdbStorage; doc: Doc; seeded: boolean }> {
  const storage = await IdbStorage.open(docId);
  // The peer must be bound at construction: before `Doc.create`'s
  // builtin seed commits and before the replay import (Loro resumes
  // the peer's counter from the imported history).
  const peerId = opts.stablePeer ? storage.peerId() : null;
  if (peerId === null) storage.detachChain();
  const rows = storage.bootRows();
  if (!rows.snapshot && rows.replay.length === 0) {
    if (opts.whenEmpty === "create") {
      const doc = peerId !== null ? Doc.createWithPeer(peerId) : Doc.create();
      return { storage, doc, seeded: true };
    }
    const doc = peerId !== null ? Doc.emptyWithPeer(peerId) : Doc.empty();
    return { storage, doc, seeded: false };
  }
  const doc = peerId !== null ? Doc.emptyWithPeer(peerId) : Doc.empty();
  if (rows.snapshot) {
    doc.replayOplogUpdate(
      dek.open(new EncryptedBlob(rows.snapshot.nonce, rows.snapshot.ciphertext)),
    );
  }
  for (const r of rows.replay) {
    doc.replayOplogUpdate(dek.open(new EncryptedBlob(r.nonce, r.ciphertext)));
  }
  doc.finishOplogReplay();
  doc.markPersisted();
  return { storage, doc, seeded: false };
}

/** Everything `BootGate` rebuilds before the runtime can start: every
 *  doc the session can open (Home first) and the account's prefs. */
export type BootInfo = {
  docs: DocBoot[];
  /** True while this tab holds the single-tab lock: every doc is then
   *  bound to the stable peer id on its own `docs` row
   *  (`IdbStorage.peerId`), as is a doc created or joined mid-session.
   *  False → random peers. */
  stablePeers: boolean;
  /** Whatever was in the `prefs` store for this account at boot. Null
   *  if the row was missing (first run for this account on this
   *  device). */
  prefs: Prefs | null;
};

/** The per-doc half of the runtime: one replica, one synced store, and
 *  the op-log persistence rhythm around them. Every doc gets one; the
 *  bridge multiplexes their replicas over a single socket. */
type DocRuntime<A extends DocApp = DocApp> = {
  app: A;
  replica: Replica;
  /** Write the just-committed mutation as a durable op row. Must run
   *  before `replica.flush()`. */
  capture: () => void;
  /** The "we just round-tripped with the server for this doc" pulse:
   *  drain events, fold if the WAL crossed the threshold, re-arm the
   *  idle fold. */
  onServerFrame: () => void;
  /** The after-local-flush pulse (everything but the drain). */
  onLocalFlush: () => void;
  foldNow: () => void;
  /** Resolves once queued IDB writes for this doc have landed. */
  flushed: () => Promise<void>;
  /** Stop the persistence rhythm (the idle fold timer). Also runs on the
   *  owner's cleanup; called early when a doc is removed mid-session. */
  dispose: () => void;
};

/** Build one doc's replica + store + persistence rhythm. `pumpOutbox`
 *  is resolved lazily because the bridge that owns it is constructed
 *  after every doc runtime exists. `makeApp` picks the store: the Home
 *  doc's (`createHomeApp`, which owns Focus) or a shared doc's
 *  (`createSyncedApp`). Registers `onCleanup` against the calling
 *  owner. */
function createDocRuntime<A extends DocApp>(
  boot: DocBoot,
  pumpOutbox: () => void,
  makeApp: (replica: Replica) => A,
): DocRuntime<A> {
  const storage = boot.storage;
  // `Replica` consumes its Dek argument, and the session-level Dek
  // must stay valid across MainApp remounts (anonymous → authed swap
  // remounts this whole tree on the Session key). So clone for the
  // replica; the original on the session is untouched. The `IdbStorage`
  // mirror is handed in as the replica's `ReplicaStorage`: capture,
  // remote-apply, the sync state and the chain all flow through it.
  const replica = new Replica(boot.doc, boot.docId, boot.dek.clone(), storage);
  // Seed the replica with what the store loaded: the localSeq counter,
  // the WAL fold statistics, what the server is believed to hold (the
  // push base), the chain values seen for other peers, and the chain
  // head over this device's own ops.
  const rows = storage.bootRows();
  replica.seedBoot(
    rows.lastLocalSeq,
    rows.replay.length,
    rows.walBytes,
    rows.serverKnownVv,
    rows.peerChains,
    rows.chainEnd,
    rows.chain,
  );
  const app = makeApp(replica);

  // ---------- Replica op-log persistence (IdbStorage) ----------
  //
  // The replica's `LocalStorage` trait does the heavy lifting: local
  // commits become WAL rows via `captureLocalOps`, remote ops are
  // mirrored inside `handleServerBytes`, and the outbox drives the push.
  // The web host's job is just the CLI's `persist_replica_state` rhythm,
  // adapted for IDB's async durability:
  //
  //   - `capture()` (before every `flush()`) saves the just-committed
  //     mutation as a WAL row, with the chain head over it.
  //   - `compact()` folds the log into a fresh snapshot.
  //   - The durability hook: a WAL row is in the storage mirror first
  //     and on disc a moment later, and the replica pushes none of a
  //     batch's ops until told the batch is on disc. So the server never
  //     holds an op a reload of this tab could fail to bring back. The
  //     store calls the hook when the IDB transaction holding a local
  //     batch (and every write queued before it) has committed; that
  //     covers the batches the replica saves on its own too (before a
  //     pull, before a push, when importing).
  storage.setOnLocalWalDurable((localSeq) => {
    try {
      replica.notifyWalDurable(localSeq);
    } catch (e) {
      console.error("notifyWalDurable failed:", e);
      return;
    }
    pumpOutbox();
  });
  const capture = (): void => {
    try {
      replica.captureLocalOps();
    } catch (e) {
      console.error("captureLocalOps failed:", e);
    }
  };
  // Snapshot export is O(doc) on the main thread (tens of ms at ~10k
  // lifetime items under wasm), and this runs on the per-ack pulse —
  // i.e. one RTT after *every* local mutation. Unthresholded it turned
  // each keystroke into a whole-doc export; see spec/list-perf-plan.md.
  // So the hot pulse only folds once the WAL crosses ≥250 rows (or the
  // byte safety net), and a quiet-period timer (below) folds whatever's
  // left so short sessions don't boot into a long WAL replay. Folding
  // is independent of sync state (spec/vv-wal-separation.md): unsent
  // local ops survive inside the full-history snapshot, so anonymous
  // and authed sessions compact identically.
  const COMPACT_MAX_WAL_ROWS = 250;
  const COMPACT_MAX_WAL_BYTES = 8 * 1024 * 1024;
  const COMPACT_IDLE_MS = 20_000;
  const compactIfWalExceeds = (): void => {
    try {
      replica.snapshotIfWalExceeds(COMPACT_MAX_WAL_ROWS, COMPACT_MAX_WAL_BYTES);
    } catch (e) {
      console.error("snapshotIfWalExceeds failed:", e);
    }
  };
  const foldNow = (): void => {
    try {
      replica.forceSnapshot();
    } catch (e) {
      console.error("forceSnapshot failed:", e);
    }
  };
  // Debounced idle fold-down: re-armed on every server round-trip, so
  // it fires once things go quiet and folds any remaining WAL rows.
  let compactIdleTimer: ReturnType<typeof setTimeout> | undefined;
  const scheduleIdleCompact = (): void => {
    clearTimeout(compactIdleTimer);
    compactIdleTimer = setTimeout(foldNow, COMPACT_IDLE_MS);
  };
  const dispose = (): void => {
    clearTimeout(compactIdleTimer);
    storage.setOnLocalWalDurable(null);
  };
  onCleanup(dispose);

  // Capture local commits before the push reads the outbox — both
  // anonymous and authed need durable op rows.
  app.setBeforeFlush(capture);

  const onLocalFlush = (): void => {
    compactIfWalExceeds();
    scheduleIdleCompact();
  };
  const onServerFrame = (): void => {
    app.drainEvents();
    // The replica already mirrored remote ops into the WAL inside
    // `handleServerBytes`. Fold if the WAL crossed the threshold
    // (this pulse fires one RTT after every mutation).
    onLocalFlush();
  };

  return {
    app,
    replica,
    capture,
    onServerFrame,
    onLocalFlush,
    foldNow,
    flushed: () => storage.whenFlushed(),
    dispose,
  };
}

/** Hook a doc runtime's after-flush pulse: push the outbox over the
 *  bridge (authed) and run the local persistence rhythm. */
function wireFlush(r: DocRuntime, bridge: SyncBridge | null): void {
  r.app.setOnFlush(() => {
    bridge?.pumpOutbox();
    r.onLocalFlush();
  });
}

export function createWorkspaceRuntime(props: {
  session: Session;
  boot: BootInfo;
  setOnline: (b: boolean) => void;
  setLastSyncAt: (ts: number | null) => void;
  logout: () => void;
  /** The server closed a doc on us (membership removed, or the doc
   *  deleted elsewhere) and the runtime has already forgotten it on
   *  this device. `name` is what the doc called itself, if it had a
   *  name; the UI tells the person. */
  onDocClosed?: (docId: string, name: string | null) => void;
}) {
  let bridge: SyncBridge | null = null;
  const pumpOutbox = (): void => bridge?.pumpOutbox();
  // Who has each doc open on the server right now, per doc id, as last
  // announced. The server only speaks when more than one account is
  // present, so a missing entry means "only me"; the whole map resets
  // when the socket drops, since a reconnect starts from "only me" too.
  // Anonymous sessions never populate it.
  const [presence, setPresence] = createSignal<Record<string, PresentAccount[]>>({});
  const forgetPresence = (docId: string): void => {
    setPresence((prev) => {
      if (!(docId in prev)) return prev;
      const next = { ...prev };
      delete next[docId];
      return next;
    });
  };
  // One runtime per booted doc, keyed by doc id. The Home doc's `app`
  // is what the workspace renders today; the others sync headlessly
  // until the cross-doc lenses land (`spec/sharing-plan.md` Phase 5).
  const runtimes = new Map<string, DocRuntime>();
  // Docs this device is leaving right now (`leaveDoc`): the server's
  // `DocClosed` for one of these is our own doing, not a removal.
  const leaving = new Set<string>();
  // Docs on their way into `runtimes` (`openNewDoc` awaits the vault
  // and the op-log store first), and creates whose server reply is
  // still out: what keeps `joinDoc`, `createDoc` and `relistDocs` from
  // opening one doc twice.
  const opening = new Map<string, Promise<string>>();
  const creating = new Set<Promise<string>>();
  // The Home doc is the one with Focus, so it alone gets the Home app.
  let home: DocRuntime<HomeApp> | undefined;
  for (const b of props.boot.docs) {
    if (b.docId === props.session.primaryDocId) {
      home = createDocRuntime(b, pumpOutbox, createHomeApp);
      runtimes.set(b.docId, home);
    } else {
      runtimes.set(b.docId, createDocRuntime(b, pumpOutbox, createSyncedApp));
    }
  }
  if (!home) throw new Error("boot has no Home doc");
  const app = home.app;
  const docApps = new Map<string, DocApp>(
    [...runtimes].map(([id, r]) => [id, r.app]),
  );
  // The personal layer: doc map, reverse index, routed mutations and
  // the merged lenses (`docs.ts`). The UI renders from this.
  const docs: DocsLayer = createDocsLayer(
    app,
    [...runtimes.values()].map((r) => r.app),
  );
  // Attachments' host half (`files.ts`): uploads and downloads for the
  // task surface, and each doc's purge / sweep housekeeping, pulsed
  // from the sync bridge below.
  const files = createFilesHost({
    anonymous: props.session.anonymous,
    appOf: (docId) => runtimes.get(docId)?.app,
  });
  onCleanup(() => files.dispose());
  // Reactive owner of this runtime, so a doc created later from an
  // event handler can register its cleanups against the same lifetime.
  const owner = getOwner();

  if (import.meta.env.DEV) {
    const w = window as unknown as {
      __app?: DocApp;
      __apps?: Map<string, DocApp>;
      __docs?: DocsLayer;
    };
    w.__app = app;
    w.__apps = docApps;
    w.__docs = docs;
    onCleanup(() => {
      delete w.__app;
      delete w.__apps;
      delete w.__docs;
    });
  }

  // Workspace view lives at this level so it persists independently of
  // the device-frontier write (`viewState.ts`).
  const { view, setView } = createViewState(docs, props.boot.prefs, props.session.accountId);

  // Persist the device row: identity + the "last synced" stamp
  // (observability only; the sync path reads neither). Anonymous
  // sessions skip, there is no server identity to record.
  const persistDeviceNow = async (): Promise<void> => {
    if (props.session.anonymous) return;
    await putDevice(props.session.accountId, {
      accountId: props.session.accountId,
      primaryDocId: props.session.primaryDocId,
      email: props.session.email!,
      serverUrl: window.location.origin,
      deviceId: props.session.deviceId!,
      lastSyncAt: Date.now(),
    });
  };

  // Anonymous sessions are local-only by definition — no account on the
  // server to authenticate to. Skip the WebSocket pump entirely; local
  // commits still persist through each runtime's `capture()`.
  if (!props.session.anonymous) {
    bridge = createSyncBridge({
      // Every booted doc's replica; the bridge routes inbound frames by
      // `doc_id` and stamps outbound ones.
      replicas: [...runtimes.values()].map((r) => r.replica),
      onChange: (kind) => {
        if (kind === "online") {
          props.setOnline(true);
          props.setLastSyncAt(Date.now());
          // Whatever the account joined or created while this tab was
          // offline (or never heard a nudge for).
          relistDocs();
          // Removals made while offline, here or elsewhere.
          for (const docId of runtimes.keys()) files.pulse(docId);
        }
        if (kind === "offline") {
          props.setOnline(false);
          setPresence({});
        }
        // `drain` fires after every recv-frame pump and every outbox
        // flush, so it's the natural pulse for "we just round-tripped
        // with the server" — even when no app events were produced.
        if (kind === "drain") props.setLastSyncAt(Date.now());
      },
      onServerFrame: (docId) => {
        runtimes.get(docId)?.onServerFrame();
        files.pulse(docId);
        saveDeviceSoon();
      },
      onMembershipsChanged: () => relistDocs(),
      onAuthFailed: () => void props.logout(),
      // Connection-level problems no replica sees: a rejected or timed
      // out handshake, a frame for a doc nothing routes.
      onError: (message) => console.error("sync: connection error:", message),
      // `docClosed`: the server refused our `OpenDoc` (`DocRejected`)
      // or unbound the doc mid-session (`DocClosed`): this account is
      // no longer a member, or the doc is gone. Either way a reconnect
      // would only be refused again, so forget the doc here and now —
      // the same local teardown as deleting it, minus the HTTP call.
      // Home is never closed by the server; if it ever were, the next
      // reconnect would surface it again rather than wipe the account's
      // own doc from under it.
      onReplicaEvent: (ev, docId) => {
        if (ev.kind === "presence") {
          const emails = ev.presenceEmails;
          const list = ev.presenceAccountIds.map((accountId, i) => ({
            accountId,
            email: emails[i] ?? "",
          }));
          setPresence((prev) => ({ ...prev, [docId]: list }));
          return;
        }
        // The fork check failed: this device's copy of the doc can no
        // longer sync, and the replica has stopped for it. Said in the
        // status popover (`nav.tsx`). The replica forgets on disconnect
        // and finds the same thing on the next pull, so the fact is
        // kept here across reconnects and cleared only by a pull that
        // completes.
        if (ev.kind === "forked") {
          console.error(`sync: doc ${docId} can no longer sync:`, ev.message);
          runtimes.get(docId)?.app.setForked(true);
          return;
        }
        if (ev.kind === "pulledInitial") {
          runtimes.get(docId)?.app.setForked(false);
          return;
        }
        // Protocol / storage / import failures the replica reports and
        // carries on from (or disconnects itself over). Nothing else
        // shows them, and a doc that stops syncing with a healthy
        // socket is otherwise silent.
        if (ev.kind === "error") {
          console.error(`sync: replica error on doc ${docId}:`, ev.message);
          return;
        }
        if (ev.kind !== "docClosed") return;
        if (docId === props.session.primaryDocId) {
          console.error("sync: server closed the Home doc:", ev.message);
          return;
        }
        const r = runtimes.get(docId);
        if (!r) return;
        const name = r.app.state.settings.docName ?? null;
        // Our own leave (`leaveDoc`): expected, so no notice.
        const own = leaving.has(docId);
        if (!own) console.warn(`sync: doc ${docId} closed by the server:`, ev.message);
        void forgetOpenDoc(docId, r);
        if (!own) props.onDocClosed?.(docId, name);
      },
    });
    const b = bridge;
    for (const r of runtimes.values()) wireFlush(r, b);
    bridge.start();
    onCleanup(() => b.stop());
  } else {
    // Anonymous sessions have no server round-trips to pulse off, but
    // the WAL still needs bounding — fold on the same thresholds after
    // every local flush.
    for (const r of runtimes.values()) wireFlush(r, null);
  }

  // ---------- Device config: light writes on each server round-trip ----------
  //
  // Refreshes the "last synced" stamp (observability) on a coarse
  // debounce.
  let deviceTimer: ReturnType<typeof setTimeout> | null = null;
  const saveDeviceSoon = (): void => {
    if (props.session.anonymous) return;
    if (deviceTimer) clearTimeout(deviceTimer);
    deviceTimer = setTimeout(() => {
      deviceTimer = null;
      void persistDeviceNow().catch((e) => {
        console.error("device save failed:", e);
      });
    }, 500);
  };
  const watchVersion = (r: DocRuntime): void => {
    createEffect(
      () => r.app.version(),
      () => { saveDeviceSoon(); },
    );
  };
  for (const r of runtimes.values()) watchVersion(r);

  // Open a doc that did not exist in this session at boot: register
  // its key on the session and in the vault, open its op-log store,
  // build its runtime, route it over the live bridge and add it to the
  // layer. Shared by `createDoc` (a seeded `Doc.create`, named) and
  // `joinDoc` (an empty doc, which the first pull fills; or, if this
  // browser still holds a local copy from an earlier session, that
  // copy replayed).
  const openNewDoc = (
    docId: string,
    dek: Dek,
    opts: { seeded: boolean; name: string | null },
  ): Promise<string> => {
    const p = openNewDocInner(docId, dek, opts).finally(() => opening.delete(docId));
    opening.set(docId, p);
    return p;
  };
  const openNewDocInner = async (
    docId: string,
    dek: Dek,
    opts: { seeded: boolean; name: string | null },
  ): Promise<string> => {
    props.session.docKeys.set(docId, dek);
    try {
      await dekVault.putDocKey(docId, dek);
    } catch (e) {
      // The doc still opens this session; the next boot's `GET /api/docs`
      // refresh re-learns it (`App.tsx` `refreshDocKeys`).
      console.warn("openNewDoc: vaulting the doc failed:", e);
    }
    const { storage, doc, seeded } = await openStoredDoc(docId, dek, {
      stablePeer: props.boot.stablePeers,
      whenEmpty: opts.seeded ? "create" : "empty",
    });
    // Same attribution as the docs booted in `App.tsx`: a doc created or
    // joined mid-session is only ever reached from an authed session.
    if (!props.session.anonymous) doc.setAuthor(props.session.accountId);
    const boot: DocBoot = { docId, dek, doc, storage, seeded };
    const r = runWithOwner(owner, () => createDocRuntime(boot, pumpOutbox, createSyncedApp));
    if (!r) throw new Error("runtime owner is gone");
    runtimes.set(docId, r);
    docApps.set(docId, r.app);
    wireFlush(r, bridge);
    runWithOwner(owner, () => watchVersion(r));
    if (seeded) {
      // Name first so the seed and the name travel as one WAL row / one
      // push, then persist and route.
      if (opts.name?.trim()) r.app.setDocName(opts.name);
      r.capture();
    }
    bridge?.addReplica(r.replica);
    docs.addDoc(r.app);
    return docId;
  };

  // Create a doc the account owns and open it in this session
  // (`spec/sharing-plan.md` Phase 5): a fresh DEK wrapped under the Home
  // DEK is registered with the server, vaulted, and the doc is seeded
  // like Home (`Doc.create`), booted into its own runtime, routed over
  // the live bridge and named. Rejected on anonymous sessions, which
  // have no server to own the doc. The returned promise resolves to the
  // new doc id once it is in `docs`.
  const createDoc = async (name: string): Promise<string> => {
    if (props.session.anonymous) {
      throw new Error("sign in to create a workspace");
    }
    const homeDek = props.session.dek;
    const dek = Dek.generate();
    const wrapped = wrapDekWithDek(homeDek, dek);
    const run = (async () => {
      const { doc_id: docId } = await api.createDoc({
        wrapped_dek: wrapped.ciphertext,
        wrapped_dek_nonce: wrapped.nonce,
      });
      return openNewDoc(docId, dek, { seeded: true, name });
    })();
    // The server's nudge for this very doc can beat the reply above;
    // `relistDocs` waits for the create so it never opens the doc
    // unseeded first.
    creating.add(run);
    try {
      return await run;
    } finally {
      creating.delete(run);
    }
  };

  // Open a doc this account just joined through a sharing link
  // (`spec/sharing-plan.md` §Invites): the membership already exists on
  // the server and `dek` came out of the link, so there is nothing to
  // register. The doc starts empty here, exactly like a non-Home doc
  // first seen on a device at boot, and the first pull fills it once
  // the bridge opens it. A doc already open (the link was the
  // account's own, or a second accept) is left alone.
  const joinDoc = async (docId: string, dek: Dek): Promise<string> => {
    if (runtimes.has(docId)) return docId;
    // `relistDocs` got there first (the server's nudge beat the accept
    // reply): the same doc, already on its way in.
    const inFlight = opening.get(docId);
    if (inFlight) return inFlight;
    return openNewDoc(docId, dek, { seeded: false, name: null });
  };

  // Learn about docs the account joined or created on another device
  // (or in another tab) while this session is live, without a reload
  // (`spec/sharing-plan.md` §Learning about memberships): re-list
  // `GET /api/docs`, unwrap what this session lacks under the Home DEK
  // and open each like a joined doc (empty; the first pull fills it).
  // Runs on every `online` and on the server's
  // `MembershipsChanged` nudge. Add-only: a doc the list no longer
  // names leaves through `DocClosed` / `DocRejected`. One request at a
  // time; a call while one is in flight, or a doc forgotten meanwhile
  // (which a stale reply would resurrect), drops that reply and asks
  // again. Best-effort: a failure waits for the next trigger.
  let relisting = false;
  let relistStale = false;
  const relistDocs = (): void => {
    if (props.session.anonymous) return;
    if (relisting) {
      relistStale = true;
      return;
    }
    relisting = true;
    void (async () => {
      try {
        const resp = await api.listDocs();
        // A create whose reply is still in flight owns its doc.
        await Promise.allSettled([...creating]);
        if (relistStale) return;
        const fresh = unwrapNewMemberships(
          props.session.dek,
          props.session.primaryDocId,
          resp.memberships,
          { has: (id: string) => runtimes.has(id) || opening.has(id) },
        );
        for (const [docId, dek] of fresh) {
          await openNewDoc(docId, dek, { seeded: false, name: null });
        }
      } catch (e) {
        console.warn("docs re-list skipped:", e);
      } finally {
        relisting = false;
        if (relistStale) {
          relistStale = false;
          relistDocs();
        }
      }
    })();
  };

  // Forget an open non-Home doc on this device, in an order where a
  // failure part-way leaves nothing half-alive: the view leaves the
  // doc, the replica stops routing, the layer and runtime maps forget
  // it, and the key (session + vault) and the local op log go last.
  // Shared by `deleteDoc` (after the server agreed) and the server's
  // own `DocClosed` / `DocRejected` (membership removed, doc deleted
  // elsewhere). Other devices of this account learn on their next boot
  // (`refreshDocKeys` in App.tsx) or from their own `DocClosed`.
  const forgetOpenDoc = async (docId: string, r: DocRuntime): Promise<void> => {
    if (docs.viewDocId(view()) === docId)
      setView({ kind: "list", id: "inbox" });
    if (relisting) relistStale = true;
    forgetPresence(docId);
    files.forget(docId);
    bridge?.removeReplica(docId);
    docs.removeDoc(docId);
    runtimes.delete(docId);
    docApps.delete(docId);
    r.dispose();
    props.session.docKeys.delete(docId);
    try {
      await dekVault.removeDocKey(docId);
    } catch (e) {
      // Next boot's `GET /api/docs` refresh drops it from the vault.
      console.warn("forgetDoc: removing the vault entry failed:", e);
    }
    try {
      await r.flushed();
      await IdbStorage.wipe(docId);
    } catch (e) {
      console.warn("forgetDoc: wiping the local op log failed:", e);
    }
  };

  // Delete a doc the account owns and forget it on this device. The
  // server goes first (owner-only; it refuses the primary doc, as does
  // the guard here — Home is non-deletable, `spec/sharing-plan.md`); a
  // refusal leaves everything in place. Deletion is unilateral: other
  // members' live sessions get `DocClosed` and forget it the same way
  // (above); this device is spared that frame and tears down here.
  const deleteDoc = async (docId: string): Promise<void> => {
    if (props.session.anonymous) {
      throw new Error("sign in to delete a workspace");
    }
    if (docId === props.session.primaryDocId) {
      throw new Error("the Home workspace cannot be deleted");
    }
    const r = runtimes.get(docId);
    if (!r) throw new Error(`deleteDoc: no open doc ${docId}`);
    await api.deleteDoc(docId);
    await forgetOpenDoc(docId, r);
  };

  // Leave a shared doc this account does not own and forget it on this
  // device (`spec/sharing-plan.md` §Member removal): the member removes
  // themself on the server, which refuses a sole owner (409), then the
  // local teardown is the same as after a delete. Unlike delete, the
  // server sends `DocClosed` to every session of the leaver, this
  // one's included (in the macOS app the engine shares this device's
  // token and has to hear it), so the doc is marked as leaving for the
  // duration: the handler above forgets it without the "you were
  // removed" notice, and whichever of the frame and the HTTP reply
  // lands first does the forgetting.
  const leaveDoc = async (docId: string): Promise<void> => {
    if (props.session.anonymous) {
      throw new Error("sign in to leave a workspace");
    }
    if (docId === props.session.primaryDocId) {
      throw new Error("the Home workspace cannot be left");
    }
    if (!runtimes.has(docId)) throw new Error(`leaveDoc: no open doc ${docId}`);
    leaving.add(docId);
    try {
      await api.removeMember(docId, props.session.accountId);
      const r = runtimes.get(docId);
      if (r) await forgetOpenDoc(docId, r);
    } finally {
      leaving.delete(docId);
    }
  };

  // Freshly-created Home doc (signup, or a brand-new anonymous doc): drop
  // the core's single welcome item into Inbox (`seedWelcome`, the same
  // seed the CLI and macOS host write) and persist as the first op row so a
  // reload before any user mutation still has something to replay. Same
  // for anonymous and signed-up sessions. Seeding goes through the normal
  // mutation path, so it commits and (for authed sessions) pushes to the
  // server via the outbox; Genesis in the core stays a clean empty
  // baseline (see App.tsx boot). Guard on emptiness so a re-entrant boot
  // can't double-seed.
  for (const b of props.boot.docs) {
    if (!b.seeded) continue;
    const r = runtimes.get(b.docId)!;
    if (r === home && Object.keys(app.state.itemsById).length === 0) {
      app.seedWelcome();
    }
    r.capture();
  }

  const onVisibility = () => {
    if (document.visibilityState === "hidden") {
      if (deviceTimer) clearTimeout(deviceTimer);
      // Persist any uncommitted local op, then fold the whole WAL so
      // the next boot has a fresh base — safe regardless of sync state
      // (unsent ops survive folding; the push derives them from
      // `serverKnownVv`). Best-effort, every doc.
      for (const r of runtimes.values()) {
        r.capture();
        r.foldNow();
      }
      void persistDeviceNow().catch(() => {});
    }
  };
  document.addEventListener("visibilitychange", onVisibility);
  onCleanup(() => {
    document.removeEventListener("visibilitychange", onVisibility);
    if (deviceTimer) clearTimeout(deviceTimer);
  });

  /** The accounts with `docId` open on the server right now, this
   *  account's own included when the server listed it; empty when the
   *  server has said nothing (alone on the doc, offline, anonymous). */
  const presenceOf = (docId: string): PresentAccount[] => presence()[docId] ?? [];

  return {
    app,
    docApps,
    docs,
    files,
    view,
    setView,
    createDoc,
    joinDoc,
    deleteDoc,
    leaveDoc,
    presence: presenceOf,
  };
}
