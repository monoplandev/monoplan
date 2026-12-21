// What the notes' file rows and the task surface's files section both do
// with a file (`spec/attachments.md`): save it, and say what went wrong.

import type { Messages } from "./i18n.tsx";
import { FileError, type FileErrorKind } from "./sync/files.ts";

export const fileErrorKind = (e: unknown): FileErrorKind =>
  e instanceof FileError ? e.kind : "failed";

export function fileErrorText(m: Messages, kind: FileErrorKind): string {
  const w = m.workspace;
  switch (kind) {
    case "tooLarge":
      return w.fileTooLarge;
    case "quota":
      return w.fileQuota;
    case "offline":
      return w.fileOffline;
    case "unavailable":
      return w.fileUnavailable;
    case "signedOut":
    case "failed":
      return w.fileFailed;
  }
}

/** Hand fetched bytes to the browser as a download named `name`. The
 *  blob is typed as opaque bytes so nothing renders it in this origin. */
export function saveBytes(name: string, bytes: Uint8Array): void {
  const url = URL.createObjectURL(
    new Blob([bytes as BlobPart], { type: "application/octet-stream" }),
  );
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  a.rel = "noopener";
  a.style.display = "none";
  document.body.append(a);
  a.click();
  a.remove();
  // The download reads the blob after the click returns.
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}
