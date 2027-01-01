//! Copy and paste of items (`monoplan_core::clip`, the web's
//! `itemClip.ts`): a copy renders items as the clipboard's three
//! payloads, a paste reads them back as clones. The client moves the
//! payloads to and from its own clipboard.

use monoplan_core::clip::{self, ClipItem};
use monoplan_core::{Doc, DocId, LIST_INBOX, NotesDeltaOp, WorkflowState};
use serde::Serialize;

use super::Ctx;
use super::items::ItemState;
use super::moves::{ItemRef, home_doc, resolve};
use crate::commands::focus::Lens;

/// What a copy puts on the clipboard: plain text, html with the payload
/// in it, and the payload alone (`clip::ITEM_CLIP_TYPE`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct ClipPayloads {
    pub text: String,
    pub html: String,
    pub json: String,
}

/// What a paste found on the clipboard: each payload the clipboard
/// had, nil for one it had not.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct PastedClip {
    pub json: Option<String>,
    pub html: Option<String>,
    pub text: Option<String>,
}

/// `items`, of any workspace, in the order given, as the clipboard
/// takes them; rows their workspace no longer has are skipped. With
/// `done_log` the plain text is the Done view's log, a stamped task
/// line an item (`clip::closed_log_line`).
pub fn copy(cx: &Ctx, items: &[ItemRef], done_log: bool) -> anyhow::Result<ClipPayloads> {
    let mut clips = Vec::new();
    let mut lines = Vec::new();
    for r in items {
        let (doc, doc_id) = resolve(cx, r.workspace.as_deref())?;
        let Some(item) = doc.get_item(&r.id) else {
            continue;
        };
        let doc_id = doc_id.map(|d| d.0.to_string());
        clips.push(ClipItem::of(&item, doc_id.as_deref()));
        lines.push(clip::closed_log_line(&item));
    }
    let p = clip::render(&clips, done_log.then_some(lines.as_slice()));
    Ok(ClipPayloads {
        text: p.text,
        html: p.html,
        json: p.json,
    })
}

/// Paste into `list` of the call's workspace: the clipboard's items as
/// new ones, directly below `after` (an open item of the list) or at
/// the end. Structured copies come with their details and open state (a
/// closed one is a fresh Backlog task, as Duplicate makes); plain text
/// is one item a line. `lane`, a board's lane pasted into, is every
/// clone's state instead, Done included. The new ids, in order. One
/// call, so one undo step.
pub fn paste(
    cx: &Ctx,
    list: &str,
    after: Option<&str>,
    board: PastedClip,
    lane: Option<ItemState>,
) -> anyhow::Result<Vec<String>> {
    let (items, structured) = read(&board);
    let mut index = if list == LIST_INBOX {
        usize::MAX
    } else {
        after
            .and_then(|a| cx.doc.open_item_ids(list).iter().position(|id| id == a))
            .map_or(usize::MAX, |i| i + 1)
    };
    let doc_id = cx.doc_id().map(|d| d.0.to_string());
    let mut ids = Vec::new();
    for item in &items {
        ids.push(clone(
            cx.doc,
            doc_id.as_deref(),
            list,
            index,
            item,
            structured,
            lane.map(Into::into),
        )?);
        index = index.saturating_add(1);
    }
    Ok(ids)
}

/// Paste into Starred, which owns no items: each clone is filed where
/// its copy came from when that workspace is open and the list still
/// active, else in Home's Inbox, and starred directly below `after` (a
/// starred item; `None`: the top). The new items, in order.
pub fn paste_starred(
    cx: &Ctx,
    after: Option<&str>,
    board: PastedClip,
) -> anyhow::Result<Vec<ItemRef>> {
    let (items, structured) = read(&board);
    let home = home_doc(cx)?;
    let first = after
        .and_then(|a| home.focus_entries().iter().position(|e| e.item_id == a))
        .map_or(0, |i| i + 1);
    let mut out = Vec::new();
    for (at, item) in (first..).zip(&items) {
        let (doc, doc_id, list) = filing(cx, item, home);
        let tag = doc_id.map(|d| d.0.to_string());
        let id = clone(
            doc,
            tag.as_deref(),
            &list,
            usize::MAX,
            item,
            structured,
            None,
        )?;
        match doc_id {
            Some(d) if Some(d) != cx.home => Lens::foreign(home, d).star(doc, &id, at)?,
            Some(_) => Lens::home(doc).star(doc, &id, at)?,
            None => cx.lens.star(doc, &id, at)?,
        }
        out.push(ItemRef {
            workspace: tag.filter(|_| doc_id != cx.home),
            id,
        });
    }
    Ok(out)
}

fn read(board: &PastedClip) -> (Vec<ClipItem>, bool) {
    clip::read(
        board.json.as_deref(),
        board.html.as_deref(),
        board.text.as_deref(),
    )
}

/// Where a Starred paste files `item`.
fn filing<'a>(cx: &Ctx<'a>, item: &ClipItem, home: &'a Doc) -> (&'a Doc, Option<DocId>, String) {
    if let Some((doc_id, list)) = &item.origin
        && let Ok((doc, id)) = resolve(cx, Some(doc_id))
        && (list == LIST_INBOX || doc.active_lists().iter().any(|l| &l.id == list))
    {
        return (doc, id, list.clone());
    }
    let home_id = if cx.workspaces.is_empty() {
        None
    } else {
        cx.home
    };
    (home, home_id, LIST_INBOX.to_string())
}

