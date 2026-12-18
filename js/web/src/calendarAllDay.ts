// Whether the week grid's all-day row is expanded (every lane shown) or
// collapsed (one lane, a count on each day with more). Device-local UI
// state, so localStorage, like `agendaMode.ts`. Collapsed is the grid's
// default: only "expanded" is stored.

const KEY = "monoplan.calendar.allDayExpanded";

export function loadAllDayExpanded(): boolean {
  try {
    return localStorage.getItem(KEY) === "1";
  } catch {
    return false;
  }
}

export function saveAllDayExpanded(expanded: boolean): void {
  try {
    if (expanded) localStorage.setItem(KEY, "1");
    else localStorage.removeItem(KEY);
  } catch {
    // Private-mode / quota failures: the choice just won't stick.
  }
}
