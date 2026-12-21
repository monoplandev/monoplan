//! wasm-bindgen facade over `monoplan-core`.
//!
//! Surfaces enough of `monoplan-core` for a JS host to (a) round-trip a
//! `Doc` through a storage adapter and (b) drive the sans-IO
//! `Replica` from a browser-owned `WebSocket`, (c) password/recovery derivation.

use wasm_bindgen::prelude::*;

use monoplan_core::{
    AEAD_NONCE_LEN, AppEvent as CoreAppEvent, BootMeta as CoreBootMeta, BootState as CoreBootState,
    ChainHead as CoreChainHead, Dek as CoreDek, Doc as CoreDoc, DocId as CoreDocId,
    EngineOptions as CoreEngineOptions, Event as CoreEvent, ImportSummary as CoreImportSummary,
    InviteSecret as CoreInviteSecret, ItemLifecycle as CoreItemLifecycle, Kek as CoreKek,
    LocalSeq as CoreLocalSeq, LocalStorage as CoreLocalStorage, NotesDeltaOp,
    Replica as CoreReplica, StorageError as CoreStorageError, WrappedDek as CoreWrappedDek,
    derive_password_master, derive_recovery_master, generate_recovery_code,
    hello_frame as core_hello_frame, is_memberships_changed as core_is_memberships_changed,
    kek_from_master, notes, parse_hello_response as core_parse_hello_response, parse_recovery_code,
    server_frame_doc_id as core_server_frame_doc_id,
};
use monoplan_protocol::{
    Chain as CoreChain, EncryptedBlob as CoreEncryptedBlob, KdfParams as CoreKdfParams,
};

/// Install the panic hook so Rust panics surface as readable JS errors
/// in the console rather than `RuntimeError: unreachable`.
#[wasm_bindgen(start)]
pub fn _start() {
    console_error_panic_hook::set_once();
}

fn parse_notes_delta(delta_json: &str) -> Result<Vec<NotesDeltaOp>, JsError> {
    serde_json::from_str::<Vec<NotesDeltaOp>>(delta_json)
        .map_err(|e| JsError::new(&format!("notes delta: {e}")))
}

fn js_err<E: std::fmt::Display>(e: E) -> JsError {
    JsError::new(&e.to_string())
}

fn parse_doc_id(doc_id: &str) -> Result<CoreDocId, JsError> {
    uuid::Uuid::parse_str(doc_id)
        .map(CoreDocId)
        .map_err(|e| JsError::new(&format!("invalid doc_id: {e}")))
}

/// Search tokenizer (`spec/search.md` "Normalization"), exported so JS
/// surfaces that fold names the same way (pickers, the emoji index) share
/// one implementation with the replica.
#[wasm_bindgen]
pub fn tokenize(input: &str) -> Vec<String> {
    monoplan_core::tokenize(input)
}

/// Name-only filter: every query token must prefix some token of `name`;
/// an empty query matches everything.
#[wasm_bindgen(js_name = matchesName)]
pub fn matches_name(name: &str, query: &str) -> bool {
    monoplan_core::matches_name(name, query)
}

// ---------- the notes' Markdown (`monoplan_core::notes`) ----------
//
// The rules of the notes editor (`spec/notes-plan.md` §4): plain
// functions of the text, no doc. Offsets are UTF-16 units.

fn notes_json<T: serde::Serialize>(value: &T) -> Result<String, JsError> {
    serde_json::to_string(value).map_err(js_err)
}

/// Every line of `text`, as JSON: `{kind: {type, value?}, indent, range,
/// prefix, spans: [{style: {type, url?}, open, close}]}`, a range being
/// `{start, end}`.
#[wasm_bindgen(js_name = notesLines)]
pub fn notes_lines(text: &str) -> Result<String, JsError> {
    let text = notes::units(text);
    notes_json(&notes::lines(&text, notes::Range::new(0, text.len())))
}

/// Run a key's or a menu's command (`notes::Command` as JSON) on the text
/// and selection: the edit to make, as JSON `{range, text, selection,
/// next?}`, or `undefined` when it does nothing there.
#[wasm_bindgen(js_name = notesCommand)]
pub fn notes_command(
    text: &str,
    start: usize,
    end: usize,
    command: &str,
) -> Result<Option<String>, JsError> {
    let command = serde_json::from_str(command).map_err(js_err)?;
    notes::run(&notes::units(text), notes::Range::new(start, end), &command)
        .map(|done| notes_json(&done))
        .transpose()
}

/// Where a caret put at `at` stands among the marks not shown.
#[wasm_bindgen(js_name = notesCaretPlace)]
pub fn notes_caret_place(text: &str, at: usize) -> usize {
    notes::caret_place(&notes::units(text), at)
}

/// Where an arrow key takes the caret, or (`extend`) a selection's end.
#[wasm_bindgen(js_name = notesStep)]
pub fn notes_step(text: &str, at: usize, forward: bool, extend: bool) -> usize {
    let step = if extend { notes::step_end } else { notes::step };
    step(&notes::units(text), at, forward)
}

/// The style typing at `at` takes from where it stands, as JSON.
#[wasm_bindgen(js_name = notesStyleAt)]
pub fn notes_style_at(text: &str, at: usize) -> Result<String, JsError> {
    notes_json(&notes::style_at(&notes::units(text), at))
}

/// Whether all that is selected is in `style` (`bold`, `italic`,
/// `strike`, `highlight`, `code`).
#[wasm_bindgen(js_name = notesStyled)]
pub fn notes_styled(text: &str, start: usize, end: usize, style: &str) -> Result<bool, JsError> {
    let style: notes::Inline =
        serde_json::from_value(serde_json::json!({ "type": style })).map_err(js_err)?;
    Ok(notes::styled(
        &notes::units(text),
        notes::Range::new(start, end),
        &style,
    ))
}

/// The link around `at`, as JSON `{label: {start, end}, url}`.
#[wasm_bindgen(js_name = notesLinkAround)]
pub fn notes_link_around(text: &str, at: usize) -> Option<String> {
    notes::link_around(&notes::units(text), at)
        .map(|(label, url)| serde_json::json!({ "label": label, "url": url }).to_string())
}

/// What was typed as an address, made whole; `undefined` when it is none.
#[wasm_bindgen(js_name = notesAddress)]
pub fn notes_address(typed: &str) -> Option<String> {
    notes::typed_address(typed)
}

/// The Markdown of what is seen in a selection, for a copy.
#[wasm_bindgen(js_name = notesMarkdown)]
pub fn notes_markdown(text: &str, start: usize, end: usize) -> String {
    notes::markdown(&notes::units(text), notes::Range::new(start, end))
}

/// Markdown as HTML, for a copy into an app that takes formatted text.
#[wasm_bindgen(js_name = notesHtml)]
pub fn notes_html(markdown: &str) -> String {
    notes::html(markdown)
}

/// Whether a `/` just typed at `at` opens the menu.
#[wasm_bindgen(js_name = notesSlashOpens)]
pub fn notes_slash_opens(text: &str, at: usize) -> bool {
    notes::slash::opens(&notes::units(text), at)
}

/// The open `/` menu's filter; `undefined` closes it.
#[wasm_bindgen(js_name = notesSlashFilter)]
pub fn notes_slash_filter(text: &str, at: usize, start: usize, end: usize) -> Option<String> {
    notes::slash::filter(&notes::units(text), at, notes::Range::new(start, end))
}

/// The entries (indices into `labels`) the filter leaves; `undefined`
/// when what was typed closes the menu.
#[wasm_bindgen(js_name = notesSlashMatches)]
pub fn notes_slash_matches(labels: Vec<String>, filter: &str) -> Option<Vec<usize>> {
    (!notes::slash::closes(&labels, filter)).then(|| notes::slash::matches(&labels, filter))
}

fn search_to_json(results: &[monoplan_core::SearchResult]) -> String {
    serde_json::to_string(results).unwrap_or_else(|_| "[]".to_string())
}

fn suggestions_to_json(rows: &[monoplan_core::PlaceSuggestion]) -> String {
    serde_json::to_string(rows).unwrap_or_else(|_| "[]".to_string())
}

/// The wall time (`YYYY-MM-DDTHH:MM`) in `zone` at the instant the
/// device-local timed `when` names; `undefined` when the value is not
/// timed or the tzdb does not know the zone. What a zone label shows
/// beside a fixed item, and with `[zone]` appended the stored form
/// `setItemWhen` takes.
#[wasm_bindgen(js_name = whenInZone)]
pub fn when_in_zone(when: &str, zone: &str) -> Option<String> {
    // `YYYY-MM-DDTHH:MM`; a bare date would parse as its midnight.
    if when.len() != 16 {
        return None;
    }
    monoplan_core::zone::wall_in_zone(when, zone)
}

/// A stored `when` as this device shows it: a `...[Zone]` value as
/// device-local wall time, anything else unchanged.
#[wasm_bindgen(js_name = whenLocalized)]
pub fn when_localized(stored: &str) -> String {
    monoplan_core::zone::localize(stored)
}

/// The account's known places (`spec/place-plan.md` "Reuse"): every
/// open doc's `placeUsesJson()` merged, deduped and ranked newest use
/// first, as a JSON array of `{place, count, lastUsed}`. `query`
/// narrows by label or address prefix; `limit` 0 = unlimited. An
/// unparseable entry contributes nothing.
#[wasm_bindgen(js_name = placeSuggestionsJson)]
pub fn place_suggestions_json(uses: Vec<String>, query: &str, limit: usize) -> String {
    let uses: Vec<monoplan_core::PlaceSuggestion> = uses
        .iter()
        .filter_map(|json| serde_json::from_str::<Vec<monoplan_core::PlaceSuggestion>>(json).ok())
        .flatten()
        .collect();
    suggestions_to_json(&monoplan_core::merge_place_uses(&uses, query, limit))
}

