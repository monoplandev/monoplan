// `monoplan.sync()` in the devtools console: the per-workspace sync
// facts (status, server ops, epoch, fingerprint, counts, doc id) that used to
// be the Settings dialog's Advanced section. A console table reads
// better than a dialog for comparing two devices, and nothing else
// needed the section. Direct replica reads, no reactivity, so it works
// from the console with no owner.

import type { DocsLayer } from "./sync/docs.ts";

export interface SyncFactsRow {
  workspace: string;
  docId: string;
  /** "synced" when nothing is unsent and the link is up; "forked"
   *  when this device's copy of the workspace can no longer sync. */
  status: "synced" | "pending" | "offline" | "forked";
  /** How many ops, over all peers, this device believes the server
   *  holds. Two devices in sync show the same number. */
  serverOps: number;
  /** How many peers those ops belong to. */
  serverPeers: number;
  epoch: number | null;
  fingerprint: string;
  items: number;
  lists: number;
}

export function syncFactsRows(docs: DocsLayer, online: boolean): SyncFactsRow[] {
  return docs.docs().map((entry) => {
    const app = entry.app;
    const pending = app.replica.hasUnsyncedOps();
    const epoch = app.replica.serverEpoch();
    const known = JSON.parse(app.replica.serverKnownVvJson()) as Record<string, number>;
    return {
      workspace: entry.home ? "Personal" : (app.state.settings.docName ?? "(untitled)"),
      docId: app.docId,
      status: app.forked() ? "forked" : !online ? "offline" : pending ? "pending" : "synced",
      serverOps: Object.values(known).reduce((n, c) => n + c, 0),
      serverPeers: Object.keys(known).length,
      epoch: epoch === undefined ? null : Number(epoch),
      fingerprint: hex(app.replica.fingerprint()),
      items: Object.keys(app.state.itemsById).length,
      lists: app.state.listsOrder.length,
    };
  });
}

function hex(buf: Uint8Array): string {
  let s = "";
  for (let i = 0; i < buf.length; i++) s += buf[i].toString(16).padStart(2, "0");
  return s;
}

/** Install the global; once per page, from `Workspace`. */
export function installConsoleApi(docs: DocsLayer, online: () => boolean): void {
  (window as unknown as Record<string, unknown>).monoplan = {
    sync(): SyncFactsRow[] {
      const rows = syncFactsRows(docs, online());
      console.table(rows);
      return rows;
    },
  };
}
