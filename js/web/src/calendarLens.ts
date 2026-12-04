// Which calendar lens the generic Calendar entry points open: the agenda
// (`#upcoming`) or the week grid (`#calendar`). Written only by the
// header's Agenda / Weekly switch, so you come back to the lens you last
// chose; read by the sidebar's Calendar entry, the `1` key, `[` / `]` and
// the palette's Calendar row. A route that targets something specific
// (an item, a day) still picks the lens that can show it and leaves this
// alone: the grid shows less than the agenda (no overdue section), so
// those land on the agenda (`spec/calendar-plan.md` "Calendar grid").
// Device-local UI state, so localStorage, like `inboxScope.ts`, and a
// signal so the entry points follow a change. The agenda is the default:
// only "weekly" is stored.

import { createSignal } from "solid-js";
import type { ViewKey } from "./prefs.ts";

export type CalendarLens = "agenda" | "weekly";

const KEY = "monoplan.calendar.lens";

function load(): CalendarLens {
  try {
    return localStorage.getItem(KEY) === "weekly" ? "weekly" : "agenda";
  } catch {
    return "agenda";
  }
}

const [lens, setLens] = createSignal<CalendarLens>(load());

export const calendarLens = lens;

export function setCalendarLens(next: CalendarLens): void {
  setLens(next);
  try {
    if (next === "weekly") localStorage.setItem(KEY, "weekly");
    else localStorage.removeItem(KEY);
  } catch {
    // Private-mode / quota failures: the choice just won't stick.
  }
}

/** The view the generic Calendar entry points open. */
export function calendarEntryView(): ViewKey {
  return lens() === "weekly" ? { kind: "calendar" } : { kind: "upcoming" };
}
