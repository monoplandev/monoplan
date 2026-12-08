// A forked doc on the web (`spec/sync-protocol.md` "Fork check"): the
// per-doc fact on the store, what the status popover derives from it
// (`syncFacts.tsx`), and the console's sync table. The replica event
// that sets the fact is covered in `js/core/test/replica-storage.test.ts`
// and `sync-e2e.test.ts`; the runtime copies it onto the store.

import { expect, test } from "bun:test";
import { createRoot, flush } from "solid-js";
import { Dek, Doc, Replica } from "@monoplan/core/wasm";
import type { ReplicaStorage } from "@monoplan/core/wasm";
import { MemReplicaStorage } from "../../core/test/mem-replica-storage.ts";
import { createHomeApp, createSyncedApp, type DocApp, type HomeApp } from "../src/sync/store.ts";
import { createDocsLayer, type DocsLayer } from "../src/sync/docs.ts";
import { anyDocPending, forkedDocs } from "../src/syncFacts.tsx";
import { syncFactsRows } from "../src/consoleApi.ts";

const HOME = "00000000-0000-0000-0000-00000000000a";
const OTHER = "00000000-0000-0000-0000-00000000000b";

function replicaFor(docId: string): Replica {
  // Empty docs: nothing of their own to push.
  return new Replica(
    Doc.empty(),
    docId,
    Dek.generate(),
    new MemReplicaStorage() as unknown as ReplicaStorage,
  );
}

function setup(): { home: HomeApp; other: DocApp; layer: DocsLayer; dispose: () => void } {
  return createRoot((dispose) => {
    const home = createHomeApp(replicaFor(HOME));
    const other = createSyncedApp(replicaFor(OTHER));
    const layer = createDocsLayer(home, [other]);
    return { home, other, layer, dispose };
  });
}

test("a doc is not forked until told so, and stays so until told otherwise", () => {
  const { home, other, layer, dispose } = setup();
  expect(home.forked()).toBe(false);
  expect(other.forked()).toBe(false);
  expect(forkedDocs(layer.docs())).toEqual([]);

  other.setForked(true);
  flush();
  expect(other.forked()).toBe(true);
  expect(home.forked()).toBe(false);
  expect(forkedDocs(layer.docs()).map((d) => d.docId)).toEqual([OTHER]);

  // A completed pull clears it.
  other.setForked(false);
  flush();
  expect(forkedDocs(layer.docs())).toEqual([]);
  dispose();
});

test("a forked doc is not counted as pending", () => {
  const { home, other, layer, dispose } = setup();
  expect(anyDocPending(layer.docs())).toBe(false);

  // Local work the server has not taken: pending.
  other.addItem("inbox", "unsent");
  flush();
  expect(other.hasUnsyncedOps()).toBe(true);
  expect(anyDocPending(layer.docs())).toBe(true);

  // Forked: the ops are still unsent, and never will be sent.
  other.setForked(true);
  flush();
  expect(other.hasUnsyncedOps()).toBe(true);
  expect(anyDocPending(layer.docs())).toBe(false);

  // Another doc's pending work still counts.
  home.addItem("inbox", "also unsent");
  flush();
  expect(anyDocPending(layer.docs())).toBe(true);
  dispose();
});

test("the console's sync table says forked, online or not", () => {
  const { other, layer, dispose } = setup();
  other.addItem("inbox", "unsent");
  flush();
  const statusOf = (online: boolean) =>
    syncFactsRows(layer, online).find((r) => r.docId === OTHER)!.status;
  expect(statusOf(true)).toBe("pending");
  expect(statusOf(false)).toBe("offline");

  other.setForked(true);
  flush();
  expect(statusOf(true)).toBe("forked");
  expect(statusOf(false)).toBe("forked");
  const row = syncFactsRows(layer, true).find((r) => r.docId === OTHER)!;
  expect(row.serverOps).toBe(0);
  expect(row.serverPeers).toBe(0);
  dispose();
});
