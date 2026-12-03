//! One undo history across the open docs, kept by the engine loop.
//!
//! Undo itself stays per doc (each `Doc` has its own `UndoManager`,
//! one step per eligible local commit). What a user did is one call or
//! one doc command, which can commit several times and, rarely, in more
//! than one doc. This groups the steps each one added into one entry,
//! so Undo takes back the whole of the last thing done, in whichever
//! workspace it was done: what the web's docs layer
//! (`js/web/src/sync/docs.ts`) does with stamps, as a plain stack here
//! because every local write goes through the one loop.
//!
//! The record is checked against the docs before it is used: a doc
//! whose stack holds fewer steps than its entries account for has been
//! rearmed (a hard delete, a same-peer import) or closed, and its
//! entries go. An entry that also spanned another doc takes that doc's
//! history with it (`Doc::forget_undo`), since undoing one half of a
//! linked action alone would lose or duplicate what it moved.
//!
//! Notes are the exception to "undo stays per doc": their commits are
//! kept out of every doc's `UndoManager` (`NOTES_ORIGIN_PREFIX`), so
//! that typing is the editor's own undo while it has the caret. Once
//! it has not, the editing it did is one entry here
//! ([`History::record_notes`]), holding the notes before and after;
//! stepping it writes the one over the other through the same merge a
//! native editor's write goes through (`api::notes::edit`), which keeps
//! what anyone else has typed since (`spec/notes-plan.md` "Undo
//! consequence", as the web's store does it).

use std::collections::HashMap;

use monoplan_core::{Doc, DocId};

use crate::api::notes;

/// One action, as it is taken back.
enum Entry {
    /// The undo steps it added, per doc.
    Steps(Vec<(DocId, usize)>),
    Notes(NotesStep),
}

/// One stretch of editing an item's notes: the notes as undoing it
/// leaves them (`before`) and as redoing it does (`after`).
struct NotesStep {
    doc: DocId,
    item: String,
    before: String,
    after: String,
    /// Which stretch: writes of one editor from the caret going in to
    /// its leaving are one entry.
    session: u64,
}

#[derive(Default)]
pub struct History {
    undo: Vec<Entry>,
    redo: Vec<Entry>,
}

/// Each open doc's undo depth before an action, from [`History::before`].
pub struct Before(HashMap<DocId, usize>);

impl History {
    pub fn can_undo(&self) -> bool {
        !self.undo.is_empty()
    }

    pub fn can_redo(&self) -> bool {
        !self.redo.is_empty()
    }

    /// Call before an action that may write: settles the record and
    /// notes where each doc's stack stands.
    pub fn before(&mut self, docs: &[(DocId, &Doc)]) -> Before {
        self.reconcile(docs);
        Before(docs.iter().map(|(id, d)| (*id, d.undo_count())).collect())
    }

    /// Call after the action: whatever it added to any doc's stack is
    /// one entry, and a new entry ends what could be redone.
    pub fn record(&mut self, before: Before, docs: &[(DocId, &Doc)]) {
        let mut entry = Vec::new();
        let mut reset = Vec::new();
        for (id, doc) in docs {
            let was = before.0.get(id).copied().unwrap_or(0);
            let now = doc.undo_count();
            if now > was {
                entry.push((*id, now - was));
            } else if now < was {
                // Rearmed during the action (a hard delete): nothing
                // before it is undoable, and steps after it in the same
                // action cannot be told apart, so the doc starts clean.
                reset.push(*id);
            }
        }
        if !reset.is_empty() {
            entry.retain(|(id, _)| !reset.contains(id));
            self.purge(reset, docs);
        }
        if !entry.is_empty() {
            self.undo.push(Entry::Steps(entry));
            self.redo.clear();
        }
    }

    /// A notes write landed (`api::notes::edit`), taking the item's
    /// notes from `before` to `after`. A write of the `session` the
    /// newest entry is for extends that entry, so an editor that
    /// writes as it goes is still one Undo; a session that ends where
    /// it began leaves none.
    pub fn record_notes(
        &mut self,
        doc: DocId,
        item: &str,
        before: String,
        after: String,
        session: u64,
    ) {
        if before == after {
            return;
        }
        self.redo.clear();
        if let Some(Entry::Notes(top)) = self.undo.last_mut()
            && top.doc == doc
            && top.item == item
            && top.session == session
        {
            top.after = after;
            if top.before == top.after {
                self.undo.pop();
            }
            return;
        }
        self.undo.push(Entry::Notes(NotesStep {
            doc,
            item: item.to_string(),
            before,
            after,
            session,
        }));
    }