/// Seal an attachment under its file key (`spec/attachments.md`
/// "Encryption"): the body to `PUT`, `nonce || ciphertext`. `key` is 32
/// random bytes the host generates per file.
#[wasm_bindgen(js_name = sealFile)]
pub fn seal_file(key: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, JsError> {
    monoplan_core::seal_file(key, plaintext).map_err(js_err)
}

/// Open a downloaded attachment with the key from its entry
/// (`Replica.fileKey`). Throws on a wrong key or a damaged body.
#[wasm_bindgen(js_name = openFile)]
pub fn open_file(key: &[u8], blob: &[u8]) -> Result<Vec<u8>, JsError> {
    monoplan_core::open_file(key, blob).map_err(js_err)
}

// ---------- lifecycle ----------

/// Resolved item lifecycle (`spec/data-model.md` "Lifecycle"), mirrored
/// from `monoplan_core::ItemLifecycle` for the wasm boundary: the six
/// workflow states (four open, plus the terminal Done and Cancelled)
/// and the orthogonal `Binned` mask. Passed to
/// `setItemLifecycle` / `setItemsLifecycle`; the board's lane-drop
/// primitive.
#[wasm_bindgen]
#[derive(Clone, Copy)]
pub enum ItemLifecycle {
    Backlog,
    Todo,
    InProgress,
    Review,
    Done,
    Cancelled,
    Binned,
}

impl From<ItemLifecycle> for CoreItemLifecycle {
    fn from(l: ItemLifecycle) -> Self {
        match l {
            ItemLifecycle::Backlog => CoreItemLifecycle::Backlog,
            ItemLifecycle::Todo => CoreItemLifecycle::Todo,
            ItemLifecycle::InProgress => CoreItemLifecycle::InProgress,
            ItemLifecycle::Review => CoreItemLifecycle::Review,
            ItemLifecycle::Done => CoreItemLifecycle::Done,
            ItemLifecycle::Cancelled => CoreItemLifecycle::Cancelled,
            ItemLifecycle::Binned => CoreItemLifecycle::Binned,
        }
    }
}

/// Resolve a JS-side lifecycle argument to the open workflow state a
/// direct capture requires (`spec/board.md` "Capture"): Done, Cancelled
/// and Binned are not capture lanes.
fn open_state_arg(l: ItemLifecycle) -> Result<monoplan_core::WorkflowState, JsError> {
    CoreItemLifecycle::from(l)
        .workflow_state()
        .filter(|s| s.is_open())
        .ok_or_else(|| JsError::new("can only capture directly into an open workflow state"))
}

// ---------- Doc ----------

#[wasm_bindgen]
pub struct Doc {
    inner: CoreDoc,
}

#[wasm_bindgen]
impl Doc {
    /// Fresh doc with built-in state initialised.
    #[wasm_bindgen(js_name = create)]
    pub fn create() -> Result<Doc, JsError> {
        Ok(Doc {
            inner: CoreDoc::new().map_err(js_err)?,
        })
    }

    /// As [`create`](Doc::create), but minting under an explicit Loro
    /// peer id (the one stored on the doc's local row,
    /// `spec/peer-id-plan.md`) instead of a random one — set before the
    /// builtin seed commits, so even the first ops carry it. The caller
    /// must hold the single-tab Web Lock for the life of this doc. `u64::MAX` is reserved by Loro.
    #[wasm_bindgen(js_name = createWithPeer)]
    pub fn create_with_peer(peer: u64) -> Result<Doc, JsError> {
        Ok(Doc {
            inner: CoreDoc::new_with_peer(peer).map_err(js_err)?,
        })
    }

    /// Empty doc — used when bootstrapping a second device that will
    /// receive the seed via the update stream.
    #[wasm_bindgen(js_name = empty)]
    pub fn empty() -> Doc {
        Doc {
            inner: CoreDoc::empty(),
        }
    }

    /// As [`empty`](Doc::empty), but with an explicit Loro peer id —
    /// same contract as [`createWithPeer`](Doc::create_with_peer). The
    /// peer is bound before the replay import so Loro resumes its
    /// counter from the imported history.
    #[wasm_bindgen(js_name = emptyWithPeer)]
    pub fn empty_with_peer(peer: u64) -> Result<Doc, JsError> {
        Ok(Doc {
            inner: CoreDoc::empty_with_peer(peer).map_err(js_err)?,
        })
    }

    /// The Loro peer id local commits are minted under (BigInt in JS).
    #[wasm_bindgen(js_name = peerId)]
    pub fn peer_id(&self) -> u64 {
        self.inner.peer_id()
    }

    /// Set (or clear, with `undefined` / empty) the account id stamped
    /// into `createdBy` on items this doc creates from now on. Call once
    /// at boot, after replay and before the replica takes the doc; leave
    /// unset for anonymous sessions.
    /// Say whether this is the account's personal workspace (Home),
    /// at boot beside `setAuthor` (`Doc::set_personal`).
    #[wasm_bindgen(js_name = setPersonal)]
    pub fn set_personal(&mut self, personal: bool) {
        self.inner.set_personal(personal);
    }

    #[wasm_bindgen(js_name = setAuthor)]
    pub fn set_author(&mut self, account_id: Option<String>) {
        self.inner.set_author(account_id.as_deref());
    }

    /// Decode a doc previously written via [`Doc::save`].
    #[wasm_bindgen(js_name = load)]
    pub fn load(bytes: &[u8]) -> Result<Doc, JsError> {
        Ok(Doc {
            inner: CoreDoc::load(bytes).map_err(js_err)?,
        })
    }

    /// Snapshot + last-pushed VV envelope. Persist this verbatim.
    pub fn save(&self) -> Result<Vec<u8>, JsError> {
        self.inner.save().map_err(js_err)
    }

    /// 32-byte logical-state hash. Stable across replicas at logical
    /// equality. Used in tests to assert convergence.
    pub fn fingerprint(&self) -> Vec<u8> {
        self.inner.fingerprint().to_vec()
    }

    // -- mutations: items --

    #[wasm_bindgen(js_name = addItem)]
    pub fn add_item(&self, list_id: &str, text: &str) -> Result<String, JsError> {
        self.inner.add_item(list_id, text).map_err(js_err)
    }

    #[wasm_bindgen(js_name = addItemAt)]
    pub fn add_item_at(
        &self,
        list_id: &str,
        text: &str,
        target_index: usize,
    ) -> Result<String, JsError> {
        self.inner
            .add_item_at(list_id, text, target_index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = addItemsAt)]
    pub fn add_items_at(
        &self,
        list_id: &str,
        texts: Vec<String>,
        target_index: usize,
    ) -> Result<Vec<String>, JsError> {
        let refs: Vec<&str> = texts.iter().map(|s| s.as_str()).collect();
        self.inner
            .add_items_at(list_id, &refs, target_index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = editItemText)]
    pub fn edit_item_text(&self, item_id: &str, text: &str) -> Result<(), JsError> {
        self.inner.edit_item_text(item_id, text).map_err(js_err)
    }

    /// Start streaming an item's notes as `itemNotesDelta` events; returns
    /// the current plain text for the editor to load. See
    /// `Doc::subscribe_notes`.
    #[wasm_bindgen(js_name = subscribeNotes)]
    pub fn subscribe_notes(&self, item_id: &str) -> Result<String, JsError> {
        self.inner.subscribe_notes(item_id).map_err(js_err)
    }

    #[wasm_bindgen(js_name = unsubscribeNotes)]
    pub fn unsubscribe_notes(&self, item_id: &str) {
        self.inner.unsubscribe_notes(item_id);
    }

    /// Apply an editor delta to an item's notes. `delta_json` is a JSON
    /// array of `{retain}` / `{insert}` / `{delete}` steps in UTF-16
    /// units. One commit with origin `notes:<id>` (excluded from
    /// workspace undo); rejected whole if it does not fit the text.
    #[wasm_bindgen(js_name = applyNotesDelta)]
    pub fn apply_notes_delta(&self, item_id: &str, delta_json: &str) -> Result<(), JsError> {
        let delta = parse_notes_delta(delta_json)?;
        self.inner
            .apply_notes_delta(item_id, &delta)
            .map_err(js_err)
    }

    /// Assign an item to one member by account id (`Some`) or unassign
    /// it (`None`). The id is not checked against the member list.
    #[wasm_bindgen(js_name = setItemAssignee)]
    pub fn set_item_assignee(
        &self,
        item_id: &str,
        assignee: Option<String>,
    ) -> Result<(), JsError> {
        self.inner
            .set_item_assignee(item_id, assignee.as_deref())
            .map_err(js_err)
    }

    /// Add a subtask to an item (`spec/subtasks.md`) at `index` of its
    /// subtasks (omitted or past the end appends), ticked if `done`.
    /// Returns its id.
    #[wasm_bindgen(js_name = addSubtask)]
    pub fn add_subtask(
        &self,
        item_id: &str,
        text: &str,
        index: Option<usize>,
        done: Option<bool>,
    ) -> Result<String, JsError> {
        self.inner
            .add_subtask(item_id, text, index, done.unwrap_or(false))
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = setSubtaskText)]
    pub fn set_subtask_text(
        &self,
        item_id: &str,
        subtask_id: &str,
        text: &str,
    ) -> Result<(), JsError> {
        self.inner
            .set_subtask_text(item_id, subtask_id, text)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = setSubtaskDone)]
    pub fn set_subtask_done(
        &self,
        item_id: &str,
        subtask_id: &str,
        done: bool,
    ) -> Result<(), JsError> {
        self.inner
            .set_subtask_done(item_id, subtask_id, done)
            .map_err(js_err)
    }

    /// Move a subtask so it ends at `index` of the item's subtasks.
    #[wasm_bindgen(js_name = moveSubtask)]
    pub fn move_subtask(
        &self,
        item_id: &str,
        subtask_id: &str,
        index: usize,
    ) -> Result<(), JsError> {
        self.inner
            .move_subtask(item_id, subtask_id, index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = removeSubtask)]
    pub fn remove_subtask(&self, item_id: &str, subtask_id: &str) -> Result<(), JsError> {
        self.inner
            .remove_subtask(item_id, subtask_id)
            .map_err(js_err)
    }

    /// Set (`Some`) or clear (`None`) an item's planned date. The value
    /// must be `YYYY-MM-DD` (all-day) or `YYYY-MM-DDTHH:MM` (timed) or
    /// the call rejects.
    #[wasm_bindgen(js_name = setItemWhen)]
    pub fn set_item_when(&self, item_id: &str, when: Option<String>) -> Result<(), JsError> {
        self.inner
            .set_item_when(item_id, when.as_deref())
            .map_err(js_err)
    }

    /// Fix an item's timed `when` to an IANA zone (`Some`: the stored
    /// clock digits stay and now read in that zone) or make it floating
    /// again (`None`: at the time this device shows). Rejects without a
    /// timed `when`, or on a zone the bundled tzdb does not know.
    #[wasm_bindgen(js_name = setItemWhenZone)]
    pub fn set_item_when_zone(&self, item_id: &str, zone: Option<String>) -> Result<(), JsError> {
        self.inner
            .set_item_when_zone(item_id, zone.as_deref())
            .map_err(js_err)
    }

    /// Set (`Some`) or clear (`None`) an item's pending date suggestion;
    /// the value has the shape `setItemWhen` takes. Clearing is how a
    /// declined suggestion is recorded.
    #[wasm_bindgen(js_name = setItemWhenSuggested)]
    pub fn set_item_when_suggested(
        &self,
        item_id: &str,
        when: Option<String>,
    ) -> Result<(), JsError> {
        self.inner
            .set_item_when_suggested(item_id, when.as_deref())
            .map_err(js_err)
    }

    /// Mark an item as an event (`true`, needs a `when`) or as a task
    /// again (`false`). An event's past date goes by; a task's is overdue.
    #[wasm_bindgen(js_name = setItemEvent)]
    pub fn set_item_event(&self, item_id: &str, event: bool) -> Result<(), JsError> {
        self.inner.set_item_event(item_id, event).map_err(js_err)
    }

    /// Accept an item's pending date suggestion: it becomes the `when`
    /// and is cleared, in one commit. False when none was pending.
    #[wasm_bindgen(js_name = acceptItemWhenSuggestion)]
    pub fn accept_item_when_suggestion(&self, item_id: &str) -> Result<bool, JsError> {
        self.inner
            .accept_item_when_suggestion(item_id)
            .map_err(js_err)
    }

    /// Set (`Some`, whole minutes in `1..=525600`) or clear (`None`) an
    /// item's duration. Only meaningful beside a timed `when`.
    #[wasm_bindgen(js_name = setItemDuration)]
    pub fn set_item_duration(&self, item_id: &str, duration: Option<u32>) -> Result<(), JsError> {
        self.inner
            .set_item_duration(item_id, duration)
            .map_err(js_err)
    }

    /// Set (`Some`, JSON text of `{label, lat?, lon?, address?, ref?}`) or
    /// clear (`None`) an item's place. Validation is the core's.
    #[wasm_bindgen(js_name = setItemPlace)]
    pub fn set_item_place(&self, item_id: &str, place_json: Option<String>) -> Result<(), JsError> {
        let place = parse_place_json(place_json.as_deref())?;
        self.inner
            .set_item_place(item_id, place.as_ref())
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = moveItem)]
    pub fn move_item(
        &self,
        item_id: &str,
        target_list_id: &str,
        target_index: usize,
    ) -> Result<(), JsError> {
        self.inner
            .move_item(item_id, target_list_id, target_index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemDone)]
    pub fn set_item_done(&self, item_id: &str, done: bool) -> Result<(), JsError> {
        self.inner.set_item_done(item_id, done).map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemsDone)]
    pub fn set_items_done(&self, item_ids: Vec<String>, done: bool) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.inner.set_items_done(&refs, done).map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemBinned)]
    pub fn set_item_binned(&self, item_id: &str, binned: bool) -> Result<(), JsError> {
        self.inner.set_item_binned(item_id, binned).map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemsBinned)]
    pub fn set_items_binned(&self, item_ids: Vec<String>, binned: bool) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.inner.set_items_binned(&refs, binned).map_err(js_err)
    }

    #[wasm_bindgen(js_name = deleteBinned)]
    pub fn delete_binned(&self, item_id: &str) -> Result<(), JsError> {
        self.inner.delete_binned(item_id).map_err(js_err)
    }

    #[wasm_bindgen(js_name = deleteBinnedItems)]
    pub fn delete_binned_items(&self, item_ids: Vec<String>) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.inner.delete_binned_items(&refs).map_err(js_err)
    }

    #[wasm_bindgen(js_name = emptyBin)]
    pub fn empty_bin(&self) -> Result<usize, JsError> {
        self.inner.empty_bin().map_err(js_err)
    }

    /// Explicit stale/duplicate/missing order-entry repair. Returns the
    /// number of repairs (0 = doc was clean, nothing committed).
    pub fn reconcile(&self) -> Result<usize, JsError> {
        self.inner.reconcile().map_err(js_err)
    }

    // -- mutations: lists --

    #[wasm_bindgen(js_name = addList)]
    pub fn add_list(&self, name: &str) -> Result<String, JsError> {
        self.inner.add_list(name).map_err(js_err)
    }

    #[wasm_bindgen(js_name = renameList)]
    pub fn rename_list(&self, list_id: &str, name: &str) -> Result<(), JsError> {
        self.inner.rename_list(list_id, name).map_err(js_err)
    }

    /// Set (`icon` = emoji grapheme) or clear (`icon` = "") a list's
    /// display icon. See `monoplan_core::Doc::set_list_icon`.
    #[wasm_bindgen(js_name = setListIcon)]
    pub fn set_list_icon(&self, list_id: &str, icon: &str) -> Result<(), JsError> {
        self.inner.set_list_icon(list_id, icon).map_err(js_err)
    }

    /// Save (`view` = `"list"` / `"board"` / `"board:<lanes>"`) or clear
    /// (`view` = "") a list's default view. Accepts the reserved `inbox`
    /// too. See `monoplan_core::Doc::set_default_view`.
    #[wasm_bindgen(js_name = setDefaultView)]
    pub fn set_default_view(&self, list_id: &str, view: &str) -> Result<(), JsError> {
        self.inner
            .set_default_view(list_id, parse_default_view_arg(view)?)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = moveList)]
    pub fn move_list(&self, list_id: &str, target_index: usize) -> Result<(), JsError> {
        self.inner.move_list(list_id, target_index).map_err(js_err)
    }

    /// Place a list in the sidebar tree: under `parent` (`undefined`:
    /// top level), directly above the sibling `before` in that group
    /// (`undefined`: the group's end). One commit, one undo step. See
    /// `monoplan_core::Doc::place_list` (`spec/nested-lists-plan.md`).
    #[wasm_bindgen(js_name = placeList)]
    pub fn place_list(
        &self,
        list_id: &str,
        parent: Option<String>,
        before: Option<String>,
    ) -> Result<(), JsError> {
        self.inner
            .place_list(list_id, parent.as_deref(), before.as_deref())
            .map_err(js_err)
    }

    /// Archive (`true`) or unarchive (`false`) a user-created list.
    /// Metadata-only; refuses for `inbox`. See
    /// `monoplan_core::Doc::set_list_archived`.
    #[wasm_bindgen(js_name = setListArchived)]
    pub fn set_list_archived(&self, list_id: &str, archived: bool) -> Result<(), JsError> {
        self.inner
            .set_list_archived(list_id, archived)
            .map_err(js_err)
    }

    /// Delete a user list (`spec/inbox-plan.md`): its row goes and every
    /// item it held is left with no list (Inbox); with `to_bin`, what
    /// every client passes, its open items are binned too. One commit,
    /// one undo step.
    #[wasm_bindgen(js_name = deleteList)]
    pub fn delete_list(&self, list_id: &str, to_bin: bool) -> Result<(), JsError> {
        let mode = if to_bin {
            monoplan_core::DeleteListMode::ToBin
        } else {
            monoplan_core::DeleteListMode::ToInbox
        };
        self.inner.delete_list(list_id, mode).map_err(js_err)
    }

    /// Name the doc (`""` un-names it). Doc content: every member sees
    /// it. See `spec/sharing-plan.md`.
    #[wasm_bindgen(js_name = setDocName)]
    pub fn set_doc_name(&self, name: &str) -> Result<(), JsError> {
        self.inner.set_doc_name(Some(name)).map_err(js_err)
    }

    /// Hide / show a doc on the merged calendar lens. Personal: call on
    /// the Home doc only.
    #[wasm_bindgen(js_name = setCalendarDocHidden)]
    pub fn set_calendar_doc_hidden(&self, doc_id: &str, hidden: bool) -> Result<(), JsError> {
        self.inner
            .set_calendar_doc_hidden(doc_id, hidden)
            .map_err(js_err)
    }

    // ---------- lifecycle (spec/board.md, spec/data-model.md) ----------

    /// Move one item to `lifecycle` in a single commit (the board's
    /// lane-drop primitive). Writes the workflow register / bin mask
    /// (plus reflection stamps) per the transition table.
    #[wasm_bindgen(js_name = setItemLifecycle)]
    pub fn set_item_lifecycle(
        &self,
        item_id: &str,
        lifecycle: ItemLifecycle,
    ) -> Result<(), JsError> {
        self.inner
            .set_item_lifecycle(item_id, lifecycle.into())
            .map_err(js_err)
    }

    /// Bulk [`Self::set_item_lifecycle`] — move many items to the same
    /// target lifecycle in one commit.
    #[wasm_bindgen(js_name = setItemsLifecycle)]
    pub fn set_items_lifecycle(
        &self,
        item_ids: Vec<String>,
        lifecycle: ItemLifecycle,
    ) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.inner
            .set_items_lifecycle(&refs, lifecycle.into())
            .map_err(js_err)
    }

    /// Append a new item directly in an open workflow state (board
    /// open-lane capture). `state` must be one of the four open states.
    #[wasm_bindgen(js_name = addItemInState)]
    pub fn add_item_in_state(
        &self,
        list_id: &str,
        text: &str,
        state: ItemLifecycle,
    ) -> Result<String, JsError> {
        self.inner
            .add_item_in_state(list_id, text, open_state_arg(state)?)
            .map_err(js_err)
    }

    /// Insert a new item in an open workflow state at `target_index` in
    /// the list's Open projection (same index space as `addItemAt`), one
    /// commit.
    #[wasm_bindgen(js_name = addItemInStateAt)]
    pub fn add_item_in_state_at(
        &self,
        list_id: &str,
        text: &str,
        state: ItemLifecycle,
        target_index: usize,
    ) -> Result<String, JsError> {
        self.inner
            .add_item_in_state_at(list_id, text, open_state_arg(state)?, target_index)
            .map_err(js_err)
    }

    // ---------- focus (spec/focus.md) ----------

    /// Add a FocusRef to `item_id` at visible position `index`
    /// (`usize::MAX` / a large number appends), one commit. No-op if the
    /// item is already focused or is not Open; errors if unknown. Folds a
    /// dead-ref sweep into the same commit.
    #[wasm_bindgen(js_name = addToFocus)]
    pub fn add_to_focus(&self, item_id: &str, index: usize) -> Result<(), JsError> {
        self.inner.add_to_focus(item_id, index).map_err(js_err)
    }

    /// Batch add: append a FocusRef for each of `item_ids` (in order) to
    /// the Focus lens in one commit. Unknown / not-Open / already-focused
    /// ids are skipped.
    #[wasm_bindgen(js_name = addToFocusMany)]
    pub fn add_to_focus_many(&self, item_ids: Vec<String>) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.inner.add_to_focus_many(&refs).map_err(js_err)
    }

    /// See `Doc::set_place_alert` (`spec/place-alerts.md`): ask for or
    /// stop an alert near an item's place. Home's replica only.
    #[wasm_bindgen(js_name = setPlaceAlert)]
    pub fn set_place_alert(&self, item_id: &str, on: bool) -> Result<(), JsError> {
        self.inner.set_place_alert(item_id, on).map_err(js_err)
    }

    /// The ids of the items the account asked to be alerted at, in no
    /// order.
    #[wasm_bindgen(js_name = placeAlertIds)]
    pub fn place_alert_ids(&self) -> Vec<String> {
        self.inner.place_alert_ids()
    }

    /// Remove `item_id`'s FocusRef(s) from the Focus lens, one commit.
    /// The item itself is untouched.
    #[wasm_bindgen(js_name = removeFromFocus)]
    pub fn remove_from_focus(&self, item_id: &str) -> Result<(), JsError> {
        self.inner.remove_from_focus(item_id).map_err(js_err)
    }

    /// Batch remove: drop each id's FocusRef(s) from the Focus lens in one
    /// commit. The items are untouched.
    #[wasm_bindgen(js_name = removeFromFocusMany)]
    pub fn remove_from_focus_many(&self, item_ids: Vec<String>) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.inner.remove_from_focus_many(&refs).map_err(js_err)
    }

    /// Reorder `item_id`'s FocusRef to visible position `index` within the
    /// Focus lens, one commit.
    #[wasm_bindgen(js_name = moveInFocus)]
    pub fn move_in_focus(&self, item_id: &str, index: usize) -> Result<(), JsError> {
        self.inner.move_in_focus(item_id, index).map_err(js_err)
    }

    /// Visible **local** Focus item ids in curated order (Open, deduped).
    /// Foreign entries are skipped; `focusEntriesJson` has the full lens.
    #[wasm_bindgen(js_name = focusRefIds)]
    pub fn focus_ref_ids(&self) -> Vec<String> {
        self.inner.focus_refs()
    }

    /// Every live Focus entry in curated order as a JSON array of
    /// `{docId: string | null, itemId}` — `docId` null means this doc.
    /// Foreign entries are kept verbatim for the host to resolve; this is
    /// the order `addToFocus` / `moveInFocus` indices address.
    #[wasm_bindgen(js_name = focusEntriesJson)]
    pub fn focus_entries_json(&self) -> String {
        let rows: Vec<serde_json::Value> = self
            .inner
            .focus_entries()
            .into_iter()
            .map(|r| serde_json::json!({ "docId": r.doc_id, "itemId": r.item_id }))
            .collect();
        serde_json::to_string(&rows).unwrap_or_else(|_| "[]".to_string())
    }

    /// Add a foreign FocusRef (`docId:itemId`, an item in another open
    /// doc) at entry position `index`, one commit. No Open check — the
    /// host resolved the item and prunes the ref when it closes. No-op if
    /// the item is already focused.
    #[wasm_bindgen(js_name = addForeignToFocus)]
    pub fn add_foreign_to_focus(
        &self,
        doc_id: &str,
        item_id: &str,
        index: usize,
    ) -> Result<(), JsError> {
        self.inner
            .add_foreign_to_focus(doc_id, item_id, index)
            .map_err(js_err)
    }

    /// Ranked search over items and lists (`spec/search.md`) as a JSON
    /// array of `{id, kind, title, body?, listId?, lifecycle?, score}`.
    #[wasm_bindgen(js_name = searchJson)]
    pub fn search_json(&self, query: &str, limit: usize) -> String {
        search_to_json(&self.inner.search(query, limit))
    }

    /// This doc's raw place uses (`spec/place-plan.md` "Reuse") as a
    /// JSON array of `{place, count, lastUsed}`: one input to the
    /// module-level `placeSuggestionsJson`, which merges every open
    /// doc's into the account's known places.
    #[wasm_bindgen(js_name = placeUsesJson)]
    pub fn place_uses_json(&self) -> String {
        suggestions_to_json(&self.inner.place_uses())
    }

    /// The Focus lens as a JSON array of `ItemView`s in curated order —
    /// same element shape as `itemsInListJson`.
    #[wasm_bindgen(js_name = focusViewJson)]
    pub fn focus_view_json(&self) -> String {
        items_to_json(&self.inner.focus_view())
    }

    // -- reads (return JSON for now; replace with serde-wasm-bindgen
    //    structured returns once a real consumer needs them) --

    #[wasm_bindgen(js_name = itemsInListJson)]
    pub fn items_in_list_json(&self, list_id: &str, include_binned: bool) -> String {
        let items = self.inner.items_in_list(list_id, include_binned);
        items_to_json(&items)
    }

    #[wasm_bindgen(js_name = binnedItemsJson)]
    pub fn binned_items_json(&self) -> String {
        items_to_json(&self.inner.binned_items())
    }

    #[wasm_bindgen(js_name = allListsJson)]
    pub fn all_lists_json(&self) -> String {
        lists_to_json(&self.inner.all_lists())
    }

    #[wasm_bindgen(js_name = getSettingsJson)]
    pub fn get_settings_json(&self) -> String {
        settings_to_json(&self.inner.get_settings())
    }

    // -- view-id helpers: order-stable id arrays that the JS store
    //    turns into per-view DnD sources --

    /// Ids of `Open` items (the four open workflow states) in `list_id`,
    /// in resolved per-list order (`spec/data-model.md` "Resolved
    /// order"). The board partitions this by each item's register state
    /// into the open lanes.
    #[wasm_bindgen(js_name = openItemIds)]
    pub fn open_item_ids(&self, list_id: &str) -> Vec<String> {
        self.inner.open_item_ids(list_id)
    }

    /// Ids of all closed (`Done` or `Cancelled`), not-binned items,
    /// sorted by the register's `at` descending — the Done view.
    #[wasm_bindgen(js_name = doneItemIds)]
    pub fn done_item_ids(&self) -> Vec<String> {
        self.inner.done_item_ids()
    }

    /// Ids of all `Binned` items, sorted by `binned_at` descending.
    #[wasm_bindgen(js_name = binnedItemIds)]
    pub fn binned_item_ids(&self) -> Vec<String> {
        self.inner.binned_item_ids()
    }

    /// Single-item read by id; returns the JSON shape of `itemsInListJson`'s
    /// elements, or `null` if no such item.
    #[wasm_bindgen(js_name = getItemJson)]
    pub fn get_item_json(&self, item_id: &str) -> Option<String> {
        self.inner.get_item(item_id).map(|i| item_to_json(&i))
    }

    /// Single-list-meta read by id; mirrors `getItemJson` for lists.
    #[wasm_bindgen(js_name = getListMetaJson)]
    pub fn get_list_meta_json(&self, list_id: &str) -> Option<String> {
        self.inner.get_list_meta(list_id).map(|l| list_to_json(&l))
    }

    // -- update stream --

    #[wasm_bindgen(js_name = hasUncapturedOps)]
    pub fn has_uncaptured_ops(&self) -> bool {
        self.inner.has_uncaptured_ops()
    }

    /// Encrypted blob containing every commit since `last_persisted_vv`
    /// (the WAL capture cursor). Returns `null` if there's nothing new.
    #[wasm_bindgen(js_name = pendingExport)]
    pub fn pending_export(&self, dek: &Dek) -> Result<Option<EncryptedBlob>, JsError> {
        Ok(self
            .inner
            .pending_export(&dek.inner)
            .map_err(js_err)?
            .map(|b| EncryptedBlob { inner: b }))
    }

    /// Mark every committed op as durably captured. Call after
    /// `pendingExport`'s blob has been persisted.
    #[wasm_bindgen(js_name = markPersisted)]
    pub fn mark_persisted(&mut self) {
        self.inner.mark_persisted();
    }

    /// Decrypt and apply a peer update blob.
    #[wasm_bindgen(js_name = applyRemote)]
    pub fn apply_remote(&mut self, dek: &Dek, blob: &EncryptedBlob) -> Result<(), JsError> {
        self.inner
            .apply_remote(&dek.inner, &blob.inner)
            .map(|_| ())
            .map_err(js_err)
    }

    // -- oplog primitives --
    //
    // These three methods back the browser local-snapshot + oplog
    // adapter (`spec/local-storage.md`). The JS host:
    //   1. captures `oplogVvBytes()` after each commit,
    //   2. asks for `exportUpdatesAfter(prev_vv)` to get the delta,
    //   3. encrypts + appends it to IndexedDB,
    //   4. on boot, walks the oplog and feeds each plaintext blob back
    //      via `importOplogUpdates`.

    /// Encoded current oplog VersionVector.
    #[wasm_bindgen(js_name = oplogVvBytes)]
    pub fn oplog_vv_bytes(&self) -> Vec<u8> {
        self.inner.oplog_vv_bytes()
    }

    /// Plaintext Loro update bytes for everything committed strictly
    /// after `from_vv`. JS encrypts the result before writing it to
    /// IndexedDB.
    #[wasm_bindgen(js_name = exportUpdatesAfter)]
    pub fn export_updates_after(&self, from_vv: &[u8]) -> Result<Vec<u8>, JsError> {
        self.inner
            .export_updates_after_bytes(from_vv)
            .map_err(js_err)
    }

    /// Plaintext full-state Loro snapshot — for user-driven backup
    /// (`monoplan.bin`). Loro's `Doc::load`-equivalent reconstructs
    /// identical state from this blob.
    #[wasm_bindgen(js_name = exportSnapshot)]
    pub fn export_snapshot(&self) -> Result<Vec<u8>, JsError> {
        self.inner.export_snapshot_bytes().map_err(js_err)
    }

    /// Pretty-printed JSON dump of every list + item — semantic
    /// (human-readable) export, paired with the binary `exportSnapshot`
    /// CRDT-state export.
    #[wasm_bindgen(js_name = exportJson)]
    pub fn export_json(&self) -> String {
        self.inner.export_json_string()
    }

    /// Additive JSON import — counterpart to `exportJson`. Source lists
    /// become fresh local lists; `inbox`-bound items land in the local
    /// `inbox`; existing local content is untouched. Returns a JSON
    /// string of `{ listsAdded, itemsAdded, itemsSkipped, focusAdded }`
    /// for UI summary.
    #[wasm_bindgen(js_name = importJson)]
    pub fn import_json(&self, json: &str) -> Result<String, JsError> {
        let summary = self.inner.import_json_str(json).map_err(js_err)?;
        Ok(summary_to_json(&summary))
    }

    /// Replay one oplog row. Caller has already decrypted; we just feed
    /// it back through the Loro doc tagged so the per-session undo
    /// stack stays clean.
    #[wasm_bindgen(js_name = importOplogUpdates)]
    pub fn import_oplog_updates(&mut self, plaintext: &[u8]) -> Result<(), JsError> {
        self.inner.import_oplog_updates(plaintext).map_err(js_err)
    }

    /// Replay one boot blob without rebuilding the item index. Pair every
    /// sequence of calls with exactly one `finishOplogReplay()`.
    #[wasm_bindgen(js_name = replayOplogUpdate)]
    pub fn replay_oplog_update(&mut self, plaintext: &[u8]) -> Result<(), JsError> {
        self.inner.replay_oplog_update(plaintext).map_err(js_err)
    }

    /// Complete silent local hydration and rebuild disposable indexes once.
    #[wasm_bindgen(js_name = finishOplogReplay)]
    pub fn finish_oplog_replay(&self) {
        self.inner.finish_oplog_replay();
    }

    // -- undo / redo --

    pub fn undo(&self) -> Result<bool, JsError> {
        self.inner.undo().map_err(js_err)
    }

    pub fn redo(&self) -> Result<bool, JsError> {
        self.inner.redo().map_err(js_err)
    }

    #[wasm_bindgen(js_name = canUndo)]
    pub fn can_undo(&self) -> bool {
        self.inner.can_undo()
    }

    #[wasm_bindgen(js_name = canRedo)]
    pub fn can_redo(&self) -> bool {
        self.inner.can_redo()
    }
}

