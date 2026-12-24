// The notes editor's state (spec/notes-plan.md §4), apart from its view
// (`NotesEditor.tsx`): the core's rules for the Markdown, what of it is
// hidden and how the rest is drawn, and the edits. The document is the
// Markdown itself. Every change made here goes through the core's
// commands, by what is seen; a change the browser makes on its own (a
// menu's delete, an autocorrection) is turned into one on the way in
// (`rules`).
//
// Offsets are UTF-16 units, which is what CodeMirror counts in too.

import { history, isolateHistory } from "@codemirror/commands";
import {
  Annotation,
  ChangeSet,
  Compartment,
  EditorSelection,
  EditorState,
  type Extension,
  StateEffect,
  StateField,
  Transaction,
  type TransactionSpec,
} from "@codemirror/state";
import {
  notesCaretPlace,
  notesCommand,
  notesLines,
  notesStyleAt,
  notesStyled,
} from "@monoplan/core/wasm";
import type { NotesDeltaOp } from "./notesDelta.ts";

// ---------- the core's shapes ----------

export type Stretch = { start: number; end: number };

/** The kinds a line can be set to. */
export type SetKind =
  | { type: "text" | "bullet" }
  | { type: "heading" | "number"; value: number }
  | { type: "check"; value: boolean };

export type LineKind = SetKind | { type: "file" };

export type InlineName = "bold" | "italic" | "strike" | "highlight" | "code";

/** The attachment a line names. `name` is the text's, for when the doc
 *  holds no such file. */
export type NotesFile = { id: string; name: string; image: boolean };

export type NotesLine = {
  kind: LineKind;
  indent: number;
  range: Stretch;
  prefix: Stretch;
  spans: { style: { type: InlineName | "link"; url?: string }; open: Stretch; close: Stretch }[];
  /** On a line of kind `file`. */
  file?: NotesFile;
};

export type NotesStyle = Record<InlineName, boolean> & { link: string | null };

export type Command =
  | { type: "typed"; text: string; style?: NotesStyle | null }
  | {
      type:
        | "newline"
        | "lineBreak"
        | "backspace"
        | "delete"
        | "remove"
        | "indent"
        | "outdent"
        | "tick"
        | "shorthand";
    }
  | { type: "setKind"; kind: LineKind }
  | { type: "paste"; text: string }
  | { type: "toggle"; style: { type: InlineName } }
  | { type: "link"; url: string | null }
  | { type: "file"; file: NotesFile };

type Outcome = { range: Stretch; text: string; selection: Stretch; next?: NotesStyle };

/** The line types the `/` menu offers, in its order. Not plain text: a new
 *  line is that already, and Backspace at a line's start makes it so. */
export const LINE_KINDS: (SetKind & { type: Exclude<SetKind["type"], "text"> })[] = [
  { type: "heading", value: 1 },
  { type: "heading", value: 2 },
  { type: "heading", value: 3 },
  { type: "bullet" },
  { type: "number", value: 1 },
  { type: "check", value: false },
];

export const isList = (kind: LineKind): boolean =>
  kind.type === "bullet" || kind.type === "number" || kind.type === "check";

// ---------- the text ----------

export const notesText = (state: EditorState): string => state.doc.toString();

/** The document's lines as the core reads them, their offsets the
 *  document's. A line is read from its own characters, so one that
 *  hasn't changed is not read again. */
export type Lines = { lines: NotesLine[]; read: Map<string, NotesLine> };

function readLines(state: EditorState, before?: Lines): Lines {
  const read = new Map<string, NotesLine>();
  const lines: NotesLine[] = [];
  for (let n = 1; n <= state.doc.lines; n++) {
    const { text, from } = state.doc.line(n);
    let line = read.get(text) ?? before?.read.get(text);
    line ??= (JSON.parse(notesLines(text)) as NotesLine[])[0];
    read.set(text, line);
    const at = (r: Stretch): Stretch => ({ start: r.start + from, end: r.end + from });
    lines.push({
      ...line,
      range: at(line.range),
      prefix: at(line.prefix),
      spans: line.spans.map((s) => ({ ...s, open: at(s.open), close: at(s.close) })),
    });
  }
  return { lines, read };
}

export const linesField = StateField.define<Lines>({
  create: (state) => readLines(state),
  update: (value, tr) => (tr.docChanged ? readLines(tr.state, value) : value),
});

export const lineAt = (state: EditorState, at: number): NotesLine =>
  state.field(linesField).lines[state.doc.lineAt(at).number - 1];

/** The marks of a line, none of which is shown. A file has none: it is
 *  drawn whole as a row (`notesFiles.ts`). */
