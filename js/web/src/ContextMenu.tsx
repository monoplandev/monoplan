// The app's context menu: Kobalte's, with its hold on the page behind
// swapped for our own. Import `ContextMenu` from here, never from
// `@kobalte/core/context-menu`.
//
// A modal Kobalte menu keeps the page inert by writing
// `pointer-events: none` on <body> and `overflow: hidden` on <html>.
// Both go wrong for us:
// - the right-click that should open the next row's menu lands on
//   <html>, so it only closes the open one;
// - restyling the two roots makes every overlay scrollbar on the page
//   (board lanes, the nav) flash as the menu opens and closes.
//
// So the menu stays modal for focus (the trap, `onCloseAutoFocus`,
// aria-hiding the rest), and while one is open:
// - `preventScroll` is off, and `body[data-menu-shield]` (styles.css)
//   pins <body> at `pointer-events: auto` over Kobalte's inline style, so
//   nothing on the roots changes;
// - a transparent shield covers the viewport just under the menu. A
//   click on it closes the menu (Kobalte's outside pointerdown) and goes
//   no further; a right-click closes it and is handed to whatever lies
//   under the pointer, so that element's menu opens in its place.

import { onCleanup } from "solid-js";
import { ContextMenu as KContextMenu } from "@kobalte/core/context-menu";

let shield: HTMLDivElement | undefined;
/** Open menus. */
let holds = 0;
/** A press that began on the shield and has not ended. The shield
 *  outlives the menu until it has, so the rest of the gesture (mouseup,
 *  click, the contextmenu event) lands on the shield and not on the page. */
let pressed = false;

function settle(): void {
  if (holds > 0 || pressed) return;
  shield?.remove();
  delete document.body.dataset.menuShield;
}

function makeShield(): HTMLDivElement {
  const el = document.createElement("div");
  el.className = "menu-shield";
  el.addEventListener("pointerdown", (e) => {
    pressed = true;
    const end = () => {
      window.removeEventListener("pointerup", end, true);
      window.removeEventListener("pointercancel", end, true);
      window.removeEventListener("blur", end);
      pressed = false;
      // Past the click that follows a left mouseup; a right button's
      // contextmenu event (on mouseup outside macOS) gets a little longer.
      window.setTimeout(settle, e.button === 0 ? 0 : 50);
    };
    window.addEventListener("pointerup", end, true);
    window.addEventListener("pointercancel", end, true);
    window.addEventListener("blur", end);
  });
  // Focus stays in the menu until it unmounts, so its focus restore
  // starts from there and not from a <body> the press blurred it to.
  el.addEventListener("mousedown", (e) => e.preventDefault());
  // Nothing behind scrolls, as under a native menu.
  el.addEventListener("wheel", (e) => e.preventDefault(), { passive: false });
  el.addEventListener("contextmenu", (e) => {
    e.preventDefault();
    // The open menu closed on this press's pointerdown. Find what the
    // shield covers and give it the event.
    el.style.pointerEvents = "none";
    const under = document.elementFromPoint(e.clientX, e.clientY);
    el.style.pointerEvents = "";
    under?.dispatchEvent(
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        composed: true,
        view: window,
        button: 2,
        clientX: e.clientX,
        clientY: e.clientY,
        screenX: e.screenX,
        screenY: e.screenY,
        ctrlKey: e.ctrlKey,
        shiftKey: e.shiftKey,
        altKey: e.altKey,
        metaKey: e.metaKey,
      }),
    );
  });
  return el;
}

function acquire(): void {
  holds++;
  // Before the menu mounts and Kobalte writes its inline style.
  document.body.dataset.menuShield = "";
  shield ??= makeShield();
  if (!shield.isConnected) document.body.append(shield);
}

function release(): void {
  holds--;
  // Past the menu's unmount, where Kobalte takes its inline style back.
  window.setTimeout(settle, 0);
}

type RootProps = Parameters<typeof KContextMenu>[0];

function ContextMenuRoot(props: RootProps) {
  let held = false;
  const hold = (open: boolean) => {
    if (open === held) return;
    held = open;
    if (open) acquire();
    else release();
  };
  onCleanup(() => hold(false));
  return (
    <KContextMenu
      {...props}
      preventScroll={false}
      onOpenChange={(open: boolean) => {
        hold(open);
        props.onOpenChange?.(open);
      }}
    />
  );
}

export const ContextMenu: typeof KContextMenu = Object.assign(ContextMenuRoot, {
  ...KContextMenu,
});
