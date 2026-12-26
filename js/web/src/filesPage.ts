// The Files page's rows (`spec/attachments.md` "Files page"): every
// attachment of every open doc as one flat list, newest first. Apart
// from `FilesView` so the tests need none of its markup.

import { notesFiles } from "@monoplan/core/wasm";
import type { ItemFile, ItemView } from "./sync/store.ts";

export interface FilePageRow {
  docId: string;
  file: ItemFile;
  /** The items of its doc whose notes name it, binned ones included.
   *  None for a file no item names (its item was deleted, or its line
   *  was): it is kept all the same, until it is deleted here. */
  items: ItemView[];
}

/** The ids of the files `notes` name, in order, each once. */
export function namedFiles(notes: string | undefined): string[] {
  // Only notes with a file's line are read: this is asked of every item.
  return notes?.includes("](file:") ? notesFiles(notes) : [];
}

/** Every file of `docs`, newest first (ties by id, so the order is the
 *  same on every device), whether or not an item still names it: all
 *  are stored, and all count against the quota. `named` reads the file
 *  ids out of an item's notes. */
export function filePageRows(
  docs: readonly { docId: string; files: readonly ItemFile[]; items: Iterable<ItemView> }[],
  named: (notes: string | undefined) => string[] = namedFiles,
): FilePageRow[] {
  const rows: FilePageRow[] = [];
  for (const d of docs) {
    const uses = new Map<string, ItemView[]>();
    for (const item of d.items) {
      for (const id of named(item.notes)) {
        const items = uses.get(id);
        if (items) items.push(item);
        else uses.set(id, [item]);
      }
    }
    for (const file of d.files) rows.push({ docId: d.docId, file, items: uses.get(file.id) ?? [] });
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
