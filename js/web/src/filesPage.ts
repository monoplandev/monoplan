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

/** Whether a file is worth fetching for a preview: one attached as a
 *  picture, or named or typed as a kind that is drawn. What is drawn is
 *  still decided by its bytes. */
export function mayPreview(file: ItemFile): boolean {
  if (file.width && file.height) return true;
  return (
    /^image\/(png|jpeg|gif|webp)$/i.test(file.mime) || /\.(png|jpe?g|gif|webp)$/i.test(file.name)
  );
}

/** A file's name as the part that can be renamed and its suffix (the
 *  last dot and what follows, "" when there is none): `cleanFileName`'s
 *  idea of an extension, so a leading dot or a long tail is no suffix. */
export function splitFileName(name: string): { stem: string; suffix: string } {
  const dot = name.lastIndexOf(".");
  if (dot <= 0 || name.length - dot > 16 || dot === name.length - 1) {
    return { stem: name, suffix: "" };
  }
  return { stem: name.slice(0, dot), suffix: name.slice(dot) };
}
