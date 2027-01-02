// Repeating events (`spec/events-plan.md` "Repeating events"): the rules
// an event can repeat by, and the days a rule puts it on. One item is
// stored and nothing is written per occurrence, so every view works them
// out from the item's `when` and its rule. The agenda reads them here;
// the week grid has its own expansion (`@primavera-ui/cal`), which
// `calSeries` feeds and this one agrees with, as does the engine's
// (`crates/api/src/repeat.rs`). The event begins at its `when`, or on the first
// day after it the rule names; a month without the rule's date is
// skipped.

import type { Recurrence } from "@primavera-ui/cal";
import { addDaysToStamp, calendarDayDiff, parseLocalDateParts, whenDay } from "./format.tsx";

/** A rule as stored: an `RRULE` body `readRepeat` knows. */
export type RepeatRule = `FREQ=${string}`;

/** The rules the menu offers by name. Weekly and monthly take their day
 *  from the `when`. Any other rule is a custom one. */
export const REPEAT_RULES = [
  "FREQ=DAILY",
  "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR",
  "FREQ=WEEKLY",
  "FREQ=MONTHLY",
] as const satisfies readonly RepeatRule[];

export const WEEKDAYS_RULE: RepeatRule = "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR";

export const MAX_REPEAT_INTERVAL = 99;
export const MAX_REPEAT_COUNT = 999;

export type RepeatUnit = "day" | "week" | "month" | "year";

/** The first to fourth, or the last (-1), of a weekday in a month.
 *  Weekdays count from Monday (0) throughout. */
export type NthWeekday = { nth: number; weekday: number };

/** A rule taken apart, the core's `Repeat`. What it leaves out is read
 *  off the event's `when`. */
export interface Repeat {
  unit: RepeatUnit;
  /** Every this many units, counted from the `when`'s own. */
  interval: number;
  /** Weekly: the days it falls on, in order; else the start's own. */
  days?: number[];
  /** Monthly and yearly: a weekday of the month; else the start's date. */
  on?: NthWeekday;
  /** The month (1 to 12) of a yearly `on`. */
  month?: number;
  /** The last day an occurrence may start on (`YYYY-MM-DD`). */
  until?: string;
  /** Ends after this many occurrences, counted from the first. Never
   *  beside `until`. */
  count?: number;
}

const FREQ = { day: "DAILY", week: "WEEKLY", month: "MONTHLY", year: "YEARLY" } as const;
const CODES = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"] as const;
const CAL_DAYS = ["mo", "tu", "we", "th", "fr", "sa", "su"] as const;

/** The one spelling of a rule, as stored. */
export function writeRepeat(r: Repeat): RepeatRule {
  let out: RepeatRule = `FREQ=${FREQ[r.unit]}`;
  if (r.interval !== 1) out += `;INTERVAL=${r.interval}`;
  if (r.days) out += `;BYDAY=${r.days.map((d) => CODES[d]).join()}`;
  if (r.month) out += `;BYMONTH=${r.month}`;
  if (r.on) out += `;BYDAY=${r.on.nth}${CODES[r.on.weekday]}`;
  if (r.until) out += `;UNTIL=${r.until.replaceAll("-", "")}`;
  if (r.count) out += `;COUNT=${r.count}`;
  return out as RepeatRule;
}

/** The rule for a draft: what it says about the event's own day is left
 *  out, so that the rule follows the event when its date moves. */
export function draftRule(draft: Repeat, day: string): RepeatRule {
  const own = ((parseLocalDateParts(day)?.getDay() ?? 1) + 6) % 7;
  const r: Repeat = { unit: draft.unit, interval: draft.interval };
  if (draft.until) r.until = draft.until;
  else if (draft.count) r.count = draft.count;
  if (r.unit === "week" && draft.days?.length && draft.days.join() !== String(own)) {
    r.days = [...draft.days].sort((a, b) => a - b);
  }
  if ((r.unit === "month" || r.unit === "year") && draft.on) {
    r.on = draft.on;
    if (r.unit === "year") r.month = draft.month ?? Number(day.slice(5, 7));
  }
  return writeRepeat(r);
}

const RULE =
  /^FREQ=(DAILY|WEEKLY|MONTHLY|YEARLY)(?:;INTERVAL=(\d{1,2}))?(?:;BYMONTH=(\d{1,2}))?(?:;BYDAY=([-\w,]+))?(?:;UNTIL=(\d{4})(\d\d)(\d\d)|;COUNT=(\d{1,3}))?$/;
const NTH = /^(-1|[1-4])([A-Z]{2})$/;

/** The rule taken apart, or undefined for one this build does not know,
 *  another spelling of a known one included. */
