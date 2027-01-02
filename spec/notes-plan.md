# Notes as LoroText: plan

**Status: Phases 0, 1 and 2 done 2026-09-08, plain-text editing on macOS and iOS built 2026-12-03 (see "Native clients"; compiled, not yet run in either app), formatting is Markdown in the text (decided 2026-12-22, §4), built on macOS (tested in a never-shown window, not yet run in the app) and on the web (the editor checked by itself in headless WebKit, not yet in the app) the same day, iOS not built, Phase 4 not built.** Moves `item.notes` from a whole-string LWW
register to a mergeable `LoroText` child container, and lays out the path
from there to rich text with images. `sharing-plan.md` treats the storage
question as settled by this plan (its Pre-flight list points here).

Research date: 2026-09-04, amended 2026-09-08 after a source read of
`loro` / `loro-internal` 1.13.9. Loro versions at that date: Rust crate
`loro` 1.13.9 (2026-08-01), npm `loro-crdt` 1.15.1 (2026-08-29). Monoplan
pinned `loro = "1.10"` in `Cargo.toml` (now `"1.16"`, Phase 0); `Cargo.lock` resolved 1.13.9
at research time and 1.16.0 after the bump.

## Decisions in one screen

| Question | Decision |
|---|---|
| Separate doc or same doc? | **Same doc.** `notes` becomes a `LoroText` child of the item map at `items/<id>/notes`. No Monoplan-managed root container (Loro itself backs the child with a derived-name root, see the correction below), no second doc. |
| Lazy creation | **Yes, via Loro mergeable containers** (`LoroMap::ensure_mergeable_text`, Rust 1.13.1+). Created on first write; concurrent first writes on two devices merge into one text. Items without notes carry nothing. |
| Editor connector | **None fits as-is.** Every Loro editor binding needs a JS `LoroDoc`; Monoplan's doc lives in Rust wasm. We write a thin delta bridge across the wasm boundary instead. |
| Formatting | **The notes are Markdown** (2026-12-22): the `LoroText` holds the Markdown, the editors draw it and never show the marks. Not Loro marks, not a node tree (§4). |
| Files, images | **By reference**, never bytes in the CRDT: a line `![name](file:<id>)` or `[name](file:<id>)` naming an encrypted attachment (§5; `spec/attachments.md`). |
| `text` field | **Stays a string register.** A title is one short phrase rewritten whole, so a character merge of two concurrent rewrites interleaves them into nonsense; LWW gives one clean title. Also saves a container per item. Decided 2026-09-08 (see "Why `text` stays a register"). |
| Schema | **v3 to v4**, clean break, export / wipe / import per `data-model.md` policy. |

## 1. Storage

### Why the same doc

- One replica, one WAL, one compaction horizon, one DEK. A separate
  notes doc per item is the multi-doc substrate from `sharing-plan.md`
  Phases 1-5 (about six days) plus per-doc frontier and snapshot management
  for thousands of tiny docs. Nothing about notes needs it.
- Notes are short. Monoplan holds next steps, not plans; a
  note is context for one item, not a long-form document. The failure mode
  that justifies a separate doc (one huge text dominating snapshot size) is
  outside the product.
- Sharing later shares the item and its notes together for free.
- Diff translation already routes nested containers under `items` by path
  root (`classify_captured_diff`, `core/src/doc.rs`); a text child slots in
  with one new arm.

### Why a child of the item map, not a `notes/<id>` root container

A per-item root container (`doc.get_text("notes/<id>")`) is op-free and
merges concurrent creation, and Monoplan already uses that pattern for
`order/<list-id>`. It was the fallback if mergeable containers had not
shipped. Rejected because the item's fields would live in two places for
reads, hashes, export, and duplication. The mergeable child gives the same
merge guarantee inside the item.

Correction from Phase 1 (2026-09-08): the earlier draft also argued that a
root per item "can never be removed from the doc". That is equally true of
the mergeable child, because Loro implements it *as* a root container with
a derived name (`🤝:<hash>>notes`, `loro_common::MERGEABLE_NAMESPACE_PREFIX`)
referenced by a binary marker in the map slot. Hard-deleting an item hides
the text but its state stays in the doc either way. The one-place-for-reads
argument stands on its own.

### Mergeable containers (the "lazy creation merge" feature)

