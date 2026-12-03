// The task dialog's move-to-list control: FindPalette's shape at popover
// scale. At rest it is a text trigger with the plain "this item lives in
// X" reading; a click turns the trigger itself into the filter box (the
// Mac panel's list field does the same, `ListField.swift`) and drops a
// keyboard-driven listbox under it, sharing the palette's row anatomy and
// CSS. Hand-rolled rather than Kobalte's Combobox, whose trigger is always
// the input and never the plain reading.
//
// It differs from FindPalette in three deliberate ways, all of them policy
// rather than machinery: an empty query lists every option (the palette
// shows nothing until you type), opening highlights the current list rather
// than the first row, and there is no debounce — the option set is a
// handful of names filtered in memory, not an index query.
//
// Deliberately selection-only — lists are created from the nav, never
// from here.

import {
  createEffect,
  createMemo,
  createSignal,
  createUniqueId,
  flush,
  For,
  Show,
} from "solid-js";
import { Portal } from "@solidjs/web";
import calendarSvg from "./icons/calendar.svg?raw";
import archiveSvg from "./icons/archive.svg?raw";
import caretSortSvg from "./icons/caret-sort.svg?raw";
import checkSvg from "./icons/check.svg?raw";
import fileSvg from "./icons/file.svg?raw";
import searchSvg from "./icons/magnifying-glass.svg?raw";
import usersSvg from "./icons/users.svg?raw";
import { useAppI18n } from "./i18n.tsx";
import { matchesName } from "./search.ts";

/** One entry in the move-to-list picker: the reserved `inbox` and
 *  `events` lists plus every user list. `icon` is a list's chosen emoji
 *  grapheme when it has one; the picker falls back to the same glyphs the
 *  nav uses. */
export type ListOption = {
  id: string;
  name: string;
  icon?: string;
  /** The doc holding the list, where the options span workspaces:
   *  `inbox` / `events` exist in each. */
  docId?: string;
  /** The list's shared workspace (any non-Home doc), shown muted on the
   *  row behind the people glyph, whether or not it is the workspace
   *  being worked in. Absent for Personal: it is the default and goes
   *  unsaid. */
  workspace?: string;
  /** The list is in a doc other than the one being worked in: picking
   *  it is a move between workspaces. */
  foreign?: boolean;
  /** The `inbox` option under its other name: for an item with a date,
   *  "no list" is the calendar (`spec/inbox-plan.md` "Membership"). */
  calendar?: boolean;
};

/** Fallback glyph for a list with no chosen emoji: the nav's own mark
 *  for the reserved list (Inbox's archive box, or the calendar when the
 *  option stands for it), the default file glyph otherwise. */
export const listGlyph = (id: string, calendar?: boolean): string =>
  id === "inbox" ? (calendar ? calendarSvg : archiveSvg) : fileSvg;

/** Gap between the filter box and the panel, and the minimum breathing
 *  room kept against every viewport edge. */
const GUTTER = 4;
const MARGIN = 8;
/** The panel is at least this wide, and as wide as the filter box when
 *  that is wider (the side pane's). */
const MIN_WIDTH = 248;

const isForeign = (o: ListOption): boolean => o.foreign === true;

/** The workspace tag on a shared workspace's list row: the people glyph
 *  then its name, the same marker the find palette and the nav use.
 *  Renders nothing for a Personal list. Shared with the move palette. */
export function WorkspaceTag(props: { option: ListOption }) {
  return (
    <Show when={props.option.workspace}>
      {(workspace) => (
        <span class="palette__item-list palette__item-doc" title={workspace()}>
          <span class="palette__item-doc-icon" aria-hidden="true" innerHTML={usersSvg} />
          <span class="palette__item-doc-name">{workspace()}</span>
        </span>
      )}
    </Show>
  );
}

/** The trailing gutter of a move-target row: a tick on the list that
 *  already houses the item, an empty slot of the same width on every
 *  other row so the workspace tags stay aligned. The tick carries the
 *  "Current" label for assistive tech. Shared with the move palette. */
export function CurrentTick(props: { current: boolean }) {
  const { m } = useAppI18n();
  return (
    <Show
      when={props.current}
      fallback={<span class="palette__item-tick" aria-hidden="true" />}
    >
      <span
        class="palette__item-tick"
        role="img"
        aria-label={m().workspace.currentList}
        innerHTML={checkSvg}
      />
    </Show>
  );
}

