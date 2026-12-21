// The task surface's files (`spec/attachments.md`): those of the item its
// notes do not name (a file in the notes is drawn there,
// `notesFiles.ts`), by name and size. The bytes are on the server: a
// click on a name fetches the file and saves it, and nothing is fetched
// before that. Each row's menu downloads or deletes; a delete is
// permanent (the server destroys the bytes, undo does not bring it
// back), so it asks first. A file keeps the name it was attached under.
//
// Opening always saves to disk: a fetched file is never rendered in
// this origin, whatever its type claims to be, because any member of a
// shared workspace chooses that type.

import { DropdownMenu } from "./DropdownMenu.tsx";
import { createSignal, For, Show } from "solid-js";
import { ConfirmDialog } from "./ConfirmDialog.tsx";
import { useAppI18n } from "./i18n.tsx";
import dotsHorizontalSvg from "./icons/dots-horizontal.svg?raw";
import fileSvg from "./icons/file.svg?raw";
import spinnerSvg from "./icons/spinner.svg?raw";
import { formatFileSize } from "./fileFormat.ts";
import { fileErrorKind, fileErrorText, saveBytes } from "./fileSave.ts";
import type { FileErrorKind } from "./sync/files.ts";
import type { ItemFile } from "./sync/store.ts";

export function FilesField(props: {
  files: () => readonly ItemFile[];
  /** The file's bytes; rejects with a `FileError`. */
  onRead: (fileId: string) => Promise<Uint8Array>;
  onRemove: (fileId: string) => void;
}) {
  const { m, locale } = useAppI18n();
  // Per-file transient state: a fetch in flight, or why the last one
  // failed.
  const [busy, setBusy] = createSignal<ReadonlySet<string>>(new Set());
  const [failed, setFailed] = createSignal<Readonly<Record<string, FileErrorKind>>>({});
  // The file whose delete is waiting on the confirmation.
  const [removing, setRemoving] = createSignal<ItemFile | null>(null);

  const open = (file: ItemFile): void => {
    if (busy().has(file.id)) return;
    setBusy((b) => new Set(b).add(file.id));
    setFailed(({ [file.id]: _gone, ...rest }) => rest);
    props
      .onRead(file.id)
      .then(
        (bytes) => saveBytes(file.name, bytes),
        (e) => {
          if (fileErrorKind(e) === "failed") console.error("file open failed:", e);
          setFailed((f) => ({ ...f, [file.id]: fileErrorKind(e) }));
        },
      )
      .finally(() =>
        setBusy((b) => {
          const next = new Set(b);
          next.delete(file.id);
          return next;
        }),
      );
  };

  return (
    <div class="files" role="group" aria-label={m().workspace.attachments}>
      <For each={props.files()}>
        {(file) => (
          <div class="file-row" data-failed={failed()[file.id] ? "" : undefined}>
            <span class="file-lead" aria-hidden="true">
              <Show
                when={busy().has(file.id)}
                fallback={<span class="file-icon" innerHTML={fileSvg} />}
              >
                <span class="file-icon file-spinner" innerHTML={spinnerSvg} />
              </Show>
            </span>
            <button
              type="button"
              class="file-name"
              title={m().workspace.fileSave(file.name)}
              onClick={() => open(file)}
            >
              {file.name}
            </button>
            <span class="file-meta">
              <Show when={failed()[file.id]} fallback={formatFileSize(file.size, locale())}>
                {(kind) => fileErrorText(m(), kind())}
              </Show>
            </span>
            <DropdownMenu>
              <DropdownMenu.Trigger
                class="icon-button file-menu"
                aria-label={m().workspace.fileActions(file.name)}
                innerHTML={dotsHorizontalSvg}
              />
              <DropdownMenu.Portal>
                <DropdownMenu.Content class="dropdown-menu-content">
                  <DropdownMenu.Item class="dropdown-menu-item" onSelect={() => open(file)}>
                    {m().workspace.fileDownload}
                  </DropdownMenu.Item>
                  <DropdownMenu.Item
                    class="dropdown-menu-item"
                    onSelect={() => setRemoving(file)}
                  >
                    {m().common.delete}
                  </DropdownMenu.Item>
                </DropdownMenu.Content>
              </DropdownMenu.Portal>
            </DropdownMenu>
          </div>
        )}
      </For>
      <ConfirmDialog
        open={removing() !== null}
        onOpenChange={(open) => {
          if (!open) setRemoving(null);
        }}
        title={m().workspace.fileDeleteTitle}
        message={m().workspace.fileDeleteConfirm(removing()?.name ?? "")}
        confirmLabel={m().common.delete}
        onConfirm={() => {
          const file = removing();
          if (file) props.onRemove(file.id);
        }}
      />
    </div>
  );
}
