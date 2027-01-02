# Events

**Status: built 2026-11-16 (core, wasm, CLI, FFI, web, iOS, macOS), decided
the same day.** An event is a dated item with the `event` flag set. The
flag says what the date means: the item happens then, instead of being
done by then. So when the day passes an event goes by, where a task goes
overdue. That is all the flag changes, with one consequence for order
(2026-11-17): within a day an all-day event leads and an untimed task
follows the timed rows (`calendar-plan.md` "Within a day"), since a day
something happens on frames the day and a task for the day fits around it.

Where a dated item shows is a separate rule and does not look at the
flag: Inbox holds only what has no list and no date (`inbox-plan.md`
"Membership"), so a dated item with no list, event or task, shows on the
calendar and not in Inbox, and is labelled "Calendar" wherever its list
is named. A dated item in a user list is a row there.

This replaces the reserved `events` list (built 2026-10-02, removed
2026-11-16). "From the `events` list" at the end records what changed.

Companion to `calendar-plan.md` (the `when` register, the agenda),
`inbox-plan.md` (the date rule), `data-model.md` (the register), `cli.md`.

## Decisions in one screen

| Question | Decision |
|---|---|
| What is an event? | **An item whose `event` register is `true` and which has a `when`.** Both, always: the flag without a date is inert. One predicate, `is_event` (`ItemView::event` carries the effective value to every client). |
| A task that spans days? | **There is none** (2026-11-25). A dated item whose span runs past one day is an event whatever its flag says: see "Multi-day is an event". |
| What does the flag change? | **What a passed `when` means** (it went by, not overdue). Nothing about where the item shows, and nothing about its status: an event's status controls are a task's, all six states (the collapse to Event / Done / Cancelled was removed 2026-12-15). |
| Where is the flag in the UI? | **A checkbox under the date**, shown once the item has one. Off by default; the calendar's Add ticks it. |
| Where do events show? | **Where any dated item does:** on the calendar, and as a row in their list when they have one. One with no list is not in Inbox, like every dated item. |
| Do events have a checkbox? | **Not on the calendar, open or done** (open 2026-11-17, done 2026-12-03): nothing asks for the tick, so the row leads with a dot in the box's place (an upright pill, a calendar's event bar, as tall as the row, since 2026-11-18 on the web, iOS and macOS), and a done event keeps it, on its day and after. **Cancelled, the row shows the crossed box, read-only** (2026-12-03, on whatever day; it was a live box from today on and a bare cross on a day gone by): it says what was called off and a click on it does nothing. The item surface and the row's menu mark an event done or cancelled and reopen it. The event's row in a user list keeps its box, where the tick is how a passed event is cleared. |
| What happens when the day passes? | **Nothing.** No write, no state change, no nag. It leaves the agenda. In a user list its row stays until it is ticked, moved or binned (see "Deferred"). |
| An event with no `when`? | **Cannot be seen as one.** `is_event` requires both, so there is no Unscheduled section. Something with no date yet is an ordinary item. |
| Why a separate register, not a marker inside `when`? | The `when` grammar stays 10 or 16 characters and a plain string sort, and independent edits merge: one device toggling Event while another changes the time keeps both. |

## Semantics

An event is an ordinary item. Every other register keeps its meaning.

- **Lifecycle is untouched**, in the doc and in the UI: an event's status
  reads and is picked like a task's.
- **`duration`, `place`, Starred are untouched.**
- **Overdue.** An Open task's past `when` is overdue; an event's is not
  judged (`calendar-plan.md` "Semantics"). `is_event` is what tells the
  two apart.
- **Deleting a list** treats its events as it treats every open item:
  binned.

### The flag and the date

`event` and `when` are independent registers, so the pair can be torn by
concurrent edits (one device clears the date while another ticks Event).
Two rules keep that harmless:

- **`is_event` needs both.** A flag with no date is no event.
- **Clearing the date clears the flag**, in the same commit
  (`set_item_when(None)`). So a date set later makes a task, not an event
  again. Only the concurrent case can leave a flag behind; the next date
  then makes an event, which the checkbox shows.

`set_item_event(true)` on an item with no `when` is refused (`Invalid`).