Shipped 2026-06 (Loro blog "Mergeable Containers", PR #991, issue #759):

- `LoroMap::ensure_mergeable_text(key) -> LoroText` and siblings for map,
  list, movable list, tree, counter. Rust crate 1.13.1+, npm 1.13.0+.
- The child gets a deterministic id derived from `(parent, key, type)`, so
  two peers calling `ensure_mergeable_text("notes")` concurrently produce
  the same container and their inserts interleave as one text.
- First call writes one small marker op into the map slot; repeat calls are
  idempotent and write nothing. Deleting the map key removes the marker
  (LWW) but the child's state stays in the doc, and the Loro docs are
  explicit that a later `ensure` on the same key "writes the ref back and
  resurfaces the preserved child state". **Consequence: never clear notes
  by deleting the key.** A user who cleared `hello` and later typed `h`
  would get `hhello` once edits are deltas (Phase 2). Clear notes by
  deleting the text content (`delete(0, len)`); the key and marker stay.
- `get_or_create_container` is now deprecated in favour of this.
- Contrast with today's `insert_container` on the same key from two peers:
  LWW on the map key, one text hidden. The loser is recoverable only by
  container id (`is_deleted() == true`), which is not a UX.

Consequence: **new items do not get a notes container at creation.** The
container is created on first notes write on whichever device writes first,
and the merge is safe. This is the one place the eager-create workaround
(create at item creation, same commit) is unnecessary.

### Item table after this plan

| Field | v3 | v4 |
|---|---|---|
| `text` | string register | string register (unchanged) |
| `notes` | string register | mergeable `LoroText`, absent until first write, empty (not absent) after a clear, may carry marks |

Everything else unchanged. `data-model.md` gets the `notes` row plus a
"v3 to v4" paragraph under schema versioning.

### Why `text` stays a register

An earlier draft converted `text` in the same cutover ("one schema bump
instead of two"). Dropped 2026-09-08:

- A title is rewritten whole, not edited in place. Two concurrent
  `update` calls each diff to "delete most of it, insert a new phrase",
  and Loro merges those into an interleaving ("Buy oat milk" and "Get
  milk from Coles" becoming "Get Buy oat milk from Coles"). LWW keeps one
  clean title; the dropped edit is a visible, comprehensible loss.
  Character merge suits notes because notes are longer and concurrent
  edits usually touch different regions.
- Every item would carry a text container plus its marker op, and every
  item view would call `to_string()` on it. Notes pay that only on items
  that have notes. Boot replay (`tui-plan.md`) is sensitive to op and
  container counts per item.
- The never-empty invariant is one line in `edit_item_text` today. With a
  text container it becomes a property of the merged result rather than of
  any single write.
- Sharing does not need it. The `sharing-plan.md` "text fields must be
  mergeable" line is about not silently dropping edits; losing one
  concurrent title rewrite to LWW is the acceptable case.
- No second bump is implied: `text` stays a register on purpose, so there
  is no deferred migration.

### Loro version bump

Root `Cargo.toml`: `loro = "1.16"` (Phase 0 first raised the floor to 1.13
against the existing 1.13.9 lock, then bumped to 1.16.0 on 2026-09-08;
wasm build and the full workspace test suite pass on 1.16.0). Verify
`bun run test` and `bun run build:wasm` after any further bump. Note the Rust crate lags the npm package: the
1.14 / 1.15 fixes (atomic `import_batch`, O(n^2) styled-text read fix,
redundant mark dedupe) are not on crates.io yet. The styled-read fix matters
for rich text with many marks; notes are short, so this is a watch item,
not a blocker. Update 2026-09-08: the Rust crate jumped to 1.16.0 on
2026-09-06 (no 1.14 / 1.15 on crates.io) and still exposes every API this
plan uses; the floor is now 1.16. Whether the styled-read fix is included
is unverified and only matters once Phase 3 adds marks.

### Index units

Loro has three index systems for one text: Unicode scalars, UTF-8 bytes,
and UTF-16 code units. The unqualified methods and the positions inside
`Diff::Text` events use the "event" unit, which is UTF-16 only when
`loro-internal`'s `wasm` feature is on. That feature is not forwarded by
the public `loro` crate (its features are `counter`, `jsonpath`,
`logging`); it exists for `loro-wasm`, the crate behind the `loro-crdt`
npm package. Monoplan depends on `loro`, so in every Monoplan build, the
browser wasm included, **core text indices are Unicode scalars**.

Browser editors count UTF-16 code units. Scalars and UTF-16 agree until
the first astral-plane character (emoji and friends), which is one scalar
but two UTF-16 units; after it every editor position is off and Loro
inserts in the wrong place, deletes a neighbour, or rejects the op as out
of bounds. Integers cross the wasm boundary untouched (only strings are
re-encoded, to UTF-8), so a UTF-16 offset lands in Rust still reading as
the same number. The bridge converts in one place, on the Rust side:

- Inbound, Phase 2 (no marks): do not use `apply_delta`. Validate the
  whole delta against the current text first (built: `validate_utf16_delta`),
  then walk it with a UTF-16 cursor and call `insert_utf16` / `delete_utf16` directly.
  Loro validates every boundary (`UTF16InUnicodeCodePoint` on a split
  surrogate pair) and resolves the index through the rope's cached
  counts. `convert_pos` on an attached container flattens the text to a
  `String` and walks it linearly for the source unit, so a convert-then-
  `apply_delta` path is both slower and more code to get wrong.
- Inbound, Phase 3 (marks): `apply_delta` is needed for attributes and
  only speaks the event unit (scalars here). A Quill delta is expressed
  against the pre-change text, so convert once, before applying: walk the
  delta over the pre-change string with a UTF-16 cursor and a scalar
  cursor, rewrite each retain / delete count, count each insert string
  directly, then call `apply_delta` on the rewritten delta.
- Outbound: `Diff::Text` deltas arrive in scalars. `TextDelta::Delete` is
  only a count and the deleted characters are gone from the post-change
  text, so **conversion must run against the pre-change text**. The bridge
  keeps a shadow `String` per subscribed item: convert each retain / delete
  count against the shadow at the running cursor, count insert strings
  directly, then apply the scalar delta to the shadow. Emit
  `itemNotesDelta` in UTF-16.
- The JS adaptor never handles units. It should send editor changes only
  after `compositionend`; a lone surrogate mid-composition becomes
  `U+FFFD` in the wasm string encoder and would leave the editor and the
  CRDT holding different text of the same width.

Phase 1 is unaffected because `update` takes a whole string and diffs it
internally. The unit question arrives with the delta bridge in Phase 2.

## 2. Core changes (Phase 1, plain text, merge-correct)

Goal: character-level merges with zero UI change. This is the
`sharing-plan.md` pre-flight item, done properly.

Scope of the fix: **offline and cross-device edits merge; an open dialog
still overwrites.** The dialog writes on close or target switch
(`flush` in `TaskDialog.tsx`), never per keystroke, and does not reload
notes while open. `update(local)` makes the text equal the local string,
so a remote edit that arrives while the dialog is open is diffed away,
exactly as today. Two devices editing offline and syncing later are
merged character by character, because each side's ops are concurrent.
The live-under-caret case is Phase 2.

- `edit_item_notes(id, notes: &str)`: `ensure_mergeable_text(KEY_NOTES)`
  then `text.update(notes, UpdateOptions::default())` (Myers diff; the
  default has no timeout, so the `UpdateTimeoutError` arm cannot fire).
  Removed 2026-09-23 once every caller had moved to `apply_notes_delta`;
  see the Phase 2 note below.
  Empty string: `update("")`, which deletes the content and keeps the key,
  never a key delete (see the resurface note under Mergeable containers).
  Signature unchanged, so CLI, wasm bindings, import, and duplicate-list
  callers are untouched.
- `edit_item_text`, item creation, and the row renderer: untouched.
  `text` stays a string register.
- Reads: `item_view` reads `LoroText::to_string()` for `notes`
  (`read_text_or_string` helper: accept a text container; a stray string
  value is a v3 leftover and, per the clean-break policy, is not read).
- Diff classifier: a `LoroDiff::Text` whose event path has the shape
  `[(items, _), (item_map, Key(id)), (text, Key(key))]` becomes
  `CapturedDiff::ItemMap { container: item_map, keys: {key} }`. The
  target container cannot be used for routing because a mergeable child
  is a root container with a derived name (see the correction above), so
  the classifier now takes the whole path (each entry pairs a container
  with its index in its parent). Before Phase 1 it fell through to
  `Opaque`, which forced a `FullResync` on every remote notes edit. The
  marker write (a `Map` diff on the item with key `notes`) already mapped
  to the same key set.
- `import_json` wrote the `notes` register directly rather than through
  `edit_item_notes`; it now creates the text container and inserts.
- Events: `ItemNotesChanged { id, notes }` keeps carrying the full string
  (the store, search index, and CLI want plain text); `ItemTextChanged`
  is unchanged. Add `ItemNotesDelta { id, delta }` later in Phase 2; not needed for
  Phase 1.
- Hash (`hash_str(&i.notes)`), JSON export / import, duplicate-list copy:
  unchanged because they go through `ItemView` strings and the edit
  functions.
- Undo: core's doc-wide `UndoManager` will start recording each notes
  commit as a workspace undo step. Phase 1 leaves that as-is (it already
  records whole-string sets). Phase 2 revisits (see Undo below).
- Schema: there is no version constant in code; the bump is the `doc.rs`
  module comment plus the `data-model.md` "v3 → v4" paragraph. The JSON
  export shape is unchanged (strings, `version: 1`), so v3 exports import
  into v4 as-is. A v3 doc opened by v4 reads notes as empty; the first
  notes write to such an item fails because `ensure_mergeable_text`
  refuses a key holding a plain value.
- An unchanged write (`update` to the current string) writes no ops and
  emits no event.

Tests (extend the existing multi-peer tests in `core/src/doc.rs`):

1. Two peers write notes to an item that had none, offline, then sync:
   both texts present, one container (the mergeable-id guarantee).
2. Two peers edit different parts of existing notes: both edits present.
3. Same-region concurrent edits: character-level merge, nothing dropped.
4. Remote notes edit produces `ItemNotesChanged` for that item only, no
   `FullResync` (asserts the classifier arm).
5. Clear notes on one peer while another appends: the appended text
   survives (content delete and a concurrent insert merge as ordinary text
   ops; no marker race because the key is never deleted). Also assert that
   clear-then-type on one peer yields only the typed text, which is the
   resurface bug the key-delete design would have had.
6. Export v3 JSON, import into v4, hash equal.

Estimate: 1 day including the cutover.

### Phase 1 measurements (2026-09-08)

`bun run perf scale` (release, `core/examples/perf.rs`), 10k items with two
paragraphs of notes each (4.3 MiB of notes text):

| Shape | Snapshot | Import | Boot walk (location only) | `to_string` every notes |
|---|---|---|---|---|
| v3 string register via `Doc` | 6.6 MiB | 40 ms (incl. index rebuild) | 20 ms | 34 ms (`all_items`) |
| v4 `LoroText`, one commit per item | 6.6 MiB | 3.5 ms | 13 ms | 38 ms |
| v4 `LoroText`, 5 commits per paragraph | 6.1 MiB | 2.8 ms | 14 ms | 39 ms |

A text container per noted item costs nothing at boot and nothing in
snapshot size. The typing-burst history only matters for uncompacted op
replay (Phase 2's commit policy), not for snapshots.

Done 2026-09-08. Tests: `notes_*`, `remote_notes_edit_translates_to_one_surgical_event`,
`v3_string_register_notes_read_as_empty_and_hash_stable`,
`v3_json_export_imports_into_v4_with_notes` in `core/src/doc.rs`.

## 3. Editor bindings: what exists and why none plug in

| Binding | Version (date) | Model | Verdict for Monoplan |
|---|---|---|---|
| `loro-prosemirror` (official) | 0.4.4 (2026-08-22) | PM node tree as `LoroMap{nodeName, attributes, children: LoroList}` with `LoroText` leaves; sync, undo, ephemeral cursors | Needs a JS `LoroDoc`. Tree model also means Rust could not render notes to text without reimplementing the PM shape. |
| `loro-codemirror` (official) | 0.3.3 (2025-10-07, one commit since) | single `LoroText`, undo, cursors | Needs a JS `LoroDoc`. Its bridge is ~150 lines and is the template for ours. |
| Quill | in-repo example only (Quill 1.3.7) | `LoroText` delta, strings only | No package, but Loro's `TextDelta` is the Quill delta format by design. |
| `loro-slate`, `lexical-loro`, ProseKit `defineLoro` | community / wrappers | trees over loro-prosemirror or their own | Same JS-doc requirement. |
| Tiptap 3 | Yjs only officially | | loro-prosemirror can be registered as raw PM plugins (cooee did this), still JS-doc bound. |

The blocking fact: **Monoplan's `LoroDoc` is inside `monoplan-core-web`
(Rust wasm).** Every binding constructs against `loro-crdt`'s JS `LoroDoc`.
Shipping `loro-crdt` too would add a second Loro runtime (1.05 MB gzipped
wasm plus glue) and require mirroring the notes container between two
runtimes on every keystroke. Rejected.

What we build instead: a **delta bridge** on the wasm API.

```
// core (Doc) and wasm (core/web/src/lib.rs), built 2026-09-08
subscribeNotes(itemId): string        // current plain text; starts the delta stream for this item
unsubscribeNotes(itemId)              // editor closed
applyNotesDelta(itemId, deltaJson)    // UTF-16 in, validated whole, converted, one commit, origin "notes:<itemId>"
// event
itemNotesDelta { id, delta }          // remote / other-tab / undo changes as a UTF-16 delta, subscribed items only
```

Delta shape is Quill's, plain text only for now: a JSON array of
`{"retain": n}` / `{"insert": "s"}` / `{"delete": n}`
(`monoplan_core::NotesDeltaOp`, `serde(untagged)`).

Rust side: `ensure_mergeable_text`, validate the whole delta against the
current text (bounds, and no position inside a surrogate pair; a bad
delta is rejected with `Invalid` and nothing is written), then walk it
with a UTF-16 cursor calling `insert_utf16` / `delete_utf16`, commit with
origin `notes:<itemId>`. Emits the whole-string `ItemNotesChanged` (store,
search) and never echoes an `ItemNotesDelta` for a local apply. Event
side: the diff classifier's text arm now carries the Loro delta
(`CapturedDiff::ItemText`); at emission, a subscribed item's delta is
converted scalars-to-UTF-16 against its shadow string (see Index units),
the shadow advances, and `ItemNotesDelta` follows the `ItemNotesChanged`.
If a delta does not fit the shadow, or the change was wholesale (a
container re-set, a view-diff path), a full replace delta is emitted
instead. `FullResync` refreshes every shadow; the editor re-subscribes
on it. Subscription is explicit (`subscribe_notes` returns the text and
seeds the shadow), so unsubscribed items cost nothing.

Web adaptor (`TaskDialog.tsx`, `notesBridge.ts`; rewritten 2026-12-22
with the CodeMirror editor, §4 "Web"): the editor hands over each change
it makes and takes in each that comes, as CodeMirror change sets, and
`NotesBridge` keeps `synced` (the core's text) between them. IME: nothing
is sent or shown mid-composition; what was typed and what came are each
held against the text both sides last had in common, and at the end each
is carried over the other (`ChangeSet.map`; at one place, what came from
elsewhere stands first), so neither side loses anything. A text read
afresh after a `FullResync` comes in the same way, as the change it
differs by. Closing, target switch,
blur, `visibilitychange` (hidden) and `pagehide` flush. Until 2026-09-24
the dialog rendered **two** notes editors (the new-item capture form and
the existing-item edit form) binding the same handlers; the first Phase 2
cut wired only the capture form, so typing in an existing item sent
nothing until Enter or close (fixed 2026-09-08). The forms have since
merged into one body: a capture is promoted to a real item the moment its
title editor blurs with text in it, the same editors carry on, and the
notes stream from that point. The title (a register, not a delta stream)
is written on title blur, close, target switch, `visibilitychange`
(hidden) and `pagehide`; before this it was written on close only, so a
closed tab lost a rename and a whole unsaved capture.

Since 2026-12-09 (not browser-checked) nothing set on a capture waits
for a title. The first thing the user sets on it besides the title (a
note, a date, a zone, the Event box, a length, a place)
creates the item there and then, untitled if the title is empty
(`data-model.md`, `text`), and the surface carries on with it as it
does after a title blur; the write that follows is its own undo step.
The surface holds no field buffers. Two things do not create an item:
what the capture opened with (the date a calendar day prefilled, its
zone and Event box, the pin from Starred: they go on the item when it
is created, and a capture left alone with only those is dropped), and
where it is going (list, lane, done, pin: they re-target the capture,
as does clearing the prefilled date). A click away from the pane first
lets the field with the caret commit what is typed in it. An item made
this way and then emptied again stays, as an untitled item with
nothing on it. An untitled item shows as "Untitled" in every view; the
title field of one shows it as its placeholder, and clearing the title
of a named item still keeps the name.

The Mac's capture follows the same rule since 2026-12-09 (compiled,
not run): a date or a place picked on the panel sends the capture at once,
untitled if need be (`MainWindow.swift` `editCapture`), and the panel follows the item; its list is still
held. The capture and that first field are one undo step
(`Engine.capture_item`). Since 2026-12-28 (compiled, not run) its
notes are on the panel from the start: the first write of them makes the
item the same way and then goes to it, its own undo step
(`editCaptureNotes`). iOS is unchanged: its capture's pills and notes take no tap
until a title is typed, so nothing set there can be dropped.

Commit policy, as built: `applyNotesDelta` commits on every editor
change, but that is not one update blob per keystroke. Loro merges
consecutive commits from one peer into a single `Change` when nothing
remote interleaves and the timestamps are within its merge interval
(origin is not part of the change, so the `notes:` tag does not split
them; verified 2026-09-08: 20 origin-tagged commits, `len_changes() ==
1`). What decides the blob count is the capture (`captureLocalOps`, one
WAL row and one push per `flush`), so the coalescing lives in the store:
`applyNotesDelta` skips the store's `mutate` / `flush` path (no workspace
undo step, no capture) and arms a 300 ms idle timer; `flushNotes` runs
the capture now on blur / close / target switch / page hide. A typing
burst is therefore one update blob holding one merged change. Compaction for
the offline-by-default case (fold with retained outbox rows) remains a
prerequisite for long offline editing sessions.

Undo consequence: with notes commits excluded from the workspace
`UndoManager` by origin prefix (see Undo under Rich text; the prefix hook
already exists in core for `remote`), the core never records a notes
step. The editor's own history owns notes undo while it is focused. Once
focus leaves, the web store steps in (built 2026-09-23): `subscribeNotes`
opens an editing session, and `endNotesSession` (editor blur, target
switch, unsubscribe) records the session's net change as one entry on
the store's undo stack beside the core step counts. Undo / redo of that
entry re-applies the inverse delta through `applyNotesDelta` (still the
excluded origin, so no core step is registered) and notifies subscribed
editors like any inbound delta. A session whose text ends where it began
(fully undone natively while focused) records nothing, so the two
histories never hold the same edit. Peer edits since the step shift or
survive around the region; a delta the core rejects drops the step.

Phase 2 deliverable: this bridge plus the current plain contenteditable
dialog switched from full-string writes to deltas, so a live remote edit
under the caret no longer replaces the whole field. Estimate: 1.5 days.
**Done 2026-09-08.** Tests: `apply_notes_delta_*`, `notes_delta_*`,
`remote_notes_edit_streams_a_utf16_delta_to_subscribers`,
`remote_delta_converts_against_the_locally_advanced_shadow`,
`undo_of_whole_string_notes_write_streams_a_delta`,
`utf16_conversion_and_compose_helpers` in `core/src/doc.rs`;
`js/web/test/notesDelta.test.ts` for the whole-text diff, and
`notesEditorBridge.test.ts` for the two sides ending at one text.
`edit_item_notes` (whole string, default origin, one undo step) is gone
(2026-09-23): `apply_notes_delta` is the only notes write. Every caller,
including the CLI's welcome seed, the web capture form, and duplicate,
sends the diff against the current text, so notes never enter the
core's UndoManager on their own (`import_json` still fills the text
container inside its own single import commit). The web store's
`setItemNotes` is the whole-value convenience over the delta path; its
undo bookkeeping is described under "Undo consequence" above. A delta
that changes nothing writes no op and emits no event. Not verified in a
browser (no automation here): the IME re-placement path and caret
restoration are covered by reading and the unit tests only.

## 4. Formatting: Markdown (Phase 3)

Decided 2026-12-22. The notes' text **is** Markdown. An editor draws it
formatted and never shows the marks (`**`, `# `, `](url)`). Copy, paste, export and the CLI then need nothing: the
plain text is the formatted text.

The day before, formats were stored as Loro marks on the text (built in
core, web and macOS; branch `rich-text`). Dropped because nothing could be
copied or pasted with its formatting, in Monoplan or between apps. Showing
the marks around the caret, as most Markdown editors do, was built first on
2026-12-22 and dropped the same day on trying it. What it costs:

- Two devices formatting the same words at once can leave a stray mark. It
  shows as the character it is and is deleted like one.
- Every platform's editor has to hide characters, and to edit by what is
  seen ("Editing what is seen" below). TextKit 1 does it with
  zero-width glyphs, CodeMirror 6 has it (replace decorations); Android is
  to be found out.
- Formats put on notes as Loro marks on 2026-12-21 are not shown; the text
  stays.

### What is read

A line is read on its own, from its own characters; nothing spans lines.

| | Written |
|---|---|
| Headings 1-3 | `# `, `## `, `### ` (`####` and deeper draw as 3) |
| Bullet, numbered | `- ` (`* `, `+ ` read too), `1. ` (`1) ` read too) |
| Checklist | `- [ ] `, `- [x] `; `[] ` or `[ ] ` typed at a line's start becomes one |
| Nesting | a tab a level; two spaces read as one too |
| Bold, italic, strikethrough | `**`, `*` (`__`, `_` read too), `~~` |
| Highlight, code | `==`, a backtick |
| Link | `[label](url)` |

No underline (Markdown has none). Anything else (tables, quotes, code
fences) is text as typed; a `# ` line inside a fence draws as a heading. A
number is drawn as it is written, not counted.

### The rules: `core/src/notes/`

Built 2026-12-22, a port of the Mac's Swift, for every client: `markdown`
(what a line is, its own marks, HTML), `cells` (edits by what is seen),
`slash` (the `/` menu) and `command` (one call a key or menu makes: the
text, the selection and the command in, an edit out). Plain functions of
the text in UTF-16 units; nothing here touches the doc. The web has them
through wasm (`notesLines`, `notesCommand`, ...), the Mac through uniffi.
The Swift they were ported from is deleted (2026-12-22). To know:

- `\n` is the only line break; `\r` and Unicode's separators are
  characters in a line.
- A combining accent just after a mark is its own character to Backspace.
- `https:x` is no address (it needs the `//`).

**On Apple** (`crates/ffi/src/notes.rs`, and `NotesRules.swift` in the
`MonoplanCore` package, which is what the apps call; not the Kit, which the
iOS widget links without the core):

- A string is copied into Rust, 2 ms for 100 KB, and an editor asks several
  times a keystroke. So `NotesRules` sends only the lines a call is about
  and one either side, and shifts the answer. That it is the whole text's
  answer is tested over 20,000 random texts (`NotesRulesTests`): a rule that
  comes to read further than the next line fails there.
- A line read is kept by its characters, as on the web. Drawing and the
  pointer then cost no call.
- `run`'s answer says when the edit is only what a text view does of the key
  by itself (`as_is`). The Mac leaves those to the view, so typing is
  grouped for Undo as in any field. The web makes every edit itself and is
  not told.
- A keystroke in 2,000 formatted lines takes about 1 ms, as it did on the Swift.

### macOS, as built 2026-12-22

The rules are the core's, through `NotesRules` (above); the look is
`NotesLook.swift`; the view is `NotesField.swift`. `NotesDraft` and
`Engine.edit_notes` are as they were for plain text.

- **Marks** keep their characters and get glyphs of no width
  (`NotesLayoutManager`). The bullet, number or box of a list line is drawn
  in their place.
- **Keys.** Return continues a list and ends it on an empty line; ⇧Return
  is a bare line break. Backspace at the start of a nested list line
  outdents it, of any other list line or a heading makes it text, and then
  joins it to the line before. Tab / ⇧Tab nest. ⌘B, ⌘I, ⇧⌘X, ⇧⌘H, ⌘E
  toggle; ⌘K opens a box for the link's address (empty unlinks).
- **The `/` menu** (`NotesMenus.swift`)
  opens on a `/` at a line's start or after a space, filters on what
  follows, and sets the line's type. The Format menu has the same types and
  Text, which the `/` menu leaves out: a new line is text already, and
  Backspace at a line's start makes it so.
- **The format bar** (`NotesFormatBar` in `NotesMenus.swift`, built
  2026-12-24, tested in a never-shown window and not yet run in the app):
  the web's toolbar. Bold, italic, strikethrough, highlight, code and link
  over a selection's first line, or under its last when the page has no room
  above; a child panel that never takes the keyboard, so a press leaves the
  caret in the text. Not shown on a caret, while the pointer is still
  dragging the selection out, once the selection has scrolled out of sight,
  or while the window is not the key one. Link opens ⌘K's box.
- **Copy** is the Markdown, with HTML beside it when there is formatting. Part
  of a bold word is copied bold, and a selection from the start of a line's
  text on to another line takes that line's marks. **Paste** takes the text as Markdown; an address
  over a selection links it. HTML from other apps isn't converted yet.
- Only the lines that changed are drawn anew.

### Editing what is seen

`core/src/notes/cells.rs`. With the marks unseen, no edit may leave a
broken one, so an edit that touches formatting is made to a line's
characters with their styles, and the line is written back as Markdown.
Anything else goes in as typed.

- A mark never has a space inside its edge (Markdown would not read it): a
  space typed at the end of bold is written after the marks, and the bold
  goes on, taking the space in, with the next character.
- A span emptied is gone, marks and all. Return inside one closes it and
  opens it again on the next line.
- The caret stands against the character before it, so typing goes on in
  bold at its end; not in a link or code, which end there. ⌘B on a caret
  sets the style of what is typed next, and is forgotten once it moves.
- Marks are paired as CommonMark pairs them, so other apps read the same. A
  line written is read back, `_` and `__` tried where `*` and `**` would be
  read another way. Where nothing reads back (some overlaps inside a word)
  italic or bold is dropped rather than marks shown.
- Marks typed by hand work, and are shown until the closing one is typed.

### Web, as built 2026-12-22

CodeMirror 6 (`@codemirror/state`, `view`, `commands`) over the Phase 2
bridge. Behaves as the Mac does ("Keys", "The `/` menu", "Copy" above);
what is the web's own:

- **State** (`notesState.ts`, no DOM, tested as it is). The document is the
  Markdown. Every change goes through a transaction filter: one the
  browser made by itself (typing, a menu's delete, an autocorrection) is
  made again as a command of the core's rules, and a caret is put where it
  may stand. Text put on the far side of hidden marks counts as typed at
  the caret. `lineSeparator` is `\n`, so a `\r` is a character and offsets
  stay the core's.
- **View** (`NotesEditor.tsx`). Marks are replace decorations with nothing
  in them, a list line's prefix one with the bullet, number or box. Lines
  are read again only when their characters change. The caret and
  selection are the browser's.
- **IME.** The rules leave text alone while it is composed; once done it is
  made again as one typed command, so a space composed at the end of bold
  still lands outside the marks.
- **Keys.** ←, →, word moves and every form of Backspace / Delete are ours,
  stepping over marks. Tab outside a list moves on to the next field.
- **Toolbar.** Bold, italic, strikethrough, highlight, code and link over a
  selection (the Mac has it too, "The format bar" above). ⌘K's box takes
  its place.
- **Bare addresses** open on ⌘ / ⌥-click as they did in the plain field,
  drawn as text with a faint underline. The Mac has no such thing.
- **Undo** is CodeMirror's while the caret is in, and leaves changes made
  elsewhere; it is emptied when the caret leaves, and the store records
  the session as one step (§3).

The editor alone was driven in headless WebKit (typing, deleting, arrows,
clicks, clipboard, a scripted composition). Not checked: the task surface
with the editor in it, a real input method, Firefox and Chromium.

### Undo

Core's doc-wide `UndoManager` is the workspace undo (moves, lifecycle,
edits). Typing in a rich editor should not push keystroke groups into it,
and the editor's own undo needs to survive remote inserts. Rule: notes
commits carry origin `notes:<itemId>`; the workspace `UndoManager` gets
`add_exclude_origin_prefix("notes:")`; the editor's history module owns
text undo while the editor is open. This is the same scoping problem
tracked upstream as loro-dev/loro#981 (per-container undo); the origin
prefix is the workaround Loro itself suggests.

### Native clients (macOS, iOS; Android to come)

Researched 2026-09-08: no iOS or Android editor binding for `LoroText`
exists, official or community, and Lexical iOS has no collaboration
support at all, so native clients write through `monoplan-ffi` (uniffi)
as the web does through wasm.

**Plain text, built 2026-12-03** (compiled and unit-tested; not yet run
in either app). Not the web's delta bridge, because a native call is not
synchronous: a typed call is queued, runs on the engine loop and answers
later, and a remote edit can be applied in between. A delta of positions
worked out against the text the editor saw would land on a text that has
moved. So an editor sends two whole texts and the loop does the rest:

```
Engine.edit_notes(workspace, id, base, text, session) -> String
```

- `base` is the notes as the editor last had them from the engine,
  `text` what it holds now. On the loop (`crates/api/src/notes.rs`
  `edit`): the editor's change is `diff(base, text)`; if the notes no
  longer read `base`, the change made elsewhere is `diff(base, notes)`
  and the editor's delta is carried over it (`transform`, plain-text
  operational transform; at one position theirs stays first) before it
  goes to `Doc::apply_notes_delta`. Both edits are kept, and what
  reaches the doc is still a character delta under the `notes:` origin,
  so the CRDT merge with offline devices is unchanged. Diffs are by
  character (Myers, the `similar` crate, 100 ms budget), in UTF-16
  counts that never split a pair. The answer is the notes as the write
  left them.
- It is its own loop command (`HostCmd::EditNotes`,
  `LocalClient::edit_notes_blocking`), not a `Call`, because of undo: a
  notes commit is excluded from the doc's `UndoManager`, so the loop's
  history (`crates/api/src/undo.rs`) records it itself as a notes entry
  (`History::record_notes`: the notes before and after). The writes of
  one `session` (a number the app makes up per stretch of editing)
  extend one entry; a session that ends where it began leaves none.
  Undo / redo of the entry writes the one text over the other through
  the same `edit`, so what anyone typed since stays. This is the web
  store's notes step ("Undo consequence" above), on the loop.
- No CLI command, no `subscribe_notes` / `ItemNotesDelta` over the FFI:
  the apps reread on `changed` like every other field.

macOS (`NotesField.swift` in the item panel, state in the Kit's
`NotesDraft`): an `NSTextView` edited in place at the height of its
text. There is no commit: it writes 0.8 s after the typing stops, when
the caret leaves, when the panel turns to another item, and (blocking)
as the app quits. One write is under way at a time; the next goes from
the text the last one carried, so `base` is always something the engine
has had. Notes changed elsewhere are put into the view only while it
holds nothing unsent and no input method is composing, the caret carried
through the change; otherwise the next write merges and its answer is
shown. While the caret is in it, Undo is the text view's own (its own
`UndoManager`, emptied when its text is replaced and when the caret
leaves); after that, the session is one step of the engine's history.
Escape gives up the caret and shuts the panel, as from the title. A
binned item's notes are shown, not edited; a capture's make it an item
(2026-12-28).

