import { describe, expect, test } from "bun:test";
import { filePageRows, mayPreview, splitFileName } from "../src/filesPage.ts";
import type { ItemFile, ItemView } from "../src/sync/store.ts";

const file = (id: string, createdAt: number): ItemFile => ({
  id,
  name: `${id}.txt`,
  mime: "text/plain",
  size: 1,
  createdAt,
});
const item = (id: string, docId: string, notes = ""): ItemView =>
  ({ id, docId, text: id, notes }) as unknown as ItemView;
// Notes here are a list of file ids, so the rows need no wasm.
const named = (notes: string | undefined): string[] => (notes ? notes.split(" ") : []);

describe("the Files page's rows", () => {
  test("every doc's files as one list, newest first, with the items that name each", () => {
    const rows = filePageRows(
      [
        {
          docId: "home",
          files: [file("f1", 10), file("f3", 30), file("f4", 5)],
          items: [item("a", "home", "f1 f3"), item("b", "home"), item("d", "home", "f1")],
        },
        { docId: "shared", files: [file("f2", 20)], items: [item("c", "shared", "f2 gone")] },
      ],
      named,
    );
    expect(rows.map((r) => [r.file.id, r.items.map((i) => i.id), r.docId])).toEqual([
      ["f3", ["a"], "home"],
      ["f2", ["c"], "shared"],
      ["f1", ["a", "d"], "home"],
      // Named by no item: kept all the same.
      ["f4", [], "home"],
    ]);
  });

  test("ties fall back to the file id", () => {
    const rows = filePageRows(
      [{ docId: "home", files: [file("y", 5), file("x", 5)], items: [] }],
      named,
    );
    expect(rows.map((r) => r.file.id)).toEqual(["x", "y"]);
  });

  test("no files, no rows", () => {
    expect(
      filePageRows([{ docId: "home", files: [], items: [item("a", "home", "f1")] }], named),
    ).toEqual([]);
  });
});

describe("which files are fetched for a preview", () => {
  test("one attached as a picture, or named or typed as one that is drawn", () => {
    expect(mayPreview({ ...file("a", 1), width: 4, height: 3 })).toBe(true);
    expect(mayPreview({ ...file("a", 1), mime: "image/webp" })).toBe(true);
    expect(mayPreview({ ...file("a", 1), name: "Photo.JPG", mime: "" })).toBe(true);
  });

  test("nothing else", () => {
    expect(mayPreview(file("a", 1))).toBe(false);
    expect(mayPreview({ ...file("a", 1), name: "drawing.svg", mime: "image/svg+xml" })).toBe(false);
  });
});

describe("a name's suffix, which a rename keeps", () => {
  test("the last dot and what follows", () => {
    expect(splitFileName("report.final.pdf")).toEqual({ stem: "report.final", suffix: ".pdf" });
  });

  test("none for a dotfile, a bare name, a trailing dot or a long tail", () => {
    for (const name of [".env", "README", "odd.", "v1.a very long tail indeed"]) {
      expect(splitFileName(name)).toEqual({ stem: name, suffix: "" });
    }
  });
});