### Multi-day is an event (2026-11-25)

A task has one tick, so a task shown on several days is wrong on every
day but one: ticking "day two" ticks the whole thing. A dated item whose
span runs past one day is therefore an event, whatever its flag says.

- **Past one day** (`spans_days`) is read off `when` and `duration`:
  an all-day `when` covering two days or more (`duration > 1440`), or a
  timed one lasting 24 hours or more (`duration >= 1440`). A timed span
  under 24 hours that crosses midnight (23:00 to 01:00) is one sitting
  and stays what its flag says; it is the same line the agenda draws for
  its "Day 2" labels. The two registers store no other distinction
  between "multi-day" and "runs past midnight".
- **Derived, not written.** `is_event` is dated and (flagged or
  `spans_days`). Nothing writes the flag when an end date is set, so no
  concurrent edit of `event`, `when` and `duration` can leave a
  multi-day task behind, and import, the CLI and old docs need no
  repair.
- **Shortening the span** to one day makes the item what its flag says:
  a task again unless Event was ticked by hand.
- **`set_item_event(false)`** on such an item clears the flag and
  changes nothing a view shows. It is not refused: a client restoring a
  saved state writes the flag and the length in either order.
- **`ItemEventChanged`** follows the `ItemDurationChanged` (or the
  `ItemWhenChanged`, for a change of shape at exactly a day) that
  flipped the effective value, local or remote.
- **Clients** show the Event switch on and disabled while the span is
  past one day (the web's dropdown holds on Event with Reminder
  disabled, `spansDays` in `format.tsx`, with a hint of its own, and
  so do the Mac's and iOS's;
  the Kit's `WhenSpan.spansDays` for the macOS item panel and the iOS
  date editor; the new-item buffers mirror the rule).

### Repeating events (2027-01-01, first pass)

An event can repeat: every day, every weekday (Monday to Friday), every
week on its weekday, or every month on its date. Core and web are built;
the web is unit-tested and not browser-checked. macOS the same day, over
an engine whose agenda and reminders lay the series out (so iOS shows it
too); the iOS control the same day, compiled and not yet run on a phone.

- **Register `repeat`** on the item map: the body of an iCalendar
  `RRULE` in one exact spelling (`Repeat` in `core/src/repeat.rs`). Four
  are the basic rules, offered by name: `FREQ=DAILY`,
  `FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR`, `FREQ=WEEKLY`, `FREQ=MONTHLY`. A
  string in `RRULE` form so that widening what is accepted migrates
  nothing ("Custom rules" did). A rule a build does not know reads as no repeat
  and stays in the register.
- **Events only.** `ItemView::repeat` is the effective value: a rule
  beside something that is not an event is inert, and
  `set_item_repeat` there is refused (`Invalid`). Making the item a task
  or clearing its date deletes the rule in the same commit. Repeating
  tasks stay unsolved (one tick, many days).
- **One item, nothing written per occurrence.** `when` is the first
  occurrence's, and the weekday or date is read off it, so moving the
  event moves the rule's day. Clients work out the rest: the agenda in
  `js/web/src/repeat.ts`, the week grid in `@primavera-ui/cal`
  (`recurrence`); a test holds the two to the same days. The engine, for
  the Apple apps and the CLI's agenda, in `crates/api/src/repeat.rs`, with the
  web's test cases. A month without
  the date is skipped (the 31st, in April). A weekday event dated on a
  weekend first falls on the Monday.
- **The whole series, always.** There are no exceptions yet: editing,
  closing, binning or dragging one occurrence does it to all of them. A
  drag moves the series by as much as the occurrence moved; a weekday
  event only takes a new time from one. Pasted on the week grid, a copied
  occurrence is a single event.
- **No end**, unless a custom rule gives one. The agenda lays a series out as far as it is scrolled
  (two weeks at first, two months at a time with empty days hidden), the
  mini calendar underlines two years ahead. A list row's date is the next
  occurrence's (`Item.next_when` in the engine's rows). The engine's
  agenda does not grow with the scroll: it lays a series out a year ahead
  (`REPEAT_DAYS_AHEAD`), or to its next occurrence when that is later,
  so with empty days shown the Apple calendars have a year of them once
  anything repeats.