iOS (`ItemNotesField.swift`; inline since 2026-12-06, an editor of its
own before): the notes are typed on the item's page, in a field that
grows with the text. No tick and no cancel: a drag on the page puts
the keyboard down. What was typed is
written when the caret leaves, when the page is left and when the app
leaves the foreground. `base` is the notes as they were when the caret
went in, so a remote edit made meanwhile merges at the write and shows
once the caret is out; nothing is streamed in under it.

Android is the same shape with `EditText` spans and `TextWatcher`.

### iOS, as built 2026-12-22

Compiled, and driven without a window under Mac Catalyst (keys, Undo,
styles, composing, ticks, links, writes); **not yet run on a phone**. The
view is `NotesTextView.swift`, the bar `NotesBar.swift`, the writing
`ItemNotesField.swift`. Behaves as the Mac does ("Keys", "Copy" above);
what is iOS's own:

- **The look is shared.** `NotesLook`, `NotesLayoutManager` and the marker
  geometry are in `apple/MonoplanNotes`, which both apps link, fonts and
  colours handed in. Over `MonoplanCore` alone, not the Kit: the Mac's
  package depends on it, and a package may not depend back. The Mac's tests
  cover it. Fonts here follow Dynamic Type.
- **The view** is TextKit 1, not scrolling, at the height of its text; it
  scrolls the page to its caret after an edit. A binned item uses the same
  view, read only. A capture's notes are still a plain field: they become
  these once there is an item.
