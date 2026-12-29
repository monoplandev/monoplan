# Quick entry (macOS)

Decided and built 2026-12-21, compiled and not yet run in the app.

A keyboard shortcut, from any app, opens a glass bar with a text area
(placeholder "Quick entry") and, on the line below, the list it goes to on
the left and a grey cancel (✕) and a blue tick (✓) on the right. The text wraps; the area starts two lines
tall, grows a line at a time downwards (its top stays put) and scrolls past
eight.

- **The list** is the item panel's list field (`ListField`, generalised
  to a `ListFieldValue` for this): at rest the list picked, as wide as its name (the search box, open, at
  least 130 pt), its content in line with the text
  above, with no fill until the pointer is over it (`ListField.filled`), a click turns
  it into a "Search lists" box with the lists under it (the system's text
  suggestions on macOS 15 on), typing narrows them, ↑ / ↓ and Return pick,
  Escape shuts it; the caret goes back to the text after. Its rows are the
  item panel's: the picked workspace's Inbox and active lists, then every
  other workspace's, a shared one's named in the row. Read again at each
  open. It says Inbox (Home's, as the window's capture) on each fresh
  entry and goes back to it after an add or a cancel; a hidden draft keeps
  its pick, and a pick whose list has gone falls back to the Inbox. Before
  macOS 15 its own dropdown is drawn inside the bar's panel and is cut off
  by it.
- **Return** or the tick adds the text, trimmed, as a new item at the end
  of the picked list (`Engine.add_item`) and shuts the bar. The first line is the title; any lines after it are the
  item's notes (`Engine.edit_notes` straight after, its own undo step; a
  failed notes write still counts as added). Empty text does nothing; the
  tick is dimmed.
- **⇧↩** or **⌥↩** breaks the line.
- **Escape** or the cross shuts the bar and drops the text.
- A click anywhere else only hides it: the text is kept for the next open.
  The shortcut again while the bar has the keyboard hides it too.
- A failed add (no engine, an engine error) beeps and keeps the text.

The bar is a non-activating panel (`QuickEntryPanel`, a `SearchPanel` with
`.nonactivatingPanel`): it takes the keyboard while the app in front stays
in front and the window stays where it is. Over every Space and full-screen
app, centred on the screen under the pointer, a fifth of the way down.
Search's glass, shadow and arrival. Because the app may not be active, the
panel routes ⌘X / ⌘C / ⌘V / ⌘A / ⌘Z / ⇧⌘Z to the field itself.

## The shortcut

A device setting (`UserDefaults` `quickEntryShortcut`, `QuickEntryShortcut`
in the Kit): ⌃⌥Space unless changed; can be removed (stored empty, so it
stays off across launches). Registered with the Carbon Event Manager's
`RegisterEventHotKey` (`GlobalHotKey.swift`): public API, sandbox-safe, no
Accessibility permission, and the keystroke is swallowed.

Settings › General › Quick entry has the recorder (`ShortcutRecorder.swift`):
click, then press a key with ⌘, ⌃ or ⌥ (Shift alone or no modifier beeps);
Escape stops without a change, Delete or the cross removes the shortcut.
While it listens the registered shortcut is let go so it can be recorded
again. A shortcut the system refuses (another app holds it) is saved but
shows "In use by another app".

## The menus

"Quick Entry" is in the File menu, with the shortcut as it is set now
beside it (`QuickEntryKey`; none once removed), and in the status item's
menu above "Settings…", without it (that menu shows no shortcuts). Both
show the bar, never hide it. Built 2026-12-29, not yet run in the app.

Not built: remembering the last list picked, date parsing from the title, the web and iOS.
