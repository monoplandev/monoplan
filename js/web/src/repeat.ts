// Repeating events (`spec/events-plan.md` "Repeating events"): the rules
// an event can repeat by, and the days a rule puts it on. One item is
// stored and nothing is written per occurrence, so every view works them
// out from the item's `when` and its rule. The agenda reads them here;
// the week grid has its own expansion (`@primavera-ui/cal`), which
// `calRecurrence` feeds and this one agrees with: a monthly event skips
// a month without its date, and a weekday event starting on a weekend
// first falls on the Monday after.

import type { Recurrence } from "@primavera-ui/cal";
import { addDaysToStamp, calendarDayDiff, parseLocalDateParts, whenDay } from "./format.tsx";

/** The rules the picker offers, as stored: `RRULE` bodies, the core's
 *  `Repeat`. Weekly and monthly take their day from the `when`. */
export const REPEAT_RULES = [
  "FREQ=DAILY",
  "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR",
  "FREQ=WEEKLY",
  "FREQ=MONTHLY",
] as const;
export type RepeatRule = (typeof REPEAT_RULES)[number];

export const WEEKDAYS_RULE: RepeatRule = "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR";

/** A stored or pasted rule, or undefined for one this build does not
 *  know. */
export const parseRepeat = (rule: unknown): RepeatRule | undefined =>
  REPEAT_RULES.find((r) => r === rule);

/** The rule as the week grid takes it. */
export function calRecurrence(rule: RepeatRule): Recurrence {
  switch (rule) {
    case "FREQ=DAILY":
      return { freq: "daily" };
    case "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR":
      return { freq: "weekly", byDay: ["mo", "tu", "we", "th", "fr"] };
    case "FREQ=WEEKLY":
      return { freq: "weekly" };
    case "FREQ=MONTHLY":
      return { freq: "monthly" };
  }
}

const pad = (n: number, width = 2): string => String(n).padStart(width, "0");

/** `date` of the month `n` months after `stamp`'s, or null when that
 *  month has no such date. */
function dateInMonth(stamp: string, n: number, date: number): string | null {
  const [y, m] = stamp.split("-").map(Number);
  const months = y! * 12 + (m! - 1) + n;
  const year = Math.floor(months / 12);
  const month = (months % 12) + 1;
  const last = new Date(Date.UTC(year, month, 0)).getUTCDate();
  return date > last ? null : `${pad(year, 4)}-${pad(month)}-${pad(date)}`;
}

const monthsBetween = (from: string, to: string): number =>
  (Number(to.slice(0, 4)) - Number(from.slice(0, 4))) * 12 +
  Number(to.slice(5, 7)) -
  Number(from.slice(5, 7));

const daysBetween = (from: string, to: string): number =>
  calendarDayDiff(parseLocalDateParts(to)!, parseLocalDateParts(from)!);

const isWeekend = (stamp: string): boolean => {
  const day = parseLocalDateParts(stamp)!.getDay();
  return day === 0 || day === 6;
};

/** The days from `from` to `to` (inclusive, `YYYY-MM-DD`) an occurrence
 *  starts on, in order. None is before the `when` itself. */
export function occurrenceDays(
  when: string,
  rule: RepeatRule,
  from: string,
  to: string,
): string[] {
  const start = whenDay(when);
  const out: string[] = [];
  if (rule === "FREQ=MONTHLY") {
    const date = Number(start.slice(8, 10));
    const last = monthsBetween(start, to);
    for (let n = Math.max(0, monthsBetween(start, from)); n <= last; n++) {
      const day = dateInMonth(start, n, date);
      if (day !== null && day >= from && day <= to) out.push(day);
    }
    return out;
  }
  const step = rule === "FREQ=WEEKLY" ? 7 : 1;
  const ahead = from > start ? daysBetween(start, from) : 0;
  for (
    let day = addDaysToStamp(start, Math.ceil(ahead / step) * step);
    day <= to;
    day = addDaysToStamp(day, step)
  ) {
    if (rule !== WEEKDAYS_RULE || !isWeekend(day)) out.push(day);
  }
  return out;
}

/** The longest wait between two occurrences of any rule: a monthly event
 *  on the 31st across a month without one. */
const MAX_GAP_DAYS = 62;

/** The `when` of the first occurrence starting on or after `day`. */
export function nextOccurrence(when: string, rule: RepeatRule, day: string): string {
  const start = whenDay(when);
  const from = day > start ? day : start;
  const next = occurrenceDays(when, rule, from, addDaysToStamp(from, MAX_GAP_DAYS))[0];
  return (next ?? start) + when.slice(10);
}

/** The series' `when` once its occurrence on `from` is moved to `to`:
 *  the whole series moves, its first day by as much. A weekday event
 *  stays on weekdays, so a move to another day leaves it be; a monthly
 *  one takes the date it was dropped on. The clock time is kept. */
export function moveSeries(when: string, rule: RepeatRule, from: string, to: string): string {
  if (from === to || rule === WEEKDAYS_RULE) return when;
  const start = whenDay(when);
  const time = when.slice(10);
  if (rule === "FREQ=MONTHLY") {
    const date = Number(to.slice(8, 10));
    // The next month has the date when this one does not (31 days never
    // miss twice running).
    const n = monthsBetween(from, to);
    const day = dateInMonth(start, n, date) ?? dateInMonth(start, n + 1, date);
    return (day ?? start) + time;
  }
  return addDaysToStamp(start, daysBetween(from, to)) + time;
}
