import { describe, expect, test } from "bun:test";

import { lingerGroup, restoreCapturedPositions } from "../src/linger.ts";

function restore(
  live: string[],
  captured: Array<{ index: number; value: string }>,
): string[] {
  restoreCapturedPositions(live, captured);
  return live;
}

describe("restoreCapturedPositions", () => {
  test("restores a top-down Done sequence without moving later rows up", () => {
    expect(
      restore(
        ["a", "c", "e"],
        [
          { index: 1, value: "b" },
          { index: 2, value: "d" },
        ],
      ),
    ).toEqual(["a", "b", "c", "d", "e"]);
  });

  test("restores a bottom-up Done sequence", () => {
    expect(
      restore(
        ["a", "c", "e"],
        [
          { index: 3, value: "d" },
          { index: 1, value: "b" },
        ],
      ),
    ).toEqual(["a", "b", "c", "d", "e"]);
  });

  test("restores a mixed sequence using each capture-time index", () => {
    expect(
      restore(
        ["b", "d", "f"],
        [
          { index: 4, value: "e" },
          { index: 0, value: "a" },
          { index: 1, value: "c" },
        ],
      ),
    ).toEqual(["a", "b", "c", "d", "e", "f"]);
  });
});

describe("lingerGroup", () => {
  const W = 2_000;
  const close = (id: string, at: number) => ({ id, at });

  test("a burst of closes holds until the latest's beat", () => {
    const g = lingerGroup([close("a", 0), close("b", 1_500)], [], W);
    expect([...g.ids].sort()).toEqual(["a", "b"]);
    expect(g.expiry).toBe(3_500);
  });

  test("a close after a gap starts a fresh chain", () => {
    const g = lingerGroup([close("a", 0), close("b", 2_500)], [], W);
    expect([...g.ids]).toEqual(["b"]);
  });

  test("an un-check resets the beat", () => {
    const g = lingerGroup([close("a", 0)], [1_500], W);
    expect([...g.ids]).toEqual(["a"]);
    expect(g.expiry).toBe(3_500);
  });

  test("an un-check links closes either side of it", () => {
    const g = lingerGroup([close("a", 0), close("c", 3_000)], [1_500], W);
    expect([...g.ids].sort()).toEqual(["a", "c"]);
    expect(g.expiry).toBe(5_000);
  });

  test("an un-check after the beat ran out keeps nothing", () => {
    const g = lingerGroup([close("a", 0)], [2_500], W);
    expect(g.ids.size).toBe(0);
    expect(g.expiry).toBe(-Infinity);
  });

  test("un-checks alone linger nothing", () => {
    expect(lingerGroup([], [100], W).expiry).toBe(-Infinity);
  });
});
