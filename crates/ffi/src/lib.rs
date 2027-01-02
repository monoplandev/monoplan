//! Monoplan FFI — the Rust↔Swift boundary for the Apple clients.
//!
//! What crosses: the profile's lifecycle (`ensure_local_workspace`,
//! `login`, `signup` and `logout`: the local-only bootstrap and the
//! bodies of the CLI commands of the same names), `Engine`, the daemon
//! loop embedded in the app's process (`spec/daemon-plan.md`, amended
//! 2026-10-27), and the app's client path into it
//! (`spec/swift-bindings-plan.md`): typed calls on `Engine`, one per
//! `monoplan_api` function and returning the records it defines,
//! typed versions of the requests that are not doc commands (`sync`,
//! `reconnect`, `account`, `workspaces`, `create_workspace`,
//! `delete_workspace`), and `Engine::observe`, the loop's watch stream
//! as an `EngineObserver`. No bytes cross: the msgpack `request` /
//! `watch` pair and the webview's mirror (`subscribe` / `import` /
//! `session`, `spec/mac-window-plan.md`) were removed on 2026-11-14,
//! once both apps were on the typed calls. The app is a client of its
//! own engine here, and the engine serves no socket: the app's profile
//! is its own, never the CLI's (since 2026-11-15). The earlier offline
//! `MonoplanStore`
//! prototype (`spec/swift-ffi-plan.md`) was removed on 2026-10-27: it
//! booted a second doc under a fake doc id with a caller-held DEK, and
//! nothing but its smoke test used it.
//!
//! Everything here is proc-macro / library mode uniffi (no `.udl`):
//! `setup_scaffolding!` plus `#[uniffi::export]` / `#[derive(uniffi::…)]`.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

uniffi::setup_scaffolding!();

mod notes;

use monoplan_api::{
    self as api,
    agenda::{AgendaGroup, AgendaQuery, CalendarOptions},
    assigned::AssignedEntry,
    bin::BinEntry,
    clip::{ClipPayloads, PastedClip},
    done::{DoneEntry, DoneFilter},
    files::FileEntry,
    find::FindHit,
    inbox::InboxEntry,
    items::{Item, ItemInfo, ItemState, NewItemFields, Place, RepeatRule},
    json::ImportCounts,
    lists::{ListFilter, ListInfo},
    moves::{ItemRef, ItemWhen},
    places::{LocatedItem, PlaceSuggestion},
    reminders::Reminder,
    sharing::{IssuedInvite, PendingInvite, WorkspaceMember},
    starred::StarredItem,
};

// ---------------------------------------------------------------------
// Engine: the daemon loop, embedded (spec/daemon-plan.md, amended
// 2026-10-27 and 2026-11-15). The app runs the engine whenever it runs:
// `host::start` / `host::Serving` on its own thread, its UI an
// in-process client of that loop (`host::LocalClient`). No socket:
// the profile is the app's alone, so the CLI is a separate device with
// its own profile and its own headless `monoplan daemon`.
// ---------------------------------------------------------------------

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    /// No profile in the profile dir: nothing to run.
    #[error("not logged in")]
    NotLoggedIn,
    /// Something else holds `engine.lock`: another copy of the app, or
    /// an engine still starting or still releasing the profile. Try
    /// again later.
    #[error("another process holds this profile")]
    Busy,
    /// The loop has ended (`shutdown`, or a client's `Shutdown`): no
    /// request is answered and no watch is served until the app
    /// starts a new engine.
    #[error("the engine has stopped")]
    Stopped,
    #[error("{message}")]
    Failed { message: String },
}

impl From<monoplan_api::ApiError> for EngineError {
    fn from(e: monoplan_api::ApiError) -> Self {
        use monoplan_api::ApiError;
        match e {
            ApiError::Stopped => EngineError::Stopped,
            ApiError::NoSuchWorkspace { message } | ApiError::Failed { message } => {
                EngineError::Failed { message }
            }
        }
    }
}

/// Where the embedded engine's `tracing` output goes: `engine.log` in
/// the profile dir, the file the headless daemon's stderr is appended
/// to, so there is one place to look on a Mac. A GUI process has no
/// terminal, and the engine's connect failures (`warn`) would otherwise
/// vanish. `RUST_LOG` overrides the level. Set once per process; the
/// file is reopened per write, so it survives a sign-out purge and
/// comes back with the next profile. Its size is capped at each engine
/// start (`host::start`).
fn init_log(profile_dir: &std::path::Path) {
    use tracing_subscriber::{EnvFilter, fmt::writer::MakeWriter};

    struct Append(PathBuf);
    impl<'a> MakeWriter<'a> for Append {
        type Writer = Box<dyn std::io::Write + 'a>;
        fn make_writer(&'a self) -> Self::Writer {
            match std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&self.0)
            {
                Ok(f) => Box::new(f),
                Err(_) => Box::new(std::io::sink()),
            }
        }
    }

    let _ = tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::try_from_default_env().unwrap_or_else(|_| {
            EnvFilter::new(format!("info,{}", monoplan_engine::host::LOG_QUIET_LORO))
        }))
        .with_ansi(false)
        .with_writer(Append(profile_dir.join(monoplan_engine::host::LOG_FILE)))
        .try_init();

    // A panic on the engine thread ends the loop like any fatal error,
    // and its message goes to stderr, which nothing keeps on a phone.
    // Put it in the log too, then let the hook before this one run.
    static PANIC_HOOK: std::sync::Once = std::sync::Once::new();
    PANIC_HOOK.call_once(|| {
        let before = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            let thread = std::thread::current();
            tracing::error!(
                "panic on thread {}: {info}",
                thread.name().unwrap_or("unnamed")
            );
            before(info);
        }));
    });
}

fn runtime() -> Result<tokio::runtime::Runtime, EngineError> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| EngineError::Failed {
            message: e.to_string(),
        })
}

/// The profile at `profile_dir`, created as a local-only workspace if
/// there is none (`monoplan_engine::bootstrap`: a doc id and DEK minted
/// locally, the onboarding doc as the baseline, no device token). What
/// the first doc command does on a fresh CLI install, for the app to
/// do before it starts the engine: accountless use on a Mac is the web client's
/// anonymous session (`spec/auth.md` §Device pairing). Nothing to do
/// when a profile exists. Blocks briefly (the seed is written and the
/// profile held meanwhile), so call it off the main thread.
#[uniffi::export]
pub fn ensure_local_workspace(profile_dir: String) -> Result<(), EngineError> {
    use monoplan_engine::{bootstrap::open_or_init_at, host::NoHostControl};
    runtime()?
        .block_on(open_or_init_at(PathBuf::from(profile_dir), &NoHostControl))
        .map(|_| ())
        .map_err(|e| EngineError::Failed {
            message: format!("{e:#}"),
        })
}

/// Keep the profile's DEKs and device token in the keychain rather
/// than in `secrets.toml` (`monoplan_engine::config::use_keychain`,
/// `spec/cli.md` §Local state): this device only, readable after the
/// first unlock. The app calls it once at launch, before anything else
/// here; a profile still on the file is moved on its first read. False
/// when this build cannot use the keychain (no application identifier:
/// an ad-hoc signed Mac build, a test host), and the profile then
/// stays on the file.
#[uniffi::export]
pub fn use_keychain() -> bool {
    monoplan_engine::config::use_keychain()
}

/// What the profile holds, for the app's menus and sheets: nothing,
/// a local-only workspace, or an account.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProfileState {
    None,
    LocalOnly,
    Account,
}

#[uniffi::export]
pub fn profile_state(profile_dir: String) -> ProfileState {
    use monoplan_engine::config::Profile;
    match Profile::active_at(PathBuf::from(profile_dir)) {
        None => ProfileState::None,
        Some(p) => match p.has_account() {
            Ok(true) => ProfileState::Account,
            _ => ProfileState::LocalOnly,
        },
    }
}

/// What a signup gave back (`monoplan_engine::account::signup::Outcome`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct SignupOutcome {
    pub account_id: String,
    /// Shown once by the app; never persisted.
    pub recovery_code: String,
    /// The profile held a local-only workspace and the account now
    /// owns it: same doc id, same key, history intact.
    pub adopted: bool,
}

