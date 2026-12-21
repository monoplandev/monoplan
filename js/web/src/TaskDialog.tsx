// The "open task" detail surface: a centered dialog (or an inline pane
// when the side panel is showing) driven
// purely by an item id, so the same component can later back a native
// detached window. Notes live here only — the inline row editor is
// text-only "quick entry". The title is buffered locally and flushed to
// the replica when its editor blurs, on close and before stepping to a
// neighbour (last write wins). A capture becomes a real item the moment
// its title blurs with text in it (`promote`), so the notes stream from
// the start and nothing is lost to a closed tab. Notes stream as deltas
// both ways (spec/notes-plan.md Phase 2): every input event sends the
// editor's change to the core, and a live peer edit arrives as a delta
// that is applied under the caret instead of replacing the field.

import { Dialog } from "@kobalte/core/dialog";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { Switch } from "@kobalte/core/switch";
import {
  createEffect,
  createMemo,
  createSignal,
  For,
  onCleanup,
  Show,
  untrack,
} from "solid-js";
import { Portal } from "@solidjs/web";
import { Avatar } from "./Avatar.tsx";
import { PlaceField } from "./PlaceField.tsx";
import type { PlaceSuggestion } from "./placeSuggest.ts";
import { WhenField } from "./WhenField.tsx";
import { fixedWhen, zoneWall } from "./zones.ts";
import { ListPicker, type ListOption } from "./ListPicker.tsx";
import { AssigneeField, type Assignment } from "./AssigneeField.tsx";
import { SubtasksField } from "./SubtasksField.tsx";
import { FilesField } from "./FilesField.tsx";
import type { FilesHost } from "./sync/files.ts";
import checkSvg from "./icons/check.svg?raw";
import crossSvg from "./icons/cross.svg?raw";
import dotsHorizontalSvg from "./icons/dots-horizontal.svg?raw";
import starFilledSvg from "./icons/star-filled.svg?raw";
import {
  formatDateTime,
  formatDialogStamp,
  formatElapsed,
  nowMs,
  whenTime,
} from "./format.tsx";
import {
  applySuggestionChange,
  raisedDate,
  shownSuggestion,
  suggestionFor,
  titleDate,
} from "./whenSuggest.ts";
import { WhenSuggestion } from "./WhenSuggestion.tsx";
import { useAppI18n, laneLabel } from "./i18n.tsx";
import {
  collapsedCaretOffset,
  openLinkOnClick,
  refreshLinks,
  placeCaretAtEnd,
  placeCaretAtOffset,
  placeCaretAtStart,
  setLinkifiedText,
} from "./linkify.ts";
import {
  applyDelta,
  diffToDelta,
  transformOffset,
  type NotesDeltaOp,
} from "./notesDelta.ts";
import { pasteAsPlainText } from "./plainTextPaste.ts";
import { itemUrl } from "./url.ts";
import { useCanCopyLink } from "./SessionContext.tsx";
import { trackOverlay } from "./overlay.ts";
import {
  isBinned,
  isCancelled,
  isClosed,
  isDone,
  isEvent,
  fromEffect,
  withFlushHeld,
  WORKFLOW_STATES,
  type DocApp,
  type ItemView,
  type ListView,
  type Place,
  type WorkflowState,
} from "./sync/store.ts";
import type { RevealTarget } from "./ItemContextMenu.tsx";
import { CheckSlot } from "./TaskCheck.tsx";

/** Known places handed to the place field when its popover opens: enough
 *  for prefix narrowing to always have something to show, few enough to
 *  parse per open. */
const KNOWN_PLACES_LIMIT = 200;

/** A new-item capture target (`TaskDialog.newItem`): a target open lane
 *  to capture into, plus what the capture opens with. */
export type NewItemTarget = {
  listId: string;
  /** Set only when the surface re-targets a capture at a list of
   *  another workspace: the doc that list is in. The owner then hosts
   *  the capture in that doc. Absent ≡ the capture's current doc. */
  docId?: string;
  /** Which open lane to capture into (`backlog` is also the list view's
   *  default). */
  state: WorkflowState;
  /** Open-projection index to insert at (N capture below a board
   *  card, a list draft's slot). Omitted lands at the top of the lane. */
  index?: number;
  /** Log an already-completed item: created open, marked done on commit. */
  done?: boolean;
  /** Planned date the capture opens with (the calendar's Add prefills
   *  today). */
  when?: string;
  /** Minutes `when` runs for (a span dragged on the week grid). Goes
   *  with `when`: nothing without one. */
  duration?: number;
  /** The zone that `when` is fixed to (a capture re-targeted to another
   *  workspace keeps it). */
  zone?: string;
  /** Open with the Event box ticked (the calendar's Add): the capture
   *  becomes an event (`spec/events-plan.md`) while it keeps a date. */
  event?: boolean;
  /** Started from a span drafted on the calendar's week grid: the grid
   *  keeps the span highlighted while this capture is open (re-targets
   *  spread the target, so they keep it). */
  grid?: boolean;
  /** Whether the capture opens pinned to Focus (a Focus-lens draft). */
  focus?: boolean;
  /** List-view draft mirror. The owner's inline draft row is the
   *  capture's title editor while `"row"`: the surface follows the row's
   *  text (`draftText`), holds the fields the row has no room for, and
   *  commits through `captureRef` when the row settles. Pointing into
   *  the pane ends the row: a named draft is committed there and then,
   *  and the pane follows the item; an unnamed one leaves the pane as an
   *  ordinary capture at the row's slot (`"pane"`), with the usual rules
   *  (promote on title blur, click-away commit). The surface never takes
   *  focus on its own for a draft capture: the row has the caret, or the
   *  user's click has placed it. */
  draft?: "row" | "pane";
  /** Owner-supplied creation in place of the default add, returning the
   *  new id. Owns the Focus pin when `pin` is set (a Focus-lens draft
   *  pins at its slot as it creates, which the default add cannot). */
  create?: (text: string, pin: boolean) => string;
};

/** What a draft-mirrored capture's owner commits through (`captureRef`).
 *  Both create the item from `text` (the row's title) and the surface's
 *  field buffers, and return null when `text` is blank. The owner selects
 *  what it made, so no `onCreated` follows either. */
export type CaptureHandle = {
  /** The row settled (Enter / Escape / blur): create and hand back; the
   *  owner clears the target and the surface follows its selection. */
  commit: (text: string) => string | null;
  /** The user pointed into the pane: create and switch the surface to
   *  the item in place, under the same elements with the buffers kept
   *  (the surface's own promote-on-blur path), so the click that is
   *  landing finds the control it aimed at and the caret stays its. The
   *  item is entered. */
  promote: (text: string) => string | null;
};

