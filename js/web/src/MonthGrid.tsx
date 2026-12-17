// The month grid of the date pickers (`CalendarPicker.tsx`; the
// sidebar's mini calendar used it until 2026-12-17, and the props only
// it passed are still here): month header with
// ‹ / › paging (or up / down chevrons grouped on the right, `navRight`),
// two-letter weekday headings, day cells with adjacent months' spill-over
// days dimmed but live, and today's week banded. Owns no surface and no
// value semantics: the host says what is selected and what a pick does.
//
// Headless and in house (it replaced corvu's `@corvu/calendar`, which
// has no Solid 2 release), keeping that library's markup and keys: weeks
// start on Monday, one cell in the grid is tabbable (the focused day),
// arrow keys move it by a day or a week, Home / End to the week's ends,
// PageUp / PageDown by a month (with Shift a year), paging the month when
// the focused day leaves it. Disabled days are skipped over.

import { createMemo, createSignal, createUniqueId, flush, For, Show, untrack } from "solid-js";
import { localDateStamp, nowMs, todayStamp } from "./format.tsx";
import { useAppI18n } from "./i18n.tsx";

const isSameDay = (a: Date | null, b: Date | null): boolean =>
  !!a &&
  !!b &&
  a.getDate() === b.getDate() &&
  a.getMonth() === b.getMonth() &&
  a.getFullYear() === b.getFullYear();

/** `date` moved by whole years, months, days; a month step clamps the
 *  day to the target month's length (31 Jan + 1 month is 28 / 29 Feb). */
const modifyDate = (
  date: Date,
  by: { year?: number; month?: number; day?: number },
): Date => {
  const year = date.getFullYear() + (by.year ?? 0);
  const month = date.getMonth() + (by.month ?? 0);
  let day = date.getDate() + (by.day ?? 0);
  if (by.month) day = Math.min(new Date(year, month + 1, 0).getDate(), day);
  return new Date(year, month, day);
};

/** The next day `by` away that is not disabled, stepping on by `by`
 *  over disabled ones (unless `retry` is off), at most a year of steps. */
const nextEnabled = (
  date: Date,
  by: { year?: number; month?: number; day?: number },
  disabled: (d: Date) => boolean,
  retry = true,
): Date | null => {
  let d = date;
  for (let i = 0; i <= 365; i++) {
    d = modifyDate(d, by);
    if (!disabled(d)) return d;
    if (!retry) return null;
  }
  return null;
};

/** The day nearest `start` in its month that is not disabled (`start`
 *  itself when every day is). */
const availableDayInMonth = (start: Date, disabled: (d: Date) => boolean): Date => {
  const y = start.getFullYear();
  const mo = start.getMonth();
  const last = new Date(y, mo + 1, 0).getDate();
  const day = start.getDate();
  for (let shift = 0; shift <= Math.max(day - 1, last - day); shift++) {
    for (const d of [day + shift, day - shift]) {
      if (d < 1 || d > last) continue;
      const at = new Date(y, mo, d);
      if (!disabled(at)) return at;
    }
  }
  return new Date(y, mo, day);
};

const sameMonth = (a: Date, b: Date) =>
  a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth();

/** Monday. */
const START_OF_WEEK = 1;