export function readRepeat(rule: string): Repeat | undefined {
  const match = RULE.exec(rule);
  if (!match) return undefined;
  const [, freq, interval, month, byDay, y, m, d, count] = match;
  const unit = (Object.keys(FREQ) as RepeatUnit[]).find((u) => FREQ[u] === freq)!;
  const r: Repeat = { unit, interval: interval ? Number(interval) : 1 };
  if (r.interval < 1) return undefined;
  const weekday = (code: string) => CODES.indexOf(code as (typeof CODES)[number]);
  if (byDay && unit === "week") {
    r.days = [...new Set(byDay.split(",").map(weekday))].sort((a, b) => a - b);
    if (r.days[0] === -1) return undefined;
  } else if (byDay) {
    const nth = NTH.exec(byDay);
    if (!nth || unit === "day" || weekday(nth[2]!) < 0) return undefined;
    r.on = { nth: Number(nth[1]), weekday: weekday(nth[2]!) };
  }
  // A weekday of the year's month needs the month, and nothing else does.
  if (!!month !== (unit === "year" && !!r.on)) return undefined;
  if (month) {
    r.month = Number(month);
    if (r.month < 1 || r.month > 12) return undefined;
  }
  if (y) {
    r.until = `${y}-${m}-${d}`;
    if (addDaysToStamp(r.until, 0) !== r.until) return undefined;
  }
  if (count) r.count = Number(count);
  return writeRepeat(r) === rule ? r : undefined;
}

/** A stored or pasted rule, or undefined for one this build does not
 *  know. */
export const parseRepeat = (rule: unknown): RepeatRule | undefined =>
  typeof rule === "string" && readRepeat(rule) ? (rule as RepeatRule) : undefined;

/** The rule names its weekdays rather than reading its day off the
 *  `when`, so moving an occurrence to another day does not move it. */
export const namesWeekdays = (rule: RepeatRule): boolean => rule.includes("BYDAY=");

const pad = (n: number, width = 2): string => String(n).padStart(width, "0");

const weekdayOf = (stamp: string): number => (parseLocalDateParts(stamp)!.getDay() + 6) % 7;

/** The year and month (0 to 11) `n` months after `stamp`'s. */
function monthFrom(stamp: string, n: number): { year: number; month: number } {
  const months = Number(stamp.slice(0, 4)) * 12 + Number(stamp.slice(5, 7)) - 1 + n;
  return { year: Math.floor(months / 12), month: months % 12 };
}

/** `date` of the month `n` months after `stamp`'s, or null when that
 *  month has no such date. */
function dateInMonth(stamp: string, n: number, date: number): string | null {
  const { year, month } = monthFrom(stamp, n);
  const last = new Date(Date.UTC(year, month + 1, 0)).getUTCDate();
  return date > last ? null : `${pad(year, 4)}-${pad(month + 1)}-${pad(date)}`;
}

/** The day `on` names in the month `n` months after `stamp`'s. */
function nthInMonth(stamp: string, n: number, on: NthWeekday): string {
  const { year, month } = monthFrom(stamp, n);
  const length = new Date(Date.UTC(year, month + 1, 0)).getUTCDate();
  const first = (new Date(Date.UTC(year, month, 1)).getUTCDay() + 6) % 7;
  let date = 1 + ((on.weekday - first + 7) % 7);
  if (on.nth > 0) date += 7 * (on.nth - 1);
  else while (date + 7 <= length) date += 7;
  return `${pad(year, 4)}-${pad(month + 1)}-${pad(date)}`;
}

const monthsBetween = (from: string, to: string): number =>
  (Number(to.slice(0, 4)) - Number(from.slice(0, 4))) * 12 +
  Number(to.slice(5, 7)) -
  Number(from.slice(5, 7));

const daysBetween = (from: string, to: string): number =>
  calendarDayDiff(parseLocalDateParts(to)!, parseLocalDateParts(from)!);

/** Days no calendar reaches, and no stamp: where working a rule out
 *  stops. */
const LAST_YEAR = 9999;

/** The days the rule falls on from `from`, in order, its end left aside.
 *  None is before `start`. */
function* endless(start: string, r: Repeat, from: string): Generator<string> {
  if (from < start) from = start;
  if (r.unit === "month" || r.unit === "year") {
    const step = r.unit === "year" ? 12 * r.interval : r.interval;
    const base = r.month ? `${start.slice(0, 4)}-${pad(r.month)}-01` : start;
    const date = Number(start.slice(8, 10));
    for (let n = Math.floor(Math.max(0, monthsBetween(base, from)) / step) * step; ; n += step) {
      if (monthFrom(base, n).year > LAST_YEAR) return;
      const day = r.on ? nthInMonth(base, n, r.on) : dateInMonth(base, n, date);
      if (day !== null && day >= from) yield day;
    }
  }
  const step = r.unit === "week" ? 7 * r.interval : r.interval;
  // Named weekdays count from the Monday of the start's week.
  const base = r.days ? addDaysToStamp(start, -weekdayOf(start)) : start;
  const offsets = r.days ?? [0];
  for (let n = Math.floor(daysBetween(base, from) / step) * step; ; n += step) {
    for (const offset of offsets) {
      const day = addDaysToStamp(base, n + offset);
      if (day.length > 10) return;
      if (day >= from) yield day;
    }
  }
}

