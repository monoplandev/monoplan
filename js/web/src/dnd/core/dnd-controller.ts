import type { DndDragEventDetail, Key, DndRenderer } from "./types";
import { DndSource } from "./source";
import { DndSelection } from "./selection";
import { DndVirtualization } from "./virtualization";
import { applySelectionKeyAction, mapDndKeyEvent } from "./keyboard";
import { DndPlaceholder } from "../dom/placeholder";
import { DndAutoscroll } from "../dom/autoscroll";
import { DndDragOverlay } from "../dom/drag-overlay";
import { DndDragNative } from "../dom/drag-native";
import { DndTouch } from "../dom/touch";
import { resolveDepthDrop, withRiders, type DndDepthPolicy } from "./depth";

const DRAG_BUFFER_PX = 3;
const BORDER_RADIUS_PX = 4;
/** What picks the drop slot during a drag. "center": the centre of the
 *  lead dragged row, so a row gives way when that centre crosses its edge.
 *  "pointer": the cursor itself (the behaviour before 2026-12-02). A trial;
 *  flip this to compare. */
const HOVER_PROBE: "center" | "pointer" = "center";

export interface DndControllerConfig {
  itemHeight: number;
  overscan: number;
  dragType: "native" | "overlay";
  roundedSelect: boolean;
  expansionEnabled: boolean;
  confineAutoscroll: boolean;
  autoscrollBuffer: number;
  dragStackCount: number;
  nudge: boolean;
  reorder: boolean;
  multi: boolean;
  /** When false, plain Arrow keys are ignored. Shift/Cmd/Alt+Arrow still
   *  drive extend/move/jump — they don't depend on plain navigation. Use
   *  this for listboxes (e.g. the sidebar) where row "selection" via plain
   *  arrows has no visible state and would just be confusing. */
  arrowNavigate: boolean;
  /** A click on the listbox that lands on no row clears the selection.
   *  Anywhere else — the app chrome, a side panel acting on the selection
   *  — leaves it alone: the listbox merely loses focus, and the host's
   *  focus-within styling shows the selection as dormant. Escape still
   *  clears explicitly. */
  clearOnBlankClick: boolean;
  /** Superset of `clearOnBlankClick`: a click anywhere outside the host
   *  element clears too. For listboxes whose blank space lies outside the
   *  listbox (content-height, e.g. the nav) or whose selection has no
   *  dormant state worth keeping. */
  clearOnClickOutside: boolean;
  fillHeight: boolean;
  /** Px shaved off the bottom of the drop placeholder so it matches gapped
   *  cards (the board); defaults to 0 (flush list view) when omitted. Also
   *  shrinks the drag-overlay clone wrappers so they conform to the visible
   *  row rather than the full slot. */
  placeholderGap?: number;
  /** Border radius (px) of the host's rows (e.g. the board card's radius),
   *  applied to the drop placeholder and the drag-overlay clone wrappers so
   *  both conform to the row; defaults to the selection radius when
   *  omitted. */
  rowRadius?: number;
  /** Depth from the gap (`depth.ts`, `spec/nested-lists-plan.md`): rows
   *  carry a depth, a drag carries a row's children with it, sideways
   *  movement picks the drop's depth where the gap allows it, the
   *  placeholder is indented to it and the group a nesting drop joins is
   *  flagged (`DndRenderItem.dropGroup`). The move op carries `depth`.
   *  Overlay drags only. Absent: a flat list, unchanged. */
  depthPolicy?: DndDepthPolicy;
}

export interface DndControllerHost {
  /** Positioning context — receives placeholder element. */
  host: HTMLElement;
  /** Scroll viewport. */
  parent: HTMLElement;
  /** Listbox element. */
  listbox: HTMLElement;
}

export interface DndControllerOpts {
  config: DndControllerConfig;
  host: DndControllerHost;
  /** Notify host that render state changed and it should re-render. */
  onChange: () => void;
  /** Lookup current DOM element for a key — used for overlay clones and
   *  expansion observer attachment. May return null if not currently rendered. */
  getItemElement(key: Key): HTMLElement | null;
  /** Lookup the inner content wrapper for a key — used for expansion ResizeObserver. */
  getItemInnerElement(key: Key): HTMLElement | null;
  /** A plain ArrowDown with nowhere further to go: the selection's bottom
   *  is already the last row, or the list is empty. Return true to claim
   *  it (the host moved focus on to whatever follows the rows, e.g. its
   *  trailer slot); false leaves the selection where it is. */
  onNavigatePastEnd?: () => boolean;
}

export interface DndRenderItem {
  key: Key;
  /** Index in the current order — collapsed during drag, full otherwise. */
  index: number;
  /** Top px in the current coordinate space (with nudge applied if applicable). */
  top: number;
  /** Height px (itemHeight, or measured expanded height for the expanded item). */
  height: number;
  /** True only when an item is selected AND nothing is expanded. */
  selected: boolean;
  selFirst: boolean;
  selLast: boolean;
  expanded: boolean;
  /** True for items that should be visually hidden but kept mounted (e.g. dragged items). */
  hidden: boolean;
  /** During a drag under a depth policy: the row belongs to the group
   *  the drop will join (it nests). */
  dropGroup?: boolean;
  /** ...and heads it: the row the drop goes under. */
  dropGroupHead?: boolean;
}

export interface DndRenderState {
  isDragging: boolean;
  listboxHeight: number;
  /** Height of the rows alone (nudge slot included while dragging), i.e.
   *  where content after the last row starts — the fill-height floor on
   *  `listboxHeight` hides this. */
  contentHeight: number;
  /** Items the host should render normally. */
  items: DndRenderItem[];
  /** Items the host MAY keep mounted hidden (drag set during drag). Empty otherwise.
   *  Vanilla path tears these down at drag start; Solid path keeps them mounted to
   *  preserve consumer state across drag — that is the architectural goal. */
  keepAlive: DndRenderItem[];
}

const isMac =
  typeof navigator !== "undefined" &&
  /Mac|iPhone|iPad|iPod/.test(navigator.userAgent);

/**
 * Framework-neutral behaviour controller for the DnD list. Owns all
 * drag/hover/expansion/click-pair state and coordinates the DOM-bound
 * subsystems (autoscroll, drag overlay, native drag, touch, placeholder).
 *
 * Hosts (the Solid component) provide the structural
 * DOM, wire DOM events into the controller's handlers, and read render
 * state via getRenderState() to draw items.
 */
export class DndController {
  private opts: DndControllerOpts;
  private cfg: DndControllerConfig;

  private source: DndSource<any> | null = null;
  private selection!: DndSelection;
  private renderer: DndRenderer<any> | null = null;

  private virtualization: DndVirtualization;
  private placeholder: DndPlaceholder;
  private autoscroll: DndAutoscroll;
  private dragOverlay: DndDragOverlay;
  private dragNative: DndDragNative<any> | null = null;
  private touch: DndTouch;

  private destroyed = false;

