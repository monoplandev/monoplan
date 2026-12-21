// Nested lists in the web store and the tree layout
// (`spec/nested-lists-plan.md`): the resolved parent through boot and
// events, `placeList` as one undo step, and `listTree`'s order and fold.

import { describe, expect, test } from "bun:test";

import { Dek, Doc, Replica } from "@monoplan/core/wasm";
import type { ReplicaStorage } from "@monoplan/core/wasm";
import { MemReplicaStorage } from "../../core/test/mem-replica-storage.ts";
import { createSyncedApp, type ListView } from "../src/sync/store.ts";
import { listDrop, listTree, type DropRow } from "../src/listTree.ts";

const DOC_ID = "00000000-0000-0000-0000-000000000000";

function replicaFrom(doc: Doc): Replica {
  return new Replica(
    doc,
    DOC_ID,
    Dek.generate(),
    new MemReplicaStorage() as unknown as ReplicaStorage,
  );
}

const shape = (rows: ReturnType<typeof listTree>) =>
  rows.map((r) => [r.list.name, r.depth, r.childCount] as const);

describe("store nested lists", () => {
  test("the snapshot carries the resolved parent", () => {
    const doc = Doc.create();
    const p = doc.addList("P");
    const c = doc.addList("C");
    doc.placeList(c, p, undefined);
    const app = createSyncedApp(replicaFrom(doc));
    expect(app.state.listsById[c]?.parent).toBe(p);
    expect(app.state.listsById[p]?.parent).toBeUndefined();
  });

  test("placeList nests, events follow, one undo step", () => {
    const doc = Doc.create();
    const p = doc.addList("P");
    const t = doc.addList("T");
    const c = doc.addList("C");
    const app = createSyncedApp(replicaFrom(doc));
    app.placeList(c, p, null);
    expect(app.state.listsById[c]?.parent).toBe(p);
    expect(app.state.listsOrder).toEqual([p, c, t]);
    app.undo();
    expect(app.state.listsById[c]?.parent).toBeUndefined();
    expect(app.state.listsOrder).toEqual([p, t, c]);
  });

  test("archiving a parent drops its child to top level", () => {
    const doc = Doc.create();
    const p = doc.addList("P");
    const c = doc.addList("C");
    const app = createSyncedApp(replicaFrom(doc));
    app.placeList(c, p, null);
    app.setListArchived(p, true);
    expect(app.state.listsById[c]?.parent).toBeUndefined();
    app.setListArchived(p, false);
    expect(app.state.listsById[c]?.parent).toBe(p);
  });
});

describe("listTree", () => {
  const list = (id: string, extra: Partial<ListView> = {}): ListView => ({
    id,
    name: id.toUpperCase(),
    createdAt: 0,
    ...extra,
  });

  test("children follow their parent wherever their rows sit, archived left out", () => {
    const byId = {
      c1: list("c1", { parent: "p" }),
      p: list("p"),
      t: list("t"),
      c2: list("c2", { parent: "p" }),
      old: list("old", { archivedAt: 1 }),
    };
    expect(shape(listTree(["c1", "p", "t", "c2", "old"], byId))).toEqual([
      ["P", 0, 2],
      ["C1", 1, 0],
      ["C2", 1, 0],
      ["T", 0, 0],
    ]);
  });

  test("a fold keeps the parent row and drops the children", () => {
    const byId = { p: list("p"), c: list("c", { parent: "p" }) };
    expect(shape(listTree(["p", "c"], byId, (id) => id === "p"))).toEqual([["P", 0, 1]]);
  });

  test("a parent the store doesn't show at top level leaves the child at top level", () => {
    const byId = {
      a: list("a", { parent: "gone" }),
      b: list("b", { parent: "a" }),
      p: list("p", { archivedAt: 1 }),
      c: list("c", { parent: "p" }),
    };
    expect(shape(listTree(["a", "b", "p", "c"], byId))).toEqual([
      ["A", 0, 0],
      ["B", 0, 0],
      ["C", 0, 0],
    ]);
  });
});

describe("listDrop", () => {
  // P with children c1, c2; T; U.
  const rows: DropRow[] = [
    { id: "P", depth: 0 },
    { id: "c1", depth: 1, parent: "P" },
    { id: "c2", depth: 1, parent: "P" },
    { id: "T", depth: 0 },
    { id: "U", depth: 0 },
  ];
  const childless = () => false;
  const hasKids = (id: string) => id === "P";

  test("a drag at depth 1 joins the group above, before the row under the gap", () => {
    expect(listDrop(rows, ["U"], "c2", 1, childless)).toEqual([
      { id: "U", parent: "P", before: "c2" },
    ]);
  });

  test("a drag at depth 1 below a group's last child goes to the group's end", () => {
    expect(listDrop(rows, ["U"], "T", 1, childless)).toEqual([
      { id: "U", parent: "P", before: null },
    ]);
  });

  test("a drag at depth 1 below a childless list makes it the parent", () => {
    expect(listDrop(rows, ["c1"], "U", 1, childless)).toEqual([
      { id: "c1", parent: "T", before: null },
    ]);
    // At the very end, under U.
    expect(listDrop(rows, ["c1"], null, 1, childless)).toEqual([
      { id: "c1", parent: "U", before: null },
    ]);
  });

  test("a drag at depth 0 goes to top level above the row under the gap", () => {
    expect(listDrop(rows, ["c2"], "T", 0, childless)).toEqual([
      { id: "c2", parent: null, before: "T" },
    ]);
    expect(listDrop(rows, ["c1"], null, 0, childless)).toEqual([
      { id: "c1", parent: null, before: null },
    ]);
  });

  test("a parent dragged with its children is one call, the children ride", () => {
    expect(listDrop(rows, ["P", "c1", "c2"], null, 0, hasKids)).toEqual([
      { id: "P", parent: null, before: null },
    ]);
  });

  test("a multi-drag keeps its order", () => {
    expect(listDrop(rows, ["T", "U"], "c1", 1, childless)).toEqual([
      { id: "T", parent: "P", before: "c1" },
      { id: "U", parent: "P", before: "c1" },
    ]);
  });

  test("a keyboard move lands in the group of the row under the gap", () => {
    expect(listDrop(rows, ["U"], "c2", undefined, childless)).toEqual([
      { id: "U", parent: "P", before: "c2" },
    ]);
    expect(listDrop(rows, ["c1"], "T", undefined, childless)).toEqual([
      { id: "c1", parent: null, before: "T" },
    ]);
  });

  test("a keyboard move of a list with children inside a group lands after it", () => {
    const withQ: DropRow[] = [...rows, { id: "Q", depth: 0 }];
    expect(listDrop(withQ, ["Q"], "c2", undefined, (id) => id === "Q")).toEqual([
      { id: "Q", parent: null, before: "T" },
    ]);
  });
});