// ---------- Dek ----------

#[wasm_bindgen]
pub struct Dek {
    inner: CoreDek,
}

#[wasm_bindgen]
impl Dek {
    /// Fresh random DEK. Called once at signup.
    pub fn generate() -> Dek {
        Dek {
            inner: CoreDek::generate(),
        }
    }

    #[wasm_bindgen(js_name = fromHex)]
    pub fn from_hex(hex: &str) -> Result<Dek, JsError> {
        let bytes = hex::decode(hex).map_err(js_err)?;
        Ok(Dek {
            inner: CoreDek::from_bytes(&bytes).map_err(js_err)?,
        })
    }

    /// Duplicate the DEK handle. Needed because
    /// `new Replica(doc, dek, ...)` *consumes* the JS handle, but
    /// we also want the DEK around for encrypt-at-rest of the local op log.
    /// Named `dup` (not `clone`) to dodge the `Clone` trait clash on
    /// the wasm wrapper while still being clear about the intent.
    #[wasm_bindgen(js_name = clone)]
    pub fn dup(&self) -> Dek {
        Dek {
            inner: self.inner.clone(),
        }
    }

    #[wasm_bindgen(js_name = toHex)]
    pub fn to_hex(&self) -> String {
        hex::encode(self.inner.as_bytes())
    }

    /// Encrypt an arbitrary byte buffer with this DEK. Used to
    /// encrypt-at-rest the local op log + snapshots in IndexedDB
    /// (`IdbStorage`).
    pub fn seal(&self, plaintext: &[u8]) -> Result<EncryptedBlob, JsError> {
        let (ciphertext, nonce) = self.inner.seal(plaintext).map_err(js_err)?;
        Ok(EncryptedBlob {
            inner: CoreEncryptedBlob {
                ciphertext,
                nonce: nonce.to_vec(),
            },
        })
    }

    /// Decrypt a buffer previously produced by `seal`.
    pub fn open(&self, blob: &EncryptedBlob) -> Result<Vec<u8>, JsError> {
        self.inner
            .open(&blob.inner.ciphertext, &blob.inner.nonce)
            .map_err(js_err)
    }
}

// ---------- Auth derivation ----------

/// Result of `deriveLogin`: KEK (in-memory only — pass to `unwrapDek`)
/// and the auth secret to ship to the server. Both are 32-byte arrays.
#[wasm_bindgen]
pub struct DerivedLogin {
    kek: Vec<u8>,
    auth_secret: Vec<u8>,
}

#[wasm_bindgen]
impl DerivedLogin {
    #[wasm_bindgen(getter)]
    pub fn kek(&self) -> Vec<u8> {
        self.kek.clone()
    }

    #[wasm_bindgen(getter, js_name = authSecret)]
    pub fn auth_secret(&self) -> Vec<u8> {
        self.auth_secret.clone()
    }
}

/// Run Argon2id over `password + salt` and split the master into a
/// `kek` (used to unwrap the DEK locally) and `auth_secret` (sent to
/// the server as the login credential). Hundreds of milliseconds —
/// the caller should show a spinner.
///
/// `m_kib`/`t`/`p` are the KdfParams the server returned from
/// `/api/account/prelogin`.
#[wasm_bindgen(js_name = deriveLogin)]
pub fn derive_login(
    password: &str,
    salt: &[u8],
    m_kib: u32,
    t: u32,
    p: u32,
) -> Result<DerivedLogin, JsError> {
    let params = CoreKdfParams { m_kib, t, p };
    let master = derive_password_master(password.as_bytes(), salt, params).map_err(js_err)?;
    let kek = kek_from_master(&master).map_err(js_err)?;
    let auth = master.auth_secret().map_err(js_err)?;
    Ok(DerivedLogin {
        kek: kek.as_bytes().to_vec(),
        auth_secret: auth.as_bytes().to_vec(),
    })
}

/// `wrapDek` output: ciphertext + 24-byte XChaCha20-Poly1305 nonce.
/// Pair with the local `kek` from `deriveLogin` at signup; ship both
/// to `/api/account/signup` as `wrapped_dek` / `wrapped_dek_nonce`.
#[wasm_bindgen]
pub struct WrappedDekJs {
    ciphertext: Vec<u8>,
    nonce: Vec<u8>,
}

#[wasm_bindgen]
impl WrappedDekJs {
    #[wasm_bindgen(getter)]
    pub fn ciphertext(&self) -> Vec<u8> {
        self.ciphertext.clone()
    }

    #[wasm_bindgen(getter)]
    pub fn nonce(&self) -> Vec<u8> {
        self.nonce.clone()
    }
}

/// Encrypt a DEK with a KEK. Used at signup and on password change /
/// reset. Browser WebCrypto can't do XChaCha20-Poly1305 so this lives
/// in wasm alongside the rest of the e2ee primitives.
#[wasm_bindgen(js_name = wrapDek)]
pub fn wrap_dek(kek_bytes: &[u8], dek: &Dek) -> Result<WrappedDekJs, JsError> {
    let kek = CoreKek::from_bytes(kek_bytes).map_err(js_err)?;
    let w = kek.wrap(&dek.inner).map_err(js_err)?;
    Ok(WrappedDekJs {
        ciphertext: w.ciphertext,
        nonce: w.nonce.to_vec(),
    })
}

/// Decrypt the *primary* membership's wrap shipped from
/// `/api/account/login` using the local `kek` from `deriveLogin`,
/// yielding the Home DEK. Wrong password → throws. Other memberships
/// are Home-DEK wraps: see `unwrapDekWithDek`.
#[wasm_bindgen(js_name = unwrapDek)]
pub fn unwrap_dek(
    kek_bytes: &[u8],
    wrapped_ciphertext: &[u8],
    wrapped_nonce: &[u8],
) -> Result<Dek, JsError> {
    let kek = CoreKek::from_bytes(kek_bytes).map_err(js_err)?;
    if wrapped_nonce.len() != AEAD_NONCE_LEN {
        return Err(JsError::new(&format!(
            "wrapped_dek_nonce: expected {AEAD_NONCE_LEN} bytes, got {}",
            wrapped_nonce.len()
        )));
    }
    let mut nonce = [0u8; AEAD_NONCE_LEN];
    nonce.copy_from_slice(wrapped_nonce);
    let wrapped = CoreWrappedDek {
        ciphertext: wrapped_ciphertext.to_vec(),
        nonce,
    };
    let dek = kek.unwrap(&wrapped).map_err(js_err)?;
    Ok(Dek { inner: dek })
}

/// Wrap a doc's DEK under the Home DEK (the primary doc's DEK, which
/// is the account key). Used for `POST /api/docs` and, later, for
/// accepting an invite: the result is the new membership's
/// `wrapped_dek` / `wrapped_dek_nonce`. Never used for the primary doc
/// itself, whose wrap is under the password KEK (`wrapDek`).
#[wasm_bindgen(js_name = wrapDekWithDek)]
pub fn wrap_dek_with_dek(home: &Dek, dek: &Dek) -> Result<WrappedDekJs, JsError> {
    let w = home.inner.wrap_dek(&dek.inner).map_err(js_err)?;
    Ok(WrappedDekJs {
        ciphertext: w.ciphertext,
        nonce: w.nonce.to_vec(),
    })
}

/// Open a non-primary membership's wrap (from `/api/account/login` or
/// `GET /api/docs`) with the Home DEK. Throws on the wrong key, which
/// includes handing it the primary membership's KEK wrap by mistake.
#[wasm_bindgen(js_name = unwrapDekWithDek)]
pub fn unwrap_dek_with_dek(
    home: &Dek,
    wrapped_ciphertext: &[u8],
    wrapped_nonce: &[u8],
) -> Result<Dek, JsError> {
    if wrapped_nonce.len() != AEAD_NONCE_LEN {
        return Err(JsError::new(&format!(
            "wrapped_dek_nonce: expected {AEAD_NONCE_LEN} bytes, got {}",
            wrapped_nonce.len()
        )));
    }
    let mut nonce = [0u8; AEAD_NONCE_LEN];
    nonce.copy_from_slice(wrapped_nonce);
    let wrapped = CoreWrappedDek {
        ciphertext: wrapped_ciphertext.to_vec(),
        nonce,
    };
    let dek = home.inner.unwrap_dek(&wrapped).map_err(js_err)?;
    Ok(Dek { inner: dek })
}

// ---------- Sharing links ----------