  // Drag state
  private isDraggingFlag = false;
  private mouseDownPos: { x: number; y: number } | null = null;
  private mouseDownKey: Key | null = null;
  private hoverIndex: number | null = null;
  private scrollRaf: number | null = null;
  private lastPointerPos: { x: number; y: number } | null = null;
  /** Offset from the pointer's y to the y the hover slot is derived from
   *  (see HOVER_PROBE). Set at drag start. */
  private probeDy = 0;
  private draggedKeys: Key[] = [];
  private dragSet: Set<Key> = new Set();
  /** Depth policy state for the drag in flight (`depth.ts`). */
  private dragStartDepth = 0;
  /** Where the drag's sideways distance is measured from: the press, or
   *  (touch, which has none) the point the drag started. */
  private dragOriginX = 0;
  private dragCanNest = true;
  private dropDepth = 0;
  private dropGroup: Set<Key> = new Set();
  private dropGroupHead: Key | null = null;
  private collapsedOrder: Key[] = [];
  /** Hidden render entries keeping dragged rows mounted across the
   *  drag so their component state survives. Built ONCE at drag start
   *  and bounded to rows that were actually mounted then (virtualized
   *  window) — unmounted rows have no state to preserve, and a
   *  whole-view drag can carry thousands of keys. */
  private keepAliveItems: DndRenderItem[] = [];
  private visualIndexMap = new Map<Key, number>();

  // Foreign-drag preview state — a drag originating in ANOTHER Dnd
  // instance is hovering this list as a drop target (see Board.tsx's
  // cross-column drop). This controller renders a placeholder + nudge +
  // vertical autoscroll for that drag WITHOUT owning it; the host
  // consumer commits the actual drop. Null when no foreign drag is over
  // this list. `foreignPointer` is retained so autoscroll (which moves
  // content under a stationary pointer) can re-derive the slot on scroll.
  private foreignHoverIndex: number | null = null;
  private foreignPointer: { x: number; y: number } | null = null;

  /** Set when a drag ends so the synthetic `click` that follows mouseup
   *  is ignored. Without this, the post-drag click runs `selection.clear()`
   *  (when clearOnBlankClick is on and the click lands on the listbox)
   *  or `selectOnly(key)` (when it lands on a row), in either case
   *  destroying the multi-selection that was just dragged. */
  private suppressNextClick = false;

  // Expansion state
  private expandedKey: Key | null = null;
  /** A row pressed while another was being edited, not yet selected. */
  private pendingPress: Key | null = null;
  private measuredExpandedHeight = 0;
  private expandedObserver: ResizeObserver | null = null;
  private parentResizeObserver: ResizeObserver | null = null;
  private lastViewportHeight = 0;
  /** Inner element currently being observed for expansion height. */
  private observedInnerEl: HTMLElement | null = null;

  // Click pair tracking — needed to recover dblclick target after a
  // click-outside collapse shifts items below the previously-expanded one.
  private lastClickKey: Key | null = null;
  private lastClickTime = 0;
  private prevClickKey: Key | null = null;
  private prevClickTime = 0;

  // Subscriptions
  private sourceUnsub: (() => void) | null = null;
  private sourceSyncUnsub: (() => void) | null = null;
  private selectionUnsub: (() => void) | null = null;

  // Native drag listener bookkeeping
  private nativeListenersAttached = false;

  constructor(opts: DndControllerOpts) {
    this.opts = opts;
    this.cfg = { ...opts.config };

    this.virtualization = new DndVirtualization(this.cfg.itemHeight, this.cfg.overscan);
    this.placeholder = new DndPlaceholder(
      this.cfg.itemHeight,
      this.cfg.rowRadius ?? BORDER_RADIUS_PX,
      this.cfg.placeholderGap ?? 0,
    );
    this.autoscroll = new DndAutoscroll(
      this.opts.host.parent,
      this.cfg.autoscrollBuffer,
      this.cfg.confineAutoscroll,
    );
    this.dragOverlay = new DndDragOverlay(this.cfg.dragStackCount);
    this.touch = new DndTouch();

    // Auxiliary DOM owned by the controller — placeholder is a sibling of
    // the parent (scroll container), inside host (positioning context).
    this.opts.host.host.appendChild(this.placeholder.getElement());

    this.ensureSelection();

    // Built-in event wiring on the controller-owned subsystems is already
    // handled in their own modules; the host wires DOM events into the
    // controller's handlers (see DndControllerEventHandlers below).

    // Re-render when the parent's clientHeight changes — virtualization's
    // visible range depends on it and initial layout often hasn't completed
    // when the controller is constructed.
    if (typeof ResizeObserver !== "undefined") {
      this.parentResizeObserver = new ResizeObserver(() => {
        // The listbox narrows when the scroll container gains a scrollbar
        // mid-drag; keep a visible placeholder on the rows.
        if (this.placeholder.showing) this.syncPlaceholderBounds();
        const h = this.opts.host.parent.clientHeight;
        if (h === this.lastViewportHeight) return;
        this.lastViewportHeight = h;
        this.opts.onChange();
      });
      this.parentResizeObserver.observe(this.opts.host.parent);
      this.parentResizeObserver.observe(this.opts.host.listbox);
    }

    // Document-level click for clear-on-click-outside / expansion collapse.
    document.addEventListener("click", this.onDocumentClick);
  }

  // ── Public setters ──────────────────────────────────────────────

  setSource(source: DndSource<any>): void {
    if (this.sourceUnsub) this.sourceUnsub();
    if (this.sourceSyncUnsub) this.sourceSyncUnsub();
    this.source = source;
    this.ensureSelection();
    this.selection.updateOrder(source.getOrder());

    this.sourceUnsub = source.onChange(() => {
      this.selection.updateOrder(source.getOrder());
      this.opts.onChange();
    });
    this.sourceSyncUnsub = source.onOrderSync(() => {
      this.selection.updateOrder(source.getOrder());
      // Rows the host added or took away mid-drag (a group expanded
      // under the drag): re-derive the slots over the new order.
      if (this.isDraggingFlag && this.cfg.depthPolicy) {
        this.rebuildCollapsedOrder();
        this.updateHoverIndex();
        this.updatePlaceholder();
      }
      this.opts.onChange();
    });

    this.opts.onChange();
  }

  setSelection(selection: DndSelection): void {
    if (this.selectionUnsub) this.selectionUnsub();
    this.selection = selection;
    if (this.source) selection.updateOrder(this.source.getOrder());
    this.selectionUnsub = selection.onChange(() => {
      this.opts.onChange();
    });
    this.opts.onChange();
  }

  setRenderer(renderer: DndRenderer<any>): void {
    this.renderer = renderer;
    if (this.dragNative) this.dragNative.setRenderer(renderer);
    if (this.cfg.dragType === "native" && !this.dragNative) {
      this.dragNative = new DndDragNative(renderer);
    }
    this.opts.onChange();
  }

  setConfig(patch: Partial<DndControllerConfig>): void {
    const prev = { ...this.cfg };
    this.cfg = { ...this.cfg, ...patch };

    if (patch.itemHeight !== undefined) {
      this.virtualization.setItemHeight(patch.itemHeight);
    }
    if (patch.itemHeight !== undefined || patch.placeholderGap !== undefined) {
      this.placeholder.setSize(this.cfg.itemHeight, this.cfg.placeholderGap ?? 0);
    }
    if (patch.rowRadius !== undefined) {
      this.placeholder.setRadius(patch.rowRadius);
    }
    if (patch.overscan !== undefined) {
      this.virtualization.setOverscan(patch.overscan);
    }
    if (patch.confineAutoscroll !== undefined) {
      this.autoscroll.confine = patch.confineAutoscroll;
    }
    if (patch.dragType !== undefined && patch.dragType !== prev.dragType) {
      if (patch.dragType === "native" && this.renderer && !this.dragNative) {
        this.dragNative = new DndDragNative(this.renderer);
      }
    }
    this.opts.onChange();
  }

  // ── Public getters ──────────────────────────────────────────────

  getSelection() {
    return this.selection?.getSelection() ?? { blocks: [], active: null };
  }