/** The days an occurrence starts on from `from`, in order. The first
 *  occurrence always happens, whatever the rule's end, so that no event
 *  is on no day. */
function* occurrences(start: string, r: Repeat, from: string): Generator<string> {
  const last = lastDay(start, r);
  for (const day of endless(start, r, from)) {
    if (last !== null && day > last) return;
    yield day;
  }
}

/** The last day an occurrence may start on, or null without an end (or
 *  with one past the last year). */
function lastDay(start: string, r: Repeat): string | null {
  if (r.until) {
    const first = firstDay(start, r);
    return r.until > first ? r.until : first;
  }
  if (!r.count) return null;
  let n = 0;
  for (const day of endless(start, r, start)) if (++n === r.count) return day;
  return null;
}

const firstDay = (start: string, r: Repeat): string => endless(start, r, start).next().value ?? start;

/** The days from `from` to `to` (inclusive, `YYYY-MM-DD`) an occurrence
 *  starts on, in order. None is before the `when` itself. */
export function occurrenceDays(
  when: string,
  rule: RepeatRule,
  from: string,
  to: string,
): string[] {
  const out: string[] = [];
  for (const day of occurrences(whenDay(when), readRepeat(rule)!, from)) {
    if (day > to) break;
    out.push(day);
  }
  return out;
}

/** The `when` of the first occurrence starting on or after `day`, or
 *  null once the repeat has ended. */
export function nextOccurrence(when: string, rule: RepeatRule, day: string): string | null {
  const next = occurrences(whenDay(when), readRepeat(rule)!, day).next().value;
  return next ? next + when.slice(10) : null;
}

/** The occurrence to show for the event's date, as a `when`: the next
 *  from `today` on, or the last of a repeat that has ended. */
export function shownOccurrence(when: string, rule: RepeatRule, today: string): string {
  const next = nextOccurrence(when, rule, today);
  if (next !== null) return next;
  let last = whenDay(when);
  for (const day of occurrences(last, readRepeat(rule)!, last)) last = day;
  return last + when.slice(10);
}

/** The series as the week grid takes it: the day it starts on and its
 *  recurrence. The grid reads the weekday of a monthly or yearly rule off
 *  the start, so the start given is the first occurrence. */
export function calSeries(when: string, rule: RepeatRule): { day: string; recurrence: Recurrence } {
  const r = readRepeat(rule)!;
  const day = firstDay(whenDay(when), r);
  const until = r.until && parseLocalDateParts(r.until > day ? r.until : day);
  const base = { interval: r.interval, ...(until ? { until } : {}), ...(r.count ? { count: r.count } : {}) };
  const by = r.on && { by: r.on.nth < 0 ? ("lastWeekday" as const) : ("weekday" as const) };
  switch (r.unit) {
    case "day":
      return { day, recurrence: { freq: "daily", ...base } };
    case "week":
      return {
        day,
        recurrence: {
          freq: "weekly",
          ...base,
          ...(r.days ? { byDay: r.days.map((d) => CAL_DAYS[d]!) } : {}),
        },
      };
    case "month":
      return { day, recurrence: { freq: "monthly", ...base, ...by } };
    case "year":
      return { day, recurrence: { freq: "yearly", ...base, ...by } };
  }
}

/** The series' `when` once its occurrence on `from` is moved to `to`:
 *  the whole series moves, its first day by as much. A rule that names
 *  its weekdays stays on them, so a move to another day leaves it be;
 *  one on a date takes the date it was dropped on. The rule's end
 *  day stays where it is, a count is from the new first day, and the
 *  clock time is kept. */
export function moveSeries(when: string, rule: RepeatRule, from: string, to: string): string {
  if (from === to || namesWeekdays(rule)) return when;
  const start = whenDay(when);
  const time = when.slice(10);
  const { unit, interval } = readRepeat(rule)!;
  if (unit === "day" || unit === "week") {
    return addDaysToStamp(start, daysBetween(from, to)) + time;
  }
  const date = Number(to.slice(8, 10));
  const step = unit === "year" ? 12 * interval : interval;
  // The first month of the series to have the date: `to` is in one that
  // does.
  const reach = monthsBetween(start, to);
  for (let n = monthsBetween(from, to); n <= reach; n += step) {
    const day = dateInMonth(start, n, date);
    if (day !== null) return day + time;
  }
  return when;
}
