import { describe, expect, test } from "bun:test";
import { filesFilterAdmits, pickedFileDocs } from "../src/filesFilter.ts";

const shown = (picked: string[], open: string[]): string[] => {
  const now = pickedFileDocs(picked, open);
  return open.filter((id) => filesFilterAdmits(now, id));
};

describe("the Files page's workspace filter", () => {
  test("no pick shows every workspace", () => {
    expect(shown([], ["home", "team"])).toEqual(["home", "team"]);
  });

  test("picks narrow to those workspaces", () => {
    expect(shown(["team"], ["home", "team", "club"])).toEqual(["team"]);
    expect(shown(["home", "club"], ["home", "team", "club"])).toEqual(["home", "club"]);
  });

  test("a picked workspace that is not open filters nothing", () => {
    expect(shown(["gone"], ["home", "team"])).toEqual(["home", "team"]);
    expect(shown(["gone", "team"], ["home", "team"])).toEqual(["team"]);
  });
});
