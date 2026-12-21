// A row's checklist count, through the wasm boundary. The rule itself
// is tested in the core (`notes::checks`).

import { expect, test } from "bun:test";
import { checkCount } from "../src/notesChecks.ts";

test("a row counts its notes' checklist lines", () => {
  expect(checkCount("")).toBeNull();
  expect(checkCount("- a list\nand [x] text")).toBeNull();
  expect(checkCount("Trip\n- [x] passport\n\t- [ ] charger\n- [ ] ")).toEqual({
    done: 1,
    total: 2,
  });
});
