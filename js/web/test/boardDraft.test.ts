import { describe, expect, test } from "bun:test";

import { planBoardDraft } from "../src/boardDraft.ts";

describe("planBoardDraft", () => {
  // Open order with the lane's cards at 1, 3 and 4.
  const open = ["x", "a", "y", "b", "c", "z"];
  const inLane = (id: string) => id === "a" || id === "b" || id === "c";

  test("top goes just above the lane's first card", () => {
    expect(planBoardDraft(open, inLane, "top")).toEqual({ slot: 0, index: 1 });
  });

  test("end goes just below the lane's last card", () => {
    expect(planBoardDraft(open, inLane, "end")).toEqual({ slot: 3, index: 5 });
  });

  test("after a card goes straight below it", () => {
    expect(planBoardDraft(open, inLane, { after: "a" })).toEqual({ slot: 1, index: 2 });
    expect(planBoardDraft(open, inLane, { after: "c" })).toEqual({ slot: 3, index: 5 });
  });

  test("after a card of another lane, or an unknown one, reads as the end", () => {
    expect(planBoardDraft(open, inLane, { after: "y" })).toEqual({ slot: 3, index: 5 });
    expect(planBoardDraft(open, inLane, { after: "gone" })).toEqual({ slot: 3, index: 5 });
  });

  test("an empty lane takes the top or the end of the list", () => {
    const none = () => false;
    expect(planBoardDraft(open, none, "top")).toEqual({ slot: 0, index: 0 });
    expect(planBoardDraft(open, none, "end")).toEqual({ slot: 0, index: 6 });
    expect(planBoardDraft([], none, "end")).toEqual({ slot: 0, index: 0 });
  });
});
