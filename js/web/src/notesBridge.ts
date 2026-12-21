// Keeps a notes editor and the core at one text (spec/notes-plan.md §3).
// A change typed here goes to the core as it is made, and one made
// elsewhere is put in the editor as it comes. While an input method is
// composing neither happens: the text isn't whole, and replacing it
// would break the composition. Both sides then wait, and are carried
// over one another once it is done, so that nothing typed and nothing
// received is lost.
//
// No view and no store in here: `TaskDialog.tsx` gives it both.

import type { ChangeSet } from "@codemirror/state";
import { applyDelta, diffToDelta, type NotesDeltaOp } from "./notesDelta.ts";
import { changesToOps, opsToChanges } from "./notesState.ts";

export type NotesBridgeHost = {
  /** Give the core a change, against the text it holds. Throws when it
   *  won't have it. */
  send(ops: NotesDeltaOp[]): void;
  /** Put a change in the editor, against the text it holds. */
  show(changes: ChangeSet): void;
  isComposing(): boolean;
};

export class NotesBridge {
  /** The text the core holds. */
  synced: string;
  /** What was typed and not sent, and what came and is not shown: both
   *  against the last text the two sides had in common. */
  private typed: ChangeSet | null = null;
  private held: ChangeSet | null = null;

  constructor(
    text: string,
    private host: NotesBridgeHost,
  ) {
    this.synced = text;
  }

  /** The editor changed. */
  local(changes: ChangeSet): void {
    this.typed = this.typed ? this.typed.compose(changes) : changes;
    this.settle();
  }

  /** The core's text changed elsewhere. */
  remote(ops: readonly NotesDeltaOp[]): void {
    const changes = opsToChanges(ops, this.synced.length);
    this.held = this.held ? this.held.compose(changes) : changes;
    this.synced = applyDelta(this.synced, ops);
    this.settle();
  }

  /** The core's text was read afresh. */
  reread(text: string): void {
    const ops = diffToDelta(this.synced, text);
    if (ops) this.remote(ops);
  }

  /** Bring both sides together, unless a composition is under way;
   *  `force` even then (the editor is going). */
  settle(force = false): void {
    if (!force && this.host.isComposing()) return;
    const { typed, held } = this;
    this.typed = this.held = null;
    // At one place, what came from elsewhere stands first.
    const ours = typed && held ? typed.map(held) : typed;
    const theirs = typed && held ? held.map(typed, true) : held;
    if (ours && !ours.empty) {
      const ops = changesToOps(ours);
      this.host.send(ops);
      this.synced = applyDelta(this.synced, ops);
    }
    if (theirs && !theirs.empty) this.host.show(theirs);
  }
}
