# Board (lifecycle view)

Board view is a **second lens on an existing list**, not a new container kind.
Every user list can be viewed as a board. The core allows one for the
reserved `inbox` too (leaving out items that have a date, as its list
does: `spec/inbox-plan.md` "Membership"), but no client offers it: the
Inbox is one flat queue over every workspace. Archiving
a list (`spec/data-model.md` "Archived lists") changes nothing here: an
archived list's board — lanes, order, saved view — remains intact and renders
normally when the list is opened from the archived section. The board
has **five fixed lanes** driven by item lifecycle — there are no user-created,
renamed, reordered, or deleted lanes:

```
Backlog | Todo | In Progress | Review | Done
```

Bin is **not** a lane. Binned items are the existing global discarded-items
view (`spec/data-model.md`), reachable from the nav, not the board.

The lane *set* is fixed; lane *visibility* is not. A client may hide lanes
(see "Lane visibility" below) — a small board can render as few as two. Hiding
is display-only and never changes any item's state.

The flat list view and the board share one order. The list view shows the
list's **Open** projection (the four open states) in their single manual
order — the list view is the binary done | other lens: everything Open, with
Done and Binned elsewhere. The board splits that same Open order into the four
open lanes by lifecycle state and adds a Done lane. Moving an item between
lanes changes its lifecycle (`spec/data-model.md` "Lifecycle"); it does not
reorder anything by itself.

## Lanes

- **Backlog / Todo / In Progress / Review** — the list's Open items with the
  matching lifecycle state, in list order.
