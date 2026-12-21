// Nested lists in the sidebar and the list pickers
// (`spec/nested-lists-plan.md`). The core resolves every list's parent
// (`ListView.parent`); this only lays the active lists out in tree
// order: each top-level list in `lists` order, followed by its children
// in `lists` order. Nothing here decides who is under whom.

import { createSignal } from "solid-js";
import type { ListView } from "./sync/store.ts";

export type ListTreeRow = {
  list: ListView;
  /** 0 at top level, 1 under a parent. Never deeper. */
  depth: 0 | 1;
  /** Active lists shown under this one. */
  childCount: number;
};

/** The active lists in tree order. With `folded`, the children of a
 *  folded parent are left out (the parent row stays, with its
 *  `childCount`). */
export function listTree(
  order: readonly string[],
  byId: Readonly<Record<string, ListView>>,
  folded?: (id: string) => boolean,
): ListTreeRow[] {
  const active = order
    .map((id) => byId[id])
    .filter((l): l is ListView => l !== undefined && l.archivedAt == null);
  // The core never names an archived or nested list as a parent, so a
  // child's parent is always a top-level active row; one that isn't (a
  // store caught mid-update) shows at top level rather than vanishing.
  const topLevel = new Set(active.filter((l) => l.parent === undefined).map((l) => l.id));
  const shownUnder = (l: ListView): string | undefined =>
    l.parent !== undefined && topLevel.has(l.parent) ? l.parent : undefined;
  const children = new Map<string, ListView[]>();
  for (const l of active) {
    const p = shownUnder(l);
    if (p === undefined) continue;
    const kids = children.get(p);
    if (kids) kids.push(l);
    else children.set(p, [l]);
  }
  const out: ListTreeRow[] = [];
  for (const l of active) {
    if (shownUnder(l) !== undefined) continue;
    const kids = children.get(l.id) ?? [];
    out.push({ list: l, depth: 0, childCount: kids.length });
    if (folded?.(l.id)) continue;
    for (const k of kids) out.push({ list: k, depth: 1, childCount: 0 });
  }
  return out;
}

// ---------- drop (a sidebar drag or keyboard move → placeList) ----------

/** A row of the sidebar as the dnd shows it: `parent` set at depth 1. */
export type DropRow = { id: string; depth: 0 | 1; parent?: string };

export type Placement = { id: string; parent: string | null; before: string | null };

/** The `placeList` calls for a sidebar move of `keys` to the gap above
 *  `beforeKey` (`null`: the end), in `rows` (the shown tree), in order.
 *
 *  With `depth` (a drag under the dnd's depth policy, which clamped it):
 *  at 1 the lists join the group of the nearest top-level row above the
 *  gap, above the row under the gap when that is in the group, else at
 *  the group's end; at 0 they go to top level above the row under the
 *  gap. Without (a keyboard move, ⌘↑ / ⌘↓): the group of the row under
 *  the gap, and a list with children (`hasChildren`) dropped inside a
 *  group lands at top level after it. A moved child whose parent moves
 *  too rides along with no call of its own. */
export function listDrop(
  rows: readonly DropRow[],
  keys: readonly string[],
  beforeKey: string | number | null,
  depth: number | undefined,
  hasChildren: (id: string) => boolean,
): Placement[] {
  const byId = new Map(rows.map((r) => [r.id, r]));
  const moved = keys.filter((id) => byId.has(id));
  const movedSet = new Set(moved);
  const leads = moved.filter((id) => {
    const p = byId.get(id)!.parent;
    return p === undefined || !movedSet.has(p);
  });
  const rest = rows.filter((r) => !movedSet.has(r.id));
  const below = beforeKey === null ? undefined : byId.get(String(beforeKey));
  if (depth !== undefined) {
    const belowAt = below ? rest.findIndex((r) => r.id === below.id) : rest.length;
    const above = belowAt > 0 ? rest[belowAt - 1] : undefined;
    const parent =
      depth >= 1 && above ? (above.depth === 0 ? above.id : (above.parent ?? null)) : null;
    const before = parent !== null ? (below?.depth === 1 ? below.id : null) : (below?.id ?? null);
    return leads.map((id) => ({ id, parent, before }));
  }
  // The first top-level row after `group`'s rows in `rest`, or null.
  const afterGroup = (group: string): string | null => {
    const at = rest.findIndex((r) => r.id === group);
    return rest.slice(at + 1).find((r) => r.depth === 0)?.id ?? null;
  };
  return leads.map((id): Placement => {
    if (below === undefined) return { id, parent: null, before: null };
    if (below.depth === 1 && below.parent !== undefined) {
      return hasChildren(id) || id === below.parent
        ? { id, parent: null, before: afterGroup(below.parent) }
        : { id, parent: below.parent, before: below.id };
    }
    return { id, parent: null, before: below.id };
  });
}

// ---------- fold (a device preference, keyed by list id) ----------

const FOLD_KEY = "monoplan.nav.foldedLists";

function loadFolded(): Set<string> {
  try {
    const raw = localStorage.getItem(FOLD_KEY);
    const ids: unknown = raw ? JSON.parse(raw) : [];
    return new Set(Array.isArray(ids) ? ids.filter((x) => typeof x === "string") : []);
  } catch {
    return new Set();
  }
}

const [folded, setFolded] = createSignal<ReadonlySet<string>>(loadFolded());

/** Whether the group under list `id` is folded on this device. Ids are
 *  unique across workspaces, so one set covers every workspace. */
export const isListFolded = (id: string): boolean => folded().has(id);

export function setListFolded(id: string, fold: boolean): void {
  const next = new Set(folded());
  if (fold) next.add(id);
  else next.delete(id);
  setFolded(next);
  try {
    if (next.size === 0) localStorage.removeItem(FOLD_KEY);
    else localStorage.setItem(FOLD_KEY, JSON.stringify([...next]));
  } catch {
    // Best-effort; failing to persist just means the group reopens next load.
  }
}