- **Event** `ItemRepeatChanged { id, repeat }` when the effective value
  changes; `ItemAdded`, export, duplicate, the item clipboard, cross-doc
  moves and the fingerprint carry it.
- **Engine.** `Engine.set_repeat` (`monoplan_api::items::set_repeat`,
  `RepeatRule`). An agenda row of a repeating event has its occurrence's
  `when`, and `repeats`; a drop sends that `when` as `ItemWhen.from` and
  `set_when_many` moves the series by as much. `Engine.reminders` gives a
  repeating event once, at its next occurrence.
- **UI.** A menu row under the Event control, there only while the item is
  an event: the web's `RepeatField.tsx`, `RepeatField` in the macOS item
  panel, and `RepeatField` on the iOS date page (`RepeatField.swift` in
  each app), whose item page says the rule after "Event".

#### Custom rules (2027-01-01, web, macOS and iOS)

The repeat menu's last row, "Custom…", opens a popover
(`RepeatCustom.tsx`) for every other rule. Core, engine and web; the web
is unit-tested and not browser-checked. macOS the same day, unit-tested
and not yet run in the app: the same editor on the item panel's repeat row
(`RepeatField.swift`, `RepeatCustom.swift`, over the Kit's `RepeatParts`),
and every rule named in the web's words there and on Calendar rows. iOS
the same day, compiled and not yet run on a phone: the editor is a sheet
over the date page (`RepeatCustom.swift`), its tick writing the whole rule
and its cross, or a drag down, nothing; "Every" is two wheels, and the
last day and the number of times show only under the end that is picked.
The words are the Kit's `RepeatWords` in both Apple apps.

- **The rules.** Every 1 to 99 days, weeks, months or years, with:
  weekly, any set of weekdays (`BYDAY=MO,FR`); monthly, the date or the
  first to fourth or last of a weekday (`BYDAY=2TU`, `-1FR`); yearly, the
  same in a month (`BYMONTH=11;BYDAY=4TH`); and an optional end, a last
  day (`UNTIL=20270630`) or a number of times (`COUNT=10`, 1 to 999),
  never both. Parts in the order `FREQ`, `INTERVAL`, `BYMONTH`, `BYDAY`,
  `UNTIL` or `COUNT`, an interval of 1 left out; another spelling is an
  unknown rule.
- **What the rule does not name follows `when`.** The popover leaves out
  a lone weekday that is the event's own, so the rule moves with the
  date. A rule that names weekdays keeps them, as the weekday rule does:
  the event begins on the first such day from `when` on, and dropping an
  occurrence on another day only gives a new time.
- **Steps count from `when`**: its week (from Monday, on every device),
  month or year is the first.
- **`UNTIL`** is a local day, the last an occurrence may start on. It
  stays put when the series moves. The first occurrence always happens,
  so an event dated past its own end is on that one day, never on none.
  Once ended, a list row shows the last occurrence, and there are no more
  reminders.
- **`COUNT`** is of occurrences that happen, from the first on: skipped
  months are not counted, ones gone by are. It is always read from the
  current `when` and rule, so moving the series or changing its rule
  keeps the number and moves the last day.
- **The popover edits a draft.** Done writes the rule in one undo step;
  Cancel, Escape and a click away write nothing.
- **The end date** is a typed date input beside "Ends on", as the item's
  own date is, its calendar in a popover over this one. It is there with
  no end set too: picking a date sets the end, Enter on emptied text goes
  back to no end. "Ends after … times" is a third end below it, the same
  way: typing a number picks it. On macOS the date is a box that opens
  the item date's editor (text, offers, month), and "Continues
  indefinitely" is the one way back to no end.
- **A build from before this** (or from before `COUNT`, for a rule with
  one) reads a custom rule as no repeat (the
  event is on its `when` alone) and keeps it.

Not built: a CLI command to set one (its `agenda` shows them);
exceptions. An event fixed to a
zone repeats at the first occurrence's time on this device, so it can be
an hour out once the two zones' clocks change apart.

## Core

- Register `event` (bool) on the item map. Absent ≡ false; clearing
  deletes the key.
- `Doc::set_item_event(item_id, bool)`: one commit, no-op when unchanged.
- `ItemView::event` (effective), `is_event()`.
- `AppEvent::ItemEventChanged { id, event }` when the effective value
  flips: a flag write, a `when` coming or going beside a set flag, or a
  `duration` taking the span past one day or back (local, remote or
  undo). `ItemAdded` carries `event`. No projection
  depends on the flag.
- **Export / import.** `event: true` on the item, skipped when false.
  Cross-doc moves carry it. `duplicate_item` copies it.
- **Fingerprint** hashes the effective value.

## Clients

- **Web.** An Event / Reminder dropdown sits under the time row
  in the task dialog's date section (`WhenField`; on trial 2027-01-01 in
  place of the Event switch, not browser-checked; macOS the same day). "Reminder"
  is the flag off: a task, and no notification by itself. An item made on the calendar (a
  day's Add, a span drafted on the week grid) is an event, on every
  client (`calendar-plan.md` "Capture").
- **iOS.** The same Event / Reminder menu under the date's boxes on the
  item's date page (`DateKindField`, 2027-01-01, not yet run on a phone; a
  toggle from 2026-12-07; the item page's date box says "Event").
- **macOS.** The web's Event / Reminder dropdown under the times in the
  item panel (`DateKindField`, 2027-01-01, not yet run in the app).
- **CLI.** `item set <id> --event` / `--task` (`--when` in the same call
  counts as the date). Rows carry `event: true` in `--json` when set.

## From the `events` list (2026-10-02 to 2026-11-16)

Events used to be items located in a reserved list `events`, rendered as
"Calendar": moving an item in or out was the conversion, and an undated
event sat in an Unscheduled section of the agenda. It went because:

- The "Calendar" list as a move destination beside the Calendar lens was
  confusing.
- Its job was to keep events out of Inbox and the lists. Inbox now leaves
  dated items out by rule, which covers the first; the second was given
  up (an event can now be filed in a list and is a row there).
- An event could not belong to a list, so it could not belong to a
  shared workspace's list either.

Removed with it: `LIST_EVENTS` / `EVENTS_NAME`, the `events` literal as a
list id in every API, the Calendar entry in the move palette and list
pickers, the Unscheduled group (web, CLI, `agenda --json`), `nav.events`
and `upcoming.unscheduled`.

**There is no read path for old docs.** An item still located in `events`
is an orphan: it projects into Inbox like any item whose list is gone
(hidden there while it has a date) and is not an event. Accounts from
before the change are re-created from an export taken with a build that
still had the read path (2026-11-16, commit "No more 'calendar' psuedo
list"), which writes those items as `event: true`.

A first cut the same day (that commit) hid events from every list's Open
projection instead of hiding dated items from Inbox. It was replaced: the
rule needed the core to take rows out of ordered lists, and "Inbox is what
has no list and no date" is the simpler thing to explain.

## Deferred

- **Recurrence.** Basic rules built 2027-01-01 ("Repeating events");
  custom rules and an end date the same day ("Custom rules"); exceptions
  are next.
- **Past days.** Built everywhere: the CLI (`agenda --past N`) and the
  iOS Calendar page (a year back, above Today) show past events since
  2026-11-16 (`spec/cli.md` §Items), the Mac window's Calendar and the
  web agenda since 2026-11-17. The apps open on Today's header
  (Overdue's when something is overdue, on the Mac and the web). Each
  has a "Today" button that comes back to it.
- **A passed event in a user list** stays an open row there. Muting it,
  or folding passed events away, is a view decision not made yet.
- **macOS toggle**, with date editing in the Mac window.
- **`AgendaGroup.day`** is still optional in the typed API; `None` was
  the Unscheduled group and is no longer produced.

## Testing

- Core unit tests (`core/src/doc.rs`, "the `event` register"): flag on and
  off with exact events, the date requirement, clear together, the
  concurrent tear, close and reopen, export / import.
- `dayGroups.test.ts`, `events.test.ts` (web): placement, the badge, the
  flag leaving the state alone.
- CLI: `agenda` unit tests; `sync_smoke` syncs an event across two
  devices.
