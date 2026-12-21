import {
  children,
  createEffect,
  createMemo,
  createSignal,
  For,
  onCleanup,
  onSettled,
  Show,
  untrack,
} from "solid-js";
import type { JSX } from "@solidjs/web";
import { ContextMenu } from "./ContextMenu.tsx";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { Popover } from "@kobalte/core/popover";
import { Tooltip } from "@kobalte/core/tooltip";
import { anyDocPending, createSyncStatus, forkedDocs } from "./syncFacts.tsx";
import { ConfirmDialog } from "./ConfirmDialog.tsx";
import { createArchiveListFlow } from "./ArchiveListDialog.tsx";
import { createDeleteListFlow } from "./DeleteListDialog.tsx";
import { SharingDialog } from "./SharingDialog.tsx";
import type { MemberDirectory } from "./sync/members.ts";
import { Avatar } from "./Avatar.tsx";
import { useCanCopyLink, useSession } from "./SessionContext.tsx";
import type { PresentAccount } from "./sync/runtime.ts";
import { pendingInvite } from "./invite.ts";
import type { AttentionBadge } from "./dayGroups.ts";
import { Dnd, DndSelection, type DndDepthPolicy, type DndDragEventDetail, type DndOp } from "./dnd/solid";
import { IconPicker } from "./IconPicker.tsx";
import { ListIcon } from "./ListIcon.tsx";
import { isListFolded, listDrop, listTree, setListFolded } from "./listTree.ts";
import { listCountsPref, setListCountsPref } from "./listCounts.ts";
import { miniCalendarShown, setMiniCalendarShown } from "./MiniCalendar.tsx";
import archiveSvg from "./icons/archive.svg?raw";
import calendarSvg from "./icons/calendar.svg?raw";
import resetSvg from "./icons/reset.svg?raw";
import { calendarEntryView } from "./calendarLens.ts";
import personSvg from "./icons/person.svg?raw";
import caretDownSvg from "./icons/caret-down.svg?raw";
import checkSvg from "./icons/check.svg?raw";
import checkCircledSvg from "./icons/check-circled.svg?raw";
import crumpledPaperSvg from "./icons/trash.svg?raw";
import dotsHorizontalSvg from "./icons/dots-horizontal.svg?raw";
import moonSvg from "./icons/moon.svg?raw";
import starSvg from "./icons/star.svg?raw";
import usersSvg from "./icons/users.svg?raw";
import externalLinkSvg from "./icons/external-link.svg?raw";
import magnifyingGlassSvg from "./icons/magnifying-glass.svg?raw";
import plusSvg from "./icons/plus.svg?raw";
import { useAppI18n } from "./i18n.tsx";
import { AuthDialog, type Session } from "./Login.tsx";
import { pasteAsPlainText } from "./plainTextPaste.ts";
import type { ViewKey } from "./prefs.ts";
import { listUrl } from "./url.ts";
import type { DocEntry, DocsLayer } from "./sync/docs.ts";
import type { DocApp } from "./sync/store.ts";

// Whether the anonymous-session sign-in prompt has been dismissed. Auto-
// opening the auth dialog on every load is nagging once the user has
// deliberately closed it, so we persist a single flag and skip the
// auto-open while it's set. Purely local UI state — same localStorage
// rationale as the board prefs in Workspace.tsx. Cleared on logout (see
// App.tsx) so signing out re-prompts. The user can still reopen the
// dialog any time via the footer's Sign in button.
const AUTH_DISMISSED_KEY = "monoplan:auth-prompt-dismissed";
export function loadAuthPromptDismissed(): boolean {
  try {
    return localStorage.getItem(AUTH_DISMISSED_KEY) === "1";
  } catch {
    return false;
  }
}
export function clearAuthPromptDismissed(): void {
  try {
    localStorage.removeItem(AUTH_DISMISSED_KEY);
  } catch {
    // Best-effort; a stuck flag only means the prompt stays dismissed.
  }
}
function markAuthPromptDismissed(): void {
  try {
    localStorage.setItem(AUTH_DISMISSED_KEY, "1");
  } catch {
    // Best-effort; failing to persist just means we re-prompt next load.
  }
}

// Whether a doc's nav section (its Inbox + lists) is collapsed. One
// collapsible heading per open doc, the Home ("Personal") one first;
// Home keeps the key it had before other docs existed. Purely local UI
// state, same localStorage rationale as the flag above.
const PERSONAL_COLLAPSED_KEY = "monoplan:nav-personal-collapsed";
const sectionCollapsedKey = (docId: string, home: boolean): string =>
  home ? PERSONAL_COLLAPSED_KEY : `monoplan:nav-collapsed:${docId}`;
function loadSectionCollapsed(docId: string, home: boolean): boolean {
  try {
    return localStorage.getItem(sectionCollapsedKey(docId, home)) === "1";
  } catch {
    return false;
  }
}
function saveSectionCollapsed(docId: string, home: boolean, collapsed: boolean): void {
  try {
    const key = sectionCollapsedKey(docId, home);
    if (collapsed) localStorage.setItem(key, "1");
    else localStorage.removeItem(key);
  } catch {
    // Best-effort; failing to persist just means the group reopens next load.
  }
}

/** The sign-in prompt of an anonymous session: a "Sign in" button in the
 *  sidebar footer (see `Workspace`), rendered exactly
 *  once, so its auto-open-on-mount auth dialog fires only once. Nothing
 *  once signed in: the sync status is a line in the app menu (`NavMenu`). */
export function StatusSlot(props: {
  session: Session;
  onSession: (s: Session) => void;
}) {
  const { m } = useAppI18n();
  // Auto-prompt anonymous users on first mount unless they've dismissed the
  // prompt before (persisted in localStorage). Closing sets that flag so
  // reloads don't re-nag. The whole workspace remounts on session swap
  // (App's keyed <Show>); logout clears the flag so it re-prompts. A
  // page opened on a sharing link skips the prompt: `InviteDialog` owns
  // sign-in there, and two modals opening at once would stack.
  // Decided once, at mount: a deliberate one-time read (the session
  // never changes under this component, and the prompt must not reopen).
  const [authOpen, setAuthOpen] = createSignal(
    untrack(
      () => props.session.anonymous && !loadAuthPromptDismissed() && pendingInvite() === null,
    ),
  );
  const onOpenChange = (open: boolean) => {
    if (!open) markAuthPromptDismissed();
    setAuthOpen(open);
  };
  const handleSession = (s: Session) => {
    setAuthOpen(false);
    props.onSession(s);
  };
  return (
    <>
      <Show when={props.session.anonymous}>
        {/* A plain "Sign in" button opening the auth dialog. */}
        <button
          type="button"
          class="sign-in-button"
          tabindex={-1}
          onClick={() => setAuthOpen(true)}
        >
          {m().auth.signIn}
        </button>
        <AuthDialog
          open={authOpen()}
          onOpenChange={onOpenChange}
          onSession={handleSession}
        />
      </Show>
    </>
  );
}

/** The mode button: "Cal" into calendar mode (the week grid), and in
 *  it the return arrow back out. Pinned to the window's bottom right
 *  by `Workspace.tsx`, in both modes. A pill, ending in its key (C,
 *  bound in `Workspace.tsx`). */
export function ModeSwitch(props: {
  calMode: boolean;
  /** "Cal": into calendar mode. */
  onCalMode: () => void;
  /** The return arrow: back to the view left behind. */
  onHome: () => void;
}) {
  const { m } = useAppI18n();
  return (
    <button
      type="button"
      class="mode-button"
      tabindex={-1}
      aria-label={props.calMode ? m().nav.calModeHome : m().nav.calMode}
      title={props.calMode ? m().nav.calModeHome : m().nav.calMode}
      aria-keyshortcuts="C"
      onClick={() => (props.calMode ? props.onHome() : props.onCalMode())}
    >
      <Show when={props.calMode} fallback={m().nav.calModeCal}>
        <span innerHTML={resetSvg} />
      </Show>
      <kbd class="menu-shortcut" aria-hidden="true">C</kbd>
    </button>
  );
}

