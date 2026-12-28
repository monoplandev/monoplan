// Uploads started on the Files page (`spec/attachments.md` "Files
// page"): files put straight into a workspace, named by no item. Each is
// a row at the head of the page's table until the doc has the file; one
// that fails stays, with the reason, until dismissed.

import { createSignal } from "solid-js";
import { fileErrorKind } from "./fileSave.ts";
import type { FileErrorKind } from "./sync/files.ts";

export interface FileUpload {
  key: number;
  docId: string;
  name: string;
  size: number;
  /** Why it failed; under way without one. */
  error?: FileErrorKind;
}

export interface FileUploader {
  uploads(): readonly FileUpload[];
  /** Upload `files` to `docId`, one after the other. Resolves when all
   *  are settled, with the ids of those that made it, in order; never
   *  rejects. */
  add(docId: string, files: readonly File[]): Promise<string[]>;
  dismiss(key: number): void;
}

export function createFileUploader(
  /** Uploads one file and attaches it, for its id; rejects with a `FileError`. */
  attach: (docId: string, file: File) => Promise<string>,
): FileUploader {
  const [uploads, setUploads] = createSignal<readonly FileUpload[]>([]);
  let nextKey = 0;
  const dismiss = (key: number): void => {
    setUploads((all) => all.filter((u) => u.key !== key));
  };
  return {
    uploads,
    dismiss,
    async add(docId, files) {
      const added = files.map((f) => ({ key: nextKey++, docId, name: f.name, size: f.size }));
      setUploads((all) => [...added, ...all]);
      const ids: string[] = [];
      for (const [i, file] of files.entries()) {
        const { key } = added[i];
        try {
          ids.push(await attach(docId, file));
          dismiss(key);
        } catch (e) {
          const error = fileErrorKind(e);
          if (error === "failed") console.error("upload failed:", e);
          setUploads((all) => all.map((u) => (u.key === key ? { ...u, error } : u)));
        }
      }
      return ids;
    },
  };
}