  getSelectionInstance(): DndSelection {
    return this.selection;
  }

  getExpanded(): Key | null {
    return this.expandedKey;
  }

  /** Imperatively expand a key (or pass null to collapse). */
  setExpanded(key: Key | null): void {
    this.applyExpanded(key);
  }

  isDragging(): boolean {
    return this.isDraggingFlag;
  }

  // ── Foreign-drag preview ────────────────────────────────────────
  //
  // A drag that started in another Dnd instance is hovering this list as
  // a drop target. These previews reuse the same placeholder/nudge/
  // autoscroll machinery as an own-drag, but over the full (uncollapsed)
  // order — this list doesn't own the dragged rows, so nothing is hidden.
  // The host consumer (e.g. Board) drives these from its own drag
  // listener and reads getForeignHoverIndex() at drop time.

  /** Preview a foreign drag hovering this list. Computes the insertion
   *  slot from the pointer, shows the placeholder, nudges items, and
   *  drives vertical autoscroll. No-op on non-reorderable lists or while
   *  this list is itself the drag source. */
  setForeignHover(clientX: number, clientY: number, probeY = clientY): void {
    if (!this.source || !this.cfg.reorder) return;
    // This list owns the drag — it runs its own hover, not a foreign one.
    if (this.isDraggingFlag) return;
    // Kept for re-deriving the slot on scroll, so it holds the probe's y.
    this.foreignPointer = { x: clientX, y: probeY };
    const idx = this.computeForeignIndex(probeY);
    const changed = idx !== this.foreignHoverIndex;
    this.foreignHoverIndex = idx;
    this.updateForeignPlaceholder();
    this.autoscroll.confine = this.cfg.confineAutoscroll;
    this.autoscroll.update(clientX, clientY);
    // Placeholder moves via direct DOM; only the nudge needs a re-render,
    // and only when the target slot actually changes.
    if (changed) this.opts.onChange();
  }

  /** Tear down any foreign-drag preview (placeholder, nudge, autoscroll). */
  clearForeignHover(): void {
    if (this.foreignHoverIndex === null && this.foreignPointer === null) return;
    this.foreignHoverIndex = null;
    this.foreignPointer = null;
    this.placeholder.clear();
    this.autoscroll.stop();
    this.opts.onChange();
  }

  /** The insertion slot the foreign-drag preview last showed — a slot in
   *  this list's order (0..count, where count means append past the last
   *  item), or null when no foreign drag is over this list. The host reads
   *  this at drop time so the drop lands exactly where the placeholder was. */
  getForeignHoverIndex(): number | null {
    return this.foreignHoverIndex;
  }

  private computeForeignIndex(clientY: number): number {
    const parent = this.opts.host.parent;
    const rect = parent.getBoundingClientRect();
    const order = this.source!.getOrder();
    const y = clientY - rect.top + parent.scrollTop;
    return Math.max(
      0,
      Math.min(Math.floor(y / this.cfg.itemHeight), order.length),
    );
  }

  private updateForeignPlaceholder(): void {
    if (!this.cfg.reorder || this.foreignHoverIndex === null) {
      this.placeholder.clear();
      return;
    }
    this.renderPlaceholder(this.foreignHoverIndex);
  }

  /** Show the placeholder at `slot`. Its horizontal bounds are measured
   *  when it first appears, not per pointer move, so tracking the pointer
   *  stays free of layout reads. */
  private renderPlaceholder(slot: number): void {
    // Under a depth policy the indent follows the drop's depth.
    if (!this.placeholder.showing || this.cfg.depthPolicy) this.syncPlaceholderBounds();
    this.placeholder.render(slot, this.opts.host.parent.scrollTop);
  }

  /** Give the placeholder the rows' left edge and width: the listbox's box
   *  within the host, the same width the drag overlay's clones take. */
  private syncPlaceholderBounds(): void {
    const { host, listbox } = this.opts.host;
    const left =
      listbox.getBoundingClientRect().left -
      host.getBoundingClientRect().left -
      host.clientLeft;
    const indent = this.cfg.depthPolicy && this.isDraggingFlag
      ? this.dropDepth * this.cfg.depthPolicy.indent
      : 0;
    this.placeholder.setBounds(left + indent, listbox.clientWidth - indent);
  }

  /**
   * Compute the render state for the host. The host iterates `items` to
   * render the visible list; if the host wants to preserve consumer state
   * across drag (Solid path), it ALSO renders `keepAlive` with hidden
   * styling so per-item components stay mounted.
   */
  getRenderState(): DndRenderState {
    if (!this.source) {
      return {
        isDragging: false,
        listboxHeight: 0,
        contentHeight: 0,
        items: [],
        keepAlive: [],
      };
    }

    const order = this.source.getOrder();
    this.selection.updateOrder(order);

    // Sync expanded state into virtualization. Suppressed during drag so
    // collapsed-space math stays uniform-height.
    let expandedIndex: number | null = null;
    if (!this.isDraggingFlag && this.expandedKey !== null) {
      const idx = order.indexOf(this.expandedKey);
      if (idx === -1) {
        // Expanded item was removed from source — collapse through the
        // normal host-notification path so wrapper state stays in sync.
        this.clearExpandedState(true);
      } else {
        expandedIndex = idx;
      }
    }
    this.virtualization.setExpanded(
      expandedIndex,
      this.measuredExpandedHeight || this.cfg.itemHeight,
    );

    const scrollTop = this.opts.host.parent.scrollTop;
    const viewportHeight = this.opts.host.parent.clientHeight;
    // Memoized in the selection — rebuilding a Set here is O(selection)
    // and this method runs per scroll/drag frame.
    const selectedKeys = this.selection.getSelectedKeySet();

    if (this.isDraggingFlag) {
      const visualCount = this.collapsedOrder.length;
      const nudgeExtra =
        this.cfg.reorder && this.hoverIndex !== null && this.cfg.nudge ? 1 : 0;
      const contentHeight = this.virtualization.getTotalHeight(
        visualCount + nudgeExtra,
      );
      const listboxHeight = this.cfg.fillHeight
        ? Math.max(contentHeight, this.cfg.itemHeight)
        : contentHeight;

      const range = this.virtualization.calculateRange(
        scrollTop,
        viewportHeight,
        visualCount,
      );

      const items: DndRenderItem[] = [];
      for (let i = range.startIndex; i < range.endIndex; i++) {
        if (i >= visualCount) break;
        const key = this.collapsedOrder[i];
        const baseTop = i * this.cfg.itemHeight;
        const top =
          this.cfg.reorder &&
          this.cfg.nudge &&
          this.hoverIndex !== null &&
          i >= this.hoverIndex
            ? baseTop + this.cfg.itemHeight
            : baseTop;
        items.push({
          key,
          index: i,
          top,
          height: this.cfg.itemHeight,
          selected: false,
          selFirst: false,
          selLast: false,
          expanded: false,
          hidden: false,
          dropGroup: this.dropGroup.has(key) || undefined,
          dropGroupHead: key === this.dropGroupHead || undefined,
        });
      }

      // Dragged rows kept mounted hidden so consumer-rendered state
      // survives — precomputed at drag start (mounted rows only).
      return {
        isDragging: true,
        listboxHeight,
        contentHeight,
        items,
        keepAlive: this.keepAliveItems,
      };
    }

    // A foreign drag hovering this list previews an insertion: extend the
    // list by one slot and shift items at/after the hover index down —
    // the same nudge as an own-drag, but over the full (uncollapsed) order.
    const foreignHoverIndex = this.foreignHoverIndex;
    const foreignNudge =
      foreignHoverIndex !== null && this.cfg.reorder && this.cfg.nudge;
    const nudgeExtra = foreignNudge ? 1 : 0;

    const contentHeight = this.virtualization.getTotalHeight(
      order.length + nudgeExtra,
    );
    const listboxHeight = this.cfg.fillHeight
      ? Math.max(contentHeight, this.cfg.itemHeight)
      : contentHeight;

    const range = this.virtualization.calculateRange(
      scrollTop,
      viewportHeight,
      order.length + nudgeExtra,
    );

    const items: DndRenderItem[] = [];
    for (let i = range.startIndex; i < range.endIndex; i++) {
      if (i >= order.length) break;
      const key = order[i];
      const isExpanded = key === this.expandedKey;
      // Selection chrome is suppressed everywhere while anything is expanded.
      const isSelected = this.expandedKey === null && selectedKeys.has(key);
      let selFirst = false;
      let selLast = false;
      if (isSelected && this.cfg.roundedSelect) {
        const prevKey = i > 0 ? order[i - 1] : null;
        const nextKey = i < order.length - 1 ? order[i + 1] : null;
        selFirst = !prevKey || !selectedKeys.has(prevKey);
        selLast = !nextKey || !selectedKeys.has(nextKey);
      }
      const baseTop = this.virtualization.getItemTop(i);
      const top =
        foreignNudge && i >= foreignHoverIndex!
          ? baseTop + this.cfg.itemHeight
          : baseTop;
      items.push({
        key,
        index: i,
        top,
        height: this.virtualization.getItemHeight(i),
        selected: isSelected,
        selFirst,
        selLast,
        expanded: isExpanded,
        hidden: false,
      });
    }

    return {
      isDragging: false,
      listboxHeight,
      contentHeight,
      items,
      keepAlive: [],
    };
  }

