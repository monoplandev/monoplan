// The Files page's upload button, in the header (`spec/attachments.md`
// "Files page"): opens the system's file picker and hands on what was
// picked. With more than one workspace open it first asks, in a menu,
// which one the files are for. A workspace whose storage is full takes
// none: its entry is dimmed and says so, as the button does when it is
// the only one.

import { Tooltip } from "@kobalte/core/tooltip";
import { For, Show } from "solid-js";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { useAppI18n } from "./i18n.tsx";
import uploadSvg from "./icons/upload.svg?raw";
import { createPopoverTooltipGuard } from "./popoverTooltip.ts";

export function FilesUploadButton(props: {
  workspaces: readonly { docId: string; label: string; full: boolean }[];
  onUpload: (docId: string, files: File[]) => void;
}) {
  const { m } = useAppI18n();
  const guard = createPopoverTooltipGuard();
  let input: HTMLInputElement | undefined;
  // The workspace the open picker is for.
  let target: string | null = null;
  const pick = (docId: string | undefined): void => {
    if (docId === undefined) return;
    target = docId;
    input?.click();
  };
  const only = () => props.workspaces[0];
  const blocked = () => props.workspaces.length === 1 && only().full;
  const tip = () => (
    <Tooltip.Portal>
      <Tooltip.Content class="tooltip-content">
        {blocked() ? m().workspace.storageFull : m().workspace.fileUpload}
        <Tooltip.Arrow />
      </Tooltip.Content>
    </Tooltip.Portal>
  );

  return (
    <>
      <input
        ref={(el) => (input = el)}
        type="file"
        multiple
        hidden
        tabindex={-1}
        onChange={(e) => {
          const el = e.currentTarget;
          const files = Array.from(el.files ?? []);
          // So picking the same file again fires a change.
          el.value = "";
          if (target !== null && files.length > 0) props.onUpload(target, files);
          target = null;
        }}
      />
      <Show
        when={props.workspaces.length > 1}
        fallback={
          <Tooltip openDelay={200} closeDelay={0} placement="bottom">
            <Tooltip.Trigger
              as="button"
              type="button"
              class="icon-button"
              tabindex={-1}
              aria-label={m().workspace.fileUpload}
              // Not `disabled`, which would keep the tooltip from saying why.
              aria-disabled={blocked() ? "true" : undefined}
              onClick={() => {
                if (!blocked()) pick(only()?.docId);
              }}
              innerHTML={uploadSvg}
            />
            {tip()}
          </Tooltip>
        }
      >
        <DropdownMenu {...guard.popover} placement="bottom-end" gutter={6}>
          <Tooltip {...guard.tooltip} openDelay={200} closeDelay={0} placement="bottom">
            <Tooltip.Trigger
              as={DropdownMenu.Trigger}
              class="icon-button"
              tabindex={-1}
              aria-label={m().workspace.fileUpload}
              innerHTML={uploadSvg}
            />
            {tip()}
          </Tooltip>
          <DropdownMenu.Portal>
            <DropdownMenu.Content
              {...guard.content}
              class="dropdown-menu-content"
              aria-label={m().workspace.fileUpload}
            >
              <For each={props.workspaces}>
                {(w) => (
                  <DropdownMenu.Item
                    class="dropdown-menu-item"
                    disabled={w.full}
                    onSelect={() => pick(w.docId)}
                  >
                    {w.full
                      ? m().workspace.fileUploadToFull(w.label)
                      : m().workspace.fileUploadTo(w.label)}
                  </DropdownMenu.Item>
                )}
              </For>
            </DropdownMenu.Content>
          </DropdownMenu.Portal>
        </DropdownMenu>
      </Show>
    </>
  );
}