/// Create an account: what `monoplan auth signup` does once it has the
/// credentials, for the app's sheet. A local-only workspace in the
/// profile is adopted as the account's Home doc (`spec/auth.md` §Device
/// pairing). Blocks for the key derivation and the round trips, so
/// call it off the main thread. On success the profile is written and
/// released; the app's engine controller then starts an engine on it, and the first
/// connect pushes the local history.
#[uniffi::export]
pub fn signup(
    profile_dir: String,
    server: String,
    email: String,
    password: String,
    device_name: String,
) -> Result<SignupOutcome, EngineError> {
    use monoplan_engine::{
        account::signup::{Credentials, signup},
        config::Profile,
        host::NoHostControl,
    };
    use monoplan_protocol::KdfParams;
    let profile =
        Profile::create_at(PathBuf::from(profile_dir)).map_err(|e| EngineError::Failed {
            message: e.to_string(),
        })?;
    runtime()?
        .block_on(signup(
            &profile,
            Credentials {
                server,
                email,
                password,
                device_name,
                kdf_params: KdfParams::DEFAULT,
            },
            &NoHostControl,
        ))
        .map(|o| SignupOutcome {
            account_id: o.account_id,
            recovery_code: o.recovery_code,
            adopted: o.adopted,
        })
        .map_err(|e| EngineError::Failed {
            message: format!("{e:#}"),
        })
}

/// Sign in: what `monoplan auth login` does once it has the credentials,
/// for the app's sign-in sheet. Blocks for the key derivation and two
/// round trips, so call it off the main thread. On success the profile
/// is written and released; the app's engine controller then starts an engine on it.
/// A local-only workspace in the profile is replaced, as the CLI's
/// login does after its confirmation: the app asks first.
#[uniffi::export]
pub fn login(
    profile_dir: String,
    server: String,
    email: String,
    password: String,
    device_name: String,
) -> Result<(), EngineError> {
    use monoplan_engine::{
        account::login::{Credentials, login},
        config::Profile,
        host::NoHostControl,
    };
    let profile =
        Profile::create_at(PathBuf::from(profile_dir)).map_err(|e| EngineError::Failed {
            message: e.to_string(),
        })?;
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| EngineError::Failed {
            message: e.to_string(),
        })?;
    rt.block_on(login(
        &profile,
        Credentials {
            server,
            email,
            password,
            device_name,
        },
        &NoHostControl,
    ))
    .map(|_| ())
    .map_err(|e| EngineError::Failed {
        message: format!("{e:#}"),
    })
}

/// Whether `email` names an account on `server`
/// (`monoplan_engine::account::login::account_exists`): what the app's
/// email-first account form asks before it shows the sign-in or the
/// create-account step. Touches no profile. Blocks for one round trip,
/// so call it off the main thread.
#[uniffi::export]
pub fn account_exists(server: String, email: String) -> Result<bool, EngineError> {
    runtime()?
        .block_on(monoplan_engine::account::login::account_exists(
            server, email,
        ))
        .map_err(|e| EngineError::Failed {
            message: format!("{e:#}"),
        })
}

/// Whether `name` matches `query` the way the search index matches a
/// list's name (`spec/search.md`): every query token prefixes some
/// token of `name`, accents and case folded; an empty query matches
/// everything. For the labels a client owns (its built-in views), which
/// the index never sees.
#[uniffi::export]
pub fn matches_name(name: String, query: String) -> bool {
    monoplan_core::matches_name(&name, &query)
}

/// The wall time (`YYYY-MM-DDTHH:MM`) in the IANA zone `zone` at the
/// instant the device-local timed `when` names
/// (`spec/calendar-plan.md` "Fixed instants"): nil when the value is
/// not timed or the tzdb does not know the zone. What the date and time
/// fields of an item fixed to a zone show, and with `[zone]` appended
/// the stored form `Engine.set_when` takes.
#[uniffi::export]
pub fn when_in_zone(when: String, zone: String) -> Option<String> {
    // `YYYY-MM-DDTHH:MM`; a bare date would parse as its midnight.
    if when.len() != 16 {
        return None;
    }
    monoplan_core::zone::wall_in_zone(&when, &zone)
}

/// A stored `when` as this device shows it: a `...[Zone]` value as
/// device-local wall time, anything else unchanged.
#[uniffi::export]
pub fn when_localized(stored: String) -> String {
    monoplan_core::zone::localize(&stored)
}

/// Sign out: stop whatever holds the profile, hold it, revoke this
/// device on the server, wipe it. What `monoplan auth logout` does, for
/// the app's Settings. The revoke is best-effort (an unreachable server
/// does not block the wipe) and its outcome is not surfaced here yet. The app stops its
/// own engine first and keeps its engine controller from restarting one
/// until this returns; `NotLoggedIn` when there was no profile.
#[uniffi::export]
pub fn logout(profile_dir: String) -> Result<(), EngineError> {
    use monoplan_engine::{account::logout, config::Profile, host::NoHostControl};
    let profile = Profile::active_at(PathBuf::from(profile_dir)).ok_or(EngineError::NotLoggedIn)?;
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| EngineError::Failed {
            message: e.to_string(),
        })?;
    rt.block_on(logout::logout(&profile, &NoHostControl))
        .map(|_| ())
        .map_err(|e| EngineError::Failed {
            message: format!("{e:#}"),
        })
}

/// Delete the account: what `monoplan auth delete-account` does once
/// the user has typed their email back and given the password, for the
/// app's Settings. Re-verifies the password with the server (a wrong
/// one changes nothing and fails with "wrong password"), deletes the
/// account (`spec/auth.md` §Account deletion), then wipes the profile
/// like `logout`. The app stops its own engine first, as for `logout`.
/// Blocks for the key derivation; call it off the main thread.
#[uniffi::export]
pub fn delete_account(profile_dir: String, password: String) -> Result<(), EngineError> {
    use monoplan_engine::{account::delete_account, config::Profile, host::NoHostControl};
    let profile = Profile::active_at(PathBuf::from(profile_dir)).ok_or(EngineError::NotLoggedIn)?;
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| EngineError::Failed {
            message: e.to_string(),
        })?;
    rt.block_on(delete_account::delete_account(
        &profile,
        &password,
        &NoHostControl,
    ))
    .map_err(|e| EngineError::Failed {
        message: format!("{e:#}"),
    })
}

/// One running engine loop. Dropping it does *not* stop the loop; call
/// `shutdown` (clean exit: persist, fold, release the lock). A loop that
/// ends on its own (a fatal error) leaves `is_running` false, and the
/// app starts a new one.
#[derive(uniffi::Object)]
pub struct Engine {
    shutdown: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
    thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// The in-process client path (`host::LocalClient`).
    client: monoplan_engine::host::LocalClient,
    /// The profile this engine runs, for `device_token`.
    profile_dir: PathBuf,
}

/// One live `Engine::observe`. Dropping it, or `cancel`, ends the
/// forwarding; the observer hears nothing more and no `stopped`.
#[derive(uniffi::Object)]
pub struct Watcher {
    cancelled: Arc<AtomicBool>,
}

#[uniffi::export]
impl Watcher {
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        self.cancel();
    }
}

/// The device's image cache (`monoplan_engine::image_cache`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ImageCacheInfo {
    /// The cap; 0 is off.
    pub limit_bytes: u64,
    pub used_bytes: u64,
    /// Where it is kept, for the app to mark as not backed up.
    pub dir: String,
}

/// The engine's sync state as the app shows it (`status::SyncStatus`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncState {
    /// Socket up and the doc open on it right now.
    pub online: bool,
    /// Unix millis of the last completed exchange with the server, on
    /// any run of the engine.
    pub last_synced_at: Option<i64>,
    /// Why the engine is offline, for a human, when it knows.
    pub offline_reason: Option<String>,
    /// No account: the engine never connects, so there is nothing to
    /// be offline from.
    pub local_only: bool,
    /// Local work the server has not confirmed yet.
    pub pending: bool,
    /// Workspaces (doc ids) whose copy on this device has forked from
    /// the server's and stopped syncing: this device's store went
    /// backwards after it had synced. Nothing repairs it; the app tells
    /// the person to export the copy or reset it from the server.
    /// Empty almost always.
    pub forked: Vec<String>,
}

