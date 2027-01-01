// Repeating events (`spec/events-plan.md` "Repeating events"): the days
// each rule falls on, agreement with the week grid's own expansion, a
// series moved by one of its occurrences, and the agenda's rows.

import { describe, expect, test } from "bun:test";
import { EventDB } from "@primavera-ui/cal";

import {
  attentionBadge,
  dropOnDay,
  eventDays,
  groupByDay,
  shownWhen,
} from "../src/dayGroups.ts";
import { localDateStamp, parseLocalDateParts } from "../src/format.tsx";
import {
  calSeries,
  draftRule,
  moveSeries,
  nextOccurrence,
  occurrenceDays,
  namesWeekdays,
  parseRepeat,
  readRepeat,
  REPEAT_RULES,
  shownOccurrence,
  WEEKDAYS_RULE,
  writeRepeat,
  type RepeatRule,
} from "../src/repeat.ts";
import { monthWeekdays } from "../src/repeatLabel.ts";
import type { ItemView } from "../src/sync/store.ts";

const LABELS = { overdue: "Overdue", today: "Today", tomorrow: "Tomorrow" };
// A Wednesday.
const TODAY = "2026-09-09";

const CUSTOM_RULES: RepeatRule[] = [
  "FREQ=DAILY;INTERVAL=3",
  "FREQ=WEEKLY;INTERVAL=3",
  "FREQ=WEEKLY;BYDAY=TU,SU",
  "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR",
  "FREQ=MONTHLY;INTERVAL=5",
  "FREQ=MONTHLY;BYDAY=2TU",
  "FREQ=MONTHLY;INTERVAL=2;BYDAY=-1FR",
  "FREQ=YEARLY",
  "FREQ=YEARLY;INTERVAL=2",
  "FREQ=YEARLY;BYMONTH=11;BYDAY=4TH",
  "FREQ=YEARLY;BYMONTH=2;BYDAY=-1MO",
];

const event = (id: string, when: string, extra: Partial<ItemView>): ItemView =>
  ({
    id,
    docId: "doc-1",
    listId: "inbox",
    text: id,
    notes: "",
    state: "backlog",
    createdAt: 1,
    lifecycleAt: 1,
    when,
    event: true,
    ...extra,
  }) as ItemView;

describe("occurrenceDays", () => {
  test("weekdays leave the weekend out, and start on Monday from one", () => {
    expect(occurrenceDays("2026-09-11", WEEKDAYS_RULE, "2026-09-01", "2026-09-15")).toEqual([
      "2026-09-11",
      "2026-09-14",
      "2026-09-15",
    ]);
    expect(nextOccurrence("2026-09-12T09:00", WEEKDAYS_RULE, "2026-09-12")).toBe(
      "2026-09-14T09:00",
    );
  });

  test("monthly skips a month without the date", () => {
    expect(occurrenceDays("2027-01-31", "FREQ=MONTHLY", "2027-01-01", "2027-06-01")).toEqual([
      "2027-01-31",
      "2027-03-31",
      "2027-05-31",
    ]);
    expect(nextOccurrence("2027-01-31", "FREQ=MONTHLY", "2027-02-01")).toBe("2027-03-31");
  });

  test("the week grid puts every rule on the same days", () => {
    const ended = [...REPEAT_RULES, ...CUSTOM_RULES].flatMap((rule): RepeatRule[] => [
      rule,
      `${rule};UNTIL=20270315`,
      // Before some of the starts: the first occurrence alone.
      `${rule};UNTIL=20260901`,
      `${rule};COUNT=1`,
      `${rule};COUNT=7`,
      `${rule};COUNT=120`,
    ]);
    for (const rule of ended) {
      for (const when of ["2026-09-09", "2026-09-12", "2026-08-31", "2024-02-29"]) {
        for (const [from, to] of [
          ["2026-08-20", "2026-12-31"],
          ["2027-02-10", "2028-03-31"],
          ["2030-01-01", "2036-12-31"],
        ] as const) {
          const db = new EventDB();
          const { day, recurrence } = calSeries(when, rule);
          const start = parseLocalDateParts(day)!;
          const end = new Date(start.getFullYear(), start.getMonth(), start.getDate() + 1);
          db.upsert({ id: "x", start, end, allDay: true, color: "blue", recurrence });
          const last = parseLocalDateParts(to)!;
          last.setDate(last.getDate() + 1);
          const grid = db
            .getEvents(parseLocalDateParts(from)!, last)
            .map((e) => localDateStamp(e.start));
          expect({ rule, when, days: occurrenceDays(when, rule, from, to) }).toEqual({
            rule,
            when,
            days: grid,
          });
        }
      }
    }
  });
});

