# Nested lists (plan)

Status: **decided 2026-12-21; the core, its calls and the web built the same day (the web not browser-checked); macOS the same day, compiled and harness-checked, not yet run in the app (below, "macOS"); iOS read-only 2026-12-24, compiled and not yet run on a phone ("Other surfaces").**
Built in `core/src/doc.rs`: the `parent` register (`KEY_PARENT`), the
projection `resolve_list_parents` behind `all_lists` / `get_list_meta`
(`ListView.parent` is resolved), `Doc::place_list(id, parent, before)`,
the promotion on `delete_list`, the `ListParentChanged` event (and
`parent` on `ListAdded`, emitted by a list diff on place, archive, delete
and remote import), the resolved parent in the fingerprint and in JSON
export / import, and the tests below (`mod nested_lists`). The wasm event
bridge carries it (`listParentChanged`, `AppEventJs.parent`, `parent` in
the workspace snapshot JSON). The calls: `monoplan_api::moves::place_list` (one
call, so one loop undo step; a parent dragged with its children is this
call alone), `Engine.place_list(workspace, id, parent, before)` on the
FFI, `placeList(id, parent?, before?)` on both wasm handles, and
`ListInfo.parent` (resolved, so `list ls --json` carries it). Not built:
nesting from iOS (it shows the tree, "Other surfaces"), the CLI's
`list set --parent` and tree output.

**Web, first pass** (not browser-checked): `ListView.parent` in the
store (snapshot, `listAdded`, `listParentChanged`), `app.placeList`;
`js/web/src/listTree.ts` lays the active lists out in tree order and
holds the fold (one device preference, `monoplan.nav.foldedLists`, a set
of list ids); the sidebar (`nav.tsx`) draws children indented
(`data-depth`), a parent's caret in place of its icon on hover
(`.nav-list-caret`, hover only),
a folded parent lit when one of its children is open; the list pickers
(`ListPicker`, `MovePalette`, the task surface) and `[` / `]` cycling in
tree order, children indented while nothing is typed. **Drag** on the
dnd's depth policy (`js/web/src/dnd/core/depth.ts`, the "Depth policy"
section of `js/web/src/dnd/spec.md`): the clamp per gap, a parent's
shown children riding in its stack, the placeholder at the clamped
indent (24 px), the parent a nesting drop goes under outlined
(`data-drop-group-head`), the dragged row on rails (decided 2026-12-21:
it sits at the top-level column or one indent in, sliding between them
as the cursor's x changes the depth, never following the cursor
sideways; a drag that wanders past the sidebar's side keeps its drop,
only leaving above or below loses it), a folded parent
unfolding after 600 ms under a list drag (the unfold is kept). The drop
maps to `placeList` in `listDrop` (`listTree.ts`), one undo step; a
keyboard move (⌘↑ / ⌘↓) carries no depth and lands in the group of the
row under the gap, a list with children inside a group landing at top
level after it. Tests: `js/web/test/dndDepth.test.ts`,
`js/web/test/nestedLists.test.ts`.

**macOS, first pass** (2026-12-21; compiled, unit-tested and
checked in the dnd harness's frame dumps, not yet run in the app):

- *Dnd* (`apple/MonoplanDnd`, its `spec.md` "Depth policy"):
  `DndDepthPolicy`, `dndResolveDepthDrop`, `dndWithRiders` in
  `MonoplanDndCore` (`DndDepth.swift`, the web's `dndDepth.test.ts`
  cases in `DndDepthTests`, with the model under a policy); riders in
  the drag, the placeholder at the clamped indent, `dropGroup` /
  `dropGroupHead` on the rows, `DndMove.depth`, the slot re-derived on
  an order change mid-drag, the stack on rails
  (`DndDragOverlay.Rail`), x bounds off. `DndHarness --tree`, and the
  script's tree steps: the clamp at each gap kind, the outlined head, a
  parent's stack, the rails' x settling, a fold opened under the drag.
  The policy's `hasChildren` keeps a folded parent (no shown children)
  at top level, as the web's does.
- *Tree and drop* (`MonoplanMacKit/ListTree.swift`, the web's
  `listTree` / `listDrop`, its cases in `ListTreeTests`):
  `NavSection.tree`, `MainWindowModel.sidebarRows`, `placeLists`
  (the tree written into `sections` first, then `Engine.placeList`;
  a drop that changes nothing writes nothing). The sidebar's list drag
  moved from `moveLists` to `placeList`.
- *Sidebar* (`SidebarLists.swift`): rows in tree order, a child
  indented by the icon slot and its gap (20.75 pt, also the drag's
  indent); a parent's caret (the workspace heading's chevron, a button)
  in place of its icon on hover only, folding without opening the list
  ("Show Nested Lists" / "Hide Nested Lists" for VoiceOver); the fold
  per Mac by list id (`MainWindowModel.foldedLists`, `UserDefaults`
  `MonoplanNavFoldedLists`); a folded parent shows the selection of
  an open child (a click on it opens the parent); a folded parent
  under a list drag for 600 ms unfolds and stays so; the head a drop
  would nest under outlined (1.5 pt accent, inset, no fill); `[` / `]`
  in tree order, a folded group's children skipped. Item drops on the
  sidebar unchanged.
