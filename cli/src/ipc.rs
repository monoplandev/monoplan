//! Client ↔ daemon protocol (`spec/daemon-plan.md` "IPC protocol").
//!
//! A Unix domain socket in the profile dir carrying length-prefixed
//! MessagePack frames: `u32` big-endian payload length, then the
//! `rmp-serde` encoding of [`Request`] / [`Reply`]. The protocol is
//! the command surface, not raw ops: the daemon owns the doc, clients
//! send a parsed command and get back what the one-shot CLI would have
//! printed. Auth is the socket file's mode plus a peer-uid check on
//! accept.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::commands::DocCmd;

/// Upper bound on one frame; a doc export at the perf limits is a few
/// MB, so this is a sanity cap against a garbage length prefix, not a
/// budget.
pub const MAX_FRAME: u32 = 64 * 1024 * 1024;

const SOCKET_FILE: &str = "engine.sock";
/// `sun_path` is 104 bytes on macOS (108 on Linux) including the NUL;
/// stay under the smaller one with margin for the fallback decision.
const MAX_SOCKET_PATH: usize = 100;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum Request {
    /// First frame on every connection. The daemon answers with its own
    /// build id; a mismatch means the client restarts it.
    Hello { build_id: String },
    /// Run a doc command in a workspace; the reply carries its
    /// rendered output. `workspace` is the `-w` selector (name or doc
    /// id, `spec/cli.md` §Workspaces); absent on the wire means Home.
    Doc {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        workspace: Option<String>,
        cmd: DocCmd,
    },
    /// Push now and report whether the server is reachable.
    Sync,
    /// The network changed under the host (a path change, a wake from
    /// sleep): drop the socket if there is one and connect again now,
    /// rather than waiting for the liveness ping to miss its pong and
    /// the backoff to run out. The reply is `Synced` with the status
    /// as of the drop; the watch carries the reconnect.
    Reconnect,
    /// Who is logged in: the account row the daemon booted with. Read
    /// here rather than from the profile files so a client that holds
    /// no db still gets the email.
    Account,
    /// Create a workspace the account owns and open it now
    /// (`spec/sharing-plan.md` Phase 5; `Engine::create_doc`): a fresh
    /// DEK wrapped under the Home DEK is registered with `POST
    /// /api/docs`, stored in `secrets.toml`, and the doc is seeded with
    /// its name and opened on the live socket. The reply is
    /// `WorkspaceCreated`. Refused on a local-only profile, which has
    /// no server to own the doc. `monoplan workspace create` and the
    /// app's New Workspace… send it.
    CreateWorkspace { name: String },
    /// Delete a workspace the account owns (`Engine::delete_doc`):
    /// `DELETE /api/docs/:id` on the server (owner only; never Home;
    /// refused while other members remain), then the local copy, key
    /// and replica are forgotten, as after a `DocClosed`. `workspace`
    /// is the `-w` selector (name or doc id). The reply is
    /// `WorkspaceDeleted`. `monoplan workspace delete` and the app's
    /// native confirm send it.
    DeleteWorkspace { workspace: String },
    /// Turn this connection into a watcher: the reply is `Watching`,
    /// and from then on the daemon also sends `Event` frames on it
    /// whenever the doc or the sync state changes. Ordinary requests
    /// still work on the same connection; a client with one request in
    /// flight at a time can tell replies and events apart by variant.
    /// This is the projection tier of `spec/daemon-plan.md`: a watcher
    /// re-requests what it shows, it holds no doc of its own.
    Watch,
    /// Exit cleanly after replying.
    Shutdown,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum Reply {
    Hello {
        build_id: String,
        pid: u32,
        sync: SyncStatus,
    },
    /// The command ran; `stdout` is what to print, verbatim.
    Output {
        stdout: String,
        sync: SyncStatus,
    },
    Synced {
        sync: SyncStatus,
    },
    Account {
        account_id: String,
        email: String,
        device_id: String,
    },
    /// `CreateWorkspace` done: the doc is open and its seed on its way.
    WorkspaceCreated {
        doc_id: String,
        name: String,
        sync: SyncStatus,
    },
    /// `DeleteWorkspace` done: the doc is gone here and on the server.
    WorkspaceDeleted {
        doc_id: String,
        sync: SyncStatus,
    },
    /// `Watch` accepted; events follow on this connection.
    Watching {
        sync: SyncStatus,
    },
    /// Unsolicited, only on a watching connection.
    Event(WatchEvent),
    ShuttingDown,
    Err {
        message: String,
    },
}

/// What a watcher is told. Deliberately payload-free for doc changes:
/// the watcher fetches the projection it shows (one request), which
/// keeps the protocol view-agnostic and coalesces bursts for free. A
/// watcher that falls behind the daemon's event buffer is sent one
/// `Changed` rather than the backlog, since that is all it means.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum WatchEvent {
    /// The doc changed: a local command committed, or remote ops
    /// applied. Re-fetch.
    Changed,
    /// Online/offline flipped or `last_synced_at` moved.
    Sync(SyncStatus),
    /// Who else has a workspace open changed. Payload-free, as
    /// `Changed`: an in-process watcher reads the sets with
    /// `LocalClient::present`; no request over the socket asks yet.
    Presence,
}

