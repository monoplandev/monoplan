import { createSignal, onCleanup, type Accessor } from "solid-js";
import { useAppI18n } from "./i18n.tsx";
import type { DocEntry } from "./sync/docs.ts";

export type SyncStatus = "offline" | "disconnected" | "syncing" | "synced" | "forked";

/** Whether any doc has local ops the server has not acked. Reads each
 *  doc's `version()`, which bumps on every dispatched event, so a
 *  reactive caller re-runs exactly when the answer can change. A forked
 *  doc is not pending: nothing of it will be sent. */
export function anyDocPending(docs: readonly DocEntry[]): boolean {
  return docs.some((d) => {
    d.app.version();
    return !d.app.forked() && d.app.replica.hasUnsyncedOps();
  });
}

/** The docs whose local copy can no longer sync (`DocApp.forked`). */
export function forkedDocs(docs: readonly DocEntry[]): DocEntry[] {
  return docs.filter((d) => d.app.forked());
}

/** Fold link state, local pending work and forked docs into the status
 *  shown by the dot + label. `pending` and `forked` are whatever scope
 *  the caller cares about (the footer popover: every open doc).
 *  `forked` (a doc whose local copy can no longer sync) outranks the
 *  rest: it does not clear by itself, online or not. */
export function createSyncStatus(
  pending: Accessor<boolean>,
  online: Accessor<boolean>,
  forked: Accessor<boolean> = () => false,
) {
  const { m } = useAppI18n();

  // Browser network reachability, distinct from `online` (the WS link).
  // Lets us split "no network at all" (Offline) from "network is up but
  // we're not connected to the server" (Disconnected).
  const [navOnline, setNavOnline] = createSignal(navigator.onLine);
  const onNet = () => setNavOnline(navigator.onLine);
  window.addEventListener("online", onNet);
  window.addEventListener("offline", onNet);
  onCleanup(() => {
    window.removeEventListener("online", onNet);
    window.removeEventListener("offline", onNet);
  });

  const status = (): SyncStatus => {
    if (forked()) return "forked";
    if (!navOnline()) return "offline";
    if (!online()) return "disconnected";
    return pending() ? "syncing" : "synced";
  };
  const statusLabel = (): string => {
    switch (status()) {
      case "forked":
        return m().nav.forked;
      case "offline":
        return m().nav.offline;
      case "disconnected":
        return m().nav.disconnected;
      case "syncing":
        return m().nav.syncing;
      default:
        return m().nav.synced;
    }
  };
  return { status, statusLabel };
}