export function Nav(props: {
  /** The personal layer: every open doc, Home first (`sync/docs.ts`).
   *  One collapsible section renders per doc; there is no "current
   *  doc", the view names its own. */
  docs: DocsLayer;
  /** Merged across docs (the Bin always spans every doc). */
  binCount: number;
  /** Number of visible Focus entries — the Focus nav entry's count badge, and
   *  what drives the soft "getting big" signal past the threshold. */
  focusCount: number;
  /** The Upcoming entry's badge: Open rows owed or on today. Only the
   *  count is shown here; hidden at zero. */
  upcomingBadge: AttentionBadge;
  /** The Assigned entry's count: Open items assigned to this account in
   *  any workspace. Null hides the entry (nothing assigned, and not the
   *  current view). */
  assignedCount: number | null;
  /** Open rows across every workspace's Inbox: the Inbox entry's count. */
  inboxCount: number;
  /** Open the Inbox as it was last left, combined or filtered
   *  (`spec/inbox-plan.md` "One Inbox"). */
  openInbox: () => void;
  /** The device's list-counts preference (`listCounts.ts`); when true, render the live-item count
   *  badge beside each non-Inbox list in every section (none when the
   *  list is empty). Inbox badges are always shown regardless. */
  showListCounts: boolean;
  view: ViewKey;
  setView: (v: ViewKey) => void;
  /** Delete a non-Home doc (`runtime.deleteDoc`), or null when this
   *  session can't (anonymous). Drives the heading menu's Delete item. */
  onDeleteDoc: ((docId: string) => Promise<void>) | null;
  /** Leave a shared doc the account does not own (`runtime.leaveDoc`),
   *  or null when this session can't. The heading menu offers it in
   *  place of Delete to a member who is not the owner. */
  onLeaveDoc: ((docId: string) => Promise<void>) | null;
  /** Who has a doc open on the server right now (`runtime.presence`).
   *  Each heading shows the *other* accounts as avatars. */
  presence: (docId: string) => PresentAccount[];
  /** Per-doc member lists (`Workspace`'s directory): the member count in
   *  the shared marker's tooltip on non-Home headings. */
  members: MemberDirectory;
  /** The sidebar's top row, at its right edge (the Find button, which
   *  `Workspace` does not pass for now). No row without it. */
  top?: JSX.Element;
  /** Chrome pinned to the bottom of the sidebar (the sign-in prompt) — see `.nav-footer` in styles.css. */
  footer?: JSX.Element;
  /** Pinned at the top, above the scrolling groups: the mini calendar
   *  (`MiniCalendar.tsx`) when shown. */
  header?: JSX.Element;
}) {
  const { m } = useAppI18n();
  const [emptyBinConfirmOpen, setEmptyBinConfirmOpen] = createSignal(false);
  // Set by the Bin menu's Empty item; consumed in its `onCloseAutoFocus`.
  let emptyBinPending = false;

  // Keep the active view's nav row in view. The view can change from
  // anywhere (find palette, URL, keyboard, list creation, a click), so
  // react to the view itself rather than to any one entry point; a
  // clicked row is already visible and `block: "nearest"` makes that a
  // no-op. Every entry (Focus, Upcoming, lists, Done, Bin) marks itself
  // with `data-active`, so that's the lookup rather than a per-kind id.
  // The Dnds here aren't scrollers (no fillHeight), so every list row is
  // mounted and `.nav-scroll` is the only scroll container. Deferred a
  // frame (with a couple of retries) so a list created and opened in the
  // same tick has its row in the DOM before we look for it. A section
  // expanding bumps `sectionTick` so the row it reveals is scrolled to.
  // Resolved once: a JSX prop is a getter that builds its elements on
  // every read, so `<Show when={props.footer}>{props.footer}</Show>`
  // mounted the footer twice (and with it two auto-opening auth dialogs).
  const footer = children(() => props.footer);
  const top = children(() => props.top);
  let navScrollEl!: HTMLDivElement;
  const [sectionTick, setSectionTick] = createSignal(0);
  const revealActiveNav = () => {
    let attempts = 0;
    const tryScroll = () => {
      if (!navScrollEl) return;
      const el = navScrollEl.querySelector<HTMLElement>(".nav-item[data-active]");
      if (el) el.scrollIntoView({ block: "nearest", behavior: "smooth" });
      else if (++attempts < 3) requestAnimationFrame(tryScroll);
    };
    requestAnimationFrame(tryScroll);
  };
  createEffect(
    () => {
      // Tracks the view (and section expansions); the scroll reads none.
      sectionTick();
      void props.view.kind;
      if (props.view.kind === "list") {
        void props.view.id;
        void props.view.docId;
      }
    },
    () => { revealActiveNav(); },
  );

  // The sidebar's general context menu (sidebar display toggles), opened
  // by a right-click on the space the rows leave: rows with their own
  // menu (lists, Bin, workspace headings) take the event at their
  // trigger. Its root is a leaf of the <nav>, not a wrapper around it:
  // Kobalte treats a menu rendered inside another menu's root as its
  // submenu, and a submenu is never modal, so wrapped rows' menus would
  // leave the page behind them live. The <nav> hands its right-click to
  // the hidden trigger instead. A right-click in a text field (the
  // new-list form) keeps the browser's menu.
  let navMenuTrigger!: HTMLSpanElement;
  const onNavContextMenu = (e: MouseEvent) => {
    if (e.defaultPrevented || e.target === navMenuTrigger) return;
    const t = e.target as HTMLElement | null;
    if (t?.closest("input, textarea, [contenteditable=''], [contenteditable='true']")) {
      return;
    }
    e.preventDefault();
    navMenuTrigger.dispatchEvent(
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: e.clientX,
        clientY: e.clientY,
      }),
    );
  };

  return (
    <nav class="nav" onContextMenu={onNavContextMenu}>
      <Show when={top()}>
        <div class="nav-top">{top()}</div>
      </Show>
      {props.header}
      <div class="nav-scroll" tabindex={-1} ref={navScrollEl}>
      <div class="nav-group">
        {/* Inbox: one entry for every workspace's Inbox, the combined
            queue (`spec/inbox-plan.md` "One Inbox"); its header filters
            to one workspace. Lit for the filtered views too. A drop on it
            sends each row to its own workspace's Inbox. */}
        <button
          type="button"
          class="nav-item"
          data-active={
            props.view.kind === "list" && props.view.id === "inbox" ? "" : undefined
          }
          data-drop-list-id="inbox"
          data-drop-inbox-own=""
          tabindex={-1}
          onClick={() => props.openInbox()}
        >
          <span class="nav-item-icon" innerHTML={archiveSvg} />
          {m().nav.inbox}
          <Show when={props.inboxCount > 0}>
            <span class="nav-item-count">{props.inboxCount}</span>
          </Show>
        </button>
        {/* Calendar (the agenda, view kind `upcoming`): the day-by-day lens — a cross-cutting
            view like Done / Bin, so a static entry with a fixed icon.
            The week grid is calendar mode's, behind the top row's
            button (`calendarLens.ts`). */}
        <button
          type="button"
          class="nav-item"
          data-active={props.view.kind === "upcoming" || props.view.kind === "calendar" ? "" : undefined}
          tabindex={-1}
          onClick={() => props.setView(calendarEntryView())}
        >
          <span class="nav-item-icon" innerHTML={calendarSvg} />
          {m().nav.upcoming}
          <Show when={props.upcomingBadge.count > 0}>
            <span class="nav-item-count">{props.upcomingBadge.count}</span>
          </Show>
        </button>
        {/* Assigned: every open item assigned to this account, across
            workspaces (`spec/sharing-plan.md` §Assignment). */}
        <Show when={props.assignedCount !== null}>
          <button
            type="button"
            class="nav-item"
            data-active={props.view.kind === "assigned" ? "" : undefined}
            tabindex={-1}
            onClick={() => props.setView({ kind: "assigned" })}
          >
            <span class="nav-item-icon" innerHTML={personSvg} />
            {m().nav.assigned}
            <Show when={(props.assignedCount ?? 0) > 0}>
              <span class="nav-item-count">{props.assignedCount}</span>
            </Show>
          </button>
        </Show>
        {/* Focus: a reserved lens (spec/focus.md), not a `ListMeta` row, so
            it's a static entry with a fixed icon — like Done / Bin. Sits
            under the Calendar and Assigned. */}
        <button
          type="button"
          class="nav-item"
          data-active={props.view.kind === "focus" ? "" : undefined}
          data-drop-focus=""
          tabindex={-1}
          onClick={() => props.setView({ kind: "focus" })}
        >
          <span class="nav-item-icon" innerHTML={starSvg} />
          {m().nav.focus}
          <Show when={props.focusCount > 0}>
            <span class="nav-item-count">{props.focusCount}</span>
          </Show>
        </button>
        <button
          type="button"
          class="nav-item"
          data-active={props.view.kind === "done" ? "" : undefined}
          tabindex={-1}
          onClick={() => props.setView({ kind: "done" })}
        >
          <span class="nav-item-icon" innerHTML={checkCircledSvg} />
          {m().nav.done}
        </button>
        <Show when={props.binCount > 0}>
          <ContextMenu>
            <ContextMenu.Trigger
              as="button"
              type="button"
              class="nav-item"
              data-active={props.view.kind === "bin" ? "" : undefined}
              data-drop-bin=""
              tabindex={-1}
              onClick={() => props.setView({ kind: "bin" })}
            >
              <span class="nav-item-icon" innerHTML={crumpledPaperSvg} />
              {m().nav.bin}
              <span class="nav-item-count">{props.binCount}</span>
            </ContextMenu.Trigger>
            <ContextMenu.Portal>
              <ContextMenu.Content
                class="context-menu-content"
                onCloseAutoFocus={(e: Event) => {
                  // Open the confirm here, not in `onSelect`: the menu's
                  // focus restore to the Bin trigger runs after the
                  // dialog has focused Confirm, so Enter would navigate
                  // to the bin instead of emptying it (the rename race).
                  if (!emptyBinPending) return;
                  emptyBinPending = false;
                  e.preventDefault();
                  setEmptyBinConfirmOpen(true);
                }}
              >
                <ContextMenu.Item
                  class="context-menu-item"
                  onSelect={() => {
                    // Mirror the header button's destructive-action gate —
                    // same in-page confirm, same call.
                    emptyBinPending = true;
                  }}
                >
                  {m().workspace.emptyBin}
                </ContextMenu.Item>
              </ContextMenu.Content>
            </ContextMenu.Portal>
          </ContextMenu>
        </Show>
      </div>
      {/* One section per open doc, Home ("Personal") first, each with
          its own heading, Inbox, lists and new-list form. Collapse state
          is local to this browser, per doc. */}
      <For each={props.docs.docs()}>
        {(entry) => (
          <DocSection
            entry={entry}
            docs={props.docs}
            view={props.view}
            setView={props.setView}
            showListCounts={props.showListCounts}
            onToggled={() => setSectionTick((n) => n + 1)}
            onDeleteDoc={props.onDeleteDoc}
            onLeaveDoc={props.onLeaveDoc}
            presence={props.presence}
            members={props.members}
          />
        )}
      </For>
      </div>
      <Show when={footer()}>
        <div class="nav-footer">{footer()}</div>
      </Show>
      <ConfirmDialog
        open={emptyBinConfirmOpen()}
        onOpenChange={setEmptyBinConfirmOpen}
        title={m().workspace.emptyBinTitle}
        message={m().workspace.emptyBinConfirm}
        confirmLabel={m().workspace.emptyBin}
        onConfirm={() => props.docs.emptyBin()}
      />
      <ContextMenu>
        <ContextMenu.Trigger as="span" hidden ref={navMenuTrigger} />
        <ContextMenu.Portal>
          <ContextMenu.Content class="context-menu-content">
            <ContextMenu.CheckboxItem
              class="context-menu-item"
              checked={listCountsPref()}
              onChange={setListCountsPref}
              closeOnSelect
            >
              <span>{m().nav.showListCounts}</span>
              <ContextMenu.ItemIndicator
                class="menu-check"
                aria-hidden="true"
                innerHTML={checkSvg}
              />
            </ContextMenu.CheckboxItem>
            <ContextMenu.CheckboxItem
              class="context-menu-item"
              checked={miniCalendarShown()}
              onChange={setMiniCalendarShown}
              closeOnSelect
            >
              <span>{m().nav.showMiniCalendar}</span>
              <ContextMenu.ItemIndicator
                class="menu-check"
                aria-hidden="true"
                innerHTML={checkSvg}
              />
            </ContextMenu.CheckboxItem>
          </ContextMenu.Content>
        </ContextMenu.Portal>
      </ContextMenu>
    </nav>
  );
}

