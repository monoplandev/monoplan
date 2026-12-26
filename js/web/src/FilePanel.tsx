// The side panel on the Files page (`spec/attachments.md` "Files
// page"): the selected file. A preview when its bytes are a picture the
// notes would draw (the core's rule, by the bytes: `loadImage`), the
// file glyph otherwise; its name, which is a field but for its suffix
// (Return or leaving it renames, Escape puts the old name back); its size, type, pixel
// size, when it was attached, its workspace when shared and the item it
// is on, which opens that item. The "…" menu downloads, renames and
// deletes; a delete is permanent (the server destroys the bytes, undo
// does not bring it back), so it asks first.

import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import { ConfirmDialog } from "./ConfirmDialog.tsx";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { formatFileSize } from "./fileFormat.ts";
import { fileErrorText } from "./fileSave.ts";
import { type FilePageRow, mayPreview, splitFileName } from "./filesPage.ts";
import type { FileSaver } from "./FilesView.tsx";
import { useAppI18n } from "./i18n.tsx";
import dotsHorizontalSvg from "./icons/dots-horizontal.svg?raw";
import fileSvg from "./icons/file.svg?raw";
import { loadImage } from "./notesImages.ts";
import { cleanFileName } from "./sync/files.ts";

export function FilePanel(props: {
  row: () => FilePageRow;
  saver: FileSaver;
  /** The file's bytes; rejects with a `FileError`. */
  onRead: (row: FilePageRow) => Promise<Uint8Array>;
  /** Throws when the name is refused. */
  onRename: (row: FilePageRow, name: string) => void;
  onRemove: (row: FilePageRow) => void;
  /** Something asked of this file from outside (a table row's menu):
   *  done here, then `onIntentDone`. */
  intent: () => { fileId: string; act: "rename" | "remove" } | null;
  onIntentDone: () => void;
  onOpenItem: (itemId: string) => void;
  /** A shared workspace's name; "" for the personal one. */
  docLabel: (docId: string) => string;
}) {
  const { m, locale } = useAppI18n();
  const file = () => props.row().file;
  const [removing, setRemoving] = createSignal(false);
  // The picture fetched for the file with this id.
  const [preview, setPreview] = createSignal<{ id: string; url: string } | null>(null);
  const shownPreview = createMemo(() => {
    const p = preview();
    return p && p.id === file().id ? p.url : null;
  });
  const stamp = createMemo(
    () => new Intl.DateTimeFormat(locale(), { dateStyle: "medium", timeStyle: "short" }),
  );

  createEffect(
    () => file().id,
    (id) => {
      const row = props.row();
      if (!mayPreview(row.file)) return;
      loadImage(id, () => props.onRead(row)).then(
        (image) => {
          if (image) setPreview({ id, url: image.url });
        },
        // Offline, or the bytes are gone: the glyph stays.
        () => {},
      );
    },
  );

  let nameInput: HTMLInputElement | undefined;
  // What the menu's pick does once the menu has closed and given focus
  // back: done in `onCloseAutoFocus`, or that focus restore would land
  // after the field's, or the dialog's, own.
  let after: "rename" | "remove" | null = null;
  // The field holds the name without its suffix, which stands after it
  // as text and is not the user's to change.
  const parts = createMemo(() => splitFileName(file().name));
  const commitName = (el: HTMLInputElement): void => {
    const row = props.row();
    const { suffix } = parts();
    const stem = cleanFileName(el.value, "");
    const name = stem ? cleanFileName(stem + suffix, "") : "";
    if (name && name !== row.file.name) {
      try {
        props.onRename(row, name);
      } catch (e) {
        console.error("file rename failed:", e);
      }
    }
    el.value = parts().stem;
    el.size = Math.max(1, el.value.length);
  };

  createEffect(
    () => {
      const it = props.intent();
      return it && it.fileId === file().id ? it.act : null;
    },
    (act) => {
      if (act === null) return;
      props.onIntentDone();
      if (act === "rename") nameInput?.focus();
      else setRemoving(true);
    },
  );

  return (
    <div class="file-panel" role="group" aria-label={m().workspace.fileDetails}>
      <header class="file-panel-header">
        <DropdownMenu>
          <DropdownMenu.Trigger
            class="icon-button"
            aria-label={m().workspace.fileActions(file().name)}
            innerHTML={dotsHorizontalSvg}
          />
          <DropdownMenu.Portal>
            <DropdownMenu.Content
              class="dropdown-menu-content"
              onCloseAutoFocus={(e: Event) => {
                const then = after;
                after = null;
                if (then === null) return;
                e.preventDefault();
                if (then === "rename") nameInput?.focus();
                else setRemoving(true);
              }}
            >
              <DropdownMenu.Item
                class="dropdown-menu-item"
                onSelect={() => props.saver.save(props.row())}
              >
                {m().workspace.fileDownload}
              </DropdownMenu.Item>
              <DropdownMenu.Item class="dropdown-menu-item" onSelect={() => (after = "rename")}>
                {m().workspace.fileRename}
              </DropdownMenu.Item>
              <DropdownMenu.Item class="dropdown-menu-item" onSelect={() => (after = "remove")}>
                {m().common.delete}
              </DropdownMenu.Item>
            </DropdownMenu.Content>
          </DropdownMenu.Portal>
        </DropdownMenu>
      </header>
      <div class="file-panel-body">
        <div class="file-panel-preview" data-image={shownPreview() ? "" : undefined}>
          <Show
            when={shownPreview()}
            fallback={<span class="file-panel-glyph" aria-hidden="true" innerHTML={fileSvg} />}
          >
            {(url) => <img src={url()} alt={file().name} draggable={false} />}
          </Show>
        </div>
        <div class="file-panel-name" onClick={() => nameInput?.focus()}>
          <input
            type="text"
            class="file-panel-stem"
            ref={(el) => (nameInput = el)}
            value={parts().stem}
            size={Math.max(1, parts().stem.length)}
            aria-label={m().workspace.fileColName}
            autocomplete="off"
            spellcheck={false}
            onInput={(e) => (e.currentTarget.size = Math.max(1, e.currentTarget.value.length))}
            onBlur={(e) => commitName(e.currentTarget)}
            onKeyDown={(e) => {
              if (e.isComposing) return;
              if (e.key === "Enter") {
                e.preventDefault();
                e.currentTarget.blur();
              } else if (e.key === "Escape") {
                e.preventDefault();
                e.stopPropagation();
                e.currentTarget.value = parts().stem;
                e.currentTarget.blur();
              }
            }}
          />
          <Show when={parts().suffix}>
            <span class="file-panel-suffix">{parts().suffix}</span>
          </Show>
        </div>
        <Show when={props.saver.failed(file().id)}>
          {(kind) => (
            <p class="file-panel-error" role="alert">
              {fileErrorText(m(), kind())}
            </p>
          )}
        </Show>
        <dl class="file-panel-meta">
          <div>
            <dt>{m().workspace.fileColSize}</dt>
            <dd>{formatFileSize(file().size, locale())}</dd>
          </div>
          <Show when={file().mime}>
            <div>
              <dt>{m().workspace.fileType}</dt>
              <dd title={file().mime}>{file().mime}</dd>
            </div>
          </Show>
          <Show when={file().width && file().height}>
            <div>
              <dt>{m().workspace.fileDimensions}</dt>
              <dd>
                {file().width} × {file().height}
              </dd>
            </div>
          </Show>
          <div>
            <dt>{m().workspace.fileColAdded}</dt>
            <dd>{stamp().format(new Date(file().createdAt))}</dd>
          </div>
          <Show when={props.docLabel(props.row().docId)}>
            {(label) => (
              <div>
                <dt>{m().workspace.fileColWorkspace}</dt>
                <dd title={label()}>{label()}</dd>
              </div>
            )}
          </Show>
          {/* The items whose notes name it; no row for a file none does. */}
          <Show when={props.row().items.length > 0}>
            <div>
              <dt>{m().workspace.fileColItem}</dt>
              <dd>
                <For each={props.row().items}>
                  {(item) => (
                    <button
                      type="button"
                      class="files-page-item"
                      data-untitled={item.text ? undefined : ""}
                      onClick={() => props.onOpenItem(item.id)}
                    >
                      {item.text || m().workspace.untitled}
                    </button>
                  )}
                </For>
              </dd>
            </div>
          </Show>
        </dl>
      </div>
      <ConfirmDialog
        open={removing()}
        onOpenChange={(open) => {
          if (!open) setRemoving(false);
        }}
        title={m().workspace.fileDeleteTitle}
        message={m().workspace.fileDeleteConfirm(file().name)}
        confirmLabel={m().common.delete}
        onConfirm={() => props.onRemove(props.row())}
      />
    </div>
  );
}
