import { expect, test } from "bun:test";
import type { EditorState } from "@codemirror/state";
import { NotesBridge } from "../src/notesBridge.ts";
import { applyDelta, type NotesDeltaOp } from "../src/notesDelta.ts";
import { notesState, remoteSpec } from "../src/notesState.ts";

// An editor and a core, as the task surface joins them.
function join(text: string) {
  const both = { core: text, composing: false, state: notesState(text) as EditorState };
  const bridge = new NotesBridge(text, {
    send: (ops) => (both.core = applyDelta(both.core, ops)),
    show: (changes) => (both.state = both.state.update(remoteSpec(both.state, changes)).state),
    isComposing: () => both.composing,
  });
  return {
    both,
    bridge,
    shown: () => both.state.doc.toString(),
    type(from: number, to: number, insert: string) {
      const tr = both.state.update({ changes: { from, to, insert }, filter: false });
      both.state = tr.state;
      bridge.local(tr.changes);
    },
    elsewhere(ops: NotesDeltaOp[]) {
      both.core = applyDelta(both.core, ops);
      bridge.remote(ops);
    },
  };
}

test("typing goes out and changes come in as they are made", () => {
  const e = join("ab");
  e.type(2, 2, "c");
  expect(e.both.core).toBe("abc");
  e.elsewhere([{ insert: "x" }]);
  expect(e.shown()).toBe("xabc");
  expect(e.bridge.synced).toBe("xabc");
});

test("both sides wait while composing, and nothing is lost", () => {
  const e = join("hello world");
  e.both.composing = true;
  e.type(5, 5, "日");
  e.type(5, 6, "日本");
  e.elsewhere([{ insert: ">> " }]);
  e.elsewhere([{ retain: 8 }, { insert: "!" }]);
  expect(e.shown()).toBe("hello日本 world");
  expect(e.both.core).toBe(">> hello! world");
  e.both.composing = false;
  e.bridge.settle();
  expect(e.shown()).toBe(">> hello!日本 world");
  expect(e.both.core).toBe(e.shown());
});

test("a text read afresh comes in as a change", () => {
  const e = join("abc");
  e.both.composing = true;
  e.type(3, 3, "d");
  e.both.core = "xabc";
  e.bridge.reread("xabc");
  e.bridge.settle(true);
  expect(e.shown()).toBe("xabcd");
  expect(e.both.core).toBe("xabcd");
});

test("whatever happens in whatever order, both end at one text", () => {
  let seed = 7;
  const random = (n: number): number => {
    seed = (Math.imul(seed, 1103515245) + 12345) >>> 0;
    return Math.floor((seed / 2 ** 32) * n);
  };
  for (let round = 0; round < 300; round++) {
    const e = join("one **two** three\n- four");
    const typed: string[] = [];
    for (let i = 0; i < 12; i++) {
      const word = String.fromCharCode(0x4e00 + round * 12 + i);
      switch (random(4)) {
        case 0:
          e.both.composing = !e.both.composing;
          if (!e.both.composing) e.bridge.settle();
          break;
        case 1: {
          const at = random(e.shown().length + 1);
          e.type(at, at, word);
          typed.push(word);
          break;
        }
        case 2:
          e.elsewhere([{ retain: random(e.both.core.length + 1) }, { insert: word }]);
          typed.push(word);
          break;
        case 3: {
          const at = random(e.both.core.length);
          // One of the first text's characters: what was typed stays.
          if (e.both.core.charCodeAt(at) < 0x4e00) e.elsewhere([{ retain: at }, { delete: 1 }]);
        }
      }
    }
    e.bridge.settle(true);
    expect(e.shown()).toBe(e.both.core);
    expect(e.bridge.synced).toBe(e.both.core);
    for (const word of typed) expect(e.shown()).toContain(word);
  }
});
