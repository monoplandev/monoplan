// Files in the notes editor (`notesFiles.ts`, spec/notes-plan.md §5):
// where an upload's line lands, and how a file is selected.

import { expect, test } from "bun:test";
import type { EditorState } from "@codemirror/state";
import { changeFiles, filesIn, isImageType, landSpec, type Upload, uploadsField } from "../src/notesFiles.ts";
import { commandSpec, notesState } from "../src/notesState.ts";

const id = (n: number) => String(n).repeat(32);
const line = (n: number) => `[f${n}](file:${id(n)})`;
const file = (n: number) => ({ id: id(n), name: `f${n}`, image: false });

function open(marked: string): EditorState {
  const at = marked.indexOf("|");
  const state = notesState(marked.replace("|", ""), uploadsField);
  return state.update({ selection: { anchor: at } }).state;
}
const show = (state: EditorState): string => {
  const { head } = state.selection.main;
  const text = state.doc.toString();
  return `${text.slice(0, head)}|${text.slice(head)}`;
};
// Uploads 1..=n asked for at the caret.
function adding(state: EditorState, n: number): EditorState {
  const pos = state.selection.main.head;
  const uploads: Upload[] = Array.from({ length: n }, (_, i) => ({
    key: i + 1,
    batch: 0,
    pos,
    name: `f${i + 1}`,
  }));
  return state.update({ effects: changeFiles.of({ type: "add", uploads }) }).state;
}
const land = (state: EditorState, n: number): EditorState =>
  state.update(landSpec(state, n, file(n))!).state;
const typed = (state: EditorState, text: string): EditorState =>
  state.update(commandSpec(state, { type: "typed", text })!).state;

test("a file lands under the line it was asked for on", () => {
  expect(show(land(adding(open("|"), 1), 1))).toBe(`${line(1)}|`);
  expect(show(land(adding(open("a|\nb"), 1), 1))).toBe(`a\n${line(1)}|\nb`);
  expect(show(land(adding(open("a|b"), 1), 1))).toBe(`ab\n${line(1)}|`);
});

test("typing goes on while it uploads", () => {
  const state = typed(adding(open("a|\nz"), 1), "bc");
  expect(show(land(state, 1))).toBe(`abc|\n${line(1)}\nz`);
});

test("several land in order", () => {
  const state = adding(open("a|\nz"), 3);
  expect(show(land(land(land(state, 1), 2), 3))).toBe(
    `a\n${line(1)}\n${line(2)}\n${line(3)}|\nz`,
  );
});

test("one that failed or was for another text writes nothing", () => {
  let state = adding(open("a|"), 2);
  state = state.update({ effects: changeFiles.of({ type: "fail", key: 1, error: "Offline" }) }).state;
  expect(state.field(uploadsField).uploads[0].error).toBe("Offline");
  state = land(state, 2);
  expect(show(state)).toBe(`a\n${line(2)}|`);
  state = state.update({ effects: changeFiles.of({ type: "drop", key: 1 }) }).state;
  expect(state.field(uploadsField).uploads).toEqual([]);
  expect(landSpec(state, 1, file(1))).toBeNull();
});

test("a file is selected whole", () => {
  const state = open(`|a\n${line(1)}\nb`);
  const end = 2 + line(1).length;
  const select = (anchor: number, head: number) => {
    const { main } = state.update({ selection: { anchor, head } }).state.selection;
    return [main.anchor, main.head];
  };
  expect(select(2, end)).toEqual([2, end]);
  expect(select(end, 2)).toEqual([end, 2]);
  expect(select(1, 5)).toEqual([1, end]);
  expect(select(end + 1, 5)).toEqual([end + 1, 2]);
  expect(select(5, 5)).toEqual([end, end]);
});

test("what a paste is of", () => {
  const png = new File(["x"], "image.png", { type: "image/png" });
  const data = (files: File[], types: Record<string, string>) =>
    ({ files, getData: (type: string) => types[type] ?? "" }) as unknown as DataTransfer;
  expect(filesIn(null)).toEqual([]);
  expect(filesIn(data([png], { "text/plain": "image.png" }))).toEqual([png]);
  expect(filesIn(data([png], { "text/html": "<img>" }))).toEqual([png]);
  expect(filesIn(data([png], { "text/plain": "a", "text/html": "<b>a</b>" }))).toEqual([]);
  expect([isImageType("image/webp"), isImageType("image/svg+xml")]).toEqual([true, false]);
});
