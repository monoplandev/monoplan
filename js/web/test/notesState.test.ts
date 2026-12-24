import { describe, expect, test } from "bun:test";
import { undo } from "@codemirror/commands";
import { ChangeSet, EditorSelection, type EditorState, type TransactionSpec } from "@codemirror/state";
import {
  changesToOps,
  type Command,
  commandSpec,
  composedSpec,
  fileCaretPlace,
  fileEnd,
  forgetHistory,
  isStyled,
  linesField,
  notesState,
  opsToChanges,
  passedOnlyMarks,
  pickKindSpec,
  remoteSpec,
  tickSpec,
  toggleSpec,
} from "../src/notesState.ts";
import { applyDelta } from "../src/notesDelta.ts";

// `|` in a text stands for the caret, two of them for a selection.
function parse(marked: string): EditorState {
  const parts = marked.split("|");
  const from = parts[0].length;
  const to = parts.length > 2 ? from + parts[1].length : from;
  const state = notesState(parts.join(""));
  // As it is: a test may put the caret where the rules would not.
  return state.update({ selection: { anchor: from, head: to }, filter: false }).state;
}

function show(state: EditorState): string {
  const text = state.doc.toString();
  const { from, to } = state.selection.main;
  const end = from === to ? "" : `${text.slice(from, to)}|`;
  return `${text.slice(0, from)}|${end}${text.slice(to)}`;
}

const does = (state: EditorState, spec: TransactionSpec | null): EditorState =>
  spec ? state.update(spec).state : state;
const run = (from: string, command: Command): string => {
  const state = parse(from);
  return show(does(state, commandSpec(state, command)));
};
// As the browser puts typed text in.
const input = (state: EditorState, text: string): EditorState => {
  const { from, to } = state.selection.main;
  return state.update({
    changes: { from, to, insert: text },
    selection: { anchor: from + text.length },
    userEvent: "input.type",
  }).state;
};
const types = (from: string, keys: string): string => show([...keys].reduce(input, parse(from)));

describe("what the browser types goes by the rules", () => {
  test("bold goes on, over a space too", () => {
    expect(types("**bold|**", "er")).toBe("**bolder|**");
    expect(types("**bold|**", " ")).toBe("**bold** |");
    expect(types("**bold|**", " as")).toBe("**bold as|**");
  });
  test("put on the far side of the marks, it is still at the caret", () => {
    const state = parse("**bold|** x");
    const typed = state.update({
      changes: { from: 8, insert: "er" },
      selection: { anchor: 10 },
      userEvent: "input.type",
    }).state;
    expect(show(typed)).toBe("**bolder|** x");
  });
  test("a deletion leaves no broken marks", () => {
    const state = parse("**a|** b");
    const cut = state.update({ changes: { from: 2, to: 3 }, userEvent: "delete.backward" }).state;
    expect(show(cut)).toBe("| b");
  });
  test("an autocorrection keeps the style", () => {
    const state = parse("**teh| x**");
    const fixed = state.update({
      changes: { from: 2, to: 5, insert: "the" },
      userEvent: "input.type",
    }).state;
    expect(fixed.doc.toString()).toBe("**the x**");
  });
  test("a line break continues a list", () => {
    const state = parse("- a|");
    const next = state.update({ changes: { from: 3, insert: "\n" }, userEvent: "input" }).state;
    expect(show(next)).toBe("- a\n- |");
  });
});

test("the caret stands where it is seen to", () => {
  const at = (text: string, n: number): string =>
    show(notesState(text).update({ selection: { anchor: n } }).state);
  expect(at("- [ ] b", 0)).toBe("- [ ] |b");
  expect(at("a **b** c", 7)).toBe("a **b|** c");
  expect(at("[a](https://x.y) b", 2)).toBe("[a](https://x.y)| b");
  // A line's marks are selected only with all of the line.
  const all = notesState("- a\n- b");
  const part = all.update({ selection: EditorSelection.single(3, 0) }).state;
  expect(show(part)).toBe("- |a|\n- b");
  expect(part.selection.main.head).toBe(2);
  expect(show(all.update({ selection: { anchor: 0, head: 7 } }).state)).toBe("|- a\n- b|");
});

test("commands", () => {
  expect(run("**a|b**", { type: "newline" })).toBe("**a**\n**|b**");
  expect(run("- |a", { type: "backspace" })).toBe("|a");
  expect(run("- |a", { type: "indent" })).toBe("\t- |a");
  expect(run("a |b|", { type: "paste", text: "https://x.y" })).toBe("a [|b|](https://x.y)");
  expect(run("a|", { type: "indent" })).toBe("a|");
  expect(run("[] |", { type: "shorthand" })).toBe("- [ ] |");
});

test("a style picked at the caret is for what is typed next", () => {
  let state = parse("a |");
  state = does(state, toggleSpec(state, "bold"));
  expect(isStyled(state, "bold")).toBe(true);
  expect(show(input(state, "b"))).toBe("a **b|**");
  // Gone once the caret moves.
  state = state.update({ selection: { anchor: 0 } }).state;
  expect(isStyled(state, "bold")).toBe(false);
});

test("a tick leaves the caret, a pick from the menu takes the slash", () => {
  let state = parse("- [ ] a\nb|c");
  state = does(state, tickSpec(state, 0));
  expect(show(state)).toBe("- [x] a\nb|c");
  state = parse("a /hea|");
  expect(show(does(state, pickKindSpec(state, 2, { type: "heading", value: 2 })))).toBe("## a |");
});