export const marksOf = (line: NotesLine): Stretch[] => [
  ...(line.kind.type !== "file" && line.prefix.end > line.prefix.start ? [line.prefix] : []),
  ...line.spans.flatMap((s) => [s.open, s.close]),
];

/** Whether a move across `from..to` passed marks and no word: marks are
 *  words of their own to CodeMirror, and nothing to who reads. */
export function passedOnlyMarks(state: EditorState, from: number, to: number): boolean {
  let marks = false;
  let seen = state.sliceDoc(from, to);
  const last = state.doc.lineAt(to).number;
  for (let n = state.doc.lineAt(from).number; n <= last; n++) {
    for (const m of marksOf(state.field(linesField).lines[n - 1])) {
      const a = Math.max(from, m.start) - from;
      const b = Math.min(to, m.end) - from;
      if (a >= b) continue;
      marks = true;
      seen = seen.slice(0, a) + " ".repeat(b - a) + seen.slice(b);
    }
  }
  return marks && seen.trim() === "";
}

// ---------- the caret ----------

/** A caret put at `at`, where one may stand. */
export function caretPlace(state: EditorState, at: number): number {
  const line = state.doc.lineAt(at);
  return line.from + notesCaretPlace(line.text, at - line.from);
}

/** The selection with its caret (a selection's start) nowhere that only
 *  marks are between it and where it is seen to be. Null when it is
 *  there already. */
function placedSelection(state: EditorState, selection: EditorSelection): EditorSelection | null {
  const { anchor, head, empty, from, to, assoc, goalColumn } = selection.main;
  if (empty) {
    const at = fileCaretPlace(state, caretPlace(state, head));
    return at === head
      ? null
      : EditorSelection.create([EditorSelection.cursor(at, assoc, undefined, goalColumn)]);
  }
  // A file is selected whole or not at all.
  const start = fileAround(state, from)?.start ?? from;
  const end = fileAround(state, to)?.end ?? to;
  if (start !== from || end !== to) {
    return anchor <= head ? EditorSelection.single(start, end) : EditorSelection.single(end, start);
  }
  // A line's own marks are selected only with all of the line.
  const line = state.doc.lineAt(from);
  if (to > line.to || to - from >= state.doc.length) return null;
  const read = (JSON.parse(notesLines(line.text)) as NotesLine[])[0];
  const content = line.from + read.prefix.end;
  if (read.file || from >= content) return null;
  return EditorSelection.single(Math.max(anchor, content), Math.max(head, content));
}

/** A file is a card that is selected whole, with no caret shown, so a
 *  caret on its line stands in one place: after it, where typing and
 *  Return go on under it. Two files keep the place before them as well.
 *  One that leads the notes, which is the one way to write over it. And
 *  one that ends them: there is no line under it to go on to, so after
 *  it is a place of its own, drawn as a caret on a line under the card
 *  (`fileEnd`), and before it is the card selected. */
export function fileCaretPlace(state: EditorState, at: number): number {
  const line = state.doc.lineAt(at);
  if (at !== line.from || line.from === 0 || line.to === state.doc.length) return at;
  return lineAt(state, at).file ? line.to : at;
}

/** Whether a caret at `at` is after the file that ends the notes: the
 *  place where they are gone on with. */
export function fileEnd(state: EditorState, at: number): boolean {
  return at === state.doc.length && state.doc.lineAt(at).length > 0 && lineAt(state, at).file !== undefined;
}

/** What is typed with a card selected goes under it, as everywhere: the
 *  card that ends the notes is selected from before it, where the rules
 *  would write over it. */
function underSelectedFile(state: EditorState, at: Stretch): Stretch {
  if (at.start !== at.end) return at;
  const line = state.doc.lineAt(at.start);
  const selected =
    at.start === line.from && line.from > 0 && line.to === state.doc.length && line.length > 0;
  return selected && lineAt(state, at.start).file ? { start: line.to, end: line.to } : at;
}

const WRITES = new Set<Command["type"]>(["typed", "newline", "lineBreak", "paste", "file"]);

/** The file whose line `at` is inside of. */
function fileAround(state: EditorState, at: number): Stretch | null {
  const line = state.doc.lineAt(at);
  if (at === line.from || at === line.to) return null;
  const read = (JSON.parse(notesLines(line.text)) as NotesLine[])[0];
  return read.file ? { start: line.from, end: line.to } : null;
}

/** The style picked at the caret (⌘B with nothing selected), or gone on
 *  with after a space: what is typed there next. Gone once the caret
 *  moves. */
const setTypingStyle = StateEffect.define<NotesStyle | null>();
export const typingStyle = StateField.define<NotesStyle | null>({
  create: () => null,
  update(value, tr) {
    for (const e of tr.effects) if (e.is(setTypingStyle)) return e.value;
    return tr.selection || tr.docChanged ? null : value;
  },
});