- **Writing** is the Kit's `NotesDraft`, as on the Mac: after a pause, and
  when the caret leaves, the page is left or the app stops being active.
- **Edits.** `insertText` and `deleteBackward` are overridden, and
  `shouldChangeTextIn` takes what doesn't pass through them. `as_is` lets
  the view do it; anything else is `NotesRules.run`, made with
  `replace(_:withText:)`. The caret is moved to its place after UIKit tells
  of a selection.
- **Touch.** A tap on a box ticks it without raising the keyboard; a tap on
  a link opens it while the caret is out. Smart quotes and dashes are off.
- **The bar over the keyboard**, there being no Format menu: checklist,
  bullets, numbers, heading, outdent, indent, bold, italic, strikethrough,
  highlight, code, link (an alert asks for the address), and files (§5). No
  `/` menu.
- **A hardware keyboard** has the Mac's shortcuts, Tab / ⇧Tab and ⇧Return.
  An arrow key steps over marks; extending a selection over them takes a
  press for each hidden character.

**Tried on a phone, 2026-12-22**, in a throwaway debug screen
(`NotesTrial.swift`) with its own text. The user went through every step and
reported that all of it worked, but for the second way of making edits
(below). The event log was not kept, so what follows about the phone is what
was seen, not what UIKit called. The screen is deleted.

