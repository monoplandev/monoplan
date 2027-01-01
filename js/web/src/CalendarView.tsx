// The Calendar view: dated items on primavera-ui's week grid
// (`@primavera-ui/cal`), a sidebar view of its own beside the
// Agenda (`Upcoming.tsx`). A first, tepid integration: the grid renders
// what `docs.calendarItems()` holds, and its intents write back through
// the routed app.
//
// The grid takes `Date`s, moments on this device; `when` is floating wall
// time, already device-local for a value fixed to a zone. The adapter
// below builds every `Date` from local parts and writes back with local
// getters (the cal's `spec.md` "Adapting floating sources"); `setItemWhen`
// re-expresses a device-local value in the item's zone when it has one.

import { createEffect, createMemo, createSignal, flush, onCleanup, onSettled, untrack } from "solid-js";
import { loadAllDayExpanded, saveAllDayExpanded } from "./calendarAllDay.ts";
import { calendarDays } from "./calendarDays.ts";
import { ContextMenu } from "./ContextMenu.tsx";
import { trackOverlay } from "./overlay.ts";
import {
  ALL_DAY_TOGGLE_EVENT,
  CONTEXT_MENU_EVENT,
  DRAFT_CHANGE_EVENT,
  EVENT_CHANGE_INTENT,
  EVENT_CONTEXT_MENU_EVENT,
  EVENT_CREATE_INTENT,
  EVENT_DELETE_INTENT,
  EVENT_PASTE_INTENT,
  EventDB,
  PrimaveraCal,
  RANGE_CHANGE_EVENT,
  SELECTION_CHANGE_EVENT,
  type AllDayToggleDetail,
  type CalendarEventConstructorProps,
  type ContextMenuDetail,
  type DraftChangeDetail,
  type EventContextMenuDetail,
  type EventPasteIntentDetail,
  type PastePoint,
  type RangeChangeDetail,
  wholeSeriesChanges,
  type EventChangeIntentDetail,
  type EventDeleteIntentDetail,
} from "@primavera-ui/cal";
import {
  allDayEndOffset,
  calendarDayDiff,
  DEFAULT_DURATION_MINUTES,
  localDateStamp,
  parseLocalDateParts,
  timeFormatPref,
  whenDay,
  whenTime,
} from "./format.tsx";
import { isBinned, isClosed, isEvent, type ItemView } from "./sync/store.ts";
import type { DocsLayer } from "./sync/docs.ts";
import { useAppI18n } from "./i18n.tsx";
import { calSeries, namesWeekdays } from "./repeat.ts";
import type { DayRange } from "./Upcoming.tsx";
import {
  ItemContextMenu,
  type ItemMenuSelection,
  type RevealTarget,
} from "./ItemContextMenu.tsx";

const DAY_MINUTES = 24 * 60;

/** What the grid draws for one item, or null for one it doesn't show.
 *  `untitled` stands in for the title of an item that has none. */
function toCalEvent(it: ItemView, untitled: string): CalendarEventConstructorProps | null {
  if (!it.when || isBinned(it)) return null;
  const series = it.repeat ? calSeries(it.when, it.repeat) : undefined;
  const day = parseLocalDateParts(series?.day ?? whenDay(it.when));
  if (!day) return null;
  // One colour for now, the grid's blue: tasks (were green) and closed
  // items (were graphite) included.
  const color = "cornflower" as const;
  // A task carries `done` and the grid draws its checkbox; an event
  // leaves it out (no box to tick, as on the agenda). Cancelled reads as
  // ticked, as the agenda's box does.
  const done = isEvent(it) ? undefined : isClosed(it);
  const base = { id: it.id, source: it.docId, title: it.text || untitled, color, done,
    recurrence: series?.recurrence };
  const t = whenTime(it.when);
  if (!t) {
    const end = new Date(day);
    end.setDate(end.getDate() + allDayEndOffset(it.duration) + 1);
    return { ...base, start: day, end, allDay: true };
  }
  const start = new Date(day.getFullYear(), day.getMonth(), day.getDate(), t.hour, t.minute);
  const end = new Date(start.getTime() + (it.duration ?? DEFAULT_DURATION_MINUTES) * 60_000);
  return { ...base, start, end, allDay: false };
}