  /** Host calls this whenever it has finished mounting/updating items so the
   *  controller can (re)attach the expansion observer to the now-rendered
   *  inner element. Idempotent — does nothing if observer already attached
   *  to the right element, or if no item is expanded. */
  syncExpansionObserver(): void {
    if (this.expandedKey === null) {
      this.detachExpansionObserver();
      return;
    }
    const inner = this.opts.getItemInnerElement(this.expandedKey);
    if (!inner) {
      // Item not yet rendered — observer will be re-synced after host finishes.
      this.detachExpansionObserver();
      return;
    }
    if (this.observedInnerEl === inner) return;
    this.attachExpansionObserver(inner);
  }

  // ── Subsystem accessors ─────────────────────────────────────────

  /** Placeholder DOM (already appended to host). Exposed for any host that
   *  needs to re-parent it for special layouts. */
  getPlaceholderElement(): HTMLElement {
    return this.placeholder.getElement();
  }

  // ── Lifecycle ───────────────────────────────────────────────────

  destroy(): void {
    if (this.destroyed) return;
    this.destroyed = true;

    document.removeEventListener("click", this.onDocumentClick);
    document.removeEventListener("mousemove", this.onDocMouseMove);
    document.removeEventListener("mouseup", this.onDocMouseUp);
    document.removeEventListener("keydown", this.onDocKeyDown, true);

    this.autoscroll.stop();
    if (this.scrollRaf !== null) cancelAnimationFrame(this.scrollRaf);
    this.dragOverlay.stop();
    this.touch.cancel();

    if (this.sourceUnsub) this.sourceUnsub();
    if (this.sourceSyncUnsub) this.sourceSyncUnsub();
    if (this.selectionUnsub) this.selectionUnsub();

    this.detachExpansionObserver();
    if (this.parentResizeObserver) {
      this.parentResizeObserver.disconnect();
      this.parentResizeObserver = null;
    }

    if (this.placeholder.getElement().parentNode) {
      this.placeholder.getElement().parentNode!.removeChild(
        this.placeholder.getElement(),
      );
    }
  }

  // ── Selection bootstrap ────────────────────────────────────────

  private ensureSelection(): void {
    if (this.selection) return;
    this.selection = new DndSelection();
    this.selectionUnsub = this.selection.onChange(() => {
      this.opts.onChange();
    });
  }

  // ── Scroll ──────────────────────────────────────────────────────

  /** Host wires this to parent.addEventListener("scroll"). */
  onScroll = (): void => {
    if (this.isDraggingFlag) {
      this.updateHoverIndex();
      this.updatePlaceholder();
    } else if (this.foreignHoverIndex !== null && this.foreignPointer !== null) {
      // Foreign-drag autoscroll moves content under a stationary pointer —
      // re-derive the target slot and reposition the placeholder.
      this.foreignHoverIndex = this.computeForeignIndex(this.foreignPointer.y);
      this.updateForeignPlaceholder();
    }
    this.opts.onChange();
  };

  scrollToKey(key: Key): void {
    const offset = this.revealOffset(key);
    if (offset === null) return;
    const parent = this.opts.host.parent;
    this.smoothScrollTo(
      offset === "end" ? () => parent.scrollHeight - parent.clientHeight : offset,
    );
  }

  /** Where the scroll has to be for `key`'s row to be in view: null when
   *  it already is (or the key is gone), "end" for the end of the content. */
  private revealOffset(key: Key): number | "end" | null {
    if (!this.source) return null;
    const order = this.source.getOrder();
    const idx = order.indexOf(key);
    if (idx === -1) return null;
    const parent = this.opts.host.parent;
    const offset = this.virtualization.getScrollToOffset(
      idx,
      parent.scrollTop,
      parent.clientHeight,
    );
    if (offset === null) return null;
    // Scrolling down to the last row goes to the end of the content, not
    // to the row's own bottom edge, so whatever trails it comes along:
    // the host's bottom padding, and the capture slot when a real row is
    // last. The row lands with room under it instead of flush against
    // the viewport, and the slot shows as the next thing ArrowDown
    // reaches. Read per step, once the host has rendered the row.
    return idx === order.length - 1 && offset > parent.scrollTop ? "end" : offset;
  }

  /** `scrollToKey` without the animation: the row is in view at once.
   *  Applied now, again once the host has rendered (the scroll extent
   *  may not reach the row yet), and on the next frame, by when the
   *  expanded row's height has been measured. */
  private jumpToKey(key: Key): void {
    if (this.scrollRaf !== null) cancelAnimationFrame(this.scrollRaf);
    const parent = this.opts.host.parent;
    const apply = () => {
      const offset = this.revealOffset(key);
      if (offset === null) return;
      parent.scrollTop =
        offset === "end" ? parent.scrollHeight - parent.clientHeight : offset;
    };
    apply();
    queueMicrotask(apply);
    this.scrollRaf = requestAnimationFrame(() => {
      this.scrollRaf = null;
      apply();
    });
  }

  private smoothScrollTo(target: number | (() => number)): void {
    if (this.scrollRaf !== null) cancelAnimationFrame(this.scrollRaf);
    const parent = this.opts.host.parent;
    const step = () => {
      const t = typeof target === "function" ? target() : target;
      const diff = t - parent.scrollTop;
      if (Math.abs(diff) < 1) {
        parent.scrollTop = t;
        this.scrollRaf = null;
        return;
      }
      parent.scrollTop += diff * 0.35;
      this.scrollRaf = requestAnimationFrame(step);
    };
    this.scrollRaf = requestAnimationFrame(step);
  }

  // ── Keyboard ────────────────────────────────────────────────────

