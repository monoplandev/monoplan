import { createEffect, createMemo, onFlush, Show } from "solid-js";
import { ContextMenu } from "@kobalte/core/context-menu";
import plusSvg from "./icons/plus.svg?raw";
import starFilledSvg from "./icons/star-filled.svg?raw";
import usersSvg from "./icons/users.svg?raw";
import { DndSelection } from "./dnd/solid";
import {
  ItemContextMenu,
  canPinToFocusIn,
  type RevealTarget,
} from "./ItemContextMenu.tsx";
import { subtaskCount } from "./SubtasksField.tsx";
import { fileCount } from "./fileFormat.ts";
import link2Svg from "./icons/link-2.svg?raw";
import { Avatar } from "./Avatar.tsx";
import { PlaceBadge } from "./PlaceBadge.tsx";
import { WhenBadge } from "./WhenBadge.tsx";
import {
  formatDateTime,
  formatDoneStamp,
  formatRelative,
  nowMs,
} from "./format.tsx";
import { laneLabel, useAppI18n } from "./i18n.tsx";
import { pasteAsPlainText } from "./plainTextPaste.ts";
import { clearLinks, openLinkOnClick, refreshLinks, setLinkifiedText } from "./linkify.ts";
import { applySuggestionChange, titleDate } from "./whenSuggest.ts";
import type { ViewKey } from "./prefs.ts";
import {
  isBinned,
  isCancelled,
  isClosed,
  fromEffect,
  isOpen,
  type ItemActions,
  type ItemView,
} from "./sync/store.ts";

import { DRAFT_ID_PREFIX, isDraftId } from "./draftId.ts";
export { DRAFT_ID_PREFIX, isDraftId };

/** Whether the caret sits on the first visual line of `el`, so ArrowUp
 *  has no line above to move to. A collapsed caret with no client rect
 *  (empty editable) counts as the first line. */
function caretOnFirstLine(el: HTMLElement): boolean {
  const sel = window.getSelection();
  if (!sel || sel.rangeCount === 0) return true;
  const rect = sel.getRangeAt(0).getClientRects()[0];
  if (!rect) return true;
  const top = el.getBoundingClientRect().top;
  const lineHeight = parseFloat(getComputedStyle(el).lineHeight) || rect.height;
  return rect.top - top < lineHeight / 2;
}

// Surface the most recent state-changing timestamp. Binned wins over
// closed because it's the later transition: a done-then-binned item shows
// when it was binned in the Bin view; a plain done or cancelled item shows
// the register's closing transition time in the Done view. Open rows show
// none.
function lifecycleTimestamp(it: ItemView): number | undefined {
  return it.binnedAt ?? (isClosed(it) ? it.lifecycleAt : undefined);
}

/** Swell the checkbox while the pointer holds it down; it settles back
 *  on release, wherever the pointer goes up (`input.task-check[data-pressed]`). */
export function pressCheck(el: HTMLElement): void {
  el.dataset.pressed = "";
  const release = (): void => {
    delete el.dataset.pressed;
    window.removeEventListener("pointerup", release);
    window.removeEventListener("pointercancel", release);
  };
  window.addEventListener("pointerup", release);
  window.addEventListener("pointercancel", release);
}