export function TaskDialog(props: {
  /** Who to attribute the item to in the activity log: the creator's
   *  email, `{ email: null }` for a creator no longer in the member
   *  list, or null to show nothing (Home, unstamped items). Resolved by
   *  the workspace (`spec/sharing-plan.md` §Attribution). */
  creatorOf?: (item: ItemView) => { accountId: string; email: string | null } | null;
  /** Who the item is assigned to and who it could be, or null to offer
   *  no assignment (Home, a workspace of one). The band is always there
   *  then, a muted "Assign" while the item has no assignee.
   *  Existing items only: a capture has no "…" menu. Resolved by the
   *  workspace (`spec/sharing-plan.md` §Assignment). */
  assignmentOf?: (item: ItemView) => Assignment | null;
  /** The open item's id, or null when closed. */
  itemId: () => string | null;
  setItemId: (id: string | null) => void;
  /** New-item mode: a target open lane to capture into (`backlog` is the
   *  list view's default). Mutually exclusive with `itemId`; nothing is
   *  written until the title editor blurs (or the capture closes) with a
   *  non-empty title, at which point the item is created and the surface
   *  switches to editing it (`setNewItem(null)` + `setItemId(id)`). See
   *  `NewItemTarget` for the slot, prefills and the list-view draft
   *  mirror. */
  newItem?: () => NewItemTarget | null;
  setNewItem?: (v: NewItemTarget | null) => void;
  /** Draft mirror, row phase (`newItem().draft === "row"`): the draft
   *  row's title as typed, followed into the capture's title. */
  draftText?: () => string;
  /** Draft mirror: hands the owner the handle it commits a row-phase
   *  capture through (Enter / Escape / blur on the draft row). Called
   *  with null on unmount. */
  captureRef?: (h: CaptureHandle | null) => void;
  app: DocApp;
  /** Active (non-archived) user lists — the move/capture destinations. */
  lists: () => ListView[];
  /** The other workspaces' destinations (`foreign`, each with its
   *  `docId`), offered after this doc's own lists. */
  otherLists?: () => ListOption[];
  /** Move the open item to a list of another workspace
   *  (`spec/sharing-plan.md` "Cross-doc move"). The surface has settled
   *  its edits into the item first; the owner confirms when the move
   *  changes who can see it, and the surface then follows the item into
   *  its new doc. */
  onMoveAcross?: (id: string, docId: string, listId: string) => void;
  /** Name of the shared workspace the item lives in, shown in the list
   *  picker; null for Personal, which is the default and goes unsaid. */
  docLabel?: () => string | null;
  /** The account's known places, newest use first, at most `limit`.
   *  Account-scoped like the star, so not read through `app`: a place
   *  used in any workspace is suggested in every other. */
  knownPlaces: (limit: number) => PlaceSuggestion[];
  /** The host half of attachments (`sync/files.ts`): uploads and
   *  downloads. The entries themselves are `app`'s. */
  files: FilesHost;
  /** The star. Focus lives in the Home doc for every workspace
   *  (spec/focus.md: a shared doc's item is a foreign ref), so neither
   *  the read nor the writes can go through `app` when it is not Home.
   *  `add` takes the id of an item of `app`, including one created in
   *  the same batch, which the routed layer could not yet place. */
  focus: {
    isFocused: (id: string) => boolean;
    add: (id: string) => void;
    remove: (id: string) => void;
  };
  /** The alert near an item's place (`spec/place-alerts.md`): the
   *  account's own choice, held in Home like the star, for an item of
   *  any workspace. Only iOS shows the alert. */
  placeAlert: {
    isOn: (id: string) => boolean;
    set: (id: string, on: boolean) => void;
  };
  /** True when the user has entered the shown item (Enter on a row, a
   *  row's open control, a Find pick, a link, a click into the pane):
   *  the non-modal shells land the caret. False while the side pane is
   *  merely following the list selection, which leaves focus on the list.
   *  Notifies (without changing) on a re-entry of the same item, which
   *  re-lands the caret. Treated as true when omitted, and ignored for a
   *  new-item capture, which always lands the caret. */
  entered?: () => boolean;
  /** The planned-date popover's open state, owned by the caller so it
   *  can open the surface with the popover already showing. Cleared by
   *  the surface as it closes. */
  whenOpen: () => boolean;
  setWhenOpen: (v: boolean) => void;
  /** Called as the dialog closes so the owner can restore focus (to the
   *  list). Fires from Kobalte's close-auto-focus hook, which we take over
   *  to steer focus back to the listbox instead of the trigger. */
  onClosed?: () => void;
  /** Side-panel shell only: Enter in the title, Escape, or ⌘Enter hands
   *  keyboard focus back to the list/board. The owner focuses its items
   *  listbox and un-enters the item, which the pane keeps showing as the
   *  followed row; the inverse of `onFocused`. */
  onReleaseFocus?: () => void;
  /** Side-panel shell only: focus entered the pane (a click into it)
   *  while it was following the selection. The owner enters the shown
   *  item, which is what the address bar follows (`spec/urls.md`). */
  onFocused?: () => void;
  /** Pushes the in-progress title into a UI-only channel so the list row
   *  mirrors the edit live — without a sync op per keystroke. The real
   *  write still happens once, when the title editor blurs (or the
   *  surface closes / switches target). */
  onLiveText?: (text: string) => void;
  /** Fires with the id of a capture's item once the surface is done with
   *  it (close, or the side pane handing focus back), so the caller can
   *  select/scroll to it (used by the board's "+" capture). Deferred past
   *  the item's creation because the reveal takes focus. */
  onCreated?: (id: string) => void;
  /** Desktop side panel host. When it resolves to an element the surface
   *  renders inline there (non-modal: the list stays live, clicking another
   *  row swaps the open item in place) instead of as the centred dialog. */
  panelMount?: () => HTMLElement | null;
  /** Jump to the view that shows this item (the Workspace reveal path:
   *  switch view, select + scroll the row). The dialog closes so the
   *  revealed row isn't hidden behind the modal. */
  onReveal?: (id: string, where: RevealTarget) => void;
  /** Whether the workspace behind the surface is the calendar, which
   *  hides the menu's "Open in calendar". */
  inCalendar?: () => boolean;
  /** The list view behind the surface, if any, which hides the menu's
   *  "Show in <list>" for that list's own items. */
  currentListId?: () => string | null;
}) {
  const { m, locale } = useAppI18n();
  const canCopyLink = useCanCopyLink();

  // Shell selection, by viewport alone (never a preference). With room
  // for the side panel: an inline pane portaled into it. Narrower: the
  // modal Dialog, styled as a floating sheet over the content.
  const panelHost = createMemo(() => props.panelMount?.() ?? null);
  const panelMode = () => panelHost() !== null;

  // A plain read, not a memo: the cleanup `settle` (the surface remounting
  // per doc, see the owner's `taskApp`) runs after Solid has disposed this
  // component's memos, which then hand back their last value. A capture
  // the owner has just committed and cleared would read as still pending
  // and be created again; the live signal reads null.
  const newItemTarget = () => props.newItem?.() ?? null;
  const isNew = createMemo(
    () => props.itemId() === null && newItemTarget() !== null,
  );
  const open = createMemo(
    () => props.itemId() !== null || newItemTarget() !== null,
  );
  // The modal dialog suppresses the workspace's global shortcuts while
  // open; the inline pane is non-modal by design, so the list behind it
  // keeps its keys (the editable-surface guard still covers typing here).
  trackOverlay(() => open() && !panelMode());

  const item = createMemo<ItemView | undefined>(() => {
    const id = props.itemId();
    return id ? props.app.state.itemsById[id] : undefined;
  });

  // Whether the open item currently has a Focus ref (spec/focus.md),
  // local or foreign — read from Home, not `app`.
  const focused = createMemo(() => {
    const id = props.itemId();
    return id ? props.focus.isFocused(id) : false;
  });
  const toggleFocus = () => {
    const id = props.itemId();
    if (!id) return;
    if (focused()) props.focus.remove(id);
    else props.focus.add(id);
  };

  // If the open item vanishes (deleted here or by a peer), close.
  createEffect(
    () => props.itemId() !== null && !item(),
    (gone) => {
      if (gone) props.setItemId(null);
    },
  );

  // A new capture takes over from an open item. Only reachable through the
  // non-modal shells (the modal blocks the Add buttons); the load effect
  // below flushes the item's edits before the capture form loads.
  createEffect(
    () => !!newItemTarget() && untrack(() => props.itemId()) !== null,
    (takeOver) => {
      if (takeOver) props.setItemId(null);
    },
  );

  // Move-to-list options: Inbox, Events (`spec/events-plan.md`: moving
  // there is what makes an item an event), then every *active* user list —
  // archived lists are not offered as destinations. If the open item's
  // home list is itself archived, it is appended so the picker still
  // renders the current list's name (and moving *out* to an active list
  // remains possible).
  // What a capture opens with (`NewItemTarget`): the date its owner
  // prefilled, the zone that date is fixed to (the date is then the
  // time on that zone's clock, as the fields show it), the Event box
  // and the pin. They are not the user's edits, so they wait for the
  // item and go on it as it is created. Nothing else waits: the first
  // thing the user sets on a capture creates its item (`editId`).
  // Declared ahead of the list options, which name "no list" by whether
  // there is a date.
  const preWhen = (): string | null => newItemTarget()?.when ?? null;
  const preDuration = (): number | null => {
    const nw = newItemTarget();
    return nw?.when != null ? (nw.duration ?? null) : null;
  };
  const preZone = (): string | null => newItemTarget()?.zone ?? null;
  const preEvent = (): boolean => newItemTarget()?.event ?? false;
  const preFocus = (): boolean => newItemTarget()?.focus ?? false;
  const listOptions = createMemo<ListOption[]>(() => {
    // A shared workspace's lists carry its name, this doc's included;
    // Personal's go unsaid.
    const workspace = props.docLabel?.() ?? undefined;
    // "No list" is Inbox for an undated item and the calendar for a
    // dated one (`spec/inbox-plan.md` "Membership"): same id, the name
    // of where the item will show.
    const dated = (item() ? item()?.when : preWhen()) != null;
    const opts: ListOption[] = [
      {
        id: "inbox",
        name: dated ? m().nav.upcoming : m().nav.inbox,
        calendar: dated,
        workspace,
      },
      // `lists` is in tree order, so a nested list follows its parent.
      ...props.lists().map((l): ListOption => ({
        id: l.id,
        name: l.name,
        icon: l.icon,
        workspace,
        depth: l.parent !== undefined ? 1 : undefined,
      })),
    ];
    const currentId = item()?.listId;
    if (currentId && !opts.some((o) => o.id === currentId)) {
      const current = props.app.state.listsById[currentId];
      if (current) {
        opts.push({ id: current.id, name: current.name, icon: current.icon, workspace });
      }
    }
    // The other workspaces' "no list" options follow the same naming.
    const others = (props.otherLists?.() ?? []).map((o) =>
      dated && o.id === "inbox" ? { ...o, name: m().nav.upcoming, calendar: true } : o,
    );
    return [...opts, ...others];
  });
  const moveItemToList = (targetId: string, currentListId: string) => {
    const id = props.itemId();
    if (!id || targetId === currentListId) return;
    const idx = props.app.state.listOpen[targetId]?.length ?? 0;
    props.app.moveItem(id, targetId, idx);
  };

  // Re-target a new-item capture at a different list. The insert index is
  // dropped — a position in the old list's Open projection is meaningless in
  // the new one, so the item appends.
  const setNewItemList = (targetId: string) => {
    const nw = newItemTarget();
    if (!nw || targetId === nw.listId) return;
    props.setNewItem?.({
      listId: targetId,
      state: nw.state,
      done: nw.done,
      // A draft capture stays one (row phase: the row keeps mirroring
      // and settles it; pane phase: the caret stays the user's). The
      // owner's `create` goes with the slot: it placed the item in the
      // old list.
      draft: nw.draft,
    });
  };
  // Re-target a capture at a list of another workspace. The surface is
  // per doc, so the owner remounts it on the target's: what the capture
  // opens with (date, pin) rides the new target. A capture that already has a title is not
  // re-targeted but created where it is and then moved, so nothing
  // typed is dropped (reaching the picker blurs the title, which
  // promotes a named capture anyway).
  const setNewItemAcross = (docId: string, targetId: string) => {
    const nw = newItemTarget();
    if (!nw) return;
    if (text().trim()) {
      const id = promote();
      if (id) props.onMoveAcross?.(id, docId, targetId);
      return;
    }
    props.setNewItem?.({
      listId: targetId,
      docId,
      state: nw.state,
      done: nw.done,
      draft: nw.draft,
      when: nw.when,
      duration: nw.duration,
      zone: nw.zone,
      event: nw.event,
      focus: nw.focus,
    });
  };
  // Move the open item to another workspace's list. Its edits are
  // settled into the item first (title, notes, the open notes session
  // as its undo step): the item leaves this doc, and the surface
  // remounts on the doc it lands in.
  const moveItemAcross = (id: string, docId: string, targetId: string) => {
    flush(id);
    endNotesEdit();
    props.onMoveAcross?.(id, docId, targetId);
  };
  // Toggle whether a new capture is logged as already-done.
  const setNewItemDone = (done: boolean) => {
    const nw = newItemTarget();
    if (!nw) return;
    props.setNewItem?.({ ...nw, done });
  };
  // Re-target a new capture's lifecycle from the status badge. Done routes
  // through the `done` flag (create open, mark done on commit — same as the
  // header checkbox); an open state re-targets the lane and clears it.
  const setNewItemState = (state: WorkflowState) => {
    const nw = newItemTarget();
    if (!nw) return;
    if (state === "done") props.setNewItem?.({ ...nw, done: true });
    else props.setNewItem?.({ ...nw, state, done: false });
  };

  // The title buffer. Handlers read it straight after writing it (a
  // capture committed from the draft row, a save right after typing),
  // where a signal would still read the previous value until the update
  // lands, so the text itself is a plain variable; the signal only wakes
  // the reactive readers (the date suggestion).
  let textBuf = "";
  const [textTick, setTextTick] = createSignal("");
  const text = (): string => {
    textTick();
    return textBuf;
  };
  const setText = (v: string) => {
    textBuf = v;
    setTextTick(v);
  };
  // The notes buffer: a plain variable, read and written only by the
  // handlers and the delta bridge (nothing renders it), which read it
  // straight after writing it.
  let notesBuf = "";
  const notes = (): string => notesBuf;
  const setNotes = (v: string) => {
    notesBuf = v;
  };
  // The title and notes editors are contenteditable (not textareas) so that
  // http(s) URLs render as clickable anchors, matching the row quick-entry
  // editor. Their content is set imperatively from the buffers on load — it
  // is never value-bound, so reactive updates can't clobber a live caret.
  let titleRef: HTMLDivElement | undefined;
  let notesRef: HTMLDivElement | undefined;
  // The item a capture's subtasks field has made (`promote`), for the
  // field to stay the same one across it (`subKey`); the plain copy is
  // for handlers, which run before the signal's update lands.
  const [promotedSub, setPromotedSub] = createSignal<string | null>(null);
  let promotedSubId: string | null = null;
  // What the subtasks field is showing: an item's id, or a capture's
  // own key, which it keeps once the capture is an item. The field is
  // built per key and its writes go to that key's item, never to
  // whatever the surface has moved on to: a field's blur can come after
  // the switch (text left in the add field is committed as the caret
  // leaves it).
  const [captureSeq, setCaptureSeq] = createSignal(0);
  const captureKey = (): string => `new-${captureSeq()}`;
  const subKey = (): string | null => {
    const it = item();
    if (it) return it.id === promotedSub() ? captureKey() : it.id;
    return isNew() ? captureKey() : null;
  };
  /** The item a field built for `key` writes to. A capture's is made
   *  here when `create` asks (its first subtask); null when there is
   *  none, or the capture is gone. */
  const subItem = (key: string, create: boolean): string | null => {
    if (!key.startsWith("new-")) return key;
    if (key !== captureKey()) return null;
    if (loadedId === "new") return create ? promote(true) : null;
    return promotedSubId;
  };
  // The date phrase in the title that has had its hearing
  // (`whenSuggest.ts`, as `titleDate().key`): the one the title loaded
  // with, or the one last answered or written to the item as a
  // suggestion. Only a phrase that differs from it raises a new
  // suggestion, so retyping around a declined date does not ask again.
  // Null: the title had no date phrase.
  const [askedKey, setAskedKey] = createSignal<string | null>(null);
  const dateOpts = () => ({ now: nowMs(), locale: locale() });
  // Called from handlers and effect callbacks alike: the clock and the
  // locale are read once, for the record of what was asked.
  const markAsked = (title: string) =>
    setAskedKey(titleDate(title, untrack(dateOpts))?.key ?? null);

  // Which id the buffers currently hold. A plain var (not a signal): it's
  // written from the load effect, never read reactively.
  let loadedId: string | null = null;
  // The store's title text the `text` buffer was last aligned with: what
  // the load effect read, or what `flush` last wrote. The buffer is
  // "clean" while it still matches this; a clean buffer follows the
  // store (undo/redo, a peer rename), a dirty one keeps the user's
  // in-flight typing.
  let syncedText = "";
  // The id a capture was promoted to, held until the surface is done
  // with it so `onCreated` fires at the old time (see the prop's doc).
  let createdId: string | null = null;
  // The id `promote` flipped the target to, until the non-modal focus
  // effect has seen that target: it re-runs on the change and must not
  // yank the caret (which just left the title, or is being placed by the
  // click that caused the promotion) back to it. An id rather than a
  // flag timed around the flip, since effects flush after the flip,
  // and later still when the flip runs inside another computation.
  let promotedId: string | null = null;

  // Notes delta bridge. `synced` is the notes text the core holds for the
  // subscribed item (what the editor last sent or received); `notes()`
  // tracks the editor DOM. Their diff is the pending local delta.
  let subscribedId: string | null = null;
  let synced = "";
  // IME state: nothing crosses the boundary mid-composition (a lone
  // surrogate would be re-encoded on the way in). `compositionBase` is
  // the synced text when the composition began; inbound deltas that
  // land during it are applied to `synced` and remembered so the
  // composed text can be re-placed on top of them at the end.
  let composing = false;
  let compositionBase = "";
  let inboundDuringComposition: NotesDeltaOp[] | null = null;

  const unsubscribeNotes = () => {
    if (!subscribedId) return;
    props.app.unsubscribeNotes(subscribedId);
    subscribedId = null;
  };
  // Subscribe the editor to `id`; returns the core's current notes text.
  // A missing item (deleted under us) falls back to the store's copy and
  // leaves the editor unsubscribed, so its writes go the whole-string way.
  const subscribeNotes = (id: string, fallback: string): string => {
    unsubscribeNotes();
    try {
      synced = props.app.subscribeNotes(id);
      subscribedId = id;
    } catch (e) {
      // Loud on purpose: unsubscribed, the editor silently degrades to
      // one whole-string write on close, which looks like lost typing.
      console.error("subscribeNotes failed; notes will save on close only:", e);
      synced = fallback;
    }
    composing = false;
    inboundDuringComposition = null;
    return synced;
  };
  // Send the editor's pending local edit as a delta. Skipped mid-IME.
  const commitLocalEdit = () => {
    if (!subscribedId || composing) return;
    const next = notes();
    const ops = diffToDelta(synced, next);
    if (!ops) return;
    try {
      props.app.applyNotesDelta(subscribedId, ops);
      synced = next;
    } catch (e) {
      console.error("applyNotesDelta failed:", e);
      resyncNotesFromCore();
    }
  };
  // Reload the editor from the core (after a full resync, or a delta
  // that did not fit), keeping the caret where it was if it is in the
  // notes.
  const resyncNotesFromCore = () => {
    if (!subscribedId) return;
    const id = subscribedId;
    const caret = notesRef ? collapsedCaretOffset(notesRef) : null;
    const text = subscribeNotes(id, props.app.state.itemsById[id]?.notes ?? "");
    setNotes(text);
    loadEditor(notesRef, text);
    if (caret !== null && notesRef && document.activeElement === notesRef) {
      placeCaretAtOffset(notesRef, Math.min(caret, text.length));
    }
  };
  // Apply an inbound delta to the buffer and the DOM, moving the caret
  // with it. The DOM is re-rendered wholesale (notes are short and the
  // URL marks are recomputed with it); the caret survives via its offset.
  const applyInboundToEditor = (ops: readonly NotesDeltaOp[]) => {
    const caret = notesRef ? collapsedCaretOffset(notesRef) : null;
    const next = applyDelta(synced, ops);
    synced = next;
    setNotes(next);
    loadEditor(notesRef, next);
    if (caret !== null && notesRef && document.activeElement === notesRef) {
      placeCaretAtOffset(notesRef, transformOffset(caret, ops));
    }
  };
  const offNotesDelta = props.app.onNotesDelta((id, ops) => {
    if (!subscribedId) return;
    if (ops === null) {
      resyncNotesFromCore();
      return;
    }
    if (id !== subscribedId) return;
    if (composing) {
      // Keep `synced` truthful; the DOM catches up at compositionend.
      synced = applyDelta(synced, ops);
      inboundDuringComposition = inboundDuringComposition
        ? [...inboundDuringComposition, ...ops]
        : [...ops];
      return;
    }
    // Fold any unsent local edit in first so the inbound delta lands on
    // the text the core converted it against.
    commitLocalEdit();
    applyInboundToEditor(ops);
  });
  onCleanup(offNotesDelta);
  // Every editor change refreshes the buffer and sends the pending
  // delta. Both forms (new-item capture, existing-item edit) render
  // their own notes editor; they share these handlers.
  const onNotesInput = (e?: Event) => {
    setNotes(editorText(notesRef));
    // A capture's first note makes it an item, untitled if need be, so
    // the notes stream from here. Not mid-composition: the text is not
    // whole until it ends (`onNotesCompositionEnd`).
    if (loadedId === "new" && notes() !== "" && !(e as InputEvent | undefined)?.isComposing) {
      promote(true);
    }
    commitLocalEdit();
    if (notesRef) refreshLinks(notesRef);
  };
  const onNotesCompositionStart = () => {
    if (!subscribedId) return;
    commitLocalEdit();
    composing = true;
    compositionBase = synced;
    inboundDuringComposition = null;
  };
  const onNotesCompositionEnd = () => {
    if (!composing) {
      // A capture: the composed text is its first note.
      if (loadedId === "new") {
        setNotes(editorText(notesRef));
        if (notes() !== "") promote(true);
      }
      return;
    }
    composing = false;
    setNotes(editorText(notesRef));
    const inbound = inboundDuringComposition;
    inboundDuringComposition = null;
    if (!inbound || !subscribedId) {
      commitLocalEdit();
      return;
    }
    // Remote text arrived mid-composition. Re-place the composed edit on
    // top of the new text: shift its position through the inbound
    // delta, and keep its deletion only if nothing remote touched that
    // range (otherwise the remote text wins and the composed text is
    // inserted beside it).
    const local = diffToDelta(compositionBase, notes());
    if (!local) {
      applyInboundToEditor([]);
      return;
    }
    let retain = 0;
    let del = 0;
    let insert = "";
    for (const op of local) {
      if ("retain" in op) retain = op.retain;
      else if ("delete" in op) del = op.delete;
      else insert = op.insert;
    }
    const start = transformOffset(retain, inbound);
    const end = transformOffset(retain + del, inbound);
    const safeDelete = end - start === del ? del : 0;
    const ops: NotesDeltaOp[] = [];
    if (start > 0) ops.push({ retain: start });
    if (safeDelete > 0) ops.push({ delete: safeDelete });
    if (insert) ops.push({ insert });
    try {
      if (ops.length > 0) props.app.applyNotesDelta(subscribedId, ops);
      synced = applyDelta(synced, ops);
      setNotes(synced);
      loadEditor(notesRef, synced);
      if (notesRef && document.activeElement === notesRef) {
        placeCaretAtOffset(notesRef, start + insert.length);
      }
    } catch (e) {
      console.error("applyNotesDelta failed:", e);
      resyncNotesFromCore();
    }
  };
  // Durable capture + push of a typing burst happens on an idle timer;
  // leaving the editor, hiding the page, or unloading runs it now.
  const flushNotesNow = () => {
    commitLocalEdit();
    props.app.flushNotes();
  };
  // Leaving the editor also closes the editing session: what was typed
  // since focus arrived becomes one workspace undo step, so Cmd+Z still
  // reverts it after the caret has moved on (the browser's own text undo
  // only covers the editor while it is focused, and not at all once
  // another item's text has been loaded into it).
  const endNotesEdit = () => {
    commitLocalEdit();
    props.app.endNotesSession();
  };
  // Backgrounding or leaving the page makes everything durable: a
  // capture becomes an item, a rename is written, the notes burst is
  // flushed. Before this, the title (and a whole capture) lived only in
  // the buffers until close, so a closed tab lost them.
  const flushAll = () => {
    if (isNew()) promote();
    else flushTitle(loadedId);
    flushNotesNow();
  };
  const onVisibility = () => {
    if (document.visibilityState === "hidden") flushAll();
  };
  document.addEventListener("visibilitychange", onVisibility);
  window.addEventListener("pagehide", flushAll);
  onCleanup(() => {
    document.removeEventListener("visibilitychange", onVisibility);
    window.removeEventListener("pagehide", flushAll);
  });

  // Read the plain text out of a contenteditable editor, stripping the stray
  // <br> browsers leave behind when the last character is deleted so the
  // :empty placeholder returns.
  const editorText = (el?: HTMLDivElement): string => {
    if (!el) return "";
    if (el.textContent === "" && el.firstChild) el.replaceChildren();
    return el.textContent ?? "";
  };

  // Push a buffer value into a contenteditable editor as linkified content.
  const loadEditor = (el: HTMLDivElement | undefined, value: string) => {
    if (!el) return;
    setLinkifiedText(el, value);
    ensureTrailingBreak(el);
  };

  // A "\n" at the very end of a pre-wrap block doesn't get its own line
  // box, so the caret has nowhere to land after a trailing newline. A
  // trailing <br> gives it one; textContent ignores <br>, so the saved
  // string is unaffected.
  const ensureTrailingBreak = (el: HTMLDivElement) => {
    if (!(el.textContent ?? "").endsWith("\n")) return;
    if (el.lastChild instanceof HTMLBRElement) return;
    el.appendChild(document.createElement("br"));
  };

  // Replace the selection inside `el` with a literal "\n" text node. Done by
  // hand rather than execCommand("insertText", "\n") because WebKit (every
  // iOS browser) treats that as a block split or drops it, so the newline
  // never reaches textContent and never saves. Returns false when the
  // selection isn't inside `el`.
  const insertNewline = (el: HTMLDivElement | undefined): boolean => {
    if (!el) return false;
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0) return false;
    const range = sel.getRangeAt(0);
    if (!el.contains(range.commonAncestorContainer)) return false;
    range.deleteContents();
    const nl = document.createTextNode("\n");
    range.insertNode(nl);
    range.setStartAfter(nl);
    range.collapse(true);
    sel.removeAllRanges();
    sel.addRange(range);
    ensureTrailingBreak(el);
    setNotes(editorText(el));
    commitLocalEdit();
    return true;
  };

  // Write the buffered editor contents back to `id` if they differ. Empty
  // title is ignored (keep the existing text), mirroring the inline editor.
  // Reads the `text` / `notes` buffers (kept in step with the editors by
  // their input handlers) rather than the DOM: by the time a target switch
  // reaches the load effect below, the editors may already show the next
  // target — or, across the new-item / edit forms, be different elements.
  // The title's rename, and with it the date suggestion the new title
  // raises: a phrase not yet asked about is written to the item as its
  // pending suggestion, one the edit removed takes its suggestion along
  // (`applySuggestionChange`). One undo step with the rename.
  const flushTitle = (id: string | null) => {
    if (!id) return;
    const it = props.app.state.itemsById[id];
    if (!it) return;
    const t = text().trim();
    if (!t) return;
    props.app.withActionBatch(() => {
      if (t !== it.text) {
        syncedText = t;
        props.app.editItemText(id, t);
      }
      applySuggestionChange(
        props.app,
        id,
        { when: it.when, whenSuggested: it.whenSuggested, closed: isClosed(it) },
        t,
        askedKey(),
        dateOpts(),
      );
    });
    markAsked(t);
  };
  const flush = (id: string | null) => {
    if (!id) return;
    const it = props.app.state.itemsById[id];
    if (!it) return;
    flushTitle(id);
    const n = notes();
    if (subscribedId === id) {
      // Streaming: the core already holds every sent edit. Send what is
      // still pending, fall back to a whole-string write for anything a
      // composition left unsent, then make the burst durable.
      commitLocalEdit();
      if (n !== synced) {
        props.app.setItemNotes(id, n);
        synced = n;
      }
      props.app.flushNotes();
    } else if (n !== it.notes) {
      props.app.setItemNotes(id, n);
    }
  };

  // Settle whatever the buffers currently hold: commit a pending capture,
  // or write an open item's edits back. Idempotent — a second pass finds
  // nothing changed (or, for a capture already committed, no target).
  const settle = () => {
    if (loadedId === "new") {
      createFromBuffers();
      announceCreated();
    } else flush(loadedId);
  };

  // Load the buffers and the editor DOM when the open target changes (an
  // item, a fresh new-item capture, or nothing). Content is set
  // imperatively — never value-bound — so reactive re-renders can't
  // clobber a live caret. The outgoing target is settled first: the modal
  // shells only ever leave via `close()` (which already flushed), but the
  // inline pane swaps targets directly when another row is clicked.
  createEffect(
    () => ({ id: props.itemId(), nw: newItemTarget() }),
    ({ id, nw }) => {
      const key = id ?? (nw ? "new" : null);
      // Only the promoted target itself is exempt from the caret landing;
      // anything after it is an ordinary change (the modal shell, whose
      // focus effect never consumes the id, would otherwise carry it).
      if (key !== promotedId) promotedId = null;
      if (key === loadedId) return;
      // The rest is imperative work over the store at this moment, read
      // once (untracked), and its mutations land in the running flush.
      untrack(() => fromEffect(() => {
        settle();
        unsubscribeNotes();
        loadedId = key;
        setAssignOpen(false);
        // Closed: the editors unmount; forgetting the target means reopening
        // the same item re-pushes its content into fresh editors. The date
        // popover's open state is the caller's and outlives the surface, so
        // drop it here rather than let the next open inherit it.
        if (key === null) {
          props.setWhenOpen(false);
          return;
        }
        const it = id ? props.app.state.itemsById[id] : undefined;
        const t = it?.text ?? "";
        // The core's text is the truth for an open item (the store's copy
        // is the same string one drain behind); a capture has none yet.
        const n = id ? subscribeNotes(id, it?.notes ?? "") : "";
        setText(t);
        syncedText = t;
        markAsked(t);
        setNotes(n);
        setCaptureSeq((n) => n + 1);
        setPromotedSub(null);
        promotedSubId = null;
        // The editors mount when the surface opens; defer so their refs exist,
        // then push — but only if this target is still the one showing.
        queueMicrotask(() => {
          const curId = props.itemId();
          const curKey = curId ?? (props.newItem?.() ? "new" : null);
          if (curKey !== key) return;
          loadEditor(titleRef, t);
          loadEditor(notesRef, n);
        });
      }));
    },
  );

  // Follow the store's title while the buffer is clean. The title has no
  // delta stream like notes: once an edit is flushed, the buffer and the
  // editor DOM would otherwise hold the last-typed text forever, so an
  // undo/redo or a peer rename of the open item stayed invisible (and a
  // later flush wrote the stale buffer back over it). A dirty buffer is
  // left alone: the user's typing wins, as it always did.
  createEffect(
    () => {
      const id = props.itemId();
      if (!id || id !== loadedId) return undefined;
      return props.app.state.itemsById[id]?.text;
    },
    (storeText) => {
      if (storeText == null || storeText === syncedText) return;
      const clean = textBuf.trim() === syncedText.trim();
      syncedText = storeText;
      if (!clean) return;
      setText(storeText);
      // A title that arrived (a peer's rename, an undo) is not one typed
      // here: whoever typed it raised its suggestion.
      markAsked(storeText);
      // The row overlay mirrors the buffer; keep it in step too.
      props.onLiveText?.(storeText);
      if (!titleRef) return;
      const caret =
        document.activeElement === titleRef
          ? collapsedCaretOffset(titleRef)
          : null;
      loadEditor(titleRef, storeText);
      if (caret !== null) {
        placeCaretAtOffset(titleRef, Math.min(caret, storeText.length));
      }
    },
  );

  // Draft mirror, row phase: the title follows the owner's draft row as
  // it is typed, so the pane reads as the same item the row is
  // capturing. The row is the editor, so the caret is never here; the
  // DOM is simply re-rendered. Ends with the row: a named draft is its
  // item by then, an unnamed one leaves this as the title editor.
  createEffect(
    () => {
      const nw = newItemTarget();
      if (!nw || nw.draft !== "row" || !props.draftText) return undefined;
      return props.draftText();
    },
    (t) => {
      if (t === undefined || loadedId !== "new") return;
      setText(t);
      if (titleRef && document.activeElement !== titleRef) loadEditor(titleRef, t);
    },
  );

  // Unmounting mid-edit (the shell swapping, the workspace tearing down)
  // must not drop buffered edits.
  // Disposal can run inside a flush: the mutations land in it.
  onCleanup(() => {
    untrack(() => fromEffect(settle));
    unsubscribeNotes();
  });

  // Create a capture's item in its target lane's workflow state from the
  // buffers (title, notes) and what the capture opened with (date, pin,
  // done). An untitled capture is created only when `untitled` asks:
  // the user has set something else on it (`editId`); left alone, a
  // capture with no title is dropped, whatever its owner prefilled.
  // Returns the new id, or null when there was nothing to create. One
  // capture, one undo step: the add and every field the form set on it.
  // Undo removes the item outright; redo restores it with its notes and
  // fields. A capture without an explicit slot lands at the TOP of the
  // lane (index 0) — matching the list view's inline-draft default —
  // rather than appending.
  const createFromBuffers = (untitled = false): string | null => {
    const nw = newItemTarget();
    if (!nw) return null;
    // Already an item (`promote`): the target reads as pending until
    // the switch to it lands.
    if (loadedId !== null && loadedId !== "new") return null;
    const t = text().trim();
    if (!t && !untitled) return null;
    // The date the title suggests and nobody has answered: it goes on
    // the item as its pending suggestion; beside a picked day, only
    // its time does (`suggestionFor`), and beside a picked time nothing.
    const suggested = typedDate();
    const at = nw.index ?? 0;
    // A Done capture can't hold a Focus ref (auto-remove-on-Done,
    // spec/focus.md), so the pin buffer only applies to open captures.
    const pin = preFocus() && !nw.done;
    const id = props.app.withActionBatch(() => {
      const id = nw.create
        ? nw.create(t, pin)
        : nw.state !== "backlog"
          ? props.app.addItemInStateAt(nw.listId, t, nw.state, at)
          : props.app.addItemAt(nw.listId, t, at);
      // An owner's `create` files as Backlog; a lane picked here still
      // applies (same undo step, keeps the slot: spec/board.md).
      if (nw.create && nw.state !== "backlog") props.app.setLifecycle(id, nw.state);
      const n = notes();
      if (n) props.app.setItemNotes(id, n);
      const w = preWhen();
      if (w) props.app.setItemWhen(id, fixedWhen(w, preZone()));
      const d = preDuration();
      if (d !== null) props.app.setItemDuration(id, d);
      // After the date: setting one clears the register.
      const pending = suggested && !nw.done ? suggestionFor(suggested.when, w) : null;
      if (pending) props.app.setItemWhenSuggested(id, pending);
      if (w && preEvent()) props.app.setItemEvent(id, true);
      // An owner-supplied `create` pinned as it placed the item.
      if (pin && !nw.create) props.focus.add(id);
      // Logged-as-done capture: create open, then mark done in a second
      // op (mirrors a drag-into-Done). Stamps doneAt = now.
      if (nw.done) props.app.setDone(id, true);
      return id;
    });
    createdId = id;
    markAsked(t);
    return id;
  };

  // Promote a capture into its item and keep editing: the item is
  // created and the surface switches to it in place. Runs the moment the
  // title editor blurs with text in it, and (`untitled`) the moment the
  // user sets anything else on a capture, named or not: nothing set on
  // a capture is held back for a title, so the notes stream from here,
  // the field pickers act on the real item, and neither a closed tab
  // nor a click away loses anything. The
  // buffers carry across rather than reloading: pre-setting `loadedId`
  // makes the load effect treat the new target as already loaded, so the
  // editors (and the caret, mid-ArrowDown into the notes) are left alone.
  // The store's drains are held from the create to the target switch,
  // so the owner sees the new item and the surface's change of target as
  // one update (the list lays the item out once at its slot, with
  // nothing to re-run).
  const promote = (untitled = false): string | null =>
    withFlushHeld(() => {
      const id = createFromBuffers(untitled);
      if (!id) return null;
      loadedId = id;
      syncedText = text().trim();
      subscribeNotes(id, notes());
      setPromotedSub(id);
      promotedSubId = id;
      promotedId = id;
      props.setNewItem?.(null);
      props.setItemId(id);
      return id;
    });

  // The item a field edit is written to. On a capture that is the edit
  // that makes it one: the item is created there and then, untitled if
  // nothing is typed in the title, and the surface follows it. Null
  // when there is nothing to write to.
  const editId = (): string | null => {
    const it = item();
    if (it) return it.id;
    return loadedId === "new" ? promote(true) : loadedId;
  };

  // Hand a capture's id to the owner once the surface is done with it.
  const announceCreated = () => {
    const id = createdId;
    createdId = null;
    if (id) props.onCreated?.(id);
  };

  // Draft mirror: the owner commits a row-phase capture from its row's
  // settle (Enter / Escape / blur there). The row's text is the title,
  // the buffers supply the rest. The owner then clears the target and
  // selects the item itself, so the deferred `onCreated` is cancelled
  // (and the load effect's settle on the cleared target finds nothing:
  // `createFromBuffers` reads the target, which is gone by then).
  const commitFromRow = (text: string): string | null => {
    setText(text);
    const id = createFromBuffers();
    createdId = null;
    return id;
  };
  const promoteFromRow = (text: string): string | null => {
    setText(text);
    const id = promote();
    createdId = null;
    return id;
  };
  props.captureRef?.({ commit: commitFromRow, promote: promoteFromRow });
  onCleanup(() => props.captureRef?.(null));

  // Leaving the title editor saves it: a capture is promoted to its
  // item, an open item's rename is written. Moving on to the notes, a
  // picker, another window — all count, and the buffer is clean after.
  const onTitleBlur = () => {
    if (isNew()) promote();
    else flushTitle(loadedId);
  };

  // Save and close. A still-unpromoted capture (its title never blurred,
  // nothing else set) is created on the way out; an untitled one is
  // dropped. Held for
  // the same reason as `promote`: the create and the target clearing
  // reach the owner as one update.
  const close = () => {
    withFlushHeld(() => {
      if (isNew()) createFromBuffers();
      else flush(loadedId);
      props.setNewItem?.(null);
      if (props.itemId() !== null) props.setItemId(null);
    });
    announceCreated();
  };

  // Side pane "done editing" (Enter in the title, Escape, ⌘Enter): the
  // pane is ambient, so commit and hand focus back to the list/board
  // rather than blank it. A capture promoted earlier by a title blur
  // takes this path too; its reveal fires here, after focus has moved.
  const releaseFromPane = () => {
    flush(loadedId);
    props.onReleaseFocus?.();
    announceCreated();
  };

  // Side pane capture: the pane is non-modal, so there's no overlay to
  // catch a click-away. Pointing anywhere else in the app (a row, the
  // nav, the board) commits the capture like Enter / Escape do, rather
  // than leaving a half-typed item stranded in the pane. Only while the
  // capture is unpromoted: once its title has blurred it is an ordinary
  // entered item, which the selection moving away closes. Portaled layers
  // (the lifecycle menu, the list picker) live outside the
  // app root, so opening or clicking inside them doesn't count as leaving.
  // A row-phase draft capture is the row's to settle: the row has the
  // caret, and its blur (which any outside click causes) commits through
  // the owner, so pointing at the row itself, or anywhere else, must not
  // commit from here too.
  let shellRef: HTMLElement | undefined;
  createEffect(
    () => panelMode() && isNew() && newItemTarget()?.draft !== "row",
    (armed) => {
      if (!armed) return;
      const root = document.getElementById("root");
      const onPointerDown = (e: PointerEvent) => {
        const target = e.target as Node | null;
        if (!target || !root?.contains(target)) return;
        if (shellRef?.contains(target)) return;
        // A field of the surface with the caret (the subtasks' add
        // field) commits what is typed in it as the caret leaves, which
        // can make the capture an item; the title is `close`'s.
        const active = document.activeElement;
        if (active instanceof HTMLElement && active !== titleRef && shellRef?.contains(active)) {
          active.blur();
        }
        if (loadedId === "new") close();
      };
      document.addEventListener("pointerdown", onPointerDown, true);
      return () =>
        document.removeEventListener("pointerdown", onPointerDown, true);
    },
  );

  // Title/notes keyboard nav, shared by the edit and new-item forms. The
  // editors are contenteditable, so "caret at start/end" is derived from
  // the collapsed selection offset rather than textarea selection props.
  const onTitleKeyDown = (e: KeyboardEvent) => {
    // Enter commits (the title is one line); Shift+Enter is left to the
    // browser, but the title never wraps to multiple lines in use. The
    // modal shell closes on commit. The side pane stays open on
    // the item and just returns focus to the list/board — the pane is
    // ambient, so "done editing" shouldn't blank it. An unpromoted
    // capture in the pane still commits via close() (there's no item to
    // stay on yet).
    if (
      e.key === "Enter" &&
      !e.shiftKey &&
      !e.metaKey &&
      !e.ctrlKey &&
      !e.altKey &&
      !e.isComposing
    ) {
      e.preventDefault();
      if (panelMode() && !isNew()) {
        releaseFromPane();
        return;
      }
      close();
      return;
    }
    // ArrowDown at the very end of the title drops into the notes field.
    if (
      e.key !== "ArrowDown" ||
      e.shiftKey ||
      e.altKey ||
      e.metaKey ||
      e.ctrlKey ||
      e.isComposing ||
      !titleRef ||
      !notesRef
    )
      return;
    const off = collapsedCaretOffset(titleRef);
    if (off === null || off !== (titleRef.textContent?.length ?? 0)) return;
    e.preventDefault();
    placeCaretAtStart(notesRef);
  };
  const onNotesKeyDown = (e: KeyboardEvent) => {
    // Plain Enter inserts a real newline character (kept as text so
    // textContent round-trips on save), instead of the default block split.
    if (
      e.key === "Enter" &&
      !e.shiftKey &&
      !e.metaKey &&
      !e.ctrlKey &&
      !e.altKey &&
      !e.isComposing
    ) {
      e.preventDefault();
      insertNewline(notesRef);
      return;
    }
    // ArrowUp at the very start of the notes jumps back up to the title.
    if (
      e.key !== "ArrowUp" ||
      e.shiftKey ||
      e.altKey ||
      e.metaKey ||
      e.ctrlKey ||
      e.isComposing ||
      !titleRef ||
      !notesRef
    )
      return;
    const off = collapsedCaretOffset(notesRef);
    if (off === null || off !== 0) return;
    e.preventDefault();
    placeCaretAtEnd(titleRef);
  };

  // iOS soft keyboards can deliver Return without a keydown the handler
  // above sees (or with key "Unidentified"); the editing intent still
  // arrives here as insertParagraph / insertLineBreak. Swap the default
  // block split for the same literal newline.
  const onNotesBeforeInput = (e: InputEvent) => {
    if (
      e.inputType !== "insertParagraph" &&
      e.inputType !== "insertLineBreak"
    )
      return;
    if (e.isComposing) return;
    if (insertNewline(notesRef)) e.preventDefault();
  };

  // Land the caret on open at the end of the title. rAF defers past the
  // load effect that linkifies the title value.
  const focusOnOpen = () => {
    requestAnimationFrame(() => {
      if (titleRef) placeCaretAtEnd(titleRef);
    });
  };

  // Cmd/Ctrl+Enter anywhere in the surface = save & close. The side
  // pane also takes Escape, which Kobalte handles for the dialog. In the side pane Escape on an existing item
  // steps out rather than closing: the edit is flushed and focus returns
  // to the list with the row still selected, so the pane keeps showing
  // it. A second Escape on the list clears the selection, and the
  // workspace closes the pane behind it. A capture in the pane still
  // closes (there's no item to stay on yet).
  const onShellKeyDown = (e: KeyboardEvent) => {
    if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
      e.preventDefault();
      // The pane can't close out from under a selected row (it would
      // just show it again), so commit-and-close means commit and hand
      // focus back, as Enter in the title does.
      if (panelMode() && !isNew()) {
        releaseFromPane();
        return;
      }
      close();
      return;
    }
    if (e.key === "Escape" && panelMode()) {
      // A menu the pane opened (lifecycle, "…", assignee, files) is
      // portaled to <body>, but Solid's delegated events walk it back to
      // this shell. That Escape is the menu's: Kobalte hears it on
      // `window`, after us, so stopping it here would leave the menu open
      // and step out of the pane instead.
      if (shellRef && !shellRef.contains(e.target as Node)) return;
      e.preventDefault();
      e.stopPropagation();
      if (panelMode() && !isNew()) {
        releaseFromPane();
        return;
      }
      close();
    }
  };

  // Side pane only: drop a text selection left behind in the title /
  // notes editors when focus leaves the pane (Enter / Escape hand focus
  // to the list, a row click pulls it to the listbox). Moving focus
  // doesn't touch the DOM Selection, and the pane's editors stay mounted
  // across the followed row changing, so the range would otherwise live
  // on: painted as an inactive highlight, and, worse, still the target
  // of clipboard events. Browsers dispatch paste / copy / cut to the
  // editing host holding the selection start whenever that start sits in
  // an editable region, whatever activeElement is, so a Ctrl+V meant for
  // the list would land in the notes. Portal-aware: a popover the pane
  // opened taking focus is not leaving the pane.
  const onShellFocusOut = (e: FocusEvent) => {
    if (!shellRef) return;
    if (portalContains(shellRef, e.relatedTarget as Node | null)) return;
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0) return;
    if (
      !shellRef.contains(sel.anchorNode) &&
      !shellRef.contains(sel.focusNode)
    )
      return;
    sel.removeAllRanges();
  };

  // Completion instant for the activity log: the reflection stamp
  // (last entry into Done), or the register's transition time for an
  // item done before the stamp existed.
  const doneAt = (it: ItemView) => it.doneAt ?? it.lifecycleAt;

  // One body serves capture and edit. The accessors below read the
  // capture buffers while the item doesn't exist yet and the store once
  // it does, so promoting a capture mid-edit swaps the data source under
  // the same elements: the caret, an open picker menu and the modal's
  // focus trap all carry on untouched.
  // "Checked" in the header = closed (done or cancelled); the cross
  // variant shows for cancelled. A capture can only be pre-set to Done.
  const vDone = () => {
    const it = item();
    if (it) return isClosed(it);
    return newItemTarget()?.done ?? false;
  };
  const vCancelled = () => {
    const it = item();
    return it ? isCancelled(it) : false;
  };
  const vBinned = () => {
    const it = item();
    return it ? isBinned(it) : false;
  };
  const vState = (): WorkflowState => {
    const it = item();
    if (it) return it.state;
    const nw = newItemTarget();
    return nw?.done ? "done" : (nw?.state ?? "backlog");
  };
  const vListId = () => item()?.listId ?? newItemTarget()?.listId ?? null;
  // An event (`spec/events-plan.md`): a dated item with the Event box
  // ticked. The header is a task's, with the lifecycle badge's open
  // ladder collapsed to one choice: Event / Done / Cancelled.
  const vEvent = () => {
    const it = item();
    if (it) return isEvent(it);
    return preWhen() !== null && preEvent();
  };
  const vPinned = () => (item() ? focused() : preFocus());
  // The item the "Notify when nearby" switch is for: an existing task
  // (not an event) whose place has coordinates.
  const alertItem = () => {
    const it = item();
    const p = it?.place;
    return it && p && p.lat != null && p.lon != null && !isEvent(it) ? it : undefined;
  };
  const vWhen = () => (item() ? (item()?.when ?? null) : preWhen());
  const vZone = () => (item() ? (item()?.whenZone ?? null) : preZone());
  // What the date and time fields show and edit: a time fixed to a zone
  // reads on that zone's clock (`spec/calendar-plan.md` "Fixed
  // instants"), where everything else in the app shows `vWhen`, the
  // device's.
  const fieldWhen = () => {
    const it = item();
    if (!it) return preWhen();
    return it.when ? zoneWall(it.when, it.whenZone) : null;
  };
  const vDuration = () => (item() ? (item()?.duration ?? null) : preDuration());
  const vPlace = () => item()?.place ?? null;
  // Closed / Binned: date fields render muted and the pin toggle hides
  // (neither can hold a Focus ref, spec/focus.md).
  const muted = () => vDone() || vBinned();

  // The assignee band (`spec/sharing-plan.md` §Assignment) is always
  // there on a shared workspace's item, as the date and place bands: a
  // muted "Assign" until it holds someone. A binned item only shows an
  // assignee it already has. The member menu's open state is the
  // surface's own, so a change of item can close it.
  const [assignOpen, setAssignOpen] = createSignal(false);
  const assignment = () => {
    const it = item();
    return it ? (props.assignmentOf?.(it) ?? null) : null;
  };
  const assigneeShown = () => {
    const a = assignment();
    return a !== null && (a.assignee !== null || !vBinned());
  };
  const setDoneFlag = (done: boolean) => {
    const it = item();
    if (it) props.app.setDone(it.id, done);
    else setNewItemDone(done);
  };
  const setState = (state: WorkflowState) => {
    const it = item();
    if (it) props.app.setLifecycle(it.id, state);
    else setNewItemState(state);
  };
  const onListChange = (opt: ListOption) => {
    const it = item();
    if (opt.foreign && opt.docId !== undefined) {
      if (it) moveItemAcross(it.id, opt.docId, opt.id);
      else setNewItemAcross(opt.docId, opt.id);
      return;
    }
    if (it) moveItemToList(opt.id, it.listId);
    else setNewItemList(opt.id);
  };
  // Where a capture goes (its list, lane, done, pin) re-targets it;
  // what is on it (date, place, notes, subtasks) makes it an item.
  const onPinToggle = () => {
    if (item()) return toggleFocus();
    const nw = newItemTarget();
    if (nw) props.setNewItem?.({ ...nw, focus: !nw.focus });
  };
  const onEventChange = (event: boolean) => {
    if (!item() && loadedId === "new" && event === preEvent()) return;
    const id = editId();
    if (id) props.app.setItemEvent(id, event);
  };
  const onWhenChange = (value: string | null) => {
    const it = item();
    if (it) {
      // A stored suggestion's time outlives a day picked here: the
      // write clears the register (the core's rule), so it is raised
      // again on the new day, in the same undo step.
      const carried = value && it.whenSuggested ? suggestionFor(it.whenSuggested, value) : null;
      props.app.withActionBatch(() => {
        // The fields edit the zone's clock, so the write names the zone.
        props.app.setItemWhen(it.id, value && fixedWhen(value, it.whenZone));
        if (carried) props.app.setItemWhenSuggested(it.id, carried);
      });
      return;
    }
    const nw = newItemTarget();
    if (loadedId === "new") {
      // A picker handing back the date the capture opened with is no
      // edit.
      if (!nw || value === preWhen()) return;
      // The date a capture opened with, cleared: it opens with none.
      if (value === null) {
        if (nw.when !== undefined) {
          props.setNewItem?.({
            ...nw,
            when: undefined,
            duration: undefined,
            zone: undefined,
            event: undefined,
          });
        }
        return;
      }
    }
    // A capture: the date makes it an item. The date its title
    // suggests goes on it as it is created and is cleared by this
    // write, so it is raised again beside the picked day, as above.
    const typed = loadedId === "new" && !nw?.done ? typedDate() : null;
    const zone = loadedId === "new" ? preZone() : null;
    const id = editId();
    if (!id) return;
    const carried = value && typed ? suggestionFor(typed.when, value) : null;
    props.app.withActionBatch(() => {
      props.app.setItemWhen(id, value && fixedWhen(value, zone));
      if (carried) props.app.setItemWhenSuggested(id, carried);
    });
  };
  // Fix the time to a zone, or make it floating again (null).
  const onZoneChange = (zone: string | null) => {
    if (!item() && loadedId === "new") {
      const w = preWhen();
      if (!w || !whenTime(w) || zone === preZone()) return;
    }
    const id = editId();
    if (id) props.app.setItemWhenZone(id, zone);
  };
  // The date suggestion (`whenSuggest.ts`) as this surface holds it. A
  // phrase in the title as it reads right now that has not been asked
  // about outranks the item's stored one: it is what the stored one is
  // about to become. A done item (or a log-a-completion capture) takes
  // no plan from its title. Beside a day with no time, only the time of
  // either is offered, on that day.
  const typedDate = () => (vDone() ? null : raisedDate(text(), askedKey(), dateOpts()));
  const suggestedWhen = createMemo<string | null>(() => {
    if (muted()) return null;
    const current = vWhen();
    if (current !== null && whenTime(current)) return null;
    const typed = typedDate();
    if (typed) return suggestionFor(typed.when, current);
    const stored = shownSuggestion(item()?.whenSuggested, current);
    // Stored, but its phrase has just been typed out of the title: gone
    // as soon as the title is saved, so not shown.
    if (stored && askedKey() !== null && !titleDate(text(), dateOpts())) return null;
    return stored;
  });
  // Yes: the suggestion is the date (setting it clears the stored one).
  const onSuggestionYes = () => {
    const w = suggestedWhen();
    if (!w) return;
    onWhenChange(w);
    markAsked(text());
  };
  // No: nothing is kept but the fact that this wording was asked.
  const onSuggestionNo = () => {
    const it = item();
    if (it?.whenSuggested) props.app.setItemWhenSuggested(it.id, null);
    markAsked(text());
  };
  const onDurationChange = (minutes: number | null) => {
    if (!item() && minutes === null) return;
    const id = editId();
    if (id) props.app.setItemDuration(id, minutes);
  };
  const onPlaceChange = (place: Place | null) => {
    if (!item() && place === null) return;
    const id = editId();
    if (id) props.app.setItemPlace(id, place);
  };

  // The surface body, shared by the three shells below.
  const body = () => (
    <>
      <header class="task-dialog-header">
        <div class="task-dialog-header-meta">
          {/* Checkbox + lifecycle badge share one hover group so they
              read as a single status control (see .task-dialog-status).
              For a capture, checked = logged as already-done: pre-set by
              the Done lane "+" and the Done view's "Log" button, and
              flippable back off to file the item as a normal open task. */}
          <div class="task-dialog-status">
            <CheckSlot>
              <input
                type="checkbox"
                class="task-check"
                checked={vDone()}
                data-cancelled={vCancelled() ? "" : undefined}
                aria-label={
                  vCancelled()
                    ? m().workspace.reopen
                    : vDone()
                      ? m().workspace.markNotDone
                      : m().workspace.markDone
                }
                onChange={(e) => setDoneFlag(e.currentTarget.checked)}
              />
            </CheckSlot>
            {/* Lifecycle badge beside the checkbox: the state the item is
                in (or a capture will be filed in), and a menu to change
                it. While binned it's a static "Binned" label instead (the
                bin mask overrides the workflow state; Restore is the way
                out). The created / completed timeline lives in the
                activity section under the notes. */}
            <Show
              when={!vBinned()}
              fallback={
                <span class="task-dialog-lifecycle-static">
                  {m().workspace.binnedStatus}
                </span>
              }
            >
              <LifecycleBadge
                value={vState}
                onChange={setState}
              />
            </Show>
          </div>
        </div>
        <div class="task-dialog-header-actions">
          {/* Pin-to-Focus toggle; hidden on Done / Binned items, which
              can't hold a Focus ref (spec/focus.md). */}
          <Show when={!muted()}>
            <PinToggle pinned={vPinned} onToggle={onPinToggle} />
          </Show>
          {/* Item menu (link, reveal, bin / restore / delete):
              only once the item exists. */}
          <Show when={item()}>
            {(it) => (
              <DropdownMenu>
                <DropdownMenu.Trigger
                  class="icon-button"
                  aria-label={m().common.menu}
                  innerHTML={dotsHorizontalSvg}
                />
                <DropdownMenu.Portal>
                  <DropdownMenu.Content class="dropdown-menu-content task-dialog-menu-content">
                    <DropdownMenu.Item
                      class="dropdown-menu-item"
                      disabled={!canCopyLink()}
                      onSelect={() => {
                        void navigator.clipboard.writeText(itemUrl(it().id));
                      }}
                    >
                      {m().common.copyLink}
                    </DropdownMenu.Item>
                    {/* Home-list jump, mirroring the Focus row's
                        "Show in <list>". Binned and closed items have no
                        list row to land on (the Bin / Done view holds
                        them); an Inbox item has nothing to see around
                        its row (a dated one has no row there at all);
                        and none when that list is already the view. */}
                    <Show
                      when={
                        props.onReveal &&
                        !isBinned(it()) &&
                        !isClosed(it()) &&
                        it().listId !== "inbox" &&
                        it().listId !== props.currentListId?.()
                      }
                    >
                      <DropdownMenu.Item
                        class="dropdown-menu-item"
                        onSelect={() => {
                          props.onReveal?.(it().id, "list");
                          props.setItemId(null);
                        }}
                      >
                        {m().focus.showInList(
                          listOptions().find((o) => o.id === it().listId)?.name ??
                            it().listId,
                        )}
                      </DropdownMenu.Item>
                    </Show>
                    {/* The calendar jump, as on the row menu: an
                        unbinned item with a date, from
                        anywhere but the calendar. The item stays open,
                        now over the calendar. */}
                    <Show
                      when={
                        props.onReveal &&
                        !props.inCalendar?.() &&
                        !isBinned(it()) &&
                        !!it().when
                      }
                    >
                      <DropdownMenu.Item
                        class="dropdown-menu-item"
                        onSelect={() => props.onReveal?.(it().id, "calendar")}
                      >
                        {m().focus.openInCalendar}
                      </DropdownMenu.Item>
                    </Show>
                    <Show when={!isBinned(it())}>
                      <DropdownMenu.Item
                        class="dropdown-menu-item"
                        onSelect={() => {
                          props.app.setBinnedMany([it().id], true);
                          props.setItemId(null);
                        }}
                      >
                        {m().workspace.moveToBin}
                      </DropdownMenu.Item>
                    </Show>
                    {/* Binned items: the bin's two exits live here rather
                        than as buttons in the body, mirroring the row
                        context menu. Both close the dialog — the item
                        either leaves the bin or stops existing. */}
                    <Show when={isBinned(it())}>
                      <DropdownMenu.Item
                        class="dropdown-menu-item"
                        onSelect={() => {
                          props.app.setBinnedMany([it().id], false);
                          props.setItemId(null);
                        }}
                      >
                        {m().common.restore}
                      </DropdownMenu.Item>
                      <DropdownMenu.Item
                        class="dropdown-menu-item"
                        onSelect={() => {
                          props.app.deleteBinnedMany([it().id]);
                          props.setItemId(null);
                        }}
                      >
                        {m().common.delete}
                      </DropdownMenu.Item>
                    </Show>
                  </DropdownMenu.Content>
                </DropdownMenu.Portal>
              </DropdownMenu>
            )}
          </Show>
          {/* Touch only (styles.css shows it under `pointer: coarse`):
              with no Escape key, and no overlay to tap once the sheet
              fills a small screen, the modal needs an exit of its own.
              The pane is left through the list, so it takes none. */}
          <Show when={!panelMode()}>
            <button
              type="button"
              class="icon-button task-dialog-close"
              aria-label={m().common.close}
              onClick={close}
              innerHTML={crossSvg}
            />
          </Show>
        </div>
      </header>
      <div class="task-dialog-body">
        <div class="task-dialog-content">
          <section class="task-dialog-section task-dialog-title-section">
            <div
              ref={(el) => {
                titleRef = el;
                // Set the literal attribute value (not Solid's folded
                // valueless `contenteditable`) so the workspace's
                // `[contenteditable="true"]` shortcut guard matches.
                el.setAttribute("contenteditable", "true");
                setLinkifiedText(el, textBuf);
              }}
              class="task-dialog-title"
              role="textbox"
              data-placeholder={
                !isNew()
                  ? m().workspace.untitled
                  : newItemTarget()?.done
                    ? m().workspace.logCompleted
                    : m().workspace.newItemPlaceholder
              }
              onInput={() => {
                const v = editorText(titleRef);
                setText(v);
                if (titleRef) refreshLinks(titleRef);
                // The row overlay mirrors an open item's edit live; a
                // capture has no row yet.
                if (!isNew()) props.onLiveText?.(v);
              }}
              onBlur={onTitleBlur}
              onKeyDown={onTitleKeyDown}
              onPaste={pasteAsPlainText}
              onClick={(e) => openLinkOnClick(e, titleRef)}
            />
          </section>

          {/* Where the item sits: the move-to-list picker (the pin
              toggle lives in the header). */}
          <section class="task-dialog-section">
            <div class="task-dialog-badges">
              <ListPicker
                options={listOptions}
                value={vListId}
                workspace={props.docLabel}
                onChange={onListChange}
              />
            </div>
          </section>

          {/* Date section: the planned date between the badges and the
              place, always present. */}
          <section class="task-dialog-section task-dialog-dates">
            {/* An unanswered date suggestion sits above the date field
                until it is answered; the field under it stays in use. */}
            <Show when={suggestedWhen()}>
              {(w) => (
                <WhenSuggestion when={w()} onYes={onSuggestionYes} onNo={onSuggestionNo} />
              )}
            </Show>
            <WhenField
              when={fieldWhen}
              duration={vDuration}
              muted={muted}
              onChange={onWhenChange}
              zone={vZone}
              onZoneChange={onZoneChange}
              onDurationChange={onDurationChange}
              event={vEvent}
              onEventChange={onEventChange}
              open={props.whenOpen}
              setOpen={props.setWhenOpen}
            />
          </section>

          {/* Place section under the dates, always present: a typed
              label, or a lookup (`PlaceField`). */}
          <section class="task-dialog-section task-dialog-place-section">
            <PlaceField
              place={vPlace}
              muted={muted}
              onChange={onPlaceChange}
              knownPlaces={() => props.knownPlaces(KNOWN_PLACES_LIMIT)}
            />
            {/* Whether to be alerted near the place: this account's
                choice for the task, shown by its iPhones alone. */}
            <Show when={alertItem()}>
              {(it) => (
                <Switch
                  class="done-switch task-dialog-event-toggle"
                  checked={props.placeAlert.isOn(it().id)}
                  disabled={vBinned()}
                  onChange={(on) => props.placeAlert.set(it().id, on)}
                >
                  <Switch.Input class="done-switch-input" />
                  <Switch.Control class="done-switch-control">
                    <Switch.Thumb class="done-switch-thumb" />
                  </Switch.Control>
                  <Switch.Label class="done-switch-label">
                    {m().place.alert}
                  </Switch.Label>
                </Switch>
              )}
            </Show>
          </section>

          {/* Whose it is, on a shared workspace, in a section of its own
              under the place: the assignee band, who the item is
              assigned to or a muted "Assign". */}
          <Show when={assigneeShown() && assignment()}>
            {(a) => (
              <section class="task-dialog-section task-dialog-assignee-section">
                <AssigneeField
                  assignment={a}
                  onChange={(who) => {
                    const it = item();
                    if (it) props.app.setItemAssignee(it.id, who);
                  }}
                  open={assignOpen}
                  setOpen={setAssignOpen}
                />
              </section>
            )}
          </Show>

          {/* Subtasks between the place (or the assignee) and the notes (`spec/subtasks.md`):
              the one place they show. A capture's first subtask makes
              it an item (`subItem`). */}
          <Show when={subKey()} keyed>
            {(key) => {
              // To this field's own item, made for an add if need be.
              const write = (f: (id: string) => void, create = false): void => {
                const id = subItem(key, create);
                if (id) f(id);
              };
              return (
                <section class="task-dialog-section task-dialog-subtasks">
                  <SubtasksField
                    subtasks={() => item()?.subtasks ?? []}
                    onAdd={(text, done) =>
                      write((id) => props.app.addSubtask(id, text, undefined, done), true)
                    }
                    onText={(sub, text) => write((id) => props.app.setSubtaskText(id, sub, text))}
                    onDone={(sub, done) => write((id) => props.app.setSubtaskDone(id, sub, done))}
                    onMove={(sub, index) => write((id) => props.app.moveSubtask(id, sub, index))}
                    onRemove={(sub) => write((id) => props.app.removeSubtask(id, sub))}
                  />
                </section>
              );
            }}
          </Show>

          {/* Attachments under the subtasks (`spec/attachments.md`). Only
              once the item exists, and only where there is something to
              show: a signed-out session cannot attach. */}
          <Show when={item()}>
            {(it) => (
              <Show when={props.files.enabled || (it().files?.length ?? 0) > 0}>
                <section class="task-dialog-section task-dialog-files">
                  <FilesField
                    files={() => it().files ?? []}
                    canAttach={props.files.enabled}
                    onAttach={(file) => props.files.attach(props.app, it().id, file)}
                    onRead={(fileId) => props.files.read(props.app, fileId)}
                    onRemove={(fileId) => props.app.removeFile(fileId)}
                  />
                </section>
              </Show>
            )}
          </Show>

          <section class="task-dialog-section">
            <div
              ref={(el) => {
                notesRef = el;
                el.setAttribute("contenteditable", "true");
                setLinkifiedText(el, notes());
                // Native listeners, not Solid's delegated ones (the
                // composition events aren't delegated). They go with the
                // element.
                el.addEventListener("input", onNotesInput);
                el.addEventListener("compositionstart", onNotesCompositionStart);
                el.addEventListener("compositionend", onNotesCompositionEnd);
                el.addEventListener("beforeinput", onNotesBeforeInput);
              }}
              class="task-dialog-notes"
              role="textbox"
              aria-multiline="true"
              data-placeholder={m().workspace.notes}
              onBlur={endNotesEdit}
              onKeyDown={onNotesKeyDown}
              onPaste={pasteAsPlainText}
              onClick={(e) => openLinkOnClick(e, notesRef)}
            />
          </section>

          {/* Activity log under the notes: the item's timeline as label
              and value rows, unheaded (the section's name is its
              aria-label), the label at the start of the row and the
              value at its end. Who created it (shared docs), when,
              and once closed,
              when it was completed or cancelled and how long that took.
              The completion stamp is the reflection `doneAt` (last entry
              into Done), falling back to the register's transition
              time; cancelling stamps nothing, so its instant is the
              register's own. Only once the item exists. */}
          <Show when={item()}>
            {(it) => (
              <section
                class="task-dialog-section task-dialog-activity"
                aria-label={m().workspace.activity}
              >
                <dl class="task-dialog-activity-log">
                  {/* Who added it, on shared docs: the top row. */}
                  <Show when={props.creatorOf?.(it())}>
                    {(c) => (
                      <div>
                        <dt>{m().workspace.activityCreatedBy}</dt>
                        <dd>
                          <span class="task-dialog-by">
                            {c().email ?? m().sharing.formerMember}
                          </span>
                          <Avatar
                            accountId={c().accountId}
                            email={c().email}
                            title={c().email ?? m().sharing.formerMember}
                          />
                        </dd>
                      </div>
                    )}
                  </Show>
                  <div title={formatDateTime(it().createdAt, locale())}>
                    <dt>{m().workspace.activityCreated}</dt>
                    <dd>{formatDialogStamp(it().createdAt, nowMs(), locale())}</dd>
                  </div>
                  <Show when={isDone(it())}>
                    <div title={formatDateTime(doneAt(it()), locale())}>
                      <dt>{m().workspace.activityCompleted}</dt>
                      <dd>{formatDialogStamp(doneAt(it()), nowMs(), locale())}</dd>
                    </div>
                    <div>
                      <dt>{m().workspace.activityElapsed}</dt>
                      <dd>{formatElapsed(doneAt(it()) - it().createdAt)}</dd>
                    </div>
                  </Show>
                  <Show when={isCancelled(it())}>
                    <div title={formatDateTime(it().lifecycleAt, locale())}>
                      <dt>{m().workspace.activityCancelled}</dt>
                      <dd>{formatDialogStamp(it().lifecycleAt, nowMs(), locale())}</dd>
                    </div>
                    <div>
                      <dt>{m().workspace.activityElapsed}</dt>
                      <dd>{formatElapsed(it().lifecycleAt - it().createdAt)}</dd>
                    </div>
                  </Show>
                  {/* In the Bin: when it went there, the last row. */}
                  <Show when={it().binnedAt}>
                    {(ts) => (
                      <div title={formatDateTime(ts(), locale())}>
                        <dt>{m().workspace.activityBinned}</dt>
                        <dd>{formatDialogStamp(ts(), nowMs(), locale())}</dd>
                      </div>
                    )}
                  </Show>
                </dl>
              </section>
            )}
          </Show>
        </div>
      </div>
    </>
  );

  // Two shells around one body. Narrow window: a modal Dialog (focus
  // trap, overlay, Escape from Kobalte) floating over the content. With
  // the side panel showing: an inline, non-modal pane portaled into the
  // panel's host element.

  // The pane: focus the editor whenever the target changes (the dialog
  // does this via onOpenAutoFocus, but it can't swap targets while open)
  // and hand focus back once nothing is open. A followed (not entered)
  // item skips the focus so keyboard nav stays on the list.
  createEffect(
    () => {
      if (!panelMode() || !open()) return null;
      // Re-run per target, not just per open: a row click while the pane
      // shows another item lands the caret in the new title. Also re-runs
      // when the same item is re-entered (`entered` notifies).
      const id = props.itemId();
      const nw = newItemTarget();
      const capture = isNew();
      return {
        id,
        capture,
        draft: nw?.draft,
        // Only read for an item: a capture doesn't follow the flag.
        entered: capture ? undefined : props.entered?.(),
      };
    },
    (s) => {
      if (!s) return;
      // A promotion is a target change in name only: the caret has just
      // left the title on purpose, or is the click's to place.
      if (promotedId !== null && s.id === promotedId) {
        promotedId = null;
        return;
      }
      // A list draft's capture mirrors a row that has the caret (row
      // phase), or was entered by the user's own click (pane phase):
      // neither wants the caret moved to the title.
      if (s.capture && s.draft) return;
      // A capture has no row to follow: it is always entered, whatever the
      // owner's entered flag (keyed on an open item id, which a new item
      // doesn't have yet) says.
      if (!s.capture && s.entered === false) return;
      // A click into the pane entered it with focus already where the
      // user put it; don't yank the caret to the title. Portal-aware: a
      // popover or menu the pane opened is portaled to <body>, and its
      // content taking focus is what entered the pane (the focusin reaches
      // the shell through Solid's delegation, which follows portals).
      if (shellRef && portalContains(shellRef, document.activeElement)) return;
      // Opened straight onto a date popover: focus is the popover's.
      // Untracked, so closing it doesn't pull the caret to the title.
      if (untrack(props.whenOpen)) return;
      focusOnOpen();
    },
  );
  createEffect(
    () => panelMode() && open(),
    (shown) => {
      if (shown) return () => props.onClosed?.();
    },
  );

  return (
    <Show
      when={panelHost()}
      fallback={
        <Dialog
          open={open()}
          onOpenChange={(o) => {
            if (!o) close();
          }}
          modal
        >
          <Dialog.Portal>
            <Dialog.Overlay class="dialog-overlay" />
            <div class="dialog-positioner">
              <Dialog.Content
                class="task-dialog task-modal"
                onKeyDown={onShellKeyDown}
                onCloseAutoFocus={(e) => {
                  // Kobalte would restore focus to whatever opened the dialog
                  // (a row's open icon, the note badge, …). Take over and send
                  // focus to the list so keyboard nav resumes there.
                  e.preventDefault();
                  props.onClosed?.();
                }}
                onOpenAutoFocus={(e) => {
                  // Kobalte would focus the first tabbable (the close button);
                  // take over and land the caret, unless the surface opened
                  // straight onto a date popover, which takes focus itself
                  // (a caret landing in the title after it would read as an
                  // outside interaction and dismiss it).
                  e.preventDefault();
                  if (!props.whenOpen()) focusOnOpen();
                }}
              >
                {body()}
              </Dialog.Content>
            </div>
          </Dialog.Portal>
        </Dialog>
      }
    >
      {(host) => (
        <Show when={open()}>
          <Portal mount={host()}>
            <section
              ref={shellRef}
              class="task-dialog task-panel"
              role="region"
              aria-label={m().common.close}
              data-shortcuts-inert=""
              onKeyDown={onShellKeyDown}
              onFocusIn={() => {
                if (props.entered?.() === false) props.onFocused?.();
              }}
              onFocusOut={onShellFocusOut}
            >
              {body()}
            </section>
          </Portal>
        </Show>
      )}
    </Show>
  );
}

