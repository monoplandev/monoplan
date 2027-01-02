//! CLI-side sync runtime — a thin tokio-tungstenite adapter that
//! drives the sans-IO `monoplan_core::Replica`.
//!
//! `Engine` is the docs-plus-replicas handle (one replica per doc in
//! `secrets.toml`, one socket). Two hosts use it:
//! - the daemon (`crate::daemon`) holds one open for its lifetime and
//!   drives the socket itself;
//! - the one-shot shape (`open_with_profile` → mutate via `doc()` →
//!   `flush()`) connects, pulls and pushes inline, then exits.
//!
//! The CLI no longer runs the one-shot shape (commands go through the
//! daemon), but tests do, and it is the exchange a mobile host runs on
//! each wake (`spec/daemon-plan.md`).

use std::collections::BTreeMap;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use http::header::AUTHORIZATION;
use monoplan_core::{
    Dek, Doc, DocId, EngineOptions, Event, Replica, hello_frame, parse_hello_response,
};
use monoplan_protocol::{CreateDocRequest, CreateDocResponse, DocsListResponse, Membership};
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};

use crate::config::{ConfigError, DocSecrets, Profile};
use crate::keystore::{KeystoreError, dek_for_doc};
use crate::storage::SqliteStorage;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
/// `create_doc`'s and `delete_doc`'s HTTP round trip. It runs inline on
/// a host's loop, which serves nothing else meanwhile, so an
/// unreachable server has to fail rather than hang the host.
const CREATE_TIMEOUT: Duration = Duration::from_secs(10);

/// The membership re-list (`list_memberships`). It runs as a host task
/// beside the loop, so this only bounds how long a dead server holds
/// the next re-list back.
const MEMBERSHIPS_TIMEOUT: Duration = Duration::from_secs(10);