describe("custom rules", () => {
  test("weekdays of every other week count from the start's own week", () => {
    expect(
      occurrenceDays("2026-09-09", "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR", "2026-09-01", "2026-10-05"),
    ).toEqual(["2026-09-11", "2026-09-21", "2026-09-25", "2026-10-05"]);
  });
  test("a weekday of the month", () => {
    expect(
      occurrenceDays("2026-09-09", "FREQ=MONTHLY;BYDAY=2TU", "2026-09-01", "2026-11-30"),
    ).toEqual(["2026-10-13", "2026-11-10"]);
    expect(
      occurrenceDays("2026-12-01", "FREQ=YEARLY;BYMONTH=11;BYDAY=4TH", "2026-01-01", "2028-12-31"),
    ).toEqual(["2027-11-25", "2028-11-23"]);
  });
  test("an end is the last day, and the first occurrence always happens", () => {
    const rule = "FREQ=WEEKLY;UNTIL=20260916";
    expect(occurrenceDays("2026-09-02", rule, "2026-09-01", "2026-12-31")).toEqual([
      "2026-09-02",
      "2026-09-09",
      "2026-09-16",
    ]);
    expect(nextOccurrence("2026-09-02", rule, "2026-09-17")).toBeNull();
    expect(shownOccurrence("2026-09-02T10:00", rule, "2026-09-17")).toBe("2026-09-16T10:00");
    expect(occurrenceDays("2026-10-01", rule, "2026-09-01", "2026-12-31")).toEqual(["2026-10-01"]);
  });
  test("a count is of the days the rule falls on, from the first", () => {
    const rule = "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR;COUNT=3";
    expect(occurrenceDays("2026-09-09", rule, "2026-01-01", "2032-12-31")).toEqual([
      "2026-09-11",
      "2026-09-21",
      "2026-09-25",
    ]);
    expect(occurrenceDays("2026-09-09", rule, "2026-09-22", "2026-12-31")).toEqual(["2026-09-25"]);
    expect(
      occurrenceDays("2027-01-31", "FREQ=MONTHLY;COUNT=3", "2026-01-01", "2032-12-31"),
    ).toEqual(["2027-01-31", "2027-03-31", "2027-05-31"]);
    expect(nextOccurrence("2026-09-09", rule, "2026-09-26")).toBeNull();
    expect(shownOccurrence("2026-09-09T10:00", rule, "2026-12-01")).toBe("2026-09-25T10:00");
  });
  test("a move keeps named weekdays, and steps by the rule's own months", () => {
    expect(moveSeries("2026-09-09", "FREQ=MONTHLY;BYDAY=2WE", "2026-10-14", "2026-10-15")).toBe(
      "2026-09-09",
    );
    expect(moveSeries("2027-03-01", "FREQ=YEARLY", "2028-03-01", "2028-02-29")).toBe("2028-02-29");
    expect(
      moveSeries("2027-01-15", "FREQ=MONTHLY;INTERVAL=3", "2027-07-15", "2027-08-31"),
    ).toBe("2027-05-31");
  });
});

