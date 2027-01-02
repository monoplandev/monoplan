# Tags

Plan, not built. Decided 2027-01-02: tags have ids and belong to a
workspace. (The first draft of the same day made a tag its name, with no
registry; dropped for the Jira failure modes: no rename, no place for a
property, duplicates by spelling.) Open questions are at the end.

A tag is a named mark a workspace defines and any of its items can hold. A
list or board can hide or show items by tag. It exists so one list can hold
work that is in view and work that is not (pre-launch and post-launch),
without moving the second kind to another list.

## Scope

- A tag belongs to **one workspace** (one doc). Every list in the workspace
  uses the same tags; there is no per-list tag set and no list affinity in
  the data.
- Tags are doc content: every member of a shared workspace sees them and
  can create, rename and delete them. The server never sees them.
- Home ("Personal") has its own tags like any other workspace.
- Two workspaces' tags are unrelated, whatever their names. A view over
  several workspaces (the combined Inbox, Starred, Calendar) shows each
  item's tag names and never groups or filters by tag.

## Data

A root map, additive within the current schema version:

```
tags: LoroMap<TagId, LoroMap>
```

| Field | Type | Notes |
|---|---|---|
| `id` | string | same as the map key (the Item pattern). Generated as list ids are. |
| `name` | string | LWW register. Trimmed, inner whitespace runs collapsed to one space, 1..=40 chars, no `#` and no `,`. Kept as typed; compared without case. |
| `created_at` | i64 | unix millis (client clock). Picks between same-named tags where a name must mean one, below. |

Later fields (a colour) are additive on this map.

One optional field on Item:

| Field | Type | Notes |
|---|---|---|
| `tags` | `LoroMap<TagId, true>` | the item's tag set as a **mergeable child map**, created lazily by the first add (the `notes` pattern). Adding is a key insert, removing a key delete: two devices adding different tags both win; add vs remove of one tag is last-writer-wins on that key. Absent ≡ none. |

To probe before building: the core uses `ensure_mergeable_text` only. If
Loro has no mergeable child map, the fallback is flat keys on the item map,
`tag:<id>` = `true`, which merges per key the same way.

There is no order container: tags list by name everywhere.

### Projection

Readers never see the raw maps. A pure projection (`resolve_tags`, the
`resolve_list_parents` pattern) repairs what concurrent edits can leave, so
nothing is lost and nothing needs a sweep:

- **Dangling id.** An item key whose tag has no registry entry reads as
  absent. Nothing removes the key.
- **Malformed entry.** A registry entry whose name fails the rules reads as
  absent, and so do its item keys.

**Same name twice is two tags** (decided 2027-01-02). Two devices creating
`bug` offline make two ids, and after sync the workspace has two tags named
`bug`, each on the items it was put on. Nothing merges them and no view
hides one: the user sees both in the picker and the filter and renames or
deletes one. Deleting one untags its items; there is no merge. Where a name
has to pick one tag (a cross-doc move, import, the CLI), it is the earliest
`created_at`, then the smallest id.

### Mutations

Each is one commit and a no-op (no commit) when already so.

- `create_tag(name) -> TagId`: returns the tag of that name if this device
  already sees one, so duplicates come only from concurrent creates.
- `rename_tag(id, name)`: rejected when another tag this device sees holds
  the name.
- `delete_tag(id)`: deletes the registry entry. Items' keys are left and
  read as absent, so undo of the delete brings the tag back on every item
  that had it.
- `add_item_tag(item_id, tag_id)` / `remove_item_tag(item_id, tag_id)`.

At most 200 tags in a workspace, 20 on an item (rejected on write; on read
the first by name).

### Cross-doc move

`export_items` carries each item's tag **names**. `adopt_items` resolves
them in the destination by name, creating the ones it lacks, in the adopt's
own commit. The source's tags stay.

### Export / import

JSON export carries the registry (`tags: [{id, name, created_at}]`) and an
item's tag ids. Import into a doc that already has tags resolves by name,
as a cross-doc move does.

## Core and calls

- `Doc::tags() -> Vec<TagView>`: `{id, name, open_count}`, by name.
- `ItemView.tags: Vec<TagId>`, resolved, in name order.
- `AppEvent::TagsChanged` (the registry) and `ItemTagsChanged { item_id }`.
- Search: a tag's name is indexed with its items, and `#name` in a query
  matches only by tag.
- `monoplan_api::tags`: `tag_by_name(item, name)` (get or create, then add,
  one undo step), `set_tags` for a multi-select (one undo step), plus the
  mutations above. One `Engine` method each; wasm the same.
- CLI: `tag list | add <name> | rename <tag> <name> | rm <tag>`, where
  `<tag>` is a name or an id; `item set --tag <name>` (creates it if
  missing) / `--untag <name>`; `list show --tag <name>` /
  `--not-tag <name>`.

## Filter

A list (flat or board) has a tag filter: each of the workspace's tags is
one of **shown** (the default), **only**, **hidden**.

- With any tag on **only**, an item shows iff it holds one of those tags.
- An item holding a **hidden** tag never shows. Hidden wins over only.
- An untagged item shows unless some tag is on **only**.

So "hide `post-launch`" keeps new untagged captures in view, which
"only `launch`" would not.

- The filter is **per list, per device**, kept by tag id where lane hiding
  is. It is not in a doc and does not sync. An id with no resolved tag is
  dropped from it on read. Two tags of one name are two rows in it.
- A filtered list says so in its header, with the count of items left out,
  and the same control clears it. An item is never missing without the
  view saying why.
- Counts (sidebar, lane headers) stay unfiltered.
- A capture into a list with exactly one tag on **only** takes that tag, so
  the new item does not vanish on entry. Otherwise it takes none.
- A drag or ⌘↑ / ⌘↓ reorder in a filtered list moves the item among the
  rows in view; rows left out keep their place relative to their
  neighbours (the board's hidden-lane rule).
- Inbox, Starred, Calendar, Done, Assigned and the Bin show tags on rows
  and have no filter.

## Client contract

- **Row / card**: the item's tag names after the title, plain text in the
  secondary ink, no chip, no colour.
- **Item panel / page**: a "Tags" field below the list field: the tags
  held, each removable, and a text box that completes from the workspace's
  tags and adds on Return or a comma. A name not in use offers
  "Create '<name>'".
- **List header**: a filter control listing the workspace's tags with
  their counts in this list; a click cycles shown → only → hidden. The same
  menu renames and deletes a tag (delete asks first, naming the count of
  items that hold it).

First pass: core, api / FFI, CLI, and one client. The other clients show
tags on rows and in the item surface read-only until their turn.

## Not in the first pass

Colours; nested tags; a tags section in the sidebar; saved filters; a
filter on views other than a list; filter state that syncs; merging two
tags by hand; tags shared across workspaces.

## Open questions

1. Which client is first: the web or the Mac?
2. Is rename / delete in the filter menu enough, or do tags want a place in
   Settings? The menu is reachable only from a list.