- With `replace(_:withText:)`, Undo and Redo went back and forth in order over
  Return in a list, a space at the end of bold and Backspace beside marks.
- With the text storage changed and the undo registered by hand, Undo stopped
  early. Not to be used.
- Autocorrection, inline predictions, dictation and a Japanese keyboard
  behaved beside hidden marks.
- So did the caret drag, the space-bar trackpad and the selection handles.
  Moving the caret after the selection changed, and answering
  `closestPosition(to:)` with only places it may stand, could not be told
  apart: the first, being less code, is the one built.
- A tap on a box ticked it without raising the keyboard.

From the same code run without a window under Mac Catalyst:

- **Undo and Redo ask `shouldChangeTextIn` too**, of the characters they put
  back. It must answer yes while the undo manager `isUndoing` or
  `isRedoing`; made into an edit of ours, the undo garbles the text.
- `replace(_:withText:)` made each edit one step, in order. A change to the
  text storage lost all the history before it, which is why Undo stopped
  early on the phone.
- A plain `UITextView` garbles its Undo when `insertText` comes while text is
  marked. Not seen with the phone's real keyboards.
- Text composed is made again as one typed command once it is done, as on
  the web, so a space composed at the end of bold lands outside the marks.

### What carries over from cooee

Cooee (`danielgormly/cooee`, not on disk any more; `../cooee` is gone) is
one `LoroDoc` per post with `loro-prosemirror` 0.4.3 (`LoroSyncPlugin` +
`LoroUndoPlugin`, no cursor plugin), a PM schema with `image` as a block
node holding a URL, S3 uploads referenced by id, a `contentJson` string
mirror so the server can read the doc, and snapshot-swap (`TAG_REPLACE`)
room initialisation.