impl From<monoplan_engine::status::SyncStatus> for SyncState {
    fn from(s: monoplan_engine::status::SyncStatus) -> Self {
        SyncState {
            online: s.online,
            last_synced_at: s.last_synced_at,
            offline_reason: s.offline_reason,
            local_only: s.local_only,
            pending: s.pending,
            forked: s.forked,
        }
    }
}

/// Another account with a workspace open right now.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PresentPerson {
    /// As `WorkspaceMember::account_id`.
    pub account_id: String,
    pub email: String,
}

/// Who else has one workspace open (`spec/sync-protocol.md` §Presence).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkspacePresence {
    pub doc_id: String,
    /// Never this account, never empty.
    pub people: Vec<PresentPerson>,
}

fn presence(client: &monoplan_engine::host::LocalClient) -> Vec<WorkspacePresence> {
    client
        .present()
        .into_iter()
        .map(|(doc_id, accounts)| WorkspacePresence {
            doc_id: doc_id.0.to_string(),
            people: accounts
                .into_iter()
                .map(|a| PresentPerson {
                    account_id: a.account_id.to_string(),
                    email: a.email,
                })
                .collect(),
        })
        .collect()
}

/// What a write does to the item's duration alongside its `when`
/// (`Engine::set_when`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DurationChange {
    /// Leave it to the core: a first timed `when` defaults it to 60
    /// minutes, and clearing `when` clears it.
    Keep,
    Clear,
    Minutes {
        minutes: u32,
    },
}

/// What a write does to the item's pending date suggestion alongside
/// its text (`Engine::set_text`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SuggestionChange {
    Keep,
    /// Drop it: the user's "no", or its phrase left the title.
    Clear,
    /// Raise one: a `when`-shaped value read out of the title.
    Set {
        when: String,
    },
}

/// Who is signed in on this device (`Engine::account`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AccountInfo {
    pub account_id: String,
    pub email: String,
    pub device_id: String,
    /// The server the engine syncs with.
    pub server_url: String,
}

/// One workspace the engine has open (`Engine::workspaces`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkspaceInfo {
    /// The doc's id: what a typed call's `workspace` takes, and what
    /// the rows of the reads that span workspaces are tagged with.
    pub doc_id: String,
    /// The doc's name; nil for Home and for an unnamed doc.
    pub name: Option<String>,
    /// The account's Home doc (the Personal workspace), or the one
    /// workspace of a local-only install.
    pub home: bool,
}

/// Where the engine's events go (`Engine::observe`): the app's object,
/// called from a thread of the engine's, so the app hops to its own
/// queue inside.
#[uniffi::export(with_foreign)]
pub trait EngineObserver: Send + Sync {
    /// A doc changed: a call or command committed, or remote ops were
    /// applied. Read again whatever is on screen.
    fn changed(&self);
    /// Online / offline flipped, pending work started or settled, or
    /// `last_synced_at` moved. Called once with the current state as
    /// `observe` starts.
    fn sync(&self, state: SyncState);
    /// Who else has each workspace open, every time that changes, and
    /// once as `observe` starts. The whole of it: a workspace not
    /// listed has nobody else in it. Empty while offline.
    fn presence(&self, workspaces: Vec<WorkspacePresence>);
    /// The engine loop has ended. Nothing follows.
    fn stopped(&self);
}

fn unexpected(reply: monoplan_engine::host::HostReply) -> EngineError {
    EngineError::Failed {
        message: format!("unexpected reply: {reply:?}"),
    }
}

impl Engine {
    /// One of the loop's own requests (not a doc command), with its
    /// failure as an `EngineError`.
    fn reply(
        &self,
        req: monoplan_engine::host::HostRequest,
    ) -> Result<monoplan_engine::host::HostReply, EngineError> {
        use monoplan_engine::host::HostReply;
        match self.client.request_blocking(req)? {
            HostReply::Err { message } => Err(EngineError::Failed { message }),
            other => Ok(other),
        }
    }

    /// The profile and a shared workspace's doc id, for the sharing
    /// calls: not Home (its key is the account key, so it is never
    /// shared), and only a doc this engine has open.
    fn shared(
        &self,
        doc_id: &str,
    ) -> Result<(monoplan_engine::config::Profile, monoplan_core::DocId), EngineError> {
        let info = self.client.session_blocking()?;
        if info.local_only {
            return Err(failed("sharing needs an account"));
        }
        let doc = info
            .docs
            .iter()
            .map(|d| d.doc_id)
            .find(|d| d.0.to_string() == doc_id)
            .ok_or_else(|| failed("no such workspace on this device"))?;
        if doc == info.primary_doc_id {
            return Err(failed(
                "the Personal workspace cannot be shared: its key is the account key",
            ));
        }
        let profile = monoplan_engine::config::Profile::active_at(self.profile_dir.clone())
            .ok_or(EngineError::NotLoggedIn)?;
        Ok((profile, doc))
    }

    /// The profile, for the calls that reach the server themselves.
    fn profile(&self) -> Result<monoplan_engine::config::Profile, EngineError> {
        monoplan_engine::config::Profile::active_at(self.profile_dir.clone())
            .ok_or(EngineError::NotLoggedIn)
    }

    /// Before a cross-doc move: the server copies the crossing items'
    /// attachments into the target workspace (`spec/attachments.md`
    /// "Cross-doc move"). Nothing is asked of it when they have none.
    fn copy_files_for_move(
        &self,
        items: Vec<ItemRef>,
        to: Option<String>,
    ) -> Result<(), EngineError> {
        let profile = self.profile()?;
        block(monoplan_engine::files::copy_for_move(
            &self.client,
            &profile,
            items,
            to,
        ))
    }

    fn synced(&self, req: monoplan_engine::host::HostRequest) -> Result<SyncState, EngineError> {
        match self.reply(req)? {
            monoplan_engine::host::HostReply::Synced { sync } => Ok(sync.into()),
            other => Err(unexpected(other)),
        }
    }
}

fn failed(message: impl Into<String>) -> EngineError {
    EngineError::Failed {
        message: message.into(),
    }
}

/// An async `api` call run to completion on a runtime of its own, its
/// error chain as the message.
fn block<T, E: std::fmt::Display>(
    fut: impl std::future::Future<Output = Result<T, E>>,
) -> Result<T, EngineError> {
    runtime()?
        .block_on(fut)
        .map_err(|e| failed(format!("{e:#}")))
}

/// The engine's build id (`status::build_id`): the crate version and the
/// binary's modification time, for the app's debug screen.
#[uniffi::export]
pub fn build_id() -> String {
    monoplan_engine::status::build_id()
}

