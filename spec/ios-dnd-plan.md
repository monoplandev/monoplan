# iOS drag and drop

Decided 2026-12-24. The Mac's and the web's drag-and-drop list
(`apple/MonoplanDnd`, `js/web/src/dnd/`) under a finger, in place of
SwiftUI's `List` on the pages whose rows move or are picked. The list
first, then the board.

Status: the list is built on a user-created list's page and was run on
a phone the same day; the hold was then changed to lift at once, with
no menu ("Drag" below), and that change is compiled and driven without
a window under Mac Catalyst, not yet run on a phone. Starred's page is
on the same list since the same day, compiled and not yet run on a
phone, and the Inbox's, with the drag off, likewise. The Calendar has
the hold and the lift without the list ("The Calendar"), compiled and
not yet run on a phone. The board is built ("The board"), driven
without a window under Mac Catalyst and not yet run on a phone.

## Why our own list

`List` owns the drag's look (no placeholder where the row will land,
no way to style the lifted row), allows one row per drag, and its
selection is the system's edit mode (circles on the left, no drag
while it is on). The model the Mac and the web share already has the
slot, the placeholder and the multi-row drag; only the view was
AppKit's.

## Split

- `MonoplanDndCore` (shared, Foundation only): `DndListModel`,
  selection, windowing, autoscroll. One addition for touch:
  `beginDrag(keys:grabKey:from:at:)` starts a drag of rows the host
  names, with no press and no slop of the model's own, and leaves the
  selection as it was, through the drop too (`Drag.detached`). The
  Mac's press rules are untouched.
- `MonoplanDndTouch` (UIKit, in the same package): `DndTouchListView`
  (a `UIScrollView`, rows placed by frame and pooled, the placeholder,
  the row slide), `DndTouchRowView` (the content, the selection's
  fill, the circle), `DndTouchDragStack` (the lifted rows, in a view
  over the window), `DndTouchHoldRecognizer`.
- The app: `ItemDndList.swift`, the SwiftUI wrapper. Each row hosts
  the SwiftUI row the page had (`ItemRowView` in an `ItemLink`)
  through `UIHostingConfiguration.makeContentView()`.

- `DndTouchLift` (in `MonoplanDndTouch`): the hold, the card and the
  edge scroll for a scroll view that is not a `DndTouchListView`,
  with no slots. The Calendar's ("The Calendar").

No `UITableView`, no `UICollectionView`, no `UIDragInteraction` in the
lists.

## Gestures

**Drag: a hold.** A finger that rests 0.3 s on a row (`holdDuration`)
without straying more than 8 pt lifts it where it is, with no travel
asked of it; from there the row follows the finger. A finger that
moves before the hold is a scroll, and a tap shorter than the hold
still ticks or opens. Let go without moving and the row is set down
where it was. The recogniser stays possible until the lift, so it
takes nothing from the row's own controls before then; beginning is
what calls the scroll and the row's taps off. (First built as a hold
then 3 pt of travel, with a still hold left to the row's menu; run on
a phone 2026-12-24 and changed the same day: the hold is the drag's
alone.)

**The drag state.** No fade on the way in. At the lift
the row leaves the list for a card under the finger: the selection's
colour (the tint a picked row is filled with, over the page's
background), 12 pt corners, a shadow, and grown to 1.1 over 0.12 s
(`liftScale`) with a medium haptic. A row as wide as the screen has no
room for 1.1: the card grows only as far as the screen's edges (2 pt
short), about 1.03 on a phone, so its corners stay in sight. A card
narrower than the screen (the board's) gets the whole 1.1. The card
holds the finger where it took hold of the row.

**The placeholder.** A rounded fill in the slot the rows would drop
into, the rows from there down stepping aside over 0.15 s. It
crossfades on a change of slot, with a selection tick. The slot is
read at the lifted row's centre (the model's `.center` probe). Near
the top or the foot of the list, clear of the bars, the list scrolls
(the shared `DndAutoscroll`). Let go off the list, or a cancelled
touch: the card goes back and nothing moves.