- *Pickers*: `NavSection.pickerLists` (Inbox, then tree order, with
  `PanelList.depth`) for the item panel's and quick entry's
  `ListField` and the move panel (`MovePanel.swift`), a nested list
  indented by its icon column and gap while nothing is typed.

`before` (as built) names a sibling in the destination group, not the
row under the gap: group order is the flat order of the group's rows,
which may sit apart, so "above the next row on screen" cannot place a
list last in a group whose rows are scattered. The row lands right
before `before`'s row, or (`None`) right after the group's last row,
right after the parent for an empty group, at the end for top level.

A list can sit under another list in the sidebar, **one level deep**. The
parent is an ordinary list: it keeps its own items, order, board and saved
view. Its children's items do not roll up into it. Nesting is a sidebar
grouping and nothing else: no lens, list page, board, search hit or item
location changes meaning.

Not chosen: arbitrary depth (a third sidebar level under workspaces turns
filing into work, and against the focus thesis), and folders as a new kind
of thing with no items (a second concept for what a list can already do).

## Data

One new ListMeta register (`data-model.md` "ListMeta"):

| Field | Type | Notes |
|---|---|---|
| `parent` | string? | the id of another ListMeta row in the same doc. Absent ≡ top level. Never `inbox`, never the row's own id, never a list in another doc. Read through the projection below: a value that breaks a rule is kept as written and ignored, never repaired by a read. |

The flat `lists` MovableList stays the only order. Siblings are shown in
their relative order in it: a parent's children are the rows naming it, in
`lists` order, wherever they sit in the flat sequence. So moving a parent
never touches its children, and reordering inside a group is a flat move
next to the neighbouring child.

**Not `LoroTree`.** The tree CRDT resolves cycles itself, but deleting a node
deletes its subtree: a move of X under Y concurrent with deleting Y loses X
(its items reach Inbox through the catch-all; the list is gone). It would
also need a migration off `lists`, and two devices converting at once would
leave duplicate rows. A register cannot lose a list.

## Projection (the contract)

Pure, in Rust above `Doc` (`all_lists()` gains a resolved `parent` per row,
or a second projection beside it), so every client renders the same tree.
A row is **eligible as a parent** when it is the first row with its id
(the duplicate-row rule), not archived, and its own `parent` resolves to
nothing, i.e. it is shown at top level.

List X is shown under P exactly when:

1. X's `parent` names P, P ≠ X, and P's row exists in this doc;
2. P is not archived;
3. P's own `parent` is absent or does not resolve under rules 1 and 2 (it
   names a missing row, P itself, or an archived list).

Otherwise X is shown at top level. Rule 3 reads only P's raw `parent` and
its target row, never further, so nothing recursive is walked, and:

- **dangling parent** (Y deleted while another device moved X under Y): X
  at top level;
- **cycle** (X → Y and Y → X, or longer): every row in it has a resolving
  parent, so no row in it is top level, so every row in it is shown at top
  level. Symmetric, no tie-break;
- **too deep** (X → Y while another device set Y → Z): Y under Z, X at top
  level;
- **archived parent**: children at top level of the active nav while it is
  archived, back under it when it is unarchived. An archived list never
  hides a live one;
- **archived child**: in the archived section like any archived list; back
  under its parent on unarchive if the parent is still eligible.

Invariants, checked by the tests: every active list appears exactly once in
the active tree; depth ≤ 1; no list under itself, a missing list or an
archived list; replicas holding the same ops build the same tree whatever
order the ops arrived in.

## Writes

- **Place** (`Doc::place_list(id, parent, before)`, `monoplan_api::moves::place_list`
  beside `move_lists`, built): the flat move and the `parent` write (or its
  deletion) in **one commit**, one undo step. Refuses a parent that is
  `inbox`, the list itself, a list with a parent, or any parent when the
  moved list has children. These refusals keep one device honest;
  concurrency can still produce any state, and the projection covers it.
