# Subtasks

Status: **first pass built 2026-11-18: core, wasm and web; the macOS item panel and the iOS item page 2026-11-19. Not on the CLI.**

**To be replaced (decided 2026-12-21):** checklists in the notes
(`notes-plan.md` §6) replace subtasks. The removal is not built (no
conversion: pre-launch); both are there until it is, never at launch.

**Vetoed (2026-08-27): subtasks as full items** (an item located under a
parent item, with its own lifecycle, location and lens membership). It hides
things too well. The explored design is in git history
(`df2e4fbc:spec/subtasks-plan.md`).

**Direction (2026-11-18): a subtask is a text node with done / not done**,
owned by its parent item. Shopping lists, travel checklists. First class (its
own structure on the item and its own rows in the item surface, with a count
on the parent's row), not checkboxes inside notes: a text editor is a poor
place to tick things on a phone. Not an item: no location, no dates, no star,
no assignee, no row in any lens.

**Vetoed (2026-11-18): subtasks shown in lists.** Subtasks sit only in the
item details page. A list, board or lens never renders them, expanded under
the parent or otherwise; the most a parent's row carries is a count.

Open: whether a subtask records a done timestamp (leaning no; not stored).

**A subtask can be ticked as it is added (2026-12-09, all three
clients).** With the caret in it the add field is drawn as an unticked
row, so its box works: ticked with text typed, the subtask is added
already done, in one write and one undo step (`add_subtask`'s `done`),
and the caret stays in the add field for the next one, as after Enter.
With nothing typed the box does nothing: there is no ticked empty
draft to carry or to clear. The add row's own box never shows a tick;
the new row above it does. Pointer and touch only (the box is not a
Tab stop). Web not browser-checked; the Mac and iOS fields compiled,
not run.

## As built (2026-11-18, first pass)

- **Core.** `items/<id>/subtasks`, a mergeable `LoroMovableList` of atomic
  `{id, text, done?}` maps; the register row in `data-model.md` is the
  contract. `Doc::add_subtask` (with `done`, for one added ticked) / `set_subtask_text` / `set_subtask_done` /
  `move_subtask` / `remove_subtask`, `ItemView.subtasks`,
  `AppEvent::ItemSubtasksChanged` (the whole list, on local writes, remote
  imports and undo alike; `ItemAdded` carries the list too). The diff
  classifier routes the list's diffs by event path, as it does `notes`.
- **Wasm.** `addSubtask` / `setSubtaskText` / `setSubtaskDone` /
  `moveSubtask` / `removeSubtask`; `subtasks` crosses as JSON text on
  `itemAdded` / `itemSubtasksChanged` and as an array in the snapshot.
- **Web.** `SubtasksField` in the task surface between the place and the
  notes (existing items only until 2026-12-09, below): a checkbox and a text field per subtask, a
  hover grip at the row's end, and a trailing "Add subtask" field that
  keeps the caret after Enter. Enter commits and moves down, Backspace in
  an emptied row removes it (the only way to remove one: the hover ✕ was
  dropped 2026-11-19), Up / Down walk the rows, Alt+Up / Alt+Down
  reorder, Escape puts the text back. Dragging the grip reorders
  (2026-11-19): the row follows the pointer inside the list, the rows it
  passes step aside, the release is one `moveSubtask`, Escape cancels.
  Long text wraps (2026-11-22): fields are textareas sized to their
  text, the checkbox and grip sit on the first line, and the grip drag
  measures each row's height. The text stays one line: Enter commits,
  a pasted newline becomes a space. Up / Down walk a wrapped row's lines
  before leaving it from its start / end. List rows and board cards show a `done/total` count on open
  items, nothing else. Duplicate copies subtasks with their ticks.
  Since 2026-12-09 the field follows the iOS one (below), not
  browser-checked: no standing add row (the add field is "+ Subtask"
  only while there are no subtasks and nothing is typed, and after that
  is seen only while the caret is in it, as one more row, reached by
  Enter or Down in the last row or by Tab), a done subtask is greyed,
  not struck through, and a row emptied and then left is removed
  (Escape still puts the text back first). Unlike iOS there is no pill
  and the field is always drawn: Backspace in the emptied only row
  removes it and leaves the caret in the add field.
  On all three clients the add field is "+ Subtask" only without the
  caret: with the caret in it, even before the first subtask, it is an
  unticked row with the active fill (2026-12-09).
  The same day the field shows on a capture too: its first subtask
  makes the capture an item, untitled if no title is typed
  (`notes-plan.md` "Web UI", the capture rule), and the field stays the
  same one across that, so the caret keeps its place. The field is
  built per target and writes only to it: text left in the add field
  is committed as the caret leaves, which can be after the surface has
  moved on to another item.

- **Typed api and FFI (2026-11-19).** `api::items::Subtask`,
  `ItemInfo.subtasks` (in `item show --json` when the item has any),
  `api::items::{add_subtask, set_subtask_text, set_subtask_done,
  move_subtask, remove_subtask}` and the five `Engine` methods of the
  same names. No CLI command writes subtasks.
- **macOS (2026-11-19).** `SubtasksField.swift` in the item panel
  between the place and the notes, the web's field key for key (Option
  for Alt): checkbox, one-line field, hover grip, trailing "Add
  subtask". The grip drag is plain SwiftUI offsets over rows of one
  height, not a table or a system drag session. A reorder is shown at
  once and held until the reread brings it. Backspace removes an
  emptied row on a fresh press only: AppKit selects a field's text as
  it takes the focus, so a held key would otherwise run up the list. A
  binned item's subtasks are shown, not edited. No count on the Mac's
  rows yet. Long text wraps (2026-11-23), as on the web: vertical-axis
  fields, the checkbox and grip on the first line, the grip drag over
  each row's measured height. Return (any modifier) commits; a pasted
  newline becomes a space. Up / Down walk a wrapped row's lines, read
  off the window's field editor, before leaving from its start / end.
  Since 2026-12-09 the field follows the iOS one as the web does
  (compiled, not run): no standing add row, a faint fill behind the row
  the caret is in, a done subtask greyed and not struck through, a row
  emptied and then left removed, and a Backspace that removes a row
  leaving the caret after the last character of the row above (the
  field editor's selection is set once it has the focus). No pill:
  Backspace in the emptied only row leaves the caret in "+ Subtask".
  Nothing waits on the engine to be seen: a sent subtask is drawn as a
  row at once (as on iOS), a removed row goes at once and a tick shows
  at once, each until the reread brings the engine's own, and given up
  on after 5 s (a failed write is the window's error).
  Backspace in an empty field did nothing on the Mac until the same
  day: the key reports U+007F and the handlers matched only
  `KeyEquivalent.delete` (U+0008), so they never ran (`backspaceKeys`
  takes both). Found and checked by hosting the field alone in a
  scratch window and sending it key events; the keys above (Return,
  Backspace up the list, Backspace on the only row) pass there.
- **iOS (2026-11-19).** `ItemSubtasksField.swift` on the item page
  between the fields (since 2026-12-06 the set fields' rows and the
  pills that add the rest) and the notes, edited in place (no editor of
  its own). Since 2026-12-06 the field is drawn only once the item has
  a subtask: the first is added from a "Subtask" pill in that row, which
  opens the field with the caret in it, and a field left with nothing
  added goes again. The Mac's field for touch, rows a full 44 pt, the grip always
  shown. A row emptied and then left (Return, or the focus going) is
  removed: the software keyboard reports no Backspace in an empty
  field. A hardware keyboard gets the Mac's keys. The page now puts the
  keyboard away on a scroll. No count on iOS rows yet. Long text wraps
  (2026-11-23), the Mac's way; a software keyboard's Return arrives as
  a newline in the field and is taken as the commit, and a hardware
  keyboard's Up / Down read the caret from the field's `TextSelection`.
  Since 2026-12-07 there is no standing "Add subtask" row: the add
  field shows as "+ Subtask" only while there are no subtasks and
  nothing is typed, and after that only while the caret is in it,
  looking like one more row (Return in the last row or in the add field
  starts the next subtask; no inserting between rows); the row the
  caret is in has a faint grey fill; a done subtask is greyed, not
  struck through; a Backspace that removes a row leaves the caret
  after the last character of the row above.

Not built: "untick all" for a re-used checklist, subtask
text in search, a count on the calendar's rows or any Mac or iOS row, CLI.
