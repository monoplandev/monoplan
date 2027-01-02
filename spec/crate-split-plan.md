# Crate split plan

Built 2027-01-02, all four stages (decided the same day; the Apple apps
not yet run on it). Split the `cli` crate into the three things it
held, so that the Apple bindings stop depending on "the CLI" and the
pure layer can later be shared with the web.

Each stage below is one sitting: it compiles, passes the tests and is
committed by the user before the next starts. A stage is a refactor
and nothing else: no behaviour change, no wire change, no schema
change, no new feature.

## Why

`cli/` (19.4k lines, one crate, lib `monoplan_cli`) holds three layers:

| Layer | Where today | Needed by |
|---|---|---|
| Typed calls and rules over `&Doc`, returning rows | `api/`, `workspace.rs`, `repeat.rs`, and rules buried in `commands/{focus,agenda,done,items}.rs` | CLI, Apple, later the web |
| Engine / host: the WebSocket, sqlite, the loop, files, keys, account flows | `sync.rs`, `daemon.rs`, `files.rs`, `image_cache.rs`, `storage.rs`, `net.rs`, `config.rs`, `keystore.rs`, `keychain.rs`, `bootstrap.rs`, `undo.rs`, `api/sharing.rs`, parts of `commands/{signup,login,logout,delete_account}.rs` | CLI, Apple |
| Terminal: clap, rendering, prompts, the Unix socket, launchd | `commands/`, `client.rs`, `service.rs`, `ipc.rs`, `main.rs`, parts of `daemon.rs` | CLI only |

`core/ffi` depends on the whole crate, so every Apple slice compiles
clap and dialoguer, a command edit invalidates the XCFramework, and the
directory name (`core/ffi`) contradicts the graph (it sits on `cli`,
not `core`).

The layers are also tangled inside the crate:

- `api` imports upward from `commands`: `focus::{Lens, resolve_all}`,
  the agenda rules (`agenda::{AgendaDay, Source, build_agenda_from,
  build_agenda_spread, attention_count, event_days,
  REPEAT_DAYS_AHEAD}`), `done::select_done`, `items::known_place`.
  Those command files import `api` back: a cycle.
- `ipc::Request::Doc` carries `commands::DocCmd` (clap types), and the
  host loop calls `commands::run_doc`.
- `daemon.rs` holds the host loop, the socket server and the `monoplan
  daemon` command (clap, `service::`, `client::stop_if_running`) in one
  file.
- `bootstrap.rs` calls `client::claim`, which stops a running host over
  the socket.
- `monoplan-ffi` reaches into `commands::signup::Outcome` and
  `commands::login::account_exists`.
- `monoplan-server` lists `monoplan-core` under `[dependencies]` and
  uses it only in `server/tests/`.

## Target

```
protocol ← core ← api ← engine ← cli   (bin `monoplan`: commands, socket, daemon role)
                │          ↑   ← ffi   (Apple staticlib, in-process, no socket)
                │   storage-sqlite
                └ core/web             (wasm; unchanged by this plan)
```

| Crate | Dir | Lib name | Holds |
|---|---|---|---|
| `monoplan-api` | `crates/api` | `monoplan_api` | The typed calls, row types, `Ctx`, `Lens`, the agenda / done / place rules, `workspace` (the pure half), `repeat`, `undo`. Pure: no tokio, no sqlite, no network, no filesystem. The optional `uniffi` feature and `setup_scaffolding!()` live here |
| `monoplan-engine` | `crates/engine` | `monoplan_engine` | The IO shell: `sync`, the host loop and `LocalClient`, `files`, `image_cache`, `storage`, `net`, `config`, `keystore`, `keychain`, `bootstrap`, `sharing`, the account flows with no prompts, `SyncStatus` / `WatchEvent` / `build_id`, the `note!` macro |
| `monoplan` | `cli` | `monoplan_cli` | clap, `commands/`, rendering, prompts, the socket (`ipc.rs` framing and wire enums, bind / accept / serve, `client.rs`), `service.rs`, the `daemon` command |
| `monoplan-ffi` | `crates/ffi` | `monoplan_ffi` | As today, on `monoplan-engine` and `monoplan-api` instead of `monoplan` |

One binary stays: `monoplan daemon` is a role of the CLI binary, as
`spec/daemon-plan.md` decided. No `monopland`.

Names are the plan's proposal; the user may rename before stage 2
(`monoplan-api` keeps the word the specs already use for this layer and
the module paths below it).

## Not in this plan

- Exporting `monoplan-api` through `core/web` and deleting the web's
  TypeScript twins (`reorder.ts`, `listTree.ts`, `repeat.ts`, day
  grouping). This plan makes that a dependency flip; doing it is
  per-lens work later.
