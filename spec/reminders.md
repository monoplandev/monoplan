# Reminders

**Status: built on iOS and macOS 2026-11-23 (core read, FFI, the Kit's
plan and scheduler, Settings rows in both apps), decided the same day.
iOS run on a device; macOS not yet run. Web and the CLI daemon not
built. One setting since 2026-12-16 (it was two, one for events and one
for scheduled tasks); compiled and unit-tested, not yet run in either
app.** A reminder is a local
notification for an item with a time, scheduled by each device from what
it last synced (`daemon-plan.md` "Mobile hosts"). There is no server
push and nothing about reminders is in a doc.

Companion to `calendar-plan.md` (the `when` register) and
`events-plan.md` (the `event` flag).

## Decisions in one screen

| Question | Decision |
|---|---|
| What gets a reminder? | **An Open item with a timed `when`** (`YYYY-MM-DDTHH:MM`). An all-day `when` gets none. |
| Which kinds are there? | **One.** An event and a scheduled task are reminded alike (2026-12-16; until then each had its own setting, which was more than the choice is worth). |
| What is the setting? | **One: At the time / 10 minutes before / Off.** **It starts Off**: a device reminds about nothing until asked to. |
| Where does the setting live? | **On the device** (`UserDefaults`, key `reminders`), never synced and never in a doc. Each device has its own, and a new install starts Off. The two keys it replaced (`reminderEvents`, `reminderTasks`) are not read: a device that had them on is Off until the setting is picked again. |
| Which workspaces? | **Every open one**, those hidden from the calendar included, whoever the item is assigned to. |
| Per-item override? | **None.** To stop one reminder, take the item's time off. |
| Snooze, dismissal sync? | **None.** Done, binned or re-timed items lose or move their reminder the next time the device sees the change. |

## Shape

- **Core read:** `monoplan_api::reminders::reminders` (`crates/api/src/reminders.rs`),
  `Engine.reminders`: every open workspace's Open items with a timed
  `when` at or after now, soonest first, as `{id, text, list_id, when,
  event, doc_id}`. A repeating event (`events-plan.md`) is there once, at
  its next occurrence. It applies no setting (and `event` no longer
  matters to a reminder).
- **Plan:** `Reminders.plan` in `MonoplanMacKit` (`Reminders.swift`,
  Foundation only, tested in `RemindersTests`): the rows and the
  device's `ReminderSetting` give the notifications to have pending,
  soonest first, each firing `lead` minutes ahead of its start. A firing
  time already gone by is left out. The system keeps at most 64 pending
  per app; the plan stops at 60 and the furthest are cut, to come back in
  as nearer ones fire.
- **Floating time:** the trigger is the wall-clock fields with no time
  zone, so a reminder fires at that hour in whatever zone the device is
  then in.

## The scheduler

`ReminderScheduler` in `MonoplanMacKit` (`ReminderScheduler.swift`), one
per process, shared by both apps. Every change brings the pending set
in line, touching only the requests that differ; nothing else in either
app schedules a notification. On iOS the set also holds the place
alerts (`place-alerts.md`), which take their share of the 60 first (20
at most).

- **Permission:** asked when the setting is turned on in Settings, never
  at launch (it starts Off, so nothing is scheduled before that).
  While it is denied, Settings says so and offers the system's
  notification settings.
- **The notification:** the item's text as the title; the item's start
  as the body when it fires ahead, "Today at 14:30" (2026-12-16; it was
  "In 10 minutes", which a delivered notification goes on saying after
  it is false), or "Tomorrow at 00:05" when the lead crosses midnight.
  The Kit writes the time as the device does, the app supplies the
  words from its own catalog (`startText`). The default sound. It is shown while the app is in front
  too.
- **A click** is handed to the app (`onOpen`), held until the app has
  set that when the click is what started it.
- **Clearing (2026-12-16):** a delivered reminder that fired ahead is
  taken down once its item has started: it was the notice of a start
  to come (`clearSpent`, `Reminders.spent`: delivery time plus the lead,
  which rides in the notification's `userInfo`). One that fired at the
  time is the notice of the start itself, and stays. It happens each
  time the scheduler runs: within a minute on the Mac, on iOS when the
  app is next opened. A notification's text cannot change once delivered and
  the system has no expiry for a local one.
- **Sign out and account deletion:** the workspace that follows has no
  timed items, so its first read empties the pending set.
- **Settings:** a Reminders section with one "Remind me" picker
  (`ReminderSetting.key`, the same key in both apps).

## iOS

- **When it runs:** on engine start, on every doc change (with the other
  lenses' refresh), on return to the foreground, and when a setting
  changes (`AppModel.refreshReminders`).
- **A tap** opens the item's page (`AppModel.tappedReminder`, consumed by
  `opensItems()`), after the session has loaded when the tap is what
  started the app.
- **Settings:** its own Reminders section in `SettingsView`.

## macOS

- **When it runs:** with the tray's read (`TrayController.refresh`): on
  engine start, on every doc change, once a minute, when the menu opens,
  and when a setting changes. The app is a tray process that keeps its
  connection, so it hears of an item timed on another device as it
  syncs.
- **A click** opens the window on the item, as a tray row does: its list
  with the panel open, or the Calendar for a dated item with no list.
- **Settings:** the "Remind me" picker in the General pane, in its first
  group with no heading of its own.

## Limits

- **A device knows only what it last synced.** iOS runs no engine in the
  background, so an item timed on another device reminds on the phone
  only once the app has been opened since. The Mac reminds only while
  the app is running.
- **A repeating event has one reminder pending**, its next: the Mac plans
  the one after within a minute of the start, iOS when the app is next
  opened, so a phone left alone reminds once.
- **Each device fires on its own.** With it on in both, a phone and a Mac
  beside it both alert, and dismissing one leaves the other.
- **No time-sensitive delivery.** A Focus that silences the app silences
  its reminders; the entitlement is not requested.
- **A delivered notification stays** in Notification Centre after its
  item is done elsewhere (until its start, for one that fired ahead:
  "Clearing").
- **On iOS a spent reminder stays until the app is opened:** nothing
  runs in the background to take it down.

## Not built

Web (a tab can notify only while open), the CLI daemon (it would double
up with the Mac app on one machine), all-day reminders, a
daily digest, per-item overrides, synced settings, an assignee filter,
a dismissal on one device clearing the other (phone to Mac could ride a
Home register; Mac to phone needs push).