  /** Host wires to listbox.addEventListener("keydown"). */
  onKeyDown = (e: KeyboardEvent): void => {
    if (!this.source) return;

    if (e.key === "Escape" && this.expandedKey !== null) {
      e.preventDefault();
      this.applyExpanded(null);
      return;
    }

    const action = mapDndKeyEvent(e);
    if (action.type === "ignore") return;
    // Sidebar uses arrowNavigate:false to suppress plain-arrow selection —
    // the only visible "active" state there is the current view, not a
    // selection ring, so silent selection moves were misleading.
    if (action.type === "navigate" && !this.cfg.arrowNavigate) return;
    e.preventDefault();
    const order = this.source.getOrder();

    if (action.type === "move-selection") {
      if (this.cfg.reorder) this.handleMoveSelection(action.direction);
      return;
    }
    if (
      action.type === "navigate" &&
      action.direction === "down" &&
      this.opts.onNavigatePastEnd &&
      (order.length === 0 ||
        this.selection.getSelectionBottom() === order[order.length - 1])
    ) {
      if (this.opts.onNavigatePastEnd()) return;
    }
    // Selection-only keys share their logic with the agenda (which runs a
    // DndSelection without this controller); only the scroll is ours.
    const target = applySelectionKeyAction(this.selection, action, order, {
      multi: this.cfg.multi,
    });
    if (target !== null) this.scrollToKey(target);
  };

  private handleMoveSelection(dir: "up" | "down"): void {
    if (!this.source || !this.selection.hasSelection()) return;
    const selectedKeys = this.selection.getSelectedKeys();
    const order = this.source.getOrder();
    const keySet = new Set(selectedKeys);
    const filtered = order.filter((k) => !keySet.has(k));

    const topKey = this.selection.getSelectionTop()!;
    const topIdx = order.indexOf(topKey);
    const bottomKey = this.selection.getSelectionBottom()!;
    const bottomIdx = order.indexOf(bottomKey);

    let beforeKey: Key | null;
    if (dir === "up") {
      if (topIdx <= 0) return;
      const aboveKey = order[topIdx - 1];
      if (keySet.has(aboveKey)) return;
      const aboveIdxInFiltered = filtered.indexOf(aboveKey);
      beforeKey = aboveIdxInFiltered >= 0 ? filtered[aboveIdxInFiltered] : null;
    } else {
      if (bottomIdx >= order.length - 1) return;
      const belowKey = order[bottomIdx + 1];
      if (keySet.has(belowKey)) return;
      const belowIdxInFiltered = filtered.indexOf(belowKey);
      beforeKey =
        belowIdxInFiltered + 1 < filtered.length
          ? filtered[belowIdxInFiltered + 1]
          : null;
    }

    const txnId = this.source.apply([
      { type: "move", keys: selectedKeys, beforeKey },
    ]);
    this.source._commitUI(txnId);
    this.source._commitState(txnId);

    this.selection.updateOrder(this.source.getOrder());

    const scrollTarget =
      dir === "up"
        ? this.selection.getSelectionTop()
        : this.selection.getSelectionBottom();
    if (scrollTarget !== null) this.scrollToKey(scrollTarget);
  }

  // ── Mouse ───────────────────────────────────────────────────────

  /** Host wires to listbox.addEventListener("click"). */
  onClick = (e: MouseEvent): void => {
    if (!this.source) return;
    if (isNoSelectTarget(e)) return;

    if (this.suppressNextClick) {
      this.suppressNextClick = false;
      return;
    }

    const key = this.getKeyFromEvent(e);

    this.prevClickKey = this.lastClickKey;
    this.prevClickTime = this.lastClickTime;
    this.lastClickKey = key;
    this.lastClickTime = Date.now();

    if (key === null) {
      if (
        (this.cfg.clearOnBlankClick || this.cfg.clearOnClickOutside) &&
        this.selection.hasSelection()
      ) {
        this.selection.clear();
      }
      return;
    }

    const modKey = isMac ? e.metaKey : e.ctrlKey;

    if (this.cfg.multi && e.shiftKey) {
      this.selection.extendActive(key);
    } else if (this.cfg.multi && modKey) {
      this.selection.toggleItem(key);
    } else if (!this.isDraggingFlag) {
      this.selection.selectOnly(key);
    }
  };

  /** Host wires to listbox.addEventListener("dblclick"). */
  onDblClick = (e: MouseEvent): void => {
    if (!this.cfg.expansionEnabled) return;
    if (isNoSelectTarget(e)) return;
    let key: Key | null = null;
    if (
      this.prevClickKey !== null &&
      this.lastClickTime - this.prevClickTime < 500
    ) {
      key = this.prevClickKey;
    }
    if (key === null) key = this.getKeyFromEvent(e);
    if (key === null) return;
    if (key === this.expandedKey) return;
    this.applyExpanded(key);
  };

  private onDocumentClick = (e: MouseEvent): void => {
    const insideHost = this.isPointInside(
      this.opts.host.host,
      e.clientX,
      e.clientY,
    );
    if (
      this.cfg.clearOnClickOutside &&
      this.selection.hasSelection() &&
      !insideHost
    ) {
      this.selection.clear();
    }
    if (this.expandedKey === null) return;
    const expandedEl = this.opts.getItemElement(this.expandedKey);
    if (!expandedEl) return;
    if (!this.isPointInside(expandedEl, e.clientX, e.clientY)) {
      this.applyExpanded(null);
    }
  };

  private isPointInside(el: Element, x: number, y: number): boolean {
    const r = el.getBoundingClientRect();
    return x >= r.left && x <= r.right && y >= r.top && y <= r.bottom;
  }

  /** Host wires to listbox.addEventListener("mousedown"). */
  onMouseDown = (e: MouseEvent): void => {
    if (!this.source || e.button !== 0) return;
    if (isNoSelectTarget(e)) return;
    // ⌃-click on a Mac is a right-click (the context menu opens on the
    // `contextmenu` that follows), and a right-click leaves the
    // selection alone.
    if (isMac && e.ctrlKey) return;
    if (this.cfg.dragType === "native") return;
    const modKey = isMac ? e.metaKey : e.ctrlKey;
    if (this.expandedKey !== null) {
      // A press on another row while one is being edited. The edit ends
      // on the blur this mousedown is about to cause (its default
      // action, after this handler), and the host's settle then sets the
      // selection itself, in microtasks (cleared for a dropped draft,
      // the new item for a committed one). Select the pressed row once
      // all of that has run, a task later, so it lights on the press as
      // it does from row to row and not on the click that follows. The
      // drag is armed now and waits on the same settle (`settlePress`).
      const pressed = this.getKeyFromEvent(e);
      if (pressed === null || pressed === this.expandedKey) return;
      if (e.shiftKey || modKey) return;
      this.pendingPress = pressed;
      setTimeout(() => this.settlePress(), 0);
      this.mouseDownPos = { x: e.clientX, y: e.clientY };
      this.mouseDownKey = pressed;
      document.addEventListener("mousemove", this.onDocMouseMove);
      document.addEventListener("mouseup", this.onDocMouseUp);
      return;
    }
    if (e.shiftKey || modKey) return;

    const key = this.getKeyFromEvent(e);
    if (key === null) return;

    if (!this.selection.isSelected(key)) {
      this.selection.selectOnly(key);
    }

    this.mouseDownPos = { x: e.clientX, y: e.clientY };
    this.mouseDownKey = key;

    document.addEventListener("mousemove", this.onDocMouseMove);
    document.addEventListener("mouseup", this.onDocMouseUp);
  };

