// Files in the notes editor (spec/notes-plan.md §5): the row a file's
// line is drawn as, and the uploads on their way to one. A file's line is
// written only once the upload is done and the doc has the file, so until
// then its row is the editor's own, under the line it was asked for on,
// and is no part of the text.

import { type EditorState, StateEffect, StateField, type TransactionSpec } from "@codemirror/state";
import { WidgetType } from "@codemirror/view";
import { drawnWidth } from "./notesImages.ts";
import { commandSpec, type NotesFile } from "./notesState.ts";
import crossSvg from "./icons/cross.svg?raw";
import dotsHorizontalSvg from "./icons/dots-horizontal.svg?raw";
import fileSvg from "./icons/file.svg?raw";
import spinnerSvg from "./icons/spinner.svg?raw";

export type Upload = {
  key: number;
  /** Files put in together, which land in order, one under the other. */
  batch: number;
  /** Where the caret was; the row is under this place's line. */
  pos: number;
  name: string;
  /** Why it failed, worded; the row then stays until dismissed. */
  error?: string;
};

type Change =
  | { type: "add"; uploads: Upload[] }
  | { type: "fail"; key: number; error: string }
  | { type: "drop"; key: number }
  /** Its line is in, and ends at `end`. */
  | { type: "land"; key: number; end: number }
  /** What is known of the files named has changed: draw them again. */
  | { type: "redraw" };

export const changeFiles = StateEffect.define<Change>();

export const uploadsField = StateField.define<{ uploads: readonly Upload[] }>({
  create: () => ({ uploads: [] }),
  update(value, tr) {
    let { uploads } = value;
    if (tr.docChanged && uploads.length > 0) {
      uploads = uploads.map((u) => ({ ...u, pos: tr.changes.mapPos(u.pos, -1) }));
    }
    let changed = uploads !== value.uploads;
    for (const e of tr.effects) {
      if (!e.is(changeFiles)) continue;
      changed = true;
      uploads = changedUploads(uploads, e.value);
    }
    return changed ? { uploads } : value;
  },
});

function changedUploads(uploads: readonly Upload[], change: Change): readonly Upload[] {
  switch (change.type) {
    case "add":
      return [...uploads, ...change.uploads];
    case "fail":
      return uploads.map((u) => (u.key === change.key ? { ...u, error: change.error } : u));
    case "drop":
      return uploads.filter((u) => u.key !== change.key);
    case "land": {
      const batch = uploads.find((u) => u.key === change.key)?.batch;
      return uploads
        .filter((u) => u.key !== change.key)
        .map((u) => (u.batch === batch ? { ...u, pos: change.end } : u));
    }
    case "redraw":
      return uploads;
  }
}

/** The line of an upload that is done, under the one it was asked for
 *  on, which may have been typed on since and is never split. A caret
 *  still where it was then goes on after the file; any other stays. Null
 *  when the upload is no longer this text's (another item was opened). */
export function landSpec(state: EditorState, key: number, file: NotesFile): TransactionSpec | null {
  const upload = state.field(uploadsField).uploads.find((u) => u.key === key);
  if (!upload) return null;
  const at = state.doc.lineAt(upload.pos).to;
  const spec = commandSpec(state, { type: "file", file }, { start: at, end: at });
  if (!spec) return null;
  const { empty, head } = state.selection.main;
  const follows = empty && head === upload.pos;
  const end = (spec.selection as { head: number }).head;
  return {
    ...spec,
    selection: follows ? spec.selection : undefined,
    scrollIntoView: follows,
    effects: changeFiles.of({ type: "land", key, end }),
  };
}

// ---------- the rows ----------

export type FileRow = {
  name: string;
  /** Its size, or what is the matter with it. */
  meta: string;
  busy: boolean;
  failed: boolean;
  /** The file the doc has, and what its "…" button is called; none
   *  when there isn't one. */
  file?: { id: string; menu: string };
  /** The failed upload the row's button dismisses, and its label. */
  dismiss?: { key: number; label: string };
};

