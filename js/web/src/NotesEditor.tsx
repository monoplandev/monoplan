// The notes editor's view (spec/notes-plan.md §4): CodeMirror 6 over the
// Markdown, drawn formatted with its marks never shown, a toolbar over a
// selection, the link box and the `/` menu. What the keys do is the
// core's rules (`notesState.ts`). The bridge to the core's text stays
// with the task surface (`TaskDialog.tsx`), which drives the editor
// through `NotesEditorApi`.
//
// The browser's own selection and caret are used, none of CodeMirror's
// drawn ones.

import { historyKeymap, standardKeymap } from "@codemirror/commands";
import { type ChangeSet, EditorSelection, type EditorState, Prec, type Range } from "@codemirror/state";
import {
  type Command as ViewCommand,
  Decoration,
  type DecorationSet,
  EditorView,
  keymap,
  placeholder,
  WidgetType,
} from "@codemirror/view";
import {
  notesAddress,
  notesHtml,
  notesLinkAround,
  notesMarkdown,
  notesSlashFilter,
  notesSlashMatches,
  notesSlashOpens,
  notesStep,
} from "@monoplan/core/wasm";
import { createEffect, createSignal, For, onCleanup, onSettled, Show } from "solid-js";
import { ConfirmDialog } from "./ConfirmDialog.tsx";
import { DropdownMenu } from "./DropdownMenu.tsx";
import { formatFileSize } from "./fileFormat.ts";
import { fileErrorKind, fileErrorText, saveBytes } from "./fileSave.ts";
import { useAppI18n } from "./i18n.tsx";
import { findUrls } from "./linkify.ts";
import { drawnImage, type ImageSize, loadImage, prepareImage } from "./notesImages.ts";
import {
  changeFiles,
  type FileRow,
  FileRowWidget,
  filesIn,
  type ImageLook,
  ImageWidget,
  landSpec,
  type Upload,
  uploadsField,
} from "./notesFiles.ts";
import {
  caretPlace,
  fileCaretPlace,
  fileEnd,
  type Command,
  commandSpec,
  composedSpec,
  forgetHistory,
  type InlineName,
  isList,
  isStyled,
  LINE_KINDS,
  lineAt,
  type LineKind,
  linesField,
  marksOf,
  type NotesFile,
  type NotesLine,
  notesState,
  notesText,
  passedOnlyMarks,
  pickKindSpec,
  remote,
  remoteSpec,
  settled,
  type Stretch,
  tickSpec,
  toggleSpec,
} from "./notesState.ts";
import type { ItemFile } from "./sync/store.ts";
import { checkElement } from "./TaskCheck.tsx";
import { parseInternalUrl } from "./url.ts";
import checkCircledSvg from "./icons/check-circled.svg?raw";
import fileSvg from "./icons/file.svg?raw";
import link2Svg from "./icons/link-2.svg?raw";
import listDotsSvg from "./icons/list-dots.svg?raw";
import listNumberSvg from "./icons/list-number.svg?raw";

/** What the task surface drives the editor through. */
export type NotesEditorApi = {
  /** Show another item's notes: nothing sent, Undo emptied. */
  load(text: string): void;
  text(): string;
  /** Put a change made elsewhere in, the caret carried along. */
  show(changes: ChangeSet): void;
  isComposing(): boolean;
  hasFocus(): boolean;
  focusStart(): void;
};

/** The files side of the editor (spec/notes-plan.md §5). */
export type NotesFilesHost = {
  /** False on a signed-out session: files show, none can be added. */
  canAttach: boolean;
  /** A file of the doc by the id a line names. */
  find(id: string): ItemFile | undefined;
  /** What uploads a file and attaches it to the doc of the item open
   *  now, a capture made one by it; the file's id once the doc has it. `image`: its
   *  size, when it is a picture that is drawn. */
  attacher(): ((file: File, image?: ImageSize) => Promise<string>) | null;
  read(id: string): Promise<Uint8Array>;
  /** Delete a file of the doc for good: the bytes go and no undo brings
   *  them back. */
  remove(id: string): void;
  /** Tracked: the files known, for the rows to be drawn again. */
  changed(): unknown;
};

// ---------- the look ----------

// A list line's marker, drawn in place of its marks.
class Marker extends WidgetType {
  constructor(readonly kind: LineKind) {
    super();
  }
  eq(other: Marker): boolean {
    return (
      this.kind.type === other.kind.type &&
      ("value" in this.kind ? this.kind.value : null) ===
        ("value" in other.kind ? other.kind.value : null)
    );
  }
  toDOM(): HTMLElement {
    const { kind } = this;
    const el = document.createElement("span");
    el.className = "notes-marker";
    if (kind.type === "check") {
      el.classList.add("notes-check");
      el.setAttribute("role", "checkbox");
      el.setAttribute("aria-checked", String(kind.value));
      el.append(checkElement(kind.value));
    } else {
      el.textContent = kind.type === "number" ? `${kind.value}.` : "\u2022";
    }
    return el;
  }
  // The editor's own handlers see a press on it (the box ticks).
  ignoreEvent(): boolean {
    return false;
  }
}

const hidden = Decoration.replace({});

function lineClass(line: NotesLine, before: NotesLine | undefined): string {
  const { kind } = line;
  const names = ["notes-line"];
  if (kind.type === "heading") names.push(`notes-h${kind.value}`);
  if (isList(kind)) names.push("notes-item");
  if (kind.type === "check") names.push("notes-check-item");
  if (kind.type === "check" && kind.value) names.push("notes-done");
  if (before && kind.type === "heading") names.push("notes-gap-wide");
  else if (before && !(isList(kind) && isList(before.kind))) names.push("notes-gap");
  return names.join(" ");
}

