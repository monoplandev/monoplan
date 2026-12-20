// Board view of one list (spec/board.md). A second lens over the same
// Open projection the list view renders: five fixed lanes driven by
// item lifecycle — Backlog | Todo | In Progress | Review | Done — with
// no user-created, renamed, reordered, or deleted lanes. The lane *set*
// is fixed; lane *visibility* is not: a client may hide lanes (all but
// one), a display-only local preference owned by the workspace.
//
// The four open lanes are views of the list's single Open order,
// partitioned by each item's workflow register state; Done is the list's
// done-but-not-binned items, sorted by the register's transition time.
// Every lane hosts its own Dnd instance, so within-lane reorders use the
// standard placeholder/nudge machinery. Cross-lane drops ride the dnd's
// foreign-drop-zone contract: each lane carries a `data-drop-column-id`,
// a document-level `primavera-dnd-dragend` listener hit-tests the
// pointer and consumes the drag (preventDefault suppresses the source
// lane's snap-back reorder), and the move maps to a `setItemLifecycle`
// (the target lane *is* the target state) — the lane-drop primitive —
// plus an optional same-commit reorder within the shared Open order.

import {
  createEffect,
  createMemo,
  createSignal,
  For,
  onCleanup,
  Show,
} from "solid-js";
import { Tooltip } from "@kobalte/core/tooltip";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { Dnd, DndSelection, type DndImperative, type DndOp } from "./dnd/solid";
import type { DndDragEventDetail } from "./dnd";
import checkSvg from "./icons/check.svg?raw";
import plusSvg from "./icons/plus.svg?raw";
import { laneLabel, useAppI18n } from "./i18n.tsx";
import { isOverlayOpen } from "./overlay.ts";
import { Row } from "./Row.tsx";
import type { BoardDraftPlace } from "./boardDraft.ts";
import { planReorderMoves } from "./reorder.ts";
import {
  isBinned,
  isClosed,
  OPEN_STATES,
  type DocApp,
  type ItemActions,
  type ItemView,
  type WorkflowState,
} from "./sync/store.ts";
import type { RevealTarget } from "./ItemContextMenu.tsx";

/** Fixed lane keys — the workflow state names plus `done`; used as DOM
 *  `data-drop-column-id` attributes and as the keys of the per-lane
 *  handle / selection maps. Item ids are uuid-v7 hex or `inbox`, so
 *  these plain words can never collide with one. */
const DONE_LANE: WorkflowState = "done";

/** Imperative handle the workspace holds to steer focus back into the
 *  board (e.g. after the detail dialog closes), mirroring the list view's
 *  `DndImperative.focus`. */
export type BoardImperative = {
  focusActive: () => void;
  focusedOpenLane: () => WorkflowState | undefined;
  /** Empty every lane's selection (a draft card that settled leaves its
   *  own key behind in its lane's). */
  clearSelection: () => void;
};

/** The draft card a lane is showing (`Workspace.startBoardDraft`): a
 *  pseudo-item that is in no store, drawn at `slot` among `lane`'s cards
 *  with its title open for typing. */
export type BoardDraft = { item: ItemView; lane: WorkflowState; slot: number };

/** Fixed card height — the `itemHeight` passed to each lane's Dnd. The
 *  foreign-drag preview (placeholder/nudge) and its insertion-slot math
 *  live in the Dnd controller now; the board only needs this to size the
 *  cards uniformly. Board cards are taller than list rows so the title can
 *  wrap to two lines (see `.board-col-dnd .row-text` in styles.css). */
const CARD_HEIGHT = 80;

/** Px gutter below each card within its fixed slot — mirrors the card's
 *  `height: calc(100% - 6px)` so the drop placeholder lines up with the
 *  cards. Passed to each lane's Dnd. */
const CARD_GAP = 6;

/** Mirrors `.row.row-card`'s border-radius so the drop placeholder and the
 *  drag-overlay clones take the card's corners. */
const CARD_RADIUS = 8;

/** Pointer-driven horizontal autoscroll for the board strip. */
const H_SCROLL_EDGE = 48;
const H_SCROLL_STEP = 14;

