// The date pickers' calendar: primavera-ui's mini calendar
// (`@primavera-ui/minical`, the one the sidebar shows, `MiniCalendar.tsx`)
// as a picker for a day or a planned date (`kind`). `CalendarPicker` is
// the body (month, Remove footer), hosted in a Popover by the task
// surface's date fields (`WhenField.tsx`). There is no standalone modal,
// and the time is edited in the task surface's dates band
// (`WhenTimeRow`), not here.

import { PrimaveraMiniCal } from "@primavera-ui/minical";
import { createEffect, createMemo, Show } from "solid-js";
import {
  localDateStamp,
  parseLocalDateParts,
  whenDay,
  whenFromParts,
  whenTime,
} from "./format.tsx";
import { useAppI18n } from "./i18n.tsx";
import { mountMiniCal } from "./MiniCalendar.tsx";

export interface CalendarPickerProps {
  setOpen: (v: boolean) => void;
  /** `day` (default): date-only, `YYYY-MM-DD`. `when`: date plus an
   *  optional time, `YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`. Picks whether a
   *  pick carries the stored time along. */
  kind?: "day" | "when";
  /** Currently-set register value to preselect / open the calendar on, or
   *  null. */
  value: () => string | null;
  /** A suggestion under the cursor, shown without committing it. */
  preview?: () => string | null;
  /** Fired with the picked register value (never null — removal is the
   *  button below); the host closes after. In `when` mode the pick keeps
   *  the stored time part. */
  onPick: (stamp: string) => void;
  /** Clear the value. When provided and a value is set, a "Remove" button
   *  shows at the bottom. */
  onRemove?: () => void;
  /** Days the grid shows but will not pick (dimmed, inert). The end-date
   *  picker uses it to keep the end inside the register's range. */
  disabled?: (day: Date) => boolean;
}

/** The picker body: the month and the Remove footer. Owns no surface;
 *  the host (modal or popover) supplies it. */
export function CalendarPicker(props: CalendarPickerProps) {
  const { m } = useAppI18n();
  const isWhen = () => props.kind === "when";

  // Register stamp ⇄ Date on the boundary — the register stores a floating
  // local date; the calendar works in `Date`s. Never `new Date(stamp)`
  // (that's UTC and shifts the day in negative-offset zones).
  const valueDay = createMemo(() => {
    const s = props.value();
    return s ? whenDay(s) : null;
  });
  const previewDay = createMemo(() => {
    const stamp = props.preview?.();
    return stamp ? whenDay(stamp) : null;
  });

  let host!: HTMLDivElement;
  const cal = new PrimaveraMiniCal({ weekStart: 1, monthFormat: "long" });
  // The calendar opens on the selected day's month and pages to a
  // previewed day, back again when the preview clears.
  createEffect(valueDay, (day) => cal.setSelectedDay(day ? parseLocalDateParts(day) : null));
  createEffect(previewDay, (day) => cal.setPreviewDay(day ? parseLocalDateParts(day) : null));
  createEffect(
    () => props.disabled,
    (disabled) => cal.setDisabledDays(disabled ?? null),
  );

  // The stored time part a `when` pick carries over to the new day.
  const time = () => whenTime(props.value() ?? "");

  // A pick of the selected day closes and changes nothing.
  mountMiniCal(cal, () => host, (d) => {
    const day = localDateStamp(d);
    if (day !== valueDay()) props.onPick(isWhen() ? whenFromParts(day, time()) : day);
    props.setOpen(false);
  });

  return (
    <>
      <div class="picker-calendar" ref={host} />
      <Show when={props.onRemove && props.value()}>
        <div class="picker-card-footer">
          <button
            type="button"
            class="picker-card-remove"
            onClick={() => {
              props.onRemove?.();
              props.setOpen(false);
            }}
          >
            {m().when.remove}
          </button>
        </div>
      </Show>
    </>
  );
}