/// The fragment secret of a sharing link (`spec/sharing-plan.md`
/// §Invites). `id()` is what the client sends to the server; `wrap` /
/// `unwrap` move the doc's DEK through the link. The secret itself never
/// leaves the browser except inside the URL the inviter copies.
#[wasm_bindgen]
pub struct InviteSecret {
    inner: CoreInviteSecret,
}

#[wasm_bindgen]
impl InviteSecret {
    pub fn generate() -> InviteSecret {
        InviteSecret {
            inner: CoreInviteSecret::generate(),
        }
    }

    #[wasm_bindgen(js_name = fromHex)]
    pub fn from_hex(hex: &str) -> Result<InviteSecret, JsError> {
        let bytes = hex::decode(hex).map_err(js_err)?;
        Ok(InviteSecret {
            inner: CoreInviteSecret::from_bytes(&bytes).map_err(js_err)?,
        })
    }

    #[wasm_bindgen(js_name = toHex)]
    pub fn to_hex(&self) -> String {
        hex::encode(self.inner.as_bytes())
    }

    /// The server lookup id, 64-char hex. One-way from the secret.
    pub fn id(&self) -> Result<String, JsError> {
        Ok(hex::encode(self.inner.id().map_err(js_err)?))
    }

    /// Inviter: the doc's DEK under the invite KEK, for
    /// `POST /api/docs/:id/invites`.
    pub fn wrap(&self, dek: &Dek) -> Result<WrappedDekJs, JsError> {
        let w = self.inner.wrap(&dek.inner).map_err(js_err)?;
        Ok(WrappedDekJs {
            ciphertext: w.ciphertext,
            nonce: w.nonce.to_vec(),
        })
    }

    /// Invitee: open the wrap `GET /api/invites/:id` returned.
    pub fn unwrap(&self, wrapped_ciphertext: &[u8], wrapped_nonce: &[u8]) -> Result<Dek, JsError> {
        if wrapped_nonce.len() != AEAD_NONCE_LEN {
            return Err(JsError::new(&format!(
                "wrapped_dek_nonce: expected {AEAD_NONCE_LEN} bytes, got {}",
                wrapped_nonce.len()
            )));
        }
        let mut nonce = [0u8; AEAD_NONCE_LEN];
        nonce.copy_from_slice(wrapped_nonce);
        let wrapped = CoreWrappedDek {
            ciphertext: wrapped_ciphertext.to_vec(),
            nonce,
        };
        Ok(Dek {
            inner: self.inner.unwrap(&wrapped).map_err(js_err)?,
        })
    }
}

// ---------- Recovery code ----------

/// Result of `deriveRecovery`: recovery KEK (in-memory only — pass to
/// `unwrapDek` to open the server-held recovery wrap) and the recovery
/// auth secret to send to `/api/account/recover`. Both are 32-byte
/// arrays, mirroring `DerivedLogin`.
#[wasm_bindgen]
pub struct DerivedRecovery {
    recovery_kek: Vec<u8>,
    recovery_auth_secret: Vec<u8>,
}

#[wasm_bindgen]
impl DerivedRecovery {
    #[wasm_bindgen(getter, js_name = recoveryKek)]
    pub fn recovery_kek(&self) -> Vec<u8> {
        self.recovery_kek.clone()
    }

    #[wasm_bindgen(getter, js_name = recoveryAuthSecret)]
    pub fn recovery_auth_secret(&self) -> Vec<u8> {
        self.recovery_auth_secret.clone()
    }
}

/// Fresh 12-word BIP39 phrase. Show once at signup; never persist on
/// the client (the user's the only one who keeps it).
#[wasm_bindgen(js_name = generateRecoveryCode)]
pub fn generate_recovery_code_js() -> Result<String, JsError> {
    Ok(generate_recovery_code()
        .map_err(js_err)?
        .as_str()
        .to_string())
}

/// Validate + normalize a user-typed recovery phrase. Tolerates extra
/// whitespace and case. Throws on invalid words or bad checksum — the
/// UI should surface that as "recovery code not recognized."
#[wasm_bindgen(js_name = parseRecoveryCode)]
pub fn parse_recovery_code_js(input: &str) -> Result<String, JsError> {
    Ok(parse_recovery_code(input)
        .map_err(js_err)?
        .as_str()
        .to_string())
}

/// Argon2id over the recovery phrase + `recovery_salt`, then HKDF into
/// the recovery KEK and recovery auth secret. Mirrors `deriveLogin`'s
/// shape so the host can shovel both into `wrapDek`/`unwrapDek` and the
/// recovery endpoint without thinking about the split.
#[wasm_bindgen(js_name = deriveRecovery)]
pub fn derive_recovery_js(
    recovery_code: &str,
    salt: &[u8],
    m_kib: u32,
    t: u32,
    p: u32,
) -> Result<DerivedRecovery, JsError> {
    let params = CoreKdfParams { m_kib, t, p };
    let master = derive_recovery_master(recovery_code, salt, params).map_err(js_err)?;
    let kek = master.kek().map_err(js_err)?;
    let auth = master.auth_secret().map_err(js_err)?;
    Ok(DerivedRecovery {
        recovery_kek: kek.as_bytes().to_vec(),
        recovery_auth_secret: auth.as_bytes().to_vec(),
    })
}

// ---------- EncryptedBlob ----------

#[wasm_bindgen]
pub struct EncryptedBlob {
    inner: CoreEncryptedBlob,
}

#[wasm_bindgen]
impl EncryptedBlob {
    #[wasm_bindgen(constructor)]
    pub fn new(nonce: Vec<u8>, ciphertext: Vec<u8>) -> EncryptedBlob {
        EncryptedBlob {
            inner: CoreEncryptedBlob { nonce, ciphertext },
        }
    }

    #[wasm_bindgen(getter)]
    pub fn nonce(&self) -> Vec<u8> {
        self.inner.nonce.clone()
    }

    #[wasm_bindgen(getter)]
    pub fn ciphertext(&self) -> Vec<u8> {
        self.inner.ciphertext.clone()
    }
}

// ---------- ReplicaStorage (JS-implemented LocalStorage) ----------
//
// The replica's `LocalStorage` trait is synchronous, but IndexedDB is
// async. The JS side bridges the gap with an in-memory mirror that
// answers these methods immediately and flushes IDB in the
// background (see `js/core/src/storage/idb-storage.ts`). These extern
// methods are therefore plain synchronous JS calls.
//
// Marshalling conventions across the boundary:
//   - encrypted payloads cross as `(ciphertext, nonce)` byte pairs;
//   - `localSeq` crosses as a JS `number` (`f64`): it fits in 2^53 for
//     any realistic WAL, so we skip the `bigint` dance;
//   - a chain head crosses as `(end, chain)`: the op count as a JS
//     `number` and the 16-byte chain value as a byte array;
//   - `serverKnownVv` and `peerChains` cross as opaque byte arrays.
//
// `boot()` is intentionally absent: on web the host reconstructs the
// `Doc` in JS directly from IDB before constructing the replica (and
// seeds the replica with `seedBoot`), so the replica never calls
// `storage.boot()` itself. `WebStorage::boot` returns an empty
// `BootState` to satisfy the trait.
#[wasm_bindgen]
extern "C" {
    #[wasm_bindgen(typescript_type = "ReplicaStorage")]
    pub type ReplicaStorage;

    #[wasm_bindgen(method, catch, js_name = appendLocalWal)]
    fn append_local_wal(
        this: &ReplicaStorage,
        ciphertext: &[u8],
        nonce: &[u8],
        chain_end: i32,
        chain: &[u8],
    ) -> Result<f64, JsValue>;

    #[wasm_bindgen(method, catch, js_name = appendRemoteWal)]
    fn append_remote_wal(
        this: &ReplicaStorage,
        ciphertext: &[u8],
        nonce: &[u8],
    ) -> Result<f64, JsValue>;

    #[wasm_bindgen(method, catch, js_name = writeSnapshot)]
    fn write_snapshot(
        this: &ReplicaStorage,
        cutoff: f64,
        ciphertext: &[u8],
        nonce: &[u8],
    ) -> Result<(), JsValue>;

    #[wasm_bindgen(method, catch, js_name = writeSyncState)]
    fn write_sync_state(
        this: &ReplicaStorage,
        server_known_vv: &[u8],
        peer_chains: &[u8],
    ) -> Result<(), JsValue>;

    #[wasm_bindgen(method, catch, js_name = chainAt)]
    fn chain_at(this: &ReplicaStorage, end: i32) -> Result<Option<Vec<u8>>, JsValue>;

    #[wasm_bindgen(method, catch, js_name = adoptChain)]
    fn adopt_chain(this: &ReplicaStorage, end: i32, chain: &[u8]) -> Result<(), JsValue>;
}

#[wasm_bindgen(typescript_custom_section)]
const TS_REPLICA_STORAGE: &'static str = r#"
export interface ReplicaStorage {
  /** Append a batch of this device's own ops and, in the same write,
   *  store `(chainEnd, chain)` as the chain head and as a kept record. */
  appendLocalWal(ciphertext: Uint8Array, nonce: Uint8Array, chainEnd: number, chain: Uint8Array): number;
  appendRemoteWal(ciphertext: Uint8Array, nonce: Uint8Array): number;
  writeSnapshot(cutoff: number, ciphertext: Uint8Array, nonce: Uint8Array): void;
  writeSyncState(serverKnownVv: Uint8Array, peerChains: Uint8Array): void;
  /** The 16-byte chain value recorded at exactly `end` own ops. */
  chainAt(end: number): Uint8Array | undefined;
  adoptChain(end: number, chain: Uint8Array): void;
}
"#;

/// Rust `LocalStorage` over a JS-implemented `ReplicaStorage`. Every
/// call forwards synchronously to the JS in-memory mirror. The mirror
/// is not the disc: the IDB write lands later, so a local batch is not
/// durable when `append_local_wal` returns, and the host says when it
/// is through `notifyWalDurable`.
struct WebStorage {
    js: ReplicaStorage,
}

fn jsval_err(e: JsValue) -> CoreStorageError {
    CoreStorageError::Backend(
        e.as_string()
            .or_else(|| js_sys::Error::from(e).message().as_string())
            .unwrap_or_else(|| "JS exception".into()),
    )
}

/// A chain value as it crosses from JS: exactly 16 bytes.
fn chain_from_bytes(bytes: &[u8]) -> Result<CoreChain, String> {
    <[u8; 16]>::try_from(bytes)
        .map(CoreChain)
        .map_err(|_| format!("a chain value is 16 bytes, got {}", bytes.len()))
}

impl CoreLocalStorage for WebStorage {
    fn boot(&self, _doc_id: CoreDocId) -> Result<CoreBootState, CoreStorageError> {
        // Never reached: the web host rebuilds the `Doc` from IDB in JS
        // before constructing the replica, and the replica itself never
        // calls `boot()`.
        Ok(CoreBootState::default())
    }

    fn append_local_wal(
        &self,
        _doc_id: CoreDocId,
        payload: CoreEncryptedBlob,
        head: CoreChainHead,
    ) -> Result<CoreLocalSeq, CoreStorageError> {
        let seq = self
            .js
            .append_local_wal(&payload.ciphertext, &payload.nonce, head.end, &head.chain.0)
            .map_err(jsval_err)?;
        Ok(CoreLocalSeq(seq as u64))
    }

    fn append_remote_wal(
        &self,
        _doc_id: CoreDocId,
        payload: CoreEncryptedBlob,
    ) -> Result<CoreLocalSeq, CoreStorageError> {
        let seq = self
            .js
            .append_remote_wal(&payload.ciphertext, &payload.nonce)
            .map_err(jsval_err)?;
        Ok(CoreLocalSeq(seq as u64))
    }

    fn write_snapshot(
        &self,
        _doc_id: CoreDocId,
        cutoff: CoreLocalSeq,
        payload: CoreEncryptedBlob,
    ) -> Result<(), CoreStorageError> {
        self.js
            .write_snapshot(cutoff.0 as f64, &payload.ciphertext, &payload.nonce)
            .map_err(jsval_err)
    }

    fn write_sync_state(
        &self,
        _doc_id: CoreDocId,
        server_known_vv: &[u8],
        peer_chains: &[u8],
    ) -> Result<(), CoreStorageError> {
        self.js
            .write_sync_state(server_known_vv, peer_chains)
            .map_err(jsval_err)
    }

    fn chain_at(
        &self,
        _doc_id: CoreDocId,
        end: i32,
    ) -> Result<Option<CoreChain>, CoreStorageError> {
        self.js
            .chain_at(end)
            .map_err(jsval_err)?
            .map(|bytes| chain_from_bytes(&bytes).map_err(CoreStorageError::Backend))
            .transpose()
    }

    fn adopt_chain(&self, _doc_id: CoreDocId, head: CoreChainHead) -> Result<(), CoreStorageError> {
        self.js
            .adopt_chain(head.end, &head.chain.0)
            .map_err(jsval_err)
    }

    fn local_wal_durable_on_return(&self) -> bool {
        // The mirror answered; IndexedDB has not committed yet.
        false
    }
}

// ---------- connection-level handshake ----------
//
// `Hello` / `HelloAck` is per socket, not per doc. The JS host
// (`SyncBridge`) sends `helloFrame` first on every socket, feeds the
// first reply to `parseHelloResponse`, and only then calls
// `handleConnected` on each doc's replica. Later frames are routed to
// the right replica by `serverFrameDocId`.

/// The `Hello` frame to send first on a fresh socket.
#[wasm_bindgen(js_name = helloFrame)]
pub fn hello_frame(client_name: String, client_version: String) -> Vec<u8> {
    core_hello_frame(&CoreEngineOptions {
        client_name,
        client_version,
    })
}

/// Outcome of the server's first frame. `ok` is true on `HelloAck`
/// with a protocol version this client speaks; otherwise `error`
/// says why (rejected, version mismatch, malformed).
#[wasm_bindgen]
pub struct HelloOutcome {
    ok: bool,
    server_version: Option<String>,
    error: Option<String>,
}

#[wasm_bindgen]
impl HelloOutcome {
    #[wasm_bindgen(getter)]
    pub fn ok(&self) -> bool {
        self.ok
    }

    #[wasm_bindgen(getter, js_name = serverVersion)]
    pub fn server_version(&self) -> Option<String> {
        self.server_version.clone()
    }

    #[wasm_bindgen(getter)]
    pub fn error(&self) -> Option<String> {
        self.error.clone()
    }
}

/// Interpret the first frame the server sends after `Hello`.
#[wasm_bindgen(js_name = parseHelloResponse)]
pub fn parse_hello_response(bytes: &[u8]) -> HelloOutcome {
    match core_parse_hello_response(bytes) {
        Ok(ack) => HelloOutcome {
            ok: true,
            server_version: Some(ack.server_version),
            error: None,
        },
        Err(e) => HelloOutcome {
            ok: false,
            server_version: None,
            error: Some(e.to_string()),
        },
    }
}

/// The doc id (uuid string) a post-handshake server frame names, or
/// `undefined` when the frame names none (`isMembershipsChanged`) or
/// the bytes are not a `ServerFrame`.
#[wasm_bindgen(js_name = serverFrameDocId)]
pub fn server_frame_doc_id(bytes: &[u8]) -> Option<String> {
    core_server_frame_doc_id(bytes).map(|id| id.to_string())
}

/// Whether a post-handshake server frame is the account-scoped
/// `MembershipsChanged` nudge: the host re-lists `GET /api/docs` and
/// opens the docs it lacks. No replica takes this frame.
#[wasm_bindgen(js_name = isMembershipsChanged)]
pub fn is_memberships_changed(bytes: &[u8]) -> bool {
    core_is_memberships_changed(bytes)
}

// ---------- InboxMux ----------

/// The workspaces the combined Inbox shows (`spec/inbox-plan.md` "One
/// Inbox"): `filter`'s open ones in `open`'s order, or every open one
/// when it is empty or names none that is open.
#[wasm_bindgen(js_name = inboxScope)]
pub fn inbox_scope(open: Vec<String>, filter: Vec<String>) -> Vec<String> {
    monoplan_core::inbox::scope(&open, &filter)
        .into_iter()
        .cloned()
        .collect()
}

/// The combined Inbox's mux: every open doc's Inbox rows, narrowed by
/// the workspace filter and merged into one queue in Rust
/// (`monoplan_core::inbox`). Add each open doc's replica, then read the
/// queue's item ids, oldest first.
#[wasm_bindgen]
pub struct InboxMux {
    filter: Vec<String>,
    open: Vec<String>,
    rows: Vec<(String, monoplan_core::ItemView)>,
}

#[wasm_bindgen]
impl InboxMux {
    /// `filter`: the doc ids picked; empty is every workspace.
    #[wasm_bindgen(constructor)]
    pub fn new(filter: Vec<String>) -> InboxMux {
        InboxMux {
            filter,
            open: Vec::new(),
            rows: Vec::new(),
        }
    }

    /// One open doc and its Inbox rows. `keep`: ids of this doc's
    /// just-closed Inbox rows to keep in place (the linger beat).
    pub fn add(&mut self, doc_id: String, replica: &Replica, keep: Vec<String>) {
        let rows = monoplan_core::inbox::doc_rows(replica.doc(), |id| keep.iter().any(|k| k == id));
        self.rows
            .extend(rows.into_iter().map(|i| (doc_id.clone(), i)));
        self.open.push(doc_id);
    }

