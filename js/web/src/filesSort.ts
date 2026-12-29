// The Files page's order (`spec/attachments.md` "Files page"), picked by
// its column names: the Mac's rule (`FileSort.swift`) and the same
// stored form. The rows arrive newest first (`filePageRows`) and are put
// in this order in memory. Device-local, like the page's filter
// (`filesFilter.ts`).

import { createSignal } from "solid-js";
import type { FilePageRow } from "./filesPage.ts";

export type FileSortKey = "name" | "workspace" | "added" | "size";

export interface FileSort {
  readonly key: FileSortKey;
  readonly ascending: boolean;
}

/** The order the rows are read in, and the default. */
export const NEWEST: FileSort = { key: "added", ascending: false };

const KEYS: readonly string[] = ["name", "workspace", "added", "size"];
const STORAGE_KEY = "monoplan:files-sort";

/** The order after a click on a column's name: the column's own way
 *  round first (names from A, the newest and the largest at the top),
 *  turned round when it is the order already. */
export const resorted = (sort: FileSort, key: FileSortKey): FileSort =>
  sort.key === key
    ? { key, ascending: !sort.ascending }
    : { key, ascending: key === "name" || key === "workspace" };

/** The key, after a minus when it descends. */
export const storedFileSort = (sort: FileSort): string =>
  (sort.ascending ? "" : "-") + sort.key;

/** Newest first for what is no order. */
export function parseFileSort(stored: string | null): FileSort {
  const ascending = !stored?.startsWith("-");
  const key = ascending ? stored : stored!.slice(1);
  return key !== null && KEYS.includes(key) ? { key: key as FileSortKey, ascending } : NEWEST;
}

/** The rows in this order. Names compare as a file browser's do, by the
 *  app's language and with digits as numbers ("scan 2" before "scan
 *  10"). Rows equal in it are newest first whichever way it goes, then
 *  by id. */
export function sortFileRows(
  rows: readonly FilePageRow[],
  sort: FileSort,
  docLabel: (docId: string) => string,
  locale: string,
): FilePageRow[] {
  const names = new Intl.Collator(locale, { numeric: true });
  const compare: Record<FileSortKey, (a: FilePageRow, b: FilePageRow) => number> = {
    name: (a, b) => names.compare(a.file.name, b.file.name),
    workspace: (a, b) => names.compare(docLabel(a.docId), docLabel(b.docId)),
    added: (a, b) => a.file.createdAt - b.file.createdAt,
    size: (a, b) => a.file.size - b.file.size,
  };
  const by = compare[sort.key];
  const way = sort.ascending ? 1 : -1;
  return [...rows].sort(
    (a, b) =>
      way * by(a, b) ||
      b.file.createdAt - a.file.createdAt ||
      (a.file.id < b.file.id ? -1 : 1),
  );
}

function load(): FileSort {
  try {
    return parseFileSort(localStorage.getItem(STORAGE_KEY));
  } catch {
    return NEWEST;
  }
}

const [sort, setSort] = createSignal<FileSort>(load());

export const filesSort = sort;

export function setFilesSort(next: FileSort): void {
  setSort(next);
  try {
    localStorage.setItem(STORAGE_KEY, storedFileSort(next));
  } catch {
    // Private mode / quota: the order just lasts the session.
  }
}
