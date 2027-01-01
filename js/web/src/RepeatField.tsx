// The task dialog's repeat control (`spec/events-plan.md` "Repeating
// events"): a row under the Event switch, there only while the item is an
// event, opening a menu of the basic rules. The weekly and monthly rows
// name the day they fall on, read off the event's own date. Not
// repeating, it reads "Repeat", dim, as the other empty fields do.

import { For } from "solid-js";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { parseLocalDateParts, whenDay } from "./format.tsx";
import checkSvg from "./icons/check.svg?raw";
import repeatSvg from "./icons/repeat.svg?raw";
import { useAppI18n } from "./i18n.tsx";
import { parseRepeat, REPEAT_RULES, type RepeatRule } from "./repeat.ts";

export function RepeatField(props: {
  value: () => RepeatRule | null;
  /** The event's `when` on this device, where its occurrences are
   *  worked out. */
  when: () => string;
  muted: () => boolean;
  onChange: (rule: RepeatRule | null) => void;
}) {
  const { m, locale } = useAppI18n();
  const label = (rule: RepeatRule | null): string => {
    const r = m().repeat;
    const day = parseLocalDateParts(whenDay(props.when()));
    switch (rule) {
      case "FREQ=DAILY":
        return r.daily;
      case "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR":
        return r.weekdays;
      case "FREQ=WEEKLY":
        return r.weekly(
          day ? new Intl.DateTimeFormat(locale(), { weekday: "long" }).format(day) : "",
        );
      case "FREQ=MONTHLY":
        return r.monthly(day?.getDate() ?? 1);
      case null:
        return r.never;
    }
  };
  return (
    <DropdownMenu>
      <DropdownMenu.Trigger
        class="task-dialog-assignee"
        tabindex={0}
        data-empty={props.value() && !props.muted() ? undefined : ""}
        aria-label={`${m().repeat.label}: ${label(props.value())}`}
      >
        <span class="task-dialog-assignee-icon task-dialog-repeat-icon" aria-hidden="true" innerHTML={repeatSvg} />
        <span class="task-dialog-assignee-name">
          {props.value() ? label(props.value()) : m().repeat.label}
        </span>
      </DropdownMenu.Trigger>
      <DropdownMenu.Portal>
        <DropdownMenu.Content class="dropdown-menu-content task-dialog-assignee-menu">
          <DropdownMenu.RadioGroup
            value={props.value() ?? ""}
            onChange={(v) => props.onChange(parseRepeat(v) ?? null)}
          >
            <For each={[null, ...REPEAT_RULES]}>
              {(rule) => (
                <DropdownMenu.RadioItem
                  value={rule ?? ""}
                  class="dropdown-menu-item task-dialog-assignee-item"
                  closeOnSelect
                >
                  <span class="task-dialog-assignee-name">{label(rule)}</span>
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
  );
}