/// Staleness, on every successful reply. A daemon that lost its
/// WebSocket keeps serving the local doc, which is right, but the
/// one-shot `-s` used to fail loudly where the daemon succeeds quietly;
/// this is how a client tells the difference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyncStatus {
    /// Socket up and the doc open on it right now.
    pub online: bool,
    /// Unix millis of the last completed pull/push/ack exchange, on
    /// any run of the daemon (it is persisted beside the sync cursor).
    pub last_synced_at: Option<i64>,
    /// Why the last connect attempt failed or the socket dropped, for
    /// a human: an app's host has no terminal, so this is how
    /// "offline" says what is wrong. Absent while online or before the
    /// first attempt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offline_reason: Option<String>,
    /// The workspace has no account behind it (`crate::bootstrap`):
    /// the host never connects, so `online` is false for good and the
    /// offline notice does not apply. Absent on the wire when false,
    /// so an account's replies are byte-for-byte what they were.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub local_only: bool,
    /// Local work the server has not confirmed yet: a replica still
    /// opening or pulling, a push in flight, or committed ops not yet
    /// pushed (`Replica::has_unsynced_ops`). With `online` this
    /// gives a client the browser footer's four states: offline,
    /// syncing, synced. Absent on the wire when false.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pending: bool,
    /// Docs (ids) whose copy on this device has forked from the
    /// server's and stopped syncing (`monoplan_core::Event::Forked`):
    /// this device's store went backwards after a push. Nothing
    /// repairs it; the user exports the copy or resets it from the
    /// server. Found when a pull completes and kept across reconnects
    /// until a pull of that doc passes. Absent on the wire when empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub forked: Vec<String>,
}

impl SyncStatus {
    /// One stderr line for a human when the reply is stale; `None`
    /// while online, and for a local-only workspace, which is not
    /// stale with respect to anything.
    pub fn offline_notice(&self, now_millis: i64) -> Option<String> {
        if self.online || self.local_only {
            return None;
        }
        let mut line = match self.last_synced_at {
            None => "offline; never synced".to_string(),
            Some(at) => format!("offline; last synced {} ago", ago(now_millis - at)),
        };
        if let Some(reason) = &self.offline_reason {
            line.push_str(&format!(" ({reason})"));
        }
        Some(line)
    }

    /// One stderr line when any doc has forked; `None` otherwise.
    pub fn forked_notice(&self) -> Option<String> {
        (!self.forked.is_empty()).then(|| forked_notice(&self.forked))
    }
}

/// What a person is told about forked docs: the one message every
/// client shows (`spec/sync-protocol.md` §"Fork check").
pub fn forked_notice(doc_ids: &[String]) -> String {
    let which = match doc_ids {
        [one] => format!("workspace {one}"),
        many => format!("{} workspaces ({})", many.len(), many.join(", ")),
    };
    format!(
        "this device's copy of {which} can no longer sync: its local store went backwards \
         after it had already synced. Export it (`monoplan workspace export-json`), or reset it \
         from the server (`monoplan db clear`)."
    )
}

fn ago(millis: i64) -> String {
    let secs = (millis / 1000).max(0);
    if secs < 60 {
        format!("{secs}s")
    } else if secs < 3600 {
        format!("{}m", secs / 60)
    } else if secs < 86_400 {
        format!("{}h", secs / 3600)
    } else {
        format!("{}d", secs / 86_400)
    }
}