/// WAL fold thresholds (spec/vv-wal-separation.md). Evaluated after
/// every command's WAL append and once at boot (so an interrupted
/// snapshot attempt self-heals). 100 rows bounds boot replay; the byte
/// cap is a safety net against a few huge rows (e.g. bulk imports) —
/// initial value pending real measurement.
pub(crate) const SNAPSHOT_MAX_WAL_ROWS: u64 = 100;
pub(crate) const SNAPSHOT_MAX_WAL_BYTES: u64 = 4 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub enum SyncError {
    #[error(transparent)]
    Config(#[from] ConfigError),
    #[error(transparent)]
    Keystore(#[from] KeystoreError),
    #[error(transparent)]
    Doc(#[from] monoplan_core::DocError),
    #[error(transparent)]
    Db(#[from] crate::storage::DbError),
    #[error(transparent)]
    Boot(#[from] monoplan_core::BootError),
    #[error("storage: {0}")]
    Storage(#[from] monoplan_core::StorageError),
    #[error("profile lock: {0}")]
    Lock(#[from] std::io::Error),
    #[error(
        "monoplan daemon is running for this profile; one-shot commands are disabled while it holds the doc (spec/daemon-plan.md)"
    )]
    DaemonRunning,
    #[error("ws: {0}")]
    Ws(String),
    #[error("engine: {0}")]
    Engine(String),
    #[error("local-only workspace: no account to sync to")]
    LocalOnly,
}

impl From<tokio_tungstenite::tungstenite::Error> for SyncError {
    fn from(e: tokio_tungstenite::tungstenite::Error) -> Self {
        SyncError::Ws(e.to_string())
    }
}

pub(crate) type WsStream = WebSocketStream<MaybeTlsStream<TcpStream>>;

/// One doc's replica plus the CLI-only `last_sync_at` stamp.
pub struct DocState {
    pub(crate) replica: Replica,
    /// In-memory copy of the persisted `last_sync_at` stamp, seeded at
    /// boot and advanced by `mark_synced`, so hosts can report it
    /// without a db read.
    last_synced_at: Option<i64>,
}

/// The profile's docs plus the one socket they share: every doc in
/// `secrets.toml` booted under its own stored peer id, one replica each
/// (`spec/cli.md` §Workspaces). Hosts route server frames to replicas by
/// doc id and drive every replica the same way.
pub struct Engine {
    profile: Profile,
    /// `None` for a local-only workspace (`crate::bootstrap`): no
    /// account, so no server to connect to. Hosts skip the socket
    /// entirely and report `local_only` instead of offline.
    server_url: Option<String>,
    /// The Home doc: what an absent `-w` means, and whose sync state
    /// the status replies describe.
    primary: DocId,
    docs: BTreeMap<DocId, DocState>,
    /// Handle for persisting the `last_sync_at` observability stamp — a
    /// clone of the storage the replicas own (same connection, see
    /// `SqliteStorage`'s `Clone`). The replica persists its own sync
    /// state through the `LocalStorage` trait; this clone exists only
    /// because `last_sync_at` is a CLI-only concern the time-free
    /// replica can't stamp.
    store: SqliteStorage,
    ws: Option<WsStream>,
}

impl Engine {
    /// One-shot open on an explicit profile: boot the docs and, with
    /// `sync`, connect and run the initial pull inline. Refused while a
    /// daemon holds the profile. This is the library primitive the
    /// mobile hosts' short exchange is shaped like (`spec/daemon-plan.md`);
    /// the CLI itself no longer uses it — tests do.
    pub async fn open_with_profile(profile: Profile, sync: bool) -> Result<Self, SyncError> {
        // A resident daemon owns the docs for as long as it runs. A
        // second live instance beside it would commit under the same
        // per-doc peer ids (duplicate op ids, unrecoverable), and the
        // daemon's in-memory docs would never see its WAL rows
        // (spec/daemon-plan.md). This check is not a lock: nothing
        // stops two of these one-shot opens racing each other, which
        // is why only tests use it.
        if crate::daemon::is_running(&profile.dir)? {
            return Err(SyncError::DaemonRunning);
        }
        Self::open_inner(profile, sync).await
    }

    /// The daemon host's open: no daemon guard (it *is* the daemon) and
    /// never an inline connect — the host loop owns the socket.
    pub(crate) async fn open_resident(profile: Profile) -> Result<Self, SyncError> {
        Self::open_inner(profile, false).await
    }

    async fn open_inner(profile: Profile, sync: bool) -> Result<Self, SyncError> {
        let secrets = profile.read_secrets()?;
        // `config.toml` exists once there is an account; a local-only
        // workspace has no server to name.
        let server_url = if secrets.has_account() {
            Some(profile.read_config()?.server_url)
        } else {
            None
        };
        let storage = crate::storage::open_storage(&profile)?;
        let account = storage.read_account()?;
        let primary = account.primary_doc_id;
        // `store` shares the replicas' connection (see `SqliteStorage`'s
        // `Clone`) — used only for the `last_sync_at` stamp; the replica
        // persists its own sync state.
        let store = storage.clone();

        // Home first, so a missing primary key is the error rather
        // than a half-booted engine.
        let mut doc_ids: Vec<DocId> = vec![primary];
        for key in secrets.docs.keys() {
            if let Ok(id) = crate::keystore::parse_doc_id(key)
                && id != primary
            {
                doc_ids.push(id);
            }
        }
        // Local item creation is attributed to the account; a local-only
        // profile has no identity and writes no `created_by`.
        let author = account.identity.as_ref().map(|i| i.account_id.as_str());
        let mut docs = BTreeMap::new();
        for doc_id in doc_ids {
            let state = boot_doc_state(&storage, &secrets, doc_id, author, doc_id == primary)?;
            docs.insert(doc_id, state);
        }

        let mut engine = Engine {
            profile,
            server_url,
            primary,
            docs,
            store,
            ws: None,
        };

        if !sync || engine.is_local_only() {
            return Ok(engine);
        }

        match engine.try_connect_and_pull().await {
            Ok(()) => Ok(engine),
            Err(e) => {
                crate::note!("offline — sync deferred ({e})");
                engine.ws = None;
                Ok(engine)
            }
        }
    }

    pub fn is_online(&self) -> bool {
        self.ws.is_some()
    }

    /// No account behind this workspace: nothing ever connects.
    pub fn is_local_only(&self) -> bool {
        self.server_url.is_none()
    }

    /// The enrolled account row (id, email, device), read from the db
    /// on each call; it only changes across a login, which restarts
    /// the daemon.
    pub fn account(&self) -> Result<crate::storage::Account, monoplan_core::StorageError> {
        self.store.read_account()
    }

    pub fn primary_doc_id(&self) -> DocId {
        self.primary
    }

    /// Borrow the Home doc — commands read and mutate via this. Doc's
    /// own methods take `&self` (loro uses interior mutability) so a
    /// shared reference is enough for both reads and writes.
    pub fn doc(&self) -> &Doc {
        self.home().replica.doc()
    }

    /// The doc behind `doc_id`, if this engine has it open.
    pub fn doc_for(&self, doc_id: DocId) -> Option<&Doc> {
        self.docs.get(&doc_id).map(|d| d.replica.doc())
    }

    /// Every open doc, Home first.
    pub fn doc_ids(&self) -> Vec<DocId> {
        let mut ids = vec![self.primary];
        ids.extend(self.docs.keys().copied().filter(|id| *id != self.primary));
        ids
    }

    /// The docs as the `-w` resolver sees them (`monoplan_api::workspace`).
    pub fn candidates(&self) -> Vec<monoplan_api::workspace::Candidate> {
        self.doc_ids()
            .into_iter()
            .map(|doc_id| monoplan_api::workspace::Candidate {
                doc_id,
                name: if doc_id == self.primary {
                    None
                } else {
                    self.docs[&doc_id].replica.doc().get_settings().doc_name
                },
            })
            .collect()
    }

    /// The doc a `-w` selector names (`spec/cli.md` §Workspaces).
    pub fn resolve(
        &self,
        selector: Option<&str>,
    ) -> Result<DocId, monoplan_api::workspace::WorkspaceError> {
        monoplan_api::workspace::resolve(self.primary, &self.candidates(), selector)
    }

    fn home(&self) -> &DocState {
        self.docs
            .get(&self.primary)
            .expect("home doc is always open")
    }

    /// The Home replica: what the host's status describes.
    pub(crate) fn home_replica(&self) -> &Replica {
        &self.home().replica
    }

    pub(crate) fn replicas_mut(&mut self) -> impl Iterator<Item = (DocId, &mut Replica)> {
        self.docs.iter_mut().map(|(id, d)| (*id, &mut d.replica))
    }

    /// Persist the docs, push any pending ops, close the socket. Local
    /// persistence runs first so a network failure after a mutation
    /// can't silently drop the change.
    pub async fn flush(mut self) -> Result<(), SyncError> {
        self.persist_replica_state().await?;

        if let Some(mut ws) = self.ws.take() {
            self.flush_replicas();
            drive_until_idle(&mut ws, &mut self).await?;
            // Rows applied during the drive are in the WAL already (the
            // replica appends as it imports); this folds it if they
            // took it past the threshold. Nothing is owed to the server
            // for them: there are no acks.
            self.persist_replica_state().await?;

            // Best-effort close — server will disconnect on its own
            // if the close frame is lost.
            let _ = ws.close(None).await;

            // We completed an online pull / push exchange — record it,
            // but not for a doc that turned out to have forked: it
            // exchanged nothing.
            for id in self.doc_ids() {
                if !self.forked(id) {
                    self.mark_synced(id)?;
                }
            }
        }
        Ok(())
    }

    async fn try_connect_and_pull(&mut self) -> Result<(), SyncError> {
        let mut ws = tokio::time::timeout(CONNECT_TIMEOUT, self.connect())
            .await
            .map_err(|_| SyncError::Ws(format!("connect timed out after {CONNECT_TIMEOUT:?}")))??;
        // The version handshake is per socket, not per doc: run it
        // once here, then bring every doc's replica online.
        ws.send(Message::Binary(
            hello_frame(&engine_options("monoplan-cli")).into(),
        ))
        .await?;
        let first = tokio::time::timeout(CONNECT_TIMEOUT, recv_bytes(&mut ws))
            .await
            .map_err(|_| {
                SyncError::Ws(format!("handshake timed out after {CONNECT_TIMEOUT:?}"))
            })??;
        parse_hello_response(&first).map_err(|e| SyncError::Engine(e.to_string()))?;
        self.handle_connected();
        drive_until_idle(&mut ws, self).await?;
        self.ws = Some(ws);
        Ok(())
    }

    async fn connect(&self) -> Result<WsStream, SyncError> {
        let server_url = self.server_url.as_deref().ok_or(SyncError::LocalOnly)?;
        connect_ws(&self.profile, server_url).await
    }

    pub(crate) fn profile_dir(&self) -> &std::path::Path {
        &self.profile.dir
    }

    /// Borrow what a host needs to open its own socket (the daemon
    /// does this from a `select!` loop without holding `&Engine`).
    /// `None` for a local-only workspace.
    pub(crate) fn connect_params(&self) -> Option<(&Profile, &str)> {
        self.server_url.as_deref().map(|url| (&self.profile, url))
    }

    // ---- every-replica operations ----

    /// Socket up and the version handshake done: open every doc.
    pub(crate) fn handle_connected(&mut self) {
        for (_, e) in self.replicas_mut() {
            e.handle_connected();
        }
    }

    pub(crate) fn handle_disconnected(&mut self) {
        for (_, e) in self.replicas_mut() {
            e.handle_disconnected();
        }
    }

    pub(crate) fn handle_timeout(&mut self) {
        for (_, e) in self.replicas_mut() {
            e.handle_timeout();
        }
    }

    /// Tell every replica local mutations may be waiting.
    pub(crate) fn flush_replicas(&mut self) {
        for (_, e) in self.replicas_mut() {
            e.flush();
        }
    }

    /// Nothing in flight on any doc: every replica is idle, or has
    /// forked and stopped.
    pub(crate) fn all_idle(&self) -> bool {
        self.docs.values().all(|d| d.replica.is_settled())
    }

    /// Whether `doc_id`'s local copy has forked from the server's and
    /// stopped syncing (`monoplan_core::Event::Forked`). Known only
    /// once a pull has completed on the current socket.
    pub(crate) fn forked(&self, doc_id: DocId) -> bool {
        self.docs
            .get(&doc_id)
            .is_some_and(|d| d.replica.is_forked())
    }

    /// Whether `doc_id`'s replica is idle (past its initial pull, no
    /// push in flight); false for a doc this engine does not hold.
    pub(crate) fn replica_idle(&self, doc_id: DocId) -> bool {
        self.docs.get(&doc_id).is_some_and(|d| d.replica.is_idle())
    }

    /// Committed ops the server has not acked, or a push in flight, on
    /// any doc: the browser footer's "pending" (`hasUnsyncedOps`). A
    /// forked doc is left out: nothing of it is on its way anywhere,
    /// and it is reported as forked instead.
    pub(crate) fn any_unsynced_ops(&self) -> bool {
        self.docs
            .values()
            .any(|d| !d.replica.is_forked() && d.replica.has_unsynced_ops())
    }

    /// [`any_unsynced_ops`](Self::any_unsynced_ops) for one doc; false
    /// for a doc this engine does not hold.
    pub(crate) fn unsynced_ops(&self, doc_id: DocId) -> bool {
        self.docs
            .get(&doc_id)
            .is_some_and(|d| d.replica.has_unsynced_ops())
    }

    /// Hand a post-handshake server frame to the replica it is about.
    /// A frame for a doc this engine does not hold is dropped (the
    /// server only sends frames for docs we opened, so this is a race
    /// with a just-forgotten doc at worst); undecodable bytes go to
    /// Home, which reports the decode error as an event.
    pub(crate) fn route_server_bytes(&mut self, bytes: &[u8]) {
        // Account-scoped, for the host (the daemon re-lists on it); a
        // one-shot exchange has no use for it.
        if monoplan_core::is_memberships_changed(bytes) {
            return;
        }
        let target = match monoplan_core::server_frame_doc_id(bytes) {
            Some(id) => DocId(id),
            None => self.primary,
        };
        match self.docs.get_mut(&target) {
            Some(d) => d.replica.handle_server_bytes(bytes),
            None => tracing::debug!("frame for unknown doc {}; dropped", target.0),
        }
    }

    /// Fold every replica's WAL past the hot-path thresholds.
    pub(crate) fn snapshot_if_wal_exceeds(&mut self) -> Result<(), SyncError> {
        for (_, e) in self.replicas_mut() {
            e.snapshot_if_wal_exceeds(SNAPSHOT_MAX_WAL_ROWS, SNAPSHOT_MAX_WAL_BYTES)?;
        }
        Ok(())
    }

    /// Fold every replica's WAL unconditionally (clean exit).
    pub(crate) fn force_snapshot(&mut self) -> Result<(), SyncError> {
        for (_, e) in self.replicas_mut() {
            e.force_snapshot()?;
        }
        Ok(())
    }

    /// Drain every replica's events, tagged by doc.
    pub(crate) fn drain_events(&mut self) -> Vec<(DocId, Event)> {
        let mut out = Vec::new();
        for (id, e) in self.replicas_mut() {
            while let Some(ev) = e.pop_event() {
                out.push((id, ev));
            }
        }
        out
    }

    /// Drain every doc's `AppEvent` queue; true if any held something.
    pub(crate) fn drain_app_events(&mut self) -> bool {
        let mut changed = false;
        for (_, e) in self.replicas_mut() {
            while e.pop_app_event().is_some() {
                changed = true;
            }
        }
        changed
    }

    pub(crate) async fn persist_replica_state(&mut self) -> Result<(), SyncError> {
        // Capture any locally-committed mutations into a durable WAL
        // row (which also advances the fork-check chain, in the same
        // transaction), then fold the WAL into a snapshot if it crossed
        // the threshold; this is independent of sync state (unsent ops
        // survive folding — the push derives them from what the server
        // is known to hold). `SqliteStorage` is synchronously durable,
        // so a batch may be pushed as soon as this returns.
        for (_, replica) in self.replicas_mut() {
            replica.capture_local_ops()?;
            replica.snapshot_if_wal_exceeds(SNAPSHOT_MAX_WAL_ROWS, SNAPSHOT_MAX_WAL_BYTES)?;
        }
        Ok(())
    }

    /// Stamp "last successful online sync" = now on one doc. Called
    /// only after a confirmed online exchange — never on an offline or
    /// purely local flush — so `monoplan workspace status` reports when
    /// this device actually last reached the server, not when it last
    /// ran a command. Pure observability; nothing in the sync path
    /// reads it.
    pub(crate) fn mark_synced(&mut self, doc_id: DocId) -> Result<(), SyncError> {
        let now = now_millis();
        self.store.write_last_sync_at(doc_id, now)?;
        if let Some(d) = self.docs.get_mut(&doc_id) {
            d.last_synced_at = Some(now);
        }
        Ok(())
    }

    /// Home's last sync stamp: what the status replies carry.
    pub(crate) fn last_synced_at(&self) -> Option<i64> {
        self.home().last_synced_at
    }

    /// Create a doc this account owns and open it in this engine
    /// (`spec/sharing-plan.md` Phase 5; the web runtime's `createDoc`):
    /// a fresh DEK wrapped under the Home DEK is registered with the
    /// server (`POST /api/docs`) and stored in `secrets.toml`, then the
    /// doc is seeded like any new workspace (the built-ins, `Doc::new`),
    /// named, written as its baseline snapshot and booted into an
    /// replica of its own under the engine's peer. The replica starts
    /// Disconnected with an empty `server_known_vv`, so its first open
    /// pushes the seed: a host with a socket up calls
    /// [`connect_doc`](Self::connect_doc) next, otherwise the next
    /// connect opens it with the rest. Refused on a local-only profile,
    /// which has no server to own the doc.
    pub async fn create_doc(&mut self, name: &str) -> Result<DocId, SyncError> {
        let name = name.trim();
        if name.is_empty() {
            return Err(SyncError::Engine("a workspace needs a name".into()));
        }
        let Some(server_url) = self.server_url.as_deref() else {
            return Err(SyncError::LocalOnly);
        };
        let mut secrets = self.profile.read_secrets()?;
        let token = secrets.device_token()?.to_string();
        let home = dek_for_doc(&secrets, self.primary)?;
        let dek = Dek::generate();
        let wrapped = home
            .wrap_dek(&dek)
            .map_err(|e| SyncError::Engine(format!("wrap the workspace key: {e}")))?;
        let created: CreateDocResponse = tokio::time::timeout(
            CREATE_TIMEOUT,
            crate::net::Client::new(server_url).post_authed(
                "/api/docs",
                &token,
                &CreateDocRequest {
                    wrapped_dek: wrapped.ciphertext,
                    wrapped_dek_nonce: wrapped.nonce.to_vec(),
                },
            ),
        )
        .await
        .map_err(|_| SyncError::Ws("the server did not answer in time".into()))?
        .map_err(|e| SyncError::Ws(e.to_string()))?;
        let doc_id = DocId(
            uuid::Uuid::parse_str(&created.doc_id)
                .map_err(|e| SyncError::Engine(format!("server returned a bad doc id: {e}")))?,
        );
        // The key first: a crash between here and the boot leaves a
        // membership this install can open on its next start (empty
        // locally, filled from the server), never a doc it cannot.
        secrets.docs.insert(
            created.doc_id.clone(),
            DocSecrets {
                dek_hex: hex::encode(dek.as_bytes()),
            },
        );
        self.profile.write_secrets(&secrets)?;

        let doc = Doc::new_with_peer(self.store.doc_peer_id(doc_id)?)?;
        doc.set_doc_name(Some(name))?;
        crate::storage::seed_snapshot(&self.store, &dek, doc_id, &doc)?;
        let account = self.store.read_account()?;
        let author = account.identity.as_ref().map(|i| i.account_id.as_str());
        let state = boot_doc_state(&self.store, &secrets, doc_id, author, false)?;
        self.docs.insert(doc_id, state);
        Ok(doc_id)
    }

    /// Delete a doc this account owns, on the server and here (the web
    /// runtime's `deleteDoc`): `DELETE /api/docs/:id` first, which the
    /// server refuses for Home (403, and the guard here says so), for a
    /// doc the caller does not own (404) and while other members remain
    /// (409), so a refusal leaves everything in place; then the replica,
    /// the key and the local rows go the way they do after a
    /// `DocClosed` (`forget_doc`). The server spares this device the
    /// `DocClosed` frame and unbinds the doc silently, which is why the
    /// local forget is explicit. Other members' hosts get the frame.
    pub async fn delete_doc(&mut self, doc_id: DocId) -> Result<(), SyncError> {
        if doc_id == self.primary {
            return Err(SyncError::Engine(
                "the Personal workspace cannot be deleted".into(),
            ));
        }
        if !self.docs.contains_key(&doc_id) {
            return Err(SyncError::Engine(format!("no open workspace {}", doc_id.0)));
        }
        let Some(server_url) = self.server_url.as_deref() else {
            return Err(SyncError::LocalOnly);
        };
        let token = self.profile.read_secrets()?.device_token()?.to_string();
        tokio::time::timeout(
            CREATE_TIMEOUT,
            crate::net::Client::new(server_url)
                .delete_authed(&format!("/api/docs/{}", doc_id.0), &token),
        )
        .await
        .map_err(|_| SyncError::Ws("the server did not answer in time".into()))?
        .map_err(|e| SyncError::Ws(e.to_string()))?;
        self.forget_doc(doc_id)
    }

    /// What [`list_memberships`] needs, borrowed out so a host can run
    /// the request as its own task (the daemon does, beside its
    /// `select!` loop). `None` for a local-only workspace.
    pub(crate) fn memberships_params(&self) -> Option<(Profile, String)> {
        self.server_url
            .as_deref()
            .map(|url| (self.profile.clone(), url.to_string()))
    }

    /// Open every membership in `memberships` this engine does not hold
    /// yet: a doc the account joined or created on another device
    /// (`spec/sharing-plan.md` §Learning about memberships). Each key is
    /// unwrapped under the Home DEK and stored in `secrets.toml`, then
    /// the doc boots empty like any membership first seen on a device;
    /// the server's snapshot fills it on open. A host with a socket up
    /// calls [`connect_doc`](Self::connect_doc) for each id returned.
    /// Add-only: a doc the list no longer names is left to `DocClosed` /
    /// `DocRejected`. A membership that will not unwrap or boot is
    /// skipped with a warning, so one bad row cannot hide the rest.
    pub(crate) fn adopt_memberships(
        &mut self,
        memberships: &[Membership],
    ) -> Result<Vec<DocId>, SyncError> {
        let fresh: Vec<&Membership> = memberships
            .iter()
            .filter(|m| {
                crate::keystore::parse_doc_id(&m.doc_id)
                    .is_ok_and(|id| id != self.primary && !self.docs.contains_key(&id))
            })
            .collect();
        if fresh.is_empty() {
            return Ok(Vec::new());
        }
        let mut secrets = self.profile.read_secrets()?;
        let home = dek_for_doc(&secrets, self.primary)?;
        let account = self.store.read_account()?;
        let author = account.identity.as_ref().map(|i| i.account_id.as_str());
        let mut adopted = Vec::new();
        for m in fresh {
            let Ok(doc_id) = crate::keystore::parse_doc_id(&m.doc_id) else {
                continue;
            };
            let dek = match crate::keystore::unwrap_membership(&home, m) {
                Ok(dek) => dek,
                Err(e) => {
                    tracing::warn!("membership {}: key will not unwrap: {e}", doc_id.0);
                    continue;
                }
            };
            // The key first, as in `create_doc`: a crash before the boot
            // leaves a membership the next start opens.
            secrets.docs.insert(
                doc_id.0.to_string(),
                DocSecrets {
                    dek_hex: hex::encode(dek.as_bytes()),
                },
            );
            self.profile.write_secrets(&secrets)?;
            match boot_doc_state(&self.store, &secrets, doc_id, author, false) {
                Ok(state) => {
                    self.docs.insert(doc_id, state);
                    adopted.push(doc_id);
                }
                Err(e) => tracing::warn!("membership {}: boot failed: {e}", doc_id.0),
            }
        }
        Ok(adopted)
    }

    /// Open one doc on a socket that is already up and past its version
    /// handshake: the per-doc half of
    /// [`handle_connected`](Self::handle_connected), for a doc that
    /// joined the engine after it (`create_doc`). Nothing for a doc
    /// this engine does not hold.
    pub(crate) fn connect_doc(&mut self, doc_id: DocId) {
        if let Some(d) = self.docs.get_mut(&doc_id) {
            d.replica.handle_connected();
        }
    }

    /// The server will not serve `doc_id` to this account any more
    /// (`Event::DocClosed`): drop the replica, the key and the local
    /// rows, so nothing reopens it. Never Home — the caller keeps that
    /// as a fatal replica error.
    pub(crate) fn forget_doc(&mut self, doc_id: DocId) -> Result<(), SyncError> {
        if doc_id == self.primary {
            return Err(SyncError::Engine("refusing to forget the Home doc".into()));
        }
        self.docs.remove(&doc_id);
        let mut secrets = self.profile.read_secrets()?;
        secrets.docs.remove(&doc_id.0.to_string());
        self.profile.write_secrets(&secrets)?;
        self.store.forget_doc(doc_id)?;
        Ok(())
    }
}

/// `GET /api/docs`: every current membership of the account, wraps
/// included. A free function over owned params
/// ([`Engine::memberships_params`]) so a host can spawn it.
pub(crate) async fn list_memberships(
    profile: Profile,
    server_url: String,
) -> Result<Vec<Membership>, SyncError> {
    let token = profile.read_secrets()?.device_token()?.to_string();
    let resp: DocsListResponse = tokio::time::timeout(
        MEMBERSHIPS_TIMEOUT,
        crate::net::Client::new(&server_url).get_authed("/api/docs", &token),
    )
    .await
    .map_err(|_| SyncError::Ws("the server did not answer in time".into()))?
    .map_err(|e| SyncError::Ws(e.to_string()))?;
    Ok(resp.memberships)
}

/// Boot one doc from its op log + snapshot. A doc with no rows yet
/// (a membership first seen on this device) reconstructs empty; the
/// server's snapshot fills it on open. `personal`: the doc is the
/// account's Home (`Doc::set_personal`); one created or joined while
/// running never is.
fn boot_doc_state(
    storage: &SqliteStorage,
    secrets: &crate::config::Secrets,
    doc_id: DocId,
    author: Option<&str>,
    personal: bool,
) -> Result<DocState, SyncError> {
    let dek = dek_for_doc(secrets, doc_id)?;
    // The doc's own stored peer, bound before the replay import so its
    // counter resumes from the local history (spec/peer-id-plan.md).
    let peer_id = storage.doc_peer_id(doc_id)?;
    let (mut doc, boot_meta) = crate::storage::boot_doc(storage, &dek, doc_id, Some(peer_id))?;
    doc.set_author(author);
    doc.set_personal(personal);
    let last_synced_at = storage.read_sync_cursor(doc_id)?.last_sync_at;
    let mut replica = Replica::new(doc, doc_id, dek, Box::new(storage.clone()));
    replica.seed_boot(&boot_meta);
    // Boot-time threshold check: if a previous run crashed after
    // filling the WAL but before folding it, self-heal now instead
    // of replaying an ever-growing log on every boot.
    replica.snapshot_if_wal_exceeds(SNAPSHOT_MAX_WAL_ROWS, SNAPSHOT_MAX_WAL_BYTES)?;
    Ok(DocState {
        replica,
        last_synced_at,
    })
}

/// Open an authenticated WebSocket to the profile's server. The
/// per-connection version handshake is the caller's next step.
pub(crate) async fn connect_ws(profile: &Profile, server_url: &str) -> Result<WsStream, SyncError> {
    let url = ws_url(server_url);
    let mut req = url
        .into_client_request()
        .map_err(|e| SyncError::Ws(e.to_string()))?;
    let secrets = profile.read_secrets()?;
    req.headers_mut().insert(
        AUTHORIZATION,
        format!("Bearer {}", secrets.device_token()?)
            .parse()
            .map_err(|_| SyncError::Ws("invalid bearer header".into()))?,
    );
    let (ws, _) = tokio_tungstenite::connect_async(req).await?;
    Ok(ws)
}

pub(crate) fn engine_options(client_name: &str) -> EngineOptions {
    EngineOptions {
        client_name: client_name.into(),
        client_version: env!("CARGO_PKG_VERSION").into(),
    }
}

/// Shuffle bytes between the WS and the engine's replicas until every
/// replica reports `Idle`. Drains the outboxes after every step so a
/// stalled replica can't sit on a frame the server is waiting for.
///
/// Replica `Error` events become `SyncError::Engine` — they're how the
/// replica surfaces handshake rejection and frame-decode failures.
async fn drive_until_idle(ws: &mut WsStream, engine: &mut Engine) -> Result<(), SyncError> {
    loop {
        send_outboxes(ws, engine).await?;
        for (id, event) in engine.drain_events() {
            match event {
                Event::Error(msg) => return Err(SyncError::Engine(msg)),
                Event::DocClosed { reason } if id != engine.primary => {
                    // One-shot hosts get the same contract as the
                    // daemon: a closed doc is forgotten, not retried.
                    tracing::warn!("doc {} closed: {reason}; forgetting it", id.0);
                    engine.forget_doc(id)?;
                }
                Event::DocClosed { reason } => {
                    return Err(SyncError::Engine(format!("home doc closed: {reason}")));
                }
                // Not an error for the exchange: the doc has stopped and
                // counts as settled, the others carry on. Say so.
                Event::Forked { reason } => {
                    tracing::warn!("doc {} forked: {reason}", id.0);
                    crate::note!("{}", crate::ipc::forked_notice(&[id.0.to_string()]));
                }
                _ => {}
            }
        }
        if !engine.home_replica().is_online() {
            return Err(SyncError::Engine("replica disconnected mid-drive".into()));
        }
        if engine.all_idle() {
            // One last sweep: handling earlier bytes might have queued
            // a frame (a rollup answer) that hasn't been flushed yet.
            send_outboxes(ws, engine).await?;
            return Ok(());
        }
        let bytes = recv_bytes(ws).await?;
        engine.route_server_bytes(&bytes);
    }
}

/// Every replica's outbox to the wire.
pub(crate) async fn send_outboxes(ws: &mut WsStream, engine: &mut Engine) -> Result<(), SyncError> {
    for (_, replica) in engine.replicas_mut() {
        send_outbox(ws, replica).await?;
    }
    Ok(())
}

pub(crate) async fn send_outbox(ws: &mut WsStream, replica: &mut Replica) -> Result<(), SyncError> {
    while let Some(bytes) = replica.pop_outbox() {
        ws.send(Message::Binary(bytes.into())).await?;
    }
    Ok(())
}

pub(crate) fn now_millis() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn ws_url(server_url: &str) -> String {
    let trimmed = server_url.trim_end_matches('/');
    let base = if let Some(rest) = trimmed.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        trimmed.to_string()
    };
    format!("{base}/api/sync")
}

pub(crate) async fn recv_bytes_timeout(
    ws: &mut WsStream,
    timeout: Duration,
) -> Result<Option<Vec<u8>>, SyncError> {
    loop {
        let next = tokio::time::timeout(timeout, ws.next()).await;
        let Some(msg) = (match next {
            Ok(msg) => msg,
            Err(_) => return Ok(None),
        }) else {
            return Err(SyncError::Ws("stream closed".into()));
        };
        match msg? {
            Message::Binary(bytes) => return Ok(Some(bytes.to_vec())),
            Message::Ping(_) | Message::Pong(_) => continue,
            Message::Close(_) => return Err(SyncError::Ws("server closed".into())),
            other => return Err(SyncError::Ws(format!("unexpected ws frame: {other:?}"))),
        }
    }
}

async fn recv_bytes(ws: &mut WsStream) -> Result<Vec<u8>, SyncError> {
    loop {
        if let Some(bytes) = recv_bytes_timeout(ws, Duration::from_secs(365 * 24 * 60 * 60)).await?
        {
            return Ok(bytes);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `wss://` needs a TLS backend compiled into tokio-tungstenite;
    /// without one `connect_async` opens the TCP connection and then
    /// fails with `TlsFeatureNotEnabled`, which is how the first hosted
    /// server (https) silently never synced. A local listener that
    /// accepts and hangs up stands in for a server: with TLS present
    /// the client gets as far as a handshake and is cut off.
    #[tokio::test]
    async fn wss_has_a_tls_backend() {
        use tokio_tungstenite::tungstenite::{Error, error::UrlError};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                drop(stream);
            }
        });
        let err = tokio_tungstenite::connect_async(format!("wss://127.0.0.1:{port}/api/sync"))
            .await
            .expect_err("the listener hangs up");
        assert!(
            !matches!(err, Error::Url(UrlError::TlsFeatureNotEnabled)),
            "TLS backend missing: {err}"
        );
    }

    #[test]
    fn ws_url_strips_http_scheme() {
        assert_eq!(
            ws_url("http://localhost:8080"),
            "ws://localhost:8080/api/sync"
        );
        assert_eq!(
            ws_url("https://monoplan.example/"),
            "wss://monoplan.example/api/sync"
        );
        assert_eq!(
            ws_url("ws://localhost:9000"),
            "ws://localhost:9000/api/sync"
        );
    }
}