    /// The queue's item ids, oldest first, over the filter's scope.
    /// Consumes the mux (its JS handle is freed).
    pub fn ids(self) -> Vec<String> {
        let InboxMux { filter, open, rows } = self;
        let shown: Vec<String> = monoplan_core::inbox::scope(&open, &filter)
            .into_iter()
            .cloned()
            .collect();
        let mut rows: Vec<_> = rows
            .into_iter()
            .filter(|(k, _)| shown.contains(k))
            .collect();
        monoplan_core::inbox::merge(&mut rows);
        rows.into_iter().map(|(_, i)| i.id).collect()
    }
}

// ---------- Replica ----------

#[wasm_bindgen]
pub struct Replica {
    inner: CoreReplica,
}

impl Replica {
    fn doc(&self) -> &CoreDoc {
        self.inner.doc()
    }
}

#[wasm_bindgen]
impl Replica {
    /// Build a new replica. Consumes `doc` and `dek`: the JS handles
    /// must not be reused after this call. `doc_id` is the server-
    /// assigned UUID for this doc (one of the session's memberships).
    /// A host with persisted state follows up with `seedBoot` before
    /// going online. Client identity is a connection concern: see
    /// `helloFrame`.
    #[wasm_bindgen(constructor)]
    pub fn new(
        doc: Doc,
        doc_id: String,
        dek: Dek,
        storage: ReplicaStorage,
    ) -> Result<Replica, JsError> {
        let parsed = parse_doc_id(&doc_id)?;
        // The host always passes a JS `ReplicaStorage` (the `IdbStorage`
        // mirror): capture, remote-apply, the vectors and the chain all
        // flow through it.
        let dyn_storage: Box<dyn CoreLocalStorage> = Box::new(WebStorage { js: storage });
        Ok(Replica {
            inner: CoreReplica::new(doc.inner, parsed, dek.inner, dyn_storage),
        })
    }

    /// Save any locally-committed mutations as one WAL row and advance
    /// the chain over it (and the capture cursor). Returns the assigned
    /// `localSeq`, or `undefined` when nothing was pending. The row is
    /// in the storage mirror, not yet on disc: those ops are pushed
    /// only after `notifyWalDurable` covers the returned `localSeq`.
    #[wasm_bindgen(js_name = captureLocalOps)]
    pub fn capture_local_ops(&mut self) -> Result<Option<f64>, JsError> {
        Ok(self
            .inner
            .capture_local_ops()
            .map_err(js_err)?
            .map(|s| s.0 as f64))
    }

    /// Host signal: every local batch up to and including `local_seq`
    /// (as returned by `captureLocalOps`, or minted by the storage for
    /// a capture the replica made on its own) is on disc: the IDB
    /// transaction holding it, and every one queued before it, has
    /// committed. Those ops may be pushed from here on, and are if the
    /// replica is idle. Caller must `popOutbox()` afterwards.
    #[wasm_bindgen(js_name = notifyWalDurable)]
    pub fn notify_wal_durable(&mut self, local_seq: f64) {
        self.inner
            .notify_wal_durable(CoreLocalSeq(local_seq as u64));
    }

    /// Fold the WAL into a fresh full-history snapshot when it has at
    /// least `max_rows` rows or more than `max_bytes` payload bytes.
    /// Runs regardless of sync state — unsent local ops survive
    /// folding (the push derives them from `server_known_vv`).
    /// Snapshot export is O(doc) — pass a real row threshold on hot
    /// pulses (per-ack) and `1` from idle hooks. Returns whether a
    /// snapshot was written.
    #[wasm_bindgen(js_name = snapshotIfWalExceeds)]
    pub fn snapshot_if_wal_exceeds(
        &mut self,
        max_rows: u32,
        max_bytes: f64,
    ) -> Result<bool, JsError> {
        self.inner
            .snapshot_if_wal_exceeds(u64::from(max_rows), max_bytes as u64)
            .map_err(js_err)
    }

    /// Unconditionally fold any non-empty WAL into a snapshot — the
    /// exit/hide hook. `false` when the WAL was already empty.
    #[wasm_bindgen(js_name = forceSnapshot)]
    pub fn force_snapshot(&mut self) -> Result<bool, JsError> {
        self.inner.force_snapshot().map_err(js_err)
    }

    /// Seed everything the storage held at boot, in one call, right
    /// after construction and before going online: the `localSeq`
    /// counter, the WAL statistics (surviving rows / payload bytes past
    /// the last snapshot), the two persisted vectors (opaque bytes as
    /// the storage returned them; empty = never synced) and the chain
    /// head (`chain_end` own ops, `chain` its 16-byte value; an empty
    /// `chain` with `chain_end` 0 is a peer that has written nothing).
    /// What the store held at boot is on disc, so the durable chain
    /// starts at this head.
    #[wasm_bindgen(js_name = seedBoot)]
    #[allow(clippy::too_many_arguments)]
    pub fn seed_boot(
        &mut self,
        last_local_seq: f64,
        wal_rows: f64,
        wal_bytes: f64,
        server_known_vv: &[u8],
        peer_chains: &[u8],
        chain_end: i32,
        chain: &[u8],
    ) -> Result<(), JsError> {
        let chain_head = if chain.is_empty() && chain_end == 0 {
            CoreChainHead::default()
        } else {
            CoreChainHead {
                end: chain_end,
                chain: chain_from_bytes(chain).map_err(js_err)?,
            }
        };
        self.inner.seed_boot(&CoreBootMeta {
            last_local_seq: CoreLocalSeq(last_local_seq as u64),
            server_known_vv: server_known_vv.to_vec(),
            peer_chains: peer_chains.to_vec(),
            chain_head,
            wal_rows: wal_rows as u64,
            wal_bytes: wal_bytes as u64,
        });
        Ok(())
    }

    /// The doc this replica syncs (uuid string) — the routing key the
    /// host matches `serverFrameDocId` against.
    #[wasm_bindgen(js_name = docId)]
    pub fn doc_id(&self) -> String {
        self.inner.doc_id().0.to_string()
    }

    // -- transport callbacks --

    /// Caller's WebSocket is open and its `Hello` handshake succeeded.
    /// Replica queues `OpenDoc` for its doc.
    #[wasm_bindgen(js_name = handleConnected)]
    pub fn handle_connected(&mut self) {
        self.inner.handle_connected();
    }

    /// Caller's WebSocket dropped. Replica returns to `Disconnected` and
    /// clears the outbox; reconnect re-derives any pending frames.
    #[wasm_bindgen(js_name = handleDisconnected)]
    pub fn handle_disconnected(&mut self) {
        self.inner.handle_disconnected();
    }

    /// Caller-driven tick: escalates the `OpenDoc` watchdog (no-op
    /// outside Opening). Hosts call this periodically (e.g., every ~1s
    /// via `setInterval`).
    #[wasm_bindgen(js_name = handleTimeout)]
    pub fn handle_timeout(&mut self) {
        self.inner.handle_timeout();
    }

    /// Hand one binary WebSocket frame to the replica.
    #[wasm_bindgen(js_name = handleServerBytes)]
    pub fn handle_server_bytes(&mut self, bytes: &[u8]) {
        self.inner.handle_server_bytes(bytes);
    }

    // -- caller drives --

    /// Signal that the user just committed local mutations. Triggers
    /// a push when idle; queues the intent otherwise.
    pub fn flush(&mut self) {
        self.inner.flush();
    }

    /// Drain the next frame to ship to the server. Returns `undefined`
    /// when the outbox is empty.
    #[wasm_bindgen(js_name = popOutbox)]
    pub fn pop_outbox(&mut self) -> Option<Vec<u8>> {
        self.inner.pop_outbox()
    }

    /// Drain the next replica event. Returns `undefined` when the queue
    /// is empty.
    #[wasm_bindgen(js_name = popEvent)]
    pub fn pop_event(&mut self) -> Option<ReplicaEvent> {
        self.inner.pop_event().map(ReplicaEvent::from)
    }

    /// Drain the next domain-level change event. Pair with `popEvent`
    /// — that one carries protocol/connection events; this one carries
    /// item / list lifecycle deltas the UI store mirrors.
    #[wasm_bindgen(js_name = popAppEvent)]
    pub fn pop_app_event(&self) -> Option<AppEventJs> {
        self.doc().pop_event().map(AppEventJs::from)
    }

    /// Synthetic event burst describing current doc state — `ListAdded`
    /// for every list, then `ItemAdded` for every item. Consumers feed
    /// this through the same dispatcher used for live deltas, so a
    /// fresh attach is "current state, then live changes" without a
    /// separate "load initial" path.
    #[wasm_bindgen(js_name = snapshotEvents)]
    pub fn snapshot_events(&self) -> Vec<AppEventJs> {
        self.doc()
            .snapshot_events()
            .into_iter()
            .map(AppEventJs::from)
            .collect()
    }

    /// Compact one-shot workspace materialization for initial attach and
    /// `fullResync`. One JSON string crosses the wasm boundary instead of
    /// thousands of heap-allocated `AppEventJs` wrappers and cloned getters.
    #[wasm_bindgen(js_name = workspaceSnapshotJson)]
    pub fn workspace_snapshot_json(&self) -> String {
        workspace_snapshot_json(self.doc())
    }

    // -- introspection --

    #[wasm_bindgen(js_name = isOnline)]
    pub fn is_online(&self) -> bool {
        self.inner.is_online()
    }

    #[wasm_bindgen(js_name = isIdle)]
    pub fn is_idle(&self) -> bool {
        self.inner.is_idle()
    }

    /// The fork check failed on this connection: this device's copy
    /// of the doc can no longer sync (see the `forked` event). False
    /// again once the socket drops; the next pull finds the same thing.
    #[wasm_bindgen(js_name = isForked)]
    pub fn is_forked(&self) -> bool {
        self.inner.is_forked()
    }

    /// Nothing more will happen on this socket without new input: the
    /// replica is idle, or it has forked and stopped.
    #[wasm_bindgen(js_name = isSettled)]
    pub fn is_settled(&self) -> bool {
        self.inner.is_settled()
    }

    /// What this device believes the server holds, as a JSON object of
    /// `"<peer id, 16 hex digits>": op count`. For diagnostics.
    #[wasm_bindgen(js_name = serverKnownVvJson)]
    pub fn server_known_vv_json(&self) -> String {
        let map: serde_json::Map<String, serde_json::Value> = self
            .inner
            .server_known_vv()
            .iter()
            .map(|(&peer, &count)| (format!("{peer:016x}"), count.into()))
            .collect();
        serde_json::Value::Object(map).to_string()
    }

    /// The doc's history epoch from the last `DocOpened`, or
    /// `undefined` before the first successful handshake.
    #[wasm_bindgen(js_name = serverEpoch)]
    pub fn server_epoch(&self) -> Option<u64> {
        self.inner.server_epoch()
    }

    // -- doc passthrough --
    //
    // Replica owns the `Doc`, but JS still needs to read it (render UI)
    // and mutate it (user actions). Loro mutations take `&self` thanks
    // to interior mutability, so the wrapper can share the replica's
    // borrow without `&mut self` ceremony.

    /// Snapshot envelope to persist (loro snapshot + last-pushed VV).
    pub fn save(&self) -> Result<Vec<u8>, JsError> {
        self.doc().save().map_err(js_err)
    }

    /// 32-byte logical-state hash. Stable across replicas.
    pub fn fingerprint(&self) -> Vec<u8> {
        self.doc().fingerprint().to_vec()
    }

    #[wasm_bindgen(js_name = hasUncapturedOps)]
    pub fn has_uncaptured_ops(&self) -> bool {
        self.doc().has_uncaptured_ops()
    }

    /// True when the doc holds operations the server is not known to
    /// hold (commits beyond `server_known_vv`, or a push still awaiting
    /// its ack): the UI's "pending changes" indicator. Stays true on a
    /// forked replica, which pushes nothing.
    #[wasm_bindgen(js_name = hasUnsyncedOps)]
    pub fn has_unsynced_ops(&self) -> bool {
        self.inner.has_unsynced_ops()
    }

    // -- oplog passthrough --
    //
    // After each local mutation the browser host captures the oplog
    // VV, asks for the delta since the previous capture, and pushes
    // that into the IndexedDB oplog. Replay (`importOplogUpdates`) runs
    // on the bare `Doc` before the replica is constructed, so it lives
    // on `Doc` only.

    #[wasm_bindgen(js_name = oplogVvBytes)]
    pub fn oplog_vv_bytes(&self) -> Vec<u8> {
        self.doc().oplog_vv_bytes()
    }

    #[wasm_bindgen(js_name = exportUpdatesAfter)]
    pub fn export_updates_after(&self, from_vv: &[u8]) -> Result<Vec<u8>, JsError> {
        self.doc()
            .export_updates_after_bytes(from_vv)
            .map_err(js_err)
    }

    /// Plaintext full-state Loro snapshot — a lossless, round-trippable
    /// backup. Currently unexposed in the UI (there's no matching import
    /// path yet); kept for the eventual lossless restore. Side-effect-free;
    /// doesn't touch `last_persisted_vv` or the oplog frontier.
    #[wasm_bindgen(js_name = exportSnapshot)]
    pub fn export_snapshot(&self) -> Result<Vec<u8>, JsError> {
        self.doc().export_snapshot_bytes().map_err(js_err)
    }

    /// Pretty-printed JSON dump — powers the "Export JSON" menu item.
    #[wasm_bindgen(js_name = exportJson)]
    pub fn export_json(&self) -> String {
        self.doc().export_json_string()
    }

    /// Additive JSON import — counterpart of `exportJson` on the replica
    /// surface. Returns a JSON string of `{ listsAdded, itemsAdded,
    /// itemsSkipped, focusAdded }`. Doesn't push or flush — caller's normal
    /// post-mutation flow (oplog append, sync push) handles the new ops
    /// like any other local commit.
    #[wasm_bindgen(js_name = importJson)]
    pub fn import_json(&self, json: &str) -> Result<String, JsError> {
        let summary = self.doc().import_json_str(json).map_err(js_err)?;
        Ok(summary_to_json(&summary))
    }

    // -- mutations: items --

    /// Seed a brand-new doc's Inbox with the shared onboarding item
    /// (`Doc::seed_welcome`). Creating client only; returns the item id.
    #[wasm_bindgen(js_name = seedWelcome)]
    pub fn seed_welcome(&self) -> Result<String, JsError> {
        self.doc().seed_welcome().map_err(js_err)
    }

    #[wasm_bindgen(js_name = addItem)]
    pub fn add_item(&self, list_id: &str, text: &str) -> Result<String, JsError> {
        self.doc().add_item(list_id, text).map_err(js_err)
    }

    #[wasm_bindgen(js_name = addItemAt)]
    pub fn add_item_at(
        &self,
        list_id: &str,
        text: &str,
        target_index: usize,
    ) -> Result<String, JsError> {
        self.doc()
            .add_item_at(list_id, text, target_index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = addItemsAt)]
    pub fn add_items_at(
        &self,
        list_id: &str,
        texts: Vec<String>,
        target_index: usize,
    ) -> Result<Vec<String>, JsError> {
        let refs: Vec<&str> = texts.iter().map(|s| s.as_str()).collect();
        self.doc()
            .add_items_at(list_id, &refs, target_index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = editItemText)]
    pub fn edit_item_text(&self, item_id: &str, text: &str) -> Result<(), JsError> {
        self.doc().edit_item_text(item_id, text).map_err(js_err)
    }

    /// Start streaming an item's notes as `itemNotesDelta` events; returns
    /// the current plain text for the editor to load. See
    /// `Doc::subscribe_notes`.
    #[wasm_bindgen(js_name = subscribeNotes)]
    pub fn subscribe_notes(&self, item_id: &str) -> Result<String, JsError> {
        self.doc().subscribe_notes(item_id).map_err(js_err)
    }

    #[wasm_bindgen(js_name = unsubscribeNotes)]
    pub fn unsubscribe_notes(&self, item_id: &str) {
        self.doc().unsubscribe_notes(item_id);
    }

    /// Apply an editor delta to an item's notes. `delta_json` is a JSON
    /// array of `{retain}` / `{insert}` / `{delete}` steps in UTF-16
    /// units. One commit with origin `notes:<id>` (excluded from
    /// workspace undo); rejected whole if it does not fit the text.
    /// Does not capture or push: the host coalesces a typing burst into
    /// one flush (`spec/notes-plan.md` "Commit policy").
    #[wasm_bindgen(js_name = applyNotesDelta)]
    pub fn apply_notes_delta(&self, item_id: &str, delta_json: &str) -> Result<(), JsError> {
        let delta = parse_notes_delta(delta_json)?;
        self.doc()
            .apply_notes_delta(item_id, &delta)
            .map_err(js_err)
    }

    /// Assign an item to one member by account id (`Some`) or unassign
    /// it (`None`). The id is not checked against the member list.
    #[wasm_bindgen(js_name = setItemAssignee)]
    pub fn set_item_assignee(
        &self,
        item_id: &str,
        assignee: Option<String>,
    ) -> Result<(), JsError> {
        self.doc()
            .set_item_assignee(item_id, assignee.as_deref())
            .map_err(js_err)
    }