  /** Select the row pressed while another was being edited (see
   *  `onMouseDown`), once that edit has ended. Run by the press's own
   *  timer, and by the first mousemove should it come sooner. False
   *  while the edit is still open or the row is gone. */
  private settlePress(): boolean {
    const pressed = this.pendingPress;
    if (pressed === null) return true;
    if (this.expandedKey !== null || !this.source) return false;
    this.pendingPress = null;
    if (!this.source.getOrder().includes(pressed)) {
      // Nothing to select or drag: disarm the press.
      this.mouseDownPos = null;
      this.mouseDownKey = null;
      return false;
    }
    this.selection.selectOnly(pressed);
    return true;
  }

  private onDocMouseMove = (e: MouseEvent): void => {
    if (!this.mouseDownPos || !this.source) return;

    if (!this.isDraggingFlag) {
      // No drag until the pressed row is the selection: the drag carries
      // the selection, and the edited row must have collapsed.
      if (!this.settlePress()) return;
      const dx = e.clientX - this.mouseDownPos.x;
      const dy = e.clientY - this.mouseDownPos.y;
      if (Math.sqrt(dx * dx + dy * dy) < DRAG_BUFFER_PX) return;
      this.startOverlayDrag(e.clientX, e.clientY);
    }

    this.lastPointerPos = { x: e.clientX, y: e.clientY };
    this.dragOverlay.updatePosition(e.clientX, e.clientY);
    this.autoscroll.confine = this.cfg.confineAutoscroll;
    this.autoscroll.update(e.clientX, e.clientY);

    this.updateHoverIndex();
    this.updatePlaceholder();
    if (this.cfg.nudge) this.opts.onChange();

    this.dispatchDrag("move", e.clientX, e.clientY);
  };

  private onDocMouseUp = (): void => {
    document.removeEventListener("mousemove", this.onDocMouseMove);
    document.removeEventListener("mouseup", this.onDocMouseUp);
    if (this.isDraggingFlag) this.endDrag();
    this.mouseDownPos = null;
    this.mouseDownKey = null;
    // An edit that never ended (the press did not take the focus): the
    // click that follows decides the selection, as before.
    if (this.expandedKey !== null) this.pendingPress = null;
  };

  /** Document-level keydown active only while an overlay/touch drag is in
   *  flight — Escape aborts the drag. Native drags rely on the browser's
   *  own Escape-cancel (a cancelled native drag fires `dragend` with no
   *  drop, so nothing commits). */
  private onDocKeyDown = (e: KeyboardEvent): void => {
    if (e.key !== "Escape" || !this.isDraggingFlag) return;
    e.preventDefault();
    e.stopPropagation();
    this.cancelDrag();
  };

  /** Abort the in-flight overlay/touch drag: tear the drag down exactly as
   *  `endDrag` does but commit no reorder, and tell foreign drop targets
   *  (e.g. the board's other columns) to drop their placeholder previews. */
  private cancelDrag(): void {
    if (!this.isDraggingFlag) return;
    // An overlay drag keeps its document mouse listeners live between
    // pointermoves; drop them so the trailing mouseup doesn't re-run endDrag.
    document.removeEventListener("mousemove", this.onDocMouseMove);
    document.removeEventListener("mouseup", this.onDocMouseUp);
    this.touch.cancel();

    // Foreign previews live on OTHER controllers, driven by the host from
    // this drag's move events — only the host can clear them.
    this.dispatchDrag("cancel", 0, 0);

    this.dragOverlay.stop();
    this.autoscroll.stop();
    this.placeholder.clear();

    this.suppressNextClick = true;
    this.mouseDownPos = null;
    this.mouseDownKey = null;
    this.resetDragState();
    this.opts.onChange();
  }

  /** Reset all per-drag state to the idle baseline. Shared by the commit
   *  (endDrag), cancel (cancelDrag), and native-drag teardown paths. */
  private resetDragState(): void {
    this.isDraggingFlag = false;
    this.hoverIndex = null;
    this.lastPointerPos = null;
    this.probeDy = 0;
    this.draggedKeys = [];
    this.dragSet.clear();
    this.dragStartDepth = 0;
    this.dragOriginX = 0;
    this.dragCanNest = true;
    this.dropDepth = 0;
    this.dropGroup = new Set();
    this.dropGroupHead = null;
    this.collapsedOrder = [];
    this.keepAliveItems = [];
    this.visualIndexMap.clear();
    this.opts.host.listbox.style.overflow = "";
    document.removeEventListener("keydown", this.onDocKeyDown, true);
  }

  /** Snapshot which dragged rows are mounted right now (bounded by the
   *  virtualized window) as hidden keep-alive render entries. Must run
   *  at drag start, before the drag re-render unmounts them. */
  private buildKeepAlive(): void {
    this.keepAliveItems = [];
    for (const key of this.draggedKeys) {
      if (!this.opts.getItemElement(key)) continue;
      this.keepAliveItems.push({
        key,
        index: -1,
        top: 0,
        height: this.cfg.itemHeight,
        selected: false,
        selFirst: false,
        selLast: false,
        expanded: false,
        hidden: true,
      });
    }
  }

  private startOverlayDrag(x: number, y: number): void {
    // Drag operates on uniform-height layout — collapse first.
    this.collapseForDrag();

    this.isDraggingFlag = true;
    this.opts.host.listbox.style.overflow = "hidden";
    const policy = this.cfg.depthPolicy;
    const selected = this.selection.getSelectedKeys();
    // Under a depth policy a row's children ride along with it.
    this.draggedKeys =
      policy && this.source ? withRiders(this.source.getOrder(), selected, policy) : selected;
    this.dragSet = new Set(this.draggedKeys);
    if (policy) {
      this.dragOriginX = this.mouseDownPos?.x ?? x;
      const lead = this.mouseDownKey ?? selected[0];
      this.dragStartDepth = lead !== undefined ? policy.depthOf(lead) : 0;
      this.dragCanNest = !selected.some((k) => policy.childrenOf(k).length > 0);
    }
    this.rebuildCollapsedOrder();
    this.buildKeepAlive();

    const elements: HTMLElement[] = [];
    let grabElement: HTMLElement | null = null;
    for (const key of this.draggedKeys) {
      const el = this.opts.getItemElement(key);
      if (el) {
        elements.push(el);
        if (key === this.mouseDownKey) grabElement = el;
      }
    }

    this.dragOverlay.start(
      elements,
      this.draggedKeys.length,
      x,
      y,
      this.cfg.itemHeight,
      this.opts.host.listbox.clientWidth,
      grabElement ?? elements[0],
      this.cfg.placeholderGap ?? 0,
      this.cfg.rowRadius ?? BORDER_RADIUS_PX,
      policy ? this.railAt(this.dragStartDepth, this.dragStartDepth) : undefined,
    );
    this.probeDy =
      HOVER_PROBE === "center"
        ? this.dragOverlay.getGrabOffsetY() +
          (this.cfg.itemHeight - (this.cfg.placeholderGap ?? 0)) / 2
        : 0;

    // Notify host so it re-renders. The host is responsible for handling
    // dragged items per its policy:
    //   - Vanilla: tear down dragged items at drag start (calls renderer
    //     cleanup, removes from DOM). It looks at the current render state
    //     where dragged items are not in `items` (they're in `keepAlive`)
    //     and explicitly drops them from its rendered cache.
    //   - Solid: keeps dragged items mounted via keepAlive, hidden via CSS,
    //     so consumer per-item state survives the drag.
    this.opts.onChange();

    // Clamp scroll position once to fit collapsed layout.
    const visualCount = this.collapsedOrder.length;
    const listHeight = Math.max(
      this.virtualization.getTotalHeight(visualCount),
      this.opts.host.parent.clientHeight,
    );
    const maxScroll = listHeight - this.opts.host.parent.clientHeight;
    if (this.opts.host.parent.scrollTop > maxScroll) {
      this.opts.host.parent.scrollTop = Math.max(0, maxScroll);
    }

    // Escape cancels the drag. Listen at the document (capture) so it fires
    // regardless of where focus landed, and pre-empts other Escape handlers
    // (dialog close, etc.) while a drag is in flight.
    document.addEventListener("keydown", this.onDocKeyDown, true);

    this.dispatchDrag("start", x, y);
  }