type FileRows = {
  named(file: NotesFile): FileRow;
  /** The picture the file is drawn as; null for one drawn as a card. */
  image(file: NotesFile): ImageLook | null;
  upload(upload: Upload): FileRow;
};

function decorate(state: EditorState, rows: FileRows): DecorationSet {
  const out: Range<Decoration>[] = [];
  const { lines } = state.field(linesField);
  lines.forEach((line, i) => {
    const { kind, prefix, range, spans } = line;
    out.push(
      Decoration.line({
        class: lineClass(line, lines[i - 1]),
        attributes: isList(kind) ? { style: `--notes-indent: ${line.indent}` } : undefined,
      }).range(range.start),
    );
    if (line.file) {
      const image = rows.image(line.file);
      const widget = image ? new ImageWidget(image) : new FileRowWidget(rows.named(line.file));
      out.push(Decoration.replace({ widget }).range(range.start, range.end));
      return;
    }
    for (const mark of marksOf(line)) {
      const look = mark === prefix && isList(kind) ? Decoration.replace({ widget: new Marker(kind) }) : hidden;
      out.push(look.range(mark.start, mark.end));
    }
    for (const { style, open, close } of spans) {
      if (open.end === close.start) continue;
      const look =
        style.type === "link"
          ? Decoration.mark({ class: "notes-link", attributes: { "data-href": style.url ?? "" } })
          : Decoration.mark({ class: `notes-${style.type}` });
      out.push(look.range(open.end, close.start));
    }
    // An address in the text opens as a link does, and reads as text.
    for (const url of findUrls(state.sliceDoc(range.start, range.end))) {
      const start = range.start + url.start;
      let end = range.start + url.end;
      if (spans.some((s) => /link|code/.test(s.style.type) && s.open.start < end && start < s.close.end)) {
        continue;
      }
      for (const m of marksOf(line)) if (m.start > start && m.start < end) end = m.start;
      const href = state.sliceDoc(start, end);
      out.push(Decoration.mark({ class: "notes-url", attributes: { "data-href": href } }).range(start, end));
    }
  });
  for (const upload of state.field(uploadsField).uploads) {
    const widget = new FileRowWidget(rows.upload(upload));
    const at = state.doc.lineAt(upload.pos).to;
    out.push(Decoration.widget({ widget, side: 1, block: true }).range(at));
  }
  return Decoration.set(out, true);
}

/** The files' lines the selection is on: their cards are outlined, and
 *  a caret there is not shown (`.notes-file-selected`). After the file
 *  that ends the notes a caret is drawn on a line under the card
 *  instead (`.notes-file-end`): the text has no line there. */
function selectedFiles(state: EditorState): DecorationSet {
  const { from, to, empty } = state.selection.main;
  const out: Range<Decoration>[] = [];
  for (const { file, range } of state.field(linesField).lines) {
    if (!file) continue;
    if (empty && fileEnd(state, from)) {
      if (from === range.end) out.push(endFile.range(range.start));
      continue;
    }
    const on = empty ? from >= range.start && from <= range.end : from < range.end && to > range.start;
    if (on) out.push(selectedFile.range(range.start));
  }
  return Decoration.set(out);
}

const selectedFile = Decoration.line({ class: "notes-file-selected" });
const endFile = Decoration.line({ class: "notes-file-end" });

// ---------- the keys ----------

const run =
  (command: Command, always = false): ViewCommand =>
  (view) => {
    const spec = commandSpec(view.state, command);
    if (spec) view.dispatch(spec);
    return spec !== null || always;
  };

// ← and →: one character of what is seen.
const step =
  (forward: boolean, extend: boolean): ViewCommand =>
  (view) => {
    const { main } = view.state.selection;
    if (!extend && !main.empty) return false;
    let to = notesStep(notesText(view.state), main.head, forward, extend);
    // A file is stepped onto and off whole (`fileCaretPlace`): onto its
    // end going on, past it to the line before going back.
    if (!extend) {
      const placed = fileCaretPlace(view.state, to);
      if (placed !== to) to = forward ? placed : to - 1;
    }
    view.dispatch({
      selection: { anchor: extend ? main.anchor : to, head: to },
      annotations: settled.of(true),
      scrollIntoView: true,
      userEvent: "select",
    });
    return true;
  };

// Where a move by words from the caret ends: on past marks, which are
// words of their own to CodeMirror.
function wordFrom(view: EditorView, forward: boolean): number {
  let at = view.state.selection.main.head;
  if (lineAt(view.state, at).file) return notesStep(notesText(view.state), at, forward, true);
  for (;;) {
    const next = view.moveByGroup(EditorSelection.cursor(at), forward).head;
    if (next === at) return at;
    const only = passedOnlyMarks(view.state, Math.min(at, next), Math.max(at, next));
    at = next;
    if (!only) return at;
  }
}

const word =
  (forward: boolean, extend: boolean): ViewCommand =>
  (view) => {
    const head = wordFrom(view, forward);
    view.dispatch({
      selection: { anchor: extend ? view.state.selection.main.anchor : head, head },
      scrollIntoView: true,
      userEvent: "select",
    });
    return true;
  };

// Backspace and Delete by a word or to the line's end; at a line's edge
// they join the lines, as the plain keys do.
const deleteBy =
  (forward: boolean, reach: "word" | "line"): ViewCommand =>
  (view) => {
    const { main } = view.state.selection;
    const plain = run({ type: forward ? "delete" : "backspace" }, true);
    const line = lineAt(view.state, main.head);
    const text = notesText(view.state);
    const next = notesStep(text, main.head, forward, true);
    if (!main.empty || next < line.range.start || next > line.range.end || next === main.head) {
      return plain(view);
    }
    const to =
      reach === "word"
        ? wordFrom(view, forward)
        : view.moveToLineBoundary(main, forward).head;
    const start = Math.max(line.prefix.end, Math.min(main.head, to));
    const end = Math.min(line.range.end, Math.max(main.head, to));
    if (start >= end) return plain(view);
    const spec = commandSpec(view.state, { type: "remove" }, { start, end });
    if (spec) view.dispatch(spec);
    return true;
  };

