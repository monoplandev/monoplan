// The `done/total` a row shows for a checklist in its item's notes
// (`spec/notes-plan.md` §6). What counts as a checklist line is the
// core's rule.

import { notesChecks } from "@monoplan/core/wasm";

/** Null when the notes have no checklist. */
export function checkCount(notes: string): { done: number; total: number } | null {
  // Most notes have no box: a row need not cross into wasm to hear so.
  if (!notes.includes("] ")) return null;
  const count = notesChecks(notes);
  return count ? { done: count[0], total: count[1] } : null;
}