Transfers: images by reference only; the mark expand table derived from
"inclusive" semantics; paste sanitisation as a whitelist DOM walk; the
warning that a whole-doc `UndoManager` swallows editor undo.

Does not transfer: per-post docs and the whole replace / epoch machinery
(single-doc here); server-side reads and the JSON mirror (E2EE server);
rebuilding the editor on snapshot import; loro-prosemirror itself (JS doc).

## 5. Files and images (Phase 4, on `attachments.md`)

Decided 2026-12-22. The core and its bindings built the same day ("The core,
as built" below), and file rows on the web, the Mac and iOS ("The web, as
built", "The Mac, as built", "iOS, as built"), none run in its app; images built 2026-12-24 ("Images, as built"), with a cache on the Mac and iOS. Replaces the `U+FFFC` and `image` attribute
sketch, which went with the Loro marks (§4). Bytes never enter the CRDT: a
file in the notes is a reference to an attachment (`attachments.md`).

**Written** as a line of its own:

| | |
|---|---|
| Image | `![name](file:<id>)` |
| Any other file | `[name](file:<id>)` |

- Only a whole line is a file; the same characters inside other text are not
  drawn as one. It is a block: drawn as the image or as a file row, selected
  and deleted whole. The rule is the core's (`core/src/notes/`).
- The name shown, the size, the type and the key come from the file's entry.
  The name in the text is for reading elsewhere and for a reference that no
  longer resolves; brackets and line breaks in it are replaced when written.
- **Resolved by id in the item's doc**, whichever item owns the file.
  `ItemView.files` holds only the item's own, so this needs a lookup by id in
  the core.

**Inserting.** `/file`, paste or drop. Upload first, reference second: the
editor shows a placeholder of its own, not in the text, and writes the line
once the entry is in the doc. A failed upload leaves no line. Online only.

**Removing the line** removes the reference and nothing else, so it undoes
like any edit. The file stays on the item. The item's files section, which
listed the files its notes do not name and held permanent removal, **was
removed from every client 2026-12-24** (below it is still described as
built): such a file is now seen only on the web's Files page
(`attachments.md` "Files page"), and no client offers to remove one for good
until that page, or something else, does.

**A file is a card** (decided 2026-12-24; the web built the same day and
tried in the browser by the user; the Mac the same day, `NotesFiles.swift`,
`NotesField.swift` and the caret's rules in `MonoplanNotes/NotesFileCaret.swift`,
tested in a never-shown window and not yet run in the app: the card 52 pt in a
56 pt line, the view's own caret made clear on a file's line, the caret after
the last file drawn by the view with a line's room added under the text; iOS
the same day, `NotesFiles.swift` and `NotesTextView.swift`, compiled and not
yet run on a phone: the card in a 56 pt line that grows with Dynamic Type,
the lists' file glyph for every kind, a tap anywhere on the card saving the
file (a picture's or a film's card asks first, Photos or Files, in a menu
from the card: the "…" at its end is gone), the caret given no size on a file's line and, after the last
file, moved by `caretRect` onto a line's room under the text). The
width of the line and two lines of text high: the glyph, then the name over
the size. It is selected whole: with the caret on its line the card is
outlined and no caret is shown. The caret then stands after the file (put
before it, it is moved after), so typing and Return go on under it; ← steps
off to the line before, → to the line after, and Backspace or Delete takes
the card out. A file that leads the notes keeps the place before it, to
write over it. A file that ends them has no line under it, and none is
added to the text: after it is a place of its own, drawn as a caret on a
blank line under the card, where typing makes the line; before it is the
card selected (what is typed then goes under it all the same), and
Backspace from after goes back onto the card. A click anywhere on the card saved the file until
2026-12-26; on the web it now selects the card, as it does a picture, and
the card's "…" menu saves it (§5 "Images, as built"). The core's rules
are unchanged.

**Images**

- One pasted or dropped into the notes is shrunk to at most 2048 px on the
  long edge before upload: JPEG, or PNG where it has transparency (WebP can't
  be written everywhere). One already small enough, or animated, goes as it
  is. "Upload file" always keeps the original.
- Its size in pixels is kept on the entry (`w`, `h`), so the space is held
  before the bytes arrive.
- Fetched when the item is opened. Decrypted bytes are held in memory for
  the session at most. **The Mac and iOS keep the sealed blob in a capped
  cache on the device** (decided 2026-12-24, reversing the "no cache" of
  2026-12-22 for pictures; `attachments.md` "Image cache"), so a picture
  seen before draws at once and offline. The web has no cache: every reload
  fetches. Offline and not cached, an image is its card.
- Only PNG, JPEG, GIF and WebP are drawn, told by the bytes and not by the
  entry's `mime`, which any member of a shared workspace can write. Anything
  else, SVG included, is a file row and is saved, never opened.

**Copies**

- Moving an item to another workspace takes the files its notes name along
  under the same ids, so its references hold; the workspace it left keeps its
  copies.
- A duplicate, or a line pasted into another item of the same workspace, names
  the same file, and holds for as long as the workspace has it: files have no
  owner item and are never collected (2026-12-26, `attachments.md` "Ownerless
  files"), so only deleting the file on the Files page makes the line
  unavailable.
- Pasted into another workspace, it is unavailable from the start.

**Order:** the core's rules and lookup; then the web, the Mac and iOS, file
rows first and images after.

**Images, as built 2026-12-24** (the web's unit-tested and not run in a
browser; the Mac's tested in a never-shown window and not run in the app;
iOS compiled and not run on a phone)

- **Which bytes are a picture** is the core's (`core/src/image.rs`:
  `image_kind`, `image_is_animated`; wasm `imageMime` / `imageIsAnimated`,
  the same two in the FFI). Any GIF counts as animated, a PNG with an `acTL`
  chunk before its pixels, a WebP whose header says so.
- **A line written as an image** (`![`) whose file the doc has is drawn as
  the picture once its bytes are here and are one. Until then its room is
  held where the entry has a size, shaded; with no size it is the card
  until the bytes arrive. Bytes that are no picture, or none to be had
  (offline and not cached), leave it the card, which still saves the file.
  A line written as a file's (`[`) is always a card and is never fetched to
  be drawn.
- **Drawn** at its own size (pixels as points), never wider than the line
  nor taller than 480, its corners a card's. A GIF is still on the Mac and
  iOS (its first frame) and moves on the web.
- **Selected whole**, as a card is: the caret after it, outlined. A click
  selects it and never saves it (a picture would be saved every time it was touched; a
  card was saved by one click, and on the web is selected by it too since
  2026-12-26). On the web a "…" button over
  its top right corner, shown while the pointer is on the picture, opens a
  menu (2026-12-26, not browser-checked): "Download" saves it (it was a
  double click) and "Delete" deletes the file for good, as the Files page
  does, after the same confirmation, and takes its line out as Backspace
  after it does (2026-12-26, not browser-checked; it took only the line
  before; Undo brings back the line and not the file, and a line of other
  notes naming the file stays, a card for a file that is gone). Backspace
  itself still takes only the line. A file's card has the same button at
  its end and the same menu (2026-12-26, not browser-checked); a click
  anywhere else on the card selects it and no longer saves the file. The
  Mac has the same since 2026-12-26 (tested in a never-shown window, not
  run in the app), but with no "…" (one was drawn on hover for a few hours
  the same day, and went: the Mac has the right click):
  a right click anywhere on the file opens the menu
  ("Download", and "Delete" unless the item is binned, after the Files
  page's confirmation; `NotesFiles.remove`), and a click selects a card as
  it does a picture; a picture's double click no longer saves it. On iOS a tap asked
  Photos or Files, as a picture's card did; since 2026-12-26 (compiled, not
  run on a phone) a press held on a picture or a card lifts it and
  opens its menu, the system's own (`UIContextMenuInteraction` on the row
  view; no "…", which with no pointer would stand on every picture all the
  time). The menu saves ("Save to Photos" and "Save to Files" for a picture or a
  film, "Save to Files" for anything else) and, unless the item is binned,
  has "Delete": asked first ("Delete this file for good?"), then the file
  for good and its line, written at once. A tap on either selects it and no
  longer saves. The card of a file the doc has takes its own touches for
  this: the page still scrolls under it, and a selection is not dragged
  out from it. VoiceOver has "Save" and "Delete" as actions of the notes.
- **Written as an image** when the file put in is a picture that is drawn,
  by its bytes and by the platform decoding it, whatever its name or type
  (it was by the type the platform reported). Its size is measured then, for
  "File" too, which keeps the original.
- **Shrunk** when pasted or dropped, and on iOS when picked from the photo
  library (Files keeps the original). On the Mac and iOS a picture of a kind
  that is not drawn (HEIC, TIFF) is then written as one that is, whatever
  its size, so a photo from the library is drawn and not a card.
- **The web** (`notesImages.ts`, `ImageWidget` in `notesFiles.ts`): shrunk
  on a canvas; the pictures of the session held in memory by file id, up to
  128 MB, the least recently drawn going first.
- **The Mac and iOS** share `MonoplanNotes/NotesImages.swift` (shrink with
  ImageIO off the main thread, decode to 2048 px at most, the session's
  decoded pictures) and `NotesFileBook.picture`. The look takes a line
  height per file (`NotesLook.lay(fileHeight:)`), laid again when a picture
  arrives and when the text's width changes. The Mac draws it in the text
  view (`NotesPicture.draw`); on iOS it is the row's view with the picture
  in place of the card.
- Not built: opening a picture large (Quick Look, a lightbox), animation on
  the Mac and iOS, a picture on a capture.

**The core, as built 2026-12-22**

- **A line** is `LineKind::File` with `Line.file` (`id`, `name`, `image`),
  all of it prefix. Nothing may stand beside it on the line, a space
  included, and a name with a bracket in it is not read. `file_line` writes
  one; `files(text)` lists the ids the notes name.
- **The caret** stands before or after a file, never in it. Typing or Return
  there goes on a line of its own.
- **Backspace after it, Delete before it** take the whole file. From the line
  beside it they take an empty line out, and otherwise only move the caret
  across: nothing joins a file, and the next press takes what is there.
- **A selection** that ends inside a file takes all of it. A line type set over
  several lines passes a file by.
- **Insert** is the `File` command: at the caret, the text around it split off,
  an empty line replaced.
- HTML copied has the file's name only.
- **By id:** `Doc::file`, wasm `fileById` (the web store's `file`),
  `Engine.file`. `attach_file` takes an image's size at every level.

**The web, as built 2026-12-22** (`notesFiles.ts`, `NotesEditor.tsx`; unit
tests only, not run in a browser)

- A file's line is drawn as the files section's row: icon, name, size. A click
  on the name saves it (until 2026-12-26: the card's "…" menu does now, and
  a click selects the card). One the doc doesn't hold says it is no longer
  available.
- Added from the `/` menu's "File", by paste or by drop. Text copied from a
  document app comes with a picture of itself, and is pasted as text. A file
  let go of outside the notes does nothing (the browser would have left the
  app to show it).
- **An upload** has a row under the line it was asked for on, and its file
  lands there, under the whole line: typing goes on meanwhile and is never
  split. A caret that hasn't moved goes on after the file. Several land in
  the order they came in, one uploaded after another. A failed one says why
  until dismissed.
- With another item opened before it is done, the file is attached to the one
  it was for and shows in its files section.
- On a capture, adding a file makes it an item.
- The files section lost its "Upload file" row with this: a file is added in
  the notes, on the web.
- A row is drawn again when the item's own files change or the notes do; one
  owned by another item can be out of date until then.

**The Mac, as built 2026-12-22** (`NotesFiles.swift`, `NotesField.swift`;
tested in a never-shown window, not run in the app). As the web, but for:

- **The row** is drawn by the text view over the line's own characters, which
  have no width but the last, a glyph as wide as the row
  (`NotesLook.fileHeight`). A click on the
  glyph or name saved into Downloads until 2026-12-26; the card's right-click
  menu does now (§5 "Images, as built"). A file of another item is looked up by
  `Engine.file`.
- **Added** from the `/` menu's "File" (the system's picker), by paste or by
  drop. A picture with no file behind it (a screenshot) goes up as
  `image.png`.
- **An upload's row** stands in space left under its line. One that fails
  after its item was left says so in the window's error line.
- The files section has moved under the notes and lost its "Upload file" row.
- **A binned item's** notes are drawn as any other's and can't be edited
  (they were shown as raw Markdown), so its files can still be saved.
- A file added to a capture's notes makes it an item, as text typed there
  does (2026-12-28, not run). Not built: VoiceOver actions for a row in the notes.

**iOS, as built 2026-12-22** (`NotesFiles.swift`, `NotesTextView.swift`;
compiled, and driven without a window under Mac Catalyst; not yet run on a
phone). As the Mac, whose lookup, uploads and row texts it shares
(`MonoplanNotes/NotesFiles.swift`), but for:

- **The row** is a view laid over the line, 44 pt at the standard text size. A
  tap on its glyph or name saved the file until 2026-12-26: a picture or a
  film into the photo library, anything else through the save sheet. The menu
  of a press held on it does now (§5 "Images, as built"), and a tap anywhere
  on the row selects it. VoiceOver has the saving as actions
  of the notes.
- **Added** from the upload button in the bar over the keyboard
  (photo library or Files), under the caret's line, or by paste. The
  page's "Upload file" pill is gone (2026-12-22).
- The files section has moved under the notes and lost its "Upload file" row
  and its uploads.
- Not built: dropping a file, and adding one to a capture (it has no such
  notes until it is an item).

## 6. Checklists

**Checklists in the notes replaced subtasks** (decided 2026-12-21, after
trying the checklist line; subtasks removed 2026-12-22, web not
browser-checked, the Apple apps compiled and not run). Checklists and files
are rare on an item and don't deserve a section of their own on every one;
in the notes they show only where used. It is one concept instead of two,
and a checklist can sit under a heading with prose around it.

- **Removed:** the subtasks field on every client, `Doc::add_subtask` and
  the rest, `ItemView.subtasks`, `AppEvent::ItemSubtasksChanged`, the wasm,
  api and FFI calls, `subtasks` in the export and the copy payload (an old
  export or copy that has it is read without it).
- **No conversion** (pre-launch): a doc's `items/<id>/subtasks` lists are
  left where they are, unread. Duplicate, export and a cross-doc move leave
  them behind.
- **The count.** A web row or card of an open item shows `done/total`,
  counted from its notes' checklist lines at any depth. A box with nothing
  after it is not counted. What counts is the core's rule (`notes::checks`,
  wasm `notesChecks`). No count on the Mac's or iOS's rows, as before.