#[uniffi::export]
impl Engine {
    /// Claim the profile, boot the doc, and serve on a background
    /// thread. Returns once the loop is ready (or the start failed), so
    /// call it off the main thread: booting a large doc takes a moment.
    #[uniffi::constructor]
    pub fn start(profile_dir: String) -> Result<Arc<Engine>, EngineError> {
        use monoplan_engine::{config::Profile, host};
        let profile =
            Profile::active_at(PathBuf::from(profile_dir)).ok_or(EngineError::NotLoggedIn)?;
        init_log(&profile.dir);
        let profile_dir = profile.dir.clone();
        let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel();
        type Ready = Result<host::LocalClient, EngineError>;
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Ready>();
        let thread = std::thread::Builder::new()
            .name("monoplan-engine".into())
            .spawn(move || {
                let rt = match tokio::runtime::Builder::new_multi_thread()
                    .enable_all()
                    .build()
                {
                    Ok(rt) => rt,
                    Err(e) => {
                        let _ = ready_tx.send(Err(EngineError::Failed {
                            message: e.to_string(),
                        }));
                        return;
                    }
                };
                rt.block_on(async move {
                    // No socket: the app is the engine's only client
                    // (on iOS the container paths are longer than
                    // `sun_path` allows anyway).
                    let started = match host::start(profile).await {
                        Ok(Some(s)) => s,
                        // Someone else holds the lock; the app tries
                        // again later.
                        Ok(None) => {
                            let _ = ready_tx.send(Err(EngineError::Busy));
                            return;
                        }
                        Err(e) => {
                            let _ = ready_tx.send(Err(EngineError::Failed {
                                message: format!("{e:#}"),
                            }));
                            return;
                        }
                    };
                    let (serving, client) = host::Serving::new(started);
                    let _ = ready_tx.send(Ok(client));
                    // Both ends in the log (`engine.log`): stderr is
                    // not kept on a device, and why a loop ended is the
                    // one thing a restart loop needs said.
                    tracing::info!("engine loop started");
                    match serving.run(shutdown_rx).await {
                        Ok(()) => tracing::info!("engine loop stopped"),
                        Err(e) => {
                            tracing::error!("engine loop failed: {e:#}");
                            monoplan_engine::note!("monoplan engine: {e:#}");
                        }
                    }
                });
            })
            .map_err(|e| EngineError::Failed {
                message: e.to_string(),
            })?;
        match ready_rx.recv() {
            Ok(Ok(client)) => Ok(Arc::new(Engine {
                shutdown: Mutex::new(Some(shutdown_tx)),
                thread: Mutex::new(Some(thread)),
                client,
                profile_dir,
            })),
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => Err(EngineError::Failed {
                message: "engine thread exited before reporting".into(),
            }),
        }
    }

    /// Clean exit; blocks until the loop has released the profile.
    pub fn shutdown(&self) {
        if let Some(tx) = self.shutdown.lock().unwrap().take() {
            let _ = tx.send(());
        }
        if let Some(t) = self.thread.lock().unwrap().take() {
            let _ = t.join();
        }
    }

    /// Follow the loop's watch stream (`spec/daemon-plan.md` projection
    /// tier): `observer.sync` and `observer.presence` now with the
    /// current state, then `changed` / `sync` / `presence` per event and `stopped` once when the loop
    /// ends.
    ///
    /// The forwarder is a plain thread, not a task on the engine's
    /// runtime: that runtime is dropped as soon as the loop returns,
    /// which cancels its tasks, and a forwarder cancelled between the
    /// channel closing and its next poll would never deliver the one
    /// event the app depends on to notice the engine is gone. A blocking
    /// receive sees `Closed` whatever happened to the runtime.
    pub fn observe(&self, observer: Arc<dyn EngineObserver>) -> Result<Arc<Watcher>, EngineError> {
        use monoplan_engine::status::WatchEvent;
        use tokio::sync::broadcast::error::RecvError;
        if self.client.is_stopped() {
            return Err(EngineError::Stopped);
        }
        let (sync, mut rx) = self.client.watch();
        observer.sync(sync.into());
        observer.presence(presence(&self.client));
        let client = self.client.clone();
        let cancelled = Arc::new(AtomicBool::new(false));
        let flag = cancelled.clone();
        std::thread::Builder::new()
            .name("monoplan-observe".into())
            .spawn(move || {
                loop {
                    let ev = match rx.blocking_recv() {
                        Ok(ev) => ev,
                        // Behind by more than the buffer: the backlog
                        // collapses to "something changed", as on the socket.
                        // A missed presence has no other way back.
                        Err(RecvError::Lagged(_)) => {
                            if !flag.load(Ordering::SeqCst) {
                                observer.presence(presence(&client));
                            }
                            WatchEvent::Changed
                        }
                        Err(RecvError::Closed) => {
                            if !flag.load(Ordering::SeqCst) {
                                observer.stopped();
                            }
                            return;
                        }
                    };
                    // A cancelled observer stays subscribed until the
                    // next event or the loop's end, and says nothing.
                    if flag.load(Ordering::SeqCst) {
                        return;
                    }
                    match ev {
                        WatchEvent::Changed => observer.changed(),
                        WatchEvent::Sync(s) => observer.sync(s.into()),
                        WatchEvent::Presence => observer.presence(presence(&client)),
                    }
                }
            })
            .map_err(|e| EngineError::Failed {
                message: e.to_string(),
            })?;
        Ok(Arc::new(Watcher { cancelled }))
    }

    // ----- typed calls (`monoplan_api`) -----
    //
    // Each runs on the engine loop against the doc `workspace` names
    // (a `-w` selector: name or doc id; nil is Home) and blocks for
    // its answer, so call them off the main thread. A write is durable
    // when it returns, and `EngineObserver::changed` follows.

