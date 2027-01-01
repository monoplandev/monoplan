// The custom repeat popover's body (`spec/events-plan.md` "Custom
// rules"), opened by the repeat menu's "Custom…" (`RepeatField.tsx`):
// how many days, weeks, months or years apart, on which weekdays or which
// day of the month, and when it ends. It edits a draft: Done writes the
// whole rule at once, so it is one undo step, and Cancel, Escape and a
// click away write nothing.

import { SegmentedControl } from "@kobalte/core/segmented-control";
import { createSignal, createUniqueId, For, Show, untrack } from "solid-js";
import { CalendarPicker } from "./CalendarPicker.tsx";
import { localDateStamp, parseLocalDateParts, todayStamp, whenDay } from "./format.tsx";
import { useAppI18n } from "./i18n.tsx";
import {
  MAX_REPEAT_INTERVAL,
  readRepeat,
  writeRepeat,
  type NthWeekday,
  type Repeat,
  type RepeatRule,
  type RepeatUnit,
} from "./repeat.ts";
import { monthDayLabel, monthWeekdays, untilLabel, weekdayName } from "./repeatLabel.ts";

const UNITS: readonly RepeatUnit[] = ["day", "week", "month", "year"];

const sameOn = (a: NthWeekday | undefined, b: NthWeekday | undefined): boolean =>
  a?.nth === b?.nth && a?.weekday === b?.weekday;

/** The rule for a draft: what it says about the event's own day is left
 *  out, so that the rule follows the event when its date moves. */
export function draftRule(draft: Repeat, day: string): RepeatRule {
  const own = ((parseLocalDateParts(day)?.getDay() ?? 1) + 6) % 7;
  const r: Repeat = { unit: draft.unit, interval: draft.interval };
  if (draft.until) r.until = draft.until;
  if (r.unit === "week" && draft.days?.length && draft.days.join() !== String(own)) {
    r.days = [...draft.days].sort((a, b) => a - b);
  }
  if ((r.unit === "month" || r.unit === "year") && draft.on) {
    r.on = draft.on;
    if (r.unit === "year") r.month = draft.month ?? Number(day.slice(5, 7));
  }
  return writeRepeat(r);
}

