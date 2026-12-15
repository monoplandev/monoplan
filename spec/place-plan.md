# Place: plan

**Status: Phase 0 (core, CLI) and Phase 1 (web) built 2026-10-07; Phase 2
reuse (known places in core, CLI and web) built 2026-10-08.**
Adds an optional `place` register to items: a named place, optionally
pinned to coordinates. Events use it for "where it happens"; tasks use it
for "where it can be done". The two share one field because they share
one value; only the consumer differs.

Companion to `data-model.md` (the register), `cli.md` (the verb),
`events-plan.md` (events are the first consumer). Location-triggered
notifications are deliberately out of scope here; see "Deferred".

## Decisions in one screen

| Question | Decision |
|---|---|
| One field for events and tasks, or two? | **One, `place`.** An event's "where it happens" and a task's "where it can be done" differ in intent, not in data. The consumer decides what to do with it (show it, later: fence it), the way `when` is one register that `is_event` reads differently. |
| Why not `location`? | Taken: `location` is the atomic placement register (`"<list_id>:<placement_id>"`, `data-model.md`). |
| Shape | **One atomic plain `LoroValue` map** `{label, lat?, lon?, address?, ref?}`, set whole, the `lifecycle` pattern as a map rather than a list. A label and its coordinates can never tear under concurrent edit: two devices writing different places resolve to one of them, never a label from one with the coordinates of the other. |
| Is label-only a place? | **Yes.** "Dinner at Luigi's" needs nothing more. Coordinates are an optional pair (both or neither). |
| A registry of saved places? | **No** (matches the flat-tags call in `tags-not-projects`). Reuse comes from the places already on items, deduped by label and rounded coordinates and ranked by recency. The value is self-contained, so an item never dangles. Built 2026-10-08; see "Reuse". |
| Where do coordinates come from? | **A geocoder, search-as-you-type.** Tier order per client: a platform geocoder where one exists (MapKit on Apple, keyless), else a server-configured provider, else none (label only, pasted coordinates). The web client's first cut uses Komoot's public Photon instance directly from the browser; see "Geocoding". Mapbox was considered and dropped 2026-10-07: its default geocoding forbids storing results, permanent mode has no free tier, and a browser token is the wrong shape for a self-hosted tool. |
| Is the lookup E2EE? | **No, and the spec says so.** The query text goes to whoever runs the geocoder. The stored value is encrypted like every register. Nothing else about the item leaves the device. |
| Notifications | **Out of scope here** (decided 2026-10-07; arrival alerts built 2026-11-23 without a register, `place-alerts.md`). A later `trigger` register (arrive / leave) and on-device geofencing on mobile; the server never learns a location. The place value carries nothing notification-specific (no radius) until then. |
| Schema | **Additive within v4.** A new optional key on the item map; no new container, no version bump, no import step. |

## Field: `place`

```
place = {
  label:   string      // required; the user-facing name, trimmed, 1..=200 chars
  lat:     f64?        // WGS84 decimal degrees, -90..=90; set with `lon` or not at all
  lon:     f64?        // WGS84 decimal degrees, -180..=180
  address: string?     // display-only formatted address, trimmed, <=500 chars
  ref:     string?     // opaque provider hint, e.g. "osm:node/123"; nothing depends on it
}
```

- **Atomic.** Written as one plain map value on the item's `LoroMap`, never
  as a child container. Whole-value LWW.
- **Absent ≡ unset.** Clearing deletes the key.
- **Canonical on write.** `Place::normalized` trims every string, drops
  empty optionals, and rejects: an empty or over-long label; a lone `lat`
  or `lon`; a non-finite or out-of-range coordinate; an over-long detail.
  A rejected value returns `Invalid` and leaves the doc untouched.
- **Lenient on read.** A value that is not a well-formed place map (a
  stray write, a newer shape, a lone coordinate) reads as unset; an
  integer coordinate from a lax writer reads as a float. Export dumps
  carry `place` only when set; import drops a malformed one rather than
  failing.
- **`ref`** is a hint for re-resolving against the provider that produced
  the place. A provider going away loses nothing: label, coordinates and
  address stand on their own.

## Mutation and events

- `set_item_place(item_id, Option<&Place>)` — canonicalise, insert or
  delete, one commit, `ItemPlaceChanged { id, place }`.
- `ItemAdded` carries `place`. The full-resync, diff-translation and
  bulk-diff paths all emit `ItemPlaceChanged` on a change.
