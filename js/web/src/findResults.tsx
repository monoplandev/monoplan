// The Find palette's machinery (FindPalette.tsx), a thin view over the
// local SearchEngine (spec/search.md): the debounced query, the
// result-set policy (built-in view synthesis, the empty-query default
// menu, lists floated above items) and the row's leading-glyph anatomy.
// The palette itself holds only its interaction model.

import { createEffect, createMemo, createSignal, Show } from "solid-js";
import type { DocsLayer } from "./sync/docs.ts";
import { matchesName, type SearchResult } from "./search.ts";
import { useAppI18n } from "./i18n.tsx";
import archiveSvg from "./icons/archive.svg?raw";
import calendarSvg from "./icons/calendar.svg?raw";
import checkCircledSvg from "./icons/check-circled.svg?raw";
import crumpledPaperSvg from "./icons/trash.svg?raw";
import starSvg from "./icons/star.svg?raw";
import personSvg from "./icons/person.svg?raw";
import fileSvg from "./icons/file.svg?raw";
import usersSvg from "./icons/users.svg?raw";
import { CheckSlot } from "./TaskCheck.tsx";

// The built-in views (Focus / Upcoming / Done / Bin / Inbox) aren't
// `ListMeta` rows, so the search engine never indexes them
// (spec/search.md "Palette-level entries"). The surfaces synthesize them:
// present in the default (empty-query) menu, and name-matched into query
// results so "foc" finds Focus the way it finds a user list. Bin follows
// the sidebar's rule and only exists while it holds items.
export type ViewResultId = "focus" | "inbox" | "upcoming" | "assigned" | "done" | "bin";
export interface ViewResult {
  kind: "view";
  id: ViewResultId;
  title: string;
}
export type FindResult = SearchResult | ViewResult;

// Fixed nav icons, mirrored so a built-in reads the same here as in the
// sidebar.
const VIEW_ICONS: Record<ViewResultId, string> = {
  focus: starSvg,
  inbox: archiveSvg,
  upcoming: calendarSvg,
  assigned: personSvg,
  done: checkCircledSvg,
  bin: crumpledPaperSvg,
};

/** Query state + result set for a Find surface. `setInput` feeds the
 *  debounced filter; `reset` clears both at once so a reopen never
 *  flashes the previous query's results. Search fans out over every
 *  open doc (each has its own index, `spec/search.md`) and merge-ranks
 *  by score; every result is stamped with its doc. */
export function createFindState(docs: DocsLayer, assignedShown: () => boolean) {
  const { m } = useAppI18n();
  const [input, setInput] = createSignal("");
  const [filter, setFilter] = createSignal("");

  // Debounced search. Sub-frame human latency tolerance — keeps us off
  // the tokenize/postings hot path on every keystroke without an
  // observable input lag.
  createEffect(
    () => input().trim(),
    (value) => {
      const timer = window.setTimeout(() => setFilter(value), 100);
      return () => window.clearTimeout(timer);
    },
  );

  // Localized labels re-derive when the language changes. Inbox leads:
  // the one Inbox spans every workspace (`spec/inbox-plan.md` "One
  // Inbox"), so it is a view like the rest, not the head of one
  // workspace's lists. The others follow in sidebar order (Bin only
  // while non-empty, as in the nav).
  const builtinViews = (): ViewResult[] => [
    { kind: "view", id: "inbox", title: m().nav.inbox },
    // The Calendar entry, as in the sidebar: opens the last-chosen lens.
    { kind: "view", id: "upcoming", title: m().nav.upcoming },
    // Assigned follows the sidebar too: only while something is assigned.
    ...(assignedShown()
      ? [{ kind: "view", id: "assigned", title: m().nav.assigned } as ViewResult]
      : []),
    { kind: "view", id: "focus", title: m().nav.focus },
    { kind: "view", id: "done", title: m().nav.done },
    ...(docs.binCount() > 0
      ? [{ kind: "view", id: "bin", title: m().nav.bin } as ViewResult]
      : []),
  ];

  // Re-run on every doc version bump too, so a peer or local mutation
  // while the surface is open updates the visible result set.
  const items = createMemo((): FindResult[] => {
    const q = filter();
    docs.version();
    if (!q) {
      // Default menu: the built-in views then every active list of every
      // doc, in nav order (Home first) — the surface doubles as a
      // jump-to-view switcher before the user types anything. Archived
      // lists stay reachable by query only. The one Inbox is the
      // built-in entry; no workspace has a row for its own.
      const lists: SearchResult[] = [];
      for (const d of docs.docs()) {
        const st = d.app.state;
        for (const id of st.listsOrder) {
          const l = st.listsById[id];
          if (!l || l.archivedAt != null) continue;
          lists.push({ id: l.id, kind: "list", title: l.name, docId: d.docId, score: 0 });
        }
      }
      return [...builtinViews(), ...lists];
    }
    // Built-ins match by name like a list result would (shared tokenizer
    // semantics via matchesName) and sit above everything — they're the
    // pinned nav entries.
    const views = builtinViews().filter((v) => matchesName(v.title, q));
    // Fan out: every doc's index, merged by score (stable, so ties keep
    // doc order, Home first).
    const results: SearchResult[] = [];
    for (const d of docs.docs()) {
      for (const r of d.app.search.query(q, 50)) {
        results.push({ ...r, docId: d.docId });
      }
    }
    results.sort((a, b) => b.score - a.score);
    // Float list results above items, preserving each group's relevance
    // order (Array.sort is stable). The surface owns this presentation
    // tweak — the engine's ranking is left untouched.
    const sorted = results
      .slice()
      .sort((a, b) => (a.kind === "list" ? 0 : 1) - (b.kind === "list" ? 0 : 1));
    return [...views, ...sorted];
  });

  const reset = () => {
    setInput("");
    setFilter("");
  };

  return { input, setInput, reset, items };
}