export function RepeatCustom(props: {
  /** The rule to start from; null is every week. */
  value: RepeatRule | null;
  /** The event's `when` on this device. */
  when: string;
  onDone: (rule: RepeatRule) => void;
  onCancel: () => void;
}) {
  const { m, locale } = useAppI18n();
  const name = createUniqueId();
  const day = () => whenDay(props.when);
  const initial: Repeat = untrack(
    () => (props.value && readRepeat(props.value)) || { unit: "week", interval: 1 },
  );
  const [unit, setUnit] = createSignal<RepeatUnit>(initial.unit);
  const [interval, setInterval] = createSignal(initial.interval);
  const [days, setDays] = createSignal<number[]>(
    initial.days ?? untrack(() => [((parseLocalDateParts(day())?.getDay() ?? 1) + 6) % 7]),
  );
  const [on, setOn] = createSignal<NthWeekday | undefined>(initial.on);
  const [until, setUntil] = createSignal<string | undefined>(initial.until);

  // The last weekday left cannot be turned off: a week has to have one.
  const toggleDay = (d: number) =>
    setDays((all) =>
      !all.includes(d) ? [...all, d] : all.length > 1 ? all.filter((x) => x !== d) : all,
    );
  // The event's date, its weekday's places in the month, and the rule's
  // own when the date has moved off it since.
  const monthDays = (): (NthWeekday | undefined)[] => {
    const own = monthWeekdays(day());
    const kept = initial.on && !own.some((o) => sameOn(o, initial.on)) ? [initial.on] : [];
    return [undefined, ...own, ...kept];
  };
  const shownOn = () => (monthDays().some((o) => sameOn(o, on())) ? on() : undefined);
  const monthOf = (o: NthWeekday | undefined) =>
    o && sameOn(o, initial.on) && initial.month ? initial.month : Number(day().slice(5, 7));
  const labelOn = (o: NthWeekday | undefined) => {
    const text = monthDayLabel({ unit: unit(), on: o, month: monthOf(o) }, day(), m().repeat, locale());
    return text.charAt(0).toLocaleUpperCase(locale()) + text.slice(1);
  };
  /** The end first offered: three months on, or a year for the longer
   *  steps. */
  const defaultUntil = () => {
    const today = todayStamp(Date.now());
    const from = parseLocalDateParts(day() > today ? day() : today)!;
    const months = unit() === "day" || unit() === "week" ? 3 : 12;
    return localDateStamp(new Date(from.getFullYear(), from.getMonth() + months, from.getDate()));
  };
  const done = () =>
    props.onDone(
      draftRule(
        {
          unit: unit(),
          interval: interval(),
          days: days(),
          on: shownOn(),
          month: monthOf(shownOn()),
          until: until(),
        },
        day(),
      ),
    );

  return (
    <form
      class="repeat-custom"
      onSubmit={(e) => {
        e.preventDefault();
        done();
      }}
    >
      <label class="repeat-custom-row">
        {m().repeat.everyLabel}
        <input
          class="repeat-custom-interval"
          type="number"
          min={1}
          max={MAX_REPEAT_INTERVAL}
          step={1}
          required
          value={interval()}
          onFocus={(e) => e.currentTarget.select()}
          onInput={(e) => {
            const n = e.currentTarget.valueAsNumber;
            if (Number.isInteger(n) && n >= 1 && n <= MAX_REPEAT_INTERVAL) setInterval(n);
          }}
        />
      </label>
      <SegmentedControl
        class="theme-segmented repeat-custom-units"
        aria-label={m().repeat.unitLabel}
        value={unit()}
        onChange={(v) => setUnit(v as RepeatUnit)}
      >
        <SegmentedControl.Indicator class="theme-segment-indicator" />
        <For each={UNITS}>
          {(u) => (
            <SegmentedControl.Item value={u} class="theme-segment">
              <SegmentedControl.ItemInput />
              <SegmentedControl.ItemControl class="theme-segment-control">
                <SegmentedControl.ItemLabel>{m().repeat.unit(u, interval())}</SegmentedControl.ItemLabel>
              </SegmentedControl.ItemControl>
            </SegmentedControl.Item>
          )}
        </For>
      </SegmentedControl>
      <Show when={unit() === "week"}>
        <div class="repeat-custom-days" role="group" aria-label={m().repeat.daysLabel}>
          <For each={[0, 1, 2, 3, 4, 5, 6]}>
            {(d) => (
              <button
                type="button"
                class="repeat-custom-day"
                tabindex={0}
                aria-pressed={days().includes(d) ? "true" : "false"}
                aria-label={weekdayName(d, locale())}
                title={weekdayName(d, locale())}
                onClick={() => toggleDay(d)}
              >
                {weekdayName(d, locale(), "narrow")}
              </button>
            )}
          </For>
        </div>
      </Show>
      <Show when={unit() === "month" || unit() === "year"}>
        <div class="repeat-custom-options" role="radiogroup" aria-label={m().repeat.dayLabel}>
          <For each={monthDays()}>
            {(o) => (
              <label class="repeat-custom-option">
                <input
                  type="radio"
                  name={`${name}-on`}
                  checked={sameOn(o, shownOn())}
                  onChange={() => setOn(o)}
                />
                {labelOn(o)}
              </label>
            )}
          </For>
        </div>
      </Show>
      <div class="repeat-custom-options" role="radiogroup" aria-label={m().repeat.endsLabel}>
        <label class="repeat-custom-option">
          <input
            type="radio"
            name={`${name}-ends`}
            checked={!until()}
            onChange={() => setUntil(undefined)}
          />
          {m().repeat.noEnd}
        </label>
        <label class="repeat-custom-option">
          <input
            type="radio"
            name={`${name}-ends`}
            checked={!!until()}
            onChange={() => setUntil(defaultUntil())}
          />
          {until() ? m().repeat.endsOn(untilLabel(until()!, locale())) : m().repeat.endsOnDate}
        </label>
      </div>
      <Show when={until()}>
        <CalendarPicker
          setOpen={() => {}}
          value={() => until() ?? null}
          onPick={(stamp) => setUntil(stamp)}
          disabled={(d) => localDateStamp(d) < day()}
        />
      </Show>
      <div class="repeat-custom-actions">
        <button
          type="button"
          class="confirm-dialog-btn confirm-dialog-cancel"
          tabindex={0}
          onClick={() => props.onCancel()}
        >
          {m().common.cancel}
        </button>
        <button type="submit" class="confirm-dialog-btn confirm-dialog-confirm" tabindex={0}>
          {m().repeat.done}
        </button>
      </div>
    </form>
  );
}