- **Done** — the list's closed-but-not-binned items (`state is Done |
  Cancelled && binned_at == null`), sorted by the workflow register's `at`
  **descending** (id asc tiebreak). Scoped to the current list. This is the
  per-list slice of the global Done view. Cancelled is deliberately **not a
  sixth lane**: a cancelled card sits in the Done lane with a cross instead
  of a tick (on the web a Done lane card has no checkbox, the small tick or
  cross sits beside its closing date, 2027-01-01, not browser-checked; it is
  reopened by dragging it out, from its Status menu or by key), so the closed history stays in one place and the lane set (and
  its `LaneSet` bitmask / view grammar) is unchanged.

The open lanes **preserve relative order** from the list's Open projection:
an item's position is the same whether you read `order/<list-id>` linearly or
read the open lanes left-to-right, top-to-bottom. A lifecycle change moves an
item between lanes without changing its underlying order entry.

## Lane visibility

Clients may hide any lane except one (at least one lane always renders).
Hiding is a display preference: it is part of the list's **view** (see
"Default view"), so it resolves like the lens itself — a client's local
override, else the saved default — and "Save as default" publishes the visible
lane set along with the lens. It never touches item state:

- A hidden lane's items keep their state and their place in the shared Open
  order; they simply don't render on this client.
- A hidden lane is not a drop target; drags land only on visible lanes.
- Whether a hidden lane shows a collapsed stub (name + count) or vanishes
  entirely is a client presentation choice, not spec'd here.

This is what keeps five states from imposing five columns: a solo user can run
`Backlog | In Progress | Done`, or even just `In Progress | Done`, while a
team list shows all five.

### State on the flat list

The list view flattens the four open states into one order, so an item's
state is otherwise invisible there. Clients may offer a per-list, client-local
**show state** display option that badges each open row with its state label.
Like lane hiding it is display-only, never syncs, and is off by default. It
has no meaning on the board (the lane is the state) or on the Done view.

## Projection

- The board reads the list's Open projection (the core's per-list `open`
  index — see `spec/data-model.md`) and partitions it by
  `ItemView::lifecycle()` into the four open lanes. No new core projection is
  needed; the open lanes are four views of one ordered array.
- Done is a timestamp sort over the list's closed-but-not-binned items
  (done and cancelled), exactly the global Done view filtered to this
  `list_id`.
- `ItemView` carries the lifecycle state and its `at` timestamp; the state is
  the displayed lane.

## Interactions

Every lane move is one `set_item_lifecycle` commit (`spec/data-model.md`) —
the target lane *is* the target state, uniformly:

- **Drop into an open lane** (Backlog / Todo / In Progress / Review) — set
  that lifecycle state. If the drop names a target position in the shared
  Open order, fold a `move_item` reorder into the same commit.
- **Drop into Done** — set lifecycle Done (never Cancelled: cancelling is
  an explicit action — context menu, `⇧X`, the status picker — not a drop
  target). Done is timestamp-ordered, so a drop position within Done is
  ignored.
- **Drop from Done into an open lane** — set that state, for a done or a
  cancelled card alike; the item reappears in the Open order at its preserved
  entry position (drops naming a position fold the reorder in, as above).

Lanes are the state axis; lists are the location axis. A **cross-list move**
(the `m` palette, the task dialog's list picker, or a drag onto a list in the
nav) is a relocation only: it never changes lifecycle. A closed item moved to
another list stays closed and appears in the target's Done lane; reopening it
is a separate lane drop or un-done. The one exception is a *binned* item, which
is restored into the target list on move — the Bin is outside the workspace,
so a move while binned has no meaning (restore reveals the preserved state, so
a done-then-binned item arrives Done).

## Capture

- Adding in an **open lane** creates the item directly in that lane's state
  (`add_item` — the `lifecycle` field omitted for Backlog; an add variant sets
  `[state, now]` in the same commit for the other three).
- The list view's capture creates Backlog items (`add` default).

## Default view

A list carries an optional **saved default view**: the lens a client renders it
in before that client overrides it locally, and — for the board lens — which
lanes it shows. It is synced doc state — one encoded scalar register on the
list's `ListMeta` (`view`), or on the doc-level `settings` map (`inbox_view`)
for the reserved `inbox`, which has no ListMeta row. See `spec/data-model.md`.

```
DefaultView = "list" | "board" | "board:" Lane ("," Lane)*
Lane        = "backlog" | "todo" | "in_progress" | "review" | "done"
```

The lane list names the **visible** lanes in ladder order; bare `"board"` is
the canonical form for all five. Parsing is set-like (order and repeats are
tolerated and normalised on re-encode), but an unknown lane name or an empty
lane list is unparseable. Writers never emit an empty set — at least one lane
always renders.

The whole view is one register, not a mode flag plus a lane set, so a
concurrent save on another device replaces it atomically rather than merging a
mode from one device with lanes from another (same rationale as `Location`).
The list lens carries no lane state — it always encodes as bare `"list"` — so
two specs that render identically also compare identically.

Resolution, per list, on every client:

```
local override (if any)  →  saved default (if any)  →  built-in flat list
```

- Absent ≡ "no saved default", including a value written by a newer client that
  this build doesn't recognize: an unparseable register reads as absent, so a
  future lens degrades to the local fallback rather than rendering something
  wrong.
- The default only decides what an **un-overridden** client renders. Changing
  it never disturbs a client that has its own override.
- `set_default_view(list_id, view)` accepts the reserved `inbox`; that write
  lands in `settings` and surfaces as `SettingsChanged`, not
  `ListDefaultViewChanged`.
- Export/import carries it: `ExportList.view` per user list and
  `ExportSettings.inbox_view` for Inbox, both in encoded form. Import applies
  per-list views to the fresh lists it creates; like every other doc-level
  setting, Inbox's is exported for fidelity but not applied by the additive
  importer.

## Client (web) contract

- Per-list view (list ⇄ board, plus the board's visible lanes) resolves as
  above: a **local override** in `localStorage` (`monoplan:list-view`, a map of
  list id ⇒ encoded view) wins over the synced default. The same account may
  want a board on desktop and a flat list on a phone, or fewer lanes on the
  phone's narrower board.
- The override map holds only genuinely divergent lists. Choosing a view that
  matches what the client would render anyway *drops* the override rather than
  pinning it, so a client that never diverges keeps following the account.
- List ⇄ board is a display menu in a list's header (2026-12-26, not
  browser-checked; it was a segmented control): an icon button showing the current view's icon, named
  "Display", opening "List" and "Board", the current one ticked (not on Inbox,
  which is always the flat queue).
- The list's title menu carries its other display choices, after Rename /
  Archive / Delete: "Show state" (flat list only), "Restore view defaults"
  (drops this client's override and its show-state flag; disabled when there
  are none) and "Save view as default", which publishes the current view to
  the doc and clears this client's override for that list (it now follows the
  default it just set). The save is disabled when the current view already is
  the saved default.
- Board renders the five fixed lanes (minus locally hidden ones); there are no
  lane CRUD, rename or reorder affordances. A lane's label opens a menu whose
  one action is "Hide" (disabled on the last lane showing; hiding a lane clears
  its selection). While any lane is hidden the header shows a struck-eye
  button with the count of hidden lanes (named "N hidden"), which opens a
  menu of the hidden lanes alone, one "Unhide <lane> (<item count>)" action
  each and, while more than one is hidden, "Unhide all" last (showing only: a lane is hidden from its own menu); hidden lanes do not render at all (no
  stub). The generic drag-and-drop
  infrastructure (placeholder, nudge, foreign-lane drop targets,
  one-transaction remove+insert) is retained; only custom-column-specific
  behaviour is removed.
- Lane visibility is part of the view spec, so it lives in the same override
  map and is published by the same "Save view as default". Hiding never mutates
  item state.
- Outside the board, state is set from a **status picker** listing all six
  workflow states (the four open states, Done, Cancelled) with the current one
  ticked: the task dialog's status badge, and the row context menu's Status
  submenu. The context menu acts on the whole target set (the selection when
  the row is part of it) in one `set_items_lifecycle` commit. Neither is
  offered while the item is binned.
- A drag between open lanes is a same-list lifecycle change: the item is
  **not** spliced out of the list's Open array (`listOpen`), it stays in place
  and its lane is recomputed from the lifecycle state. Only Done / Cancelled
  / Binned transitions remove it from `listOpen`.
- ← and → move one visible lane at a time without wrapping. An empty
  lane takes focus and clears the card selection. Moving through empty
  lanes keeps the previous card’s screen height for the next landing.
- Capture is a **draft card** in the lane (2026-12-17, not browser-checked),
  the board's take on the list view's draft row: the same pseudo-item, settle
  and side-pane mirror (`Workspace.startBoardDraft` / `settleDraft`,
  `boardDraft.ts` for the slot), no dialog. The "+" at the far edge of an
  open lane's header, shown while the pointer is over the lane, opens one at
  the lane's top (2026-12-19, not browser-checked; it replaced an add button
  under the lane's cards, and ↓ from the last card opens nothing since);
  N opens one below the selected open card. Without one it opens at the
  top of the focused open lane, falling back to the first visible open
  lane. The "+" is disabled in every lane while a draft
  card is open, until that card settles.
  Enter commits and carries on below the card just
  made; Escape, ↑ and a click away commit a named draft and drop an empty one.
  The item is created in the lane's state at that place in the Open order: the
  top is just above the lane's first card and the end just below its last, so
  other lanes' cards keep their places. The Done lane has no capture (no "+"): a card gets there by being done.
  The draft card is the only card that is typed in: it grows with a long
  title and is never shorter than a card.

## Client (macOS)

First pass built 2026-12-16, compiled and not yet run in the app:
`BoardView.swift`, one `DndListView` per lane over `apple/MonoplanDnd`
(`setForeignHover` for the slot a card from another lane would take).

- A list / board menu in the toolbar of a user list (2026-12-26,
  compiled and not yet run in the app; it was a segmented control): a
  button showing the current view's glyph, named "View", opening "List"
  and "Board" with the current one ticked, as the web's. Which lists are
  boards is this Mac's alone (`ListViewStore`, `UserDefaults`): the
  local override of "Default view" with nothing else behind it. The
  synced default (`view`) is neither read nor written, and there is no
  "Save as default".
- Lane visibility (2026-12-17, compiled and not yet run in the app), as
  the web's: a press on a lane's name or count (or a right click on its
  header) opens a menu whose one action is "Hide", dimmed on the last
  lane showing; a lane going off the board gives up its selection.
  While any lane is hidden the toolbar shows a struck eye with the
  count, before the list / board menu, whose menu is one "Unhide
  <lane> (<item count>)" row a hidden lane and "Unhide All" last while
  there is more than one. Which lanes are hidden is this Mac's alone
  (`ListViewStore`, `UserDefaults`), as which lists are boards; ← and →
  step over hidden lanes.
- A drop within a lane or onto another is one `Engine.move_to_lane`
  (`monoplan_api::moves::move_to_lane`, the web's `reorderWithin` / `onDragEnd`
  rules in Rust), so one undo step. Cards also drag onto the sidebar,
  as a list's rows do.
- Capture is a draft card (2026-12-19; on the list's draft code since
  2026-12-20, `DraftSlot`, compiled and not yet run in the app; it
  replaced a new-card row after each lane's last card), with the
  behaviour of a list's draft row (`spec/mac-dnd-plan.md` "Drafts"):
  the "+" at the far edge of an open lane's header, shown while the
  pointer is over the lane, opens one over the lane's first card; plain
  N one below the lane's topmost selected card (over its first with
  none; from Done, over the first card of the first visible open lane);
  ↓ on a lane's last card one at its end. It is the lane list's trailer
  (`BoardDraftCard` in the lane's `DraftSlot`), the only card typed in,
  grows with a long title and is never shorter than a card. Its items
  are made in the lane's state (`NewItemFields.state`) straight above
  the list's next open item after the draft's place, whatever lane that
  is in (`NewItemFields.before`, from the board's `open` order), so the
  other lanes' cards keep their places and a run keeps its order; an
  empty lane's top is the list's top, a lane's end with nothing after
  it the list's end. Unlike the web's: the top of an empty lane is the
  list's, not just above the lane's next card. Each title sent waits in
  the slot as the card it will be (`BoardCard`) until its card lands
  there.
- A card is the checkbox, the title on three lines at most (12 pt), and the
  star: no date, checklist count or assignee yet. A Done lane card has no
  checkbox, as on the web (2027-01-01, compiled and not yet run in the
  app): a small tick or cross sits before its closing date, and it is
  reopened by dragging it out or from the item panel.
- ← and → (2026-12-17, compiled and not yet run in the app) move the
  keyboard and the selection to the lane before or after, onto the card
  nearest the previous card’s screen height, and slide the board so the
  lane is wholly in view. An empty lane keeps that height for the next
  hop, shows an accent outline and reveals its "+" if it has one.
  Selecting a card, or opening a lane's draft card,
  brings its lane into view by the same rule: the least scrolling that
  shows the whole lane with the board's margin beside it.
- Not built: the saved default, "show state" on the flat list.

## Client (iOS)

Built 2026-12-24, compiled and driven without a window under Mac
Catalyst, not yet run on a phone: `ItemBoard.swift` on
`MonoplanDndTouch`'s `DndTouchBoardView` (`spec/ios-dnd-plan.md` "The
board", which has the gestures).

- A list / board switch in a user list's "…" menu (2026-12-26; it
  was a segmented control in the toolbar): "List" and "Board" at the
  menu's top, the current one ticked. Which lists are boards is this phone's alone
  (`AppModel.boardLists`, `UserDefaults`); the synced default is
  neither read nor written.
- One lane in view at a time, the edges of the lanes beside it
  showing; a swipe sideways goes to the next. All five lanes, always:
  no lane hiding.
- A lane is its name and count over its cards. A card is the checkbox,
  the title on two lines at most, and the star; a tap on it opens the
  item's page. A Done card's checkbox is grey and does nothing
  (2026-12-31, too easy to hit by accident): a drag to another lane or
  the item's page reopens it.
- A hold lifts a card. A drop within a lane or onto another is one
  `Engine.move_to_lane`, as the Mac's, so one undo step. Done opens no
  slot: the lane is lit, and the card lands at its top. Done's own
  cards do not reorder (2026-12-26; the lane is newest first): one
  lifts to go to another lane, and let go over Done it goes back
  where it was.
- A lane has no ground of its own (2026-12-26): its cards, in a fill,
  sit on the page's. A lane a drop would land in is still washed and
  outlined.
- No selecting on the board, and no menu on a hold. No draft card:
  Home's capture bar adds to the list, in the state of the lane in
  view (2026-12-26; Backlog from Done's lane, an item is not created
  closed; the sheet's status menu can still change it), and the board
  goes to the new card.
- Not built: lane hiding, the saved default.

## Future

Custom grouping (user-defined lanes / fields) is intentionally left
**unspecified**. The board is deliberately coupled only to the lifecycle model,
not to any lane-definition storage, so a future grouping feature is unconstrained
by this spec.
