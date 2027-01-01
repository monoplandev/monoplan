// The custom repeat popover's body (`spec/events-plan.md` "Custom
// rules"), opened by the repeat menu's "Custom…" (`RepeatField.tsx`):
// how many days, weeks, months or years apart, on which weekdays or which
// day of the month, and when it ends. It edits a draft: Done writes the
// whole rule at once, so it is one undo step, and Cancel, Escape and a
// click away write nothing.
//
// The end date is the item's own kind of date input (`WhenField.tsx`):
// typed into, with the calendar in a popover of its own. It shows with no
// end set too, and a date picked there is what sets one. The number of
// times an event ends after is the same: typing one picks that end.

import { Popover } from "@kobalte/core/popover";
import { createSignal, createUniqueId, For, Show, untrack } from "solid-js";
import { CalendarPicker } from "./CalendarPicker.tsx";
import { createDateTyping, DateSuggestList } from "./dateTyping.tsx";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { localDateStamp, nowMs, parseLocalDateParts, todayStamp, whenDay } from "./format.tsx";
import { useAppI18n } from "./i18n.tsx";
import calendarSvg from "./icons/calendar.svg?raw";
import caretDownSvg from "./icons/caret-down.svg?raw";
import checkSvg from "./icons/check.svg?raw";
import {
  draftRule,
  MAX_REPEAT_COUNT,
  MAX_REPEAT_INTERVAL,
  readRepeat,
  type NthWeekday,
  type Repeat,
  type RepeatRule,
  type RepeatUnit,
} from "./repeat.ts";
import { monthDayLabel, monthWeekdays, untilLabel, weekdayName } from "./repeatLabel.ts";

/** The number of times first offered. */
const DEFAULT_COUNT = 10;

const UNITS: readonly RepeatUnit[] = ["day", "week", "month", "year"];

