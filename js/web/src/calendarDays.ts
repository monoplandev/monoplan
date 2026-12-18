// How many day columns the week grid shows: 5, 7 or 14, picked on the
// header's menu left of "Today". Device-local UI state, so localStorage,
// like `calendarLens.ts`, and a signal so the grid follows the menu.
// Seven is the default: only the others are stored.

import { createSignal } from "solid-js";

export const CALENDAR_DAY_COUNTS = [5, 7, 14] as const;
export type CalendarDays = (typeof CALENDAR_DAY_COUNTS)[number];

const KEY = "monoplan.calendar.days";

function load(): CalendarDays {
  try {
    const stored = Number(localStorage.getItem(KEY));
    return CALENDAR_DAY_COUNTS.find((n) => n === stored) ?? 7;
  } catch {
    return 7;
  }
}

const [days, setDays] = createSignal<CalendarDays>(load());

export const calendarDays = days;

export function setCalendarDays(next: CalendarDays): void {
  setDays(next);
  try {
    if (next === 7) localStorage.removeItem(KEY);
    else localStorage.setItem(KEY, String(next));
  } catch {
    // Private-mode / quota failures: the choice just won't stick.
  }
}