export function Board(props: {
  app: DocApp;
  /** What each card and its context menu act through: the routed layer,
   *  so the star reads (and the menu writes) the account's Focus. The
   *  list's own `app` only knows its doc's local lens, which is empty
   *  for a shared doc: its items are pinned as foreign refs in Home. */
  rowApp: ItemActions;
  listId: string;
  onOpen: (id: string) => void;
  /** Row context-menu jump to the item's other appearance (the Focus
   *  lens). Forwarded to each card. */
  onReveal?: (id: string, where: RevealTarget) => void;
  /** Resolves an item's assignee for its card's avatar (see `Row`). */
  assigneeOf?: (item: ItemView) => { accountId: string; email: string | null } | null;
  /** Row context-menu move-to-list (opens the workspace's move palette).
   *  Forwarded to each card. */
  onMoveToList?: (ids: readonly string[]) => void;
  openOnTap: () => boolean;
  duplicateBlock: (sourceIds: readonly string[]) => void;
  copyBlock: (sourceIds: readonly string[]) => void;
  /** Start a draft card in an open lane (the "+" in its header).
   *  The Done lane has no capture. */
  onAddItem: (lane: WorkflowState, place: BoardDraftPlace) => void;
  /** The draft card, or null. The workspace owns it (and its expansion,
   *  below) as it does the list view's draft row. */
  draft?: () => BoardDraft | null;
  /** The key of the card being typed in: the draft's, or null. */
  expandedKey?: () => string | null;
  /** A lane's Dnd collapsed the draft (Escape, Enter, a click away). */
  onDraftCollapse?: () => void;
  /** The draft card settled / was typed in (see `Row`). */
  onDraftSettle?: (text: string, chain: boolean, blur: boolean) => boolean;
  onDraftInput?: (text: string) => void;
  /** Ids to select and scroll into view once they land in their (shared)
   *  lane — a capture, a duplicated block, or a find pick; `null`
   *  when nothing pending. */
  revealIds?: () => string[] | null;
  /** Reveal without taking the keyboard: the cards are selected and
   *  scrolled to, focus stays where it is (the side pane, or wherever
   *  the click that ended a draft is landing). */
  revealQuiet?: () => boolean;
  /** Called by the board once it has revealed `revealIds`. */
  clearReveal?: () => void;
  /** Whether the Done lane is shown (per-list view preference owned by
   *  the workspace; the one lane-visibility bit that can sync via the
   *  saved default view). Defaults to shown when absent. */
  showDoneColumn?: () => boolean;
  /** Which *open* lanes render — client-local, display-only lane hiding
   *  (spec/board.md "Lane visibility"), owned by the workspace. Hidden
   *  lanes don't render and are not drop targets. Defaults to all four.
   *  The workspace guarantees at least one lane stays visible. */
  visibleOpenLanes?: () => readonly WorkflowState[];
  /** Hide a lane, from the menu under its label. Not offered on the
   *  last lane showing. */
  onHideLane?: (lane: WorkflowState) => void;
  /** Publishes the board's active (most recently populated) lane
   *  selection, or `null` when nothing is selected, so the workspace's
   *  global item shortcuts can act on it. */
  onActiveSelectionChange?: (sel: DndSelection | null) => void;
  /** Receives an imperative handle so the workspace can restore keyboard
   *  focus to the active lane (e.g. after the detail dialog closes). */
  ref?: (h: BoardImperative) => void;
}) {
  const { m } = useAppI18n();

  // Open projection partitioned by each item's workflow register state
  // into the four open lanes. One walk of the list's Open array; every
  // lane preserves the shared relative order (spec/board.md).
  // Inbox is a queue in arrival order (`spec/inbox-plan.md`): its lanes
  // don't reorder, and a lane-to-lane drop is a lifecycle change only.
  const queued = (): boolean => props.listId === "inbox";

  const laneMembers = createMemo((): Record<WorkflowState, ItemView[]> => {
    const lanes: Record<WorkflowState, ItemView[]> = {
      backlog: [],
      todo: [],
      in_progress: [],
      review: [],
      done: [],
      cancelled: [], // closed states never appear in listOpen
    };
    for (const id of props.app.state.listOpen[props.listId] ?? []) {
      const it = props.app.state.itemsById[id];
      if (!it) continue;
      lanes[it.state].push(it);
    }
    return lanes;
  });

  // Members of the Done lane: this list's closed-but-not-binned items
  // (done and cancelled), newest-closed first (the workflow register's
  // `at`) — the same slice
  // (and sort) the list view's Done filter and the global Done view use.
  // Not order-container backed: the board's Open projection only covers
  // open items, so this is a scan of `itemsById` scoped to the list.
  // Runs only while a board is mounted.
  const doneMembers = createMemo((): ItemView[] => {
    const out: ItemView[] = [];
    for (const it of Object.values(props.app.state.itemsById)) {
      if (it.listId === props.listId && isClosed(it) && !isBinned(it)) {
        out.push(it);
      }
    }
    out.sort((a, b) => b.lifecycleAt - a.lifecycleAt);
    return out;
  });

  // Resolve a lane key to its member list.
  const membersOf = (laneKey: WorkflowState): ItemView[] =>
    laneKey === DONE_LANE ? doneMembers() : laneMembers()[laneKey];

  // Which lanes render, in fixed left-to-right order. Lane hiding is
  // display-only and rides the list's view spec (local override or the
  // saved default — see view.ts).
  const doneVisible = (): boolean => props.showDoneColumn?.() ?? true;
  const visibleOpen = (): readonly WorkflowState[] =>
    props.visibleOpenLanes?.() ?? OPEN_STATES;

  // Which lane a card currently lives in. A closed card's home is the
  // Done lane; a binned card never renders here.
  const sourceLaneOf = (id: string): WorkflowState => {
    const it = props.app.state.itemsById[id];
    if (!it) return "backlog";
    if (isClosed(it) && !isBinned(it)) return DONE_LANE;
    return it.state;
  };

  // End-of-lane drops have no `beforeKey`; anchor on the first Open item
  // after the lane's last surviving member so the block lands at the
  // lane's tail without disturbing the interleaving of the other lane.
  // `null` = append to the list end; `undefined` = the lane has no
  // surviving members, so linear position is irrelevant.
  const planAnchor = (
    memberIds: readonly string[],
    moved: ReadonlySet<string>,
    beforeKey: string | null,
  ): string | null | undefined => {
    if (beforeKey !== null) return beforeKey;
    const open = props.app.state.listOpen[props.listId] ?? [];
    const remaining = memberIds.filter((id) => !moved.has(id));
    if (remaining.length === 0) return undefined;
    const last = remaining[remaining.length - 1];
    for (let i = open.indexOf(last) + 1; i < open.length; i++) {
      if (!moved.has(open[i])) return open[i];
    }
    return null;
  };

  // Within-lane reorder: map the lane-local drop to moves in the shared
  // Open order. The register is untouched — same lane, same lifecycle.
  const reorderWithin = (laneKey: WorkflowState, op: DndOp<ItemView>): void => {
    if (op.type !== "move" || queued()) return;
    const moved = op.keys.map(String);
    const memberIds = membersOf(laneKey).map((it) => it.id);
    const anchor = planAnchor(
      memberIds,
      new Set(moved),
      op.beforeKey === null ? null : String(op.beforeKey),
    );
    if (anchor === undefined) return;
    const open = props.app.state.listOpen[props.listId] ?? [];
    const moves = planReorderMoves(open, moved, anchor);
    if (moves.length === 0) return;
    props.app.withActionBatch(() => {
      for (const move of moves) props.app.moveItem(move.id, props.listId, move.index);
    });
  };

  // Live Dnd handles per lane (keyed by laneKey), registered by each
  // BoardColumn on mount. The cross-lane drag listener drives the hovered
  // foreign lane's placeholder/nudge/autoscroll preview through these and
  // reads back the previewed insertion slot at drop time — so the drop
  // lands exactly where the preview showed. This is the shared
  // "DragContext": the board coordinates its lanes.
  const laneHandles = new Map<WorkflowState, DndImperative>();
  const registerHandle = (laneKey: WorkflowState, handle: DndImperative | null) => {
    if (handle) laneHandles.set(laneKey, handle);
    else laneHandles.delete(laneKey);
  };
  const clearAllForeignHover = () => {
    for (const h of laneHandles.values()) h.clearForeignHover();
  };

  // One selection model per lane, owned by the board (keyed by the stable
  // laneKey) so a lane remount doesn't drop its selection and so the
  // cross-lane drop below can make the moved rows the target lane's new
  // selection. Cross-lane multi-select still isn't supported — each lane's
  // Dnd owns its own order.
  //
  // The board also tracks which lane's selection is "active" (the most
  // recently populated one) and publishes it upward, so the workspace's
  // global item shortcuts (Enter/open, x/done, ⌫/bin, ⌘C, ⌘D) act on the
  // board selection just as they do on the list view's single selection.
  const laneSelections = new Map<WorkflowState, DndSelection>();
  const [activeSelection, setActiveSelection] =
    createSignal<DndSelection | null>(null);
  // Restore focus after a dialog even when the last lane had no cards.
  // Carry the previous card's height across consecutive empty lanes.
  let gapMidY: number | null = null;
  let lastActiveLane: WorkflowState | null = null;
  // Bring a lane's column fully into the board strip's horizontal view.
  // `inline: "nearest"` is test-then-minimal-scroll: an already-visible
  // column no-ops, a partly-clipped one slides just past its near edge
  // (plus `.board-col`'s scroll-margin gutter), and one wider than the
  // viewport aligns its near edge — the "if possible" case.
  //
  // Deferred while a pointer button is held: a card click selects on
  // mousedown, and scrolling the column then would slide the card out from
  // under the pointer before mouseup, so the browser never pairs the two
  // into a `click` — a tap on a half-clipped card's checkbox would reveal
  // the card but not toggle it. The scroll runs once the press is over.
  let pointerHeld = false;
  let pendingLaneReveal: WorkflowState | null = null;
  const scrollLaneIntoView = (laneKey: WorkflowState): void => {
    boardRef
      ?.querySelector(`[data-drop-column-id="${laneKey}"]`)
      ?.scrollIntoView({ inline: "nearest", block: "nearest", behavior: "smooth" });
  };
  const ensureLaneVisible = (laneKey: WorkflowState): void => {
    if (pointerHeld) pendingLaneReveal = laneKey;
    else scrollLaneIntoView(laneKey);
  };
  const onPointerHeldStart = (e: PointerEvent): void => {
    if (e.button === 0) pointerHeld = true;
  };
  const onPointerHeldEnd = (): void => {
    if (!pointerHeld) return;
    pointerHeld = false;
    const laneKey = pendingLaneReveal;
    pendingLaneReveal = null;
    // The `click` for this press dispatches right after pointerup; let it
    // land before the column moves.
    if (laneKey !== null) setTimeout(() => scrollLaneIntoView(laneKey), 0);
  };
  document.addEventListener("pointerdown", onPointerHeldStart, true);
  document.addEventListener("pointerup", onPointerHeldEnd, true);
  document.addEventListener("pointercancel", onPointerHeldEnd, true);
  onCleanup(() => {
    document.removeEventListener("pointerdown", onPointerHeldStart, true);
    document.removeEventListener("pointerup", onPointerHeldEnd, true);
    document.removeEventListener("pointercancel", onPointerHeldEnd, true);
  });
  const selectionFor = (laneKey: WorkflowState): DndSelection => {
    let s = laneSelections.get(laneKey);
    if (!s) {
      const sel = new DndSelection();
      sel.onChange(() => {
        if (sel.hasSelection()) {
          // Selecting in one lane is board-wide single selection: drop any
          // stale highlight in the other lanes and become the active one.
          for (const other of laneSelections.values()) {
            if (other !== sel && other.hasSelection()) other.clear();
          }
          setActiveSelection(sel);
          lastActiveLane = laneKey;
          gapMidY = null;
          // Activation is the one funnel every lane-landing path shares —
          // card click, ←/→ lane hop, cross-lane drop, "+" capture, find
          // pick — so the column scrolls into view for all of them.
          ensureLaneVisible(laneKey);
        } else {
          // The updater sees a write still pending from this same run
          // (a select then a clear), which a plain read would not.
          setActiveSelection((cur) => (cur === sel ? null : cur));
        }
      });
      laneSelections.set(laneKey, sel);
      s = sel;
    }
    return s;
  };
  createEffect(
    () => ({ sel: activeSelection(), publish: props.onActiveSelectionChange }),
    ({ sel, publish }) => { publish?.(sel); },
  );
  onCleanup(() => props.onActiveSelectionChange?.(null));

  // After a cross-lane drop, make the dropped rows the target lane's
  // selection. The mutation is applied synchronously but the moved rows
  // only appear in the target's member list once the reactive graph
  // settles, so we stage the request and apply it when the rows have
  // actually landed (their order is then known, so the block ranges are
  // correct regardless of effect timing).
  const [pendingSelect, setPendingSelect] = createSignal<{
    laneKey: WorkflowState;
    ids: string[];
    /** Leave focus where it is (`revealQuiet`). */
    quiet?: boolean;
  } | null>(null);
  createEffect(
    () => {
      const p = pendingSelect();
      if (!p) return null;
      const memberIds = membersOf(p.laneKey).map((it) => it.id);
      const present = new Set(memberIds);
      if (!p.ids.every((id) => present.has(id))) return null;
      return { p, memberIds };
    },
    (landed) => {
      if (!landed) return;
      const { p, memberIds } = landed;
      const sel = laneSelections.get(p.laneKey);
      if (sel) {
        sel.updateOrder(memberIds);
        sel.setSelectedKeys(p.ids);
        const handle = laneHandles.get(p.laneKey);
        if (!p.quiet) handle?.focus();
        // Scroll the (last) selected card into view — after a capture
        // the new card may be below the fold in a tall lane.
        if (p.ids.length > 0) handle?.scrollToKey(p.ids[p.ids.length - 1]);
      }
      setPendingSelect(null);
    },
  );

  // Reveal a just-created item (a draft card's): once it lands in its
  // lane, stage it as that lane's selection — the effect above then
  // selects, focuses, and scrolls it into view. Waits for the reactive
  // graph to settle (the item may not be projected yet).
  createEffect(
    () => {
      const ids = props.revealIds?.() ?? null;
      if (!ids || ids.length === 0) return null;
      // The revealed ids share a lane (a duplicated block, or a single
      // item); resolve it from the first and wait until every id has landed
      // there before staging them all as that lane's selection.
      if (!props.app.state.itemsById[ids[0]]) return null;
      const laneKey = sourceLaneOf(ids[0]);
      const present = new Set(membersOf(laneKey).map((it) => it.id));
      if (!ids.every((id) => present.has(id))) return null;
      return {
        laneKey,
        ids,
        quiet: props.revealQuiet?.() ?? false,
        clear: props.clearReveal,
      };
    },
    (landed) => {
      if (!landed) return;
      setPendingSelect({ laneKey: landed.laneKey, ids: landed.ids, quiet: landed.quiet });
      landed.clear?.();
    },
  );

  // Foreign-drop wiring (see dnd/spec.md "Foreign drop zones"). The
  // workspace's own nav/bin drop listener coexists: hit-tests are
  // disjoint, and this one only consumes drops landing on a *different*
  // lane — same-lane drops fall through to the source Dnd's internal
  // reorder.
  const findLaneAt = (x: number, y: number): HTMLElement | null =>
    document
      .elementFromPoint(x, y)
      ?.closest<HTMLElement>("[data-drop-column-id]") ?? null;
  const isItemDrag = (detail: DndDragEventDetail): boolean => {
    const first = detail.firstItem;
    return typeof first === "object" && first !== null && "listId" in first;
  };
  const clearLaneHighlight = () => {
    document
      .querySelectorAll<HTMLElement>(".board-col[data-drop-active]")
      .forEach((el) => delete el.dataset.dropActive);
  };
  // Resolve a hovered element's lane key; anything unexpected reads as
  // Backlog (the keys are our own dataset values).
  const laneKeyOf = (el: HTMLElement): WorkflowState => {
    const raw = el.dataset.dropColumnId;
    return raw === "todo" ||
      raw === "in_progress" ||
      raw === "review" ||
      raw === "done"
      ? raw
      : "backlog";
  };
  const onDragMove = (e: Event) => {
    const ce = e as CustomEvent<DndDragEventDetail>;
    if (!isItemDrag(ce.detail)) return;
    // Horizontal autoscroll of the board strip near its edges —
    // pointer-move-driven, which is enough at card-drag speeds.
    if (boardRef) {
      const rect = boardRef.getBoundingClientRect();
      if (ce.detail.y >= rect.top && ce.detail.y <= rect.bottom) {
        if (ce.detail.x < rect.left + H_SCROLL_EDGE) {
          boardRef.scrollLeft -= H_SCROLL_STEP;
        } else if (ce.detail.x > rect.right - H_SCROLL_EDGE) {
          boardRef.scrollLeft += H_SCROLL_STEP;
        }
      }
    }
    clearLaneHighlight();
    const el = findLaneAt(ce.detail.x, ce.detail.y);
    const keys = ce.detail.keys.map(String);
    // The hovered lane is a *foreign* drop target only when it's a
    // different lane from where the dragged rows currently live.
    const targetLane =
      el && !keys.every((k) => sourceLaneOf(k) === laneKeyOf(el))
        ? laneKeyOf(el)
        : null;
    // Preview the drop in the hovered foreign lane; clear every other
    // lane (including the source, whose own controller suppresses its
    // placeholder/nudge once the pointer leaves its bounds).
    for (const [laneKey, handle] of laneHandles) {
      if (laneKey === targetLane) {
        handle.setForeignHover(ce.detail.x, ce.detail.y, ce.detail.probeY);
      } else handle.clearForeignHover();
    }
    if (targetLane !== null && el) el.dataset.dropActive = "";
  };
  const onDragEnd = (e: Event) => {
    const ce = e as CustomEvent<DndDragEventDetail>;
    clearLaneHighlight();
    if (!isItemDrag(ce.detail)) {
      clearAllForeignHover();
      return;
    }
    const el = findLaneAt(ce.detail.x, ce.detail.y);
    const laneKey = el ? laneKeyOf(el) : null;
    const keys = ce.detail.keys.map(String);
    // Same-lane (or off-board) drop → the source lane's internal reorder
    // owns it; nothing to consume here. (Done→Done lands here too: the
    // Done lane has no linear order, so a drop within it is a no-op.)
    if (laneKey === null || keys.every((k) => sourceLaneOf(k) === laneKey)) {
      clearAllForeignHover();
      return;
    }
    ce.preventDefault();
    // The target lane's preview computed the exact insertion slot — read
    // it back so the drop lands where the placeholder was. `foreignIdx` is
    // a slot in that lane's member order (0..count); >= count (or null, if
    // the pointer never registered a hover) means tail append.
    const foreignIdx = laneHandles.get(laneKey)?.getForeignHoverIndex() ?? null;
    clearAllForeignHover();
    // A drag carries rows from exactly one source lane (cross-lane
    // multi-select isn't supported), so it's all-open or all-done. Order
    // open rows by the shared Open order; done rows by newest-done.
    const keySet = new Set(keys);
    const open = props.app.state.listOpen[props.listId] ?? [];
    const fromOpen = open.filter((id) => keySet.has(id));
    const sourceIsDone = fromOpen.length === 0;
    const inOrder = sourceIsDone
      ? doneMembers()
          .map((it) => it.id)
          .filter((id) => keySet.has(id))
      : fromOpen;
    if (inOrder.length === 0) return;

    if (laneKey === DONE_LANE) {
      // Drop into Done → mark the (open) rows done. Done is
      // timestamp-ordered, so the drop position is ignored
      // (spec/board.md).
      props.app.setLifecycleMany(inOrder, "done");
    } else if (sourceIsDone) {
      // Drop a done row onto an open lane → that lane *is* the target
      // state. Its order entry was preserved, so it reappears at its
      // former Open slot; precise vertical placement within the lane is
      // out of scope here.
      props.app.setLifecycleMany(inOrder, laneKey);
    } else {
      // Open→open cross-lane drop: write the target lane's state and
      // place the rows before the previewed anchor in the shared Open
      // order, one commit.
      const target = laneKey;
      const memberIds = membersOf(laneKey).map((it) => it.id);
      const remaining = memberIds.filter((id) => !keySet.has(id));
      const anchor =
        foreignIdx !== null && foreignIdx < remaining.length
          ? remaining[foreignIdx]
          : planAnchor(memberIds, keySet, null);
      const planned =
        anchor === undefined || queued() ? [] : planReorderMoves(open, inOrder, anchor);
      props.app.withActionBatch(() => {
        for (const id of inOrder) props.app.setLifecycle(id, target);
        for (const p of planned) props.app.moveItem(p.id, props.listId, p.index);
      });
    }
    // Clear the source lane's now-stale selection, then stage the moved
    // rows to become the target lane's selection once they land.
    const sourceLanes = new Set(keys.map((k) => sourceLaneOf(k)));
    for (const c of sourceLanes) laneSelections.get(c)?.clear();
    setPendingSelect({ laneKey, ids: inOrder });
  };
  // Escape mid-drag: the source lane tears its own drag down; here we just
  // drop any cross-lane placeholder preview the drag had painted.
  const onDragCancel = () => {
    clearLaneHighlight();
    clearAllForeignHover();
  };
  document.addEventListener("primavera-dnd-dragmove", onDragMove);
  document.addEventListener("primavera-dnd-dragend", onDragEnd);
  document.addEventListener("primavera-dnd-dragcancel", onDragCancel);
  onCleanup(() => {
    document.removeEventListener("primavera-dnd-dragmove", onDragMove);
    document.removeEventListener("primavera-dnd-dragend", onDragEnd);
    document.removeEventListener("primavera-dnd-dragcancel", onDragCancel);
  });

  let boardRef: HTMLDivElement | undefined;

  // A lane's label opens a menu whose one action hides it. The last lane
  // showing keeps the menu with the action disabled (at least one lane
  // always renders). A hidden lane's selection goes with it, so no
  // shortcut acts on cards that are no longer on screen.
  const canHide = (): boolean =>
    props.onHideLane !== undefined && orderedLaneKeys().length > 1;
  const hideLane = (laneKey: WorkflowState): void => {
    laneSelections.get(laneKey)?.clear();
    props.onHideLane?.(laneKey);
  };

  // Left/right move one visible lane at a time, without wrapping. An
  // empty lane owns keyboard focus through its listbox, with no card
  // selected. Only a focused board can steer the global N shortcut.
  const focusedLane = (): WorkflowState | undefined => {
    const el = document.activeElement;
    if (!el?.matches('[role="listbox"]') || !boardRef?.contains(el)) return;
    const id = el.closest("[data-drop-column-id]")?.getAttribute("data-drop-column-id");
    return orderedLaneKeys().find((lane) => lane === id);
  };

  // Matching by screen height rather than by slot index is what keeps the
  // hop from scrolling: two lanes scrolled to different offsets put slot N
  // at different heights, so landing on the target's slot N would drag its
  // viewport to wherever that card happens to be. Every lane's listbox
  // lays card N out at N × CARD_HEIGHT from its own top (the board never
  // expands cards), so the listboxes' viewport offsets are the whole story.
  const orderedLaneKeys = (): WorkflowState[] => [
    ...visibleOpen(),
    ...(doneVisible() ? [DONE_LANE] : []),
  ];
  const laneListboxTop = (laneKey: WorkflowState): number | null => {
    const el = boardRef?.querySelector(
      `[data-drop-column-id="${laneKey}"] [role="listbox"]`,
    );
    return el ? el.getBoundingClientRect().top : null;
  };
  const jumpLane = (dir: -1 | 1): void => {
    const order = orderedLaneKeys();
    const active = activeSelection();
    // Locate the active lane, the caret's slot within it, and the caret
    // card's vertical midpoint on screen.
    const focused = focusedLane();
    let curIdx = focused === undefined ? (dir === 1 ? -1 : order.length) : order.indexOf(focused);
    let curPos = 0;
    let curMidY = focused === lastActiveLane ? gapMidY : null;
    if (active) {
      for (const [laneKey, sel] of laneSelections) {
        if (sel !== active) continue;
        curIdx = order.indexOf(laneKey);
        const ids = membersOf(laneKey).map((it) => it.id);
        const top = active.getSelectionTop();
        curPos = top != null ? Math.max(0, ids.indexOf(String(top))) : 0;
        const listboxTop = laneListboxTop(laneKey);
        if (listboxTop != null) {
          curMidY = listboxTop + (curPos + 0.5) * CARD_HEIGHT;
        }
        break;
      }
    }
    const laneKey = order[curIdx + dir];
    if (laneKey === undefined) return;
    const ids = membersOf(laneKey).map((it) => it.id);
    const handle = laneHandles.get(laneKey);
    if (ids.length === 0) {
      active?.clear();
      lastActiveLane = laneKey;
      gapMidY = curMidY;
      handle?.focus();
      ensureLaneVisible(laneKey);
      return;
    }
    // Prefer the card under the caret's midpoint in the target lane's
    // own scrolled frame; fall back to the slot index when there's no
    // geometry to read (no active lane, or a lane not yet laid out).
    let pos = curPos;
    const targetTop = curMidY == null ? null : laneListboxTop(laneKey);
    if (curMidY != null && targetTop != null) {
      pos = Math.floor((curMidY - targetTop) / CARD_HEIGHT);
    }
    const key = ids[Math.max(0, Math.min(pos, ids.length - 1))];
    const sel = selectionFor(laneKey);
    sel.updateOrder(ids);
    // Selecting here clears the other lanes via selectionFor's onChange.
    sel.selectOnly(key);
    handle?.focus();
    handle?.scrollToKey(key);
  };
  // Restore keyboard focus to the lane that currently owns the active
  // selection (its Dnd listbox is what up/down nav is bound to). Used after
  // the detail dialog closes so board nav resumes where it left off. With
  // no active selection — the move palette re-filed the selected cards
  // out of this board, or ⌫ binned them — fall back to the lane that last
  // held one, then to the first mounted lane, so focus never strands on
  // body: a focused lane with nothing selected answers ↓ / ↑ by selecting
  // its first / last card, and ← / → still hop lanes.
  const focusActiveLane = (): void => {
    // The handle's focus never scrolls, so reveal the lane explicitly.
    const focusLane = (laneKey: WorkflowState): void => {
      laneHandles.get(laneKey)?.focus();
      ensureLaneVisible(laneKey);
    };
    const active = activeSelection();
    if (active) {
      for (const [laneKey, sel] of laneSelections) {
        if (sel !== active) continue;
        focusLane(laneKey);
        return;
      }
    }
    const fallback =
      lastActiveLane !== null && laneHandles.has(lastActiveLane)
        ? lastActiveLane
        : orderedLaneKeys().find((k) => laneHandles.has(k));
    if (fallback !== undefined) focusLane(fallback);
  };
  props.ref?.({
    focusActive: focusActiveLane,
    focusedOpenLane: () => {
      const lane = focusedLane();
      return lane === DONE_LANE ? undefined : lane;
    },
    clearSelection: () => {
      for (const sel of laneSelections.values()) sel.clear();
    },
  });

  // What every lane needs for the draft card; the lane that has it draws
  // it, and only that lane's Dnd is told a card is expanded.
  const draftProps = {
    draft: () => props.draft?.() ?? null,
    expandedKey: () => props.expandedKey?.() ?? null,
    onDraftCollapse: () => props.onDraftCollapse?.(),
    onDraftSettle: (text: string, chain: boolean, blur: boolean) =>
      props.onDraftSettle?.(text, chain, blur) ?? false,
    onDraftInput: (text: string) => props.onDraftInput?.(text),
  };

  const onBoardKeyDown = (e: KeyboardEvent): void => {
    if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
    if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    // Row context menus portal out of the board, but Solid routes delegated
    // keydown back through the JSX tree — so lane hopping would fire while a
    // menu is open (and left/right belongs to the menu's submenus).
    if (isOverlayOpen()) return;
    const target = e.target as Element | null;
    if (target?.closest('input, textarea, [contenteditable="true"]')) return;
    e.preventDefault();
    jumpLane(e.key === "ArrowRight" ? 1 : -1);
  };

  return (
    <div class="board" role="group" tabindex={-1} ref={boardRef} onKeyDown={onBoardKeyDown}>
      {/* The four open lanes (minus locally hidden ones), in fixed ladder
          order. The first visible lane claims the mount autofocus. */}
      <For each={visibleOpen()}>
        {(lane, i) => (
          <BoardColumn
            app={props.rowApp}
            laneKey={lane}
            name={laneLabel(m(), lane)}
            selection={selectionFor(lane)}
            members={() => laneMembers()[lane]}
            onReorder={(op) => reorderWithin(lane, op)}
            reorder={!queued()}
            onAddItem={(place) => props.onAddItem(lane, place)}
            {...draftProps}
            canHide={canHide}
            onHide={() => hideLane(lane)}
            registerHandle={registerHandle}
            autofocus={i() === 0}
            onOpen={props.onOpen}
            onReveal={props.onReveal}
            assigneeOf={props.assigneeOf}
            onMoveToList={props.onMoveToList}
            openOnTap={props.openOnTap}
            duplicateBlock={props.duplicateBlock}
            copyBlock={props.copyBlock}
          />
        )}
      </For>
      {/* Fixed Done lane: this list's done items, newest first. A drop
          target (drag a card in to mark it done) and a drag source (drag a
          card out to move it back to an open state), but never internally
          reordered — it has no linear order of its own. Hidden like any
          other lane, from its label's menu. */}
      <Show when={doneVisible()}>
        <BoardColumn
          app={props.rowApp}
          laneKey={DONE_LANE}
          variant="done"
          autofocus={visibleOpen().length === 0}
          name={m().board.doneLane}
          selection={selectionFor(DONE_LANE)}
          members={() => doneMembers()}
          onReorder={() => {}}
          onAddItem={() => {}}
          {...draftProps}
          canHide={canHide}
          onHide={() => hideLane(DONE_LANE)}
          registerHandle={registerHandle}
          onOpen={props.onOpen}
          onReveal={props.onReveal}
          assigneeOf={props.assigneeOf}
          onMoveToList={props.onMoveToList}
          openOnTap={props.openOnTap}
          duplicateBlock={props.duplicateBlock}
          copyBlock={props.copyBlock}
        />
      </Show>
    </div>
  );
}