    /// Take back the newest action. `false` when there was nothing to
    /// take back.
    pub fn undo(&mut self, docs: &[(DocId, &Doc)]) -> anyhow::Result<bool> {
        self.reconcile(docs);
        Self::step(&mut self.undo, &mut self.redo, docs, false)
    }

    /// Do again the newest undone action.
    pub fn redo(&mut self, docs: &[(DocId, &Doc)]) -> anyhow::Result<bool> {
        self.reconcile(docs);
        Self::step(&mut self.redo, &mut self.undo, docs, true)
    }

    fn step(
        from: &mut Vec<Entry>,
        to: &mut Vec<Entry>,
        docs: &[(DocId, &Doc)],
        redo: bool,
    ) -> anyhow::Result<bool> {
        while let Some(entry) = from.pop() {
            let entry = match entry {
                Entry::Steps(entry) => entry,
                Entry::Notes(step) => {
                    // Gone with its doc or its item, or nothing left
                    // of it to take back: stale, try the next.
                    if let Some(step) = Self::step_notes(step, docs, redo) {
                        to.push(Entry::Notes(step));
                        return Ok(true);
                    }
                    continue;
                }
            };
            let mut done = Vec::new();
            for (id, steps) in entry {
                let Some(doc) = lookup(docs, id) else {
                    continue;
                };
                let mut applied = 0;
                while applied < steps && (if redo { doc.redo()? } else { doc.undo()? }) {
                    applied += 1;
                }
                if applied > 0 {
                    done.push((id, applied));
                }
            }
            // An entry nothing could apply is stale; try the next.
            if !done.is_empty() {
                to.push(Entry::Steps(done));
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Write a notes step's one text over its other, merged with what
    /// the notes have become since. The step that goes back the other
    /// way is between the notes as this found and left them, so a
    /// redo restores exactly what the undo took.
    fn step_notes(step: NotesStep, docs: &[(DocId, &Doc)], redo: bool) -> Option<NotesStep> {
        let doc = lookup(docs, step.doc)?;
        let (from, to) = if redo {
            (&step.before, &step.after)
        } else {
            (&step.after, &step.before)
        };
        let edit = notes::edit(doc, &step.item, from, to).ok()?;
        if edit.before == edit.after {
            return None;
        }
        let (before, after) = if redo {
            (edit.before, edit.after)
        } else {
            (edit.after, edit.before)
        };
        Some(NotesStep {
            before,
            after,
            ..step
        })
    }

    /// Drop entries the docs no longer back: a doc that is gone, or
    /// whose undo or redo stack is shallower than its entries need.
    fn reconcile(&mut self, docs: &[(DocId, &Doc)]) {
        let mut need: HashMap<DocId, (usize, usize)> = HashMap::new();
        for entry in &self.undo {
            if let Entry::Steps(entry) = entry {
                for (id, n) in entry {
                    need.entry(*id).or_default().0 += n;
                }
            }
        }
        for entry in &self.redo {
            if let Entry::Steps(entry) = entry {
                for (id, n) in entry {
                    need.entry(*id).or_default().1 += n;
                }
            }
        }
        let bad: Vec<DocId> = need
            .into_iter()
            .filter(|(id, (undo, redo))| match lookup(docs, *id) {
                Some(d) => d.undo_count() < *undo || d.redo_count() < *redo,
                None => true,
            })
            .map(|(id, _)| id)
            .collect();
        if !bad.is_empty() {
            self.purge(bad, docs);
        }
    }

    /// Drop every entry touching `ids`. A doc that shared a dropped
    /// entry loses its whole history too, in the record and in the doc.
    /// Notes entries stay: they are no step of any doc's stack, and
    /// one whose doc has gone is skipped when its turn comes.
    fn purge(&mut self, mut ids: Vec<DocId>, docs: &[(DocId, &Doc)]) {
        let mut i = 0;
        while i < ids.len() {
            let id = ids[i];
            for stack in [&mut self.undo, &mut self.redo] {
                stack.retain(|entry| {
                    let Entry::Steps(entry) = entry else {
                        return true;
                    };
                    if !entry.iter().any(|(d, _)| *d == id) {
                        return true;
                    }
                    for (d, _) in entry {
                        if !ids.contains(d) {
                            ids.push(*d);
                        }
                    }
                    false
                });
            }
            i += 1;
        }
        for id in ids {
            if let Some(doc) = lookup(docs, id) {
                doc.forget_undo();
            }
        }
    }
}

fn lookup<'a>(docs: &[(DocId, &'a Doc)], id: DocId) -> Option<&'a Doc> {
    docs.iter().find(|(d, _)| *d == id).map(|(_, d)| *d)
}