/** The `when` / `duration` pair for a span on the grid. */
function fromSpan(
  start: Date,
  end: Date,
  allDay: boolean,
): { when: string; duration: number | null } {
  if (allDay) {
    const days = Math.max(1, calendarDayDiff(end, start));
    return { when: localDateStamp(start), duration: days > 1 ? days * DAY_MINUTES : null };
  }
  const hh = String(start.getHours()).padStart(2, "0");
  const mm = String(start.getMinutes()).padStart(2, "0");
  const minutes = Math.max(1, Math.round((end.getTime() - start.getTime()) / 60_000));
  return { when: `${localDateStamp(start)}T${hh}:${mm}`, duration: minutes };
}

function resolvedTheme(): "light" | "dark" {
  return document.documentElement.dataset.theme === "dark" ? "dark" : "light";
}

/** What the Workspace can ask of the mounted grid. */
export interface CalendarImperative {
  /** Bring a day (`YYYY-MM-DD`) on screen: its week, Monday first,
   *  unless the day is already showing. */
  showDay(day: string): void;
  /** Scroll to this week, Monday first: the header's "Today". */
  showToday(): void;
  /** Scroll a week back (-1) or on (1); taps accumulate mid-scroll. */
  stepWeek(dir: -1 | 1): void;
  /** Give the grid keyboard focus (the side pane handing it back). */
  focus(): void;
  /** Select one item on the grid (a capture just committed); an item
   *  the grid hasn't drawn yet picks the selection up when it is. */
  select(id: string): void;
  /** The ids selected on the grid. */
  selectedIds(): string[];
  /** These items were copied: the grid holds them for its own Paste. */
  holdCopy(ids: readonly string[]): void;
  /** Paste the held copy at the time marked on the grid (a click on
   *  empty grid). False with nothing held or no time marked. */
  paste(): boolean;
}