- chrono versus jiff. `api` keeps chrono for now.
- Any change to the socket's wire shape, the sync protocol, storage or
  the Swift surface (type and method names stay; only the generated
  file `monoplan_cli.swift` becomes `monoplan_api.swift`).
- Splitting `core/src/doc.rs`.

## Rules for every stage

- Read `CLAUDE.md` first. Work in the checkout, no worktree, no
  commits: leave the tree for the user to review.
- Moves before edits: move a file or an item whole, fix its imports,
  and change nothing else in it. Keep doc comments; fix the paths they
  name.
- No re-export shims left behind (`pub use` of a moved item from its
  old place) once the stage ends; callers name the new path.
- Tests move with the code they test.
- Verify before finishing:
  - `cargo build --workspace --exclude monoplan-core-web`
  - `cargo test --workspace --exclude monoplan-core-web`
  - `bun run lint`, `bun run fmt`
  - from stage 2 on, the Apple half: `apple/build-xcframework.sh mac`
    (see `apple/README.md`; never `build-sim.sh`), then build
    `apple/MonoplanCore` and run its tests as the README says.
- Report what was verified and what was not (the Apple apps cannot be
  run from a session; say so).

## Stage 1: break the cycle inside `cli`

No new crate. After this stage nothing under `cli/src/api/`,
`workspace.rs`, `repeat.rs` or `undo.rs` imports `crate::commands`, and
none of them imports an IO module.

1. **`Lens`.** Move `Lens` and its impl, `StarredRow` and
   `resolve_all` from `commands/focus.rs` into `api/` (`api/lens.rs`;
   `resolve_all` may sit in `api/starred.rs`, its one caller). Their
   tests go with them. `commands/focus.rs` keeps `FocusArgs`,
   `FocusCmd`, `run`, `show`, `add`, `rm`, `one_based_to_index`.
   `daemon.rs` (`with_ctx`) and every `api/*` test then name
   `crate::api::Lens`.
2. **Agenda rules.** Move everything in `commands/agenda.rs` that is
   not the command into `api/agenda_rules.rs` (or fold into
   `api/agenda.rs` if it reads better): `AgendaRow`, `Source`,
   `AgendaDay`, `build_agenda`, `build_agenda_from`,
   `build_agenda_spread`, `REPEAT_DAYS_AHEAD`, `occurrence_rows`,
   `add_days`, `place_agenda`, `day_band`, `when_end_day`, `next_day`,
   `prev_day`, `day_count`, `attention_count`, `event_days`, and their
   tests. `commands/agenda.rs` keeps `AgendaArgs`, `run`, `doc_tag`,
   `print_agenda`, `tone_label`, `is_zero` (check each helper's callers
   and put it where they are).
3. **`select_done`** from `commands/done.rs` to `api/done.rs`;
   **`known_place`** (and `fold_label` if only it uses it) from
   `commands/items.rs` to `api/places.rs` or `api/items.rs`.
4. **`workspace.rs`.** Split: `Candidate`, `WorkspaceError`, `resolve`,
   `label`, `HOME_LABEL` are pure and stay; `resolve_offline` (takes
   `SqliteStorage`, `Secrets`, `Account`) moves to the engine side
   (`storage.rs` or `sync.rs`, next to its caller).
5. **`api/sharing.rs`** is async network code over a `Profile`, not a
   call over `Ctx`. Move it out of `api/` to `cli/src/sharing.rs`. Its
   row types (the ones with uniffi derives) stay in `api/` as plain
   data (`api/sharing.rs` keeps the records only) so that the engine
   crate needs no uniffi of its own. Same for the two uniffi records in
   `files.rs` (lines 136 and 145, `StorageUsage` among them): move the
   records to `api/files.rs`.
6. **`clean_file_name`** from `files.rs` to `api/files.rs`.
7. **"Today" as a parameter.** `api/agenda.rs` (five sites),
   `api/reminders.rs` (one) and `repeat.rs` (one) fall back to
   `chrono::Local::now()`. Where the fallback is for a `None` argument,
   keep the public signatures and resolve "now" at the outermost `api`
   entry in one helper (`api::today()` / `api::now_local()`), so there
   is one place to replace when this layer is built for wasm. Do not
   change what any caller passes.
8. Check `undo.rs` still imports only `api` and `monoplan_core`.

Result: `grep -rn "crate::commands\|crate::\(net\|files\|storage\|config\|keystore\|sync\|daemon\|ipc\|bootstrap\|client\|image_cache\)" cli/src/api cli/src/workspace.rs cli/src/repeat.rs cli/src/undo.rs`
prints nothing outside comments.

## Stage 2: extract `monoplan-api`

1. Create `crates/api` (`monoplan-api`, lib `monoplan_api`), add it to
   the workspace members. Dependencies: `monoplan-core`,
   `monoplan-protocol` (one use), `serde`, `serde_json`, `anyhow`,
   `thiserror` if `ApiError` uses it, `chrono`, `similar`, `uniffi`
   optional behind a `uniffi` feature; `uuid` as a dev-dependency if
   only tests use it. Nothing else: if a module wants tokio, rusqlite,
   reqwest or `dirs`, it is in the wrong crate.
