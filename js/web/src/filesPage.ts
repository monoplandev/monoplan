// The Files page's rows (`spec/attachments.md` "Files page"): every
// attachment of every open doc as one flat list, newest first. Apart
// from `FilesView` so the tests need none of its markup.

import type { ItemFile, ItemView } from "./sync/store.ts";

export interface FilePageRow {
  docId: string;
  item: ItemView;
  file: ItemFile;
}

/** Every file of `docs`' items, newest first (ties by id, so the order
 *  is the same on every device). Binned items' files are among them:
 *  they are still stored, and still count against the quota. */
export function filePageRows(
  docs: readonly { docId: string; items: Iterable<ItemView> }[],
): FilePageRow[] {
  const rows: FilePageRow[] = [];
  for (const d of docs) {
    for (const item of d.items) {
      for (const file of item.files ?? []) rows.push({ docId: d.docId, item, file });
    }
  }
  return rows.sort(
    (a, b) => b.file.createdAt - a.file.createdAt || (a.file.id < b.file.id ? -1 : 1),
  );
}
