// A repeat rule in words, for the repeat row and its menu
// (`RepeatField.tsx`, `RepeatCustom.tsx`). What a rule leaves out (its
// weekday or its date) is named off the event's own `when`.

import { addDaysToStamp, parseLocalDateParts, whenDay } from "./format.tsx";
import type { Messages } from "./i18n.tsx";
import { readRepeat, WEEKDAYS_RULE, type Repeat, type RepeatRule } from "./repeat.ts";

/** A weekday's name, from Monday (0). */
export const weekdayName = (
  weekday: number,
  locale: string,
  style: "long" | "short" | "narrow" = "long",
): string =>
  // 1 January 2024 was a Monday.
  new Intl.DateTimeFormat(locale, { weekday: style }).format(new Date(2024, 0, 1 + weekday));

/** The day a monthly or yearly rule falls on ("on the second Tuesday"),
 *  an event's on `day`. */
export function monthDayLabel(
  r: Pick<Repeat, "unit" | "on" | "month">,
  day: string,
  m: Messages["repeat"],
  locale: string,
): string {
  const date = parseLocalDateParts(day) ?? new Date();
  if (!r.on) {
    return r.unit === "month"
      ? m.onDate(date.getDate())
      : m.onYearDate(
          new Intl.DateTimeFormat(locale, { day: "numeric", month: "long" }).format(date),
        );
  }
  const weekday = weekdayName(r.on.weekday, locale);
  if (r.unit === "month") return m.onNth(r.on.nth, weekday);
  const month = new Intl.DateTimeFormat(locale, { month: "long" }).format(
    new Date(2024, (r.month ?? date.getMonth() + 1) - 1, 1),
  );
  return m.onNthOf(r.on.nth, weekday, month);
}

export const untilLabel = (day: string, locale: string): string =>
  new Intl.DateTimeFormat(locale, { day: "numeric", month: "short", year: "numeric" }).format(
    parseLocalDateParts(day) ?? new Date(),
  );

/** The whole rule: "Every 2 weeks on Mon and Wed, until 30 Jun 2027". */
export function repeatLabel(
  rule: RepeatRule | null,
  when: string,
  m: Messages["repeat"],
  locale: string,
): string {
  const r = rule && readRepeat(rule);
  if (!r) return m.never;
  if (rule === WEEKDAYS_RULE) return m.weekdays;
  const day = whenDay(when);
  let out = m.every(r.unit, r.interval);
  if (r.unit === "week") {
    const days = r.days ?? [((parseLocalDateParts(day) ?? new Date()).getDay() + 6) % 7];
    const names = days.map((d) => weekdayName(d, locale, days.length > 1 ? "short" : "long"));
    out = m.join(out, m.onDays(new Intl.ListFormat(locale).format(names)));
  } else if (r.unit !== "day") {
    out = m.join(out, monthDayLabel(r, day, m, locale));
  }
  if (r.count) return m.count(out, r.count);
  return r.until ? m.until(out, untilLabel(r.until, locale)) : out;
}

/** The weekdays of its month `day` can be named by: the first to fourth
 *  of its weekday, and the last. */
export function monthWeekdays(day: string): { nth: number; weekday: number }[] {
  const date = parseLocalDateParts(day);
  if (!date) return [];
  const weekday = (date.getDay() + 6) % 7;
  const nth = Math.ceil(date.getDate() / 7);
  const last = addDaysToStamp(day, 7).slice(0, 7) !== day.slice(0, 7);
  return [...(nth <= 4 ? [nth] : []), ...(last ? [-1] : [])].map((n) => ({ nth: n, weekday }));
}
