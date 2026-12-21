import { createEffect, createSignal, For } from "solid-js";
import type { JSX } from "@solidjs/web";

import { useAppI18n } from "./i18n.tsx";
import {
  encodeListIcon,
  LIST_COLORS,
  LIST_ICONS,
  listColorVar,
  parseListIcon,
  type ListColor,
} from "./listIcons.ts";

/** Grid width. Must match `grid-template-columns` on `.icon-picker__grid`
 *  in styles.css: up / down arrows step by this. */
const COLUMNS = 7;

/** The swatch row: plain (no colour) first, then the colours. Seven, one
 *  over each grid column. */
const SWATCHES: readonly (ListColor | undefined)[] = [undefined, ...LIST_COLORS];

/** "birthday-2" → "Birthday": the icon's title in the grid. */
const iconTitle = (name: string): string => {
  const words = name.split("-").filter((w) => !/^\d+$/.test(w));
  const s = words.join(" ");
  return s.charAt(0).toUpperCase() + s.slice(1);
};

/** A list's icon panel: a row of seven swatches (plain, then the six
 *  colours) over a seven-column grid of the curated icons
 *  (`listIcons.ts`), the chosen one drawn in the chosen colour.
 *
 *  The panel only; the Popover and its trigger belong to the caller. A
 *  swatch applies at once and leaves the panel open (`close` false); an
 *  icon applies and asks to close. Keys: arrows move the cursor, Enter
 *  picks, 1–7 pick the swatch in that place (1 is plain). Focus sits on
 *  the grid, which drives the cursor through `aria-activedescendant`. */
export function IconPicker(props: {
  /** The stored value (`svg:<name>[:<colour>]`, or unset). */
  selected?: string;
  /** `value` is what to store; "" clears the register (the default). */
  onChange: (value: string, close: boolean) => void;
}): JSX.Element {
  const { m } = useAppI18n();
  const current = () => parseListIcon(props.selected);
  const startIndex = Math.max(
    0,
    LIST_ICONS.findIndex((i) => i.name === parseListIcon(props.selected).name),
  );
  const [cursor, setCursor] = createSignal(startIndex);
  const optionId = (i: number): string => `icon-opt-${i}`;

  const setColor = (color: ListColor | undefined): void => {
    props.onChange(encodeListIcon({ name: current().name, color }), false);
  };
  const pick = (index: number): void => {
    const icon = LIST_ICONS[index];
    if (!icon) return;
    props.onChange(encodeListIcon({ name: icon.name, color: current().color }), true);
  };
  const move = (delta: number): void => {
    setCursor((i) => Math.max(0, Math.min(LIST_ICONS.length - 1, i + delta)));
  };

  const onKeyDown = (e: KeyboardEvent): void => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    switch (e.key) {
      case "ArrowRight":
        e.preventDefault();
        move(1);
        return;
      case "ArrowLeft":
        e.preventDefault();
        move(-1);
        return;
      case "ArrowDown":
        e.preventDefault();
        move(COLUMNS);
        return;
      case "ArrowUp":
        e.preventDefault();
        move(-COLUMNS);
        return;
      case "Home":
        e.preventDefault();
        setCursor(0);
        return;
      case "End":
        e.preventDefault();
        setCursor(LIST_ICONS.length - 1);
        return;
      case "Enter":
      case " ":
        e.preventDefault();
        pick(cursor());
        return;
    }
    const n = Number(e.key);
    if (Number.isInteger(n) && n >= 1 && n <= SWATCHES.length) {
      e.preventDefault();
      setColor(SWATCHES[n - 1]);
    }
    // Escape falls through to the enclosing Popover, which closes.
  };

  let gridEl: HTMLDivElement | undefined;
  createEffect(cursor, (i) => {
    gridEl?.querySelector(`#${CSS.escape(optionId(i))}`)?.scrollIntoView({ block: "nearest" });
  });

  return (
    <div class="icon-picker">
      <div class="icon-picker__colors" role="radiogroup" aria-label={m().listIcon.color}>
        <For each={SWATCHES}>
          {(color) => {
            const label = () => (color ? m().listIcon.colors[color] : m().listIcon.plain);
            return (
              <button
                type="button"
                class="icon-picker__color"
                role="radio"
                tabindex={-1}
                aria-checked={current().color === color ? "true" : "false"}
                aria-label={label()}
                title={label()}
                data-chosen={current().color === color ? "" : undefined}
                // Plain is the icons' own ink, the nav's muted glyph colour.
                style={{ "--swatch": color ? listColorVar(color) : "var(--text-secondary)" }}
                // `mousedown` so the press doesn't take focus off the grid.
                onMouseDown={(e) => {
                  e.preventDefault();
                  setColor(color);
                }}
              />
            );
          }}
        </For>
      </div>
      <div
        class="icon-picker__grid"
        role="listbox"
        aria-label={m().workspace.listIcon}
        tabindex={0}
        aria-activedescendant={optionId(cursor())}
        onKeyDown={onKeyDown}
        // The panel exists because the user just opened it: the keys go
        // straight to the grid.
        ref={(el) => {
          gridEl = el;
          queueMicrotask(() => el.focus());
        }}
      >
        <For each={LIST_ICONS}>
          {(icon, i) => (
            <button
              type="button"
              class="icon-picker__option"
              id={optionId(i())}
              role="option"
              tabindex={-1}
              aria-selected={current().name === icon.name ? "true" : "false"}
              aria-label={iconTitle(icon.name)}
              title={iconTitle(icon.name)}
              data-cursor={cursor() === i() ? "" : undefined}
              data-chosen={current().name === icon.name ? "" : undefined}
              style={{
                color:
                  current().name === icon.name && current().color
                    ? listColorVar(current().color!)
                    : undefined,
              }}
              onMouseDown={(e) => {
                e.preventDefault();
                pick(i());
              }}
              onMouseEnter={() => setCursor(i())}
              innerHTML={icon.svg}
            />
          )}
        </For>
      </div>
    </div>
  );
}
