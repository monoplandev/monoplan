// Which optional entries the sidebar shows: the Calendar (the week
// grid) and the Files page. Both off by default: each is reached from
// the Find palette either way. Device-local, so localStorage, like the
// mini calendar's flag (`MiniCalendar.tsx`), and signals so the sidebar
// follows Settings.

import { createSignal } from "solid-js";

const CALENDAR_KEY = "monoplan.nav.calendarShown";
const FILES_KEY = "monoplan.nav.filesShown";

function loadFlag(key: string): boolean {
  try {
    return localStorage.getItem(key) === "1";
  } catch {
    return false;
  }
}

function storeFlag(key: string, on: boolean): void {
  try {
    if (on) localStorage.setItem(key, "1");
    else localStorage.removeItem(key);
  } catch {
    // Private-mode / quota failures: the choice just won't stick.
  }
}

const [navCalendarShown, setCalendarSignal] = createSignal(loadFlag(CALENDAR_KEY));
const [navFilesShown, setFilesSignal] = createSignal(loadFlag(FILES_KEY));
export { navCalendarShown, navFilesShown };

export function setNavCalendarShown(shown: boolean): void {
  setCalendarSignal(shown);
  storeFlag(CALENDAR_KEY, shown);
}

export function setNavFilesShown(shown: boolean): void {
  setFilesSignal(shown);
  storeFlag(FILES_KEY, shown);
}