2. Move `cli/src/api/**` to `crates/api/src/` with the module tree
   flattened one level (`monoplan_cli::api::moves` becomes
   `monoplan_api::moves`; `api/mod.rs` becomes `lib.rs`). Move
   `workspace.rs`, `repeat.rs`, `undo.rs` in beside them.
3. Move `uniffi::setup_scaffolding!()` and the `uniffi` feature from
   `cli` to `monoplan-api`; drop both from `cli/Cargo.toml`.
   `core/ffi/Cargo.toml` turns the feature on on `monoplan-api`.
4. `cli` depends on `monoplan-api`; replace `crate::api::` and
   `monoplan_cli::api::` everywhere (`cli/src`, `cli/tests`,
   `core/ffi/src`).
5. Apple: the generated file is now `monoplan_api.swift` (with
   `monoplan_apiFFI.h` / `.modulemap`). `apple/build-xcframework.sh`
   globs, so only its comment changes; it already deletes generated
   files that are no longer produced. Fix the comments that name
   `monoplan_cli` in `apple/MonoplanCore/Sources/MonoplanCore/MonoplanCore.swift`,
   `Attachments.swift` and `Tests/MonoplanCoreTests/EngineTests.swift`.
   Check nothing in the Xcode projects names the generated file
   (`grep -rn monoplan_cli apple`).

## Stage 3: extract `monoplan-engine`

The design work is in the four upward edges; do them inside `cli`
first, then move files.

1. **The host loop stops knowing commands.** `Request::Doc` is handled
   on the loop by `run_doc` between `history.before` / `record` and
   `after_doc_work`, which is exactly what `on_call` does for a
   `HostCmd::Call`. So: the socket's connection task (`serve_conn`)
   turns a `Request::Doc { workspace, cmd }` into
   `LocalClient::call(workspace, |cx| run_doc(cmd, cx, &mut buf))` and
   builds `Reply::Output` with `client.sync_status()` afterwards. Keep
   the `spans_workspaces` refusal where the request is turned into the
   call. The loop's `on_request` loses its `Doc` arm.
2. **The loop's own requests become an engine enum.** What is left of
   `on_request` (`Sync`, `Reconnect`, `Account`, `CreateWorkspace`,
   `DeleteWorkspace`, `Shutdown`) takes an engine-level request /
   reply pair with no clap type in it. The socket's `Request` / `Reply`
   in `ipc.rs` keep their serde shape and map onto it; `Hello` and
   `Watch` are already answered at the connection. `monoplan-ffi` uses
   the engine pair where it uses `ipc::{Request, Reply}` today (lines
   near 581-660 and 1898-1950 of `core/ffi/src/lib.rs`).
   `SyncStatus`, `WatchEvent`, `forked_notice`, `build_id` move from
   `ipc.rs` to the engine side.
3. **Split `daemon.rs`.** Engine side (`host.rs`): the lock
   (`DaemonLock`, `try_acquire`, `is_running`), `DaemonStatus`,
   `DaemonHandle`, `Started`, `start` / `start_with`, `Serving`,
   `LocalClient`, `SessionInfo` / `SessionDoc`, `HostCmd`, `CallFn`,
   `spawn`, `handshake`, `Host`, `open_docs`, the log trimming. CLI
   side (`commands/daemon.rs` or `cli/src/daemon.rs`): `DaemonArgs`,
   `DaemonSub`, `run`, `stop`, `status`, `ready_line`, `bind`,
   `accept_loop`, `peer_is_us`, `serve_conn`, `wait_for_signal` if only
   `run` uses it. `start_with`'s `serve_socket` flag goes: the engine
   never binds; the CLI's `daemon run` binds and serves over a
   `LocalClient`.
4. **`claim`.** `client::claim` waits for `engine.lock`, stopping a
   running host over the socket. `bootstrap.rs` and the account flows
   need the lock but must not know the socket. Give the engine a
   `claim` that takes the "stop whoever hosts this profile" step as an
   argument (a closure or a small trait); the CLI passes its socket
   stopper, `monoplan-ffi` passes a no-op (an app profile has no
   socket: today's attempt to connect there fails and is ignored;
   confirm that reading of `stop_if_running` before relying on it).
5. **Account flows.** Move the halves with no prompt out of
   `commands/`: `signup::{Credentials, Outcome, signup}`,
   `login::{Credentials, Outcome, account_exists, login}`,
   `logout::{Revocation, logout, logout_local}`,
   `delete_account::delete_account`, into the engine side
   (`account.rs` or one module per flow). `recover.rs` and
   `password.rs` mix dialoguer with `net::Client` calls: leave them in
   `commands/` unless a prompt-free half falls out without rewriting.