    /// The workspace's lists, in order, each with its open count.
    pub fn lists(
        &self,
        workspace: Option<String>,
        filter: ListFilter,
    ) -> Result<Vec<ListInfo>, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::lists::lists(cx, filter))?)
    }

    /// The items of `list` in order, binned ones left out; closed ones
    /// only with `include_done`.
    pub fn items(
        &self,
        workspace: Option<String>,
        list: String,
        include_done: bool,
    ) -> Result<Vec<Item>, EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::items(cx, &list, include_done)
        })?)
    }

    /// Add an item to `list` (at the top with `top`, else the end) and
    /// return its id.
    pub fn add_item(
        &self,
        workspace: Option<String>,
        list: String,
        text: String,
        top: bool,
    ) -> Result<String, EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            let mut ids = api::items::add_items(cx, &list, &[text], top)?;
            Ok(ids.remove(0))
        })?)
    }

    /// Capture: add an item to `list` (at the top with `top`, else the
    /// end) with `fields` already on it, and return its id. One call,
    /// so one undo step.
    pub fn capture_item(
        &self,
        workspace: Option<String>,
        list: String,
        text: String,
        top: bool,
        fields: NewItemFields,
    ) -> Result<String, EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::capture(cx, &list, &text, top, fields)
        })?)
    }

    /// Tick or untick an item: `Done`, or back to the open lane it was
    /// closed from (Backlog when it names none).
    pub fn set_done(
        &self,
        workspace: Option<String>,
        id: String,
        done: bool,
    ) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::set_done(cx, &id, done))?)
    }

    /// One item, whatever its state, with its notes, its list's name
    /// and emoji and whether it is starred: an item's page.
    pub fn item(&self, workspace: Option<String>, id: String) -> Result<ItemInfo, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::item(cx, &id))?)
    }

    /// Move an item to any of the six workflow states.
    pub fn set_state(
        &self,
        workspace: Option<String>,
        id: String,
        state: ItemState,
    ) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::set_state(cx, &id, state))?)
    }

    /// Retitle an item, and in the same call raise or drop the date
    /// suggestion the new title brings.
    pub fn set_text(
        &self,
        workspace: Option<String>,
        id: String,
        text: String,
        suggestion: SuggestionChange,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_text(cx, &id, &text)?;
            match &suggestion {
                SuggestionChange::Keep => Ok(()),
                SuggestionChange::Clear => api::items::set_when_suggested(cx, &id, None),
                SuggestionChange::Set { when } => {
                    api::items::set_when_suggested(cx, &id, Some(when))
                }
            }
        })?)
    }

    /// Write a notes editor's change (`spec/notes-plan.md` "Native
    /// clients"): `base` is the notes as the editor last had them from
    /// the engine, `text` what it holds now. The change between the
    /// two is merged onto the notes as they stand, so an edit that
    /// landed from elsewhere since `base` is kept, and the answer is
    /// the notes as this left them. An editor that writes as it goes
    /// passes the text it last wrote as the next `base`.
    ///
    /// Not a step of the item's other undo: typing is the text view's
    /// own to undo while it has the caret, and after that the writes
    /// of one `session` (any number the app makes up per stretch of
    /// editing) are one `undo`.
    pub fn edit_notes(
        &self,
        workspace: Option<String>,
        id: String,
        base: String,
        text: String,
        session: u64,
    ) -> Result<String, EngineError> {
        Ok(self
            .client
            .edit_notes_blocking(workspace, id, base, text, session)?)
    }

    /// Raise a date suggestion (`when`-shaped) on an item, or dismiss
    /// the pending one (nil). The yes is `set_when` with the suggested
    /// value: any date set clears the suggestion.
    pub fn set_when_suggested(
        &self,
        workspace: Option<String>,
        id: String,
        when: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_when_suggested(cx, &id, when.as_deref())
        })?)
    }

    /// Set an item's planned date or clear it (nil), then apply
    /// `duration`: `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM` (wall time on this
    /// device; an item fixed to a zone stays in it), or
    /// `YYYY-MM-DDTHH:MM[Zone]` (that time in that zone).
    pub fn set_when(
        &self,
        workspace: Option<String>,
        id: String,
        when: Option<String>,
        duration: DurationChange,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_when(cx, &id, when.as_deref())?;
            match duration {
                DurationChange::Keep => Ok(()),
                DurationChange::Clear => api::items::set_duration(cx, &id, None),
                DurationChange::Minutes { minutes } => {
                    api::items::set_duration(cx, &id, Some(minutes))
                }
            }
        })?)
    }

    /// Fix an item's timed `when` to an IANA zone, keeping its clock
    /// digits, or make it floating again at the time this device shows
    /// (nil).
    pub fn set_when_zone(
        &self,
        workspace: Option<String>,
        id: String,
        zone: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_when_zone(cx, &id, zone.as_deref())
        })?)
    }

    /// Mark an item an event (it needs a date: the date then goes by
    /// instead of going overdue), or a task again.
    pub fn set_event(
        &self,
        workspace: Option<String>,
        id: String,
        event: bool,
    ) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::set_event(cx, &id, event))?)
    }

    /// Set how an event repeats, or stop it (nil). Only an event
    /// repeats: making it a task, or clearing its date, drops the rule.
    pub fn set_repeat(
        &self,
        workspace: Option<String>,
        id: String,
        rule: Option<RepeatRule>,
    ) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::set_repeat(cx, &id, rule))?)
    }

    /// Set an item's duration in whole minutes, or clear it (nil).
    pub fn set_duration(
        &self,
        workspace: Option<String>,
        id: String,
        minutes: Option<u32>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_duration(cx, &id, minutes)
        })?)
    }

    /// Assign an item to one member of its workspace by account id
    /// (`workspace_members`), or unassign it (nil).
    pub fn set_assignee(
        &self,
        workspace: Option<String>,
        id: String,
        assignee: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_assignee(cx, &id, assignee.as_deref())
        })?)
    }

    /// Set an item's place, or clear it (nil). A place with
    /// coordinates or an address is written as given; a bare label
    /// takes a known place of that label whole unless `exact`.
    pub fn set_place(
        &self,
        workspace: Option<String>,
        id: String,
        place: Option<Place>,
        exact: bool,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_place(cx, &id, place, exact)
        })?)
    }

    /// Move an item to another list of its workspace, at the end.
    pub fn move_item(
        &self,
        workspace: Option<String>,
        id: String,
        list: String,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::move_item(cx, &id, Some(&list), None)
        })?)
    }

    /// Reorder an item within its own list, to the 1-based slot it
    /// ends up in among the list's open items.
    pub fn reorder_item(
        &self,
        workspace: Option<String>,
        id: String,
        pos: u32,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::move_item(cx, &id, None, Some(pos as usize))
        })?)
    }

    /// Star an item (at the top of Starred) or unstar it. Starred is
    /// Home's, whatever `workspace` the item is in.
    pub fn set_starred(
        &self,
        workspace: Option<String>,
        id: String,
        starred: bool,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            if starred {
                api::items::star(cx, &id, 0)
            } else {
                api::items::unstar(cx, &id)
            }
        })?)
    }

    /// Ask for or stop an alert on arriving at an item's place
    /// (`spec/place-alerts.md`). The account's own choice, held in
    /// Home whatever `workspace` the item is in; on needs a place with
    /// coordinates.
    pub fn set_place_alert(
        &self,
        workspace: Option<String>,
        id: String,
        on: bool,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::items::set_place_alert(cx, &id, on)
        })?)
    }

    /// The ids of the items the account asked to be alerted at, in no
    /// order.
    pub fn place_alert_ids(&self) -> Result<Vec<String>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, api::places::place_alert_ids)?)
    }

    /// Send an item to the bin, or restore it; its workflow state is
    /// kept under the mask.
    pub fn set_binned(
        &self,
        workspace: Option<String>,
        id: String,
        binned: bool,
    ) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::set_binned(cx, &id, binned))?)
    }

    /// Copy an item beside itself in its own list and return the
    /// copy's id. `star` also stars the copy of a starred item,
    /// directly below it.
    pub fn duplicate_item(
        &self,
        workspace: Option<String>,
        id: String,
        star: bool,
    ) -> Result<String, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::duplicate(cx, &id, star))?)
    }

    /// `items`, of any workspace, in the order given, as the clipboard
    /// takes them (`monoplan_core::clip`, the web's `itemClip.ts`):
    /// plain text, html carrying the payload, and the payload alone.
    /// With `done_log` the text is the Done view's stamped log lines.
    pub fn copy_items(
        &self,
        items: Vec<ItemRef>,
        done_log: bool,
    ) -> Result<ClipPayloads, EngineError> {
        Ok(self
            .client
            .call_blocking(None, move |cx| api::clip::copy(cx, &items, done_log))?)
    }

    /// Paste `board` into `list` of the workspace: clones of copied
    /// items with their details, or one item a line of plain text,
    /// directly below `after` (an open item of the list) or at the end.
    /// `lane`, a board's lane pasted into, is every clone's state
    /// instead, Done included. The new ids. One undo step.
    pub fn paste_items(
        &self,
        workspace: Option<String>,
        list: String,
        after: Option<String>,
        board: PastedClip,
        lane: Option<ItemState>,
    ) -> Result<Vec<String>, EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::clip::paste(cx, &list, after.as_deref(), board, lane)
        })?)
    }

    /// Paste `board` into Starred: each clone filed where its copy came
    /// from (Home's Inbox when that is gone) and starred directly below
    /// `after` (nil: the top). The new items. One undo step.
    pub fn paste_starred(
        &self,
        after: Option<String>,
        board: PastedClip,
    ) -> Result<Vec<ItemRef>, EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::clip::paste_starred(cx, after.as_deref(), board)
        })?)
    }

    /// Add a list at the end of the workspace's lists; its id.
    pub fn add_list(&self, workspace: Option<String>, name: String) -> Result<String, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::lists::add_list(cx, &name))?)
    }

    /// The workspace as JSON (`spec/data-model.md` "JSON export /
    /// import"): its lists and items, readable and lossy, what Import
    /// JSON takes back.
    pub fn export_json(&self, workspace: Option<String>) -> Result<String, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, api::json::export_json)?)
    }

    /// Add an export's lists and items to the workspace; rows already
    /// there by id are left alone, so importing twice adds nothing.
    /// One undo step. An invalid file is refused whole.
    pub fn import_json(
        &self,
        workspace: Option<String>,
        json: String,
    ) -> Result<ImportCounts, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::json::import_json(cx, &json))?)
    }

    /// Rename a user-created list.
    pub fn rename_list(
        &self,
        workspace: Option<String>,
        list: String,
        name: String,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::lists::rename_list(cx, &list, &name)
        })?)
    }

    /// Rename a shared workspace (its `doc_id` as `workspace`), for
    /// every member. Home and a blank name are refused.
    pub fn rename_workspace(&self, workspace: String, name: String) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(Some(workspace), move |cx| {
            api::lists::rename_workspace(cx, &name)
        })?)
    }

    /// Set a user-created list's emoji, or clear it (nil).
    pub fn set_list_icon(
        &self,
        workspace: Option<String>,
        list: String,
        icon: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::lists::set_list_icon(cx, &list, icon.as_deref())
        })?)
    }

    /// Archive a user-created list (its items are kept), or restore it.
    pub fn set_list_archived(
        &self,
        workspace: Option<String>,
        list: String,
        archived: bool,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::lists::set_list_archived(cx, &list, archived)
        })?)
    }

    /// Delete a user-created list: its row goes and every item it held
    /// is left with no list (Inbox); with `ToBin`, what the apps pass,
    /// its open items are binned too. One undo step restores the list
    /// and its items (`spec/inbox-plan.md`).
    pub fn delete_list(
        &self,
        workspace: Option<String>,
        list: String,
        mode: api::lists::DeleteMode,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::lists::delete_list(cx, &list, mode)
        })?)
    }

    // ----- drag and drop (spec/mac-dnd-plan.md) -----
    //
    // One method per gesture, so a drop of many rows is one action and
    // one Undo. A reorder names its slot by `before`, the row the block
    // lands directly above (nil: the end).

    /// Reorder within the rows' own list: `ids` become one block, in
    /// list order, directly above `before`.
    pub fn reorder_items(
        &self,
        workspace: Option<String>,
        ids: Vec<String>,
        before: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::moves::reorder_items(cx, &ids, before.as_deref())
        })?)
    }

    /// Board: drop the cards `ids` (one lane's, of one list) into the
    /// lane `state` of their list, above its card `before` (nil: the
    /// lane's end). Into Done the cards are done; out of it they take
    /// `state` at the place they kept; between or within open lanes
    /// they take `state` and the slot (`spec/board.md` "Interactions").
    pub fn move_to_lane(
        &self,
        workspace: Option<String>,
        ids: Vec<String>,
        state: ItemState,
        before: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::moves::move_to_lane(cx, &ids, state, before.as_deref())
        })?)
    }

    /// Land `ids`, in the order given, as one block from the 0-based
    /// open `index` of `list` (a drop onto a sidebar list passes 0).
    /// Binned rows are restored; Done rows stay Done.
    pub fn move_items(
        &self,
        workspace: Option<String>,
        ids: Vec<String>,
        list: String,
        index: u32,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::moves::move_items(cx, &ids, &list, index as usize)
        })?)
    }

    /// Move an item to `list` of another workspace (`to`; nil is
    /// Home), at the end of its open items: the id is kept, a star
    /// follows it, and Undo takes the whole move back
    /// (spec/sharing-plan.md "Cross-doc move"). The caller confirms
    /// first when the audience changes. An item with attachments needs
    /// the server, which copies them across first; if that fails
    /// nothing moves.
    pub fn move_item_across(
        &self,
        item: ItemRef,
        to: Option<String>,
        list: String,
    ) -> Result<(), EngineError> {
        self.copy_files_for_move(vec![item.clone()], to.clone())?;
        Ok(self.client.call_blocking(None, move |cx| {
            api::moves::move_item_across(cx, &item, to.as_deref(), &list)
        })?)
    }

    /// `move_items` for rows of any workspace (a drop from Starred, or
    /// onto another workspace's list): `items`, in the order given,
    /// land from the 0-based `index` of `list` in the workspace `to`
    /// names (nil is Home). Rows of other workspaces cross over with
    /// their ids and stars. One undo step. Whether the audience changes
    /// is the caller's to ask first. Attachments cross as in
    /// [`move_item_across`](Self::move_item_across).
    pub fn move_items_across(
        &self,
        items: Vec<ItemRef>,
        to: Option<String>,
        list: String,
        index: u32,
    ) -> Result<(), EngineError> {
        self.copy_files_for_move(items.clone(), to.clone())?;
        Ok(self.client.call_blocking(None, move |cx| {
            api::moves::move_items_across(cx, &items, to.as_deref(), &list, index as usize)
        })?)
    }

    /// Reorder Starred: `ids` become one block directly above
    /// `before`, a starred id. Hidden entries keep their place.
    pub fn reorder_starred(
        &self,
        ids: Vec<String>,
        before: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::moves::reorder_starred(cx, &ids, before.as_deref())
        })?)
    }

    /// Reorder the workspace's lists: `ids` become one block directly
    /// above `before`.
    pub fn move_lists(
        &self,
        workspace: Option<String>,
        ids: Vec<String>,
        before: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::moves::move_lists(cx, &ids, before.as_deref())
        })?)
    }

    /// Place a list in the sidebar tree (`spec/nested-lists-plan.md`):
    /// under `parent` (`None`: top level), directly above the sibling
    /// `before` in that group (`None`: the group's end). One undo step.
    pub fn place_list(
        &self,
        workspace: Option<String>,
        id: String,
        parent: Option<String>,
        before: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::moves::place_list(cx, &id, parent.as_deref(), before.as_deref())
        })?)
    }

    /// Bin or restore rows from any workspace; rows already so are
    /// skipped.
    pub fn set_binned_many(&self, items: Vec<ItemRef>, binned: bool) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::moves::set_binned_many(cx, &items, binned)
        })?)
    }

    /// Set the planned dates of rows from any workspace, durations
    /// kept, as one Undo step; rows gone are skipped. A repeating
    /// event's occurrence (`ItemWhen.from`) moves its whole series.
    pub fn set_when_many(&self, items: Vec<ItemWhen>) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(None, move |cx| api::moves::set_when_many(cx, &items))?)
    }

    /// Star rows from any workspace, on top of Starred in the order
    /// given; already starred or not Open are skipped.
    pub fn star_items(&self, items: Vec<ItemRef>) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(None, move |cx| api::moves::star_items(cx, &items))?)
    }

    /// Untick a row Starred still shows: reopen it and star it again
    /// directly above `before`, a starred id (`None`: the end), as one
    /// undo step.
    pub fn reopen_into_starred(
        &self,
        item: ItemRef,
        before: Option<String>,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::moves::reopen_into_starred(cx, &item, before.as_deref())
        })?)
    }

    // The reads below span every open workspace: they take none, and
    // their rows carry the workspace each came from.

    /// The agenda over every workspace (minus those hidden from the
    /// calendar), in date order: each non-empty day gone by, back to
    /// `past_days` before today (0 for none, and then Today is
    /// first); Today, always there; then each non-empty day up to
    /// `days` past today. A done task is not on it; a done event is.
    /// A span is on its start day alone (the tray's reading); the
    /// Calendar page reads [`calendar`](Self::calendar).
    pub fn agenda(&self, days: u32, past_days: u32) -> Result<Vec<AgendaGroup>, EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::agenda::agenda(
                cx,
                &AgendaQuery {
                    days,
                    past_days,
                    today: None,
                    everywhere: true,
                    spread: false,
                    repeats_to: None,
                },
            )
        })?)
    }

    /// The Calendar page (`api::agenda::calendar`): the days gone by
    /// that something was on, Overdue as its own group, Today, then
    /// the days ahead, empty ones filled in for two weeks unless
    /// `options.hide_empty_days`; a span on each of its days. Each row
    /// carries what it means on its day (`day`, `past`, `shows_check`,
    /// `span_label`, `lane`), for the app to draw.
    pub fn calendar(&self, options: CalendarOptions) -> Result<Vec<AgendaGroup>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, move |cx| api::agenda::calendar(cx, None, options))?)
    }

    /// The days the mini calendar underlines (`YYYY-MM-DD`): those with
    /// an event on them, over the workspaces `calendar` shows.
    pub fn event_days(&self) -> Result<Vec<String>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, |cx| api::agenda::event_days(cx, None))?)
    }

    /// The Calendar nav entry's count: Open items owed or on today
    /// (a task `when` that is over, a `when` on today) over the workspaces `agenda` covers.
    /// The web's Upcoming badge, by the same rule.
    pub fn calendar_count(&self) -> Result<u32, EngineError> {
        Ok(self
            .client
            .call_blocking(None, |cx| api::agenda::attention_count(cx, None))?)
    }

    /// The Calendar filter's checked workspaces (none checked is every
    /// workspace), read off Home's synced `calendar_hidden_docs`, the
    /// set the web's Upcoming filter writes too.
    pub fn calendar_checked_docs(&self) -> Result<Vec<String>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, api::agenda::calendar_checked_docs)?)
    }

    /// Make `checked` the Calendar filter's checked workspaces: the
    /// rest are hidden from `agenda` and `calendar`, or none when none
    /// (or all) are checked.
    pub fn set_calendar_checked_docs(&self, checked: Vec<String>) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::agenda::set_calendar_checked_docs(cx, &checked)
        })?)
    }

    /// [`agenda`](Self::agenda) as the JSON `monoplan agenda --all
    /// --json` prints: the file format of the home-screen widget's
    /// snapshot, which the app leaves for it and never parses. From
    /// today on: the widget shows no days gone by, and no done tasks.
    pub fn agenda_json(&self, days: u32) -> Result<String, EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::agenda::agenda_json(
                cx,
                &AgendaQuery {
                    days,
                    past_days: 0,
                    today: None,
                    everywhere: true,
                    spread: false,
                    repeats_to: None,
                },
            )
        })?)
    }

    /// Starred in full: Home's curated order, each cross-workspace
    /// entry resolved, rows tagged with their workspace and list.
    pub fn starred(&self) -> Result<Vec<StarredItem>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, api::starred::starred_everywhere)?)
    }

    /// Reorder a starred item to directly under `after`, another
    /// starred item, or to the top (nil). A neighbour, not a position:
    /// a position counts entries the resolved lens does not show.
    pub fn move_starred(&self, id: String, after: Option<String>) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::starred::move_starred(cx, &id, None, after.as_deref())
        })?)
    }

    /// Every workspace's binned items, newest binned first.
    pub fn binned(&self) -> Result<Vec<BinEntry>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, api::bin::binned_everywhere)?)
    }

    /// Search every workspace: lists above items, each by relevance,
    /// at most `limit`. An empty query finds nothing.
    pub fn find(&self, query: String, limit: u32) -> Result<Vec<FindHit>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, move |cx| api::find::find(cx, &query, limit as usize))?)
    }

    /// The account's known places matching `query` (all when empty),
    /// most recently used first; at most `limit`, 0 being no limit.
    pub fn places(&self, query: String, limit: u32) -> Result<Vec<PlaceSuggestion>, EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::places::places(cx, &query, limit as usize)
        })?)
    }

    /// The Open items that carry a place, every workspace; with
    /// `closed`, the closed ones (not binned) too.
    pub fn placed_items(&self, closed: bool) -> Result<Vec<LocatedItem>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, move |cx| api::places::placed_items(cx, "", 0, closed))?)
    }

    /// The open items assigned to this account in every open
    /// workspace, tasks and events alike, each tagged with its
    /// workspace: dated ones first by their `when`, then the rest newest first
    /// (spec/sharing-plan.md "Assignment").
    pub fn assigned(&self) -> Result<Vec<AssignedEntry>, EngineError> {
        Ok(self.client.call_blocking(None, api::assigned::assigned)?)
    }

    /// The combined Inbox as one queue, oldest first, each row tagged
    /// with its workspace (spec/inbox-plan.md "One Inbox"): the
    /// workspaces `filter` names (doc ids), or every open one when it
    /// is empty or names none that is open. Newest first is the
    /// device's preference: reverse it.
    pub fn inbox(&self, filter: Vec<String>) -> Result<Vec<InboxEntry>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, move |cx| api::inbox::inbox(cx, &filter))?)
    }

    /// What this device may remind about: every open workspace's Open
    /// items with a timed `when` still ahead, soonest first, tasks and
    /// events alike. When each fires is the device's setting
    /// (spec/reminders.md).
    pub fn reminders(&self) -> Result<Vec<Reminder>, EngineError> {
        Ok(self
            .client
            .call_blocking(None, |cx| api::reminders::reminders(cx, None))?)
    }

    /// Done across every workspace that `filter` admits (an empty
    /// facet admits all): the newest `limit` rows, newest first, each
    /// tagged with its workspace. A full `limit` back means there may
    /// be more.
    pub fn done_everywhere(
        &self,
        filter: DoneFilter,
        limit: u32,
    ) -> Result<Vec<DoneEntry>, EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::done::done_everywhere(cx, &filter, Some(limit as usize))
        })?)
    }

    /// How many rows `done_everywhere` would return with no limit.
    pub fn done_count_everywhere(&self, filter: DoneFilter) -> Result<u32, EngineError> {
        Ok(self.client.call_blocking(None, move |cx| {
            api::done::done_count_everywhere(cx, &filter)
        })?)
    }

    // Back to one workspace.

    /// The workspace's newest `limit` Done items across every list,
    /// newest first by the moment each entered Done. A full `limit`
    /// back means there may be more.
    pub fn done(&self, workspace: Option<String>, limit: u32) -> Result<Vec<Item>, EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::done::done(cx, None, Some(limit as usize))
        })?)
    }

    /// How many Done items the workspace holds in all.
    pub fn done_count(&self, workspace: Option<String>) -> Result<u32, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, |cx| api::done::done_count(cx, None))?)
    }

    /// Hard-delete one binned item. One not in the bin is refused.
    pub fn delete_binned(&self, workspace: Option<String>, id: String) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::bin::delete_binned(cx, &id))?)
    }

    /// Hard-delete every binned item of the workspace; how many went.
    pub fn empty_bin(&self, workspace: Option<String>) -> Result<u32, EngineError> {
        Ok(self.client.call_blocking(workspace, api::bin::empty_bin)?)
    }

    // ----- attachments (`monoplan_engine::files`, spec/attachments.md) -----
    //
    // The bytes are the server's: attaching and opening wait on it, so
    // call them off the main thread and off the queue the doc calls
    // are made on. Both need an account and a connection. The engine
    // purges removed files on its own.

    /// Upload the file at `path` and attach it to the workspace, under
    /// `name` (cleaned of what the doc refuses) and `mime` (empty when
    /// unknown); the new file's id. At most 25 MiB. `width` and `height`
    /// are an image's, in pixels.
    /// `EngineObserver::changed` follows once the entry is in the doc.
    #[allow(clippy::too_many_arguments)]
    #[uniffi::method(default(width = None, height = None))]
    pub fn attach_file(
        &self,
        workspace: Option<String>,
        path: String,
        name: String,
        mime: String,
        width: Option<u32>,
        height: Option<u32>,
    ) -> Result<String, EngineError> {
        let profile = self.profile()?;
        block(monoplan_engine::files::attach(
            &self.client,
            &profile,
            workspace,
            std::path::Path::new(&path),
            &name,
            &mime,
            width.zip(height),
        ))
    }

    /// The account's attachment allowance, what it has used, and which
    /// workspaces have no room. Asks the server each time.
    pub fn storage(&self) -> Result<api::files::StorageUsage, EngineError> {
        let profile = self.profile()?;
        block(monoplan_engine::files::storage(&profile))
    }

    /// Fetch an attachment and write its decrypted bytes to `dest`, a
    /// temp file of the app's. Nothing is cached: every call fetches.
    pub fn fetch_file(
        &self,
        workspace: Option<String>,
        file_id: String,
        dest: String,
    ) -> Result<(), EngineError> {
        let profile = self.profile()?;
        block(monoplan_engine::files::fetch(
            &self.client,
            &profile,
            workspace,
            file_id,
            std::path::Path::new(&dest),
        ))
    }

    /// The bytes of a picture the notes name, to be drawn: from this
    /// device's image cache, else fetched and then kept there. None
    /// when the file is not a PNG, JPEG, GIF or WebP by its bytes: it
    /// is then drawn as a file and never opened.
    pub fn fetch_image(
        &self,
        workspace: Option<String>,
        file_id: String,
    ) -> Result<Option<Vec<u8>>, EngineError> {
        let profile = self.profile()?;
        block(monoplan_engine::files::fetch_image(
            &self.client,
            &profile,
            workspace,
            file_id,
        ))
    }

    /// The device's image cache (`spec/attachments.md` "Image cache"):
    /// its cap and what it holds now.
    pub fn image_cache(&self) -> ImageCacheInfo {
        let cache = monoplan_engine::image_cache::ImageCache::at(&self.profile_dir);
        ImageCacheInfo {
            limit_bytes: cache.limit(),
            used_bytes: cache.used(),
            dir: cache.dir().to_string_lossy().into_owned(),
        }
    }

    /// Set the image cache's cap in bytes, a setting of this device
    /// alone. What is over it goes at once; 0 turns the cache off.
    pub fn set_image_cache_limit(&self, bytes: u64) -> Result<(), EngineError> {
        monoplan_engine::image_cache::ImageCache::at(&self.profile_dir)
            .set_limit(bytes)
            .map_err(|e| failed(format!("image cache: {e}")))
    }

    /// Empty the image cache. Its cap stays.
    pub fn clear_image_cache(&self) {
        monoplan_engine::image_cache::ImageCache::at(&self.profile_dir).clear();
    }

    /// A live attachment by its id, whichever item owns it: what a file
    /// named in the notes is. None when the workspace holds no such file.
    pub fn file(
        &self,
        workspace: Option<String>,
        file_id: String,
    ) -> Result<Option<api::items::ItemFile>, EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| Ok(api::items::file(cx, &file_id)))?)
    }

    /// Remove an attachment for good: not an undo step, and the server
    /// destroys the bytes once the removal has synced. Ask first.
    pub fn remove_file(
        &self,
        workspace: Option<String>,
        file_id: String,
    ) -> Result<(), EngineError> {
        Ok(self
            .client
            .call_blocking(workspace, move |cx| api::items::remove_file(cx, &file_id))?)
    }

    /// Every attachment of every open workspace's items, binned ones'
    /// included, newest attached first, each with its item and its
    /// workspace (spec/attachments.md "Files page").
    pub fn files(&self) -> Result<Vec<FileEntry>, EngineError> {
        Ok(self.client.call_blocking(None, api::files::files)?)
    }

    /// Rename an attachment by the part of its name before the suffix,
    /// which is kept (`FileEntry.suffix`). One undo step; a stem with
    /// nothing in it, or the one the file has, changes nothing.
    pub fn rename_file(
        &self,
        workspace: Option<String>,
        file_id: String,
        stem: String,
    ) -> Result<(), EngineError> {
        Ok(self.client.call_blocking(workspace, move |cx| {
            api::files::rename_file(cx, &file_id, &stem)
        })?)
    }

    // ----- undo / redo (`monoplan_api::undo`) -----
    //
    // One history over every open workspace, kept by the loop: each
    // typed call above that wrote is one action, and Undo takes back
    // the newest wherever it was made. Text a field is editing has its
    // own undo in the app; these are the doc's.

    /// Take back the newest action. False when there was none.
    pub fn undo(&self) -> Result<bool, EngineError> {
        Ok(self.client.undo_blocking(false)?)
    }

    /// Do again the newest undone action. False when there was none.
    pub fn redo(&self) -> Result<bool, EngineError> {
        Ok(self.client.undo_blocking(true)?)
    }

    /// Whether there is an action to undo, as of the loop's last
    /// command. Never blocks: for validating a menu item on the main
    /// thread.
    pub fn can_undo(&self) -> bool {
        self.client.undo_state().0
    }

    /// As [`can_undo`](Self::can_undo), for redo.
    pub fn can_redo(&self) -> bool {
        self.client.undo_state().1
    }

    // ----- the engine itself -----

    /// Push now and report whether the server answers. Waits out a
    /// connect that is under way; a local-only workspace answers at
    /// once.
    pub fn sync(&self) -> Result<SyncState, EngineError> {
        self.synced(monoplan_engine::host::HostRequest::Sync)
    }

    /// The network changed under the engine (path change, wake): drop
    /// the socket and connect again now. Answers with the state as of
    /// the drop; `EngineObserver::sync` reports the reconnect.
    pub fn reconnect(&self) -> Result<SyncState, EngineError> {
        self.synced(monoplan_engine::host::HostRequest::Reconnect)
    }

    /// Who is signed in; nil for a local-only workspace.
    pub fn account(&self) -> Result<Option<AccountInfo>, EngineError> {
        let info = self.client.session_blocking()?;
        Ok((!info.local_only).then_some(AccountInfo {
            account_id: info.account_id,
            email: info.email,
            device_id: info.device_id,
            server_url: info.server_url,
        }))
    }

    /// Every workspace the engine has open, Home first.
    pub fn workspaces(&self) -> Result<Vec<WorkspaceInfo>, EngineError> {
        let info = self.client.session_blocking()?;
        Ok(info
            .docs
            .into_iter()
            .map(|d| WorkspaceInfo {
                home: d.doc_id == info.primary_doc_id,
                doc_id: d.doc_id.0.to_string(),
                name: d.name,
            })
            .collect())
    }

    /// Create a workspace the account owns, by name, and open it; its
    /// doc id. Needs an account.
    pub fn create_workspace(&self, name: String) -> Result<String, EngineError> {
        use monoplan_engine::host::{HostReply, HostRequest};
        match self.reply(HostRequest::CreateWorkspace { name })? {
            HostReply::WorkspaceCreated { doc_id, .. } => Ok(doc_id),
            other => Err(unexpected(other)),
        }
    }

    /// Delete a workspace the account owns, on the server and on every
    /// device. The server refuses one that is not ours or still has
    /// other members; Home is never deleted.
    pub fn delete_workspace(&self, doc_id: String) -> Result<(), EngineError> {
        use monoplan_engine::host::{HostReply, HostRequest};
        match self.reply(HostRequest::DeleteWorkspace { workspace: doc_id })? {
            HostReply::WorkspaceDeleted { .. } => Ok(()),
            other => Err(unexpected(other)),
        }
    }

    // ----- sharing (`monoplan_engine::sharing`) -----
    //
    // HTTP round trips on the device token, not loop calls: they never
    // wait behind the engine, and the engine never waits behind them.
    // Each blocks for the server, so call it off the main thread and
    // off the queue the doc calls are made on. `doc_id` is a shared
    // workspace's; Home is refused here, as the server would.

    /// The workspace's active members. Any member may ask.
    pub fn workspace_members(&self, doc_id: String) -> Result<Vec<WorkspaceMember>, EngineError> {
        let (profile, doc) = self.shared(&doc_id)?;
        block(monoplan_engine::sharing::members(&profile, doc))
    }

    /// The workspace's unused, unexpired invite links (owner only).
    pub fn pending_invites(&self, doc_id: String) -> Result<Vec<PendingInvite>, EngineError> {
        let (profile, doc) = self.shared(&doc_id)?;
        block(monoplan_engine::sharing::pending_invites(&profile, doc))
    }

    /// Issue a single-use invite link (owner only): the returned link
    /// is the only copy there will be.
    pub fn create_invite(&self, doc_id: String) -> Result<IssuedInvite, EngineError> {
        let (profile, doc) = self.shared(&doc_id)?;
        block(monoplan_engine::sharing::create_invite(&profile, doc, None))
    }

    /// Revoke an unused invite link.
    pub fn revoke_invite(&self, doc_id: String, invite_id: String) -> Result<(), EngineError> {
        let (profile, doc) = self.shared(&doc_id)?;
        block(monoplan_engine::sharing::revoke_invite(
            &profile, doc, &invite_id,
        ))
    }

    /// Remove another member (owner only; never the last owner).
    pub fn remove_member(&self, doc_id: String, account_id: String) -> Result<(), EngineError> {
        let (profile, doc) = self.shared(&doc_id)?;
        block(monoplan_engine::sharing::remove_member(
            &profile,
            doc,
            &account_id,
        ))
    }

    /// Leave a workspace this account does not own. The engine forgets
    /// it when the server's `DocClosed` arrives, and
    /// `EngineObserver::changed` follows.
    pub fn leave_workspace(&self, doc_id: String) -> Result<(), EngineError> {
        let (profile, doc) = self.shared(&doc_id)?;
        let account_id = self.client.session_blocking()?.account_id;
        block(monoplan_engine::sharing::leave(&profile, doc, &account_id))
    }

    /// This device's server token, for the app's own HTTP calls (the
    /// Mac's Devices pane: `Authorization: Bearer`, `spec/auth.md`).
    /// Read from the profile on each call; nil for a local-only
    /// workspace.
    pub fn device_token(&self) -> Option<String> {
        use monoplan_engine::config::Profile;
        Profile::active_at(self.profile_dir.clone())?
            .read_secrets()
            .ok()?
            .device_token
    }

    /// Still serving? False once the loop has ended, from the moment it
    /// ends: the
    /// thread is still unwinding then, and a request to it would only
    /// get `Stopped`, so the app must not hand this engine to a new
    /// caller meanwhile.
    pub fn is_running(&self) -> bool {
        !self.client.is_stopped()
            && self
                .thread
                .lock()
                .unwrap()
                .as_ref()
                .is_some_and(|t| !t.is_finished())
    }
}