/** Trigger a browser download for an in-memory blob. Anchor + revoke
 *  is the only cross-browser path; FileSystem Access API isn't on
 *  Safari yet. */
function triggerDownload(blob: Blob, filename: string): void {
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  URL.revokeObjectURL(url);
}

/** "Export JSON" (each workspace heading's "..." menu): pretty-printed
 *  semantic dump (lists + items) of one doc, saved as `<slug>-<date>.json`. Readable in any editor and
 *  round-trips through Import JSON, but lossy: CRDT history, ordering
 *  metadata, and undo-stack info aren't here. (A lossless
 *  plaintext-snapshot export exists in the core — `exportSnapshot` —
 *  but stays unexposed until a matching import lands.) Returns false
 *  on failure so the caller can surface its own alert. */
export function exportDocJson(app: DocApp, slug: string): boolean {
  try {
    const json = app.replica.exportJson();
    const blob = new Blob([json], { type: "application/json" });
    const stamp = new Date().toISOString().slice(0, 10);
    triggerDownload(blob, `${slug}-${stamp}.json`);
    return true;
  } catch (err) {
    console.error("export json failed:", err);
    return false;
  }
}

/** File-name slug for a workspace export: the heading label lowercased,
 *  non-alphanumerics collapsed to hyphens, falling back to "monoplan". */
export function exportSlug(label: string): string {
  const slug = label
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 40);
  return slug || "monoplan";
}

/** One doc's nav section: a collapsible heading (the doc's name, or
 *  "Personal" for Home), its reserved Inbox, its active lists (one
 *  `Dnd` per section, so a drag never crosses docs), and the new-list
 *  form. Every list row names its doc for the drop targets
 *  (`data-drop-doc-id`) so the Workspace routes a drop to the right
 *  `DocApp`. */
/** Avatars shown by a workspace name before the rest fold into "+N". */
const PRESENCE_MAX_AVATARS = 3;