6. **Move.** Create `crates/engine` (`monoplan-engine`). Move `sync.rs`,
   the host half of `daemon.rs`, `files.rs`, `image_cache.rs`,
   `storage.rs`, `net.rs`, `config.rs`, `keystore.rs`, `keychain.rs`,
   `bootstrap.rs`, `sharing.rs`, the account flows, the `note!` macro.
   Dependencies move with them (`tokio`, `reqwest`, `tokio-tungstenite`,
   `rusqlite`, `monoplan-storage-sqlite`, `security-framework`, `dirs`,
   `gethostname`, `libc`, …); `clap` and `dialoguer` stay in `cli` and
   must not appear in `crates/engine/Cargo.toml`. `cli/tests/` stay
   with the CLI (they drive the binary and the daemon); a test that
   only exercises engine internals may move to `crates/engine/tests`.
7. **FFI.** `git mv core/ffi crates/ffi`; depend on `monoplan-engine`
   and `monoplan-api` (with `uniffi`), not `monoplan`. Update the
   workspace members, the comments in the root `Cargo.toml` that say
   "`core/ffi` embeds the CLI", `apple/build-xcframework.sh` (comments
   only; it builds by package name), `apple/README.md`.

Check: `cargo tree -p monoplan-ffi | grep -E "clap|dialoguer"` prints
nothing.

Built 2027-01-02. Where it differs from the steps above:

- `claim` and the account flows take a `HostControl` (`host.rs`), not a
  closure: besides "ask the host to stop" it carries `before_wipe`,
  because sign-out also removes the CLI's login agent (`service.rs`),
  an upward edge the list above missed. The CLI passes
  `client::SocketControl`, the FFI `NoHostControl`. So an app's sign-out
  no longer removes the CLI's login agent, which belongs to another
  profile since 2026-11-15.
- `DaemonHandle` and `spawn` are on the CLI side (`cli/src/daemon.rs`):
  the tests that use them drive the socket.
- The daemon takes the lock, binds, then calls `host::boot`, so a client
  arriving during a slow boot still waits on the socket.
  `Serving::at_exit` removes the socket file while the lock is held.
- `cli/tests/daemon.rs` changed where it sent the socket's `Request`
  through a `LocalClient`: it calls `daemon::answer`, what a connection
  calls. The device store's `migrations/` moved with `storage.rs`.

## Stage 4: housekeeping

1. `server/Cargo.toml`: `monoplan-core` to `[dev-dependencies]`.
2. `spec/architecture.md` "Crate layout": the real tree (`crates/api`,
   `crates/engine`, `crates/ffi`, `crates/storage-sqlite`), and the
   Vocabulary table's `cli::sync::Engine` / `cli/src/daemon.rs` paths.
   "Future native clients: the same `core` crate exposed over UniFFI"
   is not what was built: say the engine crate is.
3. Path sweep: `CLAUDE.md` and `spec/*.md` name `cli/src/api/…`,
   `cli/src/repeat.rs`, `cli/src/files.rs`, `cli/src/image_cache.rs`,
   `cli/src/daemon.rs`, `core/ffi/src/notes.rs`, `api::…`. Replace
   paths; leave dated history sentences as they are apart from the
   path. `spec/swift-bindings-plan.md`'s open question ("whether the
   typed layer later moves out of the cli crate") is answered: point it
   here.
4. `CLAUDE.md` "Architecture": one line each for the api and engine
   crates; this file's row in the spec table says built and when.
5. The user runs the Mac app and the iOS app once.

Steps 1 to 4 done 2027-01-02. The sweep skipped `focus-plan.md`,
`swift-ffi-plan.md` and `mac-window-plan.md`: they are records of code
that was deleted before the split, so the paths they name never moved.

## Risks

- **uniffi across three crates** (`api` records, exported from `ffi`,
  with `engine` between them carrying none). `swift-bindings-plan.md`
  probed two crates deep and shipped three (`core` → `cli` → `ffi`);
  this keeps records in one crate, as today. If a record has to stay
  in the engine after all, the engine gets its own `uniffi` feature and
  scaffolding and a third generated file appears; the build script
  already concatenates any number of modulemaps.
- **Durability ordering on the loop.** Stage 3 step 1 routes doc
  commands through `on_call`. The reply must still be sent only after
  `after_doc_work` (what the call committed is durable first); `on_call`
  already runs the answer thunk after it. `cli/tests/daemon.rs` covers
  this path: it must pass unchanged.
- **Apple builds cannot be run here.** Each stage from 2 on has to
  leave `build-xcframework.sh mac` and the `MonoplanCore` tests green;
  the apps themselves are the user's check at the end.
- **Spec path churn.** Do the sweep once, in stage 4, not per stage.