  private dispatchDrag(
    type: "start" | "move" | "end" | "cancel",
    x: number,
    y: number,
  ): boolean {
    if (this.cfg.dragType !== "overlay") return false;
    if (this.draggedKeys.length === 0) return false;
    // Lazy payload: this fires on every pointermove, and a
    // whole-selection drag can carry thousands of keys — but the move
    // handler typically only sniffs `firstItem` to classify the drag.
    // Materialize the full arrays only if a listener actually reads
    // them (dragend does, for `keys`).
    const source = this.source;
    const draggedKeys = this.draggedKeys;
    let keysCache: Key[] | null = null;
    let itemsCache: unknown[] | null = null;
    const buildItems = (): unknown[] =>
      source
        ? draggedKeys
            .map((k) => source.getItem(k))
            .filter((i): i is unknown => i !== undefined)
        : [];
    const detail: DndDragEventDetail = {
      x,
      y,
      probeY: y + this.probeDy,
      get keys(): Key[] {
        return (keysCache ??= [...draggedKeys]);
      },
      get items(): unknown[] {
        return (itemsCache ??= buildItems());
      },
      get firstItem(): unknown {
        if (itemsCache) return itemsCache[0];
        if (!source) return undefined;
        for (const k of draggedKeys) {
          const it = source.getItem(k);
          if (it !== undefined) return it;
        }
        return undefined;
      },
    };
    const event = new CustomEvent(`primavera-dnd-drag${type}`, {
      bubbles: true,
      composed: true,
      cancelable: type === "end",
      detail,
    });
    this.opts.host.host.dispatchEvent(event);
    return event.defaultPrevented;
  }

  private endDrag(): void {
    const pos = this.lastPointerPos ?? { x: 0, y: 0 };
    const consumed = this.dispatchDrag("end", pos.x, pos.y);

    this.dragOverlay.stop();
    this.autoscroll.stop();
    this.placeholder.clear();

    if (
      !consumed &&
      this.cfg.reorder &&
      this.hoverIndex !== null &&
      this.source
    ) {
      const beforeKey =
        this.hoverIndex < this.collapsedOrder.length
          ? this.collapsedOrder[this.hoverIndex]
          : null;
      const txnId = this.source.apply([
        this.cfg.depthPolicy
          ? { type: "move", keys: this.draggedKeys, beforeKey, depth: this.dropDepth }
          : { type: "move", keys: this.draggedKeys, beforeKey },
      ]);
      this.source._commitUI(txnId);
      this.source._commitState(txnId);
    }

    if (this.isDraggingFlag) this.suppressNextClick = true;
    this.resetDragState();
    this.opts.onChange();
  }

  // ── Native drag ─────────────────────────────────────────────────

  /** Host wires to per-item dragstart event for native drag mode. */
  onNativeDragStart = (e: DragEvent, key: Key): void => {
    if (!this.source || !this.renderer) return;
    if (this.expandedKey !== null) {
      e.preventDefault();
      return;
    }
    if (!this.selection.isSelected(key)) {
      this.selection.selectOnly(key);
    }

    this.collapseForDrag();
    this.isDraggingFlag = true;
    this.draggedKeys = this.selection.getSelectedKeys();
    this.dragSet = new Set(this.draggedKeys);
    this.rebuildCollapsedOrder();
    this.buildKeepAlive();

    if (!this.dragNative) {
      this.dragNative = new DndDragNative(this.renderer);
    }

    const items = this.draggedKeys
      .map((k) => this.source!.getItem(k))
      .filter((i) => i !== undefined);
    this.dragNative.onDragStart(e, this.draggedKeys, items);

    if (!this.nativeListenersAttached) {
      this.opts.host.listbox.addEventListener("dragover", this.onNativeDragOver);
      this.opts.host.listbox.addEventListener("drop", this.onNativeDrop);
      this.opts.host.listbox.addEventListener("dragleave", this.onNativeDragLeave);
      this.nativeListenersAttached = true;
    }

    this.opts.onChange();
  };

  private onNativeDragOver = (e: DragEvent): void => {
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = "move";

    const rect = this.opts.host.parent.getBoundingClientRect();
    const y = e.clientY - rect.top + this.opts.host.parent.scrollTop;
    const order = this.source!.getOrder();
    this.hoverIndex = this.virtualization.getIndexAtY(y, order.length + 1);

    this.autoscroll.update(e.clientX, e.clientY);
    this.updatePlaceholder();
    if (this.cfg.nudge) this.opts.onChange();
  };

  private onNativeDragLeave = (): void => {
    this.hoverIndex = null;
    this.placeholder.clear();
  };

  private onNativeDrop = (e: DragEvent): void => {
    e.preventDefault();
    this.endDrag();
  };

  /** Host wires to per-item dragend event for native drag mode. */
  onNativeDragEnd = (): void => {
    if (this.nativeListenersAttached) {
      this.opts.host.listbox.removeEventListener("dragover", this.onNativeDragOver);
      this.opts.host.listbox.removeEventListener("drop", this.onNativeDrop);
      this.opts.host.listbox.removeEventListener("dragleave", this.onNativeDragLeave);
      this.nativeListenersAttached = false;
    }

    if (this.dragNative) this.dragNative.onDragEnd();
    this.autoscroll.stop();

    if (this.isDraggingFlag) {
      this.resetDragState();
      this.placeholder.clear();
      this.opts.onChange();
    }
  };

  // ── Touch ───────────────────────────────────────────────────────

  onTouchStart = (e: TouchEvent): void => {
    if (!this.source) return;
    if (isNoSelectTarget(e)) return;
    if (this.expandedKey !== null) return;
    const key = this.getKeyFromTouchEvent(e);
    if (key === null) return;
    const t = e.touches[0];
    this.touch.onTouchStart(key, t.clientX, t.clientY);
  };

  onTouchMove = (e: TouchEvent): void => {
    const t = e.touches[0];
    const result = this.touch.onTouchMove(t.clientX, t.clientY);

    switch (result.type) {
      case "drag-start":
        e.preventDefault();
        if (!this.selection.isSelected(result.key)) {
          this.selection.selectOnly(result.key);
        }
        this.startOverlayDrag(result.x, result.y);
        break;
      case "dragging":
        e.preventDefault();
        this.dragOverlay.updatePosition(result.x, result.y);
        this.autoscroll.update(result.x, result.y);

        if (this.source) {
          const rect = this.opts.host.parent.getBoundingClientRect();
          if (
            (this.cfg.depthPolicy !== undefined ||
              (result.x >= rect.left && result.x <= rect.right)) &&
            result.y >= rect.top &&
            result.y <= rect.bottom
          ) {
            const y =
              result.y +
              this.probeDy -
              rect.top +
              this.opts.host.parent.scrollTop;
            this.hoverIndex = this.virtualization.getIndexAtY(
              y,
              this.source.getOrder().length,
            );
            this.applyDepthPolicy(result.x);
          } else {
            this.hoverIndex = null;
          }
          this.updatePlaceholder();
          if (this.cfg.nudge) this.opts.onChange();
        }
        this.dispatchDrag("move", result.x, result.y);
        break;
      case "scroll":
        break;
    }
  };