export class FileRowWidget extends WidgetType {
  private readonly key: string;
  constructor(readonly row: FileRow) {
    super();
    this.key = JSON.stringify(row);
  }
  eq(other: FileRowWidget): boolean {
    return this.key === other.key;
  }
  toDOM(): HTMLElement {
    const { row } = this;
    const el = document.createElement("span");
    el.className = "file-row notes-file";
    if (row.failed) el.dataset.failed = "";
    const icon = part(el, "file-lead");
    icon.setAttribute("aria-hidden", "true");
    part(icon, row.busy ? "file-icon file-spinner" : "file-icon").innerHTML = row.busy
      ? spinnerSvg
      : fileSvg;
    // The name over the size, beside the glyph.
    const body = part(el, "file-body");
    part(body, "file-name", row.name);
    // A press on the card selects it; its menu saves the file.
    if (row.file) el.dataset.fileCard = row.file.id;
    const meta = part(body, "file-meta", row.meta);
    if (row.busy || row.failed) meta.setAttribute("role", row.failed ? "alert" : "status");
    if (row.file) el.append(menuButton(row.file.id, row.file.menu));
    if (row.dismiss) {
      const button = document.createElement("button");
      button.type = "button";
      button.tabIndex = -1;
      button.className = "icon-button file-dismiss";
      button.dataset.uploadDismiss = String(row.dismiss.key);
      button.setAttribute("aria-label", row.dismiss.label);
      button.innerHTML = crossSvg;
      el.append(button);
    }
    return el;
  }
  // The editor's own handlers see a press on it.
  ignoreEvent(): boolean {
    return false;
  }
}

/** A picture as it is drawn in place of its line: `url` once its bytes
 *  are here, and until then the room it will take. */
export type ImageLook = {
  id: string;
  name: string;
  /** In pixels, its own. */
  width: number;
  height: number;
  url?: string;
  /** Hover text. */
  title?: string;
  /** What its "…" button is called. */
  menuLabel: string;
};

export class ImageWidget extends WidgetType {
  constructor(readonly look: ImageLook) {
    super();
  }
  eq({ look }: ImageWidget): boolean {
    const mine = this.look;
    return (
      mine.id === look.id &&
      mine.url === look.url &&
      mine.name === look.name &&
      mine.width === look.width &&
      mine.height === look.height &&
      mine.title === look.title &&
      mine.menuLabel === look.menuLabel
    );
  }
  toDOM(): HTMLElement {
    const { look } = this;
    const el = document.createElement("span");
    el.className = "notes-image";
    el.dataset.fileImage = look.id;
    // As wide as the line (the style sheet) up to its own width, and its
    // own shape from the first, so nothing moves when the bytes arrive.
    // The cap is the fixed length, not the width: a fixed width is the
    // least the line can be, and the editor's content never shrinks
    // under that, so a wide picture ran past the panel.
    el.style.maxWidth = `${drawnWidth(look)}px`;
    el.style.aspectRatio = `${look.width} / ${look.height}`;
    if (look.title) el.title = look.title;
    if (look.url === undefined) {
      el.dataset.loading = "";
      el.setAttribute("role", "img");
      el.setAttribute("aria-label", look.name);
      return el;
    }
    const img = document.createElement("img");
    img.src = look.url;
    img.alt = look.name;
    img.draggable = false;
    // Over its top right corner while the pointer is on it: its menu.
    el.append(img, menuButton(look.id, look.menuLabel));
    return el;
  }
  // The editor's own handlers see a press on it.
  ignoreEvent(): boolean {
    return false;
  }
}

/** The "…" button of a file's card or picture, shown while the pointer
 *  is on it; the editor opens its menu. */
function menuButton(id: string, label: string): HTMLElement {
  const menu = document.createElement("button");
  menu.type = "button";
  menu.tabIndex = -1;
  menu.className = "notes-file-menu";
  menu.dataset.fileMenu = id;
  menu.setAttribute("aria-label", label);
  menu.setAttribute("aria-haspopup", "menu");
  menu.innerHTML = dotsHorizontalSvg;
  return menu;
}

function part(parent: HTMLElement, className: string, text = ""): HTMLElement {
  const el = document.createElement("span");
  el.className = className;
  el.textContent = text;
  parent.append(el);
  return el;
}

// ---------- the clipboard ----------

/** The files a paste or a drop is of. Text copied from a document app
 *  comes with a picture of itself: it is the text that is meant then. */
export function filesIn(data: DataTransfer | null | undefined): File[] {
  const files = Array.from(data?.files ?? []);
  if (files.length > 0 && data?.getData("text/plain") && data.getData("text/html")) return [];
  return files;
}