**Pick: a short swipe to the left.** The row follows the finger,
uncovering a circle at its trailing edge; past 28 pt (`swipeThreshold`,
a tick as it is crossed, and a quarter speed beyond) the circle shows
what letting go would leave, and letting go there picks the row, or
unpicks a picked one. The swipe must start leftwards and mostly
sideways (the page's back swipe is rightwards from the edge). The
first pick turns the page to selecting.

**Selecting.** Every row shows its circle at the trailing edge, empty
or holding a dot, and a picked row has the selection's fill, a run of them
rounded as one shape. A tap anywhere on a row picks or unpicks it; the
row's own controls are off. A drag still works: held on a picked row
it carries every picked row (a stack of up to three cards and a count),
on any other that row alone, and the picks stay as they were through
the drop. The bars are the page's as before: Select All and a cross to stop at
the top, and the bottom bar gives way to Move, Star and Move to Bin.

**No menu on a hold.** The rows of these lists have no long-press
menu (`ItemRowMenu` is off under `\.rowMenuOff`): its place is taken
by the swipe, which picks the row and brings up the bar that acts on
picked rows (Move, Star, Move to Bin). Star works both ways: when
every picked row is starred it reads Unstar and unstars them. What the menu had and the bar
does not: mark done (the checkbox does it), copy the title,
duplicate. Pages still on `List` keep the menu.

## Rows

One height for the whole page (`ItemDndList.rowHeight`): the row's
insets round one line of text at the text size in use, never under the
48 pt minimum; when any row of the page has a line under its text,
every row has room for one.

A drop is `DndMove { keys, before }`, written through
`Engine.reorder_items` as one undo step (`AppModel.reorderItems`).

## Pages

1. A list's page (`ListItemsView`): built.
2. Starred (`StarredView`): built, compiled and not yet run on a
   phone. A drop is written through `Engine.reorder_starred`
   (`AppModel.reorderStarred`), one undo step, the entries the page
   cannot show keeping their place. Its rows are of any workspace, so
   the bar while selecting has Unstar and Move to Bin and no Move. A
   row's second line names its list (and its workspace when not
   Personal's), so the page's rows have room for one.
3. The Inbox (`InboxView`): built, compiled and not yet run on a
   phone. Picks and the bars only (`reorders: false`): it never
   reorders, so a hold does nothing there, and opens no menu either
   (decided 2026-12-24: one meaning for a hold, or none). The bar is
   a list's (Move only while the picked rows are of one workspace,
   Star both ways, Move to Bin).
4. Done (`DoneView`): built 2026-12-28, compiled and not yet run on a
   phone. The list for its windowing alone: every closed item in one
   list, with the drag and the picks off
   (`reorders: false, picks: false`). With neither, the hold is free
   and opens the row's menu (`menus: true`). Its headers (Today,
   Yesterday, This week, then months) are rows of the list, as tall as
   the rest so the windowing stays arithmetic, their text at the foot;
   the header in force is a label just below the bar, with no ground of
   its own: the bar's scroll edge effect reaches over it
   (`setHeaders`, `UIScrollEdgeElementContainerInteraction`), through a
   fast scroll too. Only for a list that
   neither drags nor picks: to the model a header is a row.
5. The board: built, "The board" below.