describe("the custom popover's draft", () => {
  // A Wednesday, the second of its month.
  const day = "2026-09-09";
  test("the event's own weekday is left to its date", () => {
    expect(draftRule({ unit: "week", interval: 1, days: [2] }, day)).toBe("FREQ=WEEKLY");
    expect(draftRule({ unit: "week", interval: 2, days: [4, 0] }, day)).toBe(
      "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR",
    );
    expect(draftRule({ unit: "week", interval: 1, days: [0, 1, 2, 3, 4] }, day)).toBe(WEEKDAYS_RULE);
  });
  test("what the unit does not use is dropped", () => {
    const draft = { interval: 1, days: [0], on: { nth: 2, weekday: 2 }, until: "2027-06-30" };
    expect(draftRule({ unit: "day", ...draft }, day)).toBe("FREQ=DAILY;UNTIL=20270630");
    expect(draftRule({ unit: "month", ...draft }, day)).toBe("FREQ=MONTHLY;BYDAY=2WE;UNTIL=20270630");
    expect(draftRule({ unit: "year", ...draft }, day)).toBe(
      "FREQ=YEARLY;BYMONTH=9;BYDAY=2WE;UNTIL=20270630",
    );
  });
  test("it ends after a number of times, or on a day, never both", () => {
    expect(draftRule({ unit: "week", interval: 2, count: 10 }, day)).toBe(
      "FREQ=WEEKLY;INTERVAL=2;COUNT=10",
    );
    expect(draftRule({ unit: "day", interval: 1, count: 10, until: "2027-06-30" }, day)).toBe(
      "FREQ=DAILY;UNTIL=20270630",
    );
  });
  test("a day's places in its month", () => {
    expect(monthWeekdays("2026-09-09").map((o) => o.nth)).toEqual([2]);
    expect(monthWeekdays("2026-09-23").map((o) => o.nth)).toEqual([4]);
    expect(monthWeekdays("2027-02-24").map((o) => o.nth)).toEqual([4, -1]);
    expect(monthWeekdays("2026-09-30").map((o) => o.nth)).toEqual([-1]);
  });
});

describe("moveSeries", () => {
  test("moves the start by what the occurrence moved", () => {
    expect(moveSeries("2026-09-02T10:00", "FREQ=WEEKLY", "2026-09-16", "2026-09-18")).toBe(
      "2026-09-04T10:00",
    );
    expect(moveSeries("2026-09-02", "FREQ=DAILY", "2026-09-16", "2026-09-15")).toBe("2026-09-01");
  });
  test("weekdays stay as they are", () => {
    expect(moveSeries("2026-09-02", WEEKDAYS_RULE, "2026-09-16", "2026-09-18")).toBe("2026-09-02");
  });
  test("monthly takes the date dropped on", () => {
    expect(moveSeries("2027-01-28", "FREQ=MONTHLY", "2027-02-28", "2027-03-01")).toBe(
      "2027-02-01",
    );
    expect(moveSeries("2027-02-15", "FREQ=MONTHLY", "2027-03-15", "2027-03-31")).toBe(
      "2027-03-31",
    );
  });
});