export function CalendarView(props: {
  docs: DocsLayer;
  /** Select an item: shown in the side panel. */
  onOpen: (id: string) => void;
  /** The grid's selection when it changes: its one id, or null for
   *  none or several. The side pane follows it, as it does a list's
   *  selected row. */
  onSelection?: (id: string | null) => void;
  /** The user deselected the grid's one selected item (a tap on empty
   *  grid, Escape, a new draft): the side pane closes it. Not called when
   *  the item left the grid (deleted, or its date cleared in the pane). */
  onDeselect?: (id: string) => void;
  /** A span drafted on empty grid: start a capture on it (its start,
   *  and the minutes it runs for; null for a single all-day day). */
  onDraft: (when: string, duration: number | null) => void;
  /** Whether the capture `onDraft` started is still open: the span stays
   *  highlighted until it isn't (committed or cancelled). */
  drafting: () => boolean;
  /** The grid dropped the span itself (a tap elsewhere, Escape, pressing
   *  an event, a new drag replacing it): end the capture. */
  onDraftEnd: () => void;
  /** The days on screen, when they change, and null on unmount: the
   *  sidebar's mini calendar shades them, as it does the agenda's. */
  onVisibleRange?: (range: DayRange | null) => void;
  /** The grid's handle once mounted, null on unmount. */
  ref?: (handle: CalendarImperative | null) => void;
  /** Context menu wiring, as the list rows take it (`ItemContextMenu`):
   *  a right-click on an event selects it and opens the item menu. */
  duplicateBlock: (sourceIds: readonly string[]) => void;
  copyBlock: (sourceIds: readonly string[]) => void;
  /** Paste on the grid: clone each source item at its new `when`
   *  (device-local, as `fromSpan` writes it), everything else carried. */
  pasteBlock: (sourceIds: readonly string[], whens: ReadonlyMap<string, string>) => void;
  onReveal?: (id: string, where: RevealTarget) => void;
  onMoveToList?: (ids: readonly string[]) => void;
  listLabel?: (listId: string, docId?: string, dated?: boolean) => string;
}) {
  const { m, locale } = useAppI18n();
  const db = new EventDB();
  const cal = new PrimaveraCal(db);
  let host!: HTMLDivElement;
  let themeObserver: MutationObserver | undefined;
  // Set while `select` writes the grid's selection.
  let selecting = false;
  // The grid's one selected id, for `onDeselect`.
  let selectedId: string | null = null;

  // Set while the items are replayed into the db (the effect below).
  let replaying = false;

  // A repeating event is one item drawn many times: each occurrence has
  // an id of the grid's own, and the rest of the app only knows the
  // item's.
  const itemIdOf = (id: string): string => db.get(id)?.series?.id ?? id;
  const selectedItems = (): string[] => [...new Set([...cal.selection.ids].map(itemIdOf))];
  /** What to select on the grid for an item: of a repeating event, the
   *  first occurrence on screen, else the first there is. */
  const gridIdOf = (id: string): string => {
    const event = db.get(id);
    if (!event?.recurrence) return id;
    const later = new Date(event.start);
    later.setDate(later.getDate() + 62);
    const shown = cal.visibleRange;
    return (
      [shown, { start: event.start, end: later }]
        .flatMap((r) => (r ? db.getEvents(r.start, r.end) : []))
        .find((e) => e.series?.id === id)?.id ?? id
    );
  };

  // Followed, not entered: no `onOpen` for a selection we write.
  const selectQuietly = (ids: string[]) => {
    selecting = true;
    try {
      cal.selection.set(ids);
    } finally {
      selecting = false;
    }
  };

  // The item menu. The whole grid is its one Kobalte trigger, live only
  // for a context menu press the grid reports on an event
  // (`cal-event-contextmenu`, fired from inside the native `contextmenu`
  // before that one bubbles to the trigger). The grid has selected the
  // event by then. Its event is left unprevented: the trigger takes the
  // native one, and would stand down on one already prevented. `menuOff`
  // is a plain flag read through a call, so the trigger sees it in the
  // same event that set it.
  let menuOff = true;
  let menuAimed = false;
  const isMenuOff = () => menuOff;
  const [menuId, setMenuId] = createSignal<string | null>(null);
  // The last item kept if it leaves while the menu is up, so the menu
  // can still close.
  const menuItem = createMemo<ItemView | undefined>((prev) => {
    const id = menuId();
    return (id !== null ? props.docs.getItem(id) : undefined) ?? prev;
  });
  const onEventMenu = (e: Event) => {
    const { detail } = e as CustomEvent<EventContextMenuDetail>;
    const id = detail.series?.id ?? detail.id;
    if (!props.docs.getItem(id)) return;
    menuAimed = true;
    setMenuId(id);
    // The menu opens in this same task and reads the item.
    flush();
  };
  // The native press reaching the trigger: on empty grid nothing aimed
  // it, and the browser's own menu shows.
  const onNativeMenu = () => {
    menuOff = !menuAimed;
    menuAimed = false;
  };
  // Paste. The grid keeps its own clipboard of the events copied on it
  // (`holdCopy`, beside the system clipboard the copy also writes). A
  // right-click on empty grid with something held marks the point and
  // opens a one-entry menu on an outer trigger around the item menu's:
  // the item menu's trigger stands down (nothing aimed it) and the
  // native press bubbles on to this one. The grid's event is left
  // unprevented for the same reason as above, so the point is marked
  // here instead of by the grid.
  let pasteOff = true;
  let pasteAimed = false;
  let pastePoint: PastePoint | null = null;
  const isPasteOff = () => pasteOff;
  const [pasteOpen, setPasteOpen] = createSignal(false);
  trackOverlay(pasteOpen);
  const onGridMenu = (e: Event) => {
    if (cal.clipboard.size === 0) return;
    const { date, allDay } = (e as CustomEvent<ContextMenuDetail>).detail;
    pastePoint = { date, allDay };
    pasteAimed = true;
    // One mark at a time: this point takes over from a clicked one.
    cal.timeFocus.clear();
    cal.clipboard.mark(pastePoint);
  };
  const onNativePasteMenu = () => {
    pasteOff = !pasteAimed;
    pasteAimed = false;
  };
  const onPasteOpenChange = (open: boolean) => {
    setPasteOpen(open);
    if (!open) cal.clipboard.dismiss();
  };

  // The grid's selection as the menu reads it. The grid selects the
  // pressed event itself (it has no outline for the menu's target).
  const menuSelection: ItemMenuSelection = {
    isSelected: (id) => selectedItems().includes(String(id)),
    getSelectedKeys: selectedItems,
  };

  // Replay the items into the db: writes it already holds are no-ops
  // there, so a full replay on every change only redraws what moved.
  createEffect(
    () => {
      const out: CalendarEventConstructorProps[] = [];
      const untitled = m().workspace.untitled;
      for (const it of props.docs.calendarItems()) {
        const ev = toCalEvent(it, untitled);
        if (ev) out.push(ev);
      }
      return out;
    },
    (events) => {
      const keep = new Set(events.map((e) => e.id!));
      // An edit to a repeating event can take away the occurrence that
      // is selected (its rule or its first day changed, in the pane as
      // like as not). The grid then drops it, which is not the user
      // deselecting: the item keeps the selection, on another one.
      const held = selectedId;
      const before = [...cal.selection.ids].join();
      replaying = true;
      try {
        db.batch(() => {
          db.upsert(events);
          const gone = [...db.idMap.keys()].filter((id) => !keep.has(id));
          if (gone.length) db.delete(gone);
        });
      } finally {
        replaying = false;
      }
      if (held !== null && cal.selection.ids.size === 0 && db.has(held)) {
        selectQuietly([gridIdOf(held)]);
      } else if ([...cal.selection.ids].join() !== before) {
        reportSelection(true);
      }
      db.ready = true;
    },
  );

  createEffect(
    () => timeFormatPref(),
    (pref) => {
      const hour12 =
        pref === "12h" ||
        (pref === "auto" &&
          new Intl.DateTimeFormat(undefined, { hour: "numeric" }).resolvedOptions().hour12 === true);
      cal.setTimeFormat(hour12 ? "12hr" : "24hr");
    },
  );

  // The grid in the app's language: day headings and the time zone
  // worded by `Intl` from the locale, the grid's own few words from the
  // messages.
  createEffect(
    () => ({ locale: locale(), m: m() }),
    ({ locale, m }) => {
      cal.setLocale(locale, {
        allDay: m.when.allDay,
        allDayEvents: m.calendar.allDayEvents,
        task: m.calendar.task,
        eventCount: m.calendar.eventCount,
      });
    },
  );

  // The day columns shown, as the header's menu has them
  // (`calendarDays.ts`).
  createEffect(
    () => calendarDays(),
    (count) => cal.setDaysVisible(count),
  );

  // The capture ended (committed, cancelled, or replaced by another):
  // drop the span it was drafted from.
  createEffect(
    () => props.drafting(),
    (open) => {
      if (!open) cal.create.discard();
    },
  );

  // Tell the app which item the grid has selected; `quietly` when it
  // was not the user who selected it.
  const reportSelection = (quietly: boolean) => {
    const ids = selectedItems();
    const only = ids.length === 1 ? ids[0] : null;
    props.onSelection?.(only);
    if (only !== null && !quietly) props.onOpen(only);
    // An event leaving the db drops out of the selection after the db
    // has forgotten it, so one still held was deselected by the user.
    const prev = selectedId;
    selectedId = only;
    if (ids.length === 0 && prev !== null && db.has(prev)) props.onDeselect?.(prev);
  };

  onSettled(() => {
    cal.changeTheme(resolvedTheme());
    cal.setDaysVisible(untrack(calendarDays));
    cal.mount(host);

    // The all-day row as this device left it (`calendarAllDay.ts`); the
    // grid mounts it collapsed. Restored before the listener goes on, so
    // only a change made here is written.
    if (loadAllDayExpanded()) cal.allDayEvents?.expand();
    host.addEventListener(ALL_DAY_TOGGLE_EVENT, (e) => {
      saveAllDayExpanded((e as CustomEvent<AllDayToggleDetail>).detail.expanded);
    });

    // Follow the app's theme (`theme.ts` sets it on <html>).
    themeObserver = new MutationObserver(() => cal.changeTheme(resolvedTheme()));
    themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });

    const onChange = (e: Event) => {
      // A change to an occurrence is made to its whole series: there is
      // no editing one alone yet.
      const changes = wholeSeriesChanges(
        db,
        (e as CustomEvent<EventChangeIntentDetail>).detail.changes,
      );
      const app = props.docs.routed;
      app.withActionBatch(() => {
        for (const { id, patch } of changes) {
          const current = db.get(id);
          const it = props.docs.getItem(id);
          if (!current || !it) continue;
          // A task's checkbox: the patch holds `done` alone.
          if (patch.done !== undefined) {
            if (patch.done !== isClosed(it)) app.setDone(id, patch.done);
            continue;
          }
          const next = fromSpan(
            patch.start ?? current.start,
            patch.end ?? current.end,
            patch.allDay ?? current.allDay,
          );
          // Its rule names its weekdays: a drag to another day only has a
          // new time to give.
          if (it.repeat && namesWeekdays(it.repeat)) {
            next.when = whenDay(it.when!) + next.when.slice(10);
          }
          if (next.when !== it.when) app.setItemWhen(id, next.when);
          if (next.duration !== (it.duration ?? null)) app.setItemDuration(id, next.duration);
        }
      });
    };
    const onDelete = (e: Event) => {
      const { events } = (e as CustomEvent<EventDeleteIntentDetail>).detail;
      // An occurrence takes its series with it, once however many of
      // them are selected.
      const ids = [...new Set(events.map((r) => r.series?.id ?? r.id))];
      if (ids.length) props.docs.routed.setBinnedMany(ids, true);
    };
    // Drafts go to the side panel's capture: the grid has no editor of
    // its own here. The highlight stays while that capture is open
    // (`drafting`); a draft the grid drops ends the capture. Replacing a
    // draft emits null before the new one, so null always ends it.
    const onDraft = (e: Event) => {
      const { draft } = (e as CustomEvent<DraftChangeDetail>).detail;
      if (!draft) {
        props.onDraftEnd();
        return;
      }
      const { when, duration } = fromSpan(draft.start, draft.end, draft.allDay);
      props.onDraft(when, duration);
    };
    const onSelect = () => {
      if (!replaying) reportSelection(selecting);
    };
    host.addEventListener(EVENT_CHANGE_INTENT, onChange);
    host.addEventListener(EVENT_DELETE_INTENT, onDelete);
    host.addEventListener(DRAFT_CHANGE_EVENT, onDraft);
    host.addEventListener(SELECTION_CHANGE_EVENT, onSelect);
    host.addEventListener(EVENT_CONTEXT_MENU_EVENT, onEventMenu);
    host.addEventListener(CONTEXT_MENU_EVENT, onGridMenu);
    // The earliest copy starts at the point, the rest keep their offsets
    // from it; a span keeps its length, so only `when` moves.
    const onPaste = (e: Event) => {
      const { events } = (e as CustomEvent<EventPasteIntentDetail>).detail;
      const whens = new Map<string, string>();
      for (const ev of events) {
        // One clone per item: of several occurrences copied, the first.
        const id = ev.from.series?.id ?? ev.from.id;
        if (!whens.has(id)) whens.set(id, fromSpan(ev.start, ev.end, ev.allDay).when);
      }
      if (whens.size) props.pasteBlock([...whens.keys()], whens);
    };
    host.addEventListener(EVENT_PASTE_INTENT, onPaste);
    // `end` is the midnight after the last day shown; the range is
    // inclusive day stamps.
    const onRange = (e: Event) => {
      const { start, end } = (e as CustomEvent<RangeChangeDetail>).detail;
      const last = new Date(end.getFullYear(), end.getMonth(), end.getDate() - 1);
      props.onVisibleRange?.({ from: localDateStamp(start), to: localDateStamp(last) });
    };
    host.addEventListener(RANGE_CHANGE_EVENT, onRange);
    // Drafts are never committed through the grid (the capture creates
    // the item), so no create intent should arrive.
    host.addEventListener(EVENT_CREATE_INTENT, (e) => e.stopPropagation());
    // The listeners go with the host element.

    // The grid's index of the first visible day (what `visibleRange`
    // rounds to), and an animated scroll to a date's day by it.
    const dayIndex = (): number | null => {
      const el = cal.scrollable;
      if (!el) return null;
      const { dayPx, timeColWidth } = cal.transform;
      return Math.round((el.scrollLeft + timeColWidth) / dayPx);
    };
    const animateTo = (date: Date) => {
      const index = dayIndex();
      const shown = cal.visibleRange;
      if (index === null || !shown) return;
      cal.snapTarget = index + calendarDayDiff(date, shown.start);
      cal.animateScrollToDay(cal.snapTarget);
    };

    props.ref?.({
      showDay(day) {
        const date = parseLocalDateParts(day);
        if (!date) return;
        const shown = cal.visibleRange;
        if (shown && date >= shown.start && date < shown.end) return;
        const monday = new Date(date);
        monday.setDate(date.getDate() - ((date.getDay() + 6) % 7));
        // A weekend day on the five-day grid is past its week's
        // columns: start on the day itself.
        const inWeek = calendarDayDiff(date, monday) < untrack(calendarDays);
        cal.scrollTo(inWeek ? monday : date);
      },
      showToday() {
        const today = new Date();
        const monday = new Date(today.getFullYear(), today.getMonth(), today.getDate());
        monday.setDate(monday.getDate() - ((monday.getDay() + 6) % 7));
        animateTo(monday);
      },
      stepWeek(dir) {
        const index = dayIndex();
        if (index === null) return;
        // From the day a scroll in flight is headed for, so taps add up.
        cal.snapTarget = (cal.snapTarget ?? index) + dir * 7;
        cal.animateScrollToDay(cal.snapTarget);
      },
      focus() {
        cal.scrollable?.focus({ preventScroll: true });
      },
      select(id) {
        selectQuietly([gridIdOf(id)]);
      },
      selectedIds() {
        return selectedItems();
      },
      holdCopy(ids) {
        // The occurrences picked, not their series' first.
        const picked = [...cal.selection.ids].filter((id) => ids.includes(itemIdOf(id)));
        cal.clipboard.copy(picked.length ? picked : ids);
      },
      paste() {
        return cal.clipboard.paste(cal.timeFocus.point);
      },
    });
  });
  onCleanup(() => {
    themeObserver?.disconnect();
    cal.cleanUp();
    props.onVisibleRange?.(null);
    props.ref?.(null);
  });

  return (
    <ContextMenu onOpenChange={onPasteOpenChange}>
    <ContextMenu.Trigger
      style={{ display: "contents" }}
      disabled={isPasteOff()}
      onPointerDown={() => (pasteOff = true)}
      onContextMenu={onNativePasteMenu}
    >
    <ItemContextMenu
      item={menuItem}
      app={props.docs.routed}
      selection={menuSelection}
      viewKind="calendar"
      duplicateBlock={props.duplicateBlock}
      copyBlock={props.copyBlock}
      onOpen={props.onOpen}
      onReveal={props.onReveal}
      onMoveToList={props.onMoveToList}
      listLabel={props.listLabel}
    >
      <ContextMenu.Trigger
        class="cal-host"
        ref={host}
        disabled={isMenuOff()}
        // A touch long-press never opens it by the trigger's own timer.
        onPointerDown={() => (menuOff = true)}
        onContextMenu={onNativeMenu}
      />
    </ItemContextMenu>
    </ContextMenu.Trigger>
    <ContextMenu.Portal>
      <ContextMenu.Content class="context-menu-content">
        <ContextMenu.Item
          class="context-menu-item"
          onSelect={() => cal.clipboard.paste(pastePoint)}
        >
          <span>{m().common.paste}</span>
        </ContextMenu.Item>
      </ContextMenu.Content>
    </ContextMenu.Portal>
    </ContextMenu>
  );
}