  onTouchEnd = (e: TouchEvent): void => {
    const t = e.changedTouches[0];
    const result = this.touch.onTouchEnd(t.clientX, t.clientY);
    switch (result.type) {
      case "select":
        this.selection.selectOnly(result.key);
        break;
      case "drag-end":
        this.endDrag();
        break;
    }
  };

  // ── Hover / placeholder ─────────────────────────────────────────

  private updateHoverIndex(): void {
    if (!this.source || !this.lastPointerPos) return;
    const rect = this.opts.host.parent.getBoundingClientRect();
    const { x, y } = this.lastPointerPos;
    // On rails (a depth policy) the stack never leaves the list sideways,
    // so neither does the drop: only leaving above or below clears it.
    const inX = this.cfg.depthPolicy !== undefined || (x >= rect.left && x <= rect.right);
    if (inX && y >= rect.top && y <= rect.bottom) {
      // The pointer decides whether the drag is over this list at all;
      // the probe decides which slot.
      const scrollY =
        y + this.probeDy - rect.top + this.opts.host.parent.scrollTop;
      const nonDragCount = this.collapsedOrder.length;
      this.hoverIndex = Math.max(
        0,
        Math.min(Math.floor(scrollY / this.cfg.itemHeight), nonDragCount),
      );
      this.applyDepthPolicy(x);
    } else {
      this.hoverIndex = null;
      this.dropDepth = 0;
      this.dropGroup = new Set();
      this.dropGroupHead = null;
    }
  }

  /** The drag stack's rails at `depth` (`DndDragOverlay` rail): the
   *  listbox's left edge indented by the depth, its right edge, and the
   *  grabbed row's own indent to take out of the clones. */
  private railAt(depth: number, startDepth: number): { left: number; right: number; shift: number } {
    const indent = this.cfg.depthPolicy?.indent ?? 0;
    const rect = this.opts.host.listbox.getBoundingClientRect();
    return { left: rect.left + depth * indent, right: rect.right, shift: startDepth * indent };
  }

  /** Clamp the drop to what its gap allows (`resolveDepthDrop`): may move
   *  the gap down past a group the drag can't join, and sets the drop's
   *  depth and the group it joins from the sideways distance moved. */
  private applyDepthPolicy(x: number): void {
    const policy = this.cfg.depthPolicy;
    if (!policy || this.hoverIndex === null) return;
    const dx = x - this.dragOriginX;
    const drop = resolveDepthDrop(
      this.collapsedOrder,
      this.hoverIndex,
      this.dragStartDepth,
      dx,
      this.dragCanNest,
      policy,
    );
    this.hoverIndex = drop.index;
    this.dropDepth = drop.depth;
    this.dragOverlay.setRailLeft(this.railAt(drop.depth, this.dragStartDepth).left);
    this.dropGroup = new Set(drop.group);
    this.dropGroupHead = drop.group[0] ?? null;
  }

  private updatePlaceholder(): void {
    if (!this.cfg.reorder || this.hoverIndex === null) {
      this.placeholder.clear();
      return;
    }
    this.renderPlaceholder(this.hoverIndex);
  }

  private rebuildCollapsedOrder(): void {
    if (!this.source) return;
    const order = this.source.getOrder();
    this.collapsedOrder = [];
    this.visualIndexMap.clear();
    for (const key of order) {
      if (!this.dragSet.has(key)) {
        this.visualIndexMap.set(key, this.collapsedOrder.length);
        this.collapsedOrder.push(key);
      }
    }
  }

  // ── Expansion ──────────────────────────────────────────────────

  private applyExpanded(next: Key | null): void {
    if (next === this.expandedKey) return;
    this.clearExpandedState(false);
    this.expandedKey = next;
    this.notifyExpanded(next);
    if (next !== null) {
      // Selection collapses to just the expanded item; chrome is suppressed
      // while expandedKey is set, then reappears on collapse.
      this.selection.selectOnly(next);
    }
    this.opts.onChange();
    // Bring the expanded row into view ourselves, by slot geometry, the
    // way arrow navigation does. The row's editor focuses with
    // preventScroll, so this is the only scroll: left to the browser's
    // focus-time reveal, Safari aligns the caret's line box to the
    // nearest edge (the row's padding falls off the bottom) or, with an
    // empty editable, does not scroll at all, while Chrome centres.
    // Without the animation: while a scroll is still easing, the
    // browser's own caret reveal (on a keystroke, which nothing turns
    // off) jumps to a different offset and the two fight.
    if (next !== null) this.jumpToKey(next);
  }

  private notifyExpanded(next: Key | null): void {
    this.renderer?.setExpanded?.(next);
  }

  private clearExpandedState(notifyHost: boolean): void {
    this.detachExpansionObserver();
    this.expandedKey = null;
    this.measuredExpandedHeight = 0;
    if (notifyHost) this.notifyExpanded(null);
  }

  private collapseForDrag(): void {
    if (this.expandedKey === null) return;
    this.detachExpansionObserver();
    const oldEl = this.opts.getItemElement(this.expandedKey);
    if (oldEl) {
      // Synchronously reset the outer's height with no transition so
      // getBoundingClientRect (used in overlay setup) sees collapsed layout.
      const prev = oldEl.style.transition;
      oldEl.style.transition = "none";
      oldEl.style.height = `${this.cfg.itemHeight}px`;
      void oldEl.offsetHeight;
      oldEl.style.transition = prev;
    }
    this.clearExpandedState(true);
    this.virtualization.setExpanded(null, this.cfg.itemHeight);
  }

  private attachExpansionObserver(inner: HTMLElement): void {
    this.detachExpansionObserver();
    this.observedInnerEl = inner;
    this.expandedObserver = new ResizeObserver((entries) => {
      const entry = entries[0];
      if (!entry) return;
      const box = entry.borderBoxSize?.[0];
      const h = box ? box.blockSize : entry.contentRect.height;
      if (Math.abs(h - this.measuredExpandedHeight) > 0.5) {
        this.measuredExpandedHeight = h;
        this.opts.onChange();
      }
    });
    this.expandedObserver.observe(inner);
  }

  private detachExpansionObserver(): void {
    if (this.expandedObserver) {
      this.expandedObserver.disconnect();
      this.expandedObserver = null;
    }
    this.observedInnerEl = null;
  }

  // ── Helpers ─────────────────────────────────────────────────────

  private getKeyFromEvent(e: MouseEvent): Key | null {
    const target = e.target as HTMLElement;
    const option = target.closest<HTMLElement>("[role=option]");
    if (!option || option.dataset.key === undefined) return null;
    return option.dataset.key;
  }

  private getKeyFromTouchEvent(e: TouchEvent): Key | null {
    const target = e.target as HTMLElement;
    const option = target.closest<HTMLElement>("[role=option]");
    if (!option || option.dataset.key === undefined) return null;
    return option.dataset.key;
  }
}

/** A press, click or tap inside an element marked `data-dnd-no-select`
 *  (a row's checkbox, `CheckSlot`) is the control's own: it neither
 *  selects the row, arms a drag nor opens the row for editing, and the
 *  selection stays as it was. */
function isNoSelectTarget(e: Event): boolean {
  const t = e.target;
  return t instanceof Element && t.closest("[data-dnd-no-select]") !== null;
}
