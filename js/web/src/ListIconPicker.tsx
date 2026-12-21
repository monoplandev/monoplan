import { Popover } from "@kobalte/core/popover";
import { createSignal } from "solid-js";

import { IconPicker } from "./IconPicker.tsx";
import { ListIcon } from "./ListIcon.tsx";
import { useAppI18n } from "./i18n.tsx";

/** Header affordance for a user-created list: renders the list's icon
 *  (its curated icon in its colour, or the default file icon) and opens a
 *  popover holding the icon picker. The value is stored as written by
 *  `listIcons.ts` (`Doc::set_list_icon`; "" clears).
 *  Reserved `inbox` has no `ListMeta` row and never renders this. */
export function ListIconPicker(props: {
  icon: string | undefined;
  onChange: (icon: string) => void;
}): ReturnType<typeof Popover> {
  const { m } = useAppI18n();
  const [open, setOpen] = createSignal(false);

  return (
    <Popover open={open()} onOpenChange={setOpen} placement="bottom-start" gutter={6}>
      <Popover.Trigger class="icon-button" tabindex={-1} aria-label={m().workspace.listIcon}>
        <ListIcon icon={props.icon} />
      </Popover.Trigger>
      <Popover.Portal>
        {/* The picker focuses its own grid on open. */}
        <Popover.Content class="list-icon-popover" onOpenAutoFocus={(e) => e.preventDefault()}>
          <IconPicker
            selected={props.icon}
            onChange={(icon, close) => {
              props.onChange(icon);
              if (close) setOpen(false);
            }}
          />
        </Popover.Content>
      </Popover.Portal>
    </Popover>
  );
}
