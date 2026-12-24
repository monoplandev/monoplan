// Pictures in the notes (`notesImages.ts`, spec/notes-plan.md §5
// "Images"): the sizes one is shrunk and drawn to, and which bytes are
// one at all. Decoding and the canvas are the browser's, not run here.

import { expect, test } from "bun:test";
import { imageIsAnimated, imageMime } from "@monoplan/core/wasm";
import {
  drawnWidth,
  hasClearPixel,
  IMAGE_MAX_HEIGHT,
  loadImage,
  renamed,
  shrunkSize,
} from "../src/notesImages.ts";

test("a picture over the edge is shrunk in proportion, a small one left", () => {
  expect(shrunkSize({ width: 2048, height: 1000 })).toBeNull();
  expect(shrunkSize({ width: 4096, height: 1000 })).toEqual({ width: 2048, height: 500 });
  expect(shrunkSize({ width: 1000, height: 8192 })).toEqual({ width: 250, height: 2048 });
  expect(shrunkSize({ width: 30000, height: 3 })).toEqual({ width: 2048, height: 1 });
});

test("it is drawn no wider than it is, and no taller than the cap", () => {
  expect(drawnWidth({ width: 300, height: 200 })).toBe(300);
  expect(drawnWidth({ width: 1000, height: 2 * IMAGE_MAX_HEIGHT })).toBe(500);
  expect(drawnWidth({ width: 0, height: 10 })).toBe(0);
});

test("what it is written as names it", () => {
  expect(renamed("shot.final.png", "jpg")).toBe("shot.final.jpg");
  expect(renamed("shot", "png")).toBe("shot.png");
  expect(renamed(".hidden", "jpg")).toBe(".hidden.jpg");
});

test("one pixel that lets something through is transparency", () => {
  expect(hasClearPixel(new Uint8ClampedArray([1, 2, 3, 255, 4, 5, 6, 255]))).toBe(false);
  expect(hasClearPixel(new Uint8ClampedArray([1, 2, 3, 255, 4, 5, 6, 254]))).toBe(true);
});

test("a picture is told by its bytes", () => {
  const bytes = (text: string) => Uint8Array.from(text, (c) => c.charCodeAt(0));
  expect(imageMime(bytes("\x89PNG\r\n\x1a\n...."))).toBe("image/png");
  expect(imageMime(bytes("GIF89a"))).toBe("image/gif");
  expect(imageMime(bytes("<svg xmlns='http://www.w3.org/2000/svg'/>"))).toBeUndefined();
  expect(imageIsAnimated(bytes("GIF89a"))).toBe(true);
});

test("bytes that are no picture are not drawn, and the read's failure is passed on", async () => {
  const svg = Uint8Array.from("<svg/>", (c) => c.charCodeAt(0));
  expect(await loadImage("a".repeat(32), async () => svg)).toBeNull();
  expect(loadImage("b".repeat(32), () => Promise.reject(new Error("offline")))).rejects.toThrow(
    "offline",
  );
});