describe("the agenda", () => {
  const days = (items: ItemView[], floor?: string, reach?: string) =>
    groupByDay(items, TODAY, LABELS, "en", floor, undefined, reach)
      .filter((g) => g.rows.length > 0)
      .map((g) => `${g.key} ${g.rows.map((r) => r.occurrence ?? r.item.when).join()}`);

  test("a series is on its days, gone by and ahead, never overdue", () => {
    const weekly = event("w", "2026-08-26T10:00", { repeat: "FREQ=WEEKLY", duration: 60 });
    expect(days([weekly], "2026-08-30", "2026-09-20")).toEqual([
      "2026-09-02 2026-09-02T10:00",
      "2026-09-09 2026-09-09T10:00",
      "2026-09-16 2026-09-16T10:00",
    ]);
  });

  test("it reaches the last day anything else is on, and always its own start", () => {
    const monthly = event("m", "2026-09-01", { repeat: "FREQ=MONTHLY" });
    const far = event("f", "2026-11-05", {});
    expect(days([monthly, far], undefined, "2026-09-10")).toEqual([
      "2026-10-01 2026-10-01",
      "2026-11-01 2026-11-01",
      "2026-11-05 2026-11-05",
    ]);
    const later = event("l", "2027-05-01", { repeat: "FREQ=MONTHLY" });
    expect(days([later], undefined, "2026-09-10")).toEqual(["2027-05-01 2027-05-01"]);
  });

  test("a span overlapping its next occurrence is one row a day", () => {
    const daily = event("d", "2026-09-08", { repeat: "FREQ=DAILY", duration: 3 * 1440 });
    for (const g of groupByDay([daily], TODAY, LABELS, "en")) {
      expect(g.rows.length).toBe(1);
      expect(g.rows[0]!.span).toEqual({ day: 1, total: 3 });
    }
  });

  test("the badge, the underlined days and a list row's date", () => {
    const weekly = event("w", "2026-08-26T10:00", { repeat: "FREQ=WEEKLY" });
    expect(attentionBadge([weekly], TODAY).count).toBe(1);
    expect(attentionBadge([weekly], "2026-09-10").count).toBe(0);
    const marked = eventDays([weekly], TODAY);
    expect(marked.slice(0, 2)).toEqual(["2026-08-26", "2026-09-02"]);
    expect(shownWhen(weekly, "2026-09-10")).toBe("2026-09-16T10:00");
  });

  test("dropping an occurrence moves the series", () => {
    const weekly = event("w", "2026-08-26T10:00", { repeat: "FREQ=WEEKLY" });
    expect(dropOnDay(weekly, "2026-09-17", "2026-09-16")).toBe("2026-08-27T10:00");
    expect(dropOnDay(weekly, "2026-09-16", "2026-09-16")).toBeNull();
  });
});

test("only known rules are read, in the one spelling", () => {
  for (const rule of [...REPEAT_RULES, ...CUSTOM_RULES, "FREQ=DAILY;UNTIL=20280229", "FREQ=DAILY;COUNT=1", "FREQ=YEARLY;COUNT=999"] as RepeatRule[]) {
    expect(parseRepeat(rule)).toBe(rule);
    expect(writeRepeat(readRepeat(rule)!)).toBe(rule);
  }
  expect(namesWeekdays("FREQ=MONTHLY;BYDAY=2TU")).toBe(true);
  // The core's own list (`core/src/repeat.rs`).
  for (const rule of [
    "",
    "FREQ=HOURLY",
    "FREQ=DAILY;COUNT=0",
    "FREQ=DAILY;COUNT=03",
    "FREQ=DAILY;COUNT=1000",
    "FREQ=DAILY;COUNT=3;INTERVAL=2",
    "FREQ=DAILY;COUNT=3;UNTIL=20270630",
    "FREQ=DAILY;UNTIL=20270630;COUNT=3",
    "FREQ=DAILY;INTERVAL=1",
    "FREQ=DAILY;INTERVAL=0",
    "FREQ=DAILY;INTERVAL=100",
    "FREQ=DAILY;BYDAY=MO",
    "FREQ=WEEKLY;BYDAY=",
    "FREQ=WEEKLY;BYDAY=TU,MO",
    "FREQ=WEEKLY;BYDAY=2MO",
    "FREQ=MONTHLY;BYDAY=MO",
    "FREQ=MONTHLY;BYDAY=5MO",
    "FREQ=YEARLY;BYDAY=2TU",
    "FREQ=YEARLY;BYMONTH=13;BYDAY=2TU",
    "FREQ=DAILY;UNTIL=20270230",
    "FREQ=DAILY;UNTIL=20270630T000000Z",
    undefined,
  ]) {
    expect(parseRepeat(rule)).toBeUndefined();
  }
});