#[cfg(test)]
mod tests {
    use super::*;
    use monoplan_core::LIST_INBOX as INBOX_ID;

    fn id(n: u8) -> DocId {
        DocId(uuid::Uuid::from_bytes([n; 16]))
    }

    fn items(doc: &Doc) -> usize {
        doc.items_in_list(INBOX_ID, false).len()
    }

    #[test]
    fn one_action_of_several_commits_is_one_undo() {
        let a = Doc::new().unwrap();
        let docs = [(id(1), &a)];
        let mut h = History::default();

        let before = h.before(&docs);
        a.add_item(INBOX_ID, "one").unwrap();
        a.add_item(INBOX_ID, "two").unwrap();
        h.record(before, &docs);
        assert_eq!(items(&a), 2);

        assert!(h.undo(&docs).unwrap());
        assert_eq!(items(&a), 0);
        assert!(!h.can_undo());
        assert!(h.redo(&docs).unwrap());
        assert_eq!(items(&a), 2);
    }

    #[test]
    fn undo_follows_the_order_actions_were_taken_across_docs() {
        let a = Doc::new().unwrap();
        let b = Doc::new().unwrap();
        let docs = [(id(1), &a), (id(2), &b)];
        let mut h = History::default();

        for doc in [&a, &b, &a] {
            let before = h.before(&docs);
            doc.add_item(INBOX_ID, "x").unwrap();
            h.record(before, &docs);
        }
        assert!(h.undo(&docs).unwrap());
        assert_eq!((items(&a), items(&b)), (1, 1));
        assert!(h.undo(&docs).unwrap());
        assert_eq!((items(&a), items(&b)), (1, 0));
        assert!(h.redo(&docs).unwrap());
        assert_eq!((items(&a), items(&b)), (1, 1));
    }

    #[test]
    fn a_new_action_ends_redo() {
        let a = Doc::new().unwrap();
        let docs = [(id(1), &a)];
        let mut h = History::default();
        let before = h.before(&docs);
        a.add_item(INBOX_ID, "x").unwrap();
        h.record(before, &docs);
        assert!(h.undo(&docs).unwrap());
        assert!(h.can_redo());

        let before = h.before(&docs);
        a.add_item(INBOX_ID, "y").unwrap();
        h.record(before, &docs);
        assert!(!h.can_redo());
    }

    #[test]
    fn a_read_records_nothing() {
        let a = Doc::new().unwrap();
        let docs = [(id(1), &a)];
        let mut h = History::default();
        let before = h.before(&docs);
        let _ = items(&a);
        h.record(before, &docs);
        assert!(!h.can_undo());
    }

    #[test]
    fn a_rearmed_doc_drops_its_entries() {
        let a = Doc::new().unwrap();
        let b = Doc::new().unwrap();
        let docs = [(id(1), &a), (id(2), &b)];
        let mut h = History::default();
        for doc in [&a, &b] {
            let before = h.before(&docs);
            doc.add_item(INBOX_ID, "x").unwrap();
            h.record(before, &docs);
        }
        b.forget_undo();
        // b's entry is the newest, but b can no longer undo it: Undo
        // goes to a's instead of popping nothing.
        assert!(h.undo(&docs).unwrap());
        assert_eq!((items(&a), items(&b)), (0, 1));
        assert!(!h.can_undo());
    }