export function MonthGrid(props: {
  /** The selected day, or null for none. */
  value: Date | null;
  /** The month shown (any day in it). */
  month: Date;
  onMonthChange: (month: Date) => void;
  /** A day clicked; null when it was the selected day (a
   *  deselect), which the pickers treat as "close, change nothing". */
  onPick: (day: Date | null) => void;
  /** Days drawn but inert (dimmed). */
  disabled?: (day: Date) => boolean;
  /** `YYYY-MM-DD` of a day to mark softly (a suggestion under the
   *  cursor), or null. */
  previewDay?: string | null;
  /** `YYYY-MM-DD` of a day to mark as related without selecting it
   *  (the mini calendar's: the shown item's date), or null. */
  markedDay?: string | null;
  /** Days to shade as one band, `YYYY-MM-DD` inclusive (the mini
   *  calendar's: the agenda's days on screen), or null. While set,
   *  today's week is not banded. */
  range?: { from: string; to: string } | null;
  /** Always draw six weeks (the extra filled from the next month), so
   *  the grid keeps one height as the months page by. */
  fixedWeeks?: boolean;
  /** Month in the header as three letters ("Nov 2026") rather than in
   *  full, for a narrow host. */
  shortMonth?: boolean;
  /** Month label on the left with both paging buttons grouped on the
   *  right as up / down chevrons (previous / next), rather than ‹ / ›
   *  either side of the label. */
  navRight?: boolean;
  /** With `navRight`: a "Today" button (Radix reset icon) beside the month label, shown
   *  while another month is paged in, that pages back to this month. */
  todayButton?: boolean;
}) {
  const { m, locale } = useAppI18n();
  const today = createMemo(() => todayStamp(nowMs()));

  const monthLabelFmt = createMemo(
    () => new Intl.DateTimeFormat(locale(), { month: "long", year: "numeric" }),
  );
  // Three letters by grapheme off the short form: some locales' short
  // month is four ("sept") or carries a period ("nov.").
  const shortMonthFmt = createMemo(
    () => new Intl.DateTimeFormat(locale(), { month: "short", year: "numeric" }),
  );
  const monthLabel = (d: Date) => {
    if (!props.shortMonth) return monthLabelFmt().format(d);
    return shortMonthFmt()
      .formatToParts(d)
      .map((p) =>
        p.type === "month"
          ? Array.from(p.value.replace(/\./g, "")).slice(0, 3).join("")
          : p.value,
      )
      .join("");
  };
  // Two-letter day headings (Mo, Tu). Intl only offers three letters
  // ("short") or one ("narrow"), so trim the short form by grapheme; the
  // full name rides along as the cell's `abbr` for assistive tech.
  const weekdayFmt = createMemo(
    () => new Intl.DateTimeFormat(locale(), { weekday: "short" }),
  );
  const weekdayLongFmt = createMemo(
    () => new Intl.DateTimeFormat(locale(), { weekday: "long" }),
  );
  const isThisMonth = (d: Date) => {
    const now = new Date(nowMs());
    return d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth();
  };
  // Day keys order as strings. Start and end round the band's ends.
  const rangeAttrs = (stamp: string) => {
    const r = props.range;
    if (!r || stamp < r.from || stamp > r.to) return {};
    return {
      "data-in-range": "",
      "data-range-start": stamp === r.from ? "" : undefined,
      "data-range-end": stamp === r.to ? "" : undefined,
    };
  };
  const weekdayHeading = (d: Date) =>
    Array.from(weekdayFmt().format(d)).slice(0, 2).join("");

  const isDisabled = (day: Date) => props.disabled?.(day) ?? false;
  // A week's days from Monday (5 Jan 1970 was one), for the headings.
  const weekdays = Array.from(
    { length: 7 },
    (_, i) => new Date(1970, 0, ((i + START_OF_WEEK) % 7) + 4),
  );
  // The month's weeks, the first and last filled from the months either
  // side; six of them under `fixedWeeks`.
  const weeks = createMemo(() => {
    const month = props.month;
    const first = new Date(month.getFullYear(), month.getMonth(), 1);
    const last = new Date(month.getFullYear(), month.getMonth() + 1, 0);
    const before = (first.getDay() - START_OF_WEEK + 7) % 7;
    const count = props.fixedWeeks ? 6 : Math.ceil((last.getDate() + before) / 7);
    const out: Date[][] = [];
    for (let w = 0; w < count; w++) {
      const week: Date[] = [];
      for (let d = 0; d < 7; d++) {
        week.push(new Date(first.getFullYear(), first.getMonth(), 1 - before + w * 7 + d));
      }
      out.push(week);
    }
    return out;
  });

  // The tabbable day, which the arrow keys move: today to start with
  // (nearest in its month to it when today is disabled), carried into a
  // month the paging buttons turn to.
  const [focusedDay, setFocusedDay] = createSignal(
    // A one-time seed (untracked on purpose): from here on the keys,
    // clicks and paging move it.
    untrack(() => availableDayInMonth(new Date(nowMs()), isDisabled)),
  );
  const labelId = createUniqueId();
  let table: HTMLTableElement | undefined;

  // A paging button: the month and, when the focused day is not in it,
  // that day of the month in the new one (clamped, disabled days skipped).
  const page = (by: number) => {
    const next = modifyDate(props.month, { month: by });
    props.onMonthChange(next);
    const f = focusedDay();
    if (!sameMonth(f, next)) {
      const day = Math.min(f.getDate(), new Date(next.getFullYear(), next.getMonth() + 1, 0).getDate());
      setFocusedDay(
        availableDayInMonth(new Date(next.getFullYear(), next.getMonth(), day), isDisabled),
      );
    }
  };
  // Move the focused day, paging to its month when it leaves the one
  // shown. Returns false for a disabled day, which stays put.
  const moveFocus = (day: Date): boolean => {
    if (isDisabled(day)) return false;
    setFocusedDay(day);
    const month = props.month;
    if (!sameMonth(day, month)) {
      props.onMonthChange(new Date(day.getFullYear(), day.getMonth()));
    }
    return true;
  };
  const select = (day: Date) => {
    moveFocus(day);
    // A click on the selected day deselects it.
    props.onPick(isSameDay(day, props.value) ? null : day);
  };
  const onCellKeyDown = (e: KeyboardEvent, day: Date) => {
    let by: { year?: number; month?: number; day?: number } | null = null;
    let retry = true;
    switch (e.key) {
      case "ArrowLeft":
        by = { day: -1 };
        break;
      case "ArrowRight":
        by = { day: 1 };
        break;
      case "ArrowUp":
        by = { day: -7 };
        break;
      case "ArrowDown":
        by = { day: 7 };
        break;
      case "Home":
        by = { day: -((day.getDay() - START_OF_WEEK + 7) % 7) };
        retry = false;
        break;
      case "End":
        by = { day: (START_OF_WEEK + 6 - day.getDay() + 7) % 7 };
        retry = false;
        break;
      case "PageUp":
        by = e.shiftKey ? { year: -1 } : { month: -1 };
        break;
      case "PageDown":
        by = e.shiftKey ? { year: 1 } : { month: 1 };
        break;
      default:
        return;
    }
    e.preventDefault();
    const next = nextEnabled(day, by, isDisabled, retry);
    if (!next || !moveFocus(next)) return;
    // The host pages the month on our say-so: draw it now, then focus
    // the day's cell in the grid as it stands.
    flush();
    const i = weeks().flat().findIndex((d) => isSameDay(d, next));
    if (i >= 0) table?.querySelectorAll<HTMLElement>("button")[i]?.focus();
  };

  const label = () => (
    <h2 id={labelId} class="calendar-label" aria-live="polite">
      {monthLabel(props.month)}
    </h2>
  );

  return (
    <>
      <div class="calendar-header" data-nav-right={props.navRight ? "" : undefined}>
        <Show
          when={props.navRight}
          fallback={
            <>
              <button
                type="button"
                class="calendar-nav"
                aria-label={m().calendar.prevMonth}
                onClick={() => page(-1)}
              >
                ‹
              </button>
              {label()}
              <button
                type="button"
                class="calendar-nav"
                aria-label={m().calendar.nextMonth}
                onClick={() => page(1)}
              >
                ›
              </button>
            </>
          }
        >
          <div class="calendar-label-group">
            {label()}
            <Show when={props.todayButton && !isThisMonth(props.month)}>
              <button
                type="button"
                class="calendar-today"
                aria-label={m().calendar.today}
                title={m().calendar.today}
                onClick={() => props.onMonthChange(new Date(nowMs()))}
              >
                <ResetIcon />
              </button>
            </Show>
          </div>
          <div class="calendar-nav-group">
            <button
              type="button"
              class="calendar-nav"
              aria-label={m().calendar.prevMonth}
              onClick={() => page(-1)}
            >
              <Chevron up />
            </button>
            <button
              type="button"
              class="calendar-nav"
              aria-label={m().calendar.nextMonth}
              onClick={() => page(1)}
            >
              <Chevron />
            </button>
          </div>
        </Show>
      </div>
      <table ref={table} class="calendar-table" role="grid" aria-labelledby={labelId}>
        <thead>
          <tr>
            <For each={weekdays}>
              {(weekday) => (
                <th
                  scope="col"
                  class="calendar-headcell"
                  abbr={weekdayLongFmt().format(weekday)}
                >
                  {weekdayHeading(weekday)}
                </th>
              )}
            </For>
          </tr>
        </thead>
        <tbody>
          <For each={weeks()}>
            {(week) => (
              <tr
                // Today's week band gives way to a range band: the
                // two would read as one.
                data-current-week={
                  !props.range &&
                  week.some((day) => localDateStamp(day) === today())
                    ? ""
                    : undefined
                }
              >
                <For each={week}>
                  {(day) => (
                    <td
                      role="presentation"
                      class="calendar-cell"
                      {...rangeAttrs(localDateStamp(day))}
                    >
                      <button
                        type="button"
                        class="calendar-cell-trigger"
                        role="gridcell"
                        // Adjacent months' spill-over days are real dates:
                        // pickable, just dimmed (see data-outside).
                        disabled={isDisabled(day)}
                        tabindex={isSameDay(focusedDay(), day) ? 0 : -1}
                        aria-selected={
                          isSameDay(day, props.value)
                            ? "true"
                            : isDisabled(day)
                              ? undefined
                              : "false"
                        }
                        aria-disabled={isDisabled(day) ? "true" : undefined}
                        data-selected={isSameDay(day, props.value) ? "" : undefined}
                        data-disabled={isDisabled(day) ? "" : undefined}
                        data-today={localDateStamp(day) === today() ? "" : undefined}
                        data-preview={
                          localDateStamp(day) === props.previewDay ? "" : undefined
                        }
                        data-marked={
                          localDateStamp(day) === props.markedDay ? "" : undefined
                        }
                        data-outside={
                          day.getMonth() !== props.month.getMonth() ? "" : undefined
                        }
                        onClick={() => select(day)}
                        onKeyDown={(e) => onCellKeyDown(e, day)}
                      >
                        {day.getDate()}
                      </button>
                    </td>
                  )}
                </For>
              </tr>
            )}
          </For>
        </tbody>
      </table>
    </>
  );
}