function DocSection(props: {
  entry: DocEntry;
  docs: DocsLayer;
  view: ViewKey;
  setView: (v: ViewKey) => void;
  showListCounts: boolean;
  onToggled: () => void;
  onDeleteDoc: ((docId: string) => Promise<void>) | null;
  onLeaveDoc: ((docId: string) => Promise<void>) | null;
  presence: (docId: string) => PresentAccount[];
  members: MemberDirectory;
}) {
  const { m } = useAppI18n();
  const session = useSession();
  const canCopyLink = useCanCopyLink();
  const app = props.entry.app;
  const docId = props.entry.docId;
  // Who else has this workspace open right now: the server's present
  // set minus this account (one's own avatar says nothing). Home is
  // never shared, so it stays empty there.
  const others = createMemo((): PresentAccount[] =>
    props.presence(docId).filter((p) => p.accountId !== session.session().accountId),
  );
  // Every non-Home doc is a shared workspace, with one member until
  // someone is invited; the marker shows on all of them and the tooltip
  // carries the member count once the directory has loaded it.
  const sharedTitle = (): string => m().nav.sharedWorkspace(props.members.countOf(docId) ?? null);
  // Delete runs through a confirmation: it is server-side, cross-device
  // and not undoable. Home never offers it (`spec/sharing-plan.md`: the
  // primary doc is non-deletable), nor does an anonymous session. Only
  // the owner can delete (the server refuses anyone else); a member
  // who is not the owner is offered Leave instead. The role comes from
  // the member directory, so neither shows until its list has loaded.
  const myRole = () => props.members.roleOf(docId, session.session().accountId);
  const canDelete = (): boolean =>
    !props.entry.home && props.onDeleteDoc !== null && myRole() === "owner";
  const canLeave = (): boolean =>
    !props.entry.home && props.onLeaveDoc !== null && myRole() === "member";
  const [leaveConfirmOpen, setLeaveConfirmOpen] = createSignal(false);
  const leaveDoc = (): void => {
    const run = props.onLeaveDoc;
    if (!run || props.entry.home) return;
    run(docId)
      .then(() => saveSectionCollapsed(docId, false, false))
      .catch((err) => {
        console.error("leave workspace failed:", err);
        alert(m().nav.leaveDocFailed);
      });
  };
  const [deleteConfirmOpen, setDeleteConfirmOpen] = createSignal(false);
  // The confirmation gates on the user typing the workspace's name: a
  // click-through dialog is too easy to confirm by reflex for something
  // this final. Exact match against the shown label, after trimming.
  const [deleteTyped, setDeleteTyped] = createSignal("");
  let deleteInputRef: HTMLInputElement | undefined;
  const deleteNameMatches = (): boolean => deleteTyped().trim() === label();
  const setDeleteConfirm = (open: boolean): void => {
    setDeleteTyped("");
    setDeleteConfirmOpen(open);
  };
  // Sharing is offered on non-Home docs only (Home is the account's
  // private doc and its DEK is the account key; `spec/sharing-plan.md`).
  const [sharingOpen, setSharingOpen] = createSignal(false);
  const deleteDoc = (): void => {
    const run = props.onDeleteDoc;
    if (!run || props.entry.home) return;
    // The collapse flag is per doc id; nothing else will ever clear it.
    saveSectionCollapsed(docId, false, false);
    run(docId).catch((err) => {
      console.error("delete workspace failed:", err);
      alert(m().nav.deleteDocFailed);
    });
  };
  const [adding, setAdding] = createSignal(false);
  const [name, setName] = createSignal("");
  // Icon picked in the new-list row, applied with the name on submit.
  const [newIcon, setNewIcon] = createSignal<string | undefined>(undefined);
  const stopAdding = () => {
    setName("");
    setNewIcon(undefined);
    setAdding(false);
  };
  const [collapsed, setCollapsed] = createSignal(loadSectionCollapsed(docId, props.entry.home));
  const setCollapsedPersisted = (next: boolean) => {
    setCollapsed(next);
    saveSectionCollapsed(docId, props.entry.home, next);
    props.onToggled();
  };
  const toggle = () => setCollapsedPersisted(!collapsed());
  const startAdding = () => {
    if (collapsed()) setCollapsedPersisted(false);
    setAdding(true);
  };
  const label = (): string =>
    props.entry.home
      ? m().nav.personal
      : (app.state.settings.docName ?? m().nav.untitledDoc);

  // Active (non-archived) lists in tree order (`spec/nested-lists-plan.md`):
  // each top-level list, then its children unless the group is folded.
  // Archived lists render no nav row; they stay reachable through search
  // and restorable via the header's list menu (Unarchive).
  type NavList = {
    id: string;
    name: string;
    icon?: string;
    depth: 0 | 1;
    /** The list it is shown under, at depth 1. */
    parent?: string;
    childCount: number;
  };
  const lists = createMemo((): NavList[] =>
    listTree(app.state.listsOrder, app.state.listsById, isListFolded).map((r) => ({
      id: r.list.id,
      name: r.list.name,
      icon: r.list.icon,
      depth: r.depth,
      parent: r.depth === 1 ? r.list.parent : undefined,
      childCount: r.childCount,
    })),
  );
  // The Dnd's working copy: reset from `lists` whenever it changes,
  // written by the Dnd on a reorder until the doc catches up.
  const [dndLists, setDndLists] = createSignal<NavList[]>(() => lists());
  // Open-item count per list, read straight off the projection arrays.
  const openCount = (listId: string): number => app.state.listOpen[listId]?.length ?? 0;
  const isActive = (listId: string): boolean =>
    props.view.kind === "list" &&
    props.view.id === listId &&
    props.docs.viewDocId(props.view) === docId;
  // A folded parent shows the selection of an open child, so it never
  // disappears from the sidebar.
  const rowActive = (l: NavList): boolean =>
    isActive(l.id) ||
    (l.childCount > 0 &&
      isListFolded(l.id) &&
      props.view.kind === "list" &&
      app.state.listsById[props.view.id]?.parent === l.id &&
      props.docs.viewDocId(props.view) === docId);
  const open = (listId: string) => props.setView(props.docs.listView(docId, listId));

  const submit = (e: Event) => {
    e.preventDefault();
    const t = name().trim();
    if (!t) return;
    const icon = newIcon();
    // Name and icon land as one undo step.
    const id = app.withActionBatch(() => {
      const id = app.addList(t);
      if (icon) app.setListIcon(id, icon);
      return id;
    });
    stopAdding();
    open(id);
  };
  // Archive is non-destructive (globally undoable, trivially reversible
  // via Unarchive), so a list with no open items archives without a
  // dialog; one with open items confirms first, the items staying in
  // the list (`ArchiveListDialog`). Archiving the list currently on screen
  // would leave a stale view; hop to the Inbox before applying the
  // mutation.
  const archive = createArchiveListFlow();
  const archiveList = (id: string) =>
    archive.request({
      app,
      listId: id,
      before: () => {
        if (isActive(id)) open("inbox");
      },
    });
  // Delete confirms, then bins the items (`DeleteListDialog`); the
  // list's row goes, so hop to the Inbox first when it is on screen. A non-Home doc counts as shared unless its member list is
  // loaded and says one, as the cross-workspace move does.
  const deleteFlow = createDeleteListFlow();
  const deleteList = (id: string) =>
    deleteFlow.request({
      app,
      listId: id,
      sharedWith:
        !props.entry.home && props.members.countOf(docId) !== 1
          ? (app.state.settings.docName ?? m().nav.untitledDoc)
          : undefined,
      before: () => {
        if (isActive(id)) open("inbox");
      },
    });

  const navSelection = new DndSelection();
  // Opening any view — by click, keyboard, URL, or the other doc's nav —
  // collapses this group's multi-selection so a highlighted set of lists
  // never lingers beside a view it no longer relates to. When the opened
  // view is one of this group's own lists the selection collapses onto
  // it rather than emptying, so it stays the anchor and a following
  // shift-click ranges from the open list. Deferred past mount.
  // Only the view is tracked; the lists and the fold are read as they
  // stand when it changes (`untrack`), so folding the group while on one
  // of its lists does not re-run this and unfold it.
  createEffect(
    () => {
      const v = props.view;
      const id = v.kind === "list" ? v.id : null;
      void (v.kind === "list" ? v.docId : null);
      return untrack(() => {
        const own = id !== null && isActive(id) && lists().some((l) => l.id === id);
        return { id, own, unfold: own && collapsed() };
      });
    },
    ({ id, own, unfold }) => {
        if (own) navSelection.selectOnly(id!);
        else navSelection.clear();
        // Landing on one of this group's rows (a visible list) by
        // a route that bypasses the nav — [ / ] cycling, the Find palette,
        // a URL — unfolds a collapsed group so the active row
        // is actually on screen. Only runs on a view *change*: folding the
        // group while on one of its lists must stick, as must a reload
        // into that state. `setCollapsedPersisted` bumps the section tick,
        // which scrolls the revealed row into view.
        if (unfold) setCollapsedPersisted(false);
    },
    { defer: true },
  );
  const onNavItemClick = (e: MouseEvent, id: string) => {
    const modKey = /Mac|iPhone|iPad|iPod/.test(navigator.platform)
      ? e.metaKey
      : e.ctrlKey;
    if (e.shiftKey || modKey) return;
    open(id);
  };
  // Enter on a keyboard-focused user list opens it. The Dnd listbox owns
  // arrow-key navigation and updates navSelection's top key as the user
  // moves; we just translate that into a setView. stopPropagation keeps the
  // document-level onOpenKey from also firing and opening whatever's
  // selected in the main list.
  const onNavKeyDown = (e: KeyboardEvent) => {
    if (e.key !== "Enter") return;
    if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    const target = e.target as Element | null;
    if (target?.closest('input, textarea, [contenteditable="true"]')) return;
    const top = navSelection.getSelectionTop();
    if (top === null) return;
    e.preventDefault();
    e.stopPropagation();
    open(String(top));
  };
  const selectedNavIds = (id: string): string[] =>
    navSelection.isSelected(id) ? navSelection.getSelectedKeys().map(String) : [id];
  // Depth from the gap (`spec/nested-lists-plan.md` "Drag"): rows at
  // their tree depth, a parent's shown children dragged with it, the
  // drop's depth picked by sideways movement where the gap allows it.
  // The indent is the child rows' (`.nav-item[data-depth="1"]`).
  const rowById = createMemo(() => new Map(lists().map((r) => [r.id, r])));
  const depthPolicy: DndDepthPolicy = {
    indent: 24,
    maxDepth: 1,
    depthOf: (k) => rowById().get(String(k))?.depth ?? 0,
    childrenOf: (k) => lists().filter((r) => r.parent === String(k)).map((r) => r.id),
    // A folded parent shows no children but still has them: it never
    // nests (the core would refuse it).
    hasChildren: (k) => (rowById().get(String(k))?.childCount ?? 0) > 0,
  };
  // A drag that hovers a folded parent unfolds it after a beat, so its
  // gaps can take the drop.
  let groupEl: HTMLDivElement | undefined;
  let unfoldTimer: ReturnType<typeof setTimeout> | undefined;
  let unfoldFor: string | null = null;
  const stopUnfold = () => {
    if (unfoldTimer !== undefined) clearTimeout(unfoldTimer);
    unfoldTimer = undefined;
    unfoldFor = null;
  };
  const onListDragMove = (e: Event) => {
    const target = e.target as Element | null;
    if (!groupEl || !target || !groupEl.contains(target)) return;
    const { x, y } = (e as CustomEvent<DndDragEventDetail>).detail;
    const row = document.elementFromPoint(x, y)?.closest<HTMLElement>("[data-drop-list-id]");
    const id = row && row.dataset.dropDocId === docId ? row.dataset.dropListId : undefined;
    const r = id ? rowById().get(id) : undefined;
    if (!r || r.childCount === 0 || !isListFolded(r.id)) {
      stopUnfold();
      return;
    }
    if (unfoldFor === r.id) return;
    stopUnfold();
    unfoldFor = r.id;
    unfoldTimer = setTimeout(() => {
      setListFolded(r.id, false);
      stopUnfold();
    }, 600);
  };
  document.addEventListener("primavera-dnd-dragmove", onListDragMove);
  document.addEventListener("primavera-dnd-dragend", stopUnfold);
  document.addEventListener("primavera-dnd-dragcancel", stopUnfold);
  onCleanup(() => {
    stopUnfold();
    document.removeEventListener("primavera-dnd-dragmove", onListDragMove);
    document.removeEventListener("primavera-dnd-dragend", stopUnfold);
    document.removeEventListener("primavera-dnd-dragcancel", stopUnfold);
  });
  // A drag's drop carries its depth: at 1 the list joins the group of
  // the nearest top-level row above the gap, above the row under the
  // gap when that is in the group, else at the group's end; at 0 it
  // goes to top level above the row under the gap. The dnd clamps the
  // depth, so a list with children never arrives at 1. A keyboard move
  // (⌘↑ / ⌘↓) carries none: it lands in the group of the row under the
  // gap, and a list with children dropped inside a group lands at top
  // level after it. Children of a moved parent ride along without a call
  // of their own. One undo step for the gesture.
  const onReorder = (op: DndOp<NavList>) => {
    if (op.type !== "move") return;
    const hasChildren = (id: string): boolean =>
      Object.values(app.state.listsById).some((l) => l.archivedAt == null && l.parent === id);
    const places = listDrop(lists(), op.keys.map(String), op.beforeKey, op.depth, hasChildren);
    if (places.length === 0) return;
    app.withActionBatch(() => {
      for (const p of places) app.placeList(p.id, p.parent, p.before);
    });
  };
  // Rename on a non-Home heading: the label is an EditableNavLabel driven
  // from the heading's context menu, as list rows are.
  let startRename: (() => void) | undefined;
  // Set by a menu item that moves focus (Rename, or one that opens a
  // dialog); run in the menu's `onCloseAutoFocus` *instead of* Kobalte
  // restoring focus to the trigger. Running from `onSelect` (even via
  // rAF) raced that restore: the label or dialog took focus, then the
  // trigger took it back, so Enter hit the trigger, not the dialog.
  let afterClose: (() => void) | undefined;
  const closeAutoFocus = (e: Event) => {
    const run = afterClose;
    if (!run) return;
    afterClose = undefined;
    e.preventDefault();
    run();
  };

  // Hidden file input the "..." menu's Import JSON item triggers via
  // .click(). Imports land in this doc. Resetting `value` between picks
  // is what lets the user choose the same file twice in a row — without
  // it the change event never fires the second time.
  let importFileInput: HTMLInputElement | undefined;
  const onImportFilePicked = async (
    e: Event & { currentTarget: HTMLInputElement },
  ): Promise<void> => {
    const file = e.currentTarget.files?.[0];
    e.currentTarget.value = "";
    if (!file) return;
    try {
      const text = await file.text();
      const summary = app.importJson(text);
      alert(
        m().nav.importSucceeded(
          summary.itemsAdded,
          summary.listsAdded,
          summary.itemsExisting + summary.listsExisting,
        ),
      );
    } catch (err) {
      console.error("import json failed:", err);
      alert(m().nav.importFailed);
    }
  };

  const heading = () => (
    <div
      class="nav-section nav-section-toggle"
      role="button"
      aria-expanded={collapsed() ? "false" : "true"}
      onClick={(e) => {
        // Solid's delegated events bubble through Portals along the
        // component tree, so a click on an item of the "..." menu below
        // (rendered under document.body) still arrives here. Only toggle
        // for clicks that landed inside the heading's own DOM.
        if (!e.currentTarget.contains(e.target as Node)) return;
        toggle();
      }}
    >
      <Show
        when={!props.entry.home}
        fallback={<span class="subheading nav-section-label">{label()}</span>}
      >
        <EditableNavLabel
          class="subheading nav-section-label"
          name={label()}
          onSave={(next) => app.setDocName(next)}
          registerStart={(fn) => (startRename = fn)}
        />
      </Show>
      {/* Shared marker: a people glyph right after the name on every
          non-Home workspace, always visible, with the member count in its
          tooltip; clicking it opens the sharing dialog, the same as the
          menus' "Sharing…" item. Sits before the presence avatars so the
          row reads "shared, and these people are here now". Pointer-down
          and click both stop here so it neither toggles the group nor
          starts a heading drag. */}
      <Show when={!props.entry.home}>
        <button
          type="button"
          class="icon-button nav-section-shared"
          tabindex={-1}
          aria-label={sharedTitle()}
          title={sharedTitle()}
          innerHTML={usersSvg}
          onPointerDown={(e) => e.stopPropagation()}
          onClick={(e) => {
            e.stopPropagation();
            setSharingOpen(true);
          }}
        />
      </Show>
      {/* Who else is here: one avatar per other account with the
          workspace open, capped with a "+N" disc. Hidden when alone. */}
      <Show when={others().length > 0}>
        <span class="nav-section-presence" role="group" aria-label={m().nav.presenceGroup}>
          <For each={others().slice(0, PRESENCE_MAX_AVATARS)}>
            {(p) => (
              <Avatar
                accountId={p.accountId}
                email={p.email}
                title={m().nav.presenceHere(p.email)}
              />
            )}
          </For>
          <Show when={others().length > PRESENCE_MAX_AVATARS}>
            <span
              class="avatar"
              title={others()
                .slice(PRESENCE_MAX_AVATARS)
                .map((p) => m().nav.presenceHere(p.email))
                .join("\n")}
            >
              +{others().length - PRESENCE_MAX_AVATARS}
            </span>
          </Show>
        </span>
      </Show>
      {/* Workspace menu: the first of the three trailing glyphs, opening a
          dropdown with the heading's actions (Rename on non-Home docs,
          Export / Import JSON on every doc). Pointer-down and click both stop
          here so opening the menu neither toggles the group nor starts
          a heading drag; Kobalte opens the menu on pointerdown. */}
      <DropdownMenu placement="bottom-end" gutter={4}>
        <DropdownMenu.Trigger
          class="icon-button nav-section-menu"
          tabindex={-1}
          aria-label={m().nav.docMenu}
          title={m().nav.docMenu}
          innerHTML={dotsHorizontalSvg}
          onPointerDown={(e: PointerEvent) => e.stopPropagation()}
          onClick={(e: MouseEvent) => e.stopPropagation()}
        />
        <DropdownMenu.Portal>
          <DropdownMenu.Content
            class="dropdown-menu-content"
            onCloseAutoFocus={closeAutoFocus}
          >
            <Show when={!props.entry.home}>
              <DropdownMenu.Item
                class="dropdown-menu-item"
                onSelect={() => {
                  afterClose = () => startRename?.();
                }}
              >
                {m().nav.renameDoc}
              </DropdownMenu.Item>
              <DropdownMenu.Item
                class="dropdown-menu-item"
                onSelect={() => (afterClose = () => setSharingOpen(true))}
              >
                {m().nav.sharing}
              </DropdownMenu.Item>
            </Show>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              onSelect={() => {
                if (!exportDocJson(app, exportSlug(label()))) alert(m().nav.exportFailed);
              }}
            >
              {m().nav.exportJson}
            </DropdownMenu.Item>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              onSelect={() => {
                // Defer past the menu close + focus-restore so the
                // native file picker isn't fighting Kobalte for focus.
                requestAnimationFrame(() => importFileInput?.click());
              }}
            >
              {m().nav.importJson}
            </DropdownMenu.Item>
            <Show when={canDelete()}>
              <DropdownMenu.Separator class="dropdown-menu-separator" />
              <DropdownMenu.Item
                class="dropdown-menu-item"
                onSelect={() => (afterClose = () => setDeleteConfirm(true))}
              >
                {m().nav.deleteDoc}
              </DropdownMenu.Item>
            </Show>
            <Show when={canLeave()}>
              <DropdownMenu.Separator class="dropdown-menu-separator" />
              <DropdownMenu.Item
                class="dropdown-menu-item"
                onSelect={() => (afterClose = () => setLeaveConfirmOpen(true))}
              >
                {m().nav.leaveDoc}
              </DropdownMenu.Item>
            </Show>
          </DropdownMenu.Content>
        </DropdownMenu.Portal>
      </DropdownMenu>
      {/* New-list affordance sits inside the heading, between the menu
          and the caret, rather than as a trailing "+ Add list" row:
          hover-only, so the group reads as a plain label at rest. The
          heading is a div (not a button) so this real button can nest
          inside it; stopPropagation keeps the click from also toggling
          the group. Opening the form expands a collapsed group, since
          the input renders inside it. */}
      <button
        type="button"
        class="icon-button nav-section-add"
        tabindex={-1}
        aria-label={m().nav.newList}
        title={m().nav.newList}
        innerHTML={plusSvg}
        onClick={(e) => {
          e.stopPropagation();
          startAdding();
        }}
      />
      {/* Caret sits last, at the trailing edge; it shares the icon-button
          box and hover state with the "..." and "+" buttons before it and
          has no handler of its own since the whole heading is the toggle.
          Unlike the other two it stays visible while the group is
          collapsed, so a folded workspace still reads as expandable. */}
      <span
        class="icon-button nav-section-caret"
        data-collapsed={collapsed() ? "" : undefined}
        innerHTML={caretDownSvg}
      />
    </div>
  );

  return (
    <div class="nav-group" ref={groupEl} onKeyDown={onNavKeyDown}>
      {/* Outside the heading so the synthetic click from `.click()`
          can't bubble into its collapse toggle. */}
      <input
        ref={importFileInput}
        type="file"
        accept="application/json,.json"
        style={{ display: "none" }}
        onChange={onImportFilePicked}
      />
      <Show when={canDelete()}>
        <ConfirmDialog
          open={deleteConfirmOpen()}
          onOpenChange={setDeleteConfirm}
          title={m().nav.deleteDoc}
          message={m().nav.deleteDocConfirm(label())}
          confirmLabel={m().common.delete}
          confirmDisabled={!deleteNameMatches()}
          initialFocus={() => deleteInputRef}
          onConfirm={deleteDoc}
        >
          <label class="confirm-dialog-prompt" for={`delete-doc-name-`}>
            {m().nav.deleteDocTypeName(label())}
          </label>
          <input
            ref={deleteInputRef}
            id={`delete-doc-name-`}
            class="name-dialog-input"
            type="text"
            autocomplete="off"
            spellcheck="false"
            value={deleteTyped()}
            onInput={(e) => setDeleteTyped(e.currentTarget.value)}
            onKeyDown={(e) => {
              // Enter from the field confirms only once the name matches;
              // the button is the single path, so keep it in step.
              if (e.key === "Enter" && deleteNameMatches()) {
                e.preventDefault();
                deleteDoc();
                setDeleteConfirm(false);
              }
            }}
          />
        </ConfirmDialog>
      </Show>
      <Show when={canLeave()}>
        <ConfirmDialog
          open={leaveConfirmOpen()}
          onOpenChange={setLeaveConfirmOpen}
          title={m().nav.leaveDoc}
          message={m().nav.leaveDocConfirm(label())}
          confirmLabel={m().nav.leaveDocAction}
          onConfirm={leaveDoc}
        />
      </Show>
      {archive.dialog()}
      {deleteFlow.dialog()}
      <Show when={!props.entry.home}>
        <SharingDialog
          open={sharingOpen()}
          onOpenChange={(open) => {
            setSharingOpen(open);
            // The dialog is where members are added and removed, so the
            // directory (and the shared marker) refreshes when it closes.
            if (!open) void props.members.refresh(docId);
          }}
          label={label()}
          docId={docId}
        />
      </Show>
      <Show when={!props.entry.home} fallback={heading()}>
        <ContextMenu>
          <ContextMenu.Trigger as="div">{heading()}</ContextMenu.Trigger>
          <ContextMenu.Portal>
            <ContextMenu.Content
              class="context-menu-content"
              onCloseAutoFocus={closeAutoFocus}
            >
              <ContextMenu.Item
                class="context-menu-item"
                onSelect={() => {
                  afterClose = () => startRename?.();
                }}
              >
                {m().nav.renameDoc}
              </ContextMenu.Item>
              <ContextMenu.Item
                class="context-menu-item"
                onSelect={() => (afterClose = () => setSharingOpen(true))}
              >
                {m().nav.sharing}
              </ContextMenu.Item>
            </ContextMenu.Content>
          </ContextMenu.Portal>
        </ContextMenu>
      </Show>
      <Show when={!collapsed()}>
      {/* No Inbox row here: one Inbox for every workspace sits in the top
          group (`spec/inbox-plan.md` "One Inbox"). */}
      <Show when={lists().length > 0}>
        <Dnd
          items={dndLists()}
          setItems={setDndLists}
          getKey={(l) => l.id}
          itemHeight={28}
          multi
          arrowNavigate={false}
          clearOnClickOutside
          selection={navSelection}
          onReorder={onReorder}
          depthPolicy={depthPolicy}
        >
          {(l) => {
            // Captured by the Rename ContextMenu.Item below. The
            // EditableNavLabel hands us its startEdit on mount so the
            // context menu can drive rename mode the same way a
            // double-click does.
            let startListRename: (() => void) | undefined;
            // Set by the Rename item, consumed in the menu's
            // `onCloseAutoFocus`: rename starts in place of the focus
            // restore, which is scheduled past a frame and took focus
            // back from a rename started in `onSelect` (the workspace
            // heading's `afterClose` above).
            let listRenamePending = false;
            // The same for "Change icon": the popover opened in
            // `onSelect` (or a frame after it) lost focus to that
            // restore and dismissed itself at once.
            let listIconPending = false;
            const selectedIds = (): string[] => selectedNavIds(l().id);
            const isMultiMenu = (): boolean => selectedIds().length > 1;
            // "Change icon" opens the same icon picker the list header
            // carries, as a Popover anchored to this row (via `anchorRef`:
            // the row stays the ContextMenu's trigger, so the Dnd markup
            // is untouched). Opened in place of the menu's focus restore,
            // like Rename (`listIconPending`).
            const [iconOpen, setIconOpen] = createSignal(false);
            let rowEl: HTMLButtonElement | undefined;
            return (
              <Popover
                open={iconOpen()}
                onOpenChange={setIconOpen}
                anchorRef={() => rowEl}
                placement="right-start"
                gutter={6}
              >
              <ContextMenu
                onOpenChange={(isOpen) => {
                  if (isOpen && !navSelection.isSelected(l().id)) {
                    navSelection.selectOnly(l().id);
                  }
                }}
              >
                <ContextMenu.Trigger
                  as="button"
                  type="button"
                  ref={rowEl}
                  class="nav-item"
                  data-active={rowActive(l()) ? "" : undefined}
                  data-depth={l().depth === 1 ? "1" : undefined}
                  data-has-children={l().childCount > 0 ? "" : undefined}
                  data-drop-list-id={l().id}
                  data-drop-doc-id={docId}
                  tabindex={-1}
                  onClick={(e: MouseEvent) => onNavItemClick(e, l().id)}
                >
                  <ListIcon icon={l().icon} class="nav-item-icon" />
                  <Show when={l().childCount > 0}>
                    {/* Folds the group without opening the list; shown in
                        place of the icon on hover. */}
                    <span
                      class="nav-item-icon nav-list-caret"
                      data-collapsed={isListFolded(l().id) ? "" : undefined}
                      role="button"
                      aria-label={
                        isListFolded(l().id) ? m().nav.expandList : m().nav.collapseList
                      }
                      aria-expanded={isListFolded(l().id) ? "false" : "true"}
                      innerHTML={caretDownSvg}
                      onPointerDown={(e: PointerEvent) => e.stopPropagation()}
                      onClick={(e: MouseEvent) => {
                        e.preventDefault();
                        e.stopPropagation();
                        setListFolded(l().id, !isListFolded(l().id));
                      }}
                    />
                  </Show>
                  <EditableNavLabel
                    name={l().name}
                    onSave={(next) => app.renameList(l().id, next)}
                    registerStart={(fn) => (startListRename = fn)}
                  />
                  <Show when={props.showListCounts && openCount(l().id) > 0}>
                    <span class="nav-item-count">{openCount(l().id)}</span>
                  </Show>
                </ContextMenu.Trigger>
                {/* Rename + Archive are single-list actions. Multi-select
                    previously only hosted the show/hide-counts toggle,
                    which now lives in Settings → General, so a
                    multi-selection has no per-list menu: gate the whole
                    Portal so right-clicking a multi-selection shows
                    nothing rather than an empty menu. */}
                <Show when={!isMultiMenu()}>
                  <ContextMenu.Portal>
                    <ContextMenu.Content
                      class="context-menu-content"
                      onCloseAutoFocus={(e: Event) => {
                        if (listIconPending) {
                          listIconPending = false;
                          e.preventDefault();
                          setIconOpen(true);
                          return;
                        }
                        if (!listRenamePending) return;
                        listRenamePending = false;
                        e.preventDefault();
                        startListRename?.();
                      }}
                    >
                      <ContextMenu.Item
                        class="context-menu-item"
                        onSelect={() => {
                          listRenamePending = true;
                        }}
                      >
                        {m().nav.renameList}
                      </ContextMenu.Item>
                      <ContextMenu.Item
                        class="context-menu-item"
                        onSelect={() => {
                          listIconPending = true;
                        }}
                      >
                        {m().nav.changeListIcon}
                      </ContextMenu.Item>
                      <ContextMenu.Item
                        class="context-menu-item"
                        disabled={!canCopyLink()}
                        onSelect={() => {
                          void navigator.clipboard.writeText(listUrl(l().id));
                        }}
                      >
                        {m().common.copyLink}
                      </ContextMenu.Item>
                      <ContextMenu.Item
                        class="context-menu-item"
                        onSelect={() => archiveList(l().id)}
                      >
                        {m().nav.archiveList}
                      </ContextMenu.Item>
                      <ContextMenu.Item
                        class="context-menu-item"
                        onSelect={() => deleteList(l().id)}
                      >
                        {m().nav.deleteList}
                      </ContextMenu.Item>
                    </ContextMenu.Content>
                  </ContextMenu.Portal>
                </Show>
              </ContextMenu>
              <Popover.Portal>
                {/* The picker focuses its own grid on open. */}
                <Popover.Content
                  class="list-icon-popover"
                  onOpenAutoFocus={(e) => e.preventDefault()}
                >
                  <IconPicker
                    selected={l().icon}
                    onChange={(icon, close) => {
                      app.setListIcon(l().id, icon);
                      if (close) setIconOpen(false);
                    }}
                  />
                </Popover.Content>
              </Popover.Portal>
              </Popover>
            );
          }}
        </Dnd>
      </Show>
      {/* An empty workspace says how to start: the "+" in the heading
          shows on hover only, so this is the one affordance at rest. It
          gives way to the form it opens. Archived lists don't count;
          they have no nav row either. */}
      <Show when={lists().length === 0 && !adding()}>
        <button
          type="button"
          class="nav-item nav-first-list"
          tabindex={-1}
          onClick={startAdding}
        >
          <span class="nav-item-icon" innerHTML={plusSvg} />
          {m().nav.createList}
        </button>
      </Show>
      <Show when={adding()}>
        <NewListForm
          name={name()}
          setName={setName}
          icon={newIcon()}
          setIcon={setNewIcon}
          onSubmit={submit}
          onDismiss={stopAdding}
        />
      </Show>
      </Show>
    </div>
  );
}