- Hashed into the logical fingerprint (label, coordinate bits, address,
  ref).
- wasm: `setItemPlace(itemId, placeJson?)` on `Doc` and `Replica`,
  JSON text in; `AppEventJs.place` is JSON text out; the workspace
  snapshot carries `place` as an object.

## Geocoding

A lookup turns typed text into a place with coordinates. It is the only
part of this feature that talks to anything outside the device, so it
is opt-in per action and never automatic.

**Web, first cut: Komoot's public Photon instance**
(`photon.komoot.io`, github.com/komoot/photon), called from the browser.
Photon is built for search-as-you-type from three characters; its public
instance asks for a reasonable rate, throttles extensive use, and gives no
availability guarantee. Public Nominatim was the first cut for a few hours
and was dropped because its usage policy forbids client-side autocomplete.
The client's shape:

- **Debounced on input.** A lookup fires 350 ms after the last keystroke
  once three characters are in and the text differs from the stored label.
  Each keystroke restarts the clock and abandons the lookup in flight.
- **Serialised with a gap.** Requests go through one queue with a minimum
  gap, so a burst drains politely rather than in parallel.
- **Results are cached** in memory by normalised query for the tab's
  life, so a repeated query never re-hits the service.
- **Language** is passed only when Photon indexes it (en, de, fr, it);
  anything else gets the default names.
- **Attribution.** The results popover carries "© OpenStreetMap
  contributors" (ODbL).
- **Location bias** (built 2026-10-07). Each request carries `lat`,
  `lon` and `zoom` so an ambiguous name ranks the nearby match first.
  The point comes from `locationBias.ts`: a geolocation fix if one is
  stored (zoom 12), else the principal city of the browser's reported
  time zone (zoom 9, a wider nudge). The fix is attempted when the place
  field takes focus (changed 2026-10-26 from once per boot: the
  permission prompt at launch read as aggressive, and it belongs beside
  the control it serves), fire-and-forget: the browser prompts the first
  time and remembers the answer per origin, a denial or timeout leaves
  things as they were, and a stored fix under an hour old skips the
  call. Fixes are rounded to
  two decimals (~1km) before storage (localStorage, not per account) or
  sending. The time zone table is `tz-coords.ts`, generated by
  `scripts/vendor-tz.ts` from IANA `zone.tab` plus `backward` links, so
  the alias names ICU-based browsers still report resolve too; `Etc/*`
  and `UTC` carry no point and give no bias.

Mapping a feature to a place: `label` is `properties.name`, falling back
to the first address part; `address` is the remaining parts
(house number + street, district, city, state, country) joined, with the
label's own part left out; `lat` / `lon` come from the GeoJSON point
(`[lon, lat]`) and are range-checked; `ref` is `osm:<node|way|relation>/<osm_id>`.

**Privacy.** The query text (what the user types into the place field)
and the bias point (a ~1km-rounded geolocation fix or the time zone's
city) are seen by Komoot and are not covered by E2EE. The Monoplan server sees
nothing: the browser calls Photon directly, so there is no proxy to log
it, and no key to protect.

**Later tiers** (not built): a server-configured provider behind a
proxy route, so self-hosters get one knob and the SaaS can run its own
Photon when the public instance's fair use runs out (a self-hosted Photon
is a jar plus an index; JVM-free options such as open-geocode or Airmail
are worth re-checking then); MapKit on Apple clients, keyless and
on-platform; a "use current location" button via the geolocation API
with no third party at all (the focus-time bias fix above already holds
the permission, so the button would reuse it). Precedence per client: platform, then
server-configured, then none.

## Reuse

The docs are the cache. Every pick is stored on an item, encrypted and
synced, so "the places I use" is a derived view, the same on every
device, with no registry and no per-device history to drift.

**Scope: the account, not the doc** (revised 2026-11-10; before, each
doc suggested only its own places). The view spans every doc the
client has open, Home and shared alike: a Gym geocoded in Personal is
offered on an item in a shared workspace and the other way round. It is
a local read, so nothing crosses docs until the user picks a row, at
which point the place is written to that item like any typed value;
other members of a shared doc see only what was picked. A doc that is
closed (left, removed, deleted) stops contributing. The web
geocoder cache (above) still spares the service a repeated query within
a tab; this is what spares the user the query at all.