export function ListPicker(props: {
  options: () => ListOption[];
  /** Currently filed-under list id, or null while a new capture has none. */
  value: () => string | null;
  /** The shared workspace the options belong to, shown muted after the
   *  list name in the trigger behind the people glyph ("Groceries  👥
   *  Household"). Null for Personal: it is the default and goes unsaid.
   *  Trigger-only: every option is in the same workspace, so the rows
   *  don't repeat it. */
  workspace?: () => string | null;
  /** The picked option. A `foreign` one is a list of another doc
   *  (`docId`): for the owner, a move between workspaces. */
  onChange: (opt: ListOption) => void;
}) {
  const { m } = useAppI18n();
  const baseId = createUniqueId();
  const listboxId = `${baseId}-listbox`;
  const optionId = (i: number) => `${baseId}-option-${i}`;

  const [open, setOpen] = createSignal(false);
  const [query, setQuery] = createSignal("");
  const [selectedIndex, setSelectedIndex] = createSignal(0);

  // Hover-to-select only on real pointer motion: keyboard scrolling slides
  // rows under a stationary mouse and fires mouseenter / synthetic
  // mousemove, which would snap the selection back to the cursor. Same
  // guard as FindPalette.
  let lastMouse: { x: number; y: number } | null = null;
  function onRowMouseMove(e: MouseEvent, index: number) {
    if (lastMouse && lastMouse.x === e.screenX && lastMouse.y === e.screenY) {
      return;
    }
    lastMouse = { x: e.screenX, y: e.screenY };
    if (selectedIndex() !== index) setSelectedIndex(index);
  }
  // Viewport coordinates and width for the portaled panel, seeded from
  // the trigger at open (so it never paints at 0,0) and refined once the
  // filter box has taken the trigger's place and the panel's height is
  // measurable.
  const [pos, setPos] = createSignal({ left: 0, top: 0, width: MIN_WIDTH });

  const selected = createMemo<ListOption | null>(
    () => props.options().find((o) => !isForeign(o) && o.id === props.value()) ?? null,
  );
  const items = createMemo(() =>
    props.options().filter(
      (o) =>
        matchesName(o.name, query()) ||
        (o.workspace !== undefined && matchesName(o.workspace, query())),
    ),
  );

  // "Search lists in <workspace>" only while every option is in it.
  const searchLabel = (): string =>
    m().workspace.searchLists(
      props.options().some(isForeign) ? "" : (props.workspace?.() ?? ""),
    );

  let triggerRef: HTMLButtonElement | undefined;
  let searchRef: HTMLLabelElement | undefined;
  let panelRef: HTMLDivElement | undefined;
  let inputRef: HTMLInputElement | undefined;
  let listRef: HTMLDivElement | undefined;

  const scrollSelectedIntoView = (index: number) => {
    const el = listRef?.querySelector(`[data-index="${index}"]`);
    el?.scrollIntoView({ block: "nearest" });
  };

  // Anchor the panel under the filter box. Portaled to <body> rather than
  // positioned inside the header, because .task-dialog is a scroll
  // container and would clip it — which also means the box can move
  // under us, hence the scroll / resize repositioning below.
  const place = () => {
    const panel = panelRef;
    const anchor = searchRef?.getBoundingClientRect();
    if (!panel || !anchor) return;
    const width = Math.max(MIN_WIDTH, Math.round(anchor.width));
    // Written before measuring: the rows' wrapping, and so the panel's
    // height, follow the width.
    panel.style.width = `${width}px`;
    const below = anchor.bottom + GUTTER;
    const fitsBelow = below + panel.offsetHeight <= window.innerHeight - MARGIN;
    const top = fitsBelow
      ? below
      : Math.max(MARGIN, anchor.top - GUTTER - panel.offsetHeight);
    const left = Math.min(
      anchor.left,
      window.innerWidth - panel.offsetWidth - MARGIN,
    );
    setPos({ top, left: Math.max(MARGIN, left), width });
  };

  // Always called from an event handler. Restoring the focus needs the
  // trigger shown again, so the close is flushed to the DOM first.
  const close = (restoreFocus = true) => {
    setOpen(false);
    if (restoreFocus) {
      flush();
      triggerRef?.focus();
    }
  };

  const commit = (opt: ListOption) => {
    props.onChange(opt);
    close();
  };

  const toggle = () => {
    if (open()) {
      close();
      return;
    }
    // Every open starts from a clean filter showing all lists, with the
    // item's current list under the cursor — so Enter straight after
    // opening is a no-op rather than a surprise move.
    setQuery("");
    const at = props.options().findIndex((o) => !isForeign(o) && o.id === props.value());
    setSelectedIndex(at === -1 ? 0 : at);
    const anchor = triggerRef?.getBoundingClientRect();
    if (anchor) {
      setPos({
        left: anchor.left,
        top: anchor.bottom + GUTTER,
        width: Math.max(MIN_WIDTH, Math.round(anchor.width)),
      });
    }
    setOpen(true);
    // Straight away, not only in the frame below: the trigger that had
    // the focus is hidden now, and the task dialog's focus trap would
    // otherwise find the focus on nothing. Flushed first so the filter
    // box is mounted (and `inputRef` is the new one).
    flush();
    inputRef?.focus();
  };

  // Land focus in the filter box on open, and correct the seeded position
  // now that the panel has a measurable height. rAF so both run against
  // the committed DOM.
  createEffect(open, (isOpen) => {
    if (!isOpen) return;
    requestAnimationFrame(() => {
      place();
      inputRef?.focus();
      scrollSelectedIntoView(selectedIndex());
    });
  });
  // Filtering changes the panel's height, which matters when it had to
  // flip above the trigger. (Tracking `open` too places it once more on
  // opening, ahead of the frame above; harmless.)
  createEffect(
    () => {
      items();
      return open();
    },
    (isOpen) => {
      if (isOpen) place();
    },
    { defer: true },
  );

  // While open: Escape and outside-click dismissal. Escape is taken at
  // capture depth and stopped dead — otherwise it reaches the task
  // dialog behind us, which would close the whole thing rather than just
  // the picker.
  createEffect(open, (isOpen) => {
    if (!isOpen) return;

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      e.stopImmediatePropagation();
      close();
    };
    const onPointerDown = (e: MouseEvent) => {
      const target = e.target as Node;
      if (panelRef?.contains(target) || searchRef?.contains(target)) return;
      // Focus goes wherever the click lands, so don't yank it back.
      close(false);
    };
    // Capture phase so scrolling the task dialog itself counts, not just
    // the window — the panel is portaled out of that scroll container.
    const reposition = () => place();

    document.addEventListener("keydown", onKeyDown, true);
    // Defer the outside-click listener a tick so the click that opened
    // the panel doesn't immediately close it.
    const timer = window.setTimeout(() => {
      document.addEventListener("mousedown", onPointerDown);
    }, 0);
    window.addEventListener("resize", reposition);
    document.addEventListener("scroll", reposition, true);

    return () => {
      document.removeEventListener("keydown", onKeyDown, true);
      window.clearTimeout(timer);
      document.removeEventListener("mousedown", onPointerDown);
      window.removeEventListener("resize", reposition);
      document.removeEventListener("scroll", reposition, true);
    };
  });

  const onInputKeyDown = (e: KeyboardEvent) => {
    const list = items();
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      if (!list.length) return;
      const next =
        e.key === "ArrowDown"
          ? (selectedIndex() + 1) % list.length
          : (selectedIndex() - 1 + list.length) % list.length;
      setSelectedIndex(next);
      scrollSelectedIntoView(next);
      return;
    }
    if (e.key === "Enter") {
      // Swallowed either way: Enter must not reach the task dialog's
      // title field behind the panel.
      e.preventDefault();
      const opt = list[selectedIndex()];
      if (opt) commit(opt);
    }
  };

  return (
    <>
      <button
        ref={triggerRef}
        type="button"
        class="task-dialog-list"
        tabindex={0}
        aria-label={m().workspace.moveToList}
        aria-haspopup="listbox"
        aria-expanded={open() ? "true" : "false"}
        aria-controls={open() ? listboxId : undefined}
        // Kept mounted under the filter box that stands in for it, so
        // closing has a trigger to hand the focus back to.
        style={{ display: open() ? "none" : undefined }}
        onClick={toggle}
      >
        {/* Same glyph rules as the option rows below, so the trigger reads
            as the selected row lifted out of the panel. Nothing renders
            while a new capture has no list yet. */}
        <Show when={selected()}>
          {(opt) => (
            <Show
              when={opt().icon}
              fallback={
                <span
                  class="task-dialog-list-icon"
                  aria-hidden="true"
                  innerHTML={listGlyph(opt().id, opt().calendar)}
                />
              }
            >
              {(icon) => (
                <span
                  class="task-dialog-list-icon task-dialog-list-icon-emoji"
                  aria-hidden="true"
                >
                  {icon()}
                </span>
              )}
            </Show>
          )}
        </Show>
        <span class="task-dialog-list-value">{selected()?.name}</span>
        <Show when={selected() && props.workspace?.()}>
          {(ws) => (
            <span class="task-dialog-list-workspace">
              <span
                class="task-dialog-list-workspace-icon"
                aria-hidden="true"
                innerHTML={usersSvg}
              />
              {ws()}
            </span>
          )}
        </Show>
        <span
          class="task-dialog-list-caret"
          aria-hidden="true"
          innerHTML={caretSortSvg}
        />
      </button>
      <Show when={open()}>
        {/* The trigger as a filter box: same pill, a magnifier where the
            list's glyph was. Inside the task dialog, so its focus trap
            leaves the caret here. */}
        <label ref={searchRef} class="task-dialog-list task-dialog-list-search">
          <span
            class="task-dialog-list-icon"
            aria-hidden="true"
            innerHTML={searchSvg}
          />
          <input
            ref={inputRef}
            type="text"
            role="combobox"
            autocomplete="off"
            aria-expanded="true"
            aria-controls={listboxId}
            aria-autocomplete="list"
            aria-activedescendant={
              items().length ? optionId(selectedIndex()) : undefined
            }
            placeholder={searchLabel()}
            aria-label={searchLabel()}
            value={query()}
            onInput={(e) => {
              setQuery(e.currentTarget.value);
              // Filtering invalidates the old cursor position; the
              // best match is now the top row.
              setSelectedIndex(0);
              scrollSelectedIntoView(0);
            }}
            onKeyDown={onInputKeyDown}
            // Tabbing on shuts the picker; a press on a row never takes
            // the focus (the panel's mousedown below), so this is only
            // ever the caret really leaving.
            onBlur={(e) => {
              const to = e.relatedTarget as Node | null;
              if (to && panelRef?.contains(to)) return;
              if (open()) close(false);
            }}
          />
        </label>
        <Portal>
          {/* data-kb-top-layer exempts the panel from the task dialog's
              aria-hide-outside sweep. */}
          <div
            ref={panelRef}
            class="list-picker palette"
            data-kb-top-layer
            style={{
              left: `${pos().left}px`,
              top: `${pos().top}px`,
              width: `${pos().width}px`,
            }}
            // Keeps the caret in the filter box through a click on a row
            // or a drag of the scrollbar.
            onMouseDown={(e) => e.preventDefault()}
          >
            <div
              ref={listRef}
              id={listboxId}
              role="listbox"
              class="palette__results"
            >
              <For each={items()}>
                {(opt, i) => (
                  <div
                    id={optionId(i())}
                    data-index={i()}
                    role="option"
                    aria-selected={i() === selectedIndex() ? "true" : "false"}
                    class={[
                      "palette__item",
                      { "palette__item--selected": i() === selectedIndex() },
                    ]}
                    onMouseMove={(e) => onRowMouseMove(e, i())}
                    onClick={() => commit(opt)}
                  >
                    {/* Same glyphs the nav uses: the archive mark for the
                        reserved Home list, otherwise a list's chosen emoji
                        or the default file glyph. */}
                    <Show
                      when={opt.icon}
                      fallback={
                        <span
                          class="palette__item-icon"
                          aria-hidden="true"
                          innerHTML={listGlyph(opt.id, opt.calendar)}
                        />
                      }
                    >
                      {(icon) => (
                        <span
                          class="palette__item-icon palette__item-icon-emoji"
                          aria-hidden="true"
                        >
                          {icon()}
                        </span>
                      )}
                    </Show>
                    <span class="palette__item-name">{opt.name}</span>
                    <WorkspaceTag option={opt} />
                    <CurrentTick
                      current={!isForeign(opt) && opt.id === props.value()}
                    />
                  </div>
                )}
              </For>
              <Show when={items().length === 0}>
                <div class="palette__empty">
                  {m().workspace.noMatchingLists}
                </div>
              </Show>
            </div>
          </div>
        </Portal>
      </Show>
    </>
  );
}