- **Delete list**: unchanged for the list's own items, and in the same
  commit deletes `parent` on every row naming it, so its children are
  promoted visibly rather than through the fallback. A peer that misses it
  still lands on the fallback.
- **Archive**: unchanged, single register; children fall to top level by
  the projection, nothing written to them.
- **Cross-doc**: none. A list keeps no parent across workspaces; moving a
  list between workspaces is not a feature.

## Sidebar (web, macOS; iOS below)

**Expand / collapse.** A list with children, on hover, shows a caret in
place of its icon. Clicking the caret expands or collapses the group without
opening the list; clicking anywhere else on the row opens it as now. A
childless list never shows a caret. Expanded / collapsed is a device
preference keyed by list id, not doc state (like a folded workspace). When
the open list is a child of a collapsed group, the parent row shows the
selection, so the selection never disappears. A collapsed parent has no resting cue
(decided 2026-12-21): the caret shows on hover only, so the list's icon
always stands at rest.

**Drag: depth from the gap.** One dnd, not a second component: the web's
(`js/web/src/dnd/`) and its port (`apple/MonoplanDnd/`) gain an optional
**depth policy**. Rows carry a depth and are drawn indented by it; the item
lists pass no policy and stay at depth 0, unchanged. Once the vertical
position has picked a gap, the depth is clamped to what the gap allows:

```
min   = depth of the row below the gap (0 if none)
max   = 0 if the dragged list has children,
        otherwise min(depth of the row above + 1, 1)
depth = clamp(start depth + round(dx / indent), min, max)
```

Sideways movement only moves the indent where `min < max`: the gap below a
group's last child, or below a childless top-level list. There, left takes
a child out of the group to top level after the parent, neutral or right
keeps it in (or, from top level, makes it the last child). Everywhere else
the indent does not move, which is also the answer to "why won't it nest".
`indent` is the sidebar's child indent; the drag's start depth is the
dragged row's own.

The placeholder is drawn at the clamped depth. The drop reports gap and
depth; the parent is the nearest row above the gap at depth 0 when depth is
1, none when 0. One `place_list` call.

**The parent is outlined.** While the clamped depth is 1, the list it
will go under is outlined as a right-clicked row is (a 1.5 pt accent
outline, inset; the web's `.nav-item[data-expanded]`), with no fill. At
depth 0 nothing is marked. The outline says "into this list"; the
placeholder's indent says where in its group. (Decided 2026-12-21 after
trying a wash over the whole group as one band: two fills competed with
the placeholder, and a band has to follow the rows as they nudge.)

**Dragging a parent** drags it and its children as one stack (the dnd's
existing stack): the children ride along and are never candidate gaps.

**Hover over a collapsed parent during a drag** expands it after a short
delay, so its gaps can take the drop.

Item drops on the sidebar (`SidebarDrop.swift`, the web nav) are unchanged:
a child list is a drop target like any list; a collapsed group's children
take nothing until it expands.

## Other surfaces

- **iOS**: no hover, so a parent shows an always-visible disclosure control;
  nesting by drag on iOS is open (a "Move into…" action on a list's menu may
  be enough). Built read-only 2026-12-24 (compiled, not yet run on a phone):
  Home's lists in tree order on the Kit's `ListTree` (`[ListInfo].tree` in
  `TypedRows.swift`), a child's row indented, a parent's with a chevron
  after its name that folds the group (a tap anywhere else opens the list;
  folded ids a device preference, `foldedLists`); the list editor
  (`ItemListEditor`, through `AppModel.lists(inDoc:)` and `ListRef.depth`)
  in tree order with children indented, flat while a search narrows it.
  Nothing on iOS writes a parent.
- **List pickers** (item surfaces, capture, quick entry, the move palette):
  children indented under their parent, in projection order.
- **Search**: a list hit may name its parent ("Parent › Child"); open.
- **CLI**: `list set --parent <list>` / `--no-parent`, and `lists` printing
  the tree; open.
- **URLs**: unchanged; a list's address is its id.

## Tests

- **Property test** (core): N peers, random create / delete / set and clear
  parent / reorder / archive / unarchive, synced in random orders and
  partial merges; after every merge, the invariants above on every peer.
- **Named cases**: two- and three-list cycles; delete parent concurrent with
  move under it; concurrent reparent to depth 2; archived parent and
  unarchive; duplicate ListMeta rows where one copy has a parent; delete
  parent promotes children in one undo step.
- **Dnd** (web unit tests, `DndHarness` frame dumps): the clamp at each gap
  kind, the lit group, a parent's stack, collapsed-parent expand on hover.
