// Which of the two calendar views was on screen last: the agenda
// ("Upcoming") or the week grid ("Calendar"). Each has its own sidebar
// entry; both share `#cal`, so the lens is what a reload, the `#cal` /
// `#cal_<id>` routes and a jump to a dated item go by. Written only by
// a change of view between the two (`Workspace.tsx`). An item the grid
// doesn't draw, and a day picked on the mini calendar, still land on
// the agenda and leave this alone: the grid shows less than the agenda
// (no overdue section) (`spec/calendar-plan.md` "Calendar grid").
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

/** The view `#cal` opens. */
export function calendarEntryView(): ViewKey {
  return lens() === "weekly" ? { kind: "calendar" } : { kind: "upcoming" };
}
