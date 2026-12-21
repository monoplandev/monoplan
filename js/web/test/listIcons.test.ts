import { describe, expect, test } from "bun:test";

import { encodeListIcon, LIST_ICONS, parseListIcon } from "../src/listIcons.ts";

describe("list icons", () => {
  test("70 icons, file first", () => {
    expect(LIST_ICONS.length).toBe(70);
    expect(LIST_ICONS[0].name).toBe("file");
  });

  test("round-trips a name and a colour", () => {
    expect(parseListIcon("svg:tree:green")).toEqual({ name: "tree", color: "green" });
    expect(encodeListIcon({ name: "tree", color: "green" })).toBe("svg:tree:green");
    expect(encodeListIcon({ name: "dog" })).toBe("svg:dog");
  });

  test("the default clears the register; a coloured default does not", () => {
    expect(encodeListIcon({ name: "file" })).toBe("");
    expect(encodeListIcon({ name: "file", color: "red" })).toBe("svg:file:red");
  });

  test("unset, emoji and unknown values read as the default", () => {
    for (const v of [undefined, "", "🛒", "svg:nope", "svg:"]) {
      expect(parseListIcon(v)).toEqual({ name: "file" });
    }
    expect(parseListIcon("svg:dog:mauve")).toEqual({ name: "dog" });
  });
});
