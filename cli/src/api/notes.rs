//! Notes, as a native editor writes them (`spec/notes-plan.md`
//! "Native clients"): the whole text it holds, beside the text it
//! started from.
//!
//! A typed call is answered some time after it is made, and a remote
//! edit can land in between, so an editor cannot send positions the
//! way the web does (its wasm call is synchronous): a delta worked out
//! against the text the editor saw would be applied to a text that has
//! moved. It sends `base` (what the notes were when it last heard) and
//! `text` (what it has now) instead, and the write is a three-way
//! merge made here, on the loop, where the notes cannot move under it:
//! the editor's own change is the diff from `base` to `text`, the
//! change made elsewhere is the diff from `base` to the notes as they
//! stand, and the first is carried over the second before it is
//! applied. Nobody's edit is overwritten, and what reaches the doc is
//! still a character delta (`Doc::apply_notes_delta`), so the merge
//! with devices that are offline is the CRDT's as before.
//!
//! The diffs are by character (Myers), not the single region the web
//! takes from a caret: an editor that commits on a tick has changed
//! several places, and a change made elsewhere is only known by its
//! result.

use std::time::{Duration, Instant};

use monoplan_core::{Doc, NotesDeltaOp};
use similar::{Algorithm, DiffOp, capture_diff_slices_deadline};

/// A notes write as it landed: the notes before it and after it. Equal
/// when it changed nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NotesEdit {
    pub before: String,
    pub after: String,
}

/// The item's notes; empty when it has none.
pub fn notes(doc: &Doc, id: &str) -> anyhow::Result<String> {
    Ok(doc
        .get_item(id)
        .ok_or_else(|| anyhow::anyhow!("item not found: {id}"))?
        .notes)
}

/// Write the change from `base` to `text` onto the item's notes as
/// they stand. Where they still read `base` they end up reading
/// `text`; where they have moved on, both changes are kept. An insert
/// made at the same place as one made elsewhere goes after it.
pub fn edit(doc: &Doc, id: &str, base: &str, text: &str) -> anyhow::Result<NotesEdit> {
    let before = notes(doc, id)?;
    if base == text {
        return Ok(NotesEdit {
            after: before.clone(),
            before,
        });
    }
    let mine = diff(base, text);
    let delta = if before == base {
        mine
    } else {
        transform(&mine, &diff(base, &before))
    };
    doc.apply_notes_delta(id, &delta)?;
    let after = notes(doc, id)?;
    Ok(NotesEdit { before, after })
}

/// How long a diff may look for the smallest change before it settles
/// for a coarser one. Notes are short; this only bounds a pathological
/// pair.
const DIFF_BUDGET: Duration = Duration::from_millis(100);

fn utf16_len(chars: &[char]) -> usize {
    chars.iter().map(|c| c.len_utf16()).sum()
}

/// The change from `old` to `new` as a delta in UTF-16 units. Diffed
/// by character, so no count ever splits a surrogate pair.
pub fn diff(old: &str, new: &str) -> Vec<NotesDeltaOp> {
    let a: Vec<char> = old.chars().collect();
    let b: Vec<char> = new.chars().collect();
    let deadline = Some(Instant::now() + DIFF_BUDGET);
    let mut out = Vec::new();
    for op in capture_diff_slices_deadline(Algorithm::Myers, &a, &b, deadline) {
        let (delete, insert) = match op {
            DiffOp::Equal { old_index, len, .. } => {
                out.push(NotesDeltaOp::Retain {
                    retain: utf16_len(&a[old_index..old_index + len]),
                });
                continue;
            }
            DiffOp::Delete {
                old_index, old_len, ..
            } => (old_index..old_index + old_len, 0..0),
            DiffOp::Insert {
                new_index, new_len, ..
            } => (0..0, new_index..new_index + new_len),
            DiffOp::Replace {
                old_index,
                old_len,
                new_index,
                new_len,
            } => (
                old_index..old_index + old_len,
                new_index..new_index + new_len,
            ),
        };
        if !delete.is_empty() {
            out.push(NotesDeltaOp::Delete {
                delete: utf16_len(&a[delete]),
            });
        }
        if !insert.is_empty() {
            out.push(NotesDeltaOp::Insert {
                insert: b[insert].iter().collect(),
            });
        }
    }
    out
}