const nothing: ViewCommand = () => true;

// Backspace and Delete. On a file's card either takes the card out,
// whichever side of it the caret is kept on.
const removeKey =
  (forward: boolean): ViewCommand =>
  (view) => {
    const { main } = view.state.selection;
    const onFile = main.empty && lineAt(view.state, main.head).file !== undefined;
    // After the file that ends the notes nothing is selected: Backspace
    // goes back onto the card, and there is nothing on for Delete.
    if (main.empty && fileEnd(view.state, main.head)) {
      if (!forward) {
        view.dispatch({
          selection: { anchor: view.state.doc.lineAt(main.head).from },
          annotations: settled.of(true),
          userEvent: "select",
        });
      }
      return true;
    }
    const before = main.head === view.state.doc.lineAt(main.head).from;
    const type = onFile ? (before ? "delete" : "backspace") : forward ? "delete" : "backspace";
    return run({ type }, true)(view);
  };

const keys = Prec.high(
  keymap.of([
    { key: "ArrowLeft", run: step(false, false), shift: step(false, true) },
    { key: "ArrowRight", run: step(true, false), shift: step(true, true) },
    { key: "Mod-ArrowLeft", mac: "Alt-ArrowLeft", run: word(false, false), shift: word(false, true) },
    { key: "Mod-ArrowRight", mac: "Alt-ArrowRight", run: word(true, false), shift: word(true, true) },
    { mac: "Ctrl-b", run: step(false, false), shift: step(false, true) },
    { mac: "Ctrl-f", run: step(true, false), shift: step(true, true) },
    { key: "Enter", run: run({ type: "newline" }, true) },
    { key: "Shift-Enter", run: run({ type: "lineBreak" }, true) },
    // Outside a list Tab moves on to the next field.
    { key: "Tab", run: run({ type: "indent" }) },
    { key: "Shift-Tab", run: run({ type: "outdent" }) },
    { key: "Backspace", run: removeKey(false) },
    { key: "Shift-Backspace", run: removeKey(false) },
    { key: "Delete", run: removeKey(true) },
    { key: "Mod-Backspace", mac: "Alt-Backspace", run: deleteBy(false, "word") },
    { key: "Mod-Delete", mac: "Alt-Delete", run: deleteBy(true, "word") },
    { mac: "Mod-Backspace", run: deleteBy(false, "line") },
    { mac: "Mod-Delete", run: deleteBy(true, "line") },
    { mac: "Ctrl-h", run: run({ type: "backspace" }, true) },
    { mac: "Ctrl-d", run: run({ type: "delete" }, true) },
    { mac: "Ctrl-k", run: deleteBy(true, "line") },
    { mac: "Ctrl-Alt-h", run: deleteBy(false, "word") },
    // CodeMirror's own would take marks for text.
    { mac: "Ctrl-o", run: nothing },
    { mac: "Ctrl-t", run: nothing },
  ]),
);

// ---------- the clipboard ----------

// The Markdown as the text, and as HTML beside it when there is
// formatting, for an app that takes formatted text.
function copySelection(view: EditorView, e: ClipboardEvent): void {
  const { from, to } = view.state.selection.main;
  if (from === to || !e.clipboardData) return;
  const markdown = notesMarkdown(notesText(view.state), from, to);
  e.clipboardData.setData("text/plain", markdown);
  const formatted = notesState(markdown)
    .field(linesField)
    .lines.some((line) => line.kind.type !== "text" || line.spans.length > 0);
  if (formatted) e.clipboardData.setData("text/html", notesHtml(markdown));
}

function openUrl(url: string): void {
  // The app's own item and list links open in place (`linkify.ts`).
  if (parseInternalUrl(url) !== null) location.hash = new URL(url).hash;
  else if (/^(https?:|mailto:)/i.test(url)) window.open(url, "_blank", "noopener,noreferrer");
}

const linkUnder = (e: MouseEvent): string | null =>
  (e.metaKey || e.altKey || e.ctrlKey) && !e.shiftKey
    ? ((e.target as Element | null)?.closest?.("[data-href]")?.getAttribute("data-href") ?? null)
    : null;

// The nearest ancestor that scrolls, whose top edge clips the toolbar.
function scrollBox(el: HTMLElement): HTMLElement | null {
  for (let p = el.parentElement; p; p = p.parentElement) {
    if (/(auto|scroll)/.test(getComputedStyle(p).overflowY)) return p;
  }
  return null;
}

const IS_MAC = /Mac|iPhone|iPad|iPod/.test(typeof navigator === "undefined" ? "" : navigator.platform);

type Place = { left: number; top: number };