**Core query.** `place_suggestions(docs, query, limit) ->
Vec<PlaceSuggestion { place, count, last_used }>` (`places.rs`), a
free function above `Doc` taking every open doc. A full scan per call,
not an index: distinct places are few, and the view is derived from the
`ItemView`s the docs already produce. It is built in two steps so the
web, whose docs live in separate wasm replicas, gets the identical
answer: `Doc::place_uses()` returns one doc's raw buckets (per folded
label and rounded coordinates, label-only uses kept apart, nothing
folded or ranked), and `merge_place_uses(uses, query, limit)` adds
buckets together, then folds, filters and ranks. Adding buckets is
associative, so merging per-doc uses equals one scan over every item;
merging per-doc *suggestions* would not, since each doc would already
have lent its label-only uses to its own newest coordinated bucket.
wasm: `placeUsesJson()` on `Doc` and `Replica`, and the module-level
`placeSuggestionsJson(uses[], query, limit)`, JSON in and out. There is
no per-doc suggestion query.

- **Which items count.** Everything not binned. Done items count: last
  week's done gym visit still makes "Gym" current. Archived lists count.
- **Recency.** A place's `last_used` is the newest, across its items, of
  `created_at`, `lifecycle_at` (the last state move, so a Done stamps it)
  and `when` read as UTC midnight (a floating stand-in good enough to
  rank by; a future `when` sorts first, since that place is being planned
  around). There is no `touched_at` on items; when one lands it joins
  this max.
- **Dedup.** Group by the folded label (the search tokenizer, so case,
  accents and punctuation never split one place), then by coordinates
  rounded to ~4 decimals (~10 m). Label-only uses fold into the most
  recent coordinated bucket of the same label and lend it their count
  and recency, so a CLI-typed "gym" and a geocoded "Gym" are one
  suggestion, the one with coordinates. Two "Office"s with different
  coordinates stay separate; the address tells them apart. Each bucket
  shows its most recently used value (casing, address, ref).
- **Order.** Newest use first, then most used, then label.
- **Query.** Every query token must prefix a token of the label or the
  address (`matches_name`), so "geo" finds a place at "1 George St".
  Empty matches all. Used by the web
  field's narrowing (the web calls `DocsLayer.placeSuggestions` once per
  popover open with an empty query and narrows the result with the same
  `matchesName`).

**Web field.** Two tiers in one popover, known rows (a small clock glyph
after the label) above lookup rows, ruled off when both show; the
OpenStreetMap credit only with lookup rows.

- Focusing the blank field lists the six most recent places. No network.
- Typing narrows the known places from the first character, no
  debounce, no three-character floor.
- From three characters the Photon lookup runs as before and lands under
  the known rows, minus any row that repeats a shown known place (same
  provider ref, or same rounded coordinates). The known row wins: it
  carries the label the user chose. The lookup's "No results" / "Lookup
  failed" notes show only when no known row is showing.