    /// Add a subtask to an item (`spec/subtasks.md`) at `index` of its
    /// subtasks (omitted or past the end appends), ticked if `done`.
    /// Returns its id.
    #[wasm_bindgen(js_name = addSubtask)]
    pub fn add_subtask(
        &self,
        item_id: &str,
        text: &str,
        index: Option<usize>,
        done: Option<bool>,
    ) -> Result<String, JsError> {
        self.doc()
            .add_subtask(item_id, text, index, done.unwrap_or(false))
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = setSubtaskText)]
    pub fn set_subtask_text(
        &self,
        item_id: &str,
        subtask_id: &str,
        text: &str,
    ) -> Result<(), JsError> {
        self.doc()
            .set_subtask_text(item_id, subtask_id, text)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = setSubtaskDone)]
    pub fn set_subtask_done(
        &self,
        item_id: &str,
        subtask_id: &str,
        done: bool,
    ) -> Result<(), JsError> {
        self.doc()
            .set_subtask_done(item_id, subtask_id, done)
            .map_err(js_err)
    }

    /// Move a subtask so it ends at `index` of the item's subtasks.
    #[wasm_bindgen(js_name = moveSubtask)]
    pub fn move_subtask(
        &self,
        item_id: &str,
        subtask_id: &str,
        index: usize,
    ) -> Result<(), JsError> {
        self.doc()
            .move_subtask(item_id, subtask_id, index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = removeSubtask)]
    pub fn remove_subtask(&self, item_id: &str, subtask_id: &str) -> Result<(), JsError> {
        self.doc()
            .remove_subtask(item_id, subtask_id)
            .map_err(js_err)
    }

    // -- attachments (`spec/attachments.md`) --

    /// See [`Doc::attach_file`]: record a blob the host has already
    /// uploaded. `size` is the plaintext length, `key` the 32 bytes the
    /// blob was sealed under.
    #[wasm_bindgen(js_name = attachFile)]
    pub fn attach_file(
        &self,
        item_id: &str,
        file_id: &str,
        name: &str,
        mime: &str,
        size: f64,
        key: &[u8],
    ) -> Result<(), JsError> {
        if !(size.is_finite() && size >= 0.0 && size.fract() == 0.0) {
            return Err(JsError::new("file size must be a whole number of bytes"));
        }
        self.doc()
            .attach_file(item_id, file_id, name, mime, size as u64, key)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = renameFile)]
    pub fn rename_file(&self, file_id: &str, name: &str) -> Result<(), JsError> {
        self.doc().rename_file(file_id, name).map_err(js_err)
    }

    /// See [`Doc::remove_file`]: marks the entry for purge, to be
    /// destroyed. Not an undo step.
    #[wasm_bindgen(js_name = removeFile)]
    pub fn remove_file(&self, file_id: &str) -> Result<(), JsError> {
        self.doc().remove_file(file_id).map_err(js_err)
    }

    /// The key a live attachment's blob is sealed under, or `undefined`.
    #[wasm_bindgen(js_name = fileKey)]
    pub fn file_key(&self, file_id: &str) -> Option<Vec<u8>> {
        self.doc().file_key(file_id).map(|k| k.to_vec())
    }

    /// See [`Doc::files_to_purge`].
    #[wasm_bindgen(js_name = filesToPurge)]
    pub fn files_to_purge(&self) -> Vec<String> {
        self.doc().files_to_purge()
    }

    /// See [`Doc::files_to_destroy`].
    #[wasm_bindgen(js_name = filesToDestroy)]
    pub fn files_to_destroy(&self) -> Vec<String> {
        self.doc().files_to_destroy()
    }

    /// See [`Doc::forget_files`]. Returns how many entries went.
    #[wasm_bindgen(js_name = forgetFiles)]
    pub fn forget_files(&self, file_ids: Vec<String>) -> Result<usize, JsError> {
        let refs: Vec<&str> = file_ids.iter().map(|s| s.as_str()).collect();
        self.doc().forget_files(&refs).map_err(js_err)
    }

    /// See [`Doc::mark_ownerless_files`]. `created_before` is unix
    /// millis.
    #[wasm_bindgen(js_name = markOwnerlessFiles)]
    pub fn mark_ownerless_files(&self, created_before: f64) -> Result<usize, JsError> {
        self.doc()
            .mark_ownerless_files(created_before as i64)
            .map_err(js_err)
    }

    /// See [`Doc::stored_file_ids`].
    #[wasm_bindgen(js_name = storedFileIds)]
    pub fn stored_file_ids(&self) -> Vec<String> {
        self.doc().stored_file_ids()
    }

    /// Set (`Some`) or clear (`None`) an item's planned date. The value
    /// must be `YYYY-MM-DD` (all-day) or `YYYY-MM-DDTHH:MM` (timed) or
    /// the call rejects.
    #[wasm_bindgen(js_name = setItemWhen)]
    pub fn set_item_when(&self, item_id: &str, when: Option<String>) -> Result<(), JsError> {
        self.doc()
            .set_item_when(item_id, when.as_deref())
            .map_err(js_err)
    }

    /// Fix an item's timed `when` to an IANA zone (`Some`: the stored
    /// clock digits stay and now read in that zone) or make it floating
    /// again (`None`: at the time this device shows). Rejects without a
    /// timed `when`, or on a zone the bundled tzdb does not know.
    #[wasm_bindgen(js_name = setItemWhenZone)]
    pub fn set_item_when_zone(&self, item_id: &str, zone: Option<String>) -> Result<(), JsError> {
        self.doc()
            .set_item_when_zone(item_id, zone.as_deref())
            .map_err(js_err)
    }

    /// Set (`Some`) or clear (`None`) an item's pending date suggestion;
    /// the value has the shape `setItemWhen` takes. Clearing is how a
    /// declined suggestion is recorded.
    #[wasm_bindgen(js_name = setItemWhenSuggested)]
    pub fn set_item_when_suggested(
        &self,
        item_id: &str,
        when: Option<String>,
    ) -> Result<(), JsError> {
        self.doc()
            .set_item_when_suggested(item_id, when.as_deref())
            .map_err(js_err)
    }

    /// Mark an item as an event (`true`, needs a `when`) or as a task
    /// again (`false`). An event's past date goes by; a task's is overdue.
    #[wasm_bindgen(js_name = setItemEvent)]
    pub fn set_item_event(&self, item_id: &str, event: bool) -> Result<(), JsError> {
        self.doc().set_item_event(item_id, event).map_err(js_err)
    }

    /// Accept an item's pending date suggestion: it becomes the `when`
    /// and is cleared, in one commit. False when none was pending.
    #[wasm_bindgen(js_name = acceptItemWhenSuggestion)]
    pub fn accept_item_when_suggestion(&self, item_id: &str) -> Result<bool, JsError> {
        self.doc()
            .accept_item_when_suggestion(item_id)
            .map_err(js_err)
    }

    /// Set (`Some`, whole minutes in `1..=525600`) or clear (`None`) an
    /// item's duration. Only meaningful beside a timed `when`.
    #[wasm_bindgen(js_name = setItemDuration)]
    pub fn set_item_duration(&self, item_id: &str, duration: Option<u32>) -> Result<(), JsError> {
        self.doc()
            .set_item_duration(item_id, duration)
            .map_err(js_err)
    }

    /// Set (`Some`, JSON text of `{label, lat?, lon?, address?, ref?}`) or
    /// clear (`None`) an item's place. Validation is the core's.
    #[wasm_bindgen(js_name = setItemPlace)]
    pub fn set_item_place(&self, item_id: &str, place_json: Option<String>) -> Result<(), JsError> {
        let place = parse_place_json(place_json.as_deref())?;
        self.doc()
            .set_item_place(item_id, place.as_ref())
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = moveItem)]
    pub fn move_item(
        &self,
        item_id: &str,
        target_list_id: &str,
        target_index: usize,
    ) -> Result<(), JsError> {
        self.doc()
            .move_item(item_id, target_list_id, target_index)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemDone)]
    pub fn set_item_done(&self, item_id: &str, done: bool) -> Result<(), JsError> {
        self.doc().set_item_done(item_id, done).map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemsDone)]
    pub fn set_items_done(&self, item_ids: Vec<String>, done: bool) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc().set_items_done(&refs, done).map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemBinned)]
    pub fn set_item_binned(&self, item_id: &str, binned: bool) -> Result<(), JsError> {
        self.doc().set_item_binned(item_id, binned).map_err(js_err)
    }

    #[wasm_bindgen(js_name = setItemsBinned)]
    pub fn set_items_binned(&self, item_ids: Vec<String>, binned: bool) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc().set_items_binned(&refs, binned).map_err(js_err)
    }

    #[wasm_bindgen(js_name = deleteBinned)]
    pub fn delete_binned(&self, item_id: &str) -> Result<(), JsError> {
        self.doc().delete_binned(item_id).map_err(js_err)
    }

    #[wasm_bindgen(js_name = deleteBinnedItems)]
    pub fn delete_binned_items(&self, item_ids: Vec<String>) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc().delete_binned_items(&refs).map_err(js_err)
    }

    #[wasm_bindgen(js_name = emptyBin)]
    pub fn empty_bin(&self) -> Result<usize, JsError> {
        self.doc().empty_bin().map_err(js_err)
    }

    /// Explicit stale/duplicate/missing order-entry repair. Returns the
    /// number of repairs (0 = doc was clean, nothing committed).
    pub fn reconcile(&self) -> Result<usize, JsError> {
        self.doc().reconcile().map_err(js_err)
    }

    // -- mutations: lists --

    #[wasm_bindgen(js_name = addList)]
    pub fn add_list(&self, name: &str) -> Result<String, JsError> {
        self.doc().add_list(name).map_err(js_err)
    }

    #[wasm_bindgen(js_name = renameList)]
    pub fn rename_list(&self, list_id: &str, name: &str) -> Result<(), JsError> {
        self.doc().rename_list(list_id, name).map_err(js_err)
    }

    /// Set (`icon` = emoji grapheme) or clear (`icon` = "") a list's
    /// display icon. See `monoplan_core::Doc::set_list_icon`.
    #[wasm_bindgen(js_name = setListIcon)]
    pub fn set_list_icon(&self, list_id: &str, icon: &str) -> Result<(), JsError> {
        self.doc().set_list_icon(list_id, icon).map_err(js_err)
    }

    /// Save (`view` = `"list"` / `"board"` / `"board:<lanes>"`) or clear
    /// (`view` = "") a list's default view. Accepts the reserved `inbox`
    /// too. See `monoplan_core::Doc::set_default_view`.
    #[wasm_bindgen(js_name = setDefaultView)]
    pub fn set_default_view(&self, list_id: &str, view: &str) -> Result<(), JsError> {
        self.doc()
            .set_default_view(list_id, parse_default_view_arg(view)?)
            .map_err(js_err)
    }

    #[wasm_bindgen(js_name = moveList)]
    pub fn move_list(&self, list_id: &str, target_index: usize) -> Result<(), JsError> {
        self.doc().move_list(list_id, target_index).map_err(js_err)
    }

    /// Place a list in the sidebar tree: under `parent` (`undefined`:
    /// top level), directly above the sibling `before` in that group
    /// (`undefined`: the group's end). One commit, one undo step. See
    /// `monoplan_core::Doc::place_list` (`spec/nested-lists-plan.md`).
    #[wasm_bindgen(js_name = placeList)]
    pub fn place_list(
        &self,
        list_id: &str,
        parent: Option<String>,
        before: Option<String>,
    ) -> Result<(), JsError> {
        self.doc()
            .place_list(list_id, parent.as_deref(), before.as_deref())
            .map_err(js_err)
    }

    /// Archive (`true`) or unarchive (`false`) a user-created list.
    /// Metadata-only; refuses for `inbox`. See
    /// `monoplan_core::Doc::set_list_archived`.
    #[wasm_bindgen(js_name = setListArchived)]
    pub fn set_list_archived(&self, list_id: &str, archived: bool) -> Result<(), JsError> {
        self.doc()
            .set_list_archived(list_id, archived)
            .map_err(js_err)
    }

    /// Delete a user list (`spec/inbox-plan.md`): its row goes and every
    /// item it held is left with no list (Inbox); with `to_bin`, what
    /// every client passes, its open items are binned too. One commit,
    /// one undo step.
    #[wasm_bindgen(js_name = deleteList)]
    pub fn delete_list(&self, list_id: &str, to_bin: bool) -> Result<(), JsError> {
        let mode = if to_bin {
            monoplan_core::DeleteListMode::ToBin
        } else {
            monoplan_core::DeleteListMode::ToInbox
        };
        self.doc().delete_list(list_id, mode).map_err(js_err)
    }

    /// See [`Doc::set_doc_name`].
    #[wasm_bindgen(js_name = setDocName)]
    pub fn set_doc_name(&self, name: &str) -> Result<(), JsError> {
        self.doc().set_doc_name(Some(name)).map_err(js_err)
    }

    /// See [`Doc::set_calendar_doc_hidden`].
    #[wasm_bindgen(js_name = setCalendarDocHidden)]
    pub fn set_calendar_doc_hidden(&self, doc_id: &str, hidden: bool) -> Result<(), JsError> {
        self.doc()
            .set_calendar_doc_hidden(doc_id, hidden)
            .map_err(js_err)
    }

    // ---------- lifecycle (spec/board.md, spec/data-model.md) ----------

    /// Move one item to `lifecycle` in a single commit (the board's
    /// lane-drop primitive).
    #[wasm_bindgen(js_name = setItemLifecycle)]
    pub fn set_item_lifecycle(
        &self,
        item_id: &str,
        lifecycle: ItemLifecycle,
    ) -> Result<(), JsError> {
        self.doc()
            .set_item_lifecycle(item_id, lifecycle.into())
            .map_err(js_err)
    }

    /// Bulk [`Self::set_item_lifecycle`] — move many items to the same
    /// target lifecycle in one commit.
    #[wasm_bindgen(js_name = setItemsLifecycle)]
    pub fn set_items_lifecycle(
        &self,
        item_ids: Vec<String>,
        lifecycle: ItemLifecycle,
    ) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc()
            .set_items_lifecycle(&refs, lifecycle.into())
            .map_err(js_err)
    }

    /// Append a new item directly in an open workflow state (board
    /// open-lane capture). `state` must be one of the four open states.
    #[wasm_bindgen(js_name = addItemInState)]
    pub fn add_item_in_state(
        &self,
        list_id: &str,
        text: &str,
        state: ItemLifecycle,
    ) -> Result<String, JsError> {
        self.doc()
            .add_item_in_state(list_id, text, open_state_arg(state)?)
            .map_err(js_err)
    }

    /// Insert a new item in an open workflow state at `target_index` in
    /// the list's Open projection (same index space as `addItemAt`), one
    /// commit.
    #[wasm_bindgen(js_name = addItemInStateAt)]
    pub fn add_item_in_state_at(
        &self,
        list_id: &str,
        text: &str,
        state: ItemLifecycle,
        target_index: usize,
    ) -> Result<String, JsError> {
        self.doc()
            .add_item_in_state_at(list_id, text, open_state_arg(state)?, target_index)
            .map_err(js_err)
    }

    // ---------- focus (spec/focus.md) ----------

    /// Add a FocusRef to `item_id` at visible position `index`
    /// (`usize::MAX` / a large number appends), one commit. No-op if the
    /// item is already focused or is not Open; errors if unknown. Folds a
    /// dead-ref sweep into the same commit.
    #[wasm_bindgen(js_name = addToFocus)]
    pub fn add_to_focus(&self, item_id: &str, index: usize) -> Result<(), JsError> {
        self.doc().add_to_focus(item_id, index).map_err(js_err)
    }

    /// Batch add: append a FocusRef for each of `item_ids` (in order) to
    /// the Focus lens in one commit. Unknown / not-Open / already-focused
    /// ids are skipped. Backs multi-select "add to focus".
    #[wasm_bindgen(js_name = addToFocusMany)]
    pub fn add_to_focus_many(&self, item_ids: Vec<String>) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc().add_to_focus_many(&refs).map_err(js_err)
    }

    /// See `Doc::set_place_alert` (`spec/place-alerts.md`): ask for or
    /// stop an alert near an item's place. Home's replica only.
    #[wasm_bindgen(js_name = setPlaceAlert)]
    pub fn set_place_alert(&self, item_id: &str, on: bool) -> Result<(), JsError> {
        self.doc().set_place_alert(item_id, on).map_err(js_err)
    }

    /// The ids of the items the account asked to be alerted at, in no
    /// order.
    #[wasm_bindgen(js_name = placeAlertIds)]
    pub fn place_alert_ids(&self) -> Vec<String> {
        self.doc().place_alert_ids()
    }

    /// Remove `item_id`'s FocusRef(s) from the Focus lens, one commit.
    /// The item itself is untouched.
    #[wasm_bindgen(js_name = removeFromFocus)]
    pub fn remove_from_focus(&self, item_id: &str) -> Result<(), JsError> {
        self.doc().remove_from_focus(item_id).map_err(js_err)
    }

    /// Batch remove: drop each id's FocusRef(s) from the Focus lens in one
    /// commit. The items are untouched.
    #[wasm_bindgen(js_name = removeFromFocusMany)]
    pub fn remove_from_focus_many(&self, item_ids: Vec<String>) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc().remove_from_focus_many(&refs).map_err(js_err)
    }

    /// Reorder `item_id`'s FocusRef to visible position `index` within the
    /// Focus lens, one commit.
    #[wasm_bindgen(js_name = moveInFocus)]
    pub fn move_in_focus(&self, item_id: &str, index: usize) -> Result<(), JsError> {
        self.doc().move_in_focus(item_id, index).map_err(js_err)
    }

    /// Visible **local** Focus item ids in curated order (Open, deduped).
    /// Foreign entries are skipped; `focusEntriesJson` has the full lens.
    #[wasm_bindgen(js_name = focusRefIds)]
    pub fn focus_ref_ids(&self) -> Vec<String> {
        self.doc().focus_refs()
    }

    /// See [`Doc::focus_entries_json`]: every live Focus entry in curated
    /// order as `{docId: string | null, itemId}` rows.
    #[wasm_bindgen(js_name = focusEntriesJson)]
    pub fn focus_entries_json(&self) -> String {
        let rows: Vec<serde_json::Value> = self
            .doc()
            .focus_entries()
            .into_iter()
            .map(|r| serde_json::json!({ "docId": r.doc_id, "itemId": r.item_id }))
            .collect();
        serde_json::to_string(&rows).unwrap_or_else(|_| "[]".to_string())
    }

    /// See [`Doc::add_foreign_to_focus`].
    #[wasm_bindgen(js_name = addForeignToFocus)]
    pub fn add_foreign_to_focus(
        &self,
        doc_id: &str,
        item_id: &str,
        index: usize,
    ) -> Result<(), JsError> {
        self.doc()
            .add_foreign_to_focus(doc_id, item_id, index)
            .map_err(js_err)
    }

    // -- cross-doc move (`spec/sharing-plan.md` "Cross-doc move") --

    /// See [`Doc::export_items`]: the items' export form as a JSON
    /// array, the payload another replica's `adoptItems` takes.
    #[wasm_bindgen(js_name = exportItemsJson)]
    pub fn export_items_json(&self, item_ids: Vec<String>) -> Result<String, JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        let items = self.doc().export_items(&refs).map_err(js_err)?;
        serde_json::to_string(&items).map_err(|e| JsError::new(&e.to_string()))
    }

    /// See [`Doc::adopt_items`].
    #[wasm_bindgen(js_name = adoptItems)]
    pub fn adopt_items(
        &self,
        items_json: &str,
        list_id: &str,
        target_index: usize,
    ) -> Result<(), JsError> {
        let items: Vec<monoplan_core::ExportItem> =
            serde_json::from_str(items_json).map_err(|e| JsError::new(&e.to_string()))?;
        self.doc()
            .adopt_items(&items, list_id, target_index)
            .map_err(js_err)
    }

    /// See [`Doc::release_items`].
    #[wasm_bindgen(js_name = releaseItems)]
    pub fn release_items(&self, item_ids: Vec<String>) -> Result<(), JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc().release_items(&refs).map_err(js_err)
    }

    /// See [`Doc::retarget_focus`]. `doc_id` absent ≡ this doc.
    #[wasm_bindgen(js_name = retargetFocus)]
    pub fn retarget_focus(
        &self,
        item_ids: Vec<String>,
        doc_id: Option<String>,
    ) -> Result<usize, JsError> {
        let refs: Vec<&str> = item_ids.iter().map(|s| s.as_str()).collect();
        self.doc()
            .retarget_focus(&refs, doc_id.as_deref())
            .map_err(js_err)
    }

    /// See [`Doc::forget_undo`].
    #[wasm_bindgen(js_name = forgetUndo)]
    pub fn forget_undo(&self) {
        self.doc().forget_undo();
    }

    /// Ranked search over items and lists (`spec/search.md`) as a JSON
    /// array of `{id, kind, title, body?, listId?, lifecycle?, score}`.
    #[wasm_bindgen(js_name = searchJson)]
    pub fn search_json(&self, query: &str, limit: usize) -> String {
        search_to_json(&self.doc().search(query, limit))
    }

    /// This doc's raw place uses (`spec/place-plan.md` "Reuse") as a
    /// JSON array of `{place, count, lastUsed}`: one input to the
    /// module-level `placeSuggestionsJson`, which merges every open
    /// doc's into the account's known places.
    #[wasm_bindgen(js_name = placeUsesJson)]
    pub fn place_uses_json(&self) -> String {
        suggestions_to_json(&self.doc().place_uses())
    }

    /// The Focus lens as a JSON array of `ItemView`s in curated order —
    /// same element shape as `itemsInListJson`.
    #[wasm_bindgen(js_name = focusViewJson)]
    pub fn focus_view_json(&self) -> String {
        items_to_json(&self.doc().focus_view())
    }

    // -- undo / redo --

    pub fn undo(&self) -> Result<bool, JsError> {
        self.doc().undo().map_err(js_err)
    }

    pub fn redo(&self) -> Result<bool, JsError> {
        self.doc().redo().map_err(js_err)
    }

    #[wasm_bindgen(js_name = canUndo)]
    pub fn can_undo(&self) -> bool {
        self.doc().can_undo()
    }

    #[wasm_bindgen(js_name = canRedo)]
    pub fn can_redo(&self) -> bool {
        self.doc().can_redo()
    }

    // -- reads --

    #[wasm_bindgen(js_name = itemsInListJson)]
    pub fn items_in_list_json(&self, list_id: &str, include_binned: bool) -> String {
        items_to_json(&self.doc().items_in_list(list_id, include_binned))
    }

    #[wasm_bindgen(js_name = binnedItemsJson)]
    pub fn binned_items_json(&self) -> String {
        items_to_json(&self.doc().binned_items())
    }

    #[wasm_bindgen(js_name = allListsJson)]
    pub fn all_lists_json(&self) -> String {
        lists_to_json(&self.doc().all_lists())
    }

    #[wasm_bindgen(js_name = getSettingsJson)]
    pub fn get_settings_json(&self) -> String {
        settings_to_json(&self.doc().get_settings())
    }

    #[wasm_bindgen(js_name = openItemIds)]
    pub fn open_item_ids(&self, list_id: &str) -> Vec<String> {
        self.doc().open_item_ids(list_id)
    }

    #[wasm_bindgen(js_name = doneItemIds)]
    pub fn done_item_ids(&self) -> Vec<String> {
        self.doc().done_item_ids()
    }

    #[wasm_bindgen(js_name = binnedItemIds)]
    pub fn binned_item_ids(&self) -> Vec<String> {
        self.doc().binned_item_ids()
    }

    #[wasm_bindgen(js_name = getItemJson)]
    pub fn get_item_json(&self, item_id: &str) -> Option<String> {
        self.doc().get_item(item_id).map(|i| item_to_json(&i))
    }

    #[wasm_bindgen(js_name = getListMetaJson)]
    pub fn get_list_meta_json(&self, list_id: &str) -> Option<String> {
        self.doc().get_list_meta(list_id).map(|l| list_to_json(&l))
    }
}

