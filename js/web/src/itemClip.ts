// Item clipboard: what a copied selection puts on the system clipboard and
// how a paste reads it back.
//
// A clipboard entry is a bag of MIME-typed payloads, not one string, so a
// single copy carries three representations and each consumer picks the
// one it understands:
//
// - `text/plain`: bare titles, one per line. This is what lands in Slack,
//   a commit message, or a text editor. Pasted back into Monoplan it still
//   works through the plain line splitter, just without the details.
//   An untitled item has no line here and no `<li>` below (the line
//   splitter drops blank lines anyway); only the structured payload
//   carries it.
//   A copy from the Done view is a log instead (`closedLogLine`): a
//   Markdown task line stamped with when the item was closed.
// - `text/html`: a real `<ul>` of titles, so rich-text apps render a list,
//   with the full structured payload stashed as a `data-monoplan`
//   attribute on the wrapper. Every browser writes and reads `text/html`
//   through both the async clipboard API and the copy / paste events, so
//   this is the portable carrier for a structured round-trip.
// - `application/x-monoplan+json`: the same payload as a first-class type.
//   Only settable on the synchronous `copy` event; Chromium and Firefox
//   round-trip it freely and Safari lets only the same origin read it
//   back, which is exactly the reader we have.
//
// Paste prefers the custom type, then the html payload, then plain lines.
// The payload carries the fields that define a clone (title, notes, the
// dates, event flag, duration, place, subtasks, workflow state) and no
// identity: no id, no timestamps. The same shape as
// `core/src/clip.rs`, which the Mac app copies and pastes through, so a
// copy in one pastes in the other; fields are additive within `v: 1`.
// `assignee` goes with the copy and is kept only by a paste into the
// doc it came from (`origin`).
// A structured paste is a duplicate into the target view. The one trace of
// where an item came from is `origin`, its doc and list, which only a
// paste into a view that owns no items (Starred) reads, to file the clone
// where its source lives instead of in the inbox.
import { type ItemView, type Place, type WorkflowState } from "./sync/store.ts";

export const ITEM_CLIP_TYPE = "application/x-monoplan+json";

/** Temporary: log every copy and paste to the console while the
 *  notes-not-copied report is being chased. */
const CLIP_DEBUG = true;

/** One copied item: the clone-defining fields of `ItemView`. */
export interface ClipItem {
  text: string;
  notes?: string;
  when?: string;
  /** The IANA zone a timed `when` is fixed to; `when` is the copying
   *  device's wall time either way. */
  whenZone?: string;
  /** The event flag (`spec/events-plan.md`); only carried with a `when`. */
  event?: boolean;
  duration?: number;
  place?: Place;
  state: WorkflowState;
  /** In order; no ids, the clone's are new. */
  subtasks?: { text: string; done?: boolean }[];
  /** The assignee's account id: only means something in `origin`'s doc. */
  assignee?: string;
  /** Where the copied item was filed. A hint, not a reference: the paste
   *  checks the doc is open and the list still exists before using it. */
  origin?: { docId: string; listId: string };
}

/** The serialised payload. Bump `v` on any incompatible shape change so an
 *  old tab's copy is dropped (falls back to plain text) instead of
 *  misread. */
export interface ItemClip {
  v: 1;
  items: ClipItem[];
}

const STATES: ReadonlySet<string> = new Set<WorkflowState>([
  "backlog",
  "todo",
  "in_progress",
  "review",
  "done",
  "cancelled",
]);

export const toClipItem = (it: ItemView): ClipItem => {
  const out: ClipItem = { text: it.text, state: it.state };
  if (it.notes) out.notes = it.notes;
  if (it.when) out.when = it.when;
  if (it.when && it.whenZone) out.whenZone = it.whenZone;
  if (it.when && it.event) out.event = true;
  if (it.when && it.duration) out.duration = it.duration;
  if (it.place) out.place = { ...it.place };
  if (it.subtasks?.length)
    out.subtasks = it.subtasks.map((s) => (s.done ? { text: s.text, done: true } : { text: s.text }));
  if (it.assignee) out.assignee = it.assignee;
  if (it.docId && it.listId)
    out.origin = { docId: it.docId, listId: it.listId };
  return out;
};

/** A pasted place, or `undefined` when the value is not one: a non-empty
 *  string label, coordinates as a finite in-range pair or not at all,
 *  optional non-empty address / ref strings. Nothing else is carried. */
