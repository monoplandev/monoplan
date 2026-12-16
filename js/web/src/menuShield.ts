// The click shield under an open menu, shared by the app's context menu
// (`ContextMenu.tsx`) and dropdown menu (`DropdownMenu.tsx`).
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
//   no further, a menu's own trigger button included; a right-click
//   closes it and is handed to whatever lies under the pointer, so that
//   element's context menu opens in its place.
//
// A menu opened inside a modal dialog sits above the shield with the
// dialog: Kobalte's own layer stack keeps the dialog inert there, and a
// right-click outside the menu only closes it.

import { createEffect, onCleanup } from "solid-js";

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

/** Holds the shield while a menu root is open. Returns the root's
 *  `onOpenChange`, which passes the change on to the caller's own. A
 *  controlled root (`open` given) is followed by its prop, since its
 *  owner may open it without a change event or turn one down. */
export function useMenuShield(props: {
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}): (open: boolean) => void {
  let held = false;
  const hold = (open: boolean) => {
    if (open === held) return;
    held = open;
    if (open) acquire();
    else release();
  };
  createEffect(
    () => props.open,
    (open) => {
      if (open !== undefined) hold(open);
    },
  );
  onCleanup(() => hold(false));
  return (open) => {
    if (props.open === undefined) hold(open);
    props.onOpenChange?.(open);
  };
}