- **Lost with subtasks:** their ids (so no assigning, promoting or
  timestamping one, none of it planned) and dragging to reorder. A line-move
  command (⌥↑ / ⌥↓) could stand in; not built.

Still vetoed: subtasks as full items (2026-08-27: an item under a parent
item, with its own lifecycle and place in the lenses, hides things too
well; design in git history, `df2e4fbc:spec/subtasks-plan.md`), and a
checklist's lines shown in lists (2026-11-18): the most a row carries is the
count. The subtasks field as it was is in git history too
(`42ddc29b:spec/subtasks.md`).

## 7. Order of work

| Phase | What | Days |
|---|---|---|
| 0 | Raise the `loro` floor (1.13, then 1.16.0), build wasm, run tests. **Done 2026-09-08.** | 0.25 |
| 1 | `notes` as mergeable `LoroText` (`text` stays a register), `update` diffing, content-clear (no key delete), classifier arm, schema v4 cutover, merge tests. **Done 2026-09-08.** | 1 |
| 2 | Delta bridge (`_utf16` inbound, shadow-string outbound), coalesced capture, dialog writes deltas, live remote edits under caret. **Done 2026-09-08.** | 1.5 |
| 3 | Markdown (§4). macOS and web **built 2026-12-22**; then the Mac onto the core's rules, then iOS | 3 |
| 4 | Files and images (§5), on attachments (`spec/attachments.md`, built first) | |

Phase 1 is worth doing alone: it removes the one CRDT failure users notice
(the dropped notes edit between phone and laptop when both were offline)
and is a prerequisite for sharing. It does not fix an open dialog being
overwritten by a live remote edit; that is Phase 2. Phases 3 and 4 are
product decisions and can wait.

## Open questions

- ~~Should `text` (the title) ever carry marks?~~ Settled: `text` stays a
  plain string register, so the row renderer never parses attributes.
- Line-format vocabulary: headers and lists yes; tables, embeds other than
  images, and nested lists no. Revisit if notes grow.
- Whether the CLI should print marks (Markdown-ish) or plain text.
  Settled by §4: the text is Markdown and is printed as it is.
- Attachment retention after item bin vs hard delete: settled in
  `attachments.md` (bin keeps, hard delete tombstones).