test("only the lines read know what is hidden", () => {
  const state = notesState("a **b** c");
  expect(state.field(linesField).lines[0].spans.length).toBe(1);
  expect(passedOnlyMarks(state, 1, 4)).toBe(true);
  expect(passedOnlyMarks(state, 1, 5)).toBe(false);
  expect(passedOnlyMarks(state, 1, 2)).toBe(false);
});

test("a \\r is a character, so offsets stay the core's", () => {
  const state = notesState("a\r\nb");
  expect(state.doc.length).toBe(4);
  expect(state.doc.toString()).toBe("a\r\nb");
});

describe("undo", () => {
  const undone = (state: EditorState): EditorState => {
    undo({ state, dispatch: (tr) => (state = tr.state) });
    return state;
  };
  test("takes back what was typed here and not what came from elsewhere", () => {
    let state = input(parse("a|"), "b");
    state = state.update(remoteSpec(state, opsToChanges([{ insert: "x" }], 2))).state;
    expect(show(state)).toBe("xab|");
    expect(show(undone(state))).toBe("xa|");
  });
  test("is forgotten when the caret leaves", () => {
    let state = input(parse("a|"), "b");
    for (const spec of forgetHistory) state = state.update(spec).state;
    expect(undone(state).doc.toString()).toBe("ab");
  });
});

test("a change made elsewhere carries the caret along", () => {
  const after = (from: string, ops: Parameters<typeof opsToChanges>[0]): string => {
    const state = parse(from);
    return show(state.update(remoteSpec(state, opsToChanges(ops, state.doc.length))).state);
  };
  expect(after("abc|d", [{ insert: "xy" }])).toBe("xyabc|d");
  expect(after("abc|d", [{ retain: 3 }, { insert: "xy" }])).toBe("abcxy|d");
  expect(after("abc|d", [{ retain: 4 }, { insert: "xy" }])).toBe("abc|dxy");
  expect(after("ab|cd", [{ retain: 1 }, { delete: 2 }])).toBe("a|d");
  // The line became a list line under it.
  expect(after("|a", [{ insert: "- " }])).toBe("- |a");
});

test("composed text is put right once it is done", () => {
  const before = parse("**ab|**");
  const compose = (text: string): [ChangeSet, EditorState] => {
    const tr = before.update({
      changes: { from: 4, insert: text },
      selection: { anchor: 4 + text.length },
      userEvent: "input.type.compose",
    });
    return [tr.changes, tr.state];
  };
  let [changes, now] = compose("日 ");
  expect(now.doc.toString()).toBe("**ab日 **");
  expect(show(does(now, composedSpec(before, changes, now)))).toBe("**ab日** |");
  [changes, now] = compose("日");
  expect(composedSpec(before, changes, now)).toBeNull();
});

test("changes and deltas say the same", () => {
  const text = "one two three";
  const changes = ChangeSet.of([{ from: 0, to: 3, insert: "1" }, { from: 8, insert: "x" }], text.length);
  const ops = changesToOps(changes);
  expect(applyDelta(text, ops)).toBe("1 two xthree");
  expect(changesToOps(opsToChanges(ops, text.length))).toEqual(ops);
});

test("a file's line is a block", () => {
  const file = { id: "0123456789abcdef0123456789abcdef", name: "a.png", image: true };
  const line = `![a.png](file:${file.id})`;
  expect(run("a|b", { type: "file", file })).toBe(`a\n${line}|\nb`);
  expect(run(`${line}|`, { type: "typed", text: "x" })).toBe(`${line}\nx|`);
  expect(run(`${line}|`, { type: "backspace" })).toBe("|");
  const [read] = parse(`${line}|`).field(linesField).lines;
  expect(read.kind).toEqual({ type: "file" });
  expect(read.file).toEqual(file);
});

test("a caret on a file's line stands after it", () => {
  const line = "[a.pdf](file:0123456789abcdef0123456789abcdef)";
  const state = notesState(`one\n${line}\ntwo`);
  const put = (at: number) => state.update({ selection: { anchor: at } }).state.selection.main.head;
  // Put before the file, it goes after: the card is selected whole.
  expect(put(4)).toBe(4 + line.length);
  expect(put(4 + line.length)).toBe(4 + line.length);
  expect(fileCaretPlace(state, 3)).toBe(3);
  // A file that leads the notes keeps the place before it, to write over it.
  const first = notesState(`${line}\ntwo`);
  expect(first.update({ selection: { anchor: 0 } }).state.selection.main.head).toBe(0);
  // So does one that ends them: before it is the card, after it the
  // place the notes are gone on from.
  const last = notesState(`one\n${line}`);
  expect(last.update({ selection: { anchor: 4 } }).state.selection.main.head).toBe(4);
  expect(fileEnd(last, 4)).toBe(false);
  expect(fileEnd(last, 4 + line.length)).toBe(true);
  expect(fileEnd(state, 4 + line.length)).toBe(false);
  // Typed with that card selected, it goes under it all the same.
  const typed = last.update({ selection: { anchor: 4 }, filter: false }).state;
  expect(does(typed, commandSpec(typed, { type: "typed", text: "x" })).doc.toString()).toBe(
    `one\n${line}\nx`,
  );
});