    fn notes_of(doc: &Doc, item: &str) -> String {
        notes::notes(doc, item).unwrap()
    }

    /// One editor write, recorded as the loop records it.
    fn write(
        h: &mut History,
        doc: (DocId, &Doc),
        item: &str,
        base: &str,
        text: &str,
        session: u64,
    ) {
        let edit = notes::edit(doc.1, item, base, text).unwrap();
        h.record_notes(doc.0, item, edit.before, edit.after, session);
    }

    #[test]
    fn a_notes_session_is_one_undo_in_order_with_the_rest() {
        let a = Doc::new().unwrap();
        let docs = [(id(1), &a)];
        let mut h = History::default();
        let before = h.before(&docs);
        let item = a.add_item(INBOX_ID, "x").unwrap();
        h.record(before, &docs);

        write(&mut h, docs[0], &item, "", "one", 7);
        write(&mut h, docs[0], &item, "one", "one two", 7);
        // The caret left and came back: another session.
        write(&mut h, docs[0], &item, "one two", "one two three", 8);

        assert!(h.undo(&docs).unwrap());
        assert_eq!(notes_of(&a, &item), "one two");
        assert!(h.undo(&docs).unwrap());
        assert_eq!(notes_of(&a, &item), "");
        assert!(h.redo(&docs).unwrap());
        assert_eq!(notes_of(&a, &item), "one two");
        // Then the add itself.
        assert!(h.undo(&docs).unwrap());
        assert!(h.undo(&docs).unwrap());
        assert_eq!(items(&a), 0);
        assert!(!h.can_undo());
    }

    #[test]
    fn a_notes_session_that_ends_where_it_began_is_no_entry() {
        let a = Doc::new().unwrap();
        let docs = [(id(1), &a)];
        let mut h = History::default();
        let item = a.add_item(INBOX_ID, "x").unwrap();
        write(&mut h, docs[0], &item, "", "typo", 1);
        write(&mut h, docs[0], &item, "typo", "", 1);
        assert!(!h.can_undo());
    }

    #[test]
    fn undoing_notes_keeps_what_was_typed_elsewhere_since() {
        let a = Doc::new().unwrap();
        let docs = [(id(1), &a)];
        let mut h = History::default();
        let item = a.add_item(INBOX_ID, "x").unwrap();
        write(&mut h, docs[0], &item, "", "base", 1);
        write(&mut h, docs[0], &item, "base", "base mine", 2);
        // Another device's edit, which is no entry here.
        notes::edit(&a, &item, "base mine", "theirs base mine").unwrap();

        assert!(h.undo(&docs).unwrap());
        assert_eq!(notes_of(&a, &item), "theirs base");
        assert!(h.redo(&docs).unwrap());
        assert_eq!(notes_of(&a, &item), "theirs base mine");
    }

    #[test]
    fn a_notes_entry_of_a_closed_doc_is_skipped() {
        let a = Doc::new().unwrap();
        let b = Doc::new().unwrap();
        let mut h = History::default();
        {
            let docs = [(id(1), &a), (id(2), &b)];
            let before = h.before(&docs);
            a.add_item(INBOX_ID, "x").unwrap();
            h.record(before, &docs);
            let item = b.add_item(INBOX_ID, "y").unwrap();
            write(&mut h, docs[1], &item, "", "note", 1);
        }
        let docs = [(id(1), &a)];
        assert!(h.undo(&docs).unwrap());
        assert_eq!(items(&a), 0);
        assert!(!h.can_undo());
    }

    #[test]
    fn a_closed_doc_drops_its_entries() {
        let a = Doc::new().unwrap();
        let b = Doc::new().unwrap();
        let mut h = History::default();
        {
            let docs = [(id(1), &a), (id(2), &b)];
            for doc in [&a, &b] {
                let before = h.before(&docs);
                doc.add_item(INBOX_ID, "x").unwrap();
                h.record(before, &docs);
            }
        }
        let docs = [(id(1), &a)];
        assert!(h.undo(&docs).unwrap());
        assert_eq!(items(&a), 0);
        assert!(!h.can_undo());
    }
}