/** Magnifying-glass button pinned to the right end of the sidebar
 *  footer; opens the Find palette (the same surface as the `/` and ⌘F
 *  shortcuts). Mouse discoverability for the palette — keyboard users
 *  never need it. */
export function NavFindButton(props: { onClick: () => void }) {
  const { m } = useAppI18n();
  return (
    <Tooltip openDelay={200} closeDelay={0} placement="bottom">
      <Tooltip.Trigger
        as="button"
        type="button"
        class="icon-button nav-find-button"
        tabindex={-1}
        aria-label={m().shortcuts.find}
        onClick={() => props.onClick()}
        innerHTML={magnifyingGlassSvg}
      />
      <Tooltip.Portal>
        <Tooltip.Content class="tooltip-content">
          {m().shortcuts.find}
          <Tooltip.Arrow />
        </Tooltip.Content>
      </Tooltip.Portal>
    </Tooltip>
  );
}

/** The app-menu dropdown (undo/redo | new workspace, settings | website,
 *  shortcuts, auth) plus the auth dialog the Sign in / Sign up items
 *  open. Import / export live on each workspace heading's "..." menu. Lives in the
 *  sidebar footer (see `Nav`'s `footer` prop). */
export function NavMenu(props: {
  /** Undo / redo go through the layer (the doc that acted last). */
  docs: DocsLayer;
  /** The WS link, for the menu's sync status line. */
  online: boolean;
  session: Session;
  logout: () => void;
  onOpenSettings: () => void;
  onOpenShortcuts: () => void;
  onSession: (s: Session) => void;
  /** Open the "New workspace" dialog, or null when this session can't
   *  create docs (anonymous) — the item is hidden then. */
  onNewDoc: (() => void) | null;
}) {
  const { m } = useAppI18n();
  // Auth dialog opened from the menu's sign-in item (anonymous sessions
  // only). Separate from StatusSlot's own auto-open dialog.
  const [authOpen, setAuthOpen] = createSignal(false);
  const handleAuthSession = (s: Session) => {
    setAuthOpen(false);
    props.onSession(s);
  };

  // Reactive read-throughs of the replica's undo state. `app.version`
  // bumps on every dispatched event (local mutation, undo/redo, remote
  // import), which is exactly when undo availability can change.
  const canUndo = (): boolean => {
    props.docs.version();
    return props.docs.canUndo();
  };
  const canRedo = (): boolean => {
    props.docs.version();
    return props.docs.canRedo();
  };

  // The sync status, the menu's first line once signed in: "syncing"
  // while any open doc has unsynced ops, and the docs whose local copy
  // can no longer sync named under it (`spec/sync-protocol.md`, the fork
  // check). Per-doc facts are in the console (`monoplan.sync()`).
  const forkedNames = (): string[] =>
    forkedDocs(props.docs.docs()).map((d) =>
      d.home ? m().nav.personal : (d.app.state.settings.docName ?? m().nav.untitledDoc),
    );
  const { status, statusLabel } = createSyncStatus(
    () => anyDocPending(props.docs.docs()),
    () => props.online,
    () => forkedNames().length > 0,
  );

  return (
    <>
      <DropdownMenu placement="top-start" gutter={6}>
        <Tooltip openDelay={200} closeDelay={0} placement="top">
          <Tooltip.Trigger
            as={DropdownMenu.Trigger}
            class="icon-button"
            tabindex={-1}
            aria-label={m().common.menu}
            // The app's mark, in one ink (`icons/moon.svg`): the Mac
            // menu bar's moon, a disc with a fainter crescent.
            innerHTML={moonSvg}
          />
          <Tooltip.Portal>
            <Tooltip.Content class="tooltip-content">
              {m().common.menu}
              <Tooltip.Arrow />
            </Tooltip.Content>
          </Tooltip.Portal>
        </Tooltip>
        <DropdownMenu.Portal>
          <DropdownMenu.Content class="dropdown-menu-content">
            <Show when={!props.session.anonymous}>
              <div class="status-line menu-status">
                <span class="status-dot" data-state={status()} aria-hidden="true" />
                <span>{statusLabel()}</span>
              </div>
              <Show when={forkedNames().length > 0}>
                <div class="status-note menu-status-note" role="alert">
                  <Show when={props.docs.docs().length > 1}>
                    <div class="status-note-names">{forkedNames().join(", ")}</div>
                  </Show>
                  {m().nav.forkedNotice}
                </div>
              </Show>
              <DropdownMenu.Separator class="dropdown-menu-separator" />
            </Show>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              disabled={!canUndo()}
              onSelect={() => {
                props.docs.undo();
              }}
            >
              <span>{m().nav.undo}</span>
              <kbd class="menu-shortcut">⌘Z</kbd>
            </DropdownMenu.Item>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              disabled={!canRedo()}
              onSelect={() => {
                props.docs.redo();
              }}
            >
              <span>{m().nav.redo}</span>
              <kbd class="menu-shortcut">⌘⇧Z</kbd>
            </DropdownMenu.Item>
            <DropdownMenu.Separator class="dropdown-menu-separator" />
            <Show when={props.onNewDoc}>
              {(onNewDoc) => (
                <DropdownMenu.Item
                  class="dropdown-menu-item"
                  onSelect={() => onNewDoc()()}
                >
                  {m().nav.newDoc}
                </DropdownMenu.Item>
              )}
            </Show>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              onSelect={() => props.onOpenSettings()}
            >
              {m().nav.settings}
            </DropdownMenu.Item>
            <DropdownMenu.Separator class="dropdown-menu-separator" />
            <DropdownMenu.Item
              class="dropdown-menu-item"
              as="a"
              href="https://monoplan.app/"
              target="_blank"
              rel="noopener noreferrer"
            >
              {m().nav.website}
              <span innerHTML={externalLinkSvg} />
            </DropdownMenu.Item>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              as="a"
              href="https://monoplan.app/privacy/"
              target="_blank"
              rel="noopener noreferrer"
            >
              {m().nav.privacy}
              <span innerHTML={externalLinkSvg} />
            </DropdownMenu.Item>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              onSelect={() => props.onOpenShortcuts()}
            >
              <span>{m().shortcuts.title}</span>
              <kbd class="menu-shortcut">?</kbd>
            </DropdownMenu.Item>
            <Show when={props.session.anonymous}>
              <DropdownMenu.Item
                class="dropdown-menu-item"
                onSelect={() => setAuthOpen(true)}
              >
                {m().auth.signInOrUp}
              </DropdownMenu.Item>
            </Show>
            <Show when={!props.session.anonymous}>
              <DropdownMenu.Item
                class="dropdown-menu-item"
                onSelect={() => props.logout()}
              >
                {m().nav.logOut}
              </DropdownMenu.Item>
            </Show>
          </DropdownMenu.Content>
        </DropdownMenu.Portal>
      </DropdownMenu>
      <Show when={props.session.anonymous}>
        <AuthDialog
          open={authOpen()}
          onOpenChange={setAuthOpen}
          onSession={handleAuthSession}
        />
      </Show>
    </>
  );
}

