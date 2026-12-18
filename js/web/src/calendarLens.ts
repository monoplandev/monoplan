// Which calendar lens the generic Calendar entry points open: the agenda
// or the week grid (both `#cal`: the lens is not in the URL). The week
// grid is calendar mode (prototype, 2026-12-18): "weekly" here is "this
// device is in calendar mode". Written only by a change of view onto or
// off the grid (`Workspace.tsx` `calMode`), so a reload comes back to
// the mode it left; read by the sidebar's Calendar entry, the `1`
// key, `[` / `]`, the palette's Calendar row and the `#cal` / `#cal_<id>`
// routes. An item the grid doesn't draw, and a day picked on the mini
// calendar, still land on the agenda and leave this alone: the grid
// shows less than the agenda (no overdue section)
// (`spec/calendar-plan.md` "Calendar grid").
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
