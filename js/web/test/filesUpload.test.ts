import { describe, expect, test } from "bun:test";
import { flush } from "solid-js";
import { createFileUploader } from "../src/filesUpload.ts";
import { FileError } from "../src/sync/files.ts";

const file = (name: string): File => new File(["abc"], name);

describe("the Files page's uploads", () => {
  test("each is listed until it is done, in turn, in the workspace picked", async () => {
    const calls: string[] = [];
    const finish: (() => void)[] = [];
    const up = createFileUploader((docId, f) => {
      calls.push(`${docId}/${f.name}`);
      return new Promise<string>((done) => finish.push(() => done(`id-${f.name}`)));
    });
    const all = up.add("shared", [file("a.txt"), file("b.txt")]);
    flush();
    expect(up.uploads().map((u) => [u.docId, u.name, u.size])).toEqual([
      ["shared", "a.txt", 3],
      ["shared", "b.txt", 3],
    ]);
    expect(calls).toEqual(["shared/a.txt"]);
    finish[0]();
    await Bun.sleep(0);
    flush();
    expect(up.uploads().map((u) => u.name)).toEqual(["b.txt"]);
    expect(calls).toEqual(["shared/a.txt", "shared/b.txt"]);
    finish[1]();
    expect(await all).toEqual(["id-a.txt", "id-b.txt"]);
    flush();
    expect(up.uploads()).toEqual([]);
  });

  test("one that fails stays with its reason until dismissed, and the rest go on", async () => {
    const up = createFileUploader(async (_docId, f) => {
      if (f.name === "a.txt") throw new FileError("quota");
      return `id-${f.name}`;
    });
    expect(await up.add("home", [file("a.txt"), file("b.txt")])).toEqual(["id-b.txt"]);
    flush();
    expect(up.uploads().map((u) => [u.name, u.error])).toEqual([["a.txt", "quota"]]);
    up.dismiss(up.uploads()[0].key);
    flush();
    expect(up.uploads()).toEqual([]);
  });
});