/// Identity of the running code, so a client never talks to a daemon
/// built from different sources. Version plus the executable's own
/// mtime: any rebuild changes the latter, which is what matters in
/// development where the version string does not move.
pub fn build_id() -> String {
    let mtime = std::env::current_exe()
        .and_then(|p| p.metadata())
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("{}:{mtime}", env!("CARGO_PKG_VERSION"))
}

/// Where the profile's daemon listens. Beside the db when the path
/// fits in `sun_path`; otherwise a hash-named socket in the temp dir,
/// computed the same way by both sides so nothing has to be recorded.
pub fn socket_path(profile_dir: &Path) -> PathBuf {
    let direct = profile_dir.join(SOCKET_FILE);
    if direct.as_os_str().len() <= MAX_SOCKET_PATH {
        return direct;
    }
    let hash = fnv1a(profile_dir.as_os_str().as_encoded_bytes());
    std::env::temp_dir().join(format!("monoplan-{hash:016x}.sock"))
}

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in bytes {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

#[derive(Debug, thiserror::Error)]
pub enum FrameError {
    #[error("ipc: {0}")]
    Io(#[from] std::io::Error),
    #[error("ipc: frame of {0} bytes exceeds the limit")]
    TooLarge(u32),
    #[error("ipc: encode: {0}")]
    Encode(#[from] rmp_serde::encode::Error),
    #[error("ipc: decode: {0}")]
    Decode(#[from] rmp_serde::decode::Error),
    #[error("ipc: peer closed")]
    Closed,
}

/// One frame's payload, without the length prefix: what crosses the
/// FFI, where the call boundary carries the length (`monoplan-ffi`'s
/// `Host::request`). Same bytes the socket carries after its prefix.
pub fn encode_payload<T: Serialize>(value: &T) -> Result<Vec<u8>, FrameError> {
    Ok(rmp_serde::to_vec_named(value)?)
}

/// The inverse of [`encode_payload`].
pub fn decode_payload<T: for<'de> Deserialize<'de>>(payload: &[u8]) -> Result<T, FrameError> {
    Ok(rmp_serde::from_slice(payload)?)
}

pub async fn write_frame<W, T>(w: &mut W, value: &T) -> Result<(), FrameError>
where
    W: AsyncWriteExt + Unpin,
    T: Serialize,
{
    let payload = encode_payload(value)?;
    let len = u32::try_from(payload.len()).map_err(|_| FrameError::TooLarge(u32::MAX))?;
    if len > MAX_FRAME {
        return Err(FrameError::TooLarge(len));
    }
    w.write_all(&len.to_be_bytes()).await?;
    w.write_all(&payload).await?;
    w.flush().await?;
    Ok(())
}

/// `Ok(None)` on a clean close before any length byte; a close mid-frame
/// is an error.
pub async fn read_frame<R, T>(r: &mut R) -> Result<Option<T>, FrameError>
where
    R: AsyncReadExt + Unpin,
    T: for<'de> Deserialize<'de>,
{
    let mut len_buf = [0u8; 4];
    match r.read_exact(&mut len_buf).await {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e.into()),
    }
    let len = u32::from_be_bytes(len_buf);
    if len > MAX_FRAME {
        return Err(FrameError::TooLarge(len));
    }
    let mut payload = vec![0u8; len as usize];
    r.read_exact(&mut payload)
        .await
        .map_err(|e| match e.kind() {
            std::io::ErrorKind::UnexpectedEof => FrameError::Closed,
            _ => FrameError::Io(e),
        })?;
    Ok(Some(rmp_serde::from_slice(&payload)?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn frames_round_trip_and_eof_is_clean() {
        let (mut a, mut b) = tokio::io::duplex(1024);
        write_frame(&mut a, &Request::Sync).await.unwrap();
        let sync = SyncStatus {
            online: true,
            last_synced_at: Some(5),
            offline_reason: None,
            local_only: false,
            pending: false,
            forked: vec![],
        };
        write_frame(&mut a, &Reply::Synced { sync }).await.unwrap();
        drop(a);
        let req: Request = read_frame(&mut b).await.unwrap().unwrap();
        assert!(matches!(req, Request::Sync));
        let reply: Reply = read_frame(&mut b).await.unwrap().unwrap();
        assert!(matches!(
            reply,
            Reply::Synced {
                sync: SyncStatus {
                    online: true,
                    last_synced_at: Some(5),
                    offline_reason: None,
                    local_only: false,
                    pending: false,
                    ..
                }
            }
        ));
        assert!(read_frame::<_, Reply>(&mut b).await.unwrap().is_none());
    }

    /// The socket's wire shape: `rmp_serde::to_vec_named`, so struct
    /// fields are string-keyed maps, a unit variant is a bare string,
    /// and any other variant is a one-entry map from the variant name to
    /// its payload. Pinned here so a serde attribute change cannot
    /// silently strand a daemon and a CLI of different builds.
    #[test]
    fn wire_shape_is_named_maps_and_bare_unit_variants() {
        use crate::commands::{DocCmd, agenda::AgendaArgs};
        fn shape<T: Serialize>(v: &T) -> serde_json::Value {
            rmp_serde::from_slice(&rmp_serde::to_vec_named(v).unwrap()).unwrap()
        }
        assert_eq!(
            rmp_serde::to_vec_named(&Request::Watch).unwrap(),
            b"\xa5Watch"
        );
        assert_eq!(
            rmp_serde::to_vec_named(&Request::Account).unwrap(),
            b"\xa7Account"
        );
        assert_eq!(
            shape(&Reply::Account {
                account_id: "a".into(),
                email: "e".into(),
                device_id: "d".into(),
            }),
            serde_json::json!({"Account": {"account_id": "a", "email": "e", "device_id": "d"}})
        );
        assert_eq!(
            shape(&Request::CreateWorkspace {
                name: "Work".into()
            }),
            serde_json::json!({"CreateWorkspace": {"name": "Work"}})
        );
        assert_eq!(
            shape(&Request::DeleteWorkspace {
                workspace: "Work".into()
            }),
            serde_json::json!({"DeleteWorkspace": {"workspace": "Work"}})
        );
        assert_eq!(
            shape(&Reply::WorkspaceDeleted {
                doc_id: "d".into(),
                sync: SyncStatus {
                    online: true,
                    last_synced_at: None,
                    offline_reason: None,
                    local_only: false,
                    pending: false,
                    forked: vec![],
                },
            }),
            serde_json::json!({"WorkspaceDeleted": {"doc_id": "d", "sync": {"online": true, "last_synced_at": null}}})
        );
        assert_eq!(
            shape(&Reply::WorkspaceCreated {
                doc_id: "d".into(),
                name: "Work".into(),
                sync: SyncStatus {
                    online: true,
                    last_synced_at: None,
                    offline_reason: None,
                    local_only: false,
                    pending: true,
                    forked: vec![],
                },
            }),
            serde_json::json!({"WorkspaceCreated": {"doc_id": "d", "name": "Work", "sync": {"online": true, "last_synced_at": null, "pending": true}}})
        );
        assert_eq!(
            rmp_serde::to_vec_named(&Request::Hello {
                build_id: "x".into()
            })
            .unwrap(),
            b"\x81\xa5Hello\x81\xa8build_id\xa1x"
        );
        assert_eq!(
            shape(&Request::Doc {
                workspace: None,
                cmd: DocCmd::Agenda(AgendaArgs {
                    days: 0,
                    past: 0,
                    today: None,
                    json: true,
                    all: false,
                })
            }),
            serde_json::json!({"Doc": {"cmd": {"Agenda": {"days": 0, "today": null, "json": true}}}})
        );
        assert_eq!(
            shape(&Request::Doc {
                workspace: Some("Work".into()),
                cmd: DocCmd::Focus(crate::commands::focus::FocusArgs {
                    cmd: None,
                    json: true,
                    all: false,
                })
            }),
            serde_json::json!({"Doc": {"workspace": "Work", "cmd": {"Focus": {"cmd": null, "json": true}}}})
        );
        assert_eq!(
            shape(&Request::Doc {
                workspace: None,
                cmd: DocCmd::Find(crate::commands::find::FindArgs {
                    query: "buy gro".into(),
                    limit: 50,
                    json: true,
                })
            }),
            serde_json::json!({"Doc": {"cmd": {"Find": {"query": "buy gro", "limit": 50, "json": true}}}})
        );
        // A client that omits `workspace` means Home.
        let home: Request = rmp_serde::from_slice(
            &rmp_serde::to_vec_named(&serde_json::json!({"Doc": {"cmd": {"Lists": {"cmd": {"Ls": {"json": true, "archived": false, "all": true}}}}}})).unwrap(),
        )
        .unwrap();
        assert!(matches!(
            home,
            Request::Doc {
                workspace: None,
                cmd: DocCmd::Lists(_)
            }
        ));
        let sync = SyncStatus {
            online: false,
            last_synced_at: Some(7),
            offline_reason: None,
            local_only: false,
            pending: false,
            forked: vec![],
        };
        assert_eq!(
            shape(&Reply::Watching { sync: sync.clone() }),
            serde_json::json!({"Watching": {"sync": {"online": false, "last_synced_at": 7}}})
        );
        assert_eq!(
            shape(&Reply::Event(WatchEvent::Changed)),
            serde_json::json!({"Event": "Changed"})
        );
        assert_eq!(
            shape(&Reply::Event(WatchEvent::Sync(sync.clone()))),
            serde_json::json!({"Event": {"Sync": {"online": false, "last_synced_at": 7}}})
        );
        assert_eq!(
            shape(&Reply::Output {
                stdout: "[]\n".into(),
                sync
            }),
            serde_json::json!({"Output": {"stdout": "[]\n", "sync": {"online": false, "last_synced_at": 7}}})
        );
    }

    #[test]
    fn offline_notice_reads_like_a_human_wrote_it() {
        let online = SyncStatus {
            online: true,
            last_synced_at: None,
            offline_reason: None,
            local_only: false,
            pending: false,
            forked: vec![],
        };
        assert!(online.offline_notice(0).is_none());
        let never = SyncStatus {
            online: false,
            last_synced_at: None,
            offline_reason: None,
            local_only: false,
            pending: false,
            forked: vec![],
        };
        assert_eq!(never.offline_notice(0).unwrap(), "offline; never synced");
        // A local-only workspace is never offline from anything, and
        // the flag is absent on the wire when it is false (above).
        let local = SyncStatus {
            local_only: true,
            ..never.clone()
        };
        assert!(local.offline_notice(0).is_none());
        assert_eq!(
            serde_json::to_value(&local).unwrap(),
            serde_json::json!({"online": false, "last_synced_at": null, "local_only": true})
        );
        let stale = SyncStatus {
            online: false,
            last_synced_at: Some(1_000),
            offline_reason: Some("TLS support not compiled in".into()),
            local_only: false,
            pending: false,
            forked: vec![],
        };
        assert_eq!(
            stale.offline_notice(1_000 + 3 * 60_000).unwrap(),
            "offline; last synced 3m ago (TLS support not compiled in)"
        );
        assert_eq!(
            stale.offline_notice(1_000 + 26 * 3_600_000).unwrap(),
            "offline; last synced 1d ago (TLS support not compiled in)"
        );
        // Forked docs are named, and absent on the wire when there are none.
        assert!(stale.forked_notice().is_none());
        let forked = SyncStatus {
            online: true,
            forked: vec!["d1".into()],
            ..never.clone()
        };
        assert!(
            forked
                .forked_notice()
                .unwrap()
                .starts_with("this device's copy of workspace d1 can no longer sync")
        );
        assert_eq!(
            serde_json::to_value(&forked).unwrap(),
            serde_json::json!({"online": true, "last_synced_at": null, "forked": ["d1"]})
        );
    }

    #[test]
    fn long_profile_paths_fall_back_to_temp() {
        let short = Path::new("/tmp/p");
        assert_eq!(socket_path(short), Path::new("/tmp/p/engine.sock"));
        let long = PathBuf::from(format!("/{}", "x".repeat(150)));
        let p = socket_path(&long);
        assert!(p.starts_with(std::env::temp_dir()));
        assert_eq!(p, socket_path(&long), "deterministic");
        // Pinned: a daemon and a CLI of different builds must compute
        // the same fallback name.
        assert_eq!(fnv1a(b"/tmp/p"), 0x6cc12addf2745004);
    }
}
