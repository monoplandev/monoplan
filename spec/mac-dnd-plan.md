# macOS drag and drop

Plan (decided 2026-11-15). Bring the web's drag and drop to the native
macOS window (`apple/MonoplanMac`, `spec/swift-bindings-plan.md` "The
macOS window"): reorder inside a list, Starred and the sidebar's lists;
drag items onto a list, Starred or the Bin in the sidebar. No board
(the Mac window has none yet), no lifecycle lane drops.

Status: phase 1 built 2026-11-15. Phase 2 attempted 2026-11-15 and
**abandoned**: the Swift code was reverted, the window is back on
SwiftUI lists. What was learnt is in "Phase 2 attempt" below; a v2
spec for the macOS side is to be written before another attempt.
Phase 3's list reorder built 2026-11-22 and its item drops, with
phase 4's drop across workspaces, 2026-11-23 (both below), not yet run
in the app. The AppKit mapping below is the original plan, not a
design proven in the app.

**v2 baseline (spike, 2026-11-20):** `apple/MonoplanDnd/`, a port of
the web component itself rather than a mapping onto `NSTableView`:
frame-positioned rows in a scroll view, our own nudge, placeholder,
drag stack and autoscroll, no `NSDraggingSession`. A Foundation-only
core (selection, windowing, the drag state machine) under an AppKit
view, with a harness window and scripted drags that dump frames
(the "way to see it" asked for below). Contract and web → AppKit
mapping in `apple/MonoplanDnd/spec.md`.

**Phase 2 built on it (2026-11-20):** a list's rows and Starred's are
`ItemList.swift` over `DndListView`: multi-select, drag to reorder and
⌘↑ / ⌘↓ through `reorder_items` / `reorder_starred` (the model reorders
its own rows first, so the list never shows the old order while the
write is out), right-click on several rows to bin them in one step
(`set_binned_many`). One row selected opens its panel; none or several
shut it. An Inbox neither drags nor reorders. Rows are AppKit with the
checkbox and star hosted from SwiftUI. The other lenses are still
SwiftUI lists.

**Sidebar list reorder (2026-11-22):** the half of phase 3 that moves
lists. Each workspace's active lists are one `DndListView` block
(`SidebarLists.swift`) set into the SwiftUI sidebar `List` under its
Inbox, as tall as its rows, with no row insets and 6 pt wider than the
cell either side, which puts its rows and selection where the system's
are (measured off-screen against a sidebar `List`: same icon column,
title, count and selection rect to the pixel). Drag one list
through `move_lists`; the model reorders `sections` first. Since
2026-12-21 the drag is through `place_list` on the dnd's depth policy
(nested lists, `spec/nested-lists-plan.md` "macOS"; compiled, not yet
run); `move_lists` stays on the FFI. Right-click
is Delete. One list at a time (`multi` off). The sidebar never has the
keyboard (2026-12-20; before then ⌘↑ / ⌘↓ reordered and ↑ / ↓ moved
between a workspace's lists): a click picks a row and gives the
keyboard to the list pane's rows (`MainSplitViewController.focusContent`:
the shown list, table or board lane with a selection, else the first,
once the pane shows the pick), and Tab passes over it. The blocks
refuse first responder (`DndListView.takesFocus` off); the SwiftUI
`List` has no public switch, so `guardSidebarFocus` watches the
window's first responder and sends the keyboard to the rows when
anything in the sidebar but a text field takes it. The block's selection is its own (the list
shown when it is one of these; the `List` then has no selected row),
in the web nav's grey (`surface_active`, `spec/colors.md`), text
unchanged on it (2026-11-22;
first built in the system's accent blue). The block does not scroll (`DndListView.scrolls`
off): the wheel goes to the sidebar. Inbox, the lenses and the
workspace headings stay SwiftUI rows. Not built: dragging a list into
another workspace, autoscroll of the sidebar during a drag, arrows
across the block's edges into the SwiftUI rows.

**Item drops on the sidebar (2026-11-23):** the other half of phase 3,
and phase 4 with it. Rows dragged out of a list, an Inbox or Starred
and let go on a sidebar row, as the web's `onDndDragEnd`:

- *A list or an Inbox*, of any workspace: the rows become its first
  items in the order shown (an Inbox queues them at its end), binned
  ones restored, Done ones still Done. Rows of another workspace cross
  over with their ids and stars; when that changes who sees them
  (either end has other members) `MoveConfirm` asks first, with the
  web's wording for several items. One call, `move_items_across`, so
  one undo step whatever mix of workspaces the rows came from (Starred
  mixes them).
