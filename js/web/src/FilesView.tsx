// The Files page (`spec/attachments.md` "Files page"): every attachment
// of every open workspace as one flat table under its
// column names: the file's name, its workspace (the column is there
// only with more than one open), the day it was attached and its size. A
// row is as tall as an item's. A click selects the row, and the side
// panel then shows the file and the item it is on (`FilePanel.tsx`);
// Return, or Download in the row's menu or the panel's, saves it to disk
// (never rendered in this origin as what its type claims to be: any member
// of a shared workspace chooses that type). ↑ / ↓ move the selection,
// Escape drops it, Delete / Backspace asks to delete the file
// (`Workspace`'s `onDeleteKey`). A right click selects the row and offers
// the panel's menu: download, rename, delete. Uploads started from the
// header's button (`FilesUploadButton.tsx`) head the table until they are
// done (`filesUpload.ts`). The header's filter narrows the rows to the
// checked workspaces (`filesFilter.ts`, applied by `Workspace`). Newest
// first until a column's name is clicked, which orders by it; another
// click turns it round (`filesSort.ts`, applied by `Workspace` too).

import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import { ContextMenu } from "./ContextMenu.tsx";
import { useAppI18n } from "./i18n.tsx";
import caretDownSvg from "./icons/caret-down.svg?raw";
import crossSvg from "./icons/cross.svg?raw";
import fileSvg from "./icons/file.svg?raw";
import spinnerSvg from "./icons/spinner.svg?raw";
import usersSvg from "./icons/users.svg?raw";
import { formatFileSize } from "./fileFormat.ts";
import { fileErrorKind, fileErrorText, saveBytes } from "./fileSave.ts";
import type { FilePageRow } from "./filesPage.ts";
import type { FileSort, FileSortKey } from "./filesSort.ts";
import type { FileUpload } from "./filesUpload.ts";
import type { FileErrorKind } from "./sync/files.ts";

/** Saving a file of the page, and what the rows and the panel say of
 *  it meanwhile: a fetch in flight, or why the last one failed. */
export interface FileSaver {
  save(row: FilePageRow): void;
  busy(fileId: string): boolean;
  failed(fileId: string): FileErrorKind | undefined;
}

export function createFileSaver(
  /** The file's bytes; rejects with a `FileError`. */
  read: (row: FilePageRow) => Promise<Uint8Array>,
): FileSaver {
  const [busy, setBusy] = createSignal<ReadonlySet<string>>(new Set());
  const [failed, setFailed] = createSignal<Readonly<Record<string, FileErrorKind>>>({});
  return {
    save(row) {
      const id = row.file.id;
      if (busy().has(id)) return;
      setBusy((b) => new Set(b).add(id));
      setFailed(({ [id]: _gone, ...rest }) => rest);
      read(row)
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
    },
    busy: (id) => busy().has(id),
    failed: (id) => failed()[id],
  };
}

