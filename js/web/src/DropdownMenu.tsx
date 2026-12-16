// The app's dropdown menu: Kobalte's, with its hold on the page behind
// swapped for our click shield (`menuShield.ts`). Import `DropdownMenu` from
// here, never from `@kobalte/core/dropdown-menu`.

import { DropdownMenu as KDropdownMenu } from "@kobalte/core/dropdown-menu";
import { useMenuShield } from "./menuShield.ts";

function DropdownMenuRoot(props: Parameters<typeof KDropdownMenu>[0]) {
  const onOpenChange = useMenuShield(props);
  return <KDropdownMenu {...props} preventScroll={false} onOpenChange={onOpenChange} />;
}

export const DropdownMenu: typeof KDropdownMenu = Object.assign(DropdownMenuRoot, {
  ...KDropdownMenu,
});
