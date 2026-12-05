// Fragment URLs for items, lists and the built-in views (`spec/urls.md`).
//
// The whole address lives in the hash so the server never sees an item
// or list id (ids only ever exist inside encrypted update blobs) and no
// server route is needed. The grammar is a single self-describing
// token, safe to paste into a shell or a chat:
//
//   "#item_" id | "#cal_" id | "#list_" id | "#inbox"
//   | "#focus" | "#cal" | "#assigned" | "#done" | "#bin" | "#menu"
//   id  = [0-9a-f]{32}
//
// `#cal` is the calendar, on whichever lens the device last chose
// (agenda or week grid, `calendarLens.ts`): the lens is a preference,
// not part of the address, so both lenses show `#cal`.
//
// `#cal_<id>` is the calendar anchored on an item: the same item as
// `#item_<id>`, opened over the calendar instead of its home list, on
// whichever lens the device last chose (agenda or week grid,
// `calendarLens.ts`). The address bar shows it while an item is open
// over either lens, so a reload lands back there. A copied item link is
// always the plain `#item_<id>`.
//
// One more token is not a route: "#invite_" secret (secret = [0-9a-f]{64})
// is a sharing link (`spec/sharing-plan.md` §Invites). `parseHash` does
// not return it; `parseInviteHash` does, and the app consumes and strips
// it before the router ever runs (`invite.ts`), so the secret is never
// mirrored back into the address bar or history.
//
// An item URL names only the item: the list and doc are looked up
// client-side across every open doc, so a link keeps working after the
// item moves. A user list's id is unique across docs too, so `#list_`
// carries no doc either.
//
// `#inbox` is the combined Inbox, every workspace's queue as one
// (`spec/inbox-plan.md` "One Inbox"). Its workspace filter is a device
// preference, not part of the address, and no URL names one doc's Inbox.

import type { ViewKey } from "./prefs.ts";

export type Route =
  | { kind: "view"; view: ViewKey }
  /** `#cal`: the calendar, its lens left to the router (the device's
   *  preference, or the lens already on screen). */
  | { kind: "cal" }
  /** `cal` opens the item over the calendar instead of its home
   *  (`#cal_<id>`). Absent for a plain item link. */
  | { kind: "item"; id: string; cal?: true };

const ID_RE = /^[0-9a-f]{32}$/;

/** Parse a `location.hash` (with or without the leading `#`). Returns
 *  null for an empty or unrecognised hash; callers leave their state
 *  alone in that case. */
export function parseHash(hash: string): Route | null {
  const token = hash.startsWith("#") ? hash.slice(1) : hash;
  if (!token) return null;
  switch (token) {
    case "inbox":
    case "list_inbox":
      return { kind: "view", view: { kind: "list", id: "inbox" } };
    // The reserved `events` list has no view of its own: the calendar
    // is its home (`spec/events-plan.md`).
    case "list_events":
    case "cal":
      return { kind: "cal" };
    case "focus":
    case "assigned":
    case "done":
    case "bin":
      return { kind: "view", view: { kind: token } };
  }
  if (token.startsWith("item_")) {
    const id = token.slice("item_".length);
    return ID_RE.test(id) ? { kind: "item", id } : null;
  }
  // The calendar anchored on an item.
  if (token.startsWith("cal_")) {
    const id = token.slice("cal_".length);
    return ID_RE.test(id) ? { kind: "item", id, cal: true } : null;
  }
  if (token.startsWith("list_")) {
    const id = token.slice("list_".length);
    return ID_RE.test(id) ? { kind: "view", view: { kind: "list", id } } : null;
  }
  return null;
}

const INVITE_SECRET_RE = /^[0-9a-f]{64}$/;

/** The 64-char hex secret of a sharing link hash (`#invite_<secret>`),
 *  or null for anything else. */
export function parseInviteHash(hash: string): string | null {
  const token = hash.startsWith("#") ? hash.slice(1) : hash;
  if (!token.startsWith("invite_")) return null;
  const secret = token.slice("invite_".length);
  return INVITE_SECRET_RE.test(secret) ? secret : null;
}

export function inviteHash(secretHex: string): string {
  return `#invite_${secretHex}`;
}

/** The sharing link to hand out: the app's base plus the secret in the
 *  fragment, which the browser never sends to the server. */
export function inviteUrl(secretHex: string, base: string = appBase()): string {
  return base + inviteHash(secretHex);
}

/** Canonical hash (leading `#` included) for a view. A list view with
 *  no `docId` is a Home list; the Inbox is plain `#inbox`, the combined
 *  Inbox, whatever its filter. */
export function viewHash(view: ViewKey): string {
  if (view.kind === "upcoming" || view.kind === "calendar") return "#cal";
  if (view.kind !== "list") return `#${view.kind}`;
  if (view.id !== "inbox") return `#list_${view.id}`;
  return "#inbox";
}

/** Canonical hash for an item. */
export function itemHash(id: string): string {
  return `#item_${id}`;
}

/** Hash for an item opened over the calendar rather than its home list
 *  (`#cal_<id>`). */
export function calItemHash(id: string): string {
  return `#cal_${id}`;
}

/** True when `hash` names `id` in either item form, so the address bar
 *  mirror can tell the other form of the open item from a stale hash. */
export function namesItem(hash: string, id: string): boolean {
  const r = parseHash(hash);
  return r?.kind === "item" && r.id === id;
}

/** The hash the address bar should show for a given workspace state: an
 *  open item wins over the view behind it. Over either calendar lens it
 *  is `#cal_<id>`, so a reload reopens the item there rather than in
 *  its home list. */
export function stateHash(view: ViewKey, openItemId: string | null): string {
  if (openItemId === null) return viewHash(view);
  if (view.kind === "upcoming" || view.kind === "calendar") return calItemHash(openItemId);
  return itemHash(openItemId);
}

/** Origin + path of the running app, the base every shareable URL is
 *  built on. The hash is the only part that varies. */
export function appBase(): string {
  return `${location.origin}${location.pathname}`;
}

export function itemUrl(id: string): string {
  return appBase() + itemHash(id);
}

export function listUrl(id: string, docId?: string): string {
  return appBase() + viewHash(docId === undefined ? { kind: "list", id } : { kind: "list", id, docId });
}

/** If `href` is one of this app's own URLs (same origin and path) with a
 *  recognised hash, the route it names; else null. Used by the note
 *  linkifier to turn pasted item links into in-app jumps. */
export function parseInternalUrl(href: string, base: string = appBase()): Route | null {
  let u: URL;
  try {
    u = new URL(href);
  } catch {
    return null;
  }
  if (`${u.origin}${u.pathname}` !== base) return null;
  return parseHash(u.hash);
}