export function FilesView(props: {
  /** In the order to show, which `sort` names. */
  rows: () => readonly FilePageRow[];
  sort: () => FileSort;
  /** A column's name was clicked. */
  onSort: (key: FileSortKey) => void;
  saver: FileSaver;
  /** The uploads under way or failed, of the workspaces shown. */
  uploads: () => readonly FileUpload[];
  onDismissUpload: (key: number) => void;
  /** The selected file's id, or null. */
  selectedId: () => string | null;
  onSelect: (fileId: string | null) => void;
  /** The row's menu asked for a rename or a delete: the side panel's to
   *  do (`FilePanel`), once the row is selected. */
  onAct: (fileId: string, act: "rename" | "remove") => void;
  /** The workspace column: with one workspace it would say nothing. */
  showWorkspace: () => boolean;
  docLabel: (docId: string) => string;
  /** Any workspace but the personal one, marked with the people glyph. */
  isShared: (docId: string) => boolean;
}) {
  const { m, locale } = useAppI18n();
  const day = createMemo(
    () => new Intl.DateTimeFormat(locale(), { year: "numeric", month: "short", day: "numeric" }),
  );
  let grid: HTMLDivElement | undefined;

  // Keep the selected row in sight as the keys move it.
  createEffect(
    () => props.selectedId(),
    (id) => {
      if (id === null) return;
      grid?.querySelector('[aria-selected="true"]')?.scrollIntoView({ block: "nearest" });
    },
  );

  const onKeyDown = (e: KeyboardEvent): void => {
    if (e.target !== grid || e.metaKey || e.ctrlKey || e.altKey) return;
    const rows = props.rows();
    const at = rows.findIndex((r) => r.file.id === props.selectedId());
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      if (rows.length === 0) return;
      const to =
        at < 0
          ? e.key === "ArrowDown" ? 0 : rows.length - 1
          : Math.max(0, Math.min(rows.length - 1, at + (e.key === "ArrowDown" ? 1 : -1)));
      props.onSelect(rows[to].file.id);
    } else if (e.key === "Enter" && at >= 0) {
      e.preventDefault();
      props.saver.save(rows[at]);
    } else if (e.key === "Escape" && at >= 0) {
      e.preventDefault();
      props.onSelect(null);
    }
  };

  const docCell = (docId: string) => (
    <span class="files-page-doc" role="gridcell" title={props.docLabel(docId)}>
      <Show when={props.isShared(docId)}>
        <span class="files-page-doc-icon" aria-hidden="true" innerHTML={usersSvg} />
      </Show>
      <span class="files-page-doc-name">{props.docLabel(docId)}</span>
    </span>
  );

  const columnHead = (key: FileSortKey, name: () => string) => {
    const way = () =>
      props.sort().key !== key ? undefined : props.sort().ascending ? "ascending" : "descending";
    return (
      <span
        role="columnheader"
        aria-sort={way()}
        class={key === "size" ? "files-page-col files-page-size" : "files-page-col"}
      >
        <button
          type="button"
          class="files-page-sort"
          tabindex={0}
          onClick={(e) => {
            props.onSort(key);
            // A pointer's click leaves the keys with the rows.
            if (e.detail > 0) grid?.focus({ preventScroll: true });
          }}
        >
          <span class="files-page-doc-name">{name()}</span>
          <Show when={way()}>
            <span class="files-page-sort-caret" aria-hidden="true" innerHTML={caretDownSvg} />
          </Show>
        </button>
      </span>
    );
  };

  return (
    <Show
      when={props.rows().length > 0 || props.uploads().length > 0}
      fallback={<div class="dnd-host empty">{m().workspace.emptyState}</div>}
    >
      <div
        class="files-page"
        role="grid"
        tabindex={0}
        aria-label={m().nav.files}
        data-workspaces={props.showWorkspace() ? "" : undefined}
        ref={(el) => (grid = el)}
        onKeyDown={onKeyDown}
        onClick={(e) => {
          // A click on the page's own blank space drops the selection.
          if (e.target === e.currentTarget) props.onSelect(null);
        }}
      >
        <div class="files-page-head" role="row">
          <span role="presentation" />
          {columnHead("name", () => m().workspace.fileColName)}
          <Show when={props.showWorkspace()}>
            {columnHead("workspace", () => m().workspace.fileColWorkspace)}
          </Show>
          {columnHead("added", () => m().workspace.fileColAdded)}
          {columnHead("size", () => m().workspace.fileColSize)}
        </div>
        <For each={props.uploads()}>
          {(upload) => (
            <div
              class="files-page-row"
              role="row"
              data-failed={upload.error ? "" : undefined}
            >
              <span class="file-lead" role="presentation" aria-hidden="true">
                <Show
                  when={upload.error}
                  fallback={<span class="file-icon file-spinner" innerHTML={spinnerSvg} />}
                >
                  <span class="file-icon" innerHTML={fileSvg} />
                </Show>
              </span>
              <span class="files-page-cell" role="gridcell">
                <span class="file-name" title={upload.name}>
                  {upload.name}
                </span>
              </span>
              <Show when={props.showWorkspace()}>{docCell(upload.docId)}</Show>
              <Show
                when={upload.error}
                fallback={
                  <>
                    <span class="file-meta" role="gridcell">
                      {m().workspace.fileUploading}
                    </span>
                    <span class="file-meta files-page-size" role="gridcell">
                      {formatFileSize(upload.size, locale())}
                    </span>
                  </>
                }
              >
                {(kind) => (
                  <span class="file-meta files-page-refused" role="gridcell">
                    <span class="files-page-doc-name" role="alert">
                      {fileErrorText(m(), kind())}
                    </span>
                    <button
                      type="button"
                      class="icon-button file-dismiss"
                      aria-label={m().common.close}
                      onClick={() => props.onDismissUpload(upload.key)}
                      innerHTML={crossSvg}
                    />
                  </span>
                )}
              </Show>
            </div>
          )}
        </For>
        <For each={props.rows()}>
          {(row) => {
            const [menuOpen, setMenuOpen] = createSignal(false);
            // What the menu's pick does once the menu has closed
            // (`onCloseAutoFocus`): before that, the menu's focus
            // restore would land after the panel's field or dialog.
            let after: "rename" | "remove" | null = null;
            return (
            <ContextMenu
              onOpenChange={(open: boolean) => {
                setMenuOpen(open);
                // The menu acts on the row it is over, which is then
                // the selection.
                if (open) props.onSelect(row.file.id);
              }}
            >
            <ContextMenu.Trigger
              as="div"
              class="files-page-row"
              role="row"
              aria-selected={props.selectedId() === row.file.id ? "true" : "false"}
              data-failed={props.saver.failed(row.file.id) ? "" : undefined}
              data-menu-open={menuOpen() ? "" : undefined}
              onClick={() => props.onSelect(row.file.id)}
            >
              <span class="file-lead" role="presentation" aria-hidden="true">
                <Show
                  when={props.saver.busy(row.file.id)}
                  fallback={<span class="file-icon" innerHTML={fileSvg} />}
                >
                  <span class="file-icon file-spinner" innerHTML={spinnerSvg} />
                </Show>
              </span>
              <span class="files-page-cell" role="gridcell">
                <span class="files-page-name" title={row.file.name}>
                  {row.file.name}
                </span>
              </span>
              <Show when={props.showWorkspace()}>{docCell(row.docId)}</Show>
              <span class="file-meta" role="gridcell">
                {day().format(new Date(row.file.createdAt))}
              </span>
              <span class="file-meta files-page-size" role="gridcell">
                <Show
                  when={props.saver.failed(row.file.id)}
                  fallback={formatFileSize(row.file.size, locale())}
                >
                  {(kind) => fileErrorText(m(), kind())}
                </Show>
              </span>
            </ContextMenu.Trigger>
            <ContextMenu.Portal>
              <ContextMenu.Content
                class="context-menu-content"
                onCloseAutoFocus={(e: Event) => {
                  const then = after;
                  after = null;
                  if (then === null) return;
                  e.preventDefault();
                  props.onAct(row.file.id, then);
                }}
              >
                <ContextMenu.Item
                  class="context-menu-item"
                  onSelect={() => props.saver.save(row)}
                >
                  {m().workspace.fileDownload}
                </ContextMenu.Item>
                <ContextMenu.Item class="context-menu-item" onSelect={() => (after = "rename")}>
                  {m().workspace.fileRename}
                </ContextMenu.Item>
                <ContextMenu.Item class="context-menu-item" onSelect={() => (after = "remove")}>
                  {m().common.delete}
                </ContextMenu.Item>
              </ContextMenu.Content>
            </ContextMenu.Portal>
            </ContextMenu>
            );
          }}
        </For>
      </div>
    </Show>
  );
}