/** The sidebar's new-list row: an icon button (the default glyph, or the
 *  picked icon) opening the same icon picker as a list's own icon, then
 *  the name field. The field takes focus on mount; Shift+Tab reaches the
 *  icon button, Enter or Space opens the picker, and picking or dismissing
 *  it hands focus back to the field. The row commits (or dismisses, when
 *  the name is empty) only when focus leaves both the row and the picker. */
function NewListForm(props: {
  name: string;
  setName: (v: string) => void;
  icon: string | undefined;
  setIcon: (v: string | undefined) => void;
  onSubmit: (e: Event) => void;
  onDismiss: () => void;
}) {
  const { m } = useAppI18n();
  let formRef!: HTMLFormElement;
  let inputRef!: HTMLInputElement;
  let pickerRef: HTMLDivElement | undefined;
  const [iconOpen, setIconOpen] = createSignal(false);
  // Set when the picker closes on a click outside it: that click is the
  // user leaving the row, so it commits instead of refocusing the field.
  let leftOutside = false;
  onSettled(() => {
    inputRef.focus();
  });
  const finish = (e: Event) => {
    if (props.name.trim()) props.onSubmit(e);
    else props.onDismiss();
  };
  return (
    <form
      ref={formRef}
      class="nav-item nav-new-list"
      onSubmit={props.onSubmit}
      // Blur commits a typed name (same as Enter) and dismisses an empty
      // row, so clicking away never strands it in entry mode. Focus moving
      // between the icon button, the field and the picker is not a blur.
      onFocusOut={(e) => {
        const next = e.relatedTarget as Node | null;
        if (iconOpen()) return;
        if (next && (formRef.contains(next) || pickerRef?.contains(next))) return;
        finish(e);
      }}
    >
      <Popover open={iconOpen()} onOpenChange={setIconOpen} placement="bottom-start" gutter={6}>
        <Popover.Trigger
          type="button"
          class="nav-item-icon nav-new-list-icon"
          tabindex={0}
          aria-label={m().workspace.listIcon}
          title={m().workspace.listIcon}
        >
          <ListIcon icon={props.icon} />
        </Popover.Trigger>
        <Popover.Portal>
          {/* The picker focuses its own grid on open; on close
              focus returns to the name field, not the trigger. */}
          <Popover.Content
            ref={pickerRef}
            class="list-icon-popover"
            onOpenAutoFocus={(e) => e.preventDefault()}
            onInteractOutside={(e) => {
              const target = e.target as Node | null;
              leftOutside = !(target && formRef.contains(target));
            }}
            onCloseAutoFocus={(e) => {
              e.preventDefault();
              if (leftOutside) {
                leftOutside = false;
                finish(e);
              } else inputRef.focus();
            }}
          >
            <IconPicker
              selected={props.icon}
              onChange={(icon, close) => {
                props.setIcon(icon || undefined);
                if (close) setIconOpen(false);
              }}
            />
          </Popover.Content>
        </Popover.Portal>
      </Popover>
      <input
        // Escape uses a native listener + stopPropagation so the
        // document-level Escape handlers (side panel close, dnd selection
        // clear) don't also fire on the same keystroke.
        ref={(el) => {
          inputRef = el;
          el.addEventListener("keydown", (e) => {
            if (e.key !== "Escape") return;
            e.preventDefault();
            e.stopPropagation();
            finish(e);
          });
        }}
        class="nav-new-list-input"
        type="text"
        placeholder={m().nav.newList}
        aria-label={m().nav.newList}
        value={props.name}
        onInput={(e) => props.setName(e.currentTarget.value)}
      />
    </form>
  );
}

