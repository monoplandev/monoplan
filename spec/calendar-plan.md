# Calendar: plan

**Status: built 2026-09-09 (Phase 0 core / wasm / CLI and Phase 1 web).
Decided 2026-09-09, trimmed the same day.** Adds
a second date to items, `when`, alongside the existing `deadline`, and grows
the Upcoming view into a day-granular agenda over both dates. The first cut
is the basics only: the field, the agenda, and a When control with an
optional time. No month grid, no recurrence rules, no
time zones, no export, each with its extension point reserved so it lands
later without a migration.

**Deadlines removed (2026-11-24).** The `deadline` register is gone from
every surface: core, wasm, FFI, CLI (`item set --deadline`, the `!` tag),
web, iOS and macOS. `when` is the one date. With it went everything that
existed to reconcile two dates: deadline rows on the agenda, the
due-today warning tone, `placed_by` on agenda rows, the deadline-only
drop rule. Overdue is now only an Open task whose `when` is over. A
`deadline` key written by an older build stays in the doc, ignored; an
export no longer carries it and an import drops it. The decision rows
and history below that mention the deadline are kept as the record of
what was built then; the rules in "Semantics" and "Agenda" are current.

Companion to `data-model.md` (fields, mutations), `board.md` (lens model),
`urls.md` (view tokens), `cli.md` (verbs). Amend those in place as each phase
lands; this file is the design record.

## Decisions in one screen

| Question | Decision |
|---|---|
| Why a second field? | `deadline` means "owed by": past it the item is overdue and red. A planned or scheduled day means "happens on" or "act on": past it the item is not owed, it is simply over. Using `deadline` for the second meaning makes every past event scream overdue. The distinction is what happens after the date, so it needs its own field. |
| Replace `deadline`, or flag it? | **Neither. Add `when` beside it.** Both can coexist on one item ("do it Saturday, due Oct 31"), which a single date plus a kind flag can't express. Additive, so six months of real data needs no migration. Same names as Things, which is the model people already know. **Reversed 2026-11-24: the deadline was removed, `when` is the one date.** |
| Date and time: one register or two? | **One register, `when`, shape-discriminated.** `YYYY-MM-DD` is all-day, `YYYY-MM-DDTHH:MM` is timed. Same rule as iCalendar `VALUE=DATE` vs `DATE-TIME`. One register can't tear under concurrent edit (date moved on one device, time set on another), sorts by plain string compare, and clears with one delete. An explicit flag is redundant with the shape and a third thing to keep consistent. |
| Time zone? | **Floating by default.** A `when` is a wall-clock intent, the devices travel together, and floating keeps sorting a string compare. The grammar reserves an RFC 9557 bracketed IANA suffix (`...T14:00[Europe/London]`) for fixed-instant values. Fixed values were built 2026-11-23 ("Fixed instants" under the deferred list): a zone is attached only when the user picks one, floating stays the default, and a fixed item shows in the device's local time. Note this is the task-manager default, not the calendar default: Apple and Google pin timed events to a zone. |
| Recurrence? | **Events only, basic rules, since 2027-01-01** (`events-plan.md` "Repeating events"). The record for the first cut: **Not in the first cut.** No `repeat` field, no hint of one in the doc. Repeat-on-done (clone with the date advanced when ticked Done) is the likely first form; RRULE-style schedules are a calendar app's job. |
| Does the clock ever write? | **Never.** A past `when` stays where it was set, on its day in the past. Nothing promotes an item to Live, adds it to Focus, or moves it because a day arrived: every device would race to do it. |
| What does a past `when` mean? | **On an event, it went by; on a task, it is overdue** (decided 2026-11-13, narrowing 2026-09-30, which let every past `when` go by). `when` is fixed and does not roll over: it is never rewritten and never reinterpreted as "today". An event's `when` from a previous day is in the past, and the agenda, which renders no past days, does not select it. An Open task's is still to do: it was planned and not done, so it sits in Overdue until it is ticked, re-planned or cleared. The 2026-09-30 rule predates the `events` list (2026-10-02): once things that merely happen had a home of their own, a dated item outside it is work, and work that silently left the agenda when its day passed was lost. |
| Calendar surface | **One lens: Upcoming becomes the agenda** (day sections, both dates). Day granularity only: no hour grid, no overlap. Items carry an optional `duration` (added 2026-09-16, see "Field: `duration`"), which the agenda reads for multi-day all-day spans and the end-time display but never lays out on an hour axis. A month grid is deferred; drag-to-reschedule on the agenda was built 2026-11-22 ("Agenda"). |
| Time input | **Typed time picker** (`TimePicker.tsx`): a text input with a suggestion list, 12 or 24-hour cycle from the existing time-format preference. Empty means all-day. See "Task surface and rows". |
| Export / CalDAV | **Deferred.** Mapping is recorded below. A subscribable feed needs a server that can read items, which the E2EE server cannot; a non-E2EE CalDAV carve-out is a separate conversation. |
| Schema | **Additive within v4.** No break, no import step. |

## Semantics

| | before the day | on the day | after the day, still Open |
|---|---|---|---|
| `when` on a task | upcoming | Today, neutral tone | Overdue section, overdue tone |
| `when` on an event | upcoming | Today, neutral tone | in the past: not on the agenda, never red |

An overdue task sits in an Overdue section above Today (decided
2026-09-16 for deadlines, replacing the earlier fold into Today): what is
owed is visible at a glance and Today reads as today's plan. The section
exists only while something is overdue.

**A task's past `when` is overdue** (decided 2026-11-13). An Open item
that is not an event (`events-plan.md`) whose `when` is over (its whole span ended
before today) joins the Overdue section, overdue tone.
Nothing is written: the `when` keeps its value, and the row leaves Overdue
when the task is ticked, cancelled, re-planned, or has its `when` cleared.
Marking the item an event takes it out too, since an event goes by.