export function Row(props: {
  item: () => ItemView;
  expanded: () => boolean;
  /** The item's doc, or the cross-doc layer's routed actions in a view
   *  that mixes docs (`sync/docs.ts`). */
  app: ItemActions;
  selection: DndSelection;
  viewKind: ViewKey["kind"];
  duplicateBlock: (sourceIds: readonly string[]) => void;
  copyBlock: (sourceIds: readonly string[]) => void;
  /** Called by a draft row from its collapse effect with the trimmed
   *  edit text and the notes textarea contents. Empty text means drop
   *  the draft; non-empty means the workspace should commit it as a
   *  real item. `chain` is true when the collapse was driven by Enter —
   *  the workspace re-opens a fresh draft so capture continues until
   *  Escape / blur / empty-Enter. `blur` is true when focus leaving the
   *  row drove the collapse (a pointer landing elsewhere): a dropped draft
   *  then clears the selection rather than re-anchoring it on the row
   *  above, which the landing click would only overwrite (a flash of the
   *  row above between mousedown and click). Returns true when focus is
   *  spoken for: a fresh draft is about to take it, or the draft was
   *  handed over to the side pane's capture surface, which the user is
   *  pointing into. */
  onDraftSettle?: (text: string, chain: boolean, blur: boolean) => boolean;
  /** Called by a draft row on every edit with its current text, so the
   *  side pane's capture surface can mirror the title as it is typed. */
  onDraftInput?: (text: string) => void;
  /** When true, Enter on an empty draft is a no-op (the draft stays open
   *  and focused) instead of ending the chain — for an otherwise empty
   *  list, where there is no row to land on and the draft is all there
   *  is. */
  holdEmptyDraft?: () => boolean;
  /** Open this item in the detail dialog. `focus` picks which field the
   *  dialog lands the caret in — the note badge opens straight to notes. */
  onOpen?: (id: string) => void;
  /** When true (a touch device), a plain tap on the row opens the dialog
   *  instead of only selecting — inline editing is unpleasant on touch. */
  openOnTap?: () => boolean;
  /** Board cards pin the badges to a footer at the bottom of the card;
   *  list rows show them inline after the title instead. */
  badgesInFooter?: boolean;
  /** Done / Bin / Focus / Assigned views and the combined Inbox: when
   *  true, badge the row with what `listLabel` resolves (its origin list;
   *  in the Inbox its shared workspace). An empty label shows no badge. */
  showList?: () => boolean;
  /** Resolves a list id (in the item's doc) to its display label (see
   *  Workspace `listLabel`). */
  listLabel?: (listId: string, docId?: string, dated?: boolean) => string;
  /** The item's assignee as a person, or null to show none (Home,
   *  unassigned). An open row or card then carries their avatar
   *  (`spec/sharing-plan.md` §Assignment). */
  assigneeOf?: (item: ItemView) => { accountId: string; email: string | null } | null;
  /** Whether a doc id is a shared workspace (anything but Home). The
   *  origin-list badge then leads with the people glyph, the same mark
   *  the nav and agenda use for a shared workspace. */
  isSharedDoc?: (docId: string) => boolean;
  /** Flat list view: when true, badge each open row with its lifecycle
   *  state (client-local per-list display option). The board shows state
   *  as the lane itself, so cards never take it. */
  showState?: () => boolean;
  /** Jump to the item's other appearance and select it there: from the
   *  Focus lens to its home list, or from a list / board to the Focus
   *  lens. Only offered for items that appear in both (`spec/focus.md`). */
  onReveal?: (id: string, where: RevealTarget) => void;
  /** Open the workspace's move palette on the target set (the selection
   *  when this row is part of it, else this row alone) — the menu twin of
   *  the `m` shortcut. */
  onMoveToList?: (ids: readonly string[]) => void;
}) {
  const { m, locale } = useAppI18n();
  // Origin badge text for the flat cross-list views (Focus, Assigned,
  // Done, Bin and the combined Inbox; the caller's `showList` says
  // which). Null otherwise, or when no label resolves.
  const originList = createMemo(() =>
    props.showList?.()
      ? (props.listLabel?.(props.item().listId, props.item().docId, !!props.item().when) ||
        null)
      : null,
  );
  // Lifecycle-state badge text for the flat list view, when the list's
  // "show state" option is on. Open items only: done rows already read
  // as done (strike-through + timestamp) and a lingering done row would
  // otherwise flash a "Done" pill for its last three seconds.
  const stateBadge = createMemo(() => {
    return props.viewKind === "list" &&
      !props.badgesInFooter &&
      props.showState?.() &&
      isOpen(props.item())
      ? laneLabel(m(), props.item().state)
      : null;
  });
  // Lifecycle stamp shown on the row. Only the Done and Bin views carry
  // one: a just-ticked row lingering in a list / Focus / board lane is
  // about to leave, and stamping it would only flash "just now".
  const rowStamp = () =>
    props.viewKind === "done" || props.viewKind === "bin"
      ? lifecycleTimestamp(props.item())
      : undefined;
  // The global Done view leads with the stamp, sat right of the checkbox
  // and without the check glyph (the ticked box already says done). Bin
  // rows and board Done cards keep it trailing with the other badges.
  const leadingStamp = () => props.viewKind === "done" && !props.badgesInFooter;
  // Hover text on the stamp: the full local date-time, prefixed on Bin
  // rows so it names the transition ("Binned …").
  const stampTitle = (ts: number): string => {
    const when = formatDateTime(ts, locale());
    return props.viewKind === "bin" ? m().workspace.binnedAt(when) : when;
  };
  // Whether this row currently has a visible Focus ref. The Focus entry
  // list is small (bounded), so the membership scan is cheap and only
  // re-runs when the Focus lens actually changes. See spec/focus.md.
  const focused = createMemo(() => props.app.isFocused(props.item().id));
  // The focus star shows where the context menu offers the toggle
  // (`ItemContextMenu.tsx`): open rows in a list / board lane.
  const canPinToFocus = (): boolean =>
    canPinToFocusIn(props.viewKind, props.item());

  // Any inline (non-footer) badge visible on this list row? Mirrors the
  // individual `<Show>` guards below so the `.row-badges` container only
  // renders when it has children — an empty flex box would still eat a
  // slot of the row's gap.
  // The assignee disc: open items only (a closed row keeps to its
  // stamp), and not while the row is being edited in place.
  // Not in the Assigned lens: every row there is one's own.
  const assignee = () =>
    isOpen(props.item()) && !props.expanded() && props.viewKind !== "assigned"
      ? (props.assigneeOf?.(props.item()) ?? null)
      : null;
  // The subtask count (`spec/subtasks.md`): all a row shows of an
  // item's subtasks. Open items only, as the dates.
  const subtasks = () => (isOpen(props.item()) ? subtaskCount(props.item().subtasks) : null);
  // The attachment mark (`spec/attachments.md`), under the same rule:
  // the attach glyph alone, the count in its tooltip.
  const files = () => (isOpen(props.item()) ? fileCount(props.item().files) : null);
  const filesBadge = (n: number) => (
    <span class="badge" title={m().workspace.filesCount(n)}>
      <span class="badge-icon" innerHTML={link2Svg} />
    </span>
  );
  const assigneeTitle = (a: { email: string | null }): string =>
    m().workspace.assignedTo(a.email ?? m().sharing.formerMember);
  const showInlineBadges = () =>
    Boolean(originList()) ||
    Boolean(stateBadge()) ||
    (!props.badgesInFooter &&
      ((!leadingStamp() && Boolean(rowStamp())) ||
        Boolean(assignee()) ||
        (!props.expanded() &&
          ((canPinToFocus() && focused()) ||
            (isOpen(props.item()) &&
              (Boolean(props.item().when) ||
                Boolean(props.item().place) ||
                Boolean(subtasks()) ||
                Boolean(files())))))));
  let textRef!: HTMLSpanElement;
  // Set by the Enter keydown handler before it dispatches the synthetic
  // Escape that drives collapse. The collapse effect reads (and resets)
  // it so the workspace can tell Enter-commit from Escape/blur and chain
  // a fresh draft only on Enter.
  let chainOnSettle = false;
  // Set around the blur handler's synthetic Escape so the collapse effect
  // can tell a pointer-driven settle from Escape / Enter.
  let blurSettle = false;
  // One effect for expand, collapse (settle) and the model mirror, so the
  // collapse reads the user's edit out of the DOM before the mirror
  // writes the model text over it. They used to be two effects relying on
  // running in creation order on the same tick; Solid's prod build does
  // not keep that order, so the mirror ran first and a draft settled as
  // empty (dropped, nothing saved) — prod only.
  // The compute gathers what the callback reads off the item, so the
  // callback reads no store; a run where `expanded` did not flip (an item
  // field changed) falls through both branches to the mirror. Not
  // deferred: a draft row mounts already expanded (Space / N, the
  // trailer), and the first run (no `prev`) is what focuses its title.
  type RowFields = {
    now: boolean;
    id: string;
    text: string;
    when: ItemView["when"];
    whenSuggested: ItemView["whenSuggested"];
    closed: boolean;
    locale: ReturnType<typeof locale>;
  };
  const expandOrSettle = (cur: RowFields, prev: RowFields | undefined): void => {
    const now = cur.now;
    if (!prev?.now && now) {
      // Inline expansion is now only reached by a new draft (existing
      // items open the dialog instead), so the caret always lands at
      // the end of the text — typing appends rather than overwriting
      // a select-all.
      // Mark the URLs so they become links while the row is
      // editable; the mirror effect unmarks them on collapse.
      setLinkifiedText(textRef, cur.text);
      queueMicrotask(() => {
        // No focus-time reveal: the dnd controller scrolls the row
        // into view on expansion (see `applyExpanded`), and Safari's
        // own reveal would land on the caret's line box instead.
        textRef.focus({ preventScroll: true });
        // Only move the caret when there is text to put it after.
        // Focus already lands it at the start, which is the end of
        // an empty draft, and Safari reveals a programmatic range
        // change with an instant jump that races the controller's
        // scroll.
        if (textRef.textContent) {
          const sel = window.getSelection();
          const range = document.createRange();
          range.selectNodeContents(textRef);
          range.collapse(false);
          sel?.removeAllRanges();
          sel?.addRange(range);
        }
      });
      return;
    }
    if (prev?.now && !now) {
      const chain = chainOnSettle;
      chainOnSettle = false;
      const next = (textRef.textContent ?? "").trim();
      // Draft path: the row is a transient pseudo-item that has no
      // replica-side record yet. Hand the trimmed text back to the
      // workspace, which decides commit (addItemAt) vs drop. Skip the
      // editItemText path — there's no item to edit.
      if (isDraftId(cur.id)) {
        // A flag the blur path raised stays up until this has run.
        const blur = blurSettle;
        blurSettle = false;
        // The workspace commits from here: mutations from an effect
        // callback go through `fromEffect`.
        const chained =
          fromEffect(() => props.onDraftSettle?.(next, chain, blur)) ?? false;
        // When chaining, the workspace will open a fresh draft and
        // its expand effect will steal focus to the new row's
        // contentEditable; bouncing focus to the listbox here would
        // race that (and a handoff to the pane is the user's click
        // landing focus there). Skip the listbox refocus only when
        // focus is spoken for — an empty Enter ends the chain, and
        // must land the keyboard back on the list like Escape does.
        if (!chained) {
          const listbox = textRef.closest<HTMLElement>('[role="listbox"]');
          listbox?.focus();
        }
        return;
      }
      blurSettle = false;
      const current = cur.text;
      if (!next) {
        textRef.textContent = current;
      } else if (next !== current) {
        fromEffect(() => props.app.editItemText(cur.id, next));
      }
      // A date phrase the edit brought in becomes a suggestion on
      // the item; one it took out drops the suggestion it raised.
      // `cur` was read before the edit above, as the item was then.
      if (next && next !== current) {
        const opts = { now: nowMs(), locale: cur.locale };
        fromEffect(() =>
          applySuggestionChange(
            props.app,
            cur.id,
            { when: cur.when, whenSuggested: cur.whenSuggested, closed: cur.closed },
            next,
            titleDate(current, opts)?.key ?? null,
            opts,
          ),
        );
      }
      // Focus is still on the now-non-editable span; bounce it back
      // to the dnd listbox so arrow-key nav works without a click.
      const listbox = textRef.closest<HTMLElement>('[role="listbox"]');
      listbox?.focus();
    }
  };
  createEffect(
    (): RowFields => {
      const it = props.item();
      return {
        now: props.expanded(),
        id: it.id,
        text: it.text,
        when: it.when,
        whenSuggested: it.whenSuggested,
        closed: isClosed(it),
        locale: locale(),
      };
    },
    (cur, prev) => {
      expandOrSettle(cur, prev);
      // Mirror the model into the DOM while not expanded: on mount, on
      // collapse (after the settle above has read the edit) and when the
      // text changes. While expanded we leave the DOM alone so live edits
      // aren't clobbered by peer text changes. URLs unmarked — the expand
      // path marks them, so they're only links while editing.
      if (!cur.now && (!prev || prev.now || prev.text !== cur.text)) {
        clearLinks(textRef);
        textRef.textContent = cur.text;
      }
    },
  );

  // Native (non-delegated) listeners on the title span, attached from its
  // ref; they go with the element.
  const attachTextListeners = (el: HTMLSpanElement): void => {
    el.addEventListener("paste", (e: ClipboardEvent) => {
      if (!props.expanded()) return;
      // Strip formatting: paste plain text only, so rich HTML
      // never enters the editor (it'd render styled until the
      // row collapses and we save `textContent`).
      pasteAsPlainText(e);
    });
    el.addEventListener("input", () => {
      // Browsers (Chrome, Firefox) leave a stray <br> behind when
      // the user deletes the last character of a contenteditable,
      // which defeats the `:empty::before` placeholder. Strip it
      // when the visible text is empty so the placeholder returns.
      if (textRef.textContent === "" && textRef.firstChild) {
        textRef.replaceChildren();
      }
      if (props.expanded()) refreshLinks(textRef);
      if (isDraftId(props.item().id)) {
        props.onDraftInput?.(textRef.textContent ?? "");
      }
    });
    el.addEventListener("blur", (e: FocusEvent) => {
      // iOS Safari's form-assistant bar (the prev/next/Done strip
      // above the keyboard) blurs the contenteditable on Done
      // without firing a keydown — the row would otherwise stay
      // expanded with the keyboard gone. Treat focus leaving the
      // row entirely as a commit, mirroring the Enter path. Skip
      // when focus is moving to another element inside the same
      // row (e.g. tapping into the notes textarea) so the user can
      // still hop fields without collapsing.
      if (!props.expanded()) return;
      const next = e.relatedTarget as Node | null;
      const row = (e.currentTarget as HTMLElement).closest(".row");
      if (next && row?.contains(next)) return;
      // The Escape collapses the row through the dnd. Flagged as a
      // blur settle: the collapse effect runs in the flush right
      // after this dispatch (the dnd pushes the expanded key into
      // the workspace's signal) and lowers the flag; if nothing
      // collapses, the flush lowers it anyway. A dropped draft
      // then leaves the selection empty instead of re-anchored on
      // the row above.
      // The dnd bails on mousedown while expanded, so selection
      // otherwise only updates on the click that follows — a
      // re-anchor would show as a flash of the row above until
      // then. (A second Escape to clear it used to do this, but
      // the settled draft row is already out of the DOM by then,
      // so it never reached the listbox.) The Enter path doesn't
      // come through here: there's no follow-up click.
      const target = e.currentTarget as HTMLElement;
      blurSettle = true;
      try {
        target.dispatchEvent(
          new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
        );
      } finally {
        onFlush(() => {
          blurSettle = false;
        });
      }
    });
    el.addEventListener("keydown", (e: KeyboardEvent) => {
      // Native (non-delegated) so the bubble order is span → dnd
      // listbox; Solid's delegated `onKeyDown` fires at document
      // level *after* the listbox sees the event, so a delegated
      // stopPropagation here would be too late (Cmd+A would still
      // hit the dnd's select-all).
      if (!props.expanded()) return;
      if (e.key === "Enter" && !e.shiftKey) {
        if (
          isDraftId(props.item().id) &&
          (textRef.textContent ?? "").trim() === "" &&
          props.holdEmptyDraft?.()
        ) {
          // Nothing to commit and nowhere to go: stay put.
          e.preventDefault();
          e.stopPropagation();
          return;
        }
        // Suppress the newline; bounce off the dnd's Escape
        // handler (bound on its listbox) to drive collapse, which
        // triggers the save effect above. Stop propagation so the
        // workspace's document-level Enter handler doesn't see the
        // original event after the Escape dispatch has collapsed the
        // row — once contentEditable is off on this span the
        // editable-surface guard there would no longer match and
        // it would re-expand the row.
        e.preventDefault();
        e.stopPropagation();
        // Mark this as the Enter-commit path so the collapse
        // effect tells the workspace to chain another draft.
        // Escape and blur reach the same collapse without setting
        // this flag, so they end the chain.
        chainOnSettle = true;
        (e.currentTarget as HTMLElement).dispatchEvent(
          new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
        );
        return;
      }
      if (
        e.key === "ArrowUp" &&
        !e.shiftKey &&
        !e.metaKey &&
        !e.ctrlKey &&
        !e.altKey &&
        isDraftId(props.item().id) &&
        caretOnFirstLine(textRef)
      ) {
        // Arrowing up out of a draft leaves it the way Escape
        // does: text kept as a new item, nothing dropped. The
        // settle path then selects the row above (or the item
        // just made), so the keyboard carries on from there.
        e.preventDefault();
        e.stopPropagation();
        (e.currentTarget as HTMLElement).dispatchEvent(
          new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
        );
        return;
      }
      // Don't let the dnd intercept keys the contenteditable owns.
      if (e.key !== "Escape") e.stopPropagation();
    });
  };

  return (
    <ItemContextMenu
      item={props.item}
      app={props.app}
      selection={props.selection}
      viewKind={props.viewKind}
      duplicateBlock={props.duplicateBlock}
      copyBlock={props.copyBlock}
      onOpen={props.onOpen}
      onReveal={props.onReveal}
      onMoveToList={props.onMoveToList}
      listLabel={props.listLabel}
    >
      <ContextMenu.Trigger
        class={props.badgesInFooter ? "row row-card" : "row"}
        data-done={isClosed(props.item()) ? "" : undefined}
        data-cancelled={isCancelled(props.item()) ? "" : undefined}
        data-binned={isBinned(props.item()) ? "" : undefined}
        data-expanded={props.expanded() ? "" : undefined}
        // Native listeners, through a ref: the row element is the
        // trigger's own, and they go with it.
        ref={(el: HTMLElement) => {
          el.addEventListener("dblclick", (e) => {
            // Double-click opens the detail dialog. Listen at the row level
            // (not the text span) so double-clicks in the row's padding count
            // too. Native (non-delegated) + stopPropagation so it runs in the
            // bubble phase and suppresses the dnd listbox's own dblclick
            // (which would otherwise start an inline expansion). Drafts and
            // any already-expanded row keep their inline editor.
            if (props.expanded() || isDraftId(props.item().id)) return;
            e.preventDefault();
            e.stopPropagation();
            props.onOpen?.(props.item().id);
          });
          el.addEventListener("click", (e) => {
            // Touch: a plain tap opens the detail dialog. Selection still
            // happens via the dnd's own touch handling; we just add the
            // open. Skip drafts, expanded rows, and taps that land on their
            // own controls (checkbox, links, the open/note buttons).
            if (!props.openOnTap?.()) return;
            if (props.expanded() || isDraftId(props.item().id)) return;
            const t = e.target as HTMLElement | null;
            if (t?.closest("input, a, button")) return;
            props.onOpen?.(props.item().id);
          });
        }}
      >
        {/* A draft being typed shows the box it will have as an item,
            inert until it commits (the agenda's draft row does the
            same); the trailer's plus is for a draft not being edited. */}
        <Show
          when={!isDraftId(props.item().id)}
          fallback={
            <Show
              when={props.expanded()}
              fallback={<span class="row-new-check" aria-hidden="true" innerHTML={plusSvg} />}
            >
              <input type="checkbox" class="task-check" disabled tabindex={-1} aria-hidden="true" />
            </Show>
          }
        >
          <input
            type="checkbox"
            class="task-check"
            tabindex={-1}
            checked={isClosed(props.item())}
            data-cancelled={isCancelled(props.item()) ? "" : undefined}
            onPointerDown={(e) => pressCheck(e.currentTarget)}
            onMouseDown={(e) => {
              // Clicking still focuses the checkbox despite tabIndex=-1, and
              // the lingering focus makes a later Space press re-toggle it.
              // Preventing mousedown's default suppresses the focus move while
              // the click (and toggle) still fire.
              e.preventDefault();
            }}
            onChange={(e) => {
              const id = props.item().id;
              // Un-checking a lingering row in Focus re-pins it (closing
              // dropped its ref); elsewhere it's a plain lifecycle flip. A
              // cancelled row un-checks the same way (closed → Backlog).
              if (!e.currentTarget.checked && props.viewKind === "focus") {
                props.app.undoneIntoFocus([id]);
              } else {
                props.app.setDone(id, e.currentTarget.checked);
              }
            }}
          />
        </Show>
        <Show when={leadingStamp() && rowStamp()}>
          {(ts) => (
            <span class="row-timestamp row-timestamp-lead" title={stampTitle(ts())}>
              {formatDoneStamp(ts(), nowMs(), locale())}
            </span>
          )}
        </Show>
        <div class="row-body">
          <span
            ref={(el) => {
              textRef = el;
              attachTextListeners(el);
            }}
            class="row-text"
            // "true" / "false", not presence: guards elsewhere match
            // `[contenteditable="true"]`.
            contenteditable={props.expanded() ? "true" : "false"}
            data-placeholder={m().workspace.newItemPlaceholder}
            // An item with no title reads "Untitled", painted by CSS off
            // this attribute while the span is empty: the DOM text stays
            // the model's, which the settle above reads back.
            data-untitled={
              !props.expanded() && !isDraftId(props.item().id) && props.item().text === ""
                ? m().workspace.untitled
                : undefined
            }
            onClick={(e) => {
              if (!props.expanded()) return;
              // ⌘ / ⌥ clicks on links open them (a new tab, or an in-app
              // jump for the app's own item / list links); plain clicks
              // place the caret. See `openLinkOnClick`.
              openLinkOnClick(e, textRef);
              e.stopPropagation();
            }}
            onPointerDown={(e) => {
              if (props.expanded()) e.stopPropagation();
            }}
          />
        </div>
        {/* Board cards gather every badge on a full-width bottom line —
            a direct child of the card so the badges start at the card's
            left padding edge (under the checkbox), not the title. List
            rows show them inline after the title instead. Once an item
            leaves Open its date stops mattering — done/binned cards
            show only their lifecycle timestamp. Place is deliberately
            omitted from cards; it stays on list rows and in the dialog. */}
        <Show
          when={
            props.badgesInFooter &&
            !props.expanded() &&
            ((isOpen(props.item()) && props.item().when) ||
              (canPinToFocus() && focused()) ||
              subtasks() ||
              files() ||
              assignee() ||
              rowStamp())
          }
        >
          <div class="row-footer">
            <Show when={canPinToFocus() && focused()}>
              <span
                class="badge row-focus-badge"
                title={m().focus.badge}
                aria-label={m().focus.badge}
                innerHTML={starFilledSvg}
              />
            </Show>
            <Show when={isOpen(props.item()) && props.item().when}>
              {(w) => <WhenBadge when={w()} />}
            </Show>
            <Show when={subtasks()}>
              {(c) => (
                <span
                  class="badge row-subtasks"
                  title={m().workspace.subtasksDone(c().done, c().total)}
                >
                  {c().done}/{c().total}
                </span>
              )}
            </Show>
            <Show when={files()}>{(n) => filesBadge(n())}</Show>
            <Show when={assignee()}>
              {(a) => (
                <Avatar accountId={a().accountId} email={a().email} title={assigneeTitle(a())} />
              )}
            </Show>
            <Show when={rowStamp()}>
              {(ts) => (
                <span class="badge row-timestamp" title={stampTitle(ts())}>
                  {props.viewKind === "done"
                    ? formatDoneStamp(ts(), nowMs(), locale())
                    : formatRelative(ts(), nowMs(), locale())}
                </span>
              )}
            </Show>
          </div>
        </Show>
        {/* List rows: inline badges after the title, grouped in their own
            flex container so they sit 4px apart while the row's own 8px
            gap still separates the group from the title. */}
        <Show when={showInlineBadges()}>
          <div class="row-badges">
            <Show
              when={
                !props.badgesInFooter &&
                !props.expanded() &&
                isOpen(props.item()) &&
                props.item().when
              }
            >
              {(w) => <WhenBadge when={w()} iconOnly />}
            </Show>
            <Show
              when={
                !props.badgesInFooter &&
                !props.expanded() &&
                isOpen(props.item()) &&
                props.item().place
              }
            >
              {(p) => <PlaceBadge place={p()} iconOnly />}
            </Show>
            <Show when={!props.badgesInFooter && !props.expanded() && subtasks()}>
              {(c) => (
                <span
                  class="badge row-subtasks"
                  title={m().workspace.subtasksDone(c().done, c().total)}
                >
                  {c().done}/{c().total}
                </span>
              )}
            </Show>
            <Show when={!props.badgesInFooter && !props.expanded() && files()}>
              {(n) => filesBadge(n())}
            </Show>
            <Show when={!props.badgesInFooter && assignee()}>
              {(a) => (
                <Avatar accountId={a().accountId} email={a().email} title={assigneeTitle(a())} />
              )}
            </Show>
            <Show when={stateBadge()}>
              {(label) => <span class="badge row-state">{label()}</span>}
            </Show>
            <Show when={originList()}>
              {(name) => (
                <span class="badge row-list" title={name()}>
                  <Show when={props.isSharedDoc?.(props.item().docId)}>
                    <span
                      class="row-list-icon"
                      aria-hidden="true"
                      innerHTML={usersSvg}
                    />
                  </Show>
                  <span class="row-list-name">{name()}</span>
                </span>
              )}
            </Show>
            {/* Trailing stamp: Bin rows only (the Done view leads with
                its stamp next to the checkbox, board cards use the footer). */}
            <Show when={!props.badgesInFooter && !leadingStamp() && rowStamp()}>
              {(ts) => (
                <span class="badge row-timestamp" title={stampTitle(ts())}>
                  {formatRelative(ts(), nowMs(), locale())}
                </span>
              )}
            </Show>
            {/* Focus-membership badge — a static, non-interactive star glyph
                shown only when the item is pinned to Focus; nothing otherwise.
                Last in the group, so it always sits at the row's end.
                There is no hover toggle: adding / removing goes through the row
                context menu (spec/focus.md). */}
            <Show
              when={
                !props.badgesInFooter && canPinToFocus() && focused() && !props.expanded()
              }
            >
              <span
                class="badge row-focus-badge"
                title={m().focus.badge}
                aria-label={m().focus.badge}
                innerHTML={starFilledSvg}
              />
            </Show>
          </div>
        </Show>
      </ContextMenu.Trigger>
    </ItemContextMenu>
  );
}