- The first row is always the text as typed (marked "As typed"): a
  label-only place, no lookup, no known coordinates. It reads as selected
  while the caret is in the input, and arrow down skips past it, since
  it is what Enter writes (revised 2026-10-15; before, Enter on text folding equal to a
  known place's label reused that place whole). A known place with the
  same label is a separate row with its coordinates; arrow down picks it.

**CLI.** (`monoplan places`, which listed the known places, was removed
2026-11-03 as unused; label resolution stays.) `item set <id> --place
<label>` with no `--at` / `--address` and a label that folds equal
to a known place's writes that place whole; `--new` writes the label as
given. Known means on an item of any workspace the daemon has open, not
only the `-w` one being written. So the CLI, which has no geocoder, still gets coordinates for
anything the web client has looked up once.

## Web

- **Field.** `PlaceField` in the task dialog, under the date band,
  with two faces (revised 2026-10-15). With a place set, the band shows
  the label as a link that opens the map in a new tab: the pin on
  openstreetmap.org when the place has coordinates, the map's search for
  the label when it has none. The blank run of the band beside the label
  starts an edit. The band is always in the dialog, a "Place" placeholder
  when unset (since 2026-10-15; before, it hid behind the "+" menu until
  set). While
  editing, the band is a text input holding the label: Enter or blur
  with a changed label writes a label-only place, always, so a new label
  never keeps the old coordinates, address or ref; emptying it clears.
  Typing lists, in order, the text as typed, the narrowed known places
  (see "Reuse"), and from three characters the debounced lookup's
  results; arrow down moves into them, and picking any row writes that
  place whole. The address is not shown under the field (it is the
  link's hover title); the agenda row's place label still carries it.
- **Badge.** None on list rows (the pin there was removed 2026-12-16:
  a bare glyph said nothing). Agenda rows carry the pin and label,
  address on hover.
- **Copy, paste, duplicate** carry the place with the item.
- Not indexed by search (same call as dates).

## CLI

- `monoplan item set <item_id> --place <label | -> [--coords <lat>,<lon>] [--address <text>] [--new-place]`
- `ls` / `agenda` / `focus` rows append ` at:<label>`; `--json` adds a
  `place` object when set.
- No lookup from the CLI. The CLI sets a label and, if the user has
  them, coordinates; a label naming a known place takes its coordinates
  (see "Reuse").

- `monoplan places [query]` lists the known places; `--items` lists
  the Open items at a place across every workspace (`spec/cli.md`).

## iOS map

Built 2026-11-14 (`apple/MonoplanIOS/Monoplan/PlacesMapView.swift`): a
Map page pushed from Home, reading `places --items --json`. One marker
per distinct coordinates; a sheet over the map (strip / half / full)
lists the pinned items nearest first, searchable, and opens an item's
page in place. Distance is from the phone's location (Core Location,
when-in-use, computed on the device, never sent) or, without
permission, from the middle of the map. Items whose place has no
coordinates are counted, not pinned. Map tiles come from Apple.

A filter button at the top right (built 2026-11-17, four ticks since
2026-12-02) is a menu of ticks: Open items, Closed items, Upcoming
events, Past events. Open items alone is the default, on every visit.
The first two cover the items that are not events, by state: Closed is
Done and Cancelled (never the binned). The last two cover the events,
by date whatever their state: Upcoming is today or after, Past is gone
by (the whole span ended before today, the agenda's rule). The Done and
Cancelled come from `places --items --closed`
(`Engine.placed_items(closed)`), read whenever a tick other than Open
items is set; the page sorts the rows into the four kinds, the engine
call does not. A Done or Cancelled row's text is struck through, a
gone-by event's is only muted, and a marker with nothing open or
upcoming at it is grey. While the ticks are not the default, the
button shows the count of ticks set beside its glyph, tinted (Done's
and the Calendar's trigger, the Mac's `FilterArt`).

Not built: narrowing the list to the visible region, ticking from the
list.

## Deferred, with their extension points

- **Server-configured provider.** A `geocoder` section in `server.toml`
  and a proxy route; the web client's `searchPlaces` gets a provider
  behind it. The place shape is provider-neutral already.
- **Platform geocoder** on Apple clients: MapKit's local search
  completer; `ref` would carry an `apple:` hint.
- **Current location** via `navigator.geolocation` / Core Location: a
  label-only place gains coordinates with no third party.
- **Notifications.** Built on iOS 2026-11-23 as a device setting:
  `place-alerts.md`. Per task and per account since 2026-12-03, in
  Home's `place_alerts` map, not on the place value. Still deferred: leave alerts
  and a `radius_m` field, both additive.
- **Calendar placement by place** (a "where" grouping) is not planned.

## Testing

- Core: set / clear / canonicalise; rejection table; malformed raw
  values read as unset; export / import; two-peer convergence with
  concurrent writes resolving to one whole value. Suggestions
  (`places.rs`): `when` to millis, ranking by newest use then count,
  label folding, label-only folding into the coordinated bucket,
  distinct coordinates kept apart, bin skipped, query on label or
  address; merged per-doc uses equal one scan over every item; a
  doc-level check through `set_item_place` / `set_item_when`.
- CLI: `parse_coords`; `known_place` needs a whole-label match; a label
  resolves against a place in another open doc.
- Web: `photonToPlace` mapping; clip round-trip; store event handling
  via the wasm doc test; `placeUsesJson` / `placeSuggestionsJson` round
  trip, one doc and two; `DocsLayer.placeSuggestions` across two docs
  (`docs.test.ts`); the field's narrowing and lookup dedup
  (`placeSuggest.test.ts`).

## Phases

- **Phase 0 (core, CLI)** — built 2026-10-07.
- **Phase 1 (web)** — built 2026-10-07: field, Photon lookup, badge,
  clip.
- **Phase 2** — reuse of known places built 2026-10-08 (core query, CLI
  label resolution, web two-tier field; the CLI `places` listing was
  removed 2026-11-03). Current location
  still open.
- **Phase 3** — server-configured provider; platform geocoder on native
  clients.