- *Starred*: `star_items`; the rows keep their lists.
- *The Bin* (a row only while something is binned, as on the web):
  `set_binned_many`.

**The move panel (2026-12-19, compiled and not yet run in the app):**
the same move without a drag, the web's `MovePalette`. "Move…" in an
item row's menu (a list's rows, a board's cards, Starred, Assigned,
Done, the Inbox, a Calendar row; not the Bin, whose rows are restored)
opens a panel on the rows the menu is for, several included
(`MovePanel.swift`). It is Search's panel (`SearchPanel.swift`): the
same glass under the bar, one field, the rows under it, ↑ / ↓ (round
the ends) and Return, Escape or a click elsewhere to shut it. The rows
are `MainWindowModel.moveOptions`: the items' own workspace's Inbox and
active lists, then every other workspace's, a shared workspace's tagged
with its name; filtered as typed on either name (`matchesName`), no
engine call. It opens with the highlight on the list the items are all
in, ticked, and picking that one moves nothing. Any other pick is the
drop on a list above (`MainWindowModel.move`: `move_items_across`, first
in the list, `MoveConfirm` when the audience changes), but the
selection goes on to the row after the moved ones (the one above at the
end; on a board, within the lane), so a list, a board or the Inbox is
sorted without going back to the rows (2027-01-02, not yet run in the
app; `RowAdvance`). Starred, Assigned, Done and the Calendar keep a moved
row, and do not advance. No key opens it
(the web's `m`) and the Edit menu has no entry.

The drag is `DndListView`'s own, so nothing of AppKit's finds the row
under it. Each row that takes a drop is a `SidebarDropZone` in the
window's `SidebarDrops` (`SidebarDrop.swift`), asked with the pointer
through the list's `dragDidMoveTo` / `dragWillEndAt`: a SwiftUI row
(Starred, Bin, an Inbox) has a `SidebarDropMarker` view behind its
label, and a workspace's lists block is one zone that answers by row.
Over a row that would take them the drag stack eases to half size
about the pointer, and back when it leaves (2026-12-18,
`DndListView.dragStackShrunk`; not on the web, not yet run in the app).
The row under the drag is lit as the web's `data-drop-active`: the
list's selection ground under a 1.5 pt outline in the accent colour.
A row scrolled out of the sidebar or in a folded workspace takes
nothing; over anything else the drag is the list's own (a reorder, or
a snap back).

The model drops the rows from the list on screen at once (or puts them
on top, for a drop on the list shown), as a reorder does, so they do
not snap back for the frames the write is out. The selection clears
unless the drop was on the list shown, and the panel shuts with it. An
Inbox's rows now drag (`reorder` off, `drag` on): they have nowhere to
go in the Inbox and snap back unless a sidebar row takes them. Done's
rows drag the same way since 2026-11-23 (the lens moved onto
`ItemList`, `reorder` off, several rows selectable): onto a list or an
Inbox they move and stay Done, and stay in the lens unless its filter
leaves the new list out; onto the Bin they are binned; onto Starred
nothing happens (the core stars Open items only), as on the web.
Assigned's rows the same day, on the same terms: a move keeps the
assignee, across workspaces too (it is the mover's own:
`sharing-plan.md` "Assignment"), so the row stays in the lens; Starred stars them. Its row
has small print at the far edge, so its star follows the text. Not
built: drags from the other lenses (Calendar, Bin: not on
`DndListView`), unfolding a folded workspace or scrolling the sidebar
under a drag.