/// One clone of `item` at `index` of `list` in `doc` (`doc_id` its id,
/// when known), its details on it, in `lane` when one is given.
fn clone(
    doc: &Doc,
    doc_id: Option<&str>,
    list: &str,
    index: usize,
    item: &ClipItem,
    structured: bool,
    lane: Option<WorkflowState>,
) -> anyhow::Result<String> {
    let state = match lane {
        Some(lane) => lane,
        None if structured => item.state,
        None => WorkflowState::Backlog,
    };
    // Made open, then closed: a capture cannot be made Done.
    let open = if state.is_open() {
        state
    } else {
        WorkflowState::Backlog
    };
    let id = doc.add_item_in_state_at(list, &item.text, open, index)?;
    if lane.is_some_and(|l| !l.is_open()) {
        doc.set_item_lifecycle(&id, state.into())?;
    }
    // Only in the doc it was copied from: elsewhere the account may not
    // be a member.
    if let Some(assignee) = &item.assignee
        && doc_id.is_some()
        && item.origin.as_ref().map(|o| o.0.as_str()) == doc_id
    {
        doc.set_item_assignee(&id, Some(assignee))?;
    }
    if let Some(notes) = &item.notes {
        doc.apply_notes_delta(
            &id,
            &[NotesDeltaOp::Insert {
                insert: notes.clone(),
            }],
        )?;
    }
    // Before the duration: a timed `when` defaults one.
    if let Some(when) = item.stored_when() {
        doc.set_item_when(&id, Some(&when))?;
        if item.event {
            doc.set_item_event(&id, true)?;
        }
        if item.duration.is_some() {
            doc.set_item_duration(&id, item.duration)?;
        }
        // Last: only an event takes one, and a foreign payload may not
        // describe an event.
        if item.repeat.is_some() && doc.get_item(&id).is_some_and(|i| i.is_event()) {
            doc.set_item_repeat(&id, item.repeat)?;
        }
    }
    if let Some(place) = &item.place {
        doc.set_item_place(&id, Some(place))?;
    }
    Ok(id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use monoplan_core::Place;

    #[test]
    fn a_copy_pastes_back_as_a_clone_below_the_anchor() {
        let doc = Doc::new().unwrap();
        let lens = Lens::home(&doc);
        let docs = [&doc];
        let cx = Ctx::bare(&doc, &docs, &lens);
        let list = doc.add_list("Work").unwrap();
        let a = doc.add_item(&list, "A").unwrap();
        let b = doc.add_item(&list, "B").unwrap();
        doc.set_item_when(&a, Some("2026-12-20T09:00")).unwrap();
        doc.set_item_duration(&a, Some(45)).unwrap();
        doc.set_item_event(&a, true).unwrap();
        doc.apply_notes_delta(
            &a,
            &[NotesDeltaOp::Insert {
                insert: "Notes".into(),
            }],
        )
        .unwrap();
        let place = Place {
            label: "Clinic".into(),
            lat: None,
            lon: None,
            address: None,
            reference: None,
        };
        doc.set_item_place(&a, Some(&place)).unwrap();

        let refs = [ItemRef {
            workspace: None,
            id: a.clone(),
        }];
        let p = copy(&cx, &refs, false).unwrap();
        assert_eq!(p.text, "A");
        // Through the html alone, as from a browser.
        let ids = paste(
            &cx,
            &list,
            Some(&a),
            PastedClip {
                html: Some(p.html),
                ..Default::default()
            },
            None,
        )
        .unwrap();
        assert_eq!(doc.open_item_ids(&list), [a.clone(), ids[0].clone(), b]);
        let (orig, copy) = (doc.get_item(&a).unwrap(), doc.get_item(&ids[0]).unwrap());
        assert_eq!(copy.text, orig.text);
        assert_eq!(copy.notes, orig.notes);
        assert_eq!(copy.when, orig.when);
        assert_eq!(copy.duration, Some(45));
        assert!(copy.event);
        assert_eq!(copy.place, orig.place);
    }

    #[test]
    fn plain_text_pastes_one_item_a_line() {
        let doc = Doc::new().unwrap();
        let lens = Lens::home(&doc);
        let docs = [&doc];
        let cx = Ctx::bare(&doc, &docs, &lens);
        let ids = paste(
            &cx,
            LIST_INBOX,
            None,
            PastedClip {
                text: Some("one\n- [x] two\n".into()),
                ..Default::default()
            },
            None,
        )
        .unwrap();
        let texts: Vec<String> = ids.iter().map(|i| doc.get_item(i).unwrap().text).collect();
        assert_eq!(texts, ["one", "two"]);
    }

    #[test]
    fn a_lane_sets_every_clone_state_done_included() {
        let doc = Doc::new().unwrap();
        let lens = Lens::home(&doc);
        let docs = [&doc];
        let cx = Ctx::bare(&doc, &docs, &lens);
        let list = doc.add_list("Work").unwrap();
        let board = || PastedClip {
            text: Some("one".into()),
            ..Default::default()
        };
        let review = paste(&cx, &list, None, board(), Some(ItemState::Review)).unwrap();
        assert_eq!(
            doc.get_item(&review[0]).unwrap().state,
            WorkflowState::Review
        );
        let done = paste(&cx, &list, None, board(), Some(ItemState::Done)).unwrap();
        assert_eq!(doc.get_item(&done[0]).unwrap().state, WorkflowState::Done);
    }
}
