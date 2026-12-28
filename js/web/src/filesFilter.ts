// The Files page's workspace filter (`spec/attachments.md` "Files
// page"): the doc ids picked, or none for every workspace, the default.
// Device-local like the Done view's (`doneFilter.ts`), and read the same
// way: kept verbatim, narrowed to the open docs at read time, so a
// workspace that opens late comes back checked.

import { createSignal } from "solid-js";

const KEY = "monoplan:files-filter";

function load(): string[] {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(KEY) ?? "[]");
    return Array.isArray(parsed) ? parsed.filter((x): x is string => typeof x === "string") : [];
  } catch {
    // Unparseable or no storage: every workspace.
    return [];
  }
}

const [filter, setFilter] = createSignal<readonly string[]>(load());

/** The doc ids picked, open or not; empty is every workspace. */
export const filesFilter = filter;

export function setFilesFilter(docIds: readonly string[]): void {
  setFilter([...docIds]);
  try {
    if (docIds.length === 0) localStorage.removeItem(KEY);
    else localStorage.setItem(KEY, JSON.stringify(docIds));
  } catch {
    // Private mode / quota: the filter just lasts the session.
  }
}

/** The picked workspaces that are open. */
export const pickedFileDocs = (
  picked: readonly string[],
  openDocIds: readonly string[],
): string[] => picked.filter((id) => openDocIds.includes(id));

/** Whether the files of `docId` show, for the picks that are open. */
export const filesFilterAdmits = (picked: readonly string[], docId: string): boolean =>
  picked.length === 0 || picked.includes(docId);