const sameOn = (a: NthWeekday | undefined, b: NthWeekday | undefined): boolean =>
  a?.nth === b?.nth && a?.weekday === b?.weekday;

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
  // How it ends: on a day, after a number of times, or (neither) never.
  const [until, writeUntil] = createSignal<string | undefined>(initial.until);
  const [count, writeCount] = createSignal<number | undefined>(initial.count);
  const setUntil = (day: string | undefined) => {
    writeUntil(day);
    writeCount(undefined);
  };
  const setCount = (n: number) => {
    writeCount(n);
    writeUntil(undefined);
  };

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
    const today = todayStamp(nowMs());
    const from = parseLocalDateParts(day() > today ? day() : today)!;
    const months = unit() === "day" || unit() === "week" ? 3 : 12;
    return localDateStamp(new Date(from.getFullYear(), from.getMonth() + months, from.getDate()));
  };

  let untilRef: HTMLInputElement | undefined;
  let untilContentRef: HTMLElement | undefined;
  const [untilOpen, setUntilOpen] = createSignal(false);
  const typing = createDateTyping({
    open: untilOpen,
    setOpen: setUntilOpen,
    input: () => untilRef,
    content: () => untilContentRef,
    // Phrases are read from the event's day once that is ahead of today.
    reference: () => {
      const now = new Date(nowMs());
      const start = parseLocalDateParts(day());
      return start && start > now ? start : now;
    },
    locale,
    allowed: (stamp) => stamp >= day(),
    onPick: (stamp) => setUntil(stamp),
    // Only a day set is cleared: a count stays.
    onClear: () => until() && setUntil(undefined),
  });
  const weekdayOf = (stamp: string) =>
    weekdayName(((parseLocalDateParts(stamp)?.getDay() ?? 1) + 6) % 7, locale(), "short");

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
          count: count(),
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
      <div class="repeat-custom-row">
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
        <DropdownMenu placement="bottom-start" gutter={4}>
          <DropdownMenu.Trigger
            class="repeat-custom-unit"
            tabindex={0}
            aria-label={`${m().repeat.unitLabel}: ${m().repeat.unit(unit(), interval())}`}
          >
            {m().repeat.unit(unit(), interval())}
            <span class="repeat-custom-unit-caret" aria-hidden="true" innerHTML={caretDownSvg} />
          </DropdownMenu.Trigger>
          <DropdownMenu.Portal>
            <DropdownMenu.Content class="dropdown-menu-content repeat-custom-unit-menu">
              <DropdownMenu.RadioGroup value={unit()} onChange={(v) => setUnit(v as RepeatUnit)}>
                <For each={UNITS}>
                  {(u) => (
                    <DropdownMenu.RadioItem
                      value={u}
                      class="dropdown-menu-item task-dialog-assignee-item"
                      closeOnSelect
                    >
                      {m().repeat.unit(u, interval())}
                      <DropdownMenu.ItemIndicator
                        class="task-dialog-lifecycle-check"
                        aria-hidden="true"
                        innerHTML={checkSvg}
                      />
                    </DropdownMenu.RadioItem>
                  )}
                </For>
              </DropdownMenu.RadioGroup>
            </DropdownMenu.Content>
          </DropdownMenu.Portal>
        </DropdownMenu>
      </div>
      <div class="repeat-custom-divider" role="separator" />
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
      <Show when={unit() !== "day"}>
        <div class="repeat-custom-divider" role="separator" />
      </Show>
      <div class="repeat-custom-options" role="radiogroup" aria-label={m().repeat.endsLabel}>
        <label class="repeat-custom-option">
          <input
            type="radio"
            name={`${name}-ends`}
            checked={!until() && !count()}
            onChange={() => setUntil(undefined)}
          />
          {m().repeat.noEnd}
        </label>
        <div class="repeat-custom-row">
          <label class="repeat-custom-option repeat-custom-ends-on">
            <input
              type="radio"
              name={`${name}-ends`}
              checked={!!until()}
              onChange={() => setUntil(defaultUntil())}
            />
            {m().repeat.endsOn}
          </label>
          <Popover
            open={untilOpen()}
            onOpenChange={setUntilOpen}
            placement="bottom-start"
            gutter={6}
            overlap
          >
            <Popover.Anchor as="span" class="task-dialog-when-anchor">
              <span class="task-dialog-when-icon" aria-hidden="true" innerHTML={calendarSvg} />
              <input
                ref={untilRef}
                {...typing.inputProps}
                class="task-dialog-when-input repeat-custom-until"
                value={typing.query() ?? (until() ? untilLabel(until()!, locale()) : "")}
                placeholder={m().when.placeholder}
                aria-label={m().when.endDate}
              />
            </Popover.Anchor>
            <Popover.Portal>
              <Popover.Content
                ref={untilContentRef}
                class="picker-card when-popover"
                aria-label={m().when.endDate}
                // Focus stays in the input, and a click there keeps this
                // open, as in `WhenField`.
                onOpenAutoFocus={(e) => {
                  e.preventDefault();
                  untilRef?.focus();
                }}
                onInteractOutside={(e) => {
                  if (untilRef && e.target instanceof Node && untilRef.contains(e.target)) {
                    e.preventDefault();
                  }
                }}
                onCloseAutoFocus={(e) => {
                  e.preventDefault();
                  untilRef?.focus();
                }}
              >
                <Show when={typing.listShown()}>
                  <DateSuggestList
                    typing={typing}
                    format={(stamp) => untilLabel(stamp, locale())}
                    hint={weekdayOf}
                  />
                </Show>
                {/* With no end set, it opens on the one first offered. */}
                <CalendarPicker
                  setOpen={setUntilOpen}
                  value={() => until() ?? null}
                  preview={() => typing.preview() ?? (until() ? null : defaultUntil())}
                  onPick={(stamp) => setUntil(stamp)}
                  disabled={(d) => localDateStamp(d) < day()}
                />
              </Popover.Content>
            </Popover.Portal>
          </Popover>
        </div>
        <div class="repeat-custom-row">
          <label class="repeat-custom-option repeat-custom-ends-on">
            <input
              type="radio"
              name={`${name}-ends`}
              checked={!!count()}
              onChange={() => setCount(DEFAULT_COUNT)}
            />
            {m().repeat.endsAfter}
          </label>
          <input
            class="repeat-custom-interval"
            type="number"
            min={1}
            max={MAX_REPEAT_COUNT}
            step={1}
            required={!!count()}
            value={count() ?? ""}
            placeholder={String(DEFAULT_COUNT)}
            aria-label={m().repeat.countLabel}
            onFocus={(e) => e.currentTarget.select()}
            onInput={(e) => {
              const n = e.currentTarget.valueAsNumber;
              if (Number.isInteger(n) && n >= 1 && n <= MAX_REPEAT_COUNT) setCount(n);
            }}
            // A number it cannot take, never picked, would hold Done up.
            onBlur={(e) => {
              if (!count()) e.currentTarget.value = "";
            }}
          />
          {m().repeat.times(count() ?? DEFAULT_COUNT)}
        </div>
      </div>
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
