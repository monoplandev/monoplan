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
  calRecurrence,
  moveSeries,
  nextOccurrence,
  occurrenceDays,
  parseRepeat,
  REPEAT_RULES,
  WEEKDAYS_RULE,
} from "../src/repeat.ts";
import type { ItemView } from "../src/sync/store.ts";

const LABELS = { overdue: "Overdue", today: "Today", tomorrow: "Tomorrow" };
// A Wednesday.
const TODAY = "2026-09-09";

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
    for (const rule of REPEAT_RULES) {
      for (const when of ["2026-09-09", "2026-09-12", "2026-08-31", "2024-02-29"]) {
        for (const [from, to] of [
          ["2026-08-20", "2026-12-31"],
          ["2027-02-10", "2028-03-31"],
        ] as const) {
          const db = new EventDB();
          const start = parseLocalDateParts(when)!;
          const end = new Date(start.getFullYear(), start.getMonth(), start.getDate() + 1);
          db.upsert({ id: "x", start, end, allDay: true, color: "blue", recurrence: calRecurrence(rule) });
          const last = parseLocalDateParts(to)!;
          last.setDate(last.getDate() + 1);
          const grid = db
            .getEvents(parseLocalDateParts(from)!, last)
            .map((e) => localDateStamp(e.start));
          expect(grid.length).toBeGreaterThan(0);
          expect(occurrenceDays(when, rule, from, to)).toEqual(grid);
        }
      }
    }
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

test("only known rules are read", () => {
  expect(parseRepeat("FREQ=MONTHLY")).toBe("FREQ=MONTHLY");
  expect(parseRepeat("FREQ=YEARLY")).toBeUndefined();
  expect(parseRepeat(undefined)).toBeUndefined();
});