export function EditableNavLabel(props: {
  name: string;
  onSave: (name: string) => void;
  class?: string;
  /** Called once on mount with a function the parent can invoke to enter
   *  rename mode (e.g. from a context-menu item). */
  registerStart?: (fn: () => void) => void;
  /** Double-click enters rename mode (default). Off where a click on the
   *  label already does something else (the main header's title menu). */
  renameOnDblClick?: boolean;
}) {
  let ref!: HTMLSpanElement;
  const [editing, setEditing] = createSignal(false);

  // While not editing, the span's text mirrors the model. While editing
  // we leave the DOM alone so the user's in-flight edits aren't clobbered
  // by reactive updates (including ones from peer renames).
  createEffect(
    () => (editing() ? null : props.name),
    (name) => {
      if (name !== null) ref.textContent = name;
    },
  );

  // Focus + select-all whenever editing flips on, regardless of whether
  // the trigger was a double-click or an external caller (context menu).
  // Microtask defers until contenteditable=true has been applied.
  createEffect(editing, (on) => {
    if (!on) return;
    queueMicrotask(() => {
      ref.focus();
      const sel = window.getSelection();
      const range = document.createRange();
      range.selectNodeContents(ref);
      sel?.removeAllRanges();
      sel?.addRange(range);
    });
  });

  const startEdit = (e?: Event) => {
    e?.preventDefault();
    e?.stopPropagation();
    if (editing()) return;
    setEditing(true);
  };

  onSettled(() => {
    props.registerStart?.(() => startEdit());
  });

  const save = () => {
    if (!editing()) return;
    const next = (ref.textContent ?? "").trim();
    setEditing(false);
    if (next !== props.name) props.onSave(next);
    else ref.textContent = props.name;
  };

  const cancel = () => {
    if (!editing()) return;
    setEditing(false);
    ref.textContent = props.name;
  };

  // Native (non-delegated) listeners, attached from the span's ref;
  // they go with the element.
  const attachListeners = (el: HTMLSpanElement): void => {
    el.addEventListener("keydown", (e: KeyboardEvent) => {
      // Native (non-delegated) so the bubble order is span → nav dnd
      // listbox; Solid's delegated `onKeyDown` would fire at document
      // level *after* the listbox's bubble handler, so Cmd+A would hit
      // the dnd's select-all before we could stop it. Same pattern as
      // the row-text editor below.
      if (!editing()) return;
      if (e.key === "Enter") {
        e.preventDefault();
        e.stopPropagation();
        save();
        return;
      }
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        cancel();
        return;
      }
      // Don't let the dnd intercept keys the contenteditable owns
      // (Cmd+A select-all, arrow caret movement, etc).
      e.stopPropagation();
    });
    el.addEventListener("paste", (e: ClipboardEvent) => {
      if (!editing()) return;
      // Strip formatting: paste plain text only, matching the row-text
      // editor — the label saves `textContent`, so pasted HTML would
      // just look styled until the rename commits.
      pasteAsPlainText(e);
    });
  };

  return (
    <span
      ref={(el) => {
        ref = el;
        attachListeners(el);
      }}
      class={props.class ?? "nav-item-label"}
      // "true" / "false", not presence: guards elsewhere match
      // `[contenteditable="true"]`.
      contenteditable={editing() ? "true" : "false"}
      onDblClick={(e) => {
        if (props.renameOnDblClick !== false) startEdit(e);
      }}
      onBlur={save}
      onClick={(e) => {
        if (editing()) e.stopPropagation();
      }}
      onPointerDown={(e) => {
        if (editing()) e.stopPropagation();
      }}
    />
  );
}