/** Lifecycle status badge beside the list picker: shows the item's current
 *  workflow state and opens a menu of all six to move it in one commit.
 *  Backed by `setLifecycle` for open items and by the new-item target
 *  buffer in capture mode. */
// `Node.contains` that follows Solid portals back to their host: the same
// walk Solid's delegated events take (`_$host` on a portal's container),
// so content a surface portaled to <body> counts as inside that surface.
function portalContains(root: Node, node: Node | null): boolean {
  for (let n = node; n; n = (n as { _$host?: Node })._$host ?? n.parentNode) {
    if (n === root) return true;
  }
  return false;
}

function LifecycleBadge(props: {
  value: () => WorkflowState;
  onChange: (state: WorkflowState) => void;
}) {
  const { m } = useAppI18n();
  return (
    <DropdownMenu>
      <DropdownMenu.Trigger
        class="task-dialog-lifecycle"
        tabindex={0}
        aria-label={m().workspace.changeStatus}
        title={m().workspace.changeStatus}
      >
        <span class="task-dialog-lifecycle-value">
          {laneLabel(m(), props.value())}
        </span>
      </DropdownMenu.Trigger>
      <DropdownMenu.Portal>
        <DropdownMenu.Content class="dropdown-menu-content task-dialog-lifecycle-menu">
          <DropdownMenu.RadioGroup
            value={props.value()}
            onChange={(v) => props.onChange(v as WorkflowState)}
          >
            <For each={WORKFLOW_STATES}>
              {(state) => (
                <DropdownMenu.RadioItem
                  value={state}
                  class="dropdown-menu-item task-dialog-lifecycle-item"
                  // Radio items keep the menu open by default (built for
                  // toggling); picking a state is a one-shot move, so close.
                  closeOnSelect
                >
                  <span>{laneLabel(m(), state)}</span>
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

/** Pin-to-Focus toggle shown beside the list picker: outline pin when
 *  unpinned, filled when pinned. Backed by live Focus state for open items
 *  and by the capture's own pin (`NewItemTarget.focus`) in new-item capture mode. */
function PinToggle(props: {
  pinned: () => boolean;
  onToggle: () => void;
}) {
  const { m } = useAppI18n();
  const label = () => (props.pinned() ? m().focus.remove : m().focus.add);
  return (
    <button
      type="button"
      class="icon-button task-dialog-pin-toggle"
      tabindex={0}
      aria-pressed={props.pinned() ? "true" : "false"}
      aria-label={label()}
      title={label()}
      onClick={props.onToggle}
      innerHTML={starFilledSvg}
    />
  );
}
