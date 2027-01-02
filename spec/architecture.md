# Architecture

## Crate layout

```
Cargo.toml         workspace root
crates/
  protocol/        shared wire types (serde; JSON on HTTP, rmp-serde on WS)
  storage-sqlite/  the native device store behind `core::LocalStorage`
  api/             the typed calls and rules over open docs, and the row types they return. Pure: no IO
  engine/          the IO shell: WebSocket, sqlite, keys, files, account flows, the host loop
  ffi/             uniffi staticlib for the Apple apps, over engine + api (excluded from default-members)
core/              rust lib — loro, e2ee, replica (per-doc sync). native + wasm targets.
core/web/          wasm-bindgen surface (excluded from default-members)
server/            rust bin — http + ws, sqlite-backed, dumb relay
cli/               rust bin — clap, rendering, prompts, the Unix socket and the daemon role; integration test surface
tools/
  uniffi-bindgen/  generates the Swift bindings (host only)
```

```
protocol ← core ← api ← engine ← cli   (bin `monoplan`)
             │            ↑    ← ffi   (Apple staticlib, in-process, no socket)
             │     storage-sqlite
             └ core/web                (wasm)
```

`server` depends on `protocol` alone; `core` is a dev-dependency there, for its tests. Two rules keep the graph honest (`crate-split-plan.md`, built 2027-01-02): `api` takes no tokio, sqlite, network or filesystem, and `engine` knows no command, prompt or socket.

Single workspace. Always invoke wasm builds as `wasm-pack build core/` (never bare `cargo build --target wasm32-...` at root, which would try to build server/cli for wasm and choke).

**Split plan:** when `crates/protocol/` reaches a stable enough shape, extract `core/` + `crates/protocol/` into a separate FOSS repo; `server/` consumes via git submodule + path dep. Defer until then — the workspace's atomic cross-crate refactor benefits dominate during high-churn early development.

## Build targets

- `core` builds for: native (linux/mac/windows) and `wasm32-unknown-unknown`.
- WASM build via `wasm-pack`; web bindings live in `core/web/`.
- `server` and `cli` are native-only.

## Vocabulary

Four words, one meaning each. Use them this way in code, specs and UI.

| Name | What it is | Count |
|---|---|---|
| `Doc` | Plaintext Loro state and the domain rules (`core/src/doc.rs`). Knows nothing about crypto, storage or network. | one per replica |
| `Replica` | This device's copy of one doc plus what keeps it converged: the `Doc`, the DEK, `LocalStorage`, what it believes the server holds, the fork-check chain and the push / pull state machine (`core/src/sync.rs`). Sans-IO. A mirror (`spec/mac-window-plan.md`) is a replica too, fed by an engine instead of the server. | one per open doc, plus mirrors |
| Engine | What owns the IO for a profile: the one WebSocket, the storage handle, and N replicas it routes frames to by `doc_id`. Defined by what it owns, not by a type: `monoplan_engine::sync::Engine` on native, `monoplan-ffi::Engine` as the Apple handle to it, and `SyncBridge` + `createWorkspaceRuntime` on web. | one per profile |
| host | An engine that also serves local clients and holds `engine.lock`: the `monoplan daemon` loop (`crates/engine/src/host.rs` `Host`) and the Mac app running that loop in-process. Also still the ordinary word for URL hosts. | CLI daemon, Mac app |

The server sits outside all of this: it sees a doc id, a plaintext header (which ops of which Loro peers a blob holds, `sync-protocol.md` §Vocabulary) and ciphertext, and nothing else.

## Cross-platform client boundary

Monoplan's sync protocol state machine lives in shared Rust, not reimplemented per client. The shared `core::sync::Replica` is **sans-IO**:

- it owns protocol state, doc application, encryption framing, and push / pull sequencing
- it does **not** own the socket, timers, reconnect policy, auth transport, or debounce policy
- callers feed transport events in (`handle_connected`, inbound frame bytes, disconnects, timeouts) and drain outbound frame bytes / replica events out

This keeps Loro + crypto + protocol behavior identical across clients while letting each host platform own transport policy:

- CLI: native Rust + `tokio-tungstenite`
- Web: wasm-bindgen surface over the same replica, browser `WebSocket` owned by JS
- macOS / iOS: the CLI's engine crate (`crates/engine`), run in-process and exposed to Swift over UniFFI by `crates/ffi`; Swift owns no transport. Android, when it comes, takes the same crates

Two boundary rules matter:

