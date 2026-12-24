// Pictures in the notes (spec/notes-plan.md §5 "Images"): what is
// uploaded for one that is pasted or dropped, and the ones fetched to be
// drawn. Which bytes are a picture is the core's rule (`imageMime`): PNG,
// JPEG, GIF and WebP by their bytes, never by a file's type or name.
//
// Nothing is kept past the session: a drawn picture is held in memory,
// decrypted, and is fetched again after a reload. The web has no cache
// on disk (the Mac and iOS do, `spec/attachments.md` "Image cache").

import { imageIsAnimated, imageMime } from "@monoplan/core/wasm";

/** The longest edge of a picture pasted or dropped, after it is shrunk. */
export const IMAGE_MAX_EDGE = 2048;
/** The tallest a picture is drawn, in CSS pixels. */
export const IMAGE_MAX_HEIGHT = 480;
/** How much decrypted picture the session holds before the least
 *  recently drawn go. */
const HELD_MAX_BYTES = 128 * 1024 * 1024;

export type ImageSize = { width: number; height: number };

/** The size a picture over the edge is shrunk to; null for one that is
 *  small enough as it is. */
export function shrunkSize({ width, height }: ImageSize, edge = IMAGE_MAX_EDGE): ImageSize | null {
  const long = Math.max(width, height);
  if (long <= edge) return null;
  const scale = edge / long;
  return {
    width: Math.max(1, Math.round(width * scale)),
    height: Math.max(1, Math.round(height * scale)),
  };
}

/** How wide a picture is drawn at most, in CSS pixels: never over its
 *  own width, nor so wide that it is taller than `IMAGE_MAX_HEIGHT`.
 *  The line's width caps it further, in the style sheet. */
export function drawnWidth({ width, height }: ImageSize): number {
  if (!(width > 0 && height > 0)) return 0;
  return Math.max(1, Math.round(Math.min(width, (IMAGE_MAX_HEIGHT * width) / height)));
}

/** `name` with the extension of what it was written as. */
export function renamed(name: string, ext: string): string {
  const dot = name.lastIndexOf(".");
  return `${dot > 0 ? name.slice(0, dot) : name}.${ext}`;
}

/** Whether any pixel of RGBA `data` lets something through. */
export function hasClearPixel(data: Uint8ClampedArray): boolean {
  for (let i = 3; i < data.length; i += 4) if (data[i] < 255) return true;
  return false;
}

/** What goes up for `file`, and its size in pixels when it is a picture
 *  that is drawn (then its line is an image's). With `shrink` (a paste
 *  or a drop; "File" in the `/` menu keeps the original) one over
 *  `IMAGE_MAX_EDGE` is made smaller: a JPEG, or a PNG where it has
 *  transparency. One that moves goes up as it is. */
export async function prepareImage(
  file: File,
  shrink: boolean,
): Promise<{ file: File; image?: ImageSize }> {
  let bitmap: ImageBitmap;
  let kind: string | undefined;
  try {
    kind = imageMime(new Uint8Array(await file.slice(0, 32).arrayBuffer()));
    if (!kind) return { file };
    bitmap = await createImageBitmap(file);
  } catch {
    // Not one the browser can read: a file like any other.
    return { file };
  }
  const image = { width: bitmap.width, height: bitmap.height };
  try {
    const to = shrink ? shrunkSize(image) : null;
    if (!to || imageIsAnimated(new Uint8Array(await file.arrayBuffer()))) return { file, image };
    const canvas = document.createElement("canvas");
    canvas.width = to.width;
    canvas.height = to.height;
    const ctx = canvas.getContext("2d");
    if (!ctx) return { file, image };
    ctx.drawImage(bitmap, 0, 0, to.width, to.height);
    const clear =
      kind !== "image/jpeg" && hasClearPixel(ctx.getImageData(0, 0, to.width, to.height).data);
    const type = clear ? "image/png" : "image/jpeg";
    const blob = await new Promise<Blob | null>((done) => canvas.toBlob(done, type, 0.85));
    // A browser that wrote something else, or nothing: the original.
    if (!blob || blob.type !== type) return { file, image };
    return {
      file: new File([blob], renamed(file.name, clear ? "png" : "jpg"), { type }),
      image: to,
    };
  } catch {
    return { file, image };
  } finally {
    bitmap.close();
  }
}

// ---------- the pictures drawn ----------

export type DrawnImage = ImageSize & {
  /** An object URL of the decrypted bytes, typed as what they are. */
  url: string;
  blob: Blob;
};

// In the order they were last drawn, oldest first.
const held = new Map<string, DrawnImage>();
const loading = new Map<string, Promise<DrawnImage | null>>();

/** A picture this session has fetched, by its file's id. */
export function drawnImage(id: string): DrawnImage | undefined {
  const image = held.get(id);
  if (image) {
    held.delete(id);
    held.set(id, image);
  }
  return image;
}

function hold(id: string, image: DrawnImage): void {
  held.set(id, image);
  let total = 0;
  for (const { blob } of held.values()) total += blob.size;
  for (const [old, { url, blob }] of held) {
    if (total <= HELD_MAX_BYTES || old === id) break;
    held.delete(old);
    URL.revokeObjectURL(url);
    total -= blob.size;
  }
}

/** Fetch the picture of file `id` through `read` and hold it. Null when
 *  its bytes are no picture that is drawn: it is a file then. Rejects
 *  as `read` does. One fetch at a time for an id. */
export function loadImage(
  id: string,
  read: () => Promise<Uint8Array>,
): Promise<DrawnImage | null> {
  const known = drawnImage(id);
  if (known) return Promise.resolve(known);
  let going = loading.get(id);
  if (!going) {
    going = fetchImage(read)
      .then((image) => {
        if (image) hold(id, image);
        return image;
      })
      .finally(() => loading.delete(id));
    loading.set(id, going);
  }
  return going;
}

async function fetchImage(read: () => Promise<Uint8Array>): Promise<DrawnImage | null> {
  const bytes = await read();
  const type = imageMime(bytes.subarray(0, 32));
  if (!type) return null;
  const blob = new Blob([bytes as BlobPart], { type });
  const url = URL.createObjectURL(blob);
  const img = new Image();
  img.src = url;
  try {
    await img.decode();
  } catch {
    URL.revokeObjectURL(url);
    return null;
  }
  if (!(img.naturalWidth > 0 && img.naturalHeight > 0)) {
    URL.revokeObjectURL(url);
    return null;
  }
  return { url, blob, width: img.naturalWidth, height: img.naturalHeight };
}