// ---------- ReplicaEvent ----------

/// Flat JS-friendly view of `monoplan_core::Event`. The host switches on
/// `kind` and reads the payload-specific getter: `online` on
/// `connStateChanged`, `message` on `error`, `docClosed` and `forked`
/// (the reason), neither on `pulledInitial`, `pushed` and `received`.
/// `presence` events carry two parallel arrays, `presenceAccountIds` /
/// `presenceEmails` (empty on every other kind).
///
/// `forked` means this device's copy of the doc can no longer sync:
/// the replica has stopped for the doc and the local copy is untouched.
/// It is emitted again after every reconnect; a `pulledInitial` for the
/// doc means a pull completed and the doc is not forked.
#[wasm_bindgen]
pub struct ReplicaEvent {
    kind: &'static str,
    online: Option<bool>,
    message: Option<String>,
    presence: Vec<monoplan_protocol::PresentAccount>,
}

#[wasm_bindgen]
impl ReplicaEvent {
    #[wasm_bindgen(getter)]
    pub fn kind(&self) -> String {
        self.kind.to_string()
    }

    #[wasm_bindgen(getter)]
    pub fn online(&self) -> Option<bool> {
        self.online
    }

    #[wasm_bindgen(getter)]
    pub fn message(&self) -> Option<String> {
        self.message.clone()
    }

    /// `presence` only: the accounts with the doc open, as hyphenated
    /// uuid strings (the form `Session.accountId` and `Member.account_id`
    /// use). Index-aligned with `presenceEmails`.
    #[wasm_bindgen(getter, js_name = presenceAccountIds)]
    pub fn presence_account_ids(&self) -> Vec<String> {
        self.presence
            .iter()
            .map(|p| p.account_id.to_string())
            .collect()
    }

    /// `presence` only: the accounts' emails, index-aligned with
    /// `presenceAccountIds`.
    #[wasm_bindgen(getter, js_name = presenceEmails)]
    pub fn presence_emails(&self) -> Vec<String> {
        self.presence.iter().map(|p| p.email.clone()).collect()
    }
}

impl ReplicaEvent {
    fn bare(kind: &'static str) -> Self {
        ReplicaEvent {
            kind,
            online: None,
            message: None,
            presence: Vec::new(),
        }
    }
}

impl From<CoreEvent> for ReplicaEvent {
    fn from(e: CoreEvent) -> Self {
        match e {
            CoreEvent::ConnStateChanged { online } => ReplicaEvent {
                online: Some(online),
                ..ReplicaEvent::bare("connStateChanged")
            },
            CoreEvent::PulledInitial => ReplicaEvent::bare("pulledInitial"),
            CoreEvent::Pushed => ReplicaEvent::bare("pushed"),
            CoreEvent::Received => ReplicaEvent::bare("received"),
            CoreEvent::Error(message) => ReplicaEvent {
                message: Some(message),
                ..ReplicaEvent::bare("error")
            },
            CoreEvent::DocClosed { reason } => ReplicaEvent {
                message: Some(reason),
                ..ReplicaEvent::bare("docClosed")
            },
            CoreEvent::Presence { accounts } => ReplicaEvent {
                presence: accounts,
                ..ReplicaEvent::bare("presence")
            },
            CoreEvent::Forked { reason } => ReplicaEvent {
                message: Some(reason),
                ..ReplicaEvent::bare("forked")
            },
        }
    }
}

// ---------- AppEventJs ----------

/// Flat JS-friendly view of `monoplan_core::AppEvent`. The host switches
/// on `kind` and reads only the fields documented for that variant —
/// every other getter returns `undefined`.
///
/// Variant → fields:
/// - `fullResync` — no fields; rematerialize current state once
/// - `itemAdded` — id, listId, text, notes, createdAt, createdBy?, assignee?, subtasks? (JSON array, omitted when none), files? (JSON array, omitted when none), state, lifecycleAt, startedAt?, doneAt?, binnedAt?, when?, whenSuggested?, event?, duration?, place?, openIndex?
/// - `itemRemoved` — id
/// - `itemMoved` — id, openIndex?
/// - `itemTextChanged` — id, text
/// - `itemNotesChanged` — id, notes
/// - `itemNotesDelta` — id, delta (JSON array of `{retain}` / `{insert}` / `{delete}`, UTF-16 units; only for items with a `subscribeNotes` subscription)
/// - `itemAssigneeChanged` — id, assignee? (undefined = unassigned)
/// - `itemSubtasksChanged` — id, subtasks (JSON array of `{id, text, done?}`, the whole list in order)
/// - `itemFilesChanged` — id, files (JSON array of `{id, name, mime, size, createdAt, createdBy?}`, the whole list in order, no keys)
/// - `itemWhenChanged` — id, when? (undefined = unset; `YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`, wall time on this device), whenZone? (the IANA zone it is fixed to; undefined = floating), openIndex? (a dated Inbox item is in no Open array: drop it when a date arrives; set when a cleared date brings it back, splice it in there)
/// - `itemWhenSuggestedChanged` — id, whenSuggested? (undefined = none pending; same shape as `when`)
/// - `itemEventChanged` — id, event
/// - `itemDurationChanged` — id, duration? (undefined = unset; whole minutes)
/// - `itemPlaceChanged` — id, place? (undefined = unset; JSON text of `{label, lat?, lon?, address?, ref?}`)
/// - `itemLifecycleChanged` — id, state, lifecycleAt, startedAt?, doneAt?, binnedAt?, openIndex?
/// - `itemListChanged` — id, listId, openIndex?
/// - `listAdded` — id, name, createdAt, archivedAt?, index
/// - `listRemoved` — id
/// - `listMoved` — id, index
/// - `listRenamed` — id, name
/// - `listIconChanged` — id, icon? (undefined = icon removed)
/// - `listDefaultViewChanged` — id, defaultView? (undefined = cleared)
/// - `listArchivedChanged` — id, archivedAt? (undefined = unarchived)
/// - `settingsChanged` — inboxView?, docName?, calendarHiddenDocs
/// - `focusChanged` — no fields; re-derive the Focus projection
#[wasm_bindgen]
pub struct AppEventJs {
    kind: &'static str,
    id: String,
    list_id: Option<String>,
    text: Option<String>,
    notes: Option<String>,
    /// `itemNotesDelta` only: the delta as JSON text.
    delta: Option<String>,
    name: Option<String>,
    /// List display icon (`listIconChanged`): `Some(grapheme)` when set,
    /// `None` when the icon was removed or on events that don't carry one.
    icon: Option<String>,
    /// Saved default view in encoded form (`listDefaultViewChanged`):
    /// `"list"` / `"board"` / `"board:<lanes>"`, or `None` when the
    /// default was cleared or the event doesn't carry one.
    default_view: Option<String>,
    /// A list's resolved parent (`listAdded` / `listParentChanged`,
    /// `spec/nested-lists-plan.md`); `None` at top level.
    parent: Option<String>,
    /// Workflow register state name (`itemAdded` / `itemLifecycleChanged`):
    /// `"backlog" | "todo" | "in_progress" | "review" | "done" |
    /// "cancelled"`, masked by `binned_at` when that is set. `None` on
    /// events that don't carry lifecycle.
    state: Option<&'static str>,
    /// The workflow register's transition timestamp (`itemAdded` /
    /// `itemLifecycleChanged`).
    lifecycle_at: Option<i64>,
    /// Reflection stamp: first entry into In Progress, if any.
    started_at: Option<i64>,
    /// Planned date (`itemAdded` / `itemWhenChanged`); `None` means unset.
    /// Always wall time on this device.
    when: Option<String>,
    /// The IANA zone the `when` is fixed to (`itemAdded` /
    /// `itemWhenChanged`); `None` means floating.
    when_zone: Option<String>,
    /// Pending date suggestion (`itemAdded` / `itemWhenSuggestedChanged`);
    /// `None` means none pending.
    when_suggested: Option<String>,
    /// The item is an event (`itemAdded` / `itemEventChanged`); `None`
    /// on events that don't carry it.
    event: Option<bool>,
    /// Duration in whole minutes (`itemAdded` / `itemDurationChanged`);
    /// `None` means unset.
    duration: Option<u32>,
    /// Place (`itemAdded` / `itemPlaceChanged`) as JSON text of
    /// `{label, lat?, lon?, address?, ref?}`; `None` means unset.
    place: Option<String>,
    created_at: Option<i64>,
    /// Creator's account id (`itemAdded`), when stamped.
    created_by: Option<String>,
    /// Assignee's account id (`itemAdded` / `itemAssigneeChanged`);
    /// `None` means unassigned.
    assignee: Option<String>,
    /// Subtasks (`itemAdded` when the item has any, `itemSubtasksChanged`
    /// always) as JSON text of `[{id, text, done?}]`.
    subtasks: Option<String>,
    /// Attachments (`itemAdded` when the item has any, `itemFilesChanged`
    /// always) as JSON text of `[{id, name, mime, size, createdAt,
    /// createdBy?}]`.
    files: Option<String>,
    /// Reflection stamp: last entry into Done, if any.
    done_at: Option<i64>,
    binned_at: Option<i64>,
    /// List archive timestamp (`listAdded` / `listArchivedChanged`):
    /// `Some(ts)` when the list is archived, `None` when active or on
    /// events that don't carry archive state.
    archived_at: Option<i64>,
    /// Settings (`settingsChanged`): Inbox's saved default view in
    /// encoded form, or `None` when none is saved.
    inbox_view: Option<String>,
    /// Settings (`settingsChanged`): the doc's name, or `None` when
    /// unnamed.
    doc_name: Option<String>,
    /// Settings (`settingsChanged`): doc ids hidden from the merged
    /// calendar (personal, Home doc only). `None` off every other kind.
    calendar_hidden_docs: Option<Vec<String>>,
    /// List-event ordering position (`listAdded` / `listMoved`). Item
    /// events no longer carry a doc-wide index in the v2 schema — use
    /// `open_index`.
    index: Option<usize>,
    /// Position within the owning list's *Open* projection (the four
    /// open workflow states; Done/binned excluded). Present on item
    /// events whenever the item is open after the change; `undefined`
    /// otherwise. See `monoplan_core::AppEvent` for per-variant semantics.
    open_index: Option<usize>,
}