/** A small stroked chevron, pointing down unless `up`. */
function Chevron(props: { up?: boolean }) {
  return (
    <svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true">
      <path
        d={props.up ? "M2 6.5 5 3.5 8 6.5" : "M2 3.5 5 6.5 8 3.5"}
        fill="none"
        stroke="currentColor"
        stroke-width="1.5"
        stroke-linecap="round"
        stroke-linejoin="round"
      />
    </svg>
  );
}

/** Radix Icons' `reset` (MIT): a return arrow. */
function ResetIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 15 15" fill="none" aria-hidden="true">
      <path
        d="M4.85355 2.14645C5.04882 2.34171 5.04882 2.65829 4.85355 2.85355L3.70711 4H9C11.4853 4 13.5 6.01472 13.5 8.5C13.5 10.9853 11.4853 13 9 13H5C4.72386 13 4.5 12.7761 4.5 12.5C4.5 12.2239 4.72386 12 5 12H9C10.933 12 12.5 10.433 12.5 8.5C12.5 6.567 10.933 5 9 5H3.70711L4.85355 6.14645C5.04882 6.34171 5.04882 6.65829 4.85355 6.85355C4.65829 7.04882 4.34171 7.04882 4.14645 6.85355L2.14645 4.85355C1.95118 4.65829 1.95118 4.34171 2.14645 4.14645L4.14645 2.14645C4.34171 1.95118 4.65829 1.95118 4.85355 2.14645Z"
        fill="currentColor"
        fill-rule="evenodd"
        clip-rule="evenodd"
      />
    </svg>
  );
}
