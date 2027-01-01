## Product Thesis

Monoplan is a low-friction, FOSS, single-human-user/small-team, E2EE, multi-device capture/clarify/organise tool for ideas, intents, goals, projects. It is flexible but built with particular regard to improving users' productivity & focus.

"What am I working on now" has two answers, and which one applies depends on the user's work mode, not on the product: **Starred** is a pick-and-choose shortlist (any item, dated or not), **Calendar** is the day planned out in time. A disciplined user in work mode plans much of their day, so Calendar is their "now" view; otherwise Starred is. Neither is the primary lens; build both as first-class.

Workflow: a reserved primary capture list ("Inbox", id `inbox`), any number of user-created lists (each viewable as a fixed Backlog/Live/Done board), and a bin. Items move between lists, transition through the lifecycle (Backlog, Live, Done, Binned), can be restored, and deleted.

## Architecture

- **Rust core** (`core/`) — Loro CRDT, E2EE, `Replica` (the per-doc sans-IO sync state machine). Compiles to native (CLI, server) and WASM (web) via `core/web/`.
- **Rust server** (`server/`) — sqlite-backed, ordered encrypted-blob store + auth + WS relay. The server is *dumb*: it cannot read op contents, cannot run a Loro doc, cannot validate semantics. Its job is auth, ordering, durability, its own version vector per doc (read from plaintext headers), rollup orchestration and compaction.
- **CLI** (`cli/`) — Monoplan CLI
- **Web** (`js/web/`, consuming `core/web/` wasm via `js/core/`) — browser client; multi-device proof spans CLI ↔ web.
- **iOS / Android / native macOS** — future clients

E2EE: password-derived KEK wraps a randomly-generated DEK. DEK encrypts every update blob. Server has no key. Recovery via a user-held recovery code (independent wrap of DEK) is implemented; server-assisted escrow (Vault-backed, opt-in) is future work.

Sync: WebSocket per device. Auth on upgrade. By Loro version vector, no server seq: every stored blob carries a plaintext header (which ops of which peers), the server keeps its own vector per doc and stores a push only if it extends exactly from where it stands on each peer, a pull is "here is what my doc holds". When a doc gathers enough update rows the server asks a connected client for a rollup (one blob for a vv range) and deletes the rows it covers; no acks, no horizon. A device whose local store went backwards is detected (the fork check), stops syncing that doc and says so.

Migrations: while pre-release, keep exactly one migration file per database (`001_init.sql`) and edit it in place — never add incremental or legacy-bridge migrations.

## Source of truth

- `spec/*.md` — the contract for what's being built. **Before implementing anything, read the relevant spec.**
- `architecture.md`, `auth.md`, `cli.md`, `data-model.md`, `encryption.md`, `storage.md`, `sync-protocol.md`, `testing.md`

## Specs

| File | Concern |
|---|---|
| [`spec/architecture.md`](spec/architecture.md) | Workspace layout, crate graph, server-is-dumb thesis |
| [`spec/encryption.md`](spec/encryption.md) | DEK / KEK / recovery code, wrap-states, password change |
| [`spec/crypto.md`](spec/crypto.md) | Cryptographic primitive inventory; companion to `encryption.md` |
| [`spec/auth.md`](spec/auth.md) | HTTP signup / login / recover, device register / revoke, token model |
| [`spec/admin.md`](spec/admin.md) | Operator-only JSON API, authentication, deployment exposure |
| [`spec/sync-protocol.md`](spec/sync-protocol.md) | Read before touching sync. Sync by Loro version vector: WS framing, headers, push / pull, the fork check, rollups and compaction; model in `spec/tla/` |
| [`spec/storage.md`](spec/storage.md) | Server sqlite schema (`doc_peers`, `updates`, `rollups`), indexes, compaction |
| [`spec/data-model.md`](spec/data-model.md) | Loro doc layout, Item / ListMeta, lifecycle semantics |
| [`spec/vv-wal-separation.md`](spec/vv-wal-separation.md) | Superseded in part 2026-12-08; the current device-store contract is `spec/local-storage.md` |
| [`spec/peer-id-plan.md`](spec/peer-id-plan.md) | Stable per-device Loro peer id: flock-leased slot pool, VV-width bound |
| [`spec/board.md`](spec/board.md) | Board view: fixed Backlog / Live / Done lanes driven by item lifecycle |
| [`spec/focus.md`](spec/focus.md) | Focus lens: curated single-tier list-by-reference, FocusRef grammar, auto-remove-on-Done |
| [`spec/calendar-plan.md`](spec/calendar-plan.md) | Plan (not built): `when` date/datetime register (the `deadline` beside it removed 2026-11-24), agenda + month grid lenses, floating-only with reserved zone suffix, no recurrence |
| [`spec/search.md`](spec/search.md) | Local search index + command palette query contract |
| [`spec/urls.md`](spec/urls.md) | Fragment URLs for items / lists / views, history rules, internal links |
| [`spec/cli.md`](spec/cli.md) | Commands, local key storage, device bootstrap UX |
| [`spec/sharing-plan.md`](spec/sharing-plan.md) | Multi-doc substrate and invites (sharing links) built; member removal / transfer / `DocClosed` not built |
| [`spec/notes-plan.md`](spec/notes-plan.md) | Plan (not built): `notes` / `text` as mergeable `LoroText`, wasm delta bridge, flat rich text, images by reference |
| [`spec/tui-plan.md`](spec/tui-plan.md) | CLI load-time assessment (measured) + offline compaction fixes + TUI host plan |
| [`spec/testing.md`](spec/testing.md) | Integration test pattern, CLI driver |

## Build & run

Root `package.json` is a Bun workspace (`js/*`) with thin script wrappers — there is no JS to build, the scripts just front cargo and the config generator:

- `bun run config` — render `local/server.toml` from `js/config/templates/` (see `js/config/README.md`); `local/` holds gitignored dev artifacts
- `bun run server` / `bun run cli` — `cargo run -p monoplan-server --` / `cargo run -p monoplan --` (debug build; faster compile, slower sync on real-sized docs). Pass flags after the script name (e.g. `bun run server -- --bind 0.0.0.0:8000`). `bun run cli:prod` for the release build when you need real sync perf.
- `bun run build` / `bun run test` / `bun run fmt` / `bun run lint` — cargo equivalents
- `bun run build:wasm` — `wasm-pack build core/`. Always use this from the workspace root; bare `cargo build --target wasm32-...` will try to build `server`/`cli` for wasm and fail.
- `bun run typecheck` — `tsc --noEmit -p js/config`

## Packaging the macOS app (direct distribution)

Manual for now; a `package-app.sh` is planned. Export from Xcode's Organizer with **Direct Distribution** once it says "Ready to distribute", then, in the export folder:

```sh
xcrun stapler validate Monoplan.app
spctl -a -vv -t exec Monoplan.app     # want: accepted, source=Notarized Developer ID
ditto -c -k --sequesterRsrc --keepParent Monoplan.app Monoplan.zip
```

- Use `ditto`, never plain `zip -r`, which can break the code signature.
- Staple before zipping: the ticket goes on the `.app`, a zip can't be stapled. If the app isn't notarised yet, zip it, `xcrun notarytool submit <zip> --keychain-profile <profile> --wait`, `xcrun stapler staple Monoplan.app`, then make a fresh zip to ship.
- Test the final zip by downloading it through a browser (so it is quarantined), unzipping in Finder and opening it.