**A fast scroll** (2026-12-28, the Mac list's rule): a scroll that moves
a viewport or more in one frame, as dragging the scroll indicator down a
long list does, brings in no rows; the window is blank until the scroll
rests for a frame, then filled. Rows that scroll out stay in the scroll
view, hidden, and are reused by the pass that brings others in.

## The board

Decided and built 2026-12-24, compiled, and driven without a window
under Mac Catalyst (a reorder, a drop on another lane, on Done, a
drag called off, the hold at either edge); not yet run on a phone.
`DndTouchBoardView` in `MonoplanDndTouch`, `ItemBoard.swift` in the
app; what a board is and what its drops write is `spec/board.md`.

- **Lanes.** A sideways scroll view of lanes, each a
  `DndTouchListView` of cards under the lane's name and count. A lane
  is as wide as the screen less 30 pt a side (360 pt at most), so
  20 pt of the lane before and of the lane after shows. A swipe
  sideways comes to rest on a lane: the next one over for a flick,
  else the nearest. A lane has no ground of its own (`laneColor`
  clear, 2026-12-26), and the board tells its host the lane in view
  (`didShow`), which is where the app's add button aims.
- **The row asked for.** An item page's "Show in <list>" scrolls the
  list (or the board) to the row and marks it (2026-12-26): a grey
  fill, where a picked row's is the tint, until the list is next
  touched (`reveal(_:mark:)`, `markedKey`). A capture's row is
  scrolled to and not marked.
- **Cards.** The list's rows with a ground of their own
  (`rowGroundColor`), a gap under each, one height for the board (two
  lines of the title). No swipe picks one (`picks` off) and there is
  no selecting.
- **Lift.** The lists' hold and card, one card at a time. A card is
  narrower than the screen, so it grows the whole 1.1.
- **Over its own lane** the drag is the list's: the cards part, a drop
  is a reorder.
- **Over another lane** that lane is outlined and washed in the tint,
  and its cards part at the slot the card would take (the model's
  `setForeignHover`, read at the lifted card's centre as the list's
  own slot is). It scrolls when the finger is near its top or foot.
  Done opens no slot: it is lit and no more, and a card dropped there
  lands at its top. The gaps between lanes, a lane's header and the
  margins before the first lane and after the last all count as the
  nearest lane.
- **At the edge.** A card held within 36 pt of a side of the screen
  for 0.25 s brings in the next lane that way, with a selection tick,
  and the one after it each 0.8 s the finger stays. The lane under a
  finger at rest is read again as the board slides.
- **Drop.** On another lane the card is set down in the slot that
  stood open (hidden there until the lifted card has landed) and the
  host is told once (`DndTouchBoardDelegate.didMove`: the cards, the
  lane, the card they went above). A cancelled touch sends the card
  back.

What the list gained for it, on `DndTouchListView`:
`DndTouchListDragDelegate` (the drag's moves, a drop taken elsewhere
as a `DndTouchDrop`, its end and its landing), `setForeignHover` /
`clearForeignHover` / `takeForeign`, `setHidden`, `slotFrame`,
`dragShifted`, `picks`, `refreshes`, `rowGroundColor` and
`footClearance` (room for a bar floating over the foot, for the rows
and the scroll indicator alike).

Not built: lane hiding, a card dragged off the board, accessibility.

## The Calendar

Decided and built 2026-12-24, compiled and not yet run on a phone. A
Calendar row is let go on another day, as on the Mac and the web
(`calendar-plan.md` "Drag to reschedule"). It is not the list: the
Calendar is a collection view of day sections whose rows are not all
one height, the order within a day is the calendar's and not the
user's, and a drop names a day, not a slot. So no `DndListModel`, no
placeholder and no rows stepping aside; what it shares with the lists
is the gesture and the lifted row (`DndTouchLift` on the Calendar's
collection view, `AgendaCollection.swift`).

- **Lift.** The lists' hold (0.3 s, 8 pt), the same card under the
  finger with the same haptic. The row stays where it was, faint
  (0.3), while it is in the air.
- **What lifts.** A row a drop would move (`AgendaDrop`): not a done
  or cancelled task, and a span by its first day's row only. A hold on
  any other row, or on a day's empty line, does nothing.
- **The target** is the day under the finger: its header and rows (or
  its empty line) are under one rounded wash of the selection's
  colour (drawn over them: behind, the list's own ground hid it)
  with a 1.5 pt outline in the tint, with a selection tick on each change of day. Overdue is no
  target, and neither is anything off the days. The row's own day is
  filled too; letting go there moves nothing.
- **Scroll.** Near the top or the foot, clear of the bars, the page
  scrolls (`DndAutoscroll`), and the day under a resting finger is
  read again as it does. Days gone by can be dropped on.
- **Drop.** `AgendaDrop.write` through `Engine.set_when`
  (`AppModel.reschedule`): the day changes, the clock time and the
  length are kept, one undo step. The card is set down where it is
  and the row shows on its new day when the read comes back. A drop
  that writes nothing, and a cancelled touch, send the card back to
  its row.
- **No menu on a hold** on the Calendar's rows either, and there is
  no selecting on this page to stand in for it: star, copy, duplicate
  and bin are on the item's page, and the menu's "Move to Today" /
  "Move to Tomorrow" is the drag.
- One row at a time.

## Not done

- Accessibility: the rows are plain views. VoiceOver actions (move up
  / down, pick) and the rows' traits are to be looked at later.
- A change to the rows from elsewhere (a sync, a tick) lands without
  the animation `List` gave it.
- Dragging a row out of the list (onto another page or list).