/** The style of what is typed next. */
export function styleHere(state: EditorState): NotesStyle {
  const { from } = state.selection.main;
  return (
    state.field(typingStyle) ?? (JSON.parse(notesStyleAt(notesText(state), from)) as NotesStyle)
  );
}

/** Whether the selection, or what is typed next, is in `style`. */
export function isStyled(state: EditorState, style: InlineName): boolean {
  const { from, to, empty } = state.selection.main;
  return empty ? styleHere(state)[style] : notesStyled(notesText(state), from, to, style);
}

// ---------- commands ----------

/** A change worked out by the rules, or one from outside: let through as
 *  it is. */
export const settled = Annotation.define<boolean>();
/** A change made elsewhere. */
export const remote = Annotation.define<boolean>();

function outcome(text: string, at: Stretch, command: Command): Outcome | null {
  const out = notesCommand(text, at.start, at.end, JSON.stringify(command));
  return out === undefined ? null : (JSON.parse(out) as Outcome);
}

const USER_EVENT: Partial<Record<Command["type"], string>> = {
  typed: "input.type",
  backspace: "delete.backward",
  delete: "delete.forward",
  remove: "delete.selection",
  paste: "input.paste",
};

/** The transaction a command makes; null when it does nothing there.
 *  Over the selection, or `at`. */
export function commandSpec(
  state: EditorState,
  command: Command,
  at?: Stretch,
): TransactionSpec | null {
  const { from, to } = state.selection.main;
  const where = at ?? { start: from, end: to };
  const done = outcome(
    notesText(state),
    WRITES.has(command.type) ? underSelectedFile(state, where) : where,
    command,
  );
  if (!done) return null;
  const event = USER_EVENT[command.type] ?? "input";
  // Runs of typing and of deleting are one step of Undo; anything else
  // is a step of its own.
  const run = command.type === "typed" || command.type === "backspace" || command.type === "delete";
  return {
    changes: { from: done.range.start, to: done.range.end, insert: state.toText(done.text) },
    selection: { anchor: done.selection.start, head: done.selection.end },
    effects: setTypingStyle.of(done.next ?? null),
    annotations: [
      settled.of(true),
      Transaction.userEvent.of(event),
      ...(run ? [] : [isolateHistory.of("full" as const)]),
    ],
    scrollIntoView: true,
  };
}

/** ⌘B and its like: over a selection, or for what is typed next. */
export function toggleSpec(state: EditorState, style: InlineName): TransactionSpec | null {
  if (!state.selection.main.empty) return commandSpec(state, { type: "toggle", style: { type: style } });
  const now = styleHere(state);
  return { effects: setTypingStyle.of({ ...now, [style]: !now[style] }) };
}

/** Tick the check line at `at`, the selection left where it is. */
export function tickSpec(state: EditorState, at: number): TransactionSpec | null {
  const spec = commandSpec(state, { type: "tick" }, { start: at, end: at });
  return spec && { ...spec, selection: undefined, scrollIntoView: false };
}

/** A pick from the `/` menu: the `/` at `slash` and the filter go, and
 *  the line takes the type, as one change. */
export function pickKindSpec(
  state: EditorState,
  slash: number,
  kind: LineKind,
): TransactionSpec | null {
  const caret = state.selection.main.head;
  if (caret <= slash) return null;
  const cut = commandSpec(state, { type: "remove" }, { start: slash, end: caret });
  if (!cut) return null;
  const without = state.update(cut);
  const set = commandSpec(without.state, { type: "setKind", kind });
  if (!set) return cut;
  const both = without.state.update(set);
  return {
    ...set,
    changes: without.changes.compose(both.changes),
    selection: both.newSelection,
  };
}

/** One change of a transaction the rules had no part in, as a command. */
function asCommand(tr: Transaction): { command: Command; at: Stretch } | null {
  const found: { from: number; to: number; text: string }[] = [];
  tr.changes.iterChanges((from, to, _a, _b, inserted) =>
    found.push({ from, to, text: inserted.toString() }),
  );
  if (found.length !== 1) return null;
  const { from, to, text } = found[0];
  const state = tr.startState;
  let at = { start: from, end: to };
  if (text === "") return { command: { type: "remove" }, at };
  // The browser may have put it on the other side of marks from where
  // the caret stands: it was typed at the caret.
  const caret = state.selection.main;
  if (from === to && caret.empty && caretPlace(state, from) === caretPlace(state, caret.head)) {
    at = { start: caret.head, end: caret.head };
  }
  if (text === "\n") return { command: { type: "newline" }, at };
  if (text.includes("\n")) return { command: { type: "paste", text }, at };
  return { command: { type: "typed", text, style: state.field(typingStyle) }, at };
}

