// The app's context menu: Kobalte's, with its hold on the page behind
// swapped for our click shield (`menuShield.ts`). Import `ContextMenu` from
// here, never from `@kobalte/core/context-menu`.

import { ContextMenu as KContextMenu } from "@kobalte/core/context-menu";
import { useMenuShield } from "./menuShield.ts";

function ContextMenuRoot(props: Parameters<typeof KContextMenu>[0]) {
  const onOpenChange = useMenuShield(props);
  return <KContextMenu {...props} preventScroll={false} onOpenChange={onOpenChange} />;
}

export const ContextMenu: typeof KContextMenu = Object.assign(ContextMenuRoot, {
  ...KContextMenu,
});