/// One delta read a piece at a time: a retain or delete can be taken
/// in part.
struct Cursor<'a> {
    ops: std::slice::Iter<'a, NotesDeltaOp>,
    head: Option<NotesDeltaOp>,
}

impl<'a> Cursor<'a> {
    fn new(ops: &'a [NotesDeltaOp]) -> Self {
        let mut ops = ops.iter();
        let head = ops.next().cloned();
        Cursor { ops, head }
    }

    fn next(&mut self) {
        self.head = self.ops.next().cloned();
    }

    /// Take `n` units off the retain or delete at the head.
    fn take(&mut self, n: usize) {
        let left = match &mut self.head {
            Some(NotesDeltaOp::Retain { retain }) => {
                *retain -= n;
                *retain
            }
            Some(NotesDeltaOp::Delete { delete }) => {
                *delete -= n;
                *delete
            }
            _ => return,
        };
        if left == 0 {
            self.next();
        }
    }
}

/// `mine` and `theirs` are both deltas over the same text. `mine` as
/// it applies once `theirs` has been: positions moved past what they
/// inserted and deleted, and nothing deleted twice. Where both insert
/// at one place, theirs stays first.
pub fn transform(mine: &[NotesDeltaOp], theirs: &[NotesDeltaOp]) -> Vec<NotesDeltaOp> {
    let mut a = Cursor::new(mine);
    let mut b = Cursor::new(theirs);
    let mut out: Vec<NotesDeltaOp> = Vec::new();
    let retain = |out: &mut Vec<NotesDeltaOp>, n: usize| match out.last_mut() {
        Some(NotesDeltaOp::Retain { retain }) => *retain += n,
        _ => out.push(NotesDeltaOp::Retain { retain: n }),
    };
    let delete = |out: &mut Vec<NotesDeltaOp>, n: usize| match out.last_mut() {
        Some(NotesDeltaOp::Delete { delete }) => *delete += n,
        _ => out.push(NotesDeltaOp::Delete { delete: n }),
    };
    loop {
        // Their insert is text mine never saw: stepped over.
        if let Some(NotesDeltaOp::Insert { insert }) = &b.head {
            retain(&mut out, insert.encode_utf16().count());
            b.next();
            continue;
        }
        let (a_len, a_deletes) = match &a.head {
            None => break,
            Some(NotesDeltaOp::Insert { insert }) => {
                out.push(NotesDeltaOp::Insert {
                    insert: insert.clone(),
                });
                a.next();
                continue;
            }
            Some(NotesDeltaOp::Retain { retain }) => (*retain, false),
            Some(NotesDeltaOp::Delete { delete }) => (*delete, true),
        };
        // Past the end of theirs the text is as mine saw it.
        let (n, b_deletes) = match &b.head {
            Some(NotesDeltaOp::Retain { retain }) => (a_len.min(*retain), false),
            Some(NotesDeltaOp::Delete { delete }) => (a_len.min(*delete), true),
            _ => (a_len, false),
        };
        match (a_deletes, b_deletes) {
            (false, false) => retain(&mut out, n),
            (true, false) => delete(&mut out, n),
            // Already gone: nothing to keep and nothing to delete.
            (_, true) => {}
        }
        a.take(n);
        b.take(n);
    }
    // A trailing retain says nothing.
    if let Some(NotesDeltaOp::Retain { .. }) = out.last() {
        out.pop();
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use monoplan_core::LIST_INBOX;

    fn apply(text: &str, delta: &[NotesDeltaOp]) -> String {
        let units: Vec<u16> = text.encode_utf16().collect();
        let mut out: Vec<u16> = Vec::new();
        let mut pos = 0;
        for op in delta {
            match op {
                NotesDeltaOp::Retain { retain } => {
                    out.extend(&units[pos..pos + retain]);
                    pos += retain;
                }
                NotesDeltaOp::Delete { delete } => pos += delete,
                NotesDeltaOp::Insert { insert } => out.extend(insert.encode_utf16()),
            }
        }
        out.extend(&units[pos..]);
        String::from_utf16(&out).unwrap()
    }

    /// `mine` and `theirs` both made from `base`, merged.
    fn merge(base: &str, mine: &str, theirs: &str) -> String {
        apply(theirs, &transform(&diff(base, mine), &diff(base, theirs)))
    }

    fn doc_with(notes: &str) -> (Doc, String) {
        let doc = Doc::new().unwrap();
        let id = doc.add_item(LIST_INBOX, "item").unwrap();
        edit(&doc, &id, "", notes).unwrap();
        (doc, id)
    }

    #[test]
    fn a_diff_applied_to_the_old_text_gives_the_new() {
        for (old, new) in [
            ("", "hello"),
            ("hello", ""),
            ("hello world", "hello brave new world"),
            ("one\ntwo\nthree", "one\n2\nthree\nfour"),
            ("a 😀 b", "a 😀😀 c"),
            ("😀", "😃"),
        ] {
            assert_eq!(apply(old, &diff(old, new)), new, "{old:?} -> {new:?}");
        }
    }

    #[test]
    fn edits_in_different_places_are_both_kept() {
        assert_eq!(
            merge(
                "buy milk and eggs",
                "buy oat milk and eggs",
                "buy milk and six eggs"
            ),
            "buy oat milk and six eggs"
        );
        // Several places each, as an editor that commits on a tick
        // leaves them.
        assert_eq!(
            merge(
                "one two three four",
                "ONE two THREE four",
                "one TWO three FOUR"
            ),
            "ONE TWO THREE FOUR"
        );
    }

    #[test]
    fn inserts_at_one_place_keep_theirs_first() {
        assert_eq!(merge("ab", "aXb", "aYb"), "aYXb");
        assert_eq!(merge("", "mine", "theirs"), "theirsmine");
    }

    #[test]
    fn text_deleted_by_both_is_deleted_once() {
        assert_eq!(
            merge("keep drop keep", "keep keep", "keep keep"),
            "keep keep"
        );
        // Mine deletes a stretch they deleted part of and typed in.
        assert_eq!(merge("abcdef", "af", "abXef"), "aXf");
    }

    #[test]
    fn mine_after_their_change_moves_with_it() {
        assert_eq!(merge("0123456789", "012345678X", "56789"), "5678X");
        assert_eq!(merge("😀 tail", "😀 tail!", "😀😀😀 tail"), "😀😀😀 tail!");
    }

    #[test]
    fn edit_writes_text_over_an_unmoved_base() {
        let (doc, id) = doc_with("hello");
        let e = edit(&doc, &id, "hello", "hello world").unwrap();
        assert_eq!(e.before, "hello");
        assert_eq!(e.after, "hello world");
        assert_eq!(notes(&doc, &id).unwrap(), "hello world");
    }

    #[test]
    fn edit_merges_over_notes_that_moved_since_base() {
        let (doc, id) = doc_with("buy milk");
        // Elsewhere, since the editor read "buy milk".
        edit(&doc, &id, "buy milk", "buy milk today").unwrap();
        let e = edit(&doc, &id, "buy milk", "buy oat milk").unwrap();
        assert_eq!(e.before, "buy milk today");
        assert_eq!(e.after, "buy oat milk today");
    }

    #[test]
    fn edit_with_nothing_changed_writes_nothing() {
        let (doc, id) = doc_with("hello");
        // The notes moved on, but the editor changed nothing: they
        // are not put back.
        edit(&doc, &id, "hello", "hello there").unwrap();
        let e = edit(&doc, &id, "hello", "hello").unwrap();
        assert_eq!(e.before, e.after);
        assert_eq!(notes(&doc, &id).unwrap(), "hello there");
    }

    #[test]
    fn edit_clears_and_types_again() {
        let (doc, id) = doc_with("hello");
        edit(&doc, &id, "hello", "").unwrap();
        assert_eq!(notes(&doc, &id).unwrap(), "");
        edit(&doc, &id, "", "h").unwrap();
        assert_eq!(notes(&doc, &id).unwrap(), "h");
    }

    #[test]
    fn edit_is_no_undo_step_of_the_docs() {
        let (doc, id) = doc_with("hello");
        assert_eq!(doc.undo_count(), 1, "the item's add, not its notes");
        let _ = id;
    }

    #[test]
    fn edit_of_a_missing_item_fails() {
        let doc = Doc::new().unwrap();
        assert!(edit(&doc, "nope", "", "x").is_err());
    }
}
