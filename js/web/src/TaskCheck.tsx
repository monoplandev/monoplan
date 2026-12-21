// The task checkbox's slot: the box (an `<input class="task-check">`, or
// the palette's inert `<span class="task-check">` mirror), which is the
// control and draws nothing, and the art over it as inline SVG, stacked
// in one grid cell. The art draws the open ring and the done fill as
// squircles, then the mark (tick or cross); the box's state picks the
// layers by sibling selectors (`styles.css`, "Shared task checkbox"), so
// callers keep their own input and handlers and only wrap it, and a
// check can shrink the ring away as the fill grows in and the tick draws
// along its length (`tickDraw.ts`).
//
// The squircles are Figma's smoothed corners (60% smoothing, cut back as
// the radius nears half the side, as Figma does) with the Mac's radius,
// 42% of the side (`CheckMetrics` in `ItemCheckbox.swift`, `Squircle` in
// the Mac's Kit draws the same path): the fill on the 15-unit box, the ring
// on the centre line of its 1.5 stroke. The mark's paths are
// `icons/check.svg`'s tick and the cross the box has always drawn, on a
// 16-unit grid laid over the ring's 12-unit interior: change them
// together.
import type { JSX } from "@solidjs/web";

const FILL =
  "M7.5 0c1.115 0 1.672 0 2.139 0.07a6.3 6.3 0 0 1 5.291 5.291c0.07 0.467 0.07 1.024 0.07 2.139" +
  "L15 7.5c0 1.115 0 1.672 -0.07 2.139a6.3 6.3 0 0 1 -5.291 5.291c-0.467 0.07 -1.024 0.07 -2.139 0.07" +
  "L7.5 15c-1.115 0 -1.672 0 -2.139 -0.07a6.3 6.3 0 0 1 -5.291 -5.291c-0.07 -0.467 -0.07 -1.024 -0.07 -2.139" +
  "L0 7.5c0 -1.115 0 -1.672 0.07 -2.139a6.3 6.3 0 0 1 5.291 -5.291c0.467 -0.07 1.024 -0.07 2.139 -0.07Z";

const RING =
  "M7.5 0.75c1.115 0 1.672 0 2.138 0.08a5.55 5.55 0 0 1 4.532 4.532c0.08 0.466 0.08 1.023 0.08 2.138" +
  "L14.25 7.5c0 1.115 0 1.672 -0.08 2.138a5.55 5.55 0 0 1 -4.532 4.532c-0.466 0.08 -1.023 0.08 -2.138 0.08" +
  "L7.5 14.25c-1.115 0 -1.672 0 -2.138 -0.08a5.55 5.55 0 0 1 -4.532 -4.532c-0.08 -0.466 -0.08 -1.023 -0.08 -2.138" +
  "L0.75 7.5c0 -1.115 0 -1.672 0.08 -2.138a5.55 5.55 0 0 1 4.532 -4.532c0.466 -0.08 1.023 -0.08 2.138 -0.08Z";

const TICK = "M3.5 8.5l3 3 6-6";

/** The same box built by hand, for the notes' editor, whose list markers
 *  are DOM of its own (`NotesEditor.tsx`). Inert: the caller ticks it. */
export function checkElement(checked: boolean): HTMLElement {
  const slot = document.createElement("span");
  slot.className = "task-check-slot";
  slot.innerHTML =
    `<span class="task-check"${checked ? ' data-checked=""' : ""}></span>` +
    '<svg class="task-check-art" viewBox="0 0 15 15" aria-hidden="true">' +
    `<path class="task-check-fill" d="${FILL}" /><path class="task-check-ring" d="${RING}" />` +
    '<g class="task-check-mark"><g transform="translate(1.5 1.5) scale(0.75)">' +
    `<path class="task-check-tick" pathLength="1" d="${TICK}" /></g></g></svg>`;
  return slot;
}

export function CheckSlot(props: { children: JSX.Element }): JSX.Element {
  return (
    // Pressing the box leaves the list's selection alone
    // (`data-dnd-no-select`, `dnd-controller.ts`).
    <span class="task-check-slot" data-dnd-no-select="">
      {props.children}
      <svg class="task-check-art" viewBox="0 0 15 15" aria-hidden="true">
        <path class="task-check-fill" d={FILL} />
        <path class="task-check-ring" d={RING} />
        {/* Two groups: CSS scales the outer one (the check's grow), and
            a CSS transform would replace the inner one's attribute. */}
        <g class="task-check-mark">
          <g transform="translate(1.5 1.5) scale(0.75)">
            <path class="task-check-tick" pathLength="1" d={TICK} />
            <path class="task-check-cross" d="M5 5l6 6M11 5l-6 6" />
          </g>
        </g>
      </svg>
    </span>
  );
}
