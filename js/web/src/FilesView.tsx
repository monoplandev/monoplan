// The Files page (`spec/attachments.md` "Files page"): every attachment
// of every open workspace as one flat list, newest first. A row is the
// file's name, the item it is on, its workspace when shared, the day it
// was attached and its size. A click on the name saves the file to
// disk (never rendered in this origin, whatever its type claims to be:
// any member of a shared workspace chooses that type); a click on the
// item opens it. Nothing else yet: no delete, no filter,
// no sort. Reached from the Find palette and `#files` only.

import { createMemo, createSignal, For, Show } from "solid-js";
import { useAppI18n } from "./i18n.tsx";
import fileSvg from "./icons/file.svg?raw";
import spinnerSvg from "./icons/spinner.svg?raw";
import usersSvg from "./icons/users.svg?raw";
import { formatFileSize } from "./fileFormat.ts";
import { fileErrorKind, fileErrorText, saveBytes } from "./fileSave.ts";
import type { FilePageRow } from "./filesPage.ts";
import type { FileErrorKind } from "./sync/files.ts";

export function FilesView(props: {
  rows: () => readonly FilePageRow[];
  /** The file's bytes; rejects with a `FileError`. */
  onRead: (row: FilePageRow) => Promise<Uint8Array>;
  onOpenItem: (itemId: string) => void;
  /** A shared workspace's name; "" for the personal one. */
  docLabel: (docId: string) => string;
}) {
  const { m, locale } = useAppI18n();
  const [busy, setBusy] = createSignal<ReadonlySet<string>>(new Set());
  const [failed, setFailed] = createSignal<Readonly<Record<string, FileErrorKind>>>({});
  const day = createMemo(
    () => new Intl.DateTimeFormat(locale(), { year: "numeric", month: "short", day: "numeric" }),
  );

  const save = (row: FilePageRow): void => {
    const id = row.file.id;
    if (busy().has(id)) return;
    setBusy((b) => new Set(b).add(id));
    setFailed(({ [id]: _gone, ...rest }) => rest);
    props
      .onRead(row)
      .then(
        (bytes) => saveBytes(row.file.name, bytes),
        (e) => {
          if (fileErrorKind(e) === "failed") console.error("file open failed:", e);
          setFailed((f) => ({ ...f, [id]: fileErrorKind(e) }));
        },
      )
      .finally(() =>
        setBusy((b) => {
          const next = new Set(b);
          next.delete(id);
          return next;
        }),
      );
  };

  return (
    <Show
      when={props.rows().length > 0}
      fallback={<div class="dnd-host empty">{m().workspace.emptyState}</div>}
    >
      <div class="files-page" role="list" aria-label={m().nav.files}>
        <For each={props.rows()}>
          {(row) => (
            <div
              class="file-row files-page-row"
              role="listitem"
              data-failed={failed()[row.file.id] ? "" : undefined}
            >
              <span class="file-lead" aria-hidden="true">
                <Show
                  when={busy().has(row.file.id)}
                  fallback={<span class="file-icon" innerHTML={fileSvg} />}
                >
                  <span class="file-icon file-spinner" innerHTML={spinnerSvg} />
                </Show>
              </span>
              <button
                type="button"
                class="file-name"
                title={m().workspace.fileSave(row.file.name)}
                onClick={() => save(row)}
              >
                {row.file.name}
              </button>
              <button
                type="button"
                class="files-page-item"
                data-untitled={row.item.text ? undefined : ""}
                onClick={() => props.onOpenItem(row.item.id)}
              >
                {row.item.text || m().workspace.untitled}
              </button>
              <Show when={props.docLabel(row.docId)}>
                {(label) => (
                  <span class="files-page-doc" title={label()}>
                    <span class="files-page-doc-icon" aria-hidden="true" innerHTML={usersSvg} />
                    <span class="files-page-doc-name">{label()}</span>
                  </span>
                )}
              </Show>
              <span class="file-meta files-page-day">
                {day().format(new Date(row.file.createdAt))}
              </span>
              <span class="file-meta files-page-size">
                <Show
                  when={failed()[row.file.id]}
                  fallback={formatFileSize(row.file.size, locale())}
                >
                  {(kind) => fileErrorText(m(), kind())}
                </Show>
              </span>
            </div>
          )}
        </For>
      </div>
    </Show>
  );
}
