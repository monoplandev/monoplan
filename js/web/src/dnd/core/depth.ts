// Depth from the gap (`spec/nested-lists-plan.md` "Drag"): an optional
// policy that lets sideways movement pick how deep a drop lands, for a
// tree of at most `maxDepth` levels drawn as flat rows. The vertical
// position picks the gap as before; this clamps the depth to what that
// gap allows. Pure: the controller calls it with the collapsed order
// (the rows left once the dragged ones are taken out).

import type { Key } from "./types.ts";

export interface DndDepthPolicy {
  /** Px of sideways movement per level; also the placeholder's indent. */
  indent: number;
  /** The deepest a row may sit (1 for one level of nesting). */
  maxDepth: number;
  /** A row's own depth, 0 at top level. */
  depthOf(key: Key): number;
  /** The rows that ride along when `key` is dragged (its children), in
   *  order. They leave the list with it and are never candidate gaps. */
  childrenOf(key: Key): Key[];
  /** Whether `key` has children at all, shown or not (a folded parent's
   *  are not shown, so `childrenOf` gives none). A dragged row with
   *  children stays at top level. Defaults to `childrenOf` being
   *  non-empty. */
  hasChildren?(key: Key): boolean;
}

/** Whether a drag of `selected` may nest: none of them has children. */
export function canNest(selected: readonly Key[], policy: DndDepthPolicy): boolean {
  return !selected.some((k) =>
    policy.hasChildren ? policy.hasChildren(k) : policy.childrenOf(k).length > 0,
  );
}

export interface DepthDrop {
  /** The gap, an index into the collapsed order (its length: the end). */
  index: number;
  depth: number;
  /** At depth > 0, the rows of the group the drop joins: its top-level
   *  row and the rows under it, in order. Empty at depth 0. */
  group: Key[];
}

/** Resolve a drop at gap `index` of `order` for a drag that started at
 *  `startDepth` and has moved `dx` px sideways. `canNest` is false when a
 *  dragged row has children of its own: it stays at top level.
 *
 *  ```
 *  min   = depth of the row below the gap (0 if none)
 *  max   = 0 if the drag can't nest,
 *          otherwise min(depth of the row above + 1, maxDepth)
 *  depth = clamp(startDepth + round(dx / indent), min, max)
 *  ```
 *
 *  A gap where `min > max` (inside a group, for a drag that can't nest)
 *  takes no drop: the index moves down to the first gap past the group. */
export function resolveDepthDrop(
  order: readonly Key[],
  index: number,
  startDepth: number,
  dx: number,
  canNest: boolean,
  policy: DndDepthPolicy,
): DepthDrop {
  const depthAt = (i: number): number =>
    i >= 0 && i < order.length ? policy.depthOf(order[i]) : 0;
  const bounds = (i: number): [number, number] => {
    const min = i < order.length ? depthAt(i) : 0;
    const above = i > 0 ? depthAt(i - 1) + 1 : 0;
    const max = canNest ? Math.min(above, policy.maxDepth) : 0;
    return [min, max];
  };
  let i = Math.max(0, Math.min(index, order.length));
  let [min, max] = bounds(i);
  while (min > max && i < order.length) {
    i++;
    [min, max] = bounds(i);
  }
  const wanted = startDepth + Math.round(dx / policy.indent);
  const depth = Math.max(min, Math.min(wanted, max));
  const group: Key[] = [];
  if (depth > 0) {
    // The nearest row above at a shallower depth heads the group.
    let head = i - 1;
    while (head >= 0 && depthAt(head) >= depth) head--;
    if (head >= 0) {
      group.push(order[head]);
      for (let j = head + 1; j < order.length && depthAt(j) >= depth; j++) group.push(order[j]);
    }
  }
  return { index: i, depth, group };
}

/** The keys a drag of `selected` carries: each selected row followed by
 *  the rows that ride along with it, in `order`, each once. */
export function withRiders(
  order: readonly Key[],
  selected: readonly Key[],
  policy: DndDepthPolicy,
): Key[] {
  const carried = new Set<Key>(selected);
  for (const k of selected) for (const c of policy.childrenOf(k)) carried.add(c);
  return order.filter((k) => carried.has(k));
}