#[wasm_bindgen]
impl AppEventJs {
    #[wasm_bindgen(getter)]
    pub fn kind(&self) -> String {
        self.kind.to_string()
    }
    #[wasm_bindgen(getter)]
    pub fn id(&self) -> String {
        self.id.clone()
    }
    #[wasm_bindgen(getter, js_name = listId)]
    pub fn list_id(&self) -> Option<String> {
        self.list_id.clone()
    }
    #[wasm_bindgen(getter)]
    pub fn text(&self) -> Option<String> {
        self.text.clone()
    }
    #[wasm_bindgen(getter)]
    pub fn notes(&self) -> Option<String> {
        self.notes.clone()
    }
    #[wasm_bindgen(getter)]
    pub fn delta(&self) -> Option<String> {
        self.delta.clone()
    }
    #[wasm_bindgen(getter)]
    pub fn name(&self) -> Option<String> {
        self.name.clone()
    }
    #[wasm_bindgen(getter)]
    pub fn icon(&self) -> Option<String> {
        self.icon.clone()
    }
    #[wasm_bindgen(getter, js_name = createdAt)]
    pub fn created_at(&self) -> Option<i64> {
        self.created_at
    }
    #[wasm_bindgen(getter, js_name = createdBy)]
    pub fn created_by(&self) -> Option<String> {
        self.created_by.clone()
    }
    #[wasm_bindgen(getter, js_name = assignee)]
    pub fn assignee(&self) -> Option<String> {
        self.assignee.clone()
    }
    #[wasm_bindgen(getter, js_name = subtasks)]
    pub fn subtasks(&self) -> Option<String> {
        self.subtasks.clone()
    }
    #[wasm_bindgen(getter, js_name = files)]
    pub fn files(&self) -> Option<String> {
        self.files.clone()
    }
    #[wasm_bindgen(getter, js_name = doneAt)]
    pub fn done_at(&self) -> Option<i64> {
        self.done_at
    }
    #[wasm_bindgen(getter, js_name = binnedAt)]
    pub fn binned_at(&self) -> Option<i64> {
        self.binned_at
    }
    #[wasm_bindgen(getter, js_name = archivedAt)]
    pub fn archived_at(&self) -> Option<i64> {
        self.archived_at
    }
    #[wasm_bindgen(getter)]
    pub fn index(&self) -> Option<usize> {
        self.index
    }
    #[wasm_bindgen(getter, js_name = openIndex)]
    pub fn open_index(&self) -> Option<usize> {
        self.open_index
    }
    #[wasm_bindgen(getter, js_name = defaultView)]
    pub fn default_view(&self) -> Option<String> {
        self.default_view.clone()
    }
    #[wasm_bindgen(getter)]
    pub fn parent(&self) -> Option<String> {
        self.parent.clone()
    }
    #[wasm_bindgen(getter, js_name = inboxView)]
    pub fn inbox_view(&self) -> Option<String> {
        self.inbox_view.clone()
    }
    #[wasm_bindgen(getter, js_name = docName)]
    pub fn doc_name(&self) -> Option<String> {
        self.doc_name.clone()
    }
    #[wasm_bindgen(getter, js_name = calendarHiddenDocs)]
    pub fn calendar_hidden_docs(&self) -> Option<Vec<String>> {
        self.calendar_hidden_docs.clone()
    }
    #[wasm_bindgen(getter)]
    pub fn state(&self) -> Option<String> {
        self.state.map(str::to_string)
    }
    #[wasm_bindgen(getter, js_name = lifecycleAt)]
    pub fn lifecycle_at(&self) -> Option<i64> {
        self.lifecycle_at
    }
    #[wasm_bindgen(getter, js_name = startedAt)]
    pub fn started_at(&self) -> Option<i64> {
        self.started_at
    }
    #[wasm_bindgen(getter, js_name = when)]
    pub fn when(&self) -> Option<String> {
        self.when.clone()
    }
    #[wasm_bindgen(getter, js_name = whenZone)]
    pub fn when_zone(&self) -> Option<String> {
        self.when_zone.clone()
    }
    #[wasm_bindgen(getter, js_name = whenSuggested)]
    pub fn when_suggested(&self) -> Option<String> {
        self.when_suggested.clone()
    }
    #[wasm_bindgen(getter, js_name = event)]
    pub fn event(&self) -> Option<bool> {
        self.event
    }
    #[wasm_bindgen(getter, js_name = duration)]
    pub fn duration(&self) -> Option<u32> {
        self.duration
    }
    #[wasm_bindgen(getter, js_name = place)]
    pub fn place(&self) -> Option<String> {
        self.place.clone()
    }
}

fn subtasks_json(subtasks: &[monoplan_core::Subtask]) -> String {
    serde_json::to_string(subtasks).unwrap_or_else(|_| "[]".into())
}

fn files_json(files: &[monoplan_core::ItemFile]) -> String {
    serde_json::to_string(files).unwrap_or_else(|_| "[]".into())
}

fn place_json(place: &monoplan_core::Place) -> String {
    serde_json::to_string(place).unwrap_or_else(|_| "{}".into())
}

fn parse_place_json(json: Option<&str>) -> Result<Option<monoplan_core::Place>, JsError> {
    json.map(|j| serde_json::from_str::<monoplan_core::Place>(j))
        .transpose()
        .map_err(|e| JsError::new(&format!("invalid place: {e}")))
}

impl From<CoreAppEvent> for AppEventJs {
    fn from(e: CoreAppEvent) -> Self {
        let blank = AppEventJs {
            kind: "",
            id: String::new(),
            list_id: None,
            text: None,
            notes: None,
            delta: None,
            name: None,
            icon: None,
            default_view: None,
            parent: None,
            state: None,
            lifecycle_at: None,
            started_at: None,
            when: None,
            when_zone: None,
            when_suggested: None,
            event: None,
            duration: None,
            place: None,
            created_at: None,
            created_by: None,
            assignee: None,
            subtasks: None,
            files: None,
            done_at: None,
            binned_at: None,
            archived_at: None,
            inbox_view: None,
            doc_name: None,
            calendar_hidden_docs: None,
            index: None,
            open_index: None,
        };
        match e {
            CoreAppEvent::FullResync => AppEventJs {
                kind: "fullResync",
                ..blank
            },
            CoreAppEvent::FocusChanged => AppEventJs {
                kind: "focusChanged",
                ..blank
            },
            // No payload: the store re-reads the ids on every drain.
            CoreAppEvent::PlaceAlertsChanged => AppEventJs {
                kind: "placeAlertsChanged",
                ..blank
            },
            CoreAppEvent::ItemAdded {
                id,
                list_id,
                text,
                notes,
                created_at,
                created_by,
                assignee,
                subtasks,
                files,
                state,
                lifecycle_at,
                started_at,
                done_at,
                binned_at,
                when,
                when_zone,
                when_suggested,
                event,
                duration,
                place,
                open_index,
            } => AppEventJs {
                kind: "itemAdded",
                id,
                list_id: Some(list_id),
                text: Some(text),
                notes: Some(notes),
                created_at: Some(created_at),
                created_by,
                assignee,
                subtasks: (!subtasks.is_empty()).then(|| subtasks_json(&subtasks)),
                files: (!files.is_empty()).then(|| files_json(&files)),
                state: Some(state.name()),
                lifecycle_at: Some(lifecycle_at),
                started_at,
                done_at,
                binned_at,
                when,
                when_zone,
                when_suggested,
                event: Some(event),
                duration,
                place: place.as_ref().map(place_json),
                open_index,
                ..blank
            },
            CoreAppEvent::ItemRemoved { id } => AppEventJs {
                kind: "itemRemoved",
                id,
                ..blank
            },
            CoreAppEvent::ItemMoved { id, open_index } => AppEventJs {
                kind: "itemMoved",
                id,
                open_index,
                ..blank
            },
            CoreAppEvent::ItemTextChanged { id, text } => AppEventJs {
                kind: "itemTextChanged",
                id,
                text: Some(text),
                ..blank
            },
            CoreAppEvent::ItemNotesChanged { id, notes } => AppEventJs {
                kind: "itemNotesChanged",
                id,
                notes: Some(notes),
                ..blank
            },
            CoreAppEvent::ItemNotesDelta { id, delta } => AppEventJs {
                kind: "itemNotesDelta",
                id,
                delta: Some(serde_json::to_string(&delta).unwrap_or_else(|_| "[]".into())),
                ..blank
            },
            CoreAppEvent::ItemAssigneeChanged { id, assignee } => AppEventJs {
                kind: "itemAssigneeChanged",
                id,
                assignee,
                ..blank
            },
            CoreAppEvent::ItemSubtasksChanged { id, subtasks } => AppEventJs {
                kind: "itemSubtasksChanged",
                id,
                subtasks: Some(subtasks_json(&subtasks)),
                ..blank
            },
            CoreAppEvent::ItemFilesChanged { id, files } => AppEventJs {
                kind: "itemFilesChanged",
                id,
                files: Some(files_json(&files)),
                ..blank
            },
            CoreAppEvent::ItemWhenChanged {
                id,
                when,
                when_zone,
                open_index,
            } => AppEventJs {
                kind: "itemWhenChanged",
                id,
                when,
                when_zone,
                open_index,
                ..blank
            },
            CoreAppEvent::ItemWhenSuggestedChanged { id, when_suggested } => AppEventJs {
                kind: "itemWhenSuggestedChanged",
                id,
                when_suggested,
                ..blank
            },
            CoreAppEvent::ItemEventChanged { id, event } => AppEventJs {
                kind: "itemEventChanged",
                id,
                event: Some(event),
                ..blank
            },
            CoreAppEvent::ItemDurationChanged { id, duration } => AppEventJs {
                kind: "itemDurationChanged",
                id,
                duration,
                ..blank
            },
            CoreAppEvent::ItemPlaceChanged { id, place } => AppEventJs {
                kind: "itemPlaceChanged",
                id,
                place: place.as_ref().map(place_json),
                ..blank
            },
            CoreAppEvent::ItemLifecycleChanged {
                id,
                state,
                lifecycle_at,
                started_at,
                done_at,
                binned_at,
                open_index,
            } => AppEventJs {
                kind: "itemLifecycleChanged",
                id,
                state: Some(state.name()),
                lifecycle_at: Some(lifecycle_at),
                started_at,
                done_at,
                binned_at,
                open_index,
                ..blank
            },
            CoreAppEvent::ItemListChanged {
                id,
                list_id,
                open_index,
            } => AppEventJs {
                kind: "itemListChanged",
                id,
                list_id: Some(list_id),
                open_index,
                ..blank
            },
            CoreAppEvent::ListAdded {
                id,
                name,
                created_at,
                archived_at,
                parent,
                index,
            } => AppEventJs {
                kind: "listAdded",
                id,
                name: Some(name),
                created_at: Some(created_at),
                archived_at,
                parent,
                index: Some(index),
                ..blank
            },
            CoreAppEvent::ListRemoved { id } => AppEventJs {
                kind: "listRemoved",
                id,
                ..blank
            },
            CoreAppEvent::ListMoved { id, index } => AppEventJs {
                kind: "listMoved",
                id,
                index: Some(index),
                ..blank
            },
            CoreAppEvent::ListRenamed { id, name } => AppEventJs {
                kind: "listRenamed",
                id,
                name: Some(name),
                ..blank
            },
            CoreAppEvent::ListIconChanged { id, icon } => AppEventJs {
                kind: "listIconChanged",
                id,
                icon,
                ..blank
            },
            CoreAppEvent::ListDefaultViewChanged { id, view } => AppEventJs {
                kind: "listDefaultViewChanged",
                id,
                default_view: view.map(|v| v.encode()),
                ..blank
            },
            CoreAppEvent::ListArchivedChanged { id, archived_at } => AppEventJs {
                kind: "listArchivedChanged",
                id,
                archived_at,
                ..blank
            },
            CoreAppEvent::ListParentChanged { id, parent } => AppEventJs {
                kind: "listParentChanged",
                id,
                parent,
                ..blank
            },
            CoreAppEvent::SettingsChanged {
                inbox_view,
                doc_name,
                calendar_hidden_docs,
            } => AppEventJs {
                kind: "settingsChanged",
                inbox_view: inbox_view.map(|v| v.encode()),
                doc_name,
                calendar_hidden_docs: Some(calendar_hidden_docs),
                ..blank
            },
        }
    }
}

// ---------- private helpers ----------

/// Decode the JS-side `view` argument of `setDefaultView`: `""` clears
/// the saved default, anything else must be a known encoded
/// [`DefaultView`]. An unknown string is an error rather than a silent
/// clear, so a caller typo surfaces instead of wiping the default.
fn parse_default_view_arg(view: &str) -> Result<Option<monoplan_core::DefaultView>, JsError> {
    if view.is_empty() {
        return Ok(None);
    }
    monoplan_core::DefaultView::parse(view)
        .map(Some)
        .ok_or_else(|| JsError::new(&format!("unknown default view: {view}")))
}

fn list_to_json(l: &monoplan_core::ListView) -> String {
    let mut s = format!(
        "{{\"id\":{},\"name\":{}",
        json_string(&l.id),
        json_string(&l.name),
    );
    if let Some(icon) = &l.icon {
        s.push_str(",\"icon\":");
        s.push_str(&json_string(icon));
    }
    if let Some(v) = &l.default_view {
        s.push_str(",\"defaultView\":");
        s.push_str(&json_string(&v.encode()));
    }
    if let Some(t) = l.archived_at {
        s.push_str(&format!(",\"archivedAt\":{t}"));
    }
    if let Some(p) = &l.parent {
        s.push_str(",\"parent\":");
        s.push_str(&json_string(p));
    }
    s.push_str(&format!(",\"createdAt\":{}}}", l.created_at));
    s
}

fn settings_to_json(s: &monoplan_core::SettingsView) -> String {
    let mut out = String::from("{\"calendarHiddenDocs\":[");
    for (i, d) in s.calendar_hidden_docs.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&json_string(d));
    }
    out.push(']');
    if let Some(v) = &s.inbox_view {
        out.push_str(",\"inboxView\":");
        out.push_str(&json_string(&v.encode()));
    }
    if let Some(n) = &s.doc_name {
        out.push_str(",\"docName\":");
        out.push_str(&json_string(n));
    }
    out.push('}');
    out
}

fn lists_to_json(lists: &[monoplan_core::ListView]) -> String {
    let mut s = String::from("[");
    for (i, l) in lists.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push_str(&list_to_json(l));
    }
    s.push(']');
    s
}

fn item_to_json(it: &monoplan_core::ItemView) -> String {
    let mut s = format!(
        "{{\"id\":{},\"text\":{},\"notes\":{},\"listId\":{},\"createdAt\":{},\"state\":{},\"lifecycleAt\":{}",
        json_string(&it.id),
        json_string(&it.text),
        json_string(&it.notes),
        json_string(&it.list_id),
        it.created_at,
        json_string(it.state.name()),
        it.lifecycle_at,
    );
    if let Some(t) = it.started_at {
        s.push_str(&format!(",\"startedAt\":{t}"));
    }
    if let Some(a) = &it.created_by {
        s.push_str(",\"createdBy\":");
        s.push_str(&json_string(a));
    }
    if let Some(a) = &it.assignee {
        s.push_str(",\"assignee\":");
        s.push_str(&json_string(a));
    }
    if !it.subtasks.is_empty() {
        s.push_str(",\"subtasks\":");
        s.push_str(&subtasks_json(&it.subtasks));
    }
    if !it.files.is_empty() {
        s.push_str(",\"files\":");
        s.push_str(&files_json(&it.files));
    }
    if let Some(t) = it.done_at {
        s.push_str(&format!(",\"doneAt\":{t}"));
    }
    if let Some(t) = it.binned_at {
        s.push_str(&format!(",\"binnedAt\":{t}"));
    }
    if let Some(w) = &it.when {
        s.push_str(",\"when\":");
        s.push_str(&json_string(w));
    }
    if let Some(z) = it.when_zone() {
        s.push_str(",\"whenZone\":");
        s.push_str(&json_string(z));
    }
    if let Some(w) = &it.when_suggested {
        s.push_str(",\"whenSuggested\":");
        s.push_str(&json_string(w));
    }
    if it.event {
        s.push_str(",\"event\":true");
    }
    if let Some(n) = it.duration {
        s.push_str(&format!(",\"duration\":{n}"));
    }
    if let Some(p) = &it.place {
        s.push_str(",\"place\":");
        s.push_str(&place_json(p));
    }
    s.push('}');
    s
}

fn items_to_json(items: &[monoplan_core::ItemView]) -> String {
    let mut s = String::from("[");
    for (i, it) in items.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push_str(&item_to_json(it));
    }
    s.push(']');
    s
}

fn workspace_snapshot_json(doc: &CoreDoc) -> String {
    let settings = doc.get_settings();
    let lists = doc.all_lists();
    let items = doc.all_items();
    let mut out = String::from("{\"settings\":");
    out.push_str(&settings_to_json(&settings));
    out.push_str(",\"lists\":[");
    for (i, list) in lists.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&list_to_json(list));
    }
    out.push_str("],\"items\":[");
    for (i, item) in items.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&item_to_json(item));
    }
    out.push_str("]}");
    out
}

fn summary_to_json(s: &CoreImportSummary) -> String {
    format!(
        "{{\"listsAdded\":{},\"itemsAdded\":{},\"itemsSkipped\":{},\"focusAdded\":{}}}",
        s.lists_added, s.items_added, s.items_skipped, s.focus_added,
    )
}

fn json_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}