**An event's past `when` is not judged and not surfaced** (decided
2026-09-30 for every item, replacing an earlier rule that listed it under
Overdue for the user to decide; narrowed to events 2026-11-13). It went by
and lives on its day in the past: it does not roll over into Today, is not
rewritten by the clock, and places nothing on the agenda, which renders no
past days. Past days become visible when a calendar view that can
reach them is built, or when the agenda learns to scroll backwards: the
CLI and iOS agenda did on 2026-11-16 (`agenda --past N`, `spec/cli.md`
§Items), where a past event sits on its day, neutral, above Today. The
web agenda did on 2026-11-17 (`groupByDay`'s `floor`, a year back): the
same past days above Overdue and Today, the view opening scrolled to
Overdue's header, or Today's when nothing is overdue. The web keeps its
own two differences there: a cancelled item stays on its day as a done
one does, and a multi-day `when` is on every past day it covered.

Done and binned items keep their `when` untouched. The field is never
cleared by a transition. Restore brings the date back with the item.

**A closed task is off the calendar** (decided 2026-11-18 as "on the
day it was closed", narrowed 2026-11-22; web, the engine's agenda and so
the CLI and the Apple calendars). A done or cancelled task, timed or
not, leaves the calendar, closed today or not (see
"Completed today" under "Agenda"); past days hold events only (the
Done view is the record of what was finished). A done row on the day it was planned for
could not say whether it was done then or some other day, and a tick at
a clock time claimed something that may never have happened. Showing
them on every past day was built first and dropped the same day: it
repeated the Done view and filled the past with days that held nothing
else. What was planned and got done, on which day, is no longer
readable off the calendar. An event keeps the rule below: it
happened on its `when` whatever was ticked.

**`when` survives Done** (decided 2026-09-16). A ticked event still
happened on its day, so it stays on the calendar in the same slot: muted,
nothing reordered (the tick it showed went 2026-12-03: the row keeps the event pill). Overdue is Open-only. **Cancelled follows Done** (decided
2026-10-14, reversing 2026-09-25): a cancelled item keeps its `when` slot,
muted with the cross, so the day records what was called off as well as
what happened. The earlier rule dropped it from
the calendar entirely, and a cancelled event vanishing from its day read as
a missing record rather than a tidy one. The fields themselves stay on the
item (reopening brings the slot back). A checkless
"event" item kind was considered
and rejected: it would be a second item kind touching the board, Focus,
Overdue, repeat-on-done and the CLI, and would still need a close action
because the clock never writes. Ticking is that action.

**Events are a flag beside `when`, not a kind** (decided and built
2026-11-16, `events-plan.md`; from 2026-10-02 until then they were items
of a reserved `events` list). The rejection of a kind stands: the flag
says what the date means and changes one thing, what a past `when` means
(it went by). Where a dated item shows is Inbox's rule, not the flag's:
one with no list is here and not in Inbox (`inbox-plan.md`).
Its calendar row has no checkbox while it is open (2026-11-17, web, iOS,
macOS): a dot holds the box's place (an upright pill, a calendar's event bar, since
2026-11-18 on the web, iOS and macOS, as tall as the row; blue on the web
and macOS while the event is selected, on every day's row of a span, 2026-11-25;
iOS has no selection on the Calendar). A done event keeps the pill and
a cancelled one shows the crossed box, read-only (2026-12-03; the item
surface and the row's menu close and reopen it, `events-plan.md`). The close-action
objection lapsed on 2026-09-30 when a past `when` stopped needing a
decision.


## Field: `when`

Item register, string, optional. Add to the `Item` table in `data-model.md`:

```
When      = Date | DateTime
Date      = YYYY "-" MM "-" DD                  ; 10 chars, floating calendar date
DateTime  = Date "T" HH ":" MM                  ; 16 chars, floating wall-clock
; fixed to a zone (2026-11-23, see "Fixed instants"); `When` above is
; also what every view reads, a Fixed value being shown as device wall time:
Fixed     = DateTime "[" IanaZone "]"           ; RFC 9557, e.g. 2026-07-13T14:00[Australia/Melbourne]
```

- Absent ≡ unset. Clearing deletes the key.
- Validation: `Date` uses the existing calendar-date check (month range,
  day-in-month, leap years). `DateTime` adds `HH` in `00..=23` and `MM` in
  `00..=59`. Seconds are never stored. A `Fixed` value's zone is checked
  by shape, and against the tzdb when it is written. Anything else is
  rejected with `Invalid`. Input is trimmed before validation, as
  `parse_date` does; the stored value is the normalised form.
- **All-day** ≡ 10-character value. There is no default time. On the day,
  an all-day `when` is owed all day. Where it sorts depends on what it
  is: an all-day event leads the day, an untimed task follows the timed
  rows (see "Within a day" under "Agenda").
- **End time** is not stored; see "Field: `duration`" below.
- **Sort key** inside a band is the raw string: `2026-07-13T09:00` <
  `2026-07-13T14:00`. Until 2026-11-17 it was the whole within-day order
  (`2026-07-13` < `2026-07-13T09:00`, so untimed rows led their day); the
  bands of "Within a day" now come first.
- **Day key** is the first ten characters. Every bucketing runs on it.
- **Floating**: a `when` renders as the same wall-clock value on every device
  regardless of zone. Never construct a `Date` from the string with
  `new Date(stamp)` (UTC parse shifts the day in negative-offset zones); split
  the parts and build local, as `parseLocalDateParts` does. Time formatting
  respects the existing time-format preference (`format.tsx`).
- **Zone suffix** (built 2026-11-23, "Fixed instants"): a strict
  superset of the floating grammar, so old data needed no migration and
  an absent suffix continues to mean floating. An
  IANA name rather than an offset, because an offset pinned today is wrong for
  a future date after the next DST change. Old clients treat an unparseable
  value as absent, matching the `DefaultView` rule in `board.md`.

## Field: `duration` (added 2026-09-16)

Item register, integer minutes, optional. `1..=525600` (one year of days).

- **Why a length and not an end.** The tearing argument that put date and
  time in one register applies again. If device A moves the start while
  device B sets an absolute end, the item can end before it starts and
  something has to repair it. A duration is invariant under moving the
  start, so concurrent edits merge into a sensible item with no repair rule.
  It is also what every calendar preserves when a start is dragged, and
  overnight spans need no disambiguation: 23:00 for 120 minutes ends at
  01:00 next day. iCalendar allows `DURATION` in place of `DTEND`, so the
  export mapping is unchanged.
- **Ceiling (raised 2026-11-02).** `MAX_DURATION_MINUTES` is one year of
  days (`365 × 1440`). It is a typo guard against a stray digit in the
  CLI's `--duration 3d` form, not a model limit: mainstream calendars
  put no bound on a single event's span, and iCalendar's `DURATION` has
  none. The original week was chosen on 2026-09-16 when the register was
  a timed length only; when all-day spans began reading it as days
  (2026-10-07) the week quietly became a seven-day cap on trips and
  conferences, which is what the raise undoes. Recurrence is a separate
  question (`events-plan.md` "Deferred"): a span is one continuous thing,
  a repeat is many short ones, and the two compose rather than substitute.
- **Read against the shape of `when`.** The core never cross-checks the
  two registers (a check would reintroduce invalid states under
  concurrent edit). Beside a timed `when` the length is minutes from the
  start. Beside an all-day `when` it counts whole days (added
  2026-10-07, see "Multi-day all-day spans" below); beside an absent one
  views ignore it. Clearing `when` deletes `duration` in the same commit;
  timed → all-day keeps it so re-adding a time restores the end. The
  one reading the core does make of the pair (2026-11-25): a span past
  one day makes the item an event, derived on read and never written
  (`events-plan.md` "Multi-day is an event").
- **A start implies an end (added 2026-09-22).** `set_item_when` with a
  timed value on an item that has no duration writes the default of 60
  minutes (`DEFAULT_DURATION_MINUTES`) in the same commit and reports it
  with `ItemDurationChanged`. An existing length is never touched, so
  moving the start keeps the end moving with it. This is a default at
  write time, not a check: the registers stay independent under
  concurrent edit. Import writes the register directly and does not
  default. The task dialog's new-item buffer mirrors the rule so the end
  field appears as soon as a start time is typed.
- **Agenda placement** (changed 2026-10-29): a span is placed on every
  day it covers, from today onward, so an overnight span is on both its
  days and a three-day one on three (see "Agenda", Placement). Before
  that it sat on its start day only.
- **Multi-day all-day spans (added 2026-10-07).** A Tuesday-to-Thursday
  conference is an all-day `when` of Tuesday with a `duration` of three
  days in minutes (`3 × 1440`): the span covers `ceil(duration / 1440)`
  days, so its last day is that many minus one past the start, as
  iCalendar's `DURATION:P3D` beside an all-day `DTSTART` does. A length
  under a day beside an all-day `when` (left behind when a timed value's
  time is stripped) is a single day; so is no length at all, which is
  what a single-day item stores (picking the start day as the end drops
  the register). The register is the same one, so no core change: only
  the reading differs by the shape of `when`. Crossing shapes in the UI: timed → all-day
  reads the minutes as days by the rule above (Tue 09:00 → Thu 10:00 is
  `2 × 1440 + 60`, which rounds up to three days, Tue–Thu); all-day →
  timed reshapes a whole-day span of two or more days to end on the same
  last day with the default one-hour slot (`3 × 1440` → `2 × 1440 + 60`),
  since taken as minutes it would end a day late.
- **UI shows an end time, stores a length.** The task dialog's time row is
  start and end, the arrow glyph inset in the end field. The end field
  reads start + duration and renders only once a start time exists, and
  then always has a value via the default above. Neither time field has a
  clear control of its own; one ✕ after the end field strips the time
  (back to all-day), and the date input's ✕ removes the whole value.
  Committing an end writes the difference in minutes; an end at or before
  the start on the clock means the next day. Moving the start leaves the
  end shifting along with it.
- **End date (added 2026-10-07).** Under the end time, beside the date
  input, an end-date input reads the day the span ends on (start day +
  the days the length runs past it, by the all-day or timed reading
  above) and opens a plain calendar: no quick actions, no Remove, since
  the end is never absent, only implied. It shows whenever a date is set;
  while the end is the start day itself it reads dim, like a placeholder.
  Beside a timed start, picking a day keeps the end's clock time and
  writes the length up to it; days the register cannot hold are dimmed
  and inert (before the start day, the start day while the end is not
  past the start on the clock, and anything past the one-year ceiling).
  Once the end is on a later day, retyping the end time keeps that day
  rather than snapping back to the start day's next-day rule. Beside an
  all-day date, picking a day writes whole days (the start day drops the
  length); days before the start and past the seventh are inert.
- **Mutation** `set_item_duration(item_id, Option<u32>)`, event
  `ItemDurationChanged { id, duration }`, `ItemAdded.duration`, export
  `duration` (skipped when unset), wasm `setItemDuration`, CLI
  `monoplan item set <id> --duration <minutes | 1h30m | 3d | ->` and a `+<len>` suffix on
  the `@when` tag.

## Mutation and events

- `set_item_when(item_id, when: Option<&str>)`: `Some(value)` validates per
  the grammar and writes the `when` register with the normalised value;
  `None` deletes the key. One commit. Rejects malformed values with
  `Invalid`. Plus the `duration` coupling
  above (default on a timed set, clear on a clear).
- `AppEvent::ItemWhenChanged { id, when: Option<String> }`, the raw value
  after the write. `ItemAdded` gains a `when` field. The wasm event dispatch
  gains `itemWhenChanged` and `itemAdded.when`.
- Export dump (`ItemDump`) gains `when`, skipped when unset so existing dumps
  stay byte-identical. Import accepts it and validates.
- wasm: `setItemWhen(itemId, when?: string)` on both replica surfaces.
- Search (`spec/search.md`) does not tokenise the date. A date query
  belongs to the calendar lens, not the palette.
- Focus (`spec/focus.md`) is untouched. A `when` is not a deferred Focus
  entry; on its day the item surfaces in Today and the user pulls it into
  Focus from there. Focus stays curated.

## Agenda (Upcoming, generalised)

Upcoming keeps its `upcoming` token and shape; its nav entry reads
"Calendar" (renamed 2026-09-16; `calendar` stays reserved as a URL token
for the month grid). `groupByDeadline` became `groupByDay` over the
`when` (and, until 2026-11-24, the deadline):

- **Rows** are Open items with a `when` of today or later, plus closed (Done or Cancelled) items with a `when` of today
  or later (see "`when` survives Done" above). A `when` before today places
  nothing on a closed item or an event, unless its span (below) still
  reaches today; on an Open task it places the row in Overdue.
  Binned items never appear.
- **Closed rows** place by `when` only, on that day, neutral tone, in the
  same within-day order as everything else, so ticking never moves a row.
  A done item whose `when` is past is not in
  Overdue (Open-only) or on any day from today on: it is on its day in
  the past, above Today, on every client that reads past days (the web
  since 2026-11-17). A closed task leaves the calendar instead (see
  "Completed today" below).
- **Overdue** (web; iOS and macOS since 2026-11-17): an Open task (not
  an event) whose `when` span ended before today goes to an Overdue
  section above Today (built 2026-11-13, `isSlippedTask` in
  `dayGroups.ts`). Oldest first by the raw `when`, then `created_at`.
 Rendered only when non-empty. The CLI `agenda` still folds
  these into Today, leading it in the overdue tone, and so do the
  macOS tray and the iOS widget (`Engine.agenda`). The native Calendars
  read `Engine.calendar` (`monoplan_api::agenda::calendar`, since 2026-11-25),
  which has Overdue as its own group (`AgendaGroup.overdue`) right
  above Today; they open on the section's header and bring the "Today"
  button back to it when it is there, since the days gone by sit above
  it.
- **Placement** of every other row: the `when` places the item on its
  day, ignoring one whose span is over.
- **Spans** (web, built 2026-10-29): a `when` with a `duration` covers
  `whenSpan` days (`dayGroups.ts`: whole days beside an all-day start,
  the clock end beside a timed one, so 23:00 + 2h is two days; the end
  is exclusive, so a span ending at 00:00 exactly stops on the day
  before, here and in the CLI's `when_end_day`, changed 2026-11-18). A row
  placed by such a `when` is repeated on every day of the span from
  today onward, each copy stamped with its position (`DayRow.span`),
  shown as "Day 2" on the sub line under the title, beside the workspace
  and place, on every day including the first; the total is not shown, and a timed
  span shorter than 24 hours (an evening that runs past midnight) carries
  no day label at all.
  The time lane reads what the day holds of the span (on an event; a
  task's lane is empty wherever "All day" would stand, since 2026-11-17:
  a task with no time is for the day, it does not fill it): "All day" on every
  day of an all-day span; for a timed one the start clock on the first
  day, "All day" on the days it runs through, and the end clock on the
  last ("until 03:00", since 2026-11-13). A span already under
  way starts on Today with its count intact. A row sent to Overdue is one row. The
  same id therefore appears down a span's days; the view's flat item list keeps each id once,
  at its first row. The selection is in one day (since 2026-11-23, see
  below), so a selected item lights only its row on that day. Plain
  ↑ / ↓ step row by row (since 2026-11-17), so each of an item's rows is
  a stop. The CLI `agenda`, the macOS tray's days ahead and the iOS
  widget still place on the start day only. The Mac and iOS Calendars
  spread spans as the web does (2026-11-25, compiled, not yet run in
  either app): `Engine.calendar` places through `build_agenda_spread`
  (`AgendaQuery.spread`), each row with its `AgendaEntry.span`
  (day, total), and works out in Rust what each row means on its day
  (`AgendaEntry.day`, `past`, `shows_check`, `span_label` for "Day 2",
  `lane` for the time lane: `Empty`, `AllDay`, `Start`, `Until`,
  `Planned` for an overdue row's planned day), the apps only putting
  words to it; a selected item lands on its first row, and the Mac's
  later rows of a span pick up no drag.
- **Tone** is per row: overdue (a task's `when` over), otherwise
  neutral. (A today-warning tone came from a deadline due today and went
  with it, 2026-11-24.)
- **Within a day**, three bands (changed 2026-11-17; `day_band` in
  `crates/api/src/agenda_rules.rs`, `dayBand` in `dayGroups.ts`):
  1. **All-day events**: a row placed by a 10-character `when` on an
     item with the event flag. A birthday or a conference is the day's
     backdrop, so it leads, as on every calendar.
  2. **Timed rows**: placed by a 16-character `when`, tasks and events
     alike, in clock order. The day's fixed points.
  3. **Untimed tasks**: a row placed by a 10-character `when` on a
     task. For the day at no particular time, so they come after what
     has one. The one band a user will order by hand
     (`spec/day-order-plan.md`, not built).

  Inside a band, the raw `when`, then
  `created_at`. A timed span's later days stay in the timed band and
  lead it (their raw string is an earlier day's). The band is the row's
  own (shape of `when`, event flag), never the lifecycle,
  so ticking still does not move a row. Why: a surface that cuts from
  the bottom (the widgets, the tray) keeps the timed rows, and as the
  day's timed events go by the untimed tasks are what is left. Overdue
  (and the CLI's overdue fold in Today) has no bands: it is by date.
  Every surface shares the one order: the web sorts in `groupByDay`, the
  CLI, tray, widgets and the Apple apps read `build_agenda_from`.
- **Badges**: the date is carried by the day header and not repeated,
  except in Overdue, where a task shows its planned day in the time lane
  ("7 Sept") in place of the clock or "All day". Timed rows show the
  time as a leading label. A timed row that starts and stops on the one
  day shows its end clock on the lane's second line, straight under the
  start (muted, the start in the body ink; since 2026-12-09, the web
  not browser-checked; on iOS, where it takes the place of the row's
  length, and the Mac the same day through `AgendaLane::Start { end }`,
  compiled and not yet run in either app); a
  span over several days does not (its last day reads "until 03:00").
  "in 2h 15m" on a row later today leads the sub line under the title
  (web; it sat under the time until then).
- Today is always present (after Overdue, when that exists), empty if
  nothing is due, so the surface anchors on the current day.
- **Nav badge** (web, built): the Upcoming entry carries a count of Open
  items owed or on today: a task `when` that is over (overdue tone), or a
  `when` on today, a span covering today included. Its tone is overdue
  red when anything counted is overdue, otherwise the ordinary faint count; hidden at zero and not gated
  by the list-counts preference. Future days and done rows do not count, and neither
  does an event's past `when`: it has gone by (`attentionBadge` in
  `dayGroups.ts`). The Mac sidebar's and iOS Home's Calendar row carry
  the same count, plain, no tone (built 2026-11-23: `monoplan_api::agenda_rules::
  attention_count`, `monoplan_api::agenda::attention_count`, `Engine.calendar_count`,
  over the workspaces the Calendar shows).
- Not a `Dnd` listbox (day sections, rows of two heights), but a
  listbox in the list view's sense (web, built 2026-10-14): it runs the
  Workspace's `DndSelection` and answers the same keys through the shared
  `applySelectionKeyAction`. Since 2026-11-23 a selection is contained in
  one day: the selection's order is that day's rows, so shift / ⌘ ranges
  and shift ↑ / ↓ stop at the day's edge, and a click (shift and ⌘
  included) or plain ↑ / ↓ landing on another day starts a fresh
  selection there. An item selected by id from outside (a new item, a
  survivor after ⌫) is selected on its first day from Overdue on; an edit
  that moves every selected item off the day follows them to their new
  day, and a drop follows them to the drop day. Click selects and the side pane
  follows; Enter / double-click opens; `x`, `f`, `m`, ⌫, ⌘C, ⌘D act on the
  selection as on a list. ⌘A selects every row of the selection's day
  (since 2026-11-23; nothing with no selection, the agenda reaching a
  year back). ⌘↑ / ⌘↓ (reorder) do nothing here.
  **macOS** the same since 2026-12-28 (`AgendaTable.swift` on the dnd
  package's `DndSelection`, the table's own selection only drawing it;
  tested in a never-shown window, not yet run in the app): one day's
  rows, ⇧ / ⌘ click, ⇧↑ / ⇧↓, ⇧⌘↑ / ⇧⌘↓, ⌥↑ / ⌥↓ (the day's first and
  last), ⌘A; M, S, ⌫, ⌘C and the menu on a selected row act on them all,
  and the panel says how many. With nothing selected ↓ enters at Overdue
  / Today.
- **Drag to reschedule** (web, built 2026-11-22, mouse only): a press on
  a row that moves a few px picks up the selection (the row selected
  first if it is not) under the list view's overlay stack; the day
  section under the pointer is the target, tinted and outlined in
  `accent` (the outline 2026-12-24, as a nav row under an item drag
  has; not browser-checked; the Mac and iOS the same day, compiled and
  not yet run), and the edges autoscroll. The drop writes `dropOnDay` (`dayGroups.ts`) for each
  carried item in one action batch, so one undo step; the rules are
  "Reschedule" under "Deferred" below. Escape cancels. Not built: touch on the web, ⌘↑ / ⌘↓ nudging by a day, the month grid.
  **iOS** (built 2026-12-24, compiled and not yet run on a phone): a
  hold lifts a row and the day under the finger takes it
  (`ios-dnd-plan.md` "The Calendar"), by the same `AgendaDrop`.
  **macOS** (built 2026-11-23, `AgendaTable.swift`; not yet run in the
  app): the same gesture on the Calendar's table, carrying the day's selected
  rows since 2026-12-28 (`Engine.set_when_many`). The table
  only lays out: the press is read by the table itself (4 pt of travel
  starts the drag), the stack is the dnd package's `DndDragOverlay`, the
  edge scroll its `DndAutoscroll`, and the day under the pointer (header,
  rows or empty line; not Overdue) has the tint. No `NSDraggingSession`.
  The drop rule is `AgendaDrop` in `MonoplanMacKit`, a port of
  `dropOnDay`, written through `Engine.setWhenMany` (durations kept): one call, one undo step. A span
  drags by its first row shown only; its later rows select but pick up
  nothing (2026-11-25).
- **Empty days** (web, 2026-11-22): by default every day from today on
  has a section, to the later of the last placed day and two weeks ahead
  (`fillEmptyDays`); a past day never shows empty, only when something
  is on it. The days ahead do not run out (2026-11-25, not
  browser-checked): with less than a pane of days left under the pane,
  two more weeks are added (`Upcoming`'s `onNearEnd`, the Workspace's
  `agendaReach`), back to the default range when the agenda is left.
  The past does not grow this way, and nothing is added while empty
  days are hidden. "Hide empty days" in
  the view's filter menu (a device preference, unchecked by default, not
  counted as a filter and not cleared by Clear) shows only the days
  something is on. An empty day is its heading over a blank row-height
  slot (`data-drop-day`) saying "Nothing scheduled" (Today's "Nothing
  due today"). The filter menu is always on this view now; its
  workspace rows only with more than one doc. The Mac and iOS
  Calendars do the same (in Rust since 2026-11-25: `Engine.calendar`
  takes `CalendarOptions` from the `agendaHideEmptyDays` device
  preference and fills the days, `CALENDAR_FILL_AHEAD`, a toggle
  reading again; iOS 2026-11-23, a filter
  menu in the page's toolbar, holding only that tick until 2026-11-25), the empty line
  reading "Nothing scheduled" (Today's "Nothing today").
- **Past days** (web, 2026-11-25, not browser-checked): "Hide past
  days" under "Hide empty days" in the filter menu (a device
  preference, unchecked by default, not counted and not cleared, as
  that one) leaves out the days gone by, so the agenda starts at
  Overdue / Today. Overdue stays. A past day picked on the mini
  calendar unchecks the tick (2026-11-26, the preference written as if
  by hand; the day showed alone before, cut off from Today), and
  checking it again drops such a pick. A change to the days (either
  tick, the workspace checks, rows arriving) keeps the date at the top
  of the pane (web, 2026-12-02, not browser-checked; `reanchor` in
  `Upcoming.tsx`): the same day where it sat against the pane, or, when
  that day is gone, the next day left (Overdue when it follows the past)
  at the top. Not before the user has scrolled: until then the view
  stays on Overdue / Today. The Mac and
  iOS Calendars have the same tick (2026-11-25, `agendaHidePastDays`
  device preference, `CalendarOptions.hide_past_days`; no mini
  calendar there). iOS's filter menu also has the workspace checks
  and Clear since then, as the web's and the Mac's, the count beside
  its glyph the workspaces checked (the view options not counted). The
  checks are the engine's on both apps (`Engine.calendarCheckedDocs` /
  `setCalendarCheckedDocs`, `monoplan_api::agenda`), which read and write Home's
  `calendar_hidden_docs` as the web's filter does.
  iOS's bar says where the list is (2026-12-09, compiled, not yet run):
  the day under the bar with its year ("Wed 9 Dec 2026", Today's for
  Overdue) in the title's place, the list's pinned header in effect
  (`AgendaCollectionController.reportTopDay`, `AgendaTop`). It is the
  day the add button captures onto: from the Calendar the capture sheet
  opens with that day held as an all-day event, shown under the list
  with a cross that drops it, and written with the item in the one call
  (`Engine.captureItem`); the list is the Personal Inbox as before, and
  Home stays on the Calendar instead of going to the item's list.
  A filter ticked on iOS keeps the place by the web's rule above (same
  day, compiled, not yet run): the day under the bar is again, as far
  in as it was, or the next day left when it is gone; a page still on
  Overdue / Today stays there (`AgendaCollectionController.restore`).
- **Week breaks** (web, 2026-11-22): the day that opens a week (the
  locale's first day from `Intl.Locale` week info, else Monday; with
  days missing, the first day group of a new week) has "Week N" at the
  end of its header, N the ISO week of the
  Monday inside that week (`weekStarts`). Weekends are not marked: the
  heading's weekday already says so.
- **Windowed by day** (web, 2026-11-22): only the day sections from one
  pane's height above the pane to one below are in the DOM; spacers stand
  in for the rest at each day's last measured height, else an estimate
  from its rows. The window follows the scroll, keeping the top row where
  it is as estimates turn into measurements; a jump to an undrawn day (a
  far row, back to Today) draws it first.
- **Capture**: an item made directly on the calendar is an event, on
  every client (2027-01-01; it was a task before; compiled and
  unit-tested, not yet run in any client): a day's "+" or N, a span
  drafted on the week grid, the Mac's "+", iOS's add button from the
  Calendar. It has no list unless one is picked, and unticking Event
  makes it a task with that date, still shown here and not in Inbox
  (`inbox-plan.md` "Membership"). The draft row leads with an event's
  pill, not a box; the item, all-day, then joins the events at the head
  of the day. A date dropped before the item is made drops the flag.
  **A day's Add** (web, built 2026-11-22): each day from Today on has a
  "+" right after its heading, shown while the day is hovered (Today
  as any other day since 2026-12-16; it was always shown there); N adds on the topmost selected row's day, else today. Both
  open a draft row at the end of that day (in place of an empty day's
  "Nothing scheduled") and clear the selection. Its item is an
  event: no list (Home's Inbox), `when` that day, all-day. With the
  side pane showing, the pane mirrors the draft as a capture, as the
  list view's draft mirror does: the row is the title, the pane holds
  the other fields, and a pointerdown in the pane hands over (a named
  draft becomes its item and the pane follows it; an unnamed one leaves
  the pane as the capture). Enter commits and opens a fresh draft on
  the same day, an empty Enter ends; Escape, ↑ and blur commit and end.
  A day with no section (empty days hidden) gets the pane's capture
  alone. Overdue and past days take no Add. The toolbar's Add
  (an event on today, in the pane) was removed 2026-12-17.
  The Mac's Calendar has the same "+" (2026-12-16, `AgendaTable.swift`,
  table-tested in `AgendaAddTests`, not yet run in the app): after the
  heading of each day from Today on, shown while the pointer is on any
  line of the day. The row it opens is the one after
  a list's last (`ItemAddRow`) with that row's keys and its mirror on
  the item panel (`MainWindowModel.rowBegan(when:)`: a capture holding
  the day), made in the one `capture_item` call: Return makes the item
  and keeps the row, Return on nothing and Escape end it, the keyboard
  leaving makes what was typed and ends. No N key there, and a day
  with no section has no header to press.
- **Completed today** (removed 2026-11-22): a closed (done or cancelled)
  task is not on the agenda at all, closed today or not. It lingers
  where it was (its planned day, Overdue) for two seconds first, as on
  a list, and a run of ticks each within that beat of the next leaves
  together, at the last one's expiry (web, `agendaLinger` in
  `Workspace.tsx`; the engine's agenda drops a ticked row at once).
  Events do not move: they stay on their `when` as the day's record.
  Built first (2026-11-18) as rows at the end of Today, muted with no
  time (`placedBy: "done"`, the engine's `placed_by: done` and
  `AgendaQuery.completed`); dropped because the Done view already
  holds them and what is left of the day reads better alone.
- **Past mark** (web, 2026-11-18): on a day gone by, an event's row
  leads with the event pill in place of the
  the checkbox, open or done alike: they are a record of what was on,
  and nothing there asks for a tick. A cancelled one leads with the
  crossed box, read-only, so the day still says what was called off.
  Since 2026-12-03 both hold from today on too (`events-plan.md`): the
  pill on the web, iOS and macOS; the crossed box on the web alone,
  since the engine's agenda places no cancelled item (the Apple rows
  draw it read-only should that change).
- **List** (web, 2026-11-18; iOS the same day, from the agenda row's
  `list_name` / `list_icon`; macOS already named the list and now leads
  it with its icon): a row whose item is in a list names it on
  the sub line under the title (the list's own icon, or the default list glyph, + name), after the workspace
  and before the place. An item with no list, which lives on the
  calendar alone, shows nothing there.
- **Repeat** (web and macOS, 2027-01-01; not browser-checked, not yet run
  in the app): a repeating event's row says its rule on the sub line, after
  "Day 2" and before the workspace and list, led by the week grid's repeat
  symbol. A custom rule reads "Custom repeat" on macOS (`events-plan.md`).
- **Events** (`events-plan.md`): an event's row is a task's row, except
  that while open it leads with a dot, not a checkbox (2026-11-17; the
  upright event pill in the dot's place on the web, 2026-11-18).
  Everything else above applies to events unchanged. An event always has a
  `when`, so there is no Unscheduled section (there was one while events
  were a list, removed 2026-11-16).
- **Mini calendar** (web, built 2026-11-22): a month grid pinned at
  the top of the sidebar, above the nav list, for orientation. Since
  2026-12-17 it is primavera-ui's mini calendar, the npm package
  `@primavera-ui/minical` (contract in that package's `src/spec.md`),
  and since 2026-12-18 the date pickers' month is the same calendar
  (`CalendarPicker.tsx`: the set date selected, a typed suggestion
  previewed, the end date's out-of-range days disabled, no collapse
  button), which replaced the in-house `MonthGrid.tsx`.
  Not browser-checked. A
  click on a day opens the agenda with that day's header at the top of
  the pane. The picked day always has a section, empty if nothing is
  on it, until the agenda is left (2026-11-25, `withDay`): a past day
  too, the one case of an empty past day, a day with empty days hidden,
  and a day more than a year back, which moves the past's floor back to
  it. With empty days shown the range also runs four weeks on from a
  picked day, so its header can reach the top. "Mini calendar" in the
  sidebar's blank-space context menu (beside "List counts") shows
  and hides it, a device preference (hidden by default since 2026-12-24). The URL
  does not change: the `cal_<day>` anchor (§URLs) stays unbuilt.
  The item the task surface shows (entered, or followed in the side
  pane) has its `when` day marked, a 1px ring, not a selection
  (2026-11-24); a newly marked day in another month pages the grid
  there, and clearing the mark leaves the month as it is.
  Days with an event on them are underlined (2026-12-28, `eventDays` in
  `dayGroups.ts`): events only, not tasks, every day a span covers, past
  and closed ones too, from the workspaces the calendar shows.
  While the agenda is open, the days on screen are shaded as one band
  (2026-11-24, `Upcoming`'s `onVisibleRange`): the first and last day
  section shown by at least 24px (all of a shorter one), Overdue
  skipped, empty days hidden between them included. Read a frame after
  a scroll, resize or row change, through a Today / mini calendar
  flight too; mid-flight only the run of the first day counted is read,
  so the band steps across the far run's seam rather than spanning the
  days left out. The grid shows the band's first day's month, paging
  whenever that day changes and lands in another month (a range across
  two months shows the earlier), so a month paged to by hand holds
  until the agenda's first day on screen changes. Today's week band
  is dropped while the range band shows: one band at a time. No scroll
  snapping (variable-height days, the windowing's re-layouts).
- **Mini calendar, macOS** (2027-01-02; the table and the month tested in
  never-shown windows, not yet run in the app): the same calendar at the top
  of the Mac's sidebar (`SidebarMiniCal.swift`, on the date fields'
  `MiniCalView`), pinned over the rows, in a scroll view that never scrolls
  so that the window's bar stays clear over it. Off by default, a device preference:
  Settings › Appearance › Sidebar "Mini calendar". A click on a day, the ring
  on the panel's item, the underlined days and the band of days on screen are
  the web's rules above. Differences: no context menu toggle; the
  band is not read during an animated scroll (a pick, "Today"), so the month
  does not page through the days passed. The engine gives the picked day its
  section (`CalendarOptions.picked`: the past reaches back to it, the empty
  days and the repeating events run four weeks past it) and the days to
  underline (`monoplan_api::agenda::event_days` / `Engine.event_days`, read only while
  the calendar is shown). iOS has neither.
- **Columns** (web, built 2026-11-23, switched off the same day:
  `AGENDA_COLUMNS = false` in `Workspace.tsx`, the agenda is always the
  list; decisions in `agenda-columns-plan.md`). When on, a List / Columns
  switch picked "List" (the days down the page, everything above) or
  "Columns", the same day sections side by side, one fixed-width column a
  day (300px, 12px gap), the pane scrolling sideways and each column down
  its own rows under a pinned header. It is a layout of the same
  component (`Upcoming.tsx`, `layout="columns"`), not a second view: the
  rows, Overdue (its own column, left of Today), spans, "Hide empty
  days", selection, keys, the "+" and draft row, the context menu and
  drag to reschedule (the autoscroll sideways) are the list's. What
  differs:
  - Windowing is index arithmetic over the fixed pitch (`columnWindow` in
    `agendaColumns.ts`), from a pane's width before the pane to one
    after, with nothing measured. It opens with Overdue's column (else
    Today's) at the left edge; a day added or dropped before the pane
    scrolls by whole pitches. Today and the mini calendar scroll smoothly
    within three pane-widths and jump beyond.
  - Plain ← / → move the selection to the nearest day that way with
    rows, at the same row index (that day's last row when it is shorter;
    `neighbourDayRow`): empty days passed over, no wrap, as the board's
    lanes. With nothing selected → enters at Overdue / Today and ← at the
    day before it. ↑ / ↓ still walk the page's rows, so ↓ at the foot of
    a column lands on the top of the next day.
  - A vertical wheel over a day's header scrolls the days sideways (a
    mouse wheel elsewhere in a column scrolls its rows).
  - The time lane takes its natural width at the row's right edge, and
    none on a row with no time.
  The mode is a device preference (`agendaMode.ts`, list by default;
  read only while columns are on). The header's segmented control now
  switches Agenda / Week (below), so columns would need a switch of
  their own. Still not a week view or an
  hour grid: no bars across columns, no week snapping.

## Calendar grid (web, first pass 2026-12-04)

A second calendar lens beside the agenda, its own view
(`{ kind: "calendar" }`) with its own sidebar entry (2026-12-26):
"Upcoming" (`m.nav.upcoming`) opens the agenda, and under it "Calendar"
(`m.nav.calendar`) opens the week grid, each lit on its own view; the
attention count stays on Upcoming. The Calendar entry is off by default:
a device preference (`navEntries.ts`), a "Calendar" switch under
Settings › General › Sidebar (beside list counts, the mini calendar,
"Assigned" and "Files"); the sidebar's blank-space menu is one item, "Customise
sidebar", which opens Settings there. The Find palette's
"Calendar" row opens the grid either way, and `[` / `]` step through it
only while the entry shows. The grid is an ordinary view: the
sidebar stays, the item pane is the usual column. This replaced calendar mode
(prototype, 2026-12-18 to 2026-12-26: a "Cal" pill and the `C` key took
the grid full-window with no sidebar and a floating glass item pane),
which had itself replaced the header's Agenda | Week segmented control
(2026-12-05). A dated item with no list is labelled "Calendar" too (list
pickers, row labels). The two views share a header: the month on screen
as its title at the left (with the week grid's ‹ › after it). The header
has no "+" on either view (2026-12-17): the agenda adds from a day's own
"+" or `N`, the grid from a span drafted on it. Both views still share
one URL, `#cal` (2026-12-05, `spec/urls.md`), so going from one entry to
the other pushes no history entry and the address stays put (open: a
token of its own for the grid). Which of the two was on screen last is a
device preference (`calendarLens.ts`, agenda by default, written only by
a change of view between them): `#cal` opens it. In-app jumps to an item
on the calendar follow it too (2026-12-05): an undo / redo landing on a
dated item with no list, the row menu's reveal in Calendar, and a reveal
in its home of a dated item with no list open the item on the grid (its
side panel) with its week brought on screen (`showOnWeekGrid` in
`Workspace.tsx`); and an undo / redo while on the grid opens a dated item
it touched in place rather than leaving for its list. An item's calendar
link (`#cal_<id>`, 2026-12-05) follows the preference too, falling back
to the agenda for an item the grid doesn't draw. A day picked on the
mini calendar from elsewhere still goes to the agenda and leaves the
preference alone (the grid shows less, no overdue section, so it lands
where the day can always be shown).
It mounts primavera-ui's week grid (`@primavera-ui/cal`, an npm
dependency) in `CalendarView.tsx`:

- Reads `docs.calendarItems()` (the calendar's workspace filter), every
  dated item that is not binned. The header carries the same filter
  menu as the agenda with the workspace checks alone (no "Hide empty
  / past days"), shown only with more than one workspace (2026-12-05). All-day `when` with its day span, timed
  `when` + `duration` (default 60 minutes). Colour: event blue, open task
  green, closed graphite.
- Tasks (every dated item that is not an event) carry the grid's `done`
  (closed, cancelled included, reads as done) and show its checkbox;
  events leave it out and have none, as on the agenda. A tick arrives as
  `cal-event-change` with `{ done }` alone and goes to `setDone`
  (2026-12-05; the cal's task support, 0.0.3).
- The header's days menu, left of "Today", picks how many day columns
  the grid shows: 5, 7 or 14 (`cal.setDaysVisible`), a device preference
  (`calendarDays.ts`, 7 by default; 2026-12-18, not browser-checked).
  "Today" and a shown day still start the grid on a Monday, so 5 is the
  working week (a weekend day asked for starts the grid on itself), and
  the arrows step a week whatever the count.
- The all-day row's expanded / collapsed state is a device preference
  (`calendarAllDay.ts`, collapsed by default; 2026-12-18, not
  browser-checked): written on the grid's `cal-all-day-toggle` (the
  cal's 0.0.8), restored with `allDayEvents.expand()` after mount.
- Dates are built from local parts and written back with local getters
  (the grid's `spec.md` "Adapting floating sources"); a zoned item goes
  through `setItemWhen`, which re-expresses device-local wall time.
- Drag / resize write `when` and `duration` (one action batch per
  gesture); Delete / Backspace bins; selecting one event opens it in the
  side panel without taking focus
  (2026-12-05: the title doesn't take the caret and the keys stay on the
  grid, as for a followed row; a click into the pane enters it, as
  ever; `setOpenItemId(id, true)` in `Workspace.tsx`); a drafted span opens the pane capture on its start (the
  span's length is dropped for now). The span stays highlighted on the
  grid while that capture is open and goes when it is committed or
  cancelled; dropping the span on the grid (a tap elsewhere, Escape,
  pressing an event, a new drag) cancels the capture (2026-12-05: the
  target's `grid` flag, `CalendarView`'s `drafting` / `onDraftEnd`).
  The pane follows the grid's selection as it does a list's selected
  row (2026-12-05, `onSelection`): Enter in the pane hands focus back to
  the grid and the item stays shown; a capture committed there is
  selected on the grid and stays shown; Enter on the grid re-enters the
  selected item. Deselecting it on the grid (a tap on empty grid,
  Escape, a new draft) closes it in the pane; an item that leaves the
  grid (deleted, its date cleared in the pane) stays open (2026-12-05,
  `onDeselect`). Header "+" adds an event as on the
  agenda.
- Header **Today ‹ ›** (2026-12-05), always shown: the carets scroll a
  week back / on from the first day showing (taps made mid-scroll add
  up), Today scrolls to this week's Monday; both animate
  (`CalendarImperative.stepWeek` / `showToday`).
- Copy and paste (2026-12-18, the cal's clipboard, 0.0.7). ⌘C / Ctrl+C
  and the item menu's Copy take the grid's selection: the system
  clipboard gets the items as from any view (`itemClip.ts`), and the
  grid holds the same events for its own Paste
  (`CalendarImperative.selectedIds` / `holdCopy`). A right-click on
  empty grid with something held marks the point, previews the paste
  and opens a one-entry "Paste" menu; the earliest copy starts at the
  point and the rest keep their offsets. Each paste is a clone of its
  source item in the source's list (`duplicateBlock` with the new
  `when`s: zone, length and details kept, a closed source cloned open),
  one undo step. The grid's clipboard lives with the mounted grid: it
  does not read the system clipboard, so items copied in a list don't
  paste here. ⌘V / Ctrl+V (2027-01-01, the cal's time focus, 0.0.11)
  pastes at the time marked by a click on empty grid
  (`CalendarImperative.paste`), and does nothing with no time marked or
  once the system clipboard has something other than the grid's copy.
  The paste selects the clone, which drops the mark.
- Not browser-checked.

## Task surface and rows

- The task dialog and side panel gain a **When** control, a
  field-with-popover: Today, Tomorrow, the calendar grid, Remove. The time (blank ≡ all-day) has its own row in the
  dates band, shown once a date is set. Changing the date keeps the time;
  Remove clears both.
- **Time picker** is the app's own typed control (`TimePicker.tsx`): a
  plain text input showing the stored time in the app's hour cycle and, while
  focused, a listbox of suggestions (every quarter hour, narrowed by what is
  typed; `timeSuggest.ts` has the grammar). Enter or a click commits the row
  under the cursor; Escape, Tab and blur revert to the stored value. It is
  the one time control on every surface: the task dialog's dates band (start
  and end). Kobalte's segmented `TimeField` was the first cut and has been
  removed.
- **Hour cycle** follows the time-format preference, not the locale alone.
  `format.tsx` gains `hourCycle(locale): 12 | 24`: `"12h"` → 12, `"24h"` →
  24, `"auto"` → whatever `Intl.DateTimeFormat(locale, { hour: "numeric" })`
  resolves to (`h11` / `h12` → 12, `h23` / `h24` → 24). The result is passed
  as the picker's `cycle` every time, never left to a component default, so
  the picker and every formatted time in the app agree by construction.
  Changing the preference in Settings re-renders the picker in the new
  cycle; the stored value is unaffected (it is always 24-hour `HH:MM`).
- **Value bridge.** The picker's value is `{ hour, minute }`, plain numbers,
  no date library, or null for all-day. The 16-character register maps to
  the pair; the 10-character register maps to null. A commit is always a
  complete pair or null, so there is no partial state to hold: against a set
  date every commit writes through (timed, or back to all-day with the date
  kept), and the time row only shows against a set date. The inset ✕ on the
  picker is how the user drops back to all-day without removing the date.
- The calendar grid (`CalendarPicker`) carries no time field: the time
  is edited in the task surface's dates band. The date has no surface
  outside the task dialog / side panel besides the row menu's quick
  actions.
- `WhenBadge` on list rows and board cards, muted on done/binned items.
- Row context menus gain the same quick actions for When (Today, Tomorrow,
  Remove, acting on the whole target set). Set date… opens the item with its
  date popover showing, so it is offered for a single row only.
- i18n: a `when` message group (label, unset, today, tomorrow; time-of-day formatting defers to the existing
  preference).
- **Typed date phrases** (built 2026-11-03; reworked 2026-11-13 from an
  inline title token to a suggestion). A date phrase typed into a title
  ("friday night", "tomorrow at 5pm", "14 nov") raises a **date
  suggestion**: "Suggested: Fri 14 Nov 08:30", shown in orange where
  the date would be, answered with a tick or a ✕. The title is never
  rewritten and no date is set without the yes. The rule is `whenSuggest.ts`, the
  control `WhenSuggestion.tsx`; the grammar is `whenParse.ts` over
  chrono-node's casual parser, English or Spanish by locale (about 14 KB
  gzipped per language).
  - The question is the item's `when_suggested` register
    (`spec/data-model.md`): a resolved `when`-shaped value. The phrase is
    resolved once, against the moment it was typed, so "friday" cannot
    drift to a later Friday, and a client with no parser (CLI, iOS) can
    show and answer it. It syncs like any register: capture fast, answer
    later, on any device.
  - It is written when a title edit brings a date phrase the title did
    not have before (compared by wording, case and spacing folded): on
    the item a draft row or capture creates, and on a rename as it is
    saved. Only a *changed* phrase writes one, so nothing is kept of a
    No: the key is deleted, and fixing a typo elsewhere in the title
    does not ask again, while changing the phrase ("friday" → "friday
    night", "saturday") does. A phrase edited out of the title takes its
    unanswered suggestion with it. A title that arrives by sync or undo
    raises nothing here: whoever typed it did.
  - Yes moves the value into `when` (one commit, one undo step; the
    default hour's `duration` beside a timed value, as any `when` write
    gives). Setting a date any other way also clears the suggestion.
  - **A day with no time takes the phrase's time** (2026-11-25, web
    only, not browser-checked): on an item whose `when` is all-day, a
    phrase with a time ("dentist 8:30", "friday night") suggests that
    time on the day already picked, whatever day the phrase names:
    the picked day stands. A phrase with no time adds nothing, and a
    timed `when` takes no suggestion. The register then holds the
    picked day with the time, beside the `when`; a surface shows it
    only when it is a time on the `when`'s own day (`shownSuggestion`).
    Picking another day in the task surface carries a pending time over
    to it (the core clears the register on the write, the surface
    raises it again in the same undo step). iOS, macOS and the CLI
    still show a suggestion only with no `when`.
  - It shows only in the task surface, on an open item with no `when`
    (or, as above, a day with no time):
    in the dates band in a row of its own above the date input
    (2026-11-25; it stood in the input's place before, which hid a
    picked day), shaped like it, with
    a tick and a ✕ at the right edge. While a title is being
    typed there the question shows live, before anything is written,
    and is answered straight away (Yes sets the date, No just marks the
    wording as asked). Lists and boards show nothing of it (an in-row
    badge was built and dropped the same day, 2026-11-13: a question
    does not belong in a list): an item captured from a draft row still
    gets its suggestion, seen when the item is opened.
  - chrono matches whole words only, so a half-typed "frida" or a
    suffixed "tomorrows" is never a phrase. Only a phrase that pins a
    day (explicit day, weekday, relative day) or a clock time is taken.
    A bare month, "next month", and a three-letter weekday on its own
    ("sun", "wed") are not. Of several phrases the one ending last wins.
  - A clock time gives a timed value; a bare 1–6 with no am/pm reads as
    afternoon, as the time picker orders it. A time-of-day word gives an
    estimated time (morning 09:00, afternoon 15:00, evening 18:00,
    night / tonight 20:00; Spanish "por la mañana", "tarde", "noche");
    being a question, it is not marked as estimated. The word is matched
    in the phrase itself, since chrono implies an hour on phrases that
    said nothing about time. A phrase with neither is all-day. A phrase
    that is only a time ("at 3", "3pm") is today if that time is still
    ahead, else tomorrow. The value is built from the parsed components,
    never a `Date`, so it stays floating.
  - Off for a closed item and for a log-a-completion capture: a date is a
    plan, and a done item has none to make. There is no setting to
    turn it off (the "Recognise dates as you type" switch went
    2026-11-13): a suggestion changes nothing until it is answered.
  - CLI (2026-11-13): `item set --when-suggested <when | ->` raises or
    dismisses one (`spec/cli.md`); the JSON carries `when_suggested`,
    and `set --when` answers yes by setting a date. The CLI reads no
    phrases out of titles.
  - iOS (2026-11-13): the same question on the item page, in the date
    row's place, orange with a tick and a cross (`ItemDateField.swift`).
    It is raised when a capture creates the item and when the title
    editor saves a title with a new phrase (`WhenSuggest.edit`, the
    `whenSuggest.ts` rule). The grammar is not chrono's: the recogniser
    is Foundation's `NSDataDetector` (`WhenPhrase.swift` in
    MonoplanMacKit; no chrono port worth having, and no JavaScript in
    the native apps), with our all-day / timed split, time-of-day hours,
    time-only roll-forward and no past days on top. So the two clients
    can disagree at the edges: the detector has no bare hour ("at 3")
    and no "in an hour", and takes a meal word as a time ("lunch
    saturday" is Saturday 12:00). All-day versus timed rests on the
    detector's undocumented `timeIsSignificant`, with "anything but
    12:00 is a time" as the fallback. Not built on iOS: the live
    question while the title is still being typed.
  - The When field's date input takes a typed phrase too (2026-11-11):
    the popover keeps the calendar below a
    list of the first few days the text could mean (`dateSuggest.ts`: the text
    as typed, a trailing partial word completed to "today" / "tomorrow" /
    a weekday / a month, a bare day number in each coming month, a lone
    repeating phrase as its next three occurrences). The start input keeps typed times: an ambiguous clock time such as
    "Fri 9:30" offers both 09:30 and 21:30, while explicit AM/PM or
    24-hour times have one reading per day. Choosing a timed suggestion
    sets both date and time; date-only choices keep any existing time.
    The end-date input continues to write the day only.
    With no start date or typed phrase, Today and Tomorrow are the default
    suggestions. Typing or arrowing through suggestions previews the day
    with an outline in the calendar, bringing its month into view; only
    clicking or pressing Enter commits the suggestion. Pointer hover does
    not change the preview or month, so reaching for the calendar keeps it stable.
    The end-date input does the same, reading phrases from the start
    day once that is ahead of today and leaving out days the span
    cannot end on. Enter on its emptied text drops the end date: the
    span returns to the start day, keeping the end's clock time when
    that is after the start, else the default hour.
  - Not built: any client outside the web.

## URLs

One token for the calendar, `cal`, whichever lens (agenda or week grid:
the lens is a device preference, not part of the address), and one item
anchor, `cal_<id>`, opening on that lens and shown in the address bar
while an item is open over either. No aliases (2026-12-05). Reserved,
not parsed: a day anchor with an underscore, `cal_2026-07-13`; a day is
not an id, so it never collides with the item anchor. Details in
`spec/urls.md`.

## CLI

`spec/cli.md` Items gains:

- `monoplan item set <item_id> --when <YYYY-MM-DD[THH:MM] | ->`: set or clear (`-`) the
  `when` register.
- `monoplan agenda [--days N]`: the agenda as text, one day section per line
  group, default 14 days plus Today's fold.
- `ls` shows a trailing `@<when>` when set.

## iCalendar mapping (recorded, not built)

A Monoplan item is a `VTODO`: `DTSTART` is `when`. That
is the correct shape, but calendar displays ignore `VTODO` (Apple Calendar,
Google Calendar; only Reminders-style apps and CalDAV task clients read them).
Anything meant to appear on a calendar must be a `VEVENT`:

| Monoplan | iCalendar |
|---|---|
| `when` = `2026-07-13` | `DTSTART;VALUE=DATE:20260713`, `DTEND;VALUE=DATE:20260714` (exclusive end, added at export) |
| `when` = `2026-07-13T14:00` | `DTSTART:20260713T140000` (floating: no `Z`, no `TZID`). Apple renders in the viewer's zone; Google pins to the calendar's zone at import. |
| `when` = `...T14:00[Zone]` (future) | `DTSTART;TZID=Zone:20260713T140000` |

Delivery paths, all client-side because the server cannot read items: a
one-shot `.ics` export from web or CLI; native clients writing through
EventKit (which does take `VTODO` into Reminders). A server-side feed or
CalDAV endpoint would need an explicit non-E2EE carve-out and is out of scope
here.

## Deferred, with their extension points

- **Recurrence.** Likely form: an optional `repeat` register `{ every, unit }`
  with `unit` in day/week/month/year; ticking Done spawns a successor with
  `when` advanced and the done item kept, so creation-to-done stats stay
  honest. This form covers tasks only: an event
  (`events-plan.md`) is never ticked. Events repeat by a rule of their own
  since 2027-01-01 (`events-plan.md` "Repeating events"), whose register
  took the name `repeat`; a task's would need another.
- **Fixed instants.** Built 2026-11-23 in core, wasm, the CLI and the
  web task surface (zone picker below; not browser-checked), and the
  same day on the FFI, the macOS item panel and the iOS date editor
  ("Apple pickers" below; compiled and unit-tested, not yet run in
  either app). Decisions: a zone is attached only
  when the user picks one (everything else stays floating, nothing
  migrates), and a fixed item shows in the device's local time, on the
  local day it falls on.
  - **Stored**: `YYYY-MM-DDTHH:MM[Zone]`, wall time plus IANA id, never
    the instant, so a rule change moves the instant with it. The id is
    kept as written. All-day values take no zone, nor do suggestions.
  - **Read**: `ItemView.when` is always wall time on this device in the
    10 or 16 character shape, so every sort, day bucket and reminder
    downstream is unchanged and still a string compare. The zone rides
    beside it (`ItemView.when_zone()`, `when_zone` on `ItemAdded` /
    `ItemWhenChanged` and the api `Item` row, `whenZone` in wasm). The
    register itself is `when_stored()`: what a copy, an export, a
    cross-doc move and the fingerprint carry, the same on every device.
  - **Write**: `set_item_when` with a suffix sets that time in that
    zone. Without one the value is local wall time; on an item already
    fixed to a zone a timed value is re-expressed in that zone and keeps
    it, so a client that knows nothing of zones (drag to reschedule, a
    time picker) moves the instant without unpinning the item. An
    all-day value drops the zone. `set_item_when_zone(Some(zone))` keeps
    the clock digits and changes the zone they are in, as a calendar's
    zone picker does; `None` makes the value floating at the time the
    device shows.
  - **Zone data** (`core/src/zone.rs`, on `jiff`): one implementation
    for every client, so the hours a zone skips or repeats resolve the
    same everywhere (a skipped time moves forward by the gap, a repeated
    one takes the first occurrence). Native reads the system tzdata, and
    takes the device zone from `jiff` (`TZ`, /etc/localtime) or, where
    that fails, from the platform through `iana-time-zone` (iOS has no
    /etc/localtime; until 2026-12-24 a phone showed fixed values on
    UTC's clock); the
    wasm build bundles a copy and takes the device zone from `Intl`.
    Measured 2026-11-23 on the bundler build: 4.09 MB to 4.52 MB raw,
    1.08 MB to 1.19 MB brotli (about 107 KB). A tzdata bump there is a
    dependency update and a redeploy; per-zone TZif fetch through
    `TimeZone::tzif` is the fallback if the size hurts. Asking the
    browser's `Intl` / `Temporal` for the rules was rejected: a second
    algorithm for the ambiguous hours.
  - **Unknown zones**: a write naming a zone the device's tzdata lacks
    is refused. One that arrives by sync or import is kept: its wall
    time shows as written, with its id, and a local edit keeps the id.
  - **Web picker** (`ZonePicker.tsx`, `zones.ts`): a row under the
    time row of the task surface, shown only while the `when` has a
    time. Blank ("Time zone") is floating. It is `TimePicker`'s typed
    combobox over the browser's zone list (`Intl.supportedValuesOf`,
    plus UTC): each row is the city read out of the id, with the zone's
    localised name and its offset on the item's day dim after it; typed
    words match the city, id, name or offset by word prefix, city
    matches first; the blank list is by city with the device's zone on
    top. With a zone, the task surface's date and time fields show
    and edit that zone's clock, not the device's (decided 2026-11-23;
    the one place the app does): picking calls `setItemWhenZone`,
    which keeps the digits, so nothing in the fields moves, and an
    edit of them is written as `...[Zone]`. Everything else (rows,
    agenda, reminders) stays device-local. The closed zone field
    reads the zone's offset on the item's day and its city ("GMT+1
    Paris"). The ✕, the
    panel's Remove row and Enter on emptied text make it floating, at
    the moment it had, so the fields then move to the device's clock.
    `Intl` supplies names and offsets only (labels); every conversion
    is the core's, through wasm `whenInZone` / `whenLocalized`
    (`zoneWall` / `fixedWhen` / `localWhen` in `zones.ts`). A capture
    buffers the zone beside its `when` on that zone's clock and writes
    both in one `setItemWhen`; duplicate and copy / paste carry
    `whenZone` beside the local `when` and write the stored form too. The store has `ItemView.whenZone`.
  - **Apple pickers** (2026-11-23; the web picker's rules, on both
    apps). FFI: `Engine.set_when_zone`, and `when_in_zone` /
    `when_localized` as free functions, so every conversion is still
    the core's. `WhenZone` in MonoplanCore is `zones.ts`'s `zoneWall` /
    `fixedWhen` / `localWhen` / `storedWhen` over them; `Zones` in the
    Kit (Foundation only, tested) is the list and the matching:
    `TimeZone.knownTimeZoneIdentifiers` plus UTC and the device's
    zone, city read out of the id, name from
    `localizedName(for: .generic)`, offset on the item's day written
    "GMT+1" / "GMT+5:30", the web's word-prefix matching and three
    tiers, the device's zone first in the blank list.
    - **macOS** (`ZoneField.swift`): a box under the time row of the
      item panel, there only beside a time. `TimeField`'s way of
      working: at rest "GMT+1 Paris" or a muted "Time zone", a ✕
      under the pointer that makes the time floating, a click for a
      text box and a list (city, name dim after it, offset at the
      trailing edge), Return / click / arrows / Escape as the time
      boxes. The date and time rows read `WhenZone.wall` and write
      through `WhenZone.fixed`. A binned item shows the zone's clock
      and its label, read-only. A capture holds the zone beside a
      device-local `when` (`ItemCapture.zone`, `setWhen` / `setZone`
      mirroring the engine's two rules) and is made with the stored
      form in the one `capture_item` call.
    - **iOS** (`ItemDateField.swift`): a zone box under the times,
      beside a time only; its picker
      (`ZonePanel`) is a text box over the list, a tapped row written;
      the cross at the end of the box
      makes the time floating. The boxes read and write the
      zone's clock. Since 2026-12-07 the item's page says the date
      whole in one box (`ItemDateDisplay`: day or span, times, zone,
      "Event") and a tap on it pushes the date's own page
      (`ItemDatePage`), where the boxes are (no editor sheet), and a tap on a
      box brings up that box's picker alone as a small sheet with no
      title: a day's and the zone's have their text box in the bar
      beside a cross, and a pick is written and closes the sheet; a
      time's wheel has a cross and a tick that writes where it rests.
      A sheet only picks: a value is taken off by the cross at the
      end of its box (2026-12-07; the sheets' named buttons before
      it), at once for the start time and the zone; the start
      day's clears the whole date and asks first; the end day and the
      end time have no cross.
      Compiled, not yet run.
  - **Not built**: the zone on rows and in the agenda (a fixed item
    looks like any other outside the task surface). The pickers' "is this the stored zone"
    mark compares ids as
    strings, so an alias the platform lists under another name is not
    marked. The Apple lists are Foundation's ids while writes are
    checked against the tzdata `jiff` reads; the two are the system's
    one database, but a zone only one of them knows would be listed
    and then refused. Not checked on a device: that
    `jiff` finds the system zone and tzdata inside the iOS sandbox (it
    falls back to UTC if not). Views re-read the device zone on every
    projection, but nothing re-projects when the zone changes under a
    running app. Zone ids are not yet compared anywhere; when they are,
    resolve aliases through the tzdb (`Asia/Calcutta` and `Asia/Kolkata`
    are one zone), never compare strings.
- **End zone** (deferred 2027-01-01). An event that ends in another zone
  than it starts in: a flight, a ferry. A fixed start plus a `duration`
  already gives the right instants, hours and reminders; missing is
  typing the arrival on the destination's clock, showing it there, and
  keeping an iCalendar `DTEND` whose `TZID` differs from `DTSTART`'s.
  Likely form: an optional `end_zone` register (IANA id) beside a fixed
  `when`, which only says whose clock the end is shown and typed in. The
  end stays start + `duration`, so a move still cannot tear the item and
  nothing migrates. Open: whether correcting the start in the task
  surface keeps the end and changes the length (a ticket fixes the
  arrival), where a drag keeps the length. Worth building with `.ics`
  import or calendar sync, or once users enter flights by hand.
- **Month grid.** A workspace-level lens, sibling of Upcoming, on the
  `calendar` token: one month at a time on `@corvu/calendar` (already under
  the date picker), a few row titles per cell in placement order with a
  "+k" overflow, tone per the agenda rules (past cells show the `when` rows that went by
  on them; overdue tasks stay in Overdue), click or Enter on a day opens the agenda
  anchored on it. Needs the agenda to accept an anchor day. Nothing in the
  data model changes for it.
- **Reschedule** (agenda drag built 2026-11-22, see "Agenda"; the grid
  is not). Drag a row between agenda day sections or grid cells. A
  row moves its `when` with the time part kept.
  Decided 2026-11-22: a multi-day span moves its start to the drop day,
  keeping its `duration`. Since 2026-11-23 only the span's first day is
  a handle (day 1, or its earliest day on the page when day 1 is not:
  a task span begun before today): its later days select but pick up no
  drag. Grabbing a handle carries the day's selected rows less any span
  tails among them, which stay put. Rows
  drag out of Overdue; any day takes a drop, past days included (not
  Overdue, which is not a day); a multi-selection lands every item on the
  drop day (not shifted by a common offset). The drop target is the whole
  day section, an empty day's blank slot included.
  Still to do: ⌘↑ / ⌘↓ nudging the day by one, and touch.
- **Export**, per the mapping above.
- **CalDAV carve-out.** Separate conversation.
- **Week view, hour grid.** Not planned. (A `duration` register landed
  2026-09-16 without either; see "Field: `duration`".)

## Testing

- Core unit tests: grammar acceptance (10 and 16 chars, hour and minute
  bounds, trimming, normalisation), rejection of seconds, offsets, bracketed
  suffixes; set/clear round-trip; event payloads; dump round-trip with and
  without `when`.
- `deadlineGroups.test.ts` becomes the `groupByDay` suite: placement day,
  overdue fold, tone, within-day ordering including timed rows.
- `format.test.ts`: `hourCycle` for each preference and for `"auto"` under a
  12-hour and a 24-hour locale; register ⇄ `{ hour, minute }` bridge
  including the empty and partial cases.
- CLI system test: `when` set on one device, observed on the other after
  sync, cleared, observed cleared.
- Web: typecheck plus source reading (no browser automation here).

## Phases

0. **Core, wasm, CLI.** Built. Field, validator, mutation, events, dump,
   wasm bindings, `when` / `agenda` verbs (a `deadline` verb too, removed
   2026-11-24) (`agenda` takes
   `--today` so scripts and tests pin the date). `data-model.md` and
   `cli.md` amended. Unit and system tests.
1. **Web field and agenda.** Built. Store field and mutation, `WhenBadge`,
   `WhenField` with the typed time picker and `hourCycle`, `groupByDay`
   (`dayGroups.ts`, replacing `deadlineGroups.ts`), agenda tone rules and
   leading time label, When submenu on row context menus and the palette,
   duplicate / paste carry `when`, i18n. `urls.md` amended for the reserved
   tokens.

Month grid and reschedule are deferred, not phased; see "Deferred, with their
extension points".