const parseClipPlace = (raw: unknown): Place | undefined => {
  if (typeof raw !== "object" || raw === null) return undefined;
  const p = raw as Record<string, unknown>;
  if (typeof p.label !== "string" || !p.label.trim()) return undefined;
  const out: Place = { label: p.label };
  const hasLat = p.lat !== undefined && p.lat !== null;
  const hasLon = p.lon !== undefined && p.lon !== null;
  if (hasLat !== hasLon) return undefined;
  if (hasLat) {
    if (
      typeof p.lat !== "number" ||
      typeof p.lon !== "number" ||
      !Number.isFinite(p.lat) ||
      !Number.isFinite(p.lon) ||
      Math.abs(p.lat) > 90 ||
      Math.abs(p.lon) > 180
    )
      return undefined;
    out.lat = p.lat;
    out.lon = p.lon;
  }
  if (typeof p.address === "string" && p.address) out.address = p.address;
  if (typeof p.ref === "string" && p.ref) out.ref = p.ref;
  return out;
};

const escapeHtml = (s: string): string =>
  s
    .replace(/&/g, "&amp;")
    .replace(/"/g, "&quot;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");

const unescapeHtml = (s: string): string =>
  s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, ent: string) => {
    if (ent[0] === "#") {
      const code =
        ent[1] === "x" || ent[1] === "X"
          ? parseInt(ent.slice(2), 16)
          : parseInt(ent.slice(1), 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : m;
    }
    switch (ent.toLowerCase()) {
      case "amp":
        return "&";
      case "quot":
        return '"';
      case "lt":
        return "<";
      case "gt":
        return ">";
      case "apos":
        return "'";
      case "nbsp":
        return " ";
      default:
        return m;
    }
  });

/** The three clipboard representations of a copied block. */
export interface ClipPayloads {
  text: string;
  html: string;
  json: string;
}

const pad2 = (n: number): string => String(n).padStart(2, "0");

/** The Done view's plain-text line for a closed item: a Markdown task
 *  line carrying when it was closed, in local time, e.g.
 *  `- [x] (2026-03-07 12:34) Replace minio with rustfs`. A cancelled item
 *  is marked `[-]`, since it was closed without being done. */
export const closedLogLine = (it: {
  text: string;
  state: WorkflowState;
  lifecycleAt: number;
}): string => {
  const d = new Date(it.lifecycleAt);
  const stamp =
    `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ` +
    `${pad2(d.getHours())}:${pad2(d.getMinutes())}`;
  // An untitled item's line ends at the stamp.
  return `- [${it.state === "cancelled" ? "-" : "x"}] (${stamp}) ${it.text}`.trimEnd();
};

/** `lines`, when given, replaces the bare titles as the plain-text
 *  representation (one per item); html and json are unaffected. */
export const renderClip = (
  items: readonly ClipItem[],
  lines?: readonly string[],
): ClipPayloads => {
  const clip: ItemClip = { v: 1, items: [...items] };
  const json = JSON.stringify(clip);
  const titled = items.filter((it) => it.text !== "");
  const text = (lines ?? titled.map((it) => it.text)).join("\n");
  const html =
    `<ul data-monoplan="${escapeHtml(json)}">` +
    titled.map((it) => `<li>${escapeHtml(it.text)}</li>`).join("") +
    `</ul>`;
  return { text, html, json };
};