/** Display name of the list an item lives in, for the right-hand
 *  column. The reserved `inbox` and `events` lists aren't `ListMeta`
 *  rows — they always render the localized built-in labels. Lists
 *  themselves get no label. Returns "" when there's nothing to show. */
export function findResultListLabel(
  docs: DocsLayer,
  builtin: { inbox: string; upcoming: string },
  item: FindResult,
): string {
  if (item.kind !== "item") return "";
  const listId = item.listId;
  if (!listId) return "";
  // No list and a date: it lives on the calendar, not in Inbox.
  if (listId === "inbox") {
    return docs.getItem(item.id)?.when ? builtin.upcoming : builtin.inbox;
  }
  return docs.listOf(item.docId ?? docs.homeDocId, listId)?.name ?? "";
}

/** Whether a result denotes, or lives in, an archived list
 *  (`spec/data-model.md` "Archived lists"). Archived lists stay indexed
 *  and keep labelling their items, so both surfaces flag the row: a
 *  list result that is itself archived, or an item whose owning list
 *  is. Built-in views and the reserved `inbox` can't be archived. */
export function findResultArchived(docs: DocsLayer, item: FindResult): boolean {
  if (item.kind === "view") return false;
  const listId = item.kind === "list" ? item.id : item.listId;
  if (!listId) return false;
  return docs.listOf(item.docId ?? docs.homeDocId, listId)?.archivedAt != null;
}

/** Lifecycle of an item result ("" for other kinds) — union-safe access
 *  for the binned strike-through and the done checkbox mirror. */
export function findResultLifecycle(item: FindResult): string {
  return item.kind === "item" ? item.lifecycle ?? "" : "";
}

/** A result row's body: leading glyph slot, title, owning-list column.
 *  Purely presentational — the surface supplies the wrapping element and
 *  whatever selection / current-view state it has. The slot is always
 *  rendered so titles stay aligned across mixed result kinds: a checkbox
 *  mirror for items, the list's icon for lists, the fixed nav icon for
 *  built-in views. `hideDoc` drops the trailing workspace column for a
 *  surface that already groups rows under their workspace's heading. */
export function FindResultBody(props: {
  docs: DocsLayer;
  item: FindResult;
  hideDoc?: boolean;
}) {
  const { m } = useAppI18n();
  const lifecycle = () => findResultLifecycle(props.item);
  // Chosen icon for a list result (a literal emoji grapheme), or
  // undefined when unset — falls back to the default file glyph,
  // mirroring the nav.
  const listIcon = (): string | undefined =>
    props.item.kind === "list"
      ? props.docs.listOf(props.item.docId ?? props.docs.homeDocId, props.item.id)?.icon
      : undefined;
  const viewIcon = (): string | undefined =>
    props.item.kind === "view" ? VIEW_ICONS[props.item.id] : undefined;
  const listLabel = () => findResultListLabel(props.docs, m().nav, props.item);
  // Which doc a non-Home result lives in, as a trailing column.
  const docLabel = (): string => {
    if (props.hideDoc) return "";
    const docId = props.item.kind === "view" ? undefined : props.item.docId;
    if (!docId || docId === props.docs.homeDocId) return "";
    return props.docs.appOf(docId)?.state.settings.docName ?? m().nav.untitledDoc;
  };
  const archived = () => findResultArchived(props.docs, props.item);
  return (
    <>
      <Show
        when={props.item.kind !== "item"}
        fallback={
          <CheckSlot>
            <span
              class="task-check palette__item-check"
              data-kind={props.item.kind}
              data-checked={
                lifecycle() === "done" || lifecycle() === "cancelled" ? "" : undefined
              }
              data-cancelled={lifecycle() === "cancelled" ? "" : undefined}
              aria-hidden="true"
            />
          </CheckSlot>
        }
      >
        <Show
          when={viewIcon()}
          fallback={
            <Show
              when={listIcon()}
              fallback={
                <span
                  class="palette__item-icon"
                  innerHTML={fileSvg}
                  aria-hidden="true"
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
          }
        >
          {(svg) => (
            <span class="palette__item-icon" innerHTML={svg()} aria-hidden="true" />
          )}
        </Show>
      </Show>
      {/* An item result can have no title (matched on its notes). */}
      <span
        class="palette__item-name"
        data-untitled={props.item.title ? undefined : ""}
      >
        {props.item.title || m().workspace.untitled}
      </span>
      {/* Archived marker sits between the title and the owning-list
          column: "Task … Archived Work" for an item, "Work … Archived"
          for the list itself. Plain .badge, like the row badges. */}
      <Show when={archived()}>
        <span class="badge">{m().nav.archived}</span>
      </Show>
      <Show when={listLabel()}>
        {(label) => <span class="palette__item-list">{label()}</span>}
      </Show>
      {/* Workspace column: every non-Home doc is a shared workspace, so
          it carries the people glyph ahead of its name, the same marker
          the nav heading, row badges and agenda use. */}
      <Show when={docLabel()}>
        {(label) => (
          <span class="palette__item-list palette__item-doc" title={label()}>
            <span class="palette__item-doc-icon" aria-hidden="true" innerHTML={usersSvg} />
            <span class="palette__item-doc-name">{label()}</span>
          </span>
        )}
      </Show>
    </>
  );
}