- **No push pipelining.** The replica serializes pushes: at most one push in flight per doc, held in memory only. If local mutations happen while a push is in flight, the replica marks itself dirty and derives the next delta (from `server_known_vv`) only after the server's `PushAck` arrives. This avoids duplicate export windows and keeps host adapters simple.
- **Auth stays outside the replica.** The replica starts from "socket is authenticated and usable". Whether that came from a bearer header, cookie-backed browser session, or future ticket exchange is a client / transport concern documented in `auth.md`.

Platform policy stays outside `core`:

- reconnect/backoff
- online/offline and visibility hooks
- mutation flush debounce
- worker placement for expensive client-side KDF work

## Local persistence

Persistence is **inside** the replica's contract, via one Rust trait — `core::LocalStorage` (`core/src/storage.rs`). Crash recovery and outbound sync are separate concerns (`spec/local-storage.md`): the replica appends an encrypted WAL row on each local commit (`capture_local_ops`) and each applied remote op, folds the WAL into a full-history snapshot when it crosses the host's threshold (regardless of sync state), and derives what to push from Loro history against `server_known_vv` — never from which WAL rows exist. Each batch of the device's own ops is saved together with a chain value over it, which is how a device whose store went backwards is found out (`sync-protocol.md` §Fork check). It rebuilds the doc from snapshot + replay on boot. Storage is mandatory: there is no storage-less replica mode.

Two implementations satisfy the same semantics on different substrates:

- **CLI / server-side single-account flows:** `SqliteStorage` (`crates/storage-sqlite`, `rusqlite`, file on disk; synchronously durable).
- **Web:** `IdbStorage` (`js/core/src/storage/idb-storage.ts`) behind a wasm-bindgen `ReplicaStorage` extern (`core/web/src/lib.rs`). The trait is synchronous; IDB is async, so `IdbStorage` keeps a synchronous in-memory mirror the replica reads/writes immediately and flushes IDB in the background, signalling real durability back via `notifyWalDurable`; the replica pushes no op before its batch is on disc. The replica stays on the main thread (no Worker).

The rationale and history — including why web uses IDB rather than sqlite-wasm — live in `spec/local-storage.md`.

## Server-is-dumb thesis

The server **cannot**:
- read op contents (opaque encrypted blobs)
- run a Loro doc
- validate op semantics
- merge or rewrite blobs (rollups are produced by devices)

The server **can**:
- authenticate accounts and devices
- read the plaintext header on each blob: which ops of which Loro peers it holds, and each peer's opaque chain value
- keep its own version vector per doc, and store a push only if every span extends exactly from where it stands on that peer
- answer a pull ("here is what my doc holds") with the rollups and update rows the device lacks
- decide when a rollup is due (update-row count at the threshold), name the cut (its own vector) and ask a connected client to produce it
- delete the update rows a stored rollup covers (compaction)

It keeps no sequence number, no per-device ack and no horizon.

This thesis is load-bearing for everything in `sync-protocol.md`.

### Direct device-to-device sync (out of scope)

Not in this product's scope and not a goal. Version vectors do not rule
it out, but the fork check relies on the server as the one witness of
which version of a peer's ops got out first, and between two devices
there is no such witness. See `sync-protocol.md` §Not built.

## Wire encoding

Two encodings, chosen per transport:

- **HTTP bodies are JSON** (`Content-Type: application/json`), via `serde_json` / `axum::Json`. Byte fields (salts, nonces, wrapped keys; a few dozen bytes each) travel as standard padded base64 strings, marked `#[serde(with = "serde_b64")]` on the protocol types and mirrored by a field-name list in the web client. The REST surface is key management and account admin: small payloads, read by humans in a browser Network tab or `curl | jq` far more often than by anything that cares about bytes on the wire. (Switched from MessagePack 2026-10-29; the "no base64" argument never applied here because encrypted blobs do not cross HTTP.)
- **WebSocket frames are MessagePack** (`rmp-serde`), binary. Encrypted update and rollup blobs ride this path, so native `bin` support matters, and the frame rate makes a compact encoding worth the opacity. Byte fields are `serde_bytes`.

Both use the same `#[derive(Serialize, Deserialize)]` types with string-keyed maps, so additive compat is free on either path (add a field → old decoders ignore it; remove a field → use `Option`). Malformed HTTP bodies (bad JSON, missing field, invalid base64) return the standard `400 bad_request` error envelope. The admin API (`admin.md`) was JSON from the start.

Not built: a `monoplan decode <file>` debug subcommand that pretty-prints a captured WS frame as JSON (and, given the DEK, decrypts the blobs inside).
