// The sidebar's mini calendar: a month at a glance pinned at the top, for
// orientation (what day it is, where a date falls in the week).
// primavera-ui's mini calendar (`@primavera-ui/minical`; its contract is
// that package's `src/spec.md`). A click on a day opens the agenda at that day
// (Workspace's `showAgendaDay`). The sidebar's blank-space context menu
// (`nav.tsx`) shows and hides it, a device preference in localStorage
// like `navWidth.ts`: hidden by default, only "shown" is stored. The
// item the task surface shows has its date marked, and the agenda's
// days on screen are shaded as a band while it is open; the calendar
// itself pages to a newly marked day and to the band's first day when
// that moves (so a month paged to by hand holds until then). Days with
// an event on them are underlined (`eventDays`, `dayGroups.ts`).

import { createEffect, createSignal, onCleanup, onSettled } from "solid-js";
import { localDateStamp, parseLocalDateParts } from "./format.tsx";
import { useAppI18n } from "./i18n.tsx";
import { DAY_PICK_EVENT, type DayPickDetail, PrimaveraMiniCal } from "@primavera-ui/minical";

const SHOWN_KEY = "monoplan.nav.miniCalendarShown";

// Whether `key` holds "1".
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

const [miniCalendarShown, setMiniCalendarSignal] = createSignal(loadFlag(SHOWN_KEY));
export { miniCalendarShown };

export function setMiniCalendarShown(shown: boolean): void {
  setMiniCalendarSignal(shown);
  storeFlag(SHOWN_KEY, shown);
}

function resolvedTheme(): "light" | "dark" {
  return document.documentElement.dataset.theme === "dark" ? "dark" : "light";
}

/** Mount `cal` in the element `host()` returns once it is in the page:
 *  the app's theme and language kept in step, `onPick` called with each
 *  picked day, everything taken down with the owner. Shared with the
 *  date pickers (`CalendarPicker.tsx`). */
export function mountMiniCal(
  cal: PrimaveraMiniCal,
  host: () => HTMLElement,
  onPick: (day: Date) => void,
): void {
  const { m, locale } = useAppI18n();
  let themeObserver: MutationObserver | undefined;
  createEffect(
    () => ({ locale: locale(), m: m() }),
    ({ locale, m }) => {
      cal.setLocale(locale, {
        prevMonth: m.calendar.prevMonth,
        nextMonth: m.calendar.nextMonth,
        today: m.calendar.today,
        collapse: m.calendar.collapse,
        expand: m.calendar.expand,
        hasEvent: m.calendar.hasEvent,
      });
    },
  );
  const onDayPick = (e: Event) => onPick((e as CustomEvent<DayPickDetail>).detail.date);
  onSettled(() => {
    cal.changeTheme(resolvedTheme());
    cal.mount(host());
    host().addEventListener(DAY_PICK_EVENT, onDayPick);
    // Follow the app's theme (`theme.ts` sets it on <html>).
    themeObserver = new MutationObserver(() => cal.changeTheme(resolvedTheme()));
    themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
  });
  onCleanup(() => {
    themeObserver?.disconnect();
    host().removeEventListener(DAY_PICK_EVENT, onDayPick);
    cal.cleanUp();
  });
}

export function MiniCalendar(props: {
  /** A day clicked, as `YYYY-MM-DD`. */
  onPickDay: (day: string) => void;
  /** `YYYY-MM-DD` to mark: the shown item's date, or null. */
  markedDay?: string | null;
  /** The agenda's days on screen, or null when it is not open. */
  range?: { from: string; to: string } | null;
  /** The days to underline, `YYYY-MM-DD`: those with an event on them. */
  eventDays: string[];
}) {
  let host!: HTMLDivElement;
  const cal = new PrimaveraMiniCal({ weekStart: 1 });

  createEffect(
    () => props.markedDay ?? null,
    (day) => cal.setMarkedDay(day ? parseLocalDateParts(day) : null),
  );
  // The calendar's range ends the day after its last day.
  createEffect(
    () => ({ from: props.range?.from ?? null, to: props.range?.to ?? null }),
    ({ from, to }) => {
      const start = from ? parseLocalDateParts(from) : null;
      const last = to ? parseLocalDateParts(to) : null;
      if (!start || !last) return cal.setRange(null);
      const end = new Date(last.getFullYear(), last.getMonth(), last.getDate() + 1);
      cal.setRange({ start, end });
    },
  );
  // Joined, so an item edit that moves no event redraws nothing.
  createEffect(
    () => props.eventDays.join(" "),
    (days) =>
      cal.setEventDays(
        days
          .split(" ")
          .map(parseLocalDateParts)
          .filter((d) => d !== null),
      ),
  );
  mountMiniCal(cal, () => host, (day) => props.onPickDay(localDateStamp(day)));

  return <div class="mini-calendar" ref={host} />;
}
