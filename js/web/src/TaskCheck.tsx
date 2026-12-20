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
// The squircles are Figma's smoothed corners at 60% smoothing, the usual
// stand-in for Apple's continuous corners, with the Mac's radius (32% of
// the side, `ItemCheckbox.swift`): the fill on the 15-unit box, the ring
// on the centre line of its 1.5 stroke. The mark's paths are
// `icons/check.svg`'s tick and the cross the box has always drawn, on a
// 16-unit grid laid over the ring's 12-unit interior: change them
// together.
import type { JSX } from "@solidjs/web";

const FILL =
  "M7.5 0c2.519 0 3.778 0 4.752 0.461a4.8 4.8 0 0 1 2.287 2.287c0.461 0.974 0.461 2.234 0.461 4.752" +
  "L15 7.5c0 2.519 0 3.778 -0.461 4.752a4.8 4.8 0 0 1 -2.287 2.287c-0.974 0.461 -2.234 0.461 -4.752 0.461" +
  "L7.5 15c-2.519 0 -3.778 0 -4.752 -0.461a4.8 4.8 0 0 1 -2.287 -2.287c-0.461 -0.974 -0.461 -2.234 -0.461 -4.752" +
  "L0 7.5c0 -2.519 0 -3.778 0.461 -4.752a4.8 4.8 0 0 1 2.287 -2.287c0.974 -0.461 2.234 -0.461 4.752 -0.461Z";

const RING =
  "M7.77 0.75c2.268 0 3.402 0 4.269 0.441a4.05 4.05 0 0 1 1.77 1.77c0.441 0.866 0.441 2 0.441 4.269" +
  "L14.25 7.77c0 2.268 0 3.402 -0.441 4.269a4.05 4.05 0 0 1 -1.77 1.77c-0.866 0.441 -2 0.441 -4.269 0.441" +
  "L7.23 14.25c-2.268 0 -3.402 0 -4.269 -0.441a4.05 4.05 0 0 1 -1.77 -1.77c-0.441 -0.866 -0.441 -2 -0.441 -4.269" +
  "L0.75 7.23c0 -2.268 0 -3.402 0.441 -4.269a4.05 4.05 0 0 1 1.77 -1.77c0.866 -0.441 2 -0.441 4.269 -0.441Z";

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
            <path class="task-check-tick" pathLength="1" d="M3.5 8.5l3 3 6-6" />
            <path class="task-check-cross" d="M5 5l6 6M11 5l-6 6" />
          </g>
        </g>
      </svg>
    </span>
  );
}