export function NotesEditor(props: {
  placeholder: string;
  /** A change made in the editor. */
  onChange: (changes: ChangeSet) => void;
  /** An input method finished composing. */
  onCompositionEnd: () => void;
  onBlur: () => void;
  /** ↑ with the caret at the very start. */
  onArrowUpAtStart: () => void;
  files: NotesFilesHost;
  ref: (api: NotesEditorApi | null) => void;
}) {
  const { m, locale } = useAppI18n();
  const w = () => m().workspace;

  let host: HTMLDivElement | undefined;
  let textEl: HTMLDivElement | undefined;
  let toolbarEl: HTMLDivElement | undefined;
  let linkInput: HTMLInputElement | undefined;
  let pickInput: HTMLInputElement | undefined;
  let view: EditorView | undefined;

  // The `/` menu and the link box are plain variables, read by handlers
  // straight after they are written; the signals beside them draw.
  let slash: { at: number; filter: string; entries: number[]; index: number } | null = null;
  const [slashShown, setSlashShown] = createSignal<
    { entries: number[]; index: number; place: Place } | null
  >(null);
  let linking: Stretch | null = null;
  const [linkShown, setLinkShown] = createSignal(false);
  const [toolbar, setToolbar] = createSignal<{ place: Place; on: InlineName[]; link: boolean } | null>(
    null,
  );
  // ⌘ / ⌥ is held: an address under the pointer is a link to open.
  const [opening, setOpening] = createSignal(false);

  // The line types, and after them a file.
  const labels = (): string[] => [
    ...LINE_KINDS.map((kind) => {
      switch (kind.type) {
        case "heading":
          return [w().notesHeading1, w().notesHeading2, w().notesHeading3][kind.value - 1];
        case "bullet":
          return w().notesBulleted;
        case "number":
          return w().notesNumbered;
        case "check":
          return w().notesChecklist;
      }
    }),
    ...(props.files.canAttach ? [w().notesFile] : []),
  ];

  // ---------- the `/` menu ----------

  const closeSlash = () => {
    if (!slash) return;
    slash = null;
    setSlashShown(null);
  };
  const showSlash = () => {
    if (!slash || !view || !host) return;
    const at = view.coordsAtPos(slash.at, 1);
    if (!at) return;
    const box = host.getBoundingClientRect();
    const place = { left: at.left - box.left, top: at.bottom - box.top + 4 };
    setSlashShown({ entries: slash.entries, index: slash.index, place });
  };
  const followSlash = (typed: string) => {
    if (!view) return;
    const text = notesText(view.state);
    const { from, to } = view.state.selection.main;
    if (typed === "/" && from > 0 && notesSlashOpens(text, from - 1)) {
      slash = { at: from - 1, filter: "", entries: labels().map((_, i) => i), index: 0 };
      showSlash();
      return;
    }
    if (!slash) return;
    const filter = notesSlashFilter(text, slash.at, from, to);
    if (filter === undefined) return closeSlash();
    if (filter === slash.filter) return;
    const entries = notesSlashMatches(labels(), filter);
    if (!entries) return closeSlash();
    slash = { at: slash.at, filter, entries: Array.from(entries), index: 0 };
    showSlash();
  };
  const pickSlash = (entry: number) => {
    if (!slash || !view) return;
    const at = slash.at;
    closeSlash();
    const kind = LINE_KINDS[entry];
    const { head } = view.state.selection.main;
    const spec = kind
      ? pickKindSpec(view.state, at, kind)
      : commandSpec(view.state, { type: "remove" }, { start: at, end: head });
    if (spec) view.dispatch(spec);
    if (!kind) pickInput?.click();
  };
  // The keys the open menu takes ahead of the text, and of the surface
  // (whose Escape would shut it).
  const slashKey = (e: KeyboardEvent): boolean => {
    if (!slash || e.isComposing) return false;
    const { entries, index } = slash;
    if (e.key === "Escape") closeSlash();
    else if (entries.length === 0) return false;
    else if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      const by = e.key === "ArrowDown" ? 1 : entries.length - 1;
      slash.index = (index + by) % entries.length;
      showSlash();
    } else if (e.key === "Enter" || e.key === "Tab") pickSlash(entries[index]);
    else return false;
    e.stopPropagation();
    return true;
  };

  // ---------- the toolbar and the link box ----------

  // Over the selection's first line, or under its last when the box the
  // field scrolls in has no room above. None on a caret, but for the
  // link box.
  const placeToolbar = () => {
    if (!view || !host || !toolbarEl) return;
    const at = linking ?? {
      start: view.state.selection.main.from,
      end: view.state.selection.main.to,
    };
    if (!linking && (at.start === at.end || !view.hasFocus)) {
      setToolbar(null);
      return;
    }
    const first = view.coordsAtPos(at.start, 1);
    const last = view.coordsAtPos(at.end, -1);
    if (!first || !last) return;
    const box = host.getBoundingClientRect();
    const gap = 6;
    let top = first.top - box.top - toolbarEl.offsetHeight - gap;
    const roof = Math.max(0, scrollBox(host)?.getBoundingClientRect().top ?? 0);
    if (box.top + top < roof) top = last.bottom - box.top + gap;
    const left = Math.max(0, Math.min(first.left - box.left, box.width - toolbarEl.offsetWidth));
    const { state } = view;
    setToolbar({
      place: { left, top },
      on: STYLES.filter((s) => isStyled(state, s.name)).map((s) => s.name),
      link: notesLinkAround(notesText(state), at.start) !== undefined,
    });
  };

  const toggle = (name: InlineName) => {
    const spec = view && toggleSpec(view.state, name);
    if (spec) view?.dispatch(spec);
    placeToolbar();
  };

  // ⌘K: the selection's link, or the one the caret is in, or a new one.
  const openLink = () => {
    if (!view) return;
    closeSlash();
    const { from, to, empty } = view.state.selection.main;
    const found = notesLinkAround(notesText(view.state), from);
    const current = found ? (JSON.parse(found) as { label: Stretch; url: string }) : null;
    linking = empty && current ? current.label : { start: from, end: to };
    setLinkShown(true);
    placeToolbar();
    queueMicrotask(() => {
      // The box takes the buttons' place, and may be wider.
      placeToolbar();
      if (!linkInput) return;
      linkInput.value = current?.url ?? "";
      linkInput.focus();
      linkInput.select();
    });
  };
  const closeLink = () => {
    linking = null;
    setLinkShown(false);
  };
  const commitLink = (typed: string) => {
    if (!view || !linking) return;
    const url = typed.trim() === "" ? null : notesAddress(typed);
    if (url === undefined) {
      linkInput?.select();
      return;
    }
    const spec = commandSpec(view.state, { type: "link", url }, linking);
    closeLink();
    view.focus();
    if (spec) view.dispatch(spec);
    placeToolbar();
  };

  // ---------- files ----------

  // A file being fetched to be saved, and why one could not be.
  const fetching = new Set<string>();
  const refused = new Map<string, string>();
  const redraw = () => view?.dispatch({ effects: changeFiles.of({ type: "redraw" }) });
  // Pictures being fetched to be drawn, and the files that are drawn as
  // cards after all, until another text is loaded.
  const drawing = new Set<string>();
  const undrawn = new Set<string>();

  const rows: FileRows = {
    named({ id, name }) {
      const file = props.files.find(id);
      const shown = file?.name ?? (name || w().notesFile);
      if (!file) return { name: shown, meta: w().fileUnavailable, busy: false, failed: true };
      const error = refused.get(id);
      return {
        name: shown,
        meta: error ?? formatFileSize(file.size, locale()),
        busy: fetching.has(id),
        failed: error !== undefined,
        open: id,
        title: w().fileSave(shown),
      };
    },
    // A line written as an image whose file the doc has: the picture
    // once its bytes are here, and until then its room where the entry
    // has its size. Anything else is the card: no size to go by, bytes
    // that are no picture, or none to be had (offline).
    image({ id, image }) {
      if (!image) return null;
      const file = props.files.find(id);
      if (!file) return null;
      const { name } = file;
      const menuLabel = m().workspace.fileActions(name);
      const drawn = drawnImage(id);
      if (drawn) {
        const { width, height, url } = drawn;
        return { id, name, width, height, url, title: name, menuLabel };
      }
      if (undrawn.has(id)) return null;
      if (!drawing.has(id)) {
        drawing.add(id);
        loadImage(id, () => props.files.read(id))
          .then(
            (got) => {
              if (!got) undrawn.add(id);
            },
            () => {
              undrawn.add(id);
            },
          )
          .finally(() => {
            drawing.delete(id);
            redraw();
          });
      }
      const { width, height } = file;
      return width && height ? { id, name, width, height, menuLabel } : null;
    },
    upload: ({ key, name, error }) => ({
      name,
      meta: error ?? w().fileUploading,
      busy: error === undefined,
      failed: error !== undefined,
      dismiss: error === undefined ? undefined : { key, label: m().common.close },
    }),
  };

  const saveFile = (id: string) => {
    const file = props.files.find(id);
    if (!file || fetching.has(id)) return;
    fetching.add(id);
    refused.delete(id);
    redraw();
    props.files
      .read(id)
      .then(
        (bytes) => saveBytes(file.name, bytes),
        (e) => {
          if (fileErrorKind(e) === "failed") console.error("file open failed:", e);
          refused.set(id, fileErrorText(m(), fileErrorKind(e)));
        },
      )
      .finally(() => {
        fetching.delete(id);
        redraw();
      });
  };

  // The menu of a picture's "…" button, which is the editor's and not
  // the page's: it hangs from where the button was when pressed.
  const [imageMenu, setImageMenu] = createSignal<{ id: string; rect: DOMRect } | null>(null);
  let imageMenuButton: HTMLElement | null = null;
  // Whether the text had the keyboard, to be given it back.
  let imageMenuFromText = false;
  const openImageMenu = (button: HTMLElement) => {
    const id = button.dataset.imageMenu;
    if (id === undefined) return;
    imageMenuButton = button;
    imageMenuFromText = view?.hasFocus ?? false;
    // Shown while its menu is, with the pointer off the picture.
    button.setAttribute("aria-expanded", "true");
    setImageMenu({ id, rect: button.getBoundingClientRect() });
  };
  const closeImageMenu = () => {
    imageMenuButton?.removeAttribute("aria-expanded");
    imageMenuButton = null;
    setImageMenu(null);
  };

  // "Delete" in the menu deletes the file for good, as the Files page
  // does, so it asks first: once the menu has closed and given focus
  // back (`onCloseAutoFocus`), or that restore would land in the dialog.
  let removeAfter: string | null = null;
  const [removing, setRemoving] = createSignal<{ id: string; name: string } | null>(null);
  // Confirmed: the picture's line goes as Backspace after it takes it,
  // then the file. Undo brings back the line and not the file.
  const removeImage = (id: string) => {
    const el = view?.dom.querySelector<HTMLElement>(`[data-file-image="${CSS.escape(id)}"]`);
    if (view && el) {
      const at = view.state.doc.lineAt(view.posAtDOM(el)).to;
      const spec = commandSpec(view.state, { type: "backspace" }, { start: at, end: at });
      if (spec) view.dispatch(spec);
    }
    props.files.remove(id);
  };

  // A picture that is drawn has its bytes here already.
  const saveImage = (id: string) => {
    const file = props.files.find(id);
    const drawn = drawnImage(id);
    if (!file) return;
    if (!drawn) return saveFile(id);
    void drawn.blob.arrayBuffer().then((bytes) => saveBytes(file.name, new Uint8Array(bytes)));
  };

  let nextUpload = 0;
  // One after the other, so that they land in the order they came in.
  // `shrink`: pasted or dropped, so a large picture goes up smaller.
  const addFiles = async (files: File[], shrink: boolean, at?: number) => {
    const attach = files.length > 0 && view ? props.files.attacher() : null;
    if (!attach || !view) return;
    const pos = at === undefined ? view.state.selection.main.to : caretPlace(view.state, at);
    const batch = nextUpload;
    const uploads = files.map((file) => ({ key: nextUpload++, batch, pos, name: file.name }));
    view.dispatch({
      effects: changeFiles.of({ type: "add", uploads }),
      // Dropped: the caret goes where the file will.
      selection: at === undefined ? undefined : { anchor: pos },
    });
    for (const [i, file] of files.entries()) {
      const { key } = uploads[i];
      try {
        const sent = await prepareImage(file, shrink);
        const id = await attach(sent.file, sent.image);
        const name = props.files.find(id)?.name ?? sent.file.name;
        whenComposed(() => {
          const spec = view && landSpec(view.state, key, { id, name, image: sent.image !== undefined });
          // With another item open by now, the file is in the files
          // section of the one it was for.
          if (!spec || !view) return;
          view.dispatch(spec);
          // Nobody is typing: a step of Undo of its own.
          if (!view.hasFocus && !linking) left();
        });
      } catch (e) {
        if (fileErrorKind(e) === "failed") console.error("attach failed:", e);
        const error = fileErrorText(m(), fileErrorKind(e));
        view?.dispatch({ effects: changeFiles.of({ type: "fail", key, error }) });
      }
    }
  };

  // A press on a file's chip or an upload's ✕ is not one in the text.
  const fileButton = (e: MouseEvent): HTMLElement | null =>
    (e.target as Element | null)?.closest?.<HTMLElement>("[data-file-open], [data-upload-dismiss]") ??
    null;

  const imageMenuUnder = (e: MouseEvent): HTMLElement | null =>
    (e.target as Element | null)?.closest?.<HTMLElement>("[data-image-menu]") ?? null;

  const imageUnder = (e: MouseEvent): HTMLElement | null =>
    (e.target as Element | null)?.closest?.<HTMLElement>("[data-file-image]") ?? null;

  // ---------- the editor ----------

  // While an input method is composing: the state it began on, and what
  // it has done to it.
  let composing: { before: EditorState; changes: ChangeSet | null } | null = null;
  const composed: (() => void)[] = [];
  const whenComposed = (work: () => void) => {
    if (composing) composed.push(work);
    else work();
  };

  const left = () => {
    closeSlash();
    closeLink();
    setToolbar(null);
    if (view) for (const spec of forgetHistory) view.dispatch(spec);
    props.onBlur();
  };

  const mount = (parent: HTMLElement) => {
    const styleKeys = STYLES.map((s) => ({
      key: s.key,
      preventDefault: true,
      run: () => {
        toggle(s.name);
        return true;
      },
    }));
    const extensions = [
      Prec.highest(
        EditorView.domEventHandlers({
          keydown: (e) => slashKey(e),
          compositionstart: () => {
            if (view && !composing) composing = { before: view.state, changes: null };
            return false;
          },
          compositionend: () => {
            // CodeMirror may still have the last of it to read.
            setTimeout(endComposition);
            return false;
          },
          copy: (e, view) => {
            copySelection(view, e);
            return true;
          },
          cut: (e, view) => {
            copySelection(view, e);
            const spec = commandSpec(view.state, { type: "remove" });
            if (spec) view.dispatch(spec);
            return true;
          },
          paste: (e, view) => {
            const files = props.files.canAttach ? filesIn(e.clipboardData) : [];
            if (files.length > 0) {
              void addFiles(files, true);
              return true;
            }
            const text = e.clipboardData?.getData("text/plain");
            const spec = text ? commandSpec(view.state, { type: "paste", text }) : null;
            if (spec) view.dispatch(spec);
            return true;
          },
          // Dragging its own text about would be CodeMirror's edit, not
          // the rules'; text dropped from elsewhere is pasted.
          dragstart: () => true,
          drop: (e, view) => {
            const text = e.dataTransfer?.getData("text/plain");
            const at = view.posAtCoords({ x: e.clientX, y: e.clientY });
            const files = props.files.canAttach ? filesIn(e.dataTransfer) : [];
            if (files.length > 0) {
              view.focus();
              void addFiles(files, true, at ?? view.state.doc.length);
              return true;
            }
            if (!text || at === null) return true;
            const spec = commandSpec(view.state, { type: "paste", text }, { start: at, end: at });
            if (spec) view.dispatch(spec);
            view.focus();
            return true;
          },
          mousedown: (e, view) => {
            const box = (e.target as Element | null)?.closest?.(".notes-check");
            if (!box) {
              // A press on a picture's "…" is not one on the picture,
              // and takes the caret from nowhere.
              if (imageMenuUnder(e)) {
                e.preventDefault();
                return true;
              }
              // A press on a picture selects it: the caret goes after it.
              const image = imageUnder(e);
              if (!image) return linkUnder(e) !== null || fileButton(e) !== null;
              if (e.button !== 0) return false;
              const at = view.state.doc.lineAt(view.posAtDOM(image)).to;
              view.dispatch({ selection: { anchor: at } });
              view.focus();
              return true;
            }
            if (e.button !== 0) return false;
            const spec = tickSpec(view.state, view.posAtDOM(box));
            if (spec) view.dispatch(spec);
            // Nobody is typing: a step of Undo of its own.
            if (!view.hasFocus && !linking) left();
            return true;
          },
          click: (e, view) => {
            const menu = imageMenuUnder(e);
            if (menu) {
              openImageMenu(menu);
              return true;
            }
            const { fileOpen, uploadDismiss } = fileButton(e)?.dataset ?? {};
            if (fileOpen !== undefined) {
              saveFile(fileOpen);
              return true;
            }
            if (uploadDismiss !== undefined) {
              const key = Number(uploadDismiss);
              view.dispatch({ effects: changeFiles.of({ type: "drop", key }) });
              return true;
            }
            const url = linkUnder(e);
            if (url === null) return false;
            openUrl(url);
            return true;
          },
        }),
      ),
      Prec.highest(
        keymap.of([
          {
            key: "ArrowUp",
            run: (view) => {
              const { main } = view.state.selection;
              if (!main.empty || notesStep(notesText(view.state), main.head, false, false) !== main.head) {
                return false;
              }
              props.onArrowUpAtStart();
              return true;
            },
          },
          ...styleKeys,
          {
            key: "Mod-k",
            preventDefault: true,
            run: () => {
              openLink();
              return true;
            },
          },
        ]),
      ),
      keys,
      keymap.of([...historyKeymap, ...standardKeymap]),
      EditorView.lineWrapping,
      EditorView.contentAttributes.of({ "aria-label": props.placeholder, spellcheck: "true" }),
      placeholder(props.placeholder),
      uploadsField,
      EditorView.decorations.compute([linesField, uploadsField], (state) => decorate(state, rows)),
      EditorView.decorations.compute([linesField, "selection"], selectedFiles),
      EditorView.updateListener.of((update) => {
        let typed = "";
        for (const tr of update.transactions) {
          if (!tr.docChanged || tr.annotation(remote)) continue;
          if (composing) composing.changes = composing.changes?.compose(tr.changes) ?? tr.changes;
          props.onChange(tr.changes);
          if (tr.isUserEvent("input.type")) {
            tr.changes.iterChanges((_a, _b, _c, _d, inserted) => (typed = inserted.toString()));
          }
        }
        if (!update.docChanged && !update.selectionSet && !update.focusChanged) return;
        // What follows reads the layout, or edits: once this is done.
        queueMicrotask(() => {
          if (!view || composing) return;
          if (typed === " ") {
            const spec = commandSpec(view.state, { type: "shorthand" });
            if (spec) view.dispatch(spec);
          }
          followSlash(typed);
          placeToolbar();
        });
      }),
    ];
    const stateOf = (text: string) => notesState(text, extensions);
    view = new EditorView({ state: stateOf(""), parent });
    const editor = view;

    const endComposition = () => {
      if (!composing || editor.composing) return;
      const { before, changes } = composing;
      const spec = changes && composedSpec(before, changes, editor.state);
      if (spec) editor.dispatch(spec);
      composing = null;
      props.onCompositionEnd();
      for (const work of composed.splice(0)) work();
    };

    const onFocusOut = (e: FocusEvent) => {
      // To the link box is not leaving the notes.
      if (e.relatedTarget instanceof Node && host?.contains(e.relatedTarget)) return;
      // Nor is the window losing the focus: the caret is still here.
      if (document.activeElement === editor.contentDOM) return;
      left();
    };
    host?.addEventListener("focusout", onFocusOut);
    const onModifier = (e: KeyboardEvent | MouseEvent) =>
      setOpening(e.type !== "blur" && (e.metaKey || e.altKey || e.ctrlKey));
    const onWindowBlur = () => setOpening(false);
    window.addEventListener("keydown", onModifier, true);
    window.addEventListener("keyup", onModifier, true);
    window.addEventListener("blur", onWindowBlur);
    // A file let go of beside the notes would have the browser leave the
    // app to show it.
    const onFileDrag = (e: DragEvent) => {
      if (!e.dataTransfer?.types.includes("Files") || e.defaultPrevented) return;
      const inside = e.target instanceof Node && editor.dom.contains(e.target);
      e.preventDefault();
      e.dataTransfer.dropEffect = inside && props.files.canAttach ? "copy" : "none";
    };
    window.addEventListener("dragover", onFileDrag);
    window.addEventListener("drop", onFileDrag);

    props.ref({
      load(text) {
        closeSlash();
        closeLink();
        composing = null;
        composed.length = 0;
        refused.clear();
        undrawn.clear();
        editor.setState(stateOf(text));
        setToolbar(null);
      },
      text: () => notesText(editor.state),
      show: (changes) => editor.dispatch(remoteSpec(editor.state, changes)),
      isComposing: () => composing !== null,
      hasFocus: () => editor.hasFocus,
      focusStart() {
        editor.focus();
        editor.dispatch({ selection: { anchor: 0 }, scrollIntoView: true });
      },
    });
    return () => {
      host?.removeEventListener("focusout", onFocusOut);
      window.removeEventListener("keydown", onModifier, true);
      window.removeEventListener("keyup", onModifier, true);
      window.removeEventListener("blur", onWindowBlur);
      window.removeEventListener("dragover", onFileDrag);
      window.removeEventListener("drop", onFileDrag);
      props.ref(null);
      view = undefined;
      editor.destroy();
    };
  };
  // Built once the field is in the document: it measures itself.
  let unmount: (() => void) | undefined;
  onSettled(() => {
    if (textEl) unmount = mount(textEl);
  });
  onCleanup(() => unmount?.());
  createEffect(() => props.files.changed(), redraw, { defer: true });

  const keyLabel = (key: string): string =>
    IS_MAC
      ? key.replace("Shift-", "⇧").replace("Mod-", "⌘").toUpperCase()
      : key.replace("Shift-Mod-", "Ctrl+Shift+").replace("Mod-", "Ctrl+").replace(/.$/, (c) => c.toUpperCase());
  const styleLabel = (name: InlineName): string =>
    ({
      bold: w().notesBold,
      italic: w().notesItalic,
      strike: w().notesStrike,
      highlight: w().notesHighlight,
      code: w().notesCode,
    })[name];

  return (
    <div
      class={["notes-editor", { "notes-editor--opening": opening() }]}
      ref={(el) => (host = el)}
    >
      <div class="notes-editor-text" ref={(el) => (textEl = el)} />
      <input
        ref={(el) => (pickInput = el)}
        type="file"
        multiple
        hidden
        tabindex={-1}
        onChange={(e) => {
          const el = e.currentTarget;
          void addFiles(Array.from(el.files ?? []), false);
          // So picking the same file again fires a change.
          el.value = "";
        }}
      />
      <div
        ref={(el) => (toolbarEl = el)}
        class={["notes-toolbar", { "notes-toolbar--shown": toolbar() !== null }]}
        style={{ left: `${toolbar()?.place.left ?? 0}px`, top: `${toolbar()?.place.top ?? 0}px` }}
        role="toolbar"
        aria-label={w().notesFormatting}
        // Its buttons never take the caret from the text.
        onMouseDown={(e) => {
          if (!(e.target as Element).closest("input")) e.preventDefault();
        }}
      >
        <Show
          when={linkShown()}
          fallback={
            <>
              <For each={STYLES}>
                {(s) => (
                  <button
                    type="button"
                    tabindex={-1}
                    class={`notes-toolbar-button notes-toolbar-${s.name}`}
                    aria-pressed={toolbar()?.on.includes(s.name) ? "true" : "false"}
                    aria-label={styleLabel(s.name)}
                    title={`${styleLabel(s.name)} (${keyLabel(s.key)})`}
                    onClick={() => toggle(s.name)}
                  >
                    {s.glyph}
                  </button>
                )}
              </For>
              <button
                type="button"
                tabindex={-1}
                class="notes-toolbar-button notes-toolbar-link"
                aria-pressed={toolbar()?.link ? "true" : "false"}
                aria-label={w().notesLink}
                title={`${w().notesLink} (${keyLabel("Mod-k")})`}
                onClick={openLink}
                innerHTML={link2Svg}
              />
            </>
          }
        >
          <input
            ref={(el) => (linkInput = el)}
            class="notes-toolbar-link-input"
            type="text"
            inputmode="url"
            placeholder={w().notesLinkPlaceholder}
            aria-label={w().notesLink}
            onKeyDown={(e) => {
              if (e.key !== "Enter" && e.key !== "Escape") return;
              e.preventDefault();
              e.stopPropagation();
              if (e.key === "Enter") return commitLink(e.currentTarget.value);
              closeLink();
              view?.focus();
              placeToolbar();
            }}
          />
        </Show>
      </div>
      <DropdownMenu
        open={imageMenu() !== null}
        onOpenChange={(open) => {
          if (!open) closeImageMenu();
        }}
        getAnchorRect={() => imageMenu()?.rect}
        placement="bottom-end"
        gutter={4}
      >
        <DropdownMenu.Portal>
          <DropdownMenu.Content
            class="dropdown-menu-content task-dialog-menu-content"
            onCloseAutoFocus={(e: Event) => {
              const id = removeAfter;
              removeAfter = null;
              if (id === null) {
                if (imageMenuFromText) view?.focus();
                return;
              }
              e.preventDefault();
              setRemoving({ id, name: props.files.find(id)?.name ?? "" });
            }}
          >
            <DropdownMenu.Item
              class="dropdown-menu-item"
              onSelect={() => {
                const id = imageMenu()?.id;
                if (id !== undefined) saveImage(id);
              }}
            >
              {m().workspace.fileDownload}
            </DropdownMenu.Item>
            <DropdownMenu.Item
              class="dropdown-menu-item"
              onSelect={() => (removeAfter = imageMenu()?.id ?? null)}
            >
              {m().common.delete}
            </DropdownMenu.Item>
          </DropdownMenu.Content>
        </DropdownMenu.Portal>
      </DropdownMenu>
      <ConfirmDialog
        open={removing() !== null}
        onOpenChange={(open) => {
          if (!open) setRemoving(null);
        }}
        title={m().workspace.fileDeleteTitle}
        message={m().workspace.fileDeleteConfirm(removing()?.name ?? "")}
        confirmLabel={m().common.delete}
        onConfirm={() => {
          const id = removing()?.id;
          if (id !== undefined) removeImage(id);
        }}
      />
      <Show when={slashShown()?.entries.length ? slashShown() : null}>
        {(menu) => (
          <div
            class="notes-slash-menu"
            role="listbox"
            style={{ left: `${menu().place.left}px`, top: `${menu().place.top}px` }}
            onMouseDown={(e) => e.preventDefault()}
          >
            <For each={menu().entries}>
              {(entry, i) => (
                <div
                  role="option"
                  aria-selected={i() === menu().index ? "true" : "false"}
                  class={["notes-slash-item", { "notes-slash-item--selected": i() === menu().index }]}
                  onMouseMove={() => {
                    if (!slash || slash.index === i()) return;
                    slash.index = i();
                    showSlash();
                  }}
                  onClick={() => pickSlash(entry)}
                >
                  <span
                    class="notes-slash-icon"
                    aria-hidden="true"
                    innerHTML={slashIcon(entry)}
                  />
                  {labels()[entry]}
                </div>
              )}
            </For>
          </div>
        )}
      </Show>
    </div>
  );
}

/** What an entry of the `/` menu wears, as markup: a heading its level in
 *  letters. The entry after the line types is a file. */
function slashIcon(entry: number): string {
  const kind = LINE_KINDS[entry];
  switch (kind?.type) {
    case "heading":
      return `H${kind.value}`;
    case "bullet":
      return listDotsSvg;
    case "number":
      return listNumberSvg;
    case "check":
      return checkCircledSvg;
    default:
      return fileSvg;
  }
}

const STYLES: { name: InlineName; key: string; glyph: string }[] = [
  { name: "bold", key: "Mod-b", glyph: "B" },
  { name: "italic", key: "Mod-i", glyph: "I" },
  { name: "strike", key: "Shift-Mod-x", glyph: "S" },
  { name: "highlight", key: "Shift-Mod-h", glyph: "H" },
  { name: "code", key: "Mod-e", glyph: "<>" },
];
