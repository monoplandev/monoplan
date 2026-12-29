import { describe, expect, test } from "bun:test";
import type { FilePageRow } from "../src/filesPage.ts";
import {
  type FileSort,
  type FileSortKey,
  NEWEST,
  parseFileSort,
  resorted,
  sortFileRows,
  storedFileSort,
} from "../src/filesSort.ts";

const row = (id: string, name: string, size = 1, createdAt = 0, docId = "home"): FilePageRow => ({
  docId,
  file: { id, name, mime: "", size, createdAt },
  items: [],
});
const ids = (key: FileSortKey, ascending: boolean, rows: FilePageRow[]): string[] =>
  sortFileRows(rows, { key, ascending }, (d) => (d === "team" ? "Team" : "Personal"), "en").map(
    (r) => r.file.id,
  );

describe("sortFileRows", () => {
  test("names ignore case and read digits as numbers", () => {
    const rows = [row("ten", "scan 10"), row("b", "Beta"), row("two", "scan 2"), row("a", "alpha")];
    expect(ids("name", true, rows)).toEqual(["a", "b", "two", "ten"]);
    expect(ids("name", false, rows)).toEqual(["ten", "two", "b", "a"]);
  });

  test("added and size", () => {
    const rows = [row("a", "a", 5, 1), row("b", "b", 9, 2), row("c", "c", 1, 3)];
    expect(ids("added", false, rows)).toEqual(["c", "b", "a"]);
    expect(ids("added", true, rows)).toEqual(["a", "b", "c"]);
    expect(ids("size", false, rows)).toEqual(["b", "a", "c"]);
    expect(ids("size", true, rows)).toEqual(["c", "a", "b"]);
  });

  test("equal rows are newest first either way, then by id", () => {
    const rows = [
      row("old", "x", 1, 1, "team"),
      row("home", "x", 1, 2),
      row("new", "x", 1, 3, "team"),
      row("also", "x", 1, 3, "team"),
    ];
    expect(ids("workspace", true, rows)).toEqual(["home", "also", "new", "old"]);
    expect(ids("workspace", false, rows)).toEqual(["also", "new", "old", "home"]);
    expect(ids("name", false, rows)).toEqual(["also", "new", "home", "old"]);
  });
});

test("a click starts a column its own way, another turns it round", () => {
  const name = resorted(NEWEST, "name");
  expect(name).toEqual({ key: "name", ascending: true });
  expect(resorted(name, "name")).toEqual({ key: "name", ascending: false });
  expect(resorted(name, "workspace").ascending).toBe(true);
  expect(resorted(name, "size").ascending).toBe(false);
  expect(resorted(name, "added")).toEqual(NEWEST);
});

test("the stored form reads back, and anything else is newest first", () => {
  for (const key of ["name", "workspace", "added", "size"] as const) {
    for (const ascending of [true, false]) {
      const sort: FileSort = { key, ascending };
      expect(parseFileSort(storedFileSort(sort))).toEqual(sort);
    }
  }
  for (const bad of [null, "", "-", "colour"]) expect(parseFileSort(bad)).toEqual(NEWEST);
});
