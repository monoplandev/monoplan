// Depth from the gap (`src/dnd/core/depth.ts`,
// `spec/nested-lists-plan.md` "Drag"): the clamp at each kind of gap,
// the group a nesting drop joins, a drag that can't nest, and a
// parent's riders.

import { describe, expect, test } from "bun:test";

import { canNest, resolveDepthDrop, withRiders, type DndDepthPolicy } from "../src/dnd/core/depth.ts";

// The sidebar's shape: P with children c1, c2; T childless; U childless.
const depths: Record<string, number> = { P: 0, c1: 1, c2: 1, T: 0, U: 0 };
const kids: Record<string, string[]> = { P: ["c1", "c2"] };
const policy: DndDepthPolicy = {
  indent: 24,
  maxDepth: 1,
  depthOf: (k) => depths[String(k)] ?? 0,
  childrenOf: (k) => kids[String(k)] ?? [],
};
// The collapsed order of a drag of some childless list X (not shown).
const order = ["P", "c1", "c2", "T", "U"];
const drop = (index: number, dx: number, startDepth = 0, canNest = true) =>
  resolveDepthDrop(order, index, startDepth, dx, canNest, policy);

describe("resolveDepthDrop", () => {
  test("the top gap is always top level", () => {
    expect(drop(0, 200)).toEqual({ index: 0, depth: 0, group: [] });
  });

  test("between a parent and its first child the depth is pinned to 1", () => {
    expect(drop(1, -200, 1)).toEqual({ index: 1, depth: 1, group: ["P", "c1", "c2"] });
    expect(drop(1, 0)).toEqual({ index: 1, depth: 1, group: ["P", "c1", "c2"] });
  });

  test("below a group's last child: left takes it out, neutral or right keeps it in", () => {
    // A child dragged from inside the group (start depth 1).
    expect(drop(3, 0, 1).depth).toBe(1);
    expect(drop(3, 30, 1).depth).toBe(1);
    expect(drop(3, -24, 1)).toEqual({ index: 3, depth: 0, group: [] });
    // A top-level list dragged there joins only when moved right.
    expect(drop(3, 0, 0).depth).toBe(0);
    expect(drop(3, 13, 0)).toEqual({ index: 3, depth: 1, group: ["P", "c1", "c2"] });
  });

  test("below a childless top-level list, right makes it that list's first child", () => {
    expect(drop(4, 0).depth).toBe(0);
    expect(drop(4, 24)).toEqual({ index: 4, depth: 1, group: ["T"] });
    // Never deeper than maxDepth.
    expect(drop(4, 500).depth).toBe(1);
  });

  test("at the end below a childless list", () => {
    expect(drop(5, 24)).toEqual({ index: 5, depth: 1, group: ["U"] });
    expect(drop(5, -24, 1).depth).toBe(0);
  });

  test("a drag that can't nest skips the gaps inside a group", () => {
    // Inside P's group: moved down past it, at top level.
    expect(drop(1, 0, 0, false)).toEqual({ index: 3, depth: 0, group: [] });
    expect(drop(2, 100, 0, false)).toEqual({ index: 3, depth: 0, group: [] });
    // Elsewhere: top level whatever the sideways movement.
    expect(drop(4, 100, 0, false)).toEqual({ index: 4, depth: 0, group: [] });
  });

  test("an index past the end is clamped to the end", () => {
    expect(drop(99, 0).index).toBe(5);
  });
});

describe("withRiders", () => {
  test("a dragged parent carries its children, in order, once", () => {
    expect(withRiders(order, ["P"], policy)).toEqual(["P", "c1", "c2"]);
    expect(withRiders(order, ["c2", "P"], policy)).toEqual(["P", "c1", "c2"]);
    expect(withRiders(order, ["T", "c1"], policy)).toEqual(["c1", "T"]);
  });
});

describe("canNest", () => {
  test("a parent can't nest, a childless list can", () => {
    expect(canNest(["P"], policy)).toBe(false);
    expect(canNest(["T"], policy)).toBe(true);
  });

  test("a folded parent (no shown children) can't nest when the host says it has some", () => {
    const folded: DndDepthPolicy = { ...policy, childrenOf: () => [] };
    expect(canNest(["P"], folded)).toBe(true);
    expect(canNest(["P"], { ...folded, hasChildren: (k) => k === "P" })).toBe(false);
  });
});
