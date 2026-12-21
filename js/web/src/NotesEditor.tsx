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
import { createSignal, For, onCleanup, onSettled, Show } from "solid-js";
import { useAppI18n } from "./i18n.tsx";
import { findUrls } from "./linkify.ts";
import {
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
import { checkElement } from "./TaskCheck.tsx";
import { parseInternalUrl } from "./url.ts";
import link2Svg from "./icons/link-2.svg?raw";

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

function decorate(state: EditorState): DecorationSet {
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
  return Decoration.set(out, true);
}

const look = EditorView.decorations.compute([linesField], decorate);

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
    const to = notesStep(notesText(view.state), main.head, forward, extend);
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
    { key: "Backspace", run: run({ type: "backspace" }, true) },
    { key: "Shift-Backspace", run: run({ type: "backspace" }, true) },
    { key: "Delete", run: run({ type: "delete" }, true) },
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
  ref: (api: NotesEditorApi | null) => void;
}) {
  const { m } = useAppI18n();
  const w = () => m().workspace;

  let host: HTMLDivElement | undefined;
  let textEl: HTMLDivElement | undefined;
  let toolbarEl: HTMLDivElement | undefined;
  let linkInput: HTMLInputElement | undefined;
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

  const labels = (): string[] =>
    LINE_KINDS.map((kind) => {
      switch (kind.type) {
        case "heading":
          return [w().notesHeading1, w().notesHeading2, w().notesHeading3][kind.value - 1];
        case "bullet":
          return w().notesBulleted;
        case "number":
          return w().notesNumbered;
        case "check":
          return w().notesChecklist;
        case "text":
          return w().notesText;
      }
    });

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
      slash = { at: from - 1, filter: "", entries: LINE_KINDS.map((_, i) => i), index: 0 };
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
    const spec = pickKindSpec(view.state, at, LINE_KINDS[entry]);
    if (spec) view.dispatch(spec);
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

  // ---------- the editor ----------

  // While an input method is composing: the state it began on, and what
  // it has done to it.
  let composing: { before: EditorState; changes: ChangeSet | null } | null = null;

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
            if (!text || at === null) return true;
            const spec = commandSpec(view.state, { type: "paste", text }, { start: at, end: at });
            if (spec) view.dispatch(spec);
            view.focus();
            return true;
          },
          mousedown: (e, view) => {
            const box = (e.target as Element | null)?.closest?.(".notes-check");
            if (!box) return linkUnder(e) !== null;
            if (e.button !== 0) return false;
            const spec = tickSpec(view.state, view.posAtDOM(box));
            if (spec) view.dispatch(spec);
            // Nobody is typing: a step of Undo of its own.
            if (!view.hasFocus && !linking) left();
            return true;
          },
          click: (e) => {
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
      look,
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

    props.ref({
      load(text) {
        closeSlash();
        closeLink();
        composing = null;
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

const STYLES: { name: InlineName; key: string; glyph: string }[] = [
  { name: "bold", key: "Mod-b", glyph: "B" },
  { name: "italic", key: "Mod-i", glyph: "I" },
  { name: "strike", key: "Shift-Mod-x", glyph: "S" },
  { name: "highlight", key: "Shift-Mod-h", glyph: "H" },
  { name: "code", key: "Mod-e", glyph: "<>" },
];