/** Every transaction by the rules: a change the browser made is made by
 *  what is seen, and a caret stands where it is seen to. Text an input
 *  method is composing is left alone until it is done
 *  (`composedSpec`). */
const rules = EditorState.transactionFilter.of((tr) => {
  if (tr.annotation(settled) || tr.isUserEvent("input.type.compose")) return tr;
  if (tr.docChanged) {
    if (!tr.isUserEvent("input") && !tr.isUserEvent("delete") && !tr.isUserEvent("move")) return tr;
    const made = asCommand(tr);
    return (made && commandSpec(tr.startState, made.command, made.at)) ?? tr;
  }
  if (!tr.selection) return tr;
  const placed = placedSelection(tr.startState, tr.newSelection);
  return placed ? [tr, { selection: placed, sequential: true }] : tr;
});

/** What an input method composed, once it is done, made again by the
 *  rules: `composed` is what it did to the text before. Null when it
 *  stands right as it is. */
export function composedSpec(
  before: EditorState,
  composed: ChangeSet,
  now: EditorState,
): TransactionSpec | null {
  const made = asCommand(before.update({ changes: composed, filter: false }));
  if (!made) return null;
  const spec = commandSpec(before, made.command, made.at);
  if (!spec) return null;
  const meant = before.update(spec);
  const change = replaceChange(notesText(now), notesText(meant.state));
  if (!change && now.selection.main.head === meant.newSelection.main.head) return null;
  return {
    changes: change ?? undefined,
    selection: meant.newSelection,
    effects: spec.effects,
    annotations: [settled.of(true), Transaction.userEvent.of("input.type")],
  };
}

/** The one stretch in which two texts differ. */
export function replaceChange(
  old: string,
  now: string,
): { from: number; to: number; insert: string } | null {
  if (old === now) return null;
  const most = Math.min(old.length, now.length);
  let head = 0;
  while (head < most && old[head] === now[head]) head++;
  if (head > 0 && /[\ud800-\udbff]/.test(old[head - 1])) head--;
  let tail = 0;
  while (tail < most - head && old[old.length - 1 - tail] === now[now.length - 1 - tail]) tail++;
  if (tail > 0 && /[\udc00-\udfff]/.test(old[old.length - tail])) tail--;
  return { from: head, to: old.length - tail, insert: now.slice(head, now.length - tail) };
}

// ---------- changes and the core's deltas ----------

export function changesToOps(changes: ChangeSet): NotesDeltaOp[] {
  const ops: NotesDeltaOp[] = [];
  let at = 0;
  changes.iterChanges((from, to, _a, _b, inserted) => {
    if (from > at) ops.push({ retain: from - at });
    if (to > from) ops.push({ delete: to - from });
    if (inserted.length) ops.push({ insert: inserted.toString() });
    at = to;
  });
  return ops;
}

export function opsToChanges(ops: readonly NotesDeltaOp[], length: number): ChangeSet {
  const changes: { from: number; to?: number; insert?: string }[] = [];
  let at = 0;
  for (const op of ops) {
    if ("retain" in op) at += op.retain;
    else if ("insert" in op) changes.push({ from: at, insert: op.insert });
    else {
      changes.push({ from: at, to: at + op.delete });
      at += op.delete;
    }
  }
  return ChangeSet.of(changes, length, "\n");
}

/** A change made elsewhere, the caret carried along: text put in where
 *  the caret is goes before it. No step of Undo here. */
export function remoteSpec(state: EditorState, changes: ChangeSet): TransactionSpec {
  const moved = state.selection.map(changes, 1);
  const after = state.update({ changes, filter: false }).state;
  return {
    changes,
    selection: placedSelection(after, moved) ?? moved,
    effects: setTypingStyle.of(state.field(typingStyle)),
    annotations: [settled.of(true), remote.of(true), Transaction.addToHistory.of(false)],
  };
}

// ---------- the state ----------

const past = new Compartment();

/** Forget the editor's own Undo (the caret has left, or the text is
 *  another item's): two transactions, off and on again. */
export const forgetHistory = [
  { effects: past.reconfigure([]) },
  { effects: past.reconfigure(history()) },
];

export function notesState(text: string, view: Extension = []): EditorState {
  return EditorState.create({
    doc: text,
    extensions: [
      // The core's only line break: a `\r` is a character like another,
      // or every offset after it would be off.
      EditorState.lineSeparator.of("\n"),
      linesField,
      typingStyle,
      past.of(history()),
      rules,
      view,
    ],
  });
}
