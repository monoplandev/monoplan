// The task dialog's repeat control (`spec/events-plan.md` "Repeating
// events"): a row under the Event / Reminder menu, there only while the item is an
// event, opening a menu of the basic rules. The weekly and monthly rows
// name the day they fall on, read off the event's own date. Not
// repeating, it reads "Repeat", dim, as the other empty fields do. The
// last row, "Custom…", opens a popover on the row for every other rule
// (`RepeatCustom.tsx`); it is the checked one while such a rule is set.

import { Popover } from "@kobalte/core/popover";
import { createSignal, For, Show } from "solid-js";
import { DropdownMenu } from "./DropdownMenu.tsx";
import checkSvg from "./icons/check.svg?raw";
import repeatSvg from "./icons/repeat.svg?raw";
import { useAppI18n } from "./i18n.tsx";
import { REPEAT_RULES, type RepeatRule } from "./repeat.ts";
import { RepeatCustom } from "./RepeatCustom.tsx";
import { repeatLabel } from "./repeatLabel.ts";

const CUSTOM = "custom";

export function RepeatField(props: {
  value: () => RepeatRule | null;
  /** The event's `when` on this device, where its occurrences are
   *  worked out. */
  when: () => string;
  muted: () => boolean;
  onChange: (rule: RepeatRule | null) => void;
}) {
  const { m, locale } = useAppI18n();
  const label = (rule: RepeatRule | null): string =>
    repeatLabel(rule, props.when(), m().repeat, locale());
  /** The menu row checked: a named rule's, or Custom. */
  const checked = (): string => {
    const rule = props.value();
    return rule === null ? "" : (REPEAT_RULES.find((r) => r === rule) ?? CUSTOM);
  };
  const [customOpen, setCustomOpen] = createSignal(false);
  let triggerRef: HTMLElement | undefined;
  // Custom… was picked: the popover opens as the menu closes, in place of
  // the menu's focus going back to the row, which would close it again.
  let toCustom = false;

  return (
    <Popover
      open={customOpen()}
      onOpenChange={setCustomOpen}
      placement="bottom-start"
      gutter={6}
      overlap
    >
      <Popover.Anchor as="span" class="task-dialog-when-anchor">
        <DropdownMenu>
          <DropdownMenu.Trigger
            ref={(el: HTMLElement) => {
              triggerRef = el;
            }}
            class="task-dialog-assignee"
            tabindex={0}
            data-empty={props.value() && !props.muted() ? undefined : ""}
            aria-label={`${m().repeat.label}: ${label(props.value())}`}
            title={checked() === CUSTOM ? label(props.value()) : undefined}
          >
            <span class="task-dialog-assignee-icon task-dialog-repeat-icon" aria-hidden="true" innerHTML={repeatSvg} />
            <span class="task-dialog-assignee-name">
              {props.value() ? label(props.value()) : m().repeat.label}
            </span>
          </DropdownMenu.Trigger>
          <DropdownMenu.Portal>
            <DropdownMenu.Content
              class="dropdown-menu-content task-dialog-assignee-menu"
              onCloseAutoFocus={(e: Event) => {
                if (!toCustom) return;
                toCustom = false;
                e.preventDefault();
                setCustomOpen(true);
              }}
            >
              <DropdownMenu.RadioGroup
                value={checked()}
                onChange={(v) => {
                  if (v !== CUSTOM) props.onChange(REPEAT_RULES.find((r) => r === v) ?? null);
                }}
              >
                <For each={[null, ...REPEAT_RULES, CUSTOM] as const}>
                  {(rule) => (
                    <>
                      <Show when={rule === CUSTOM}>
                        <DropdownMenu.Separator class="dropdown-menu-separator" />
                      </Show>
                      <DropdownMenu.RadioItem
                        value={rule ?? ""}
                        class="dropdown-menu-item task-dialog-assignee-item"
                        closeOnSelect
                        onSelect={() => {
                          toCustom = rule === CUSTOM;
                        }}
                      >
                        <span class="task-dialog-assignee-name">
                          {rule === CUSTOM ? m().repeat.custom : label(rule)}
                        </span>
                        <DropdownMenu.ItemIndicator
                          class="task-dialog-lifecycle-check"
                          aria-hidden="true"
                          innerHTML={checkSvg}
                        />
                      </DropdownMenu.RadioItem>
                      <Show when={rule === null}>
                        <DropdownMenu.Separator class="dropdown-menu-separator" />
                      </Show>
                    </>
                  )}
                </For>
              </DropdownMenu.RadioGroup>
            </DropdownMenu.Content>
          </DropdownMenu.Portal>
        </DropdownMenu>
      </Popover.Anchor>
      <Popover.Portal>
        <Popover.Content
          class="picker-card when-popover"
          aria-label={m().repeat.customLabel}
          onCloseAutoFocus={(e) => {
            e.preventDefault();
            triggerRef?.focus();
          }}
        >
          <Show when={customOpen()}>
            <RepeatCustom
              value={props.value()}
              when={props.when()}
              onDone={(rule) => {
                props.onChange(rule);
                setCustomOpen(false);
              }}
              onCancel={() => setCustomOpen(false)}
            />
          </Show>
        </Popover.Content>
      </Popover.Portal>
    </Popover>
  );
}