const parseClip = (raw: string): ClipItem[] | null => {
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (typeof parsed !== "object" || parsed === null) return null;
  const clip = parsed as Partial<ItemClip>;
  if (clip.v !== 1 || !Array.isArray(clip.items)) return null;
  const items: ClipItem[] = [];
  for (const entry of clip.items as unknown[]) {
    if (typeof entry !== "object" || entry === null) return null;
    const e = entry as Record<string, unknown>;
    if (typeof e.text !== "string") return null;
    const item: ClipItem = {
      text: e.text,
      state:
        typeof e.state === "string" && STATES.has(e.state)
          ? (e.state as WorkflowState)
          : "backlog",
    };
    if (typeof e.notes === "string" && e.notes) item.notes = e.notes;
    if (typeof e.when === "string" && e.when) item.when = e.when;
    if (item.when && typeof e.whenZone === "string" && e.whenZone) item.whenZone = e.whenZone;
    if (item.when && e.event === true) item.event = true;
    if (
      item.when &&
      typeof e.duration === "number" &&
      Number.isInteger(e.duration) &&
      e.duration > 0
    )
      item.duration = e.duration;
    const place = parseClipPlace(e.place);
    if (place) item.place = place;
    if (Array.isArray(e.subtasks)) {
      const subs: { text: string; done?: boolean }[] = [];
      for (const s of e.subtasks as unknown[]) {
        if (typeof s !== "object" || s === null) continue;
        const r = s as Record<string, unknown>;
        if (typeof r.text !== "string") continue;
        subs.push(r.done === true ? { text: r.text, done: true } : { text: r.text });
      }
      if (subs.length) item.subtasks = subs;
    }
    if (typeof e.assignee === "string" && e.assignee) item.assignee = e.assignee;
    const origin = e.origin as Record<string, unknown> | null | undefined;
    if (
      typeof origin === "object" &&
      origin !== null &&
      typeof origin.docId === "string" &&
      origin.docId &&
      typeof origin.listId === "string" &&
      origin.listId
    )
      item.origin = { docId: origin.docId, listId: origin.listId };
    items.push(item);
  }
  return items;
};

/** Pull the structured payload back out of a `text/html` clipboard
 *  string. Regex rather than DOMParser: the writer is ours, so the
 *  attribute shape is known, and this keeps the reader DOM-free. Browser
 *  sanitisers re-serialise attributes but keep the standard entity
 *  escapes, which `unescapeHtml` reverses. */
export const clipFromHtml = (html: string): ClipItem[] | null => {
  const m = /data-monoplan="([^"]*)"/.exec(html);
  if (!m) return null;
  return parseClip(unescapeHtml(m[1]));
};

/** Read a paste: the custom type first, then the html payload. `null`
 *  means no structured payload; fall back to plain lines. */
export const readClip = (dt: DataTransfer | null): ClipItem[] | null => {
  if (!dt) return null;
  const items = readClipInner(dt);
  if (CLIP_DEBUG) {
    const trunc = (s: string) => (s.length > 3000 ? `${s.slice(0, 3000)}…` : s);
    console.log("[clip] paste", {
      types: [...dt.types],
      custom: trunc(dt.getData(ITEM_CLIP_TYPE)),
      html: trunc(dt.getData("text/html")),
      text: trunc(dt.getData("text/plain")),
      parsed: items,
    });
  }
  return items;
};

const readClipInner = (dt: DataTransfer): ClipItem[] | null => {
  const custom = dt.getData(ITEM_CLIP_TYPE);
  if (custom) {
    const items = parseClip(custom);
    if (items) return items;
  }
  const html = dt.getData("text/html");
  if (html) return clipFromHtml(html);
  return null;
};

/** Write a copied block. Given the `copy` event's `DataTransfer`, set all
 *  three types synchronously (the caller must `preventDefault`). Without
 *  one (a context menu, the command palette) go through the async API
 *  with the two standard types; the html payload still carries the
 *  structure. Falls back to plain text where `ClipboardItem` is missing. */
export const writeClip = (
  items: readonly ClipItem[],
  dt?: DataTransfer | null,
  lines?: readonly string[],
): void => {
  const p = renderClip(items, lines);
  if (dt) {
    dt.setData("text/plain", p.text);
    dt.setData("text/html", p.html);
    dt.setData(ITEM_CLIP_TYPE, p.json);
    if (CLIP_DEBUG)
      console.log("[clip] wrote via copy event", { types: [...dt.types], ...p });
    return;
  }
  if (typeof ClipboardItem === "undefined" || !navigator.clipboard.write) {
    if (CLIP_DEBUG) console.log("[clip] wrote via writeText (no ClipboardItem)", p);
    void navigator.clipboard.writeText(p.text);
    return;
  }
  if (CLIP_DEBUG) console.log("[clip] writing via async ClipboardItem", p);
  // No plain text at all (every item untitled): leave the type out, an
  // empty blob is not a write every browser takes.
  const entry = new ClipboardItem({
    ...(p.text ? { "text/plain": new Blob([p.text], { type: "text/plain" }) } : {}),
    "text/html": new Blob([p.html], { type: "text/html" }),
  });
  navigator.clipboard.write([entry]).catch(() => {
    void navigator.clipboard.writeText(p.text);
  });
};
