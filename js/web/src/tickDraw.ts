// Animate the check when the user ticks a `.task-check` box: the ring
// out, the fill in, the tick drawn (styles.css "The check"). One delegated
// listener rather than a hook in every checkbox owner (Row, Upcoming,
// TaskDialog, SubtasksField): a user's own change event marks the box
// `data-ticking`, which starts the animation on it and the layers beside
// it (`TaskCheck.tsx`), and a timer a little past
// the animation takes the mark off. A box that renders already checked
// (load, sync, undo, a remount) never animates. A cancelled box draws a
// cross, not a tick, and is left alone.

document.addEventListener(
  "change",
  (e) => {
    const box = e.target;
    if (!(box instanceof HTMLInputElement)) return;
    if (!box.classList.contains("task-check")) return;
    if (!box.checked || box.hasAttribute("data-cancelled")) return;
    restart(box, "data-ticking", 300);
  },
  true,
);

const timers = new WeakMap<HTMLElement, Map<string, number>>();

/** Set `attr` on `el` afresh, so its animation restarts on a quick
 *  repeat, and take it off once the animation is over. A repeat drops
 *  the earlier timer, which would otherwise cut the new run short. */
function restart(el: HTMLElement, attr: string, ms: number): void {
  let byAttr = timers.get(el);
  if (!byAttr) timers.set(el, (byAttr = new Map()));
  clearTimeout(byAttr.get(attr));
  el.removeAttribute(attr);
  // Force a style flush so the removal lands before the re-add.
  void el.offsetWidth;
  el.setAttribute(attr, "");
  byAttr.set(
    attr,
    window.setTimeout(() => el.removeAttribute(attr), ms),
  );
}