function BoardColumn(props: {
  /** The cards' item actions (`Board`'s `rowApp`). */
  app: ItemActions;
  /** Fixed lane key: a workflow state name (`done` = the Done lane). */
  laneKey: WorkflowState;
  name: string;
  /** Selection model for this lane, owned by the board. */
  selection: DndSelection;
  members: () => ItemView[];
  onReorder: (op: DndOp<ItemView>) => void;
  /** Start a draft card at this lane's top. Never called on Done. */
  onAddItem: (place: "top") => void;
  /** The board's draft card (any lane's), its expansion and its settle:
   *  see `Board`'s props of the same names. */
  draft: () => BoardDraft | null;
  expandedKey: () => string | null;
  onDraftCollapse: () => void;
  onDraftSettle: (text: string, chain: boolean, blur: boolean) => boolean;
  onDraftInput: (text: string) => void;
  /** Whether the label menu's Hide is on (off on the last lane). */
  canHide: () => boolean;
  /** Hide this lane (the label menu's action). */
  onHide: () => void;
  onOpen: (id: string) => void;
  onReveal?: (id: string, where: RevealTarget) => void;
  /** Resolves an item's assignee for its card's avatar (see `Row`). */
  assigneeOf?: (item: ItemView) => { accountId: string; email: string | null } | null;
  onMoveToList?: (ids: readonly string[]) => void;
  openOnTap: () => boolean;
  duplicateBlock: (sourceIds: readonly string[]) => void;
  copyBlock: (sourceIds: readonly string[]) => void;
  /** Publish this lane's Dnd handle to the board so the cross-lane drag
   *  listener can drive its foreign-drop preview. */
  registerHandle: (laneKey: WorkflowState, handle: DndImperative | null) => void;
  /** Focus this lane's listbox on mount, so arrow-key nav works the moment
   *  the board opens — the Backlog lane claims it (matches how the list
   *  view autofocuses). Only one lane should set this. */
  autofocus?: boolean;
  /** `"done"` renders the Done lane: a check-marked label and no internal
   *  reorder — its cards are lifecycle-grouped and timestamp-sorted, not
   *  order-container backed. It has no capture: no "+" in its
   *  header. */
  variant?: "done";
  /** False for a lane that keeps no manual order of its own (Inbox's,
   *  a queue); the Done lane never reorders either way. */
  reorder?: boolean;
}) {
  const { m } = useAppI18n();
  const isDoneCol = () => props.variant === "done";
  // Selection is owned by the board (per lane) — see Board.selectionFor.
  // The Dnd's working copy of the lane: reset from the members whenever
  // they change, written by the Dnd on a reorder until the store catches up.
  // The draft card sits among them at its slot while this lane has it.
  const laneDraft = (): BoardDraft | null => {
    const d = props.draft();
    return d && d.lane === props.laneKey ? d : null;
  };
  const [dndItems, setDndItems] = createSignal<ItemView[]>(() => {
    const members = props.members();
    const d = laneDraft();
    if (!d) return members;
    const merged = [...members];
    merged.splice(Math.min(Math.max(d.slot, 0), merged.length), 0, d.item);
    return merged;
  });
  onCleanup(() => props.registerHandle(props.laneKey, null));
  // The "+" in an open lane's header starts a draft card at the lane's
  // top; disabled while a draft card is open (this lane's or another's)
  // until that card settles.
  // The cards slide to their places (the dnd's own `top` transition);
  // the list's height follows at the same pace, so the lane's fill
  // grows and shrinks with the cards instead of jumping (`data-settled`,
  // styles.css). Not until the lane has laid out once: a lane that is
  // mounting pops into place. And not while this lane
  // has the draft card: it opens, grows with its title and becomes its
  // item with the list popping to size, and the easing only comes back
  // a beat after it is gone (Enter chains a fresh draft in between).
  const [settled, setSettled] = createSignal(false);
  let settleTimer: ReturnType<typeof setTimeout> | undefined;
  createEffect(
    () => laneDraft() !== null,
    (drafting) => {
      clearTimeout(settleTimer);
      if (drafting) setSettled(false);
      else settleTimer = setTimeout(() => setSettled(true), 200);
    },
  );
  onCleanup(() => clearTimeout(settleTimer));
  const showAdd = (): boolean => !isDoneCol();
  const drafting = (): boolean => props.draft() !== null;

  return (
    <section
      class={["board-col", { "board-col-done": isDoneCol() }]}
      data-drop-column-id={props.laneKey}
      data-empty={dndItems().length === 0 ? "" : undefined}
    >
      <header class="board-col-header">
        {/* The label is the lane's menu: Hide. Hidden lanes come back
            from the header's "N hidden" button. */}
        <DropdownMenu placement="bottom-start" gutter={4}>
          <DropdownMenu.Trigger
            class="subheading board-col-name board-col-name-fixed board-col-menu-trigger"
            tabindex={-1}
          >
            <Show when={isDoneCol()}>
              <span
                class="board-col-done-icon"
                aria-hidden="true"
                innerHTML={checkSvg}
              />
            </Show>
            {props.name}
          </DropdownMenu.Trigger>
          <DropdownMenu.Portal>
            <DropdownMenu.Content class="dropdown-menu-content">
              <DropdownMenu.Item
                class="dropdown-menu-item"
                disabled={!props.canHide()}
                onSelect={() => props.onHide()}
              >
                {m().board.hideColumn}
              </DropdownMenu.Item>
            </DropdownMenu.Content>
          </DropdownMenu.Portal>
        </DropdownMenu>
        <span class="subheading-count board-col-count">{props.members().length}</span>
        <Show when={showAdd()}>
          <Tooltip openDelay={200} closeDelay={0} placement="bottom">
            <Tooltip.Trigger
              as="button"
              type="button"
              class="icon-button board-col-add"
              tabindex={-1}
              aria-label={m().workspace.newItemPlaceholder}
              disabled={drafting()}
              ref={(el) =>
                // Native + stopPropagation: the lanes' dnd controllers
                // listen for clicks at the document and collapse an
                // expansion the click landed off, which would be the
                // draft this click just opened.
                el.addEventListener("click", (e) => {
                  e.stopPropagation();
                  props.onAddItem("top");
                })
              }
            >
              <span aria-hidden="true" innerHTML={plusSvg} />
            </Tooltip.Trigger>
            <Tooltip.Portal>
              <Tooltip.Content class="tooltip-content">
                {m().workspace.newItemPlaceholder}
                <kbd class="menu-shortcut" aria-hidden="true">N</kbd>
                <Tooltip.Arrow />
              </Tooltip.Content>
            </Tooltip.Portal>
          </Tooltip>
        </Show>
      </header>
      <div class="board-col-body" data-settled={settled() && !laneDraft() ? "" : undefined}>
        <Dnd
          class="board-col-dnd"
          ref={(h) => props.registerHandle(props.laneKey, h)}
          items={dndItems()}
          setItems={setDndItems}
          getKey={(it) => it.id}
          selection={props.selection}
          itemHeight={CARD_HEIGHT}
          placeholderGap={CARD_GAP}
          rowRadius={CARD_RADIUS}
          // The draft card is the one card that expands (its title is
          // typed in place); it may grow past a card's height, never
          // under it (`--card-height`, styles.css).
          // A flex column, so the scrolling parent inside fills the
          // host: the lane's whole height takes drops, and its cards
          // scroll once they outrun it (see `.board-col-dnd`).
          style={{
            "--card-height": `${CARD_HEIGHT}px`,
            display: "flex",
            "flex-direction": "column",
          }}
          expandable
          expandedKey={laneDraft() ? props.expandedKey() : null}
          onExpandedChange={(k) => {
            if (k == null && laneDraft()) props.onDraftCollapse();
          }}
          reorder={!isDoneCol() && props.reorder !== false}
          autofocus={props.autofocus}
          onReorder={props.onReorder}
        >
          {(item, expanded) => (
            <Row
              item={item}
              expanded={expanded}
              app={props.app}
              selection={props.selection}
              viewKind={isDoneCol() ? "done" : "list"}
              duplicateBlock={props.duplicateBlock}
              copyBlock={props.copyBlock}
              onOpen={props.onOpen}
              onReveal={props.onReveal}
              assigneeOf={props.assigneeOf}
              onMoveToList={props.onMoveToList}
              openOnTap={props.openOnTap}
              onDraftSettle={props.onDraftSettle}
              onDraftInput={props.onDraftInput}
              badgesInFooter
            />
          )}
        </Dnd>
      </div>
    </section>
  );
}