**Drafts (2026-12-20, compiled and not yet run in the app; replaced
the new-item row of 2026-11-20, a row always at a list's end):** a new
item is typed in a draft, the web's draft row. A list's draft slot
rests as a row after the last one (`DraftRest`, "Add an item…", put
back 2026-12-20, not yet run): a press on it opens a draft in its
place; a lane has no resting card, its drafts are on demand only. A list's and
a board lane's are one piece of code (`DraftSlot`, with `DraftRow` in
a list and `BoardDraftCard` in a lane, `spec/board.md` "Client
(macOS)"). Plain N opens one below the topmost selected row, or over
the first with none (an Inbox's at its end, a queue); ↓ on the last row
(or in an empty list) one at the end. It is the list's trailer, set
over a row (`DndListView.setTrailer(above:)`), and what is typed in it
is made straight above the list's open item after its place
(`NewItemFields.before`; the end with none), so a run keeps its order.
While it is open nothing is selected and the panel is the new item's
page (below). Return with a title makes it and carries on with an
empty draft in the same place, at once; Escape makes it and ends, the
item selected; the keyboard leaving makes it and ends. With no title
Return and Escape close it (↑ goes to the row above), and the panel
goes back to what it showed. A title sent waits in the slot, drawn as
the row or card it will be (selected, by Escape), until the item's row
lands in its place (`DraftSlot.take`, before the order renders): the
row takes over in the same pass, so nothing under it moves. Text left
in a draft when the list goes elsewhere is made in the list it was
typed under. "Nothing here" shows only on an empty list that takes no
draft (an empty list's resting row says it). On
Starred too (2026-12-20, not yet run): its draft makes the item in
Home's Inbox and stars it where the draft is, in the one capture call
(`NewItemFields.star` / `star_before`, the web's `captureToFocus`).
The toolbar's
"+" (2026-12-20, not yet run; the list section's last button on a
list shown as rows, the Inbox and Starred, where New Item was till
2026-12-19) opens a draft over the first row, an Inbox's at its end
(a lane and a Calendar day have their own "+").
Done has a log row (2026-12-24, compiled and unit-tested, not yet run;
`ItemList.logs`, the web's Done log row in `Workspace.tsx`, built the
same day and not browser-checked): N or the toolbar's "+" opens a
draft over the first row, its box a muted tick; what is typed is made
in Home's Inbox already done (`NewItemFields.state`), the panel its
page as for any draft. No resting row, none by ↓ past the end, and a
title sent does not wait in the slot (its row lands under the draft).
Not built: the date phrase suggestion on a new title. A Calendar day's
row (`ItemAddRow`) is its own.

**The row on the item panel (2026-11-20):** the web's draft mirror
(`TaskDialog.tsx` `NewItemTarget.draft`). The panel is always shown
(decided 2026-11-20: it no longer opens on a selection and folds away
without one; empty with nothing selected, Escape empties it). The row
taking the keyboard puts the item it will be on the panel
(`ItemCapture` in `MainWindowModel`): the title follows the row as it
is typed, and the list, date, times, event flag and place picked there
are held and go on the item as it is made, in one call and so one undo
step (`monoplan_api::items::capture`, `Engine.capture_item`). The capture is an item
as soon as its title is left with text in it:

- Return in the row makes it and starts the next capture, fields clean.
- A press in the panel that takes the keyboard from a named row makes
  it and puts the panel on it, its views kept as they were (the field
  the press landed in carries on, now writing to the item).
- The same press from an empty row leaves the capture on the panel,
  where its title is typed; Return or leaving that title makes the
  item, and the panel is its page.
- Escape, or the keyboard leaving an empty row for anywhere else,
  drops the capture, and the panel goes back to the item it showed,
  if it showed one.

A capture shows its notes (since 2026-12-28; typing in them makes the
item: `notes-plan.md` "Web UI") but no history, and has no status, star
or "…" in the bar; the list picker re-targets it, across workspaces
too, with no audience confirm (nothing exists to move). A draft holds
a title sent until its row lands (`DraftSlot.take`); a Calendar day's
row holds its text until the item is in the rows wherever it went (the
model's `captureSettled`). Not built: a capture opened from the bar's
New Item button (still a stub), done / state / star on a capture.

## What the web does

The web carries its own component (`js/web/src/dnd/`, contract in
`dnd/spec.md`): virtualised fixed-height rows, block selection,
placeholder + nudge, an overlay stack of the dragged rows with a count,
autoscroll, touch. It emits `move { keys, beforeKey }` for a reorder and
document-level `primavera-dnd-dragmove` / `dragend` events for drops
outside the list.

- **Reorder in a list** (`Workspace.tsx` `onReorder`):
  `planReorderMoves(openIds, keys, beforeKey)` (`js/web/src/reorder.ts`)
  plans at most one `moveItem` per dragged row, all inside one
  `withActionBatch` (one undo step). Indices address the open projection.
- **Reorder in Starred**: the same planner over Home's full Focus entry
  list (hidden foreign / unresolved entries included, `spec/focus.md`),
  each step a `moveInFocus`.
- **Reorder sidebar lists** (`nav.tsx` `onReorder`): `moveList` per
  displaced list over the active (unarchived) lists. Inbox sits outside
  the draggable set and is never moved.
- **Drop onto a sidebar row** (`Workspace.tsx` `findDropTarget` /
  `onDndDragEnd`): rows carry `data-drop-list-id` / `data-drop-bin` /
  `data-drop-focus`; the dragged ids are taken in the source view's
  visible order.
  - *List*: the rows land as the target's **first** items, in visible
    order (`relocateTo`). Binned rows are restored; Done rows stay Done.
    Rows of another workspace cross with `moveToDoc` (ids kept), behind
    a confirm when the audience changes (`confirmingCrossDoc`). Selection
    clears unless the target is the list on screen.
  - *Bin*: `setBinnedMany` over the not-yet-binned rows.
  - *Starred*: `addToFocusMany`: each Open, not-yet-starred row
    prepended so the batch sits on top in visible order; items keep
    their list.

## AppKit mapping

No custom component. `NSTableView` / `NSOutlineView` give the whole
web component with public API (CLAUDE.md "No private APIs"):

| Web | AppKit |
|---|---|
| Drag the selection after a 3px slop | `tableView(_:pasteboardWriterForRow:)`, one writer per selected row; AppKit drags every selected row |
| Overlay stack + count | `NSDraggingSession.draggingFormation = .stack`; the count badge is the system's |
| Placeholder + nudge | `draggingDestinationFeedbackStyle = .gap` (the attempt's sticking point, below) |
| Between rows vs onto a row; end slot | `validateDrop` / `acceptDrop` with `.above` vs `.on`, retargeted via `setDropRow(_:dropOperation:)` |
| Autoscroll | built in |
| Escape cancels | built in |
| Drop onto Inbox / list / Starred / Bin | sidebar as a source-list `NSOutlineView`; `.on` drops for items, `.above` drops for list reorder |
| `⌘↑` / `⌘↓` move selection | `keyDown` on the table |

One private pasteboard type, `app.monoplan.item-ids` (and
`app.monoplan.list-ids` for the sidebar's own drag), carries the ids
with their workspace; a target accepts by type, which replaces the
web's `isItemDrag` sniffing. Rows stay SwiftUI views hosted in
`NSHostingView` cells, so the existing row (tick, star, context menu)
carries over.

SwiftUI `List` + `.onMove` / `.dropDestination` is rejected: the
package targets macOS 14 (multi-item drag APIs are macOS 26), `.draggable`
drags one item not the selection, `.onMove` and on-row drops fight in a
`List`, and the item list's row identity is positional
(`ForEach(... id: \.offset)`, kept deliberately for list switching),
which breaks move animation.

## Engine: the FFI surface (phase 1)

**One typed call is already one undo step.** `HostCmd::Call` brackets
the closure with `History::before` / `record` across every open doc
(`crates/engine/src/host.rs` `on_call`, `crates/api/src/undo.rs`), so a call that
writes several times, in one doc or several, undoes as one action. No
batch / transaction API is needed: each multi-row gesture is one
multi-id call. Each is a plain function in `crates/api/src/moves.rs`
(testable over bare docs) and one `Engine` method in `crates/ffi`.

The rules live in Rust, not Swift, so iOS gets them when it adds
reordering (memory: put cross-doc rules in Rust above `Doc`).

| `Engine` method | api fn | Does |
|---|---|---|
| `reorder_items(workspace, ids, before)` | `reorder_items` | Reorder within the ids' own list: the ids become one block, in list order, directly above `before` (nil: at the end). Indices over the open projection, planned by `plan_reorder` (the port of `planReorderMoves`). |
| `move_items(workspace, ids, list, index)` | `move_items` | Land `ids` (caller's visible order) at the 0-based open `index` of `list`, contiguous; binned ones restored first. Done stays Done. The sidebar drop passes `index = 0`. Same workspace only. |
| `reorder_starred(ids, before)` | `reorder_starred` | Starred reorder over Home's full entry list, `before` a starred id or nil (end). |
| `move_lists(workspace, ids, before)` | `move_lists` | Sidebar list reorder over active lists; `before` nil appends. Reserved lists refused by the core. |
| `set_binned_many(items, binned)` | `set_binned_many` | Bin / restore `ItemRef`s from any workspace; ones already in the wanted state skipped. |
| `move_items_across(items, to, list, index)` | `move_items_across` | `move_items` for `ItemRef`s of any workspace (2026-11-23): rows of `to` move as `move_items` moves them, the rest cross over (`move_items_across_docs` per source doc: ids kept, Focus retargeted) and sit directly under them, as the web's `relocateTo`. The audience confirm is the client's. |
| `star_items(items)` | `star_items` | Star `ItemRef`s from any workspace on top of Starred in the given order; already starred or not Open skipped (`addToFocusMany`). |

`ItemRef { workspace: Option<String>, id }` is the cross-workspace row
handle: the lenses (Starred, Calendar, Bin) mix workspaces, and a drop
from them onto the Bin or Starred must still be one step. `workspace`
is the call's selector grammar (doc id, name, nil = Home), resolved
against `Ctx::workspaces`.

`before` rather than an index everywhere a reorder happens: it is what
a drop between two rows names, and it stays right when the client's
rows are a filtered view of the order (Starred's hidden entries). A
`before` that is itself being dragged resolves to the first undragged
row after it. The existing single-row `reorder_item` / `move_item` /
`move_starred` stay for the panel and menus.

Cross-workspace relocation was phase 4: `move_items_across`, above.

## Phases

1. **FFI** — `crates/api/src/moves.rs` + the six `Engine` methods +
   `ItemRef`. Done when: Rust tests cover the planner (port of
   `js/web/test/reorder.test.ts`, exhaustive convergence included) and
   each call over bare docs (block order, restore-on-move, skip rules,
   one undo step per call through `History`); `cargo build -p
   monoplan-ffi` passes. Swift bindings regenerate in phase 2 with the
   first consumer.
2. **Item list as `NSTableView`** — replace the SwiftUI item list and
   Starred list in `MainWindow.swift` with an AppKit table (hosted
   SwiftUI cells, same selection → panel contract), multi-select,
   `.gap` reorder via `reorder_items` / `reorder_starred`, `⌘↑/⌘↓`.
   Attempted and abandoned 2026-11-15 (below).
   Done when: reorder of one and several (discontiguous) rows works in
   a list and in Starred, one Undo reverts it, list switching is no
   slower than today.
3. **Sidebar as `NSOutlineView`** — workspaces as groups, Inbox and
   lists as rows, lenses on top. Item drops `.on` Inbox / a list
   (`move_items` index 0) / Starred (`star_items`) / Bin
   (`set_binned_many`), with the hover highlight; list reorder
   `.above` via `move_lists`. Selection clears unless dropped on the
   shown list. Done when: every web sidebar drop works from a list and
   from Starred, refusals (another workspace's list until phase 4) show
   no highlight. Built without the outline view: list reorder
   2026-11-22, item drops 2026-11-23 (above).
4. **Across workspaces** — `move_items` accepts `ItemRef`s from other
   workspaces via `move_items_across_docs` (ids kept, Focus retargeted,
   one entry in `History` spanning both docs) behind a confirm sheet
   when the audience changes. Done when: a drop onto another
   workspace's list moves, undoes as one step, and asks first. Built
   2026-11-23 as its own call, `move_items_across`.

## Phase 2 attempt (2026-11-15, abandoned)

`ItemTable.swift` replaced the list and Starred with an `NSTableView`
(hosted SwiftUI cells, multi-select, `.gap` drag, ⌘↑ / ⌘↓ through
`reorder_items` / `reorder_starred`). It ran, with too many
interaction defects to converge by iterating without seeing it run;
the Swift was reverted. Kept from it:

**Hosted cells are fast enough, updated in place.** Switching between
two lists, off-screen window at the app's size, to laid out and drawn,
median per switch (macOS 26, release build):

| | 50 rows | 300 | 1,000 |
|---|---|---|---|
| SwiftUI `List` (today's, positional ids) | 6 ms | 8 ms | 9 ms |
| table, `reloadData`, hosted cells | 42 ms | 44 ms | 47 ms |
| table, `reloadData`, plain `NSTableCellView` | 53 ms | 58 ms | 62 ms |
| table, in place, hosted cells | 4.3 ms | 4.2 ms | 4.5 ms |
| table, in place, plain cells | 3.0 ms | 3.5 ms | 3.9 ms |

The row count barely matters (the table makes only the ~18 visible
cells). `reloadData` builds every visible cell again rather than
reusing them, and on macOS 26 even an AppKit checkbox measures itself
through SwiftUI, so plain cells are no cheaper to build. In place
means by position, as the SwiftUI list's `id: \.offset`: rewrite the
cells the table holds, insert or remove rows only at the end, keep the
selection by id. This part worked.

**What went wrong, as reported from the app:**

- Rows moved by `moveRow` animate at AppKit's default pace, far too
  slow; wrapping in `NSAnimationContext` with a short duration was
  tried, effect unconfirmed.
- Transparent, layer-backed rows flickered and blended as they slid;
  their dividers flickered. Opaque rows, redraw-on-demand
  (`layerContentsRedrawPolicy`), no divider at a selection and raising
  the moved rows (`zPosition`) were tried; a flicker remained.
- The drag image sat a row above the pointer from the drag's start,
  and the row right above the dragged one did not nudge when dragging
  up. View and layer geometry were probed equal (no SwiftUI offset).
  The likely cause, not confirmed: AppKit validates a drop at the
  drag's start, over the source row, and `.gap` opens a gap there,
  sliding the source row down under a still image. Refusing slots
  where nothing would move was the last change, untested in the app.
- Hiding the dragged rows for the drag (`hideRows`) left a gap under
  the dropped rows and fixed nothing: dropped.
- A hosted cell's drag image needs its own `draggingImageComponents`
  (the default builds it from `textField` / `imageView`), drawn on an
  opaque background; `.stack` formation jumps the images to the
  pointer.

**For v2:** decide the drag feedback first (AppKit's `.gap`, its
`.regular` insertion line, or our own nudge and slot over a table with
feedback off): the attempt's failures were all there. And build a way
to see it before the feature: a harness window with fake rows whose
frames can be captured during a scripted drag.

## Double-click and Return: the title in the panel

Decided and built 2026-12-20, compiled and not yet run in the app. A
double-click on a list's row or a board card, or plain Return while
the rows have the keyboard and one item is in the panel, edits the
item's title **in the panel**, never in the row: the row is selected,
and the panel's title (`PanelTitle`) takes the caret once the item's
page is shown (`MainWindowModel.editTitle` / `titleEditOf`, dropped on
a new selection or a binned item). Return in the title commits and
gives the keyboard back to the rows (`focusContent`); a click elsewhere
commits and leaves it where it went; Escape still shuts the panel.

Why not in the row: one editable copy of the title on screen (no
question of which has focus or the undo), a card is too narrow to edit
a wrapped title without the lane reflowing under the pointer, and rows
stay display-only views (`ItemRowContent`, `BoardCard`), which keeps
them cheap to recycle (60 fps scrolling) and keeps focus and height
changes out of the drag code. The web's double-click opens the item's
page the same way (`Row.tsx`). A draft row is the one inline editor.
The Calendar's table has both: Return through the window's monitor, a
double-click since 2027-01-02 (`AgendaTable.editTitle`; tested in an
off-screen window, not yet run in the app).

## Copy and paste

Built 2026-12-19, compiled and not yet run in the app. The web's item
clipboard (`itemClip.ts`), with its format now in Rust too
(`monoplan_core::clip`, `crates/api/src/clip.rs`): `Engine.copy_items`
renders rows of any workspace as plain text (titles; Done's stamped
log lines from Done), html with the payload in `data-monoplan`, and
the payload alone; `Engine.paste_items` clones them into a list or the
Inbox below the last selected row (the end without one), and
`Engine.paste_starred` files each clone where it came from (Home's
Inbox if that is gone) and stars it. One call, one undo step. Plain
text pastes one item a line. The payload gained
`assignee` (kept only by a paste into its `origin` doc), on the web
too; still not carried: attachments, the star. On the Mac
(`ItemClipboard.swift`): "Copy" in every item row menu (lists, Inbox,
Starred, Assigned, Done, Bin, the board, the Calendar), Edit › Copy
(⌘C: the selected rows, else the panel's item) and Edit › Paste (⌘V:
into a list, a board, the Inbox or Starred) when no text has the keys.
On a board the paste takes the state of the lane that has the keyboard
(a card selected in it, or its blank ground clicked), Done included,
below that lane's selected card or at its foot (`lane` on
`paste_items`, the lane found by its list's identifier,
`BoardView.lane(of:)`), as the web's board paste takes the anchor
card's lane.
Html is the carrier between the Mac and a browser both ways.

## Open questions

- Drag out to other apps (plain text of the titles, like `itemClip.ts`)
  — cheap to add as a second pasteboard type; not required.
