import { describe, expect, test } from "bun:test";
import { filePageRows } from "../src/filesPage.ts";
import type { ItemFile, ItemView } from "../src/sync/store.ts";

const file = (id: string, createdAt: number): ItemFile => ({
  id,
  name: `${id}.txt`,
  mime: "text/plain",
  size: 1,
  createdAt,
});
const item = (id: string, docId: string, files?: ItemFile[]): ItemView =>
  ({ id, docId, text: id, files }) as ItemView;

describe("the Files page's rows", () => {
  test("every doc's files as one list, newest first", () => {
    const rows = filePageRows([
      { docId: "home", items: [item("a", "home", [file("f1", 10), file("f3", 30)]), item("b", "home")] },
      { docId: "shared", items: [item("c", "shared", [file("f2", 20)])] },
    ]);
    expect(rows.map((r) => [r.file.id, r.item.id, r.docId])).toEqual([
      ["f3", "a", "home"],
      ["f2", "c", "shared"],
      ["f1", "a", "home"],
    ]);
  });

  test("ties fall back to the file id", () => {
    const rows = filePageRows([
      { docId: "home", items: [item("a", "home", [file("y", 5), file("x", 5)])] },
    ]);
    expect(rows.map((r) => r.file.id)).toEqual(["x", "y"]);
  });

  test("no files, no rows", () => {
    expect(filePageRows([{ docId: "home", items: [item("a", "home")] }])).toEqual([]);
  });
});
