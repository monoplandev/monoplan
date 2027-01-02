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
use monoplan_engine::host::HostReply;
use monoplan_engine::status::{SyncStatus, WatchEvent};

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

impl From<HostReply> for Reply {
    fn from(reply: HostReply) -> Self {
        match reply {
            HostReply::Synced { sync } => Reply::Synced { sync },
            HostReply::Account {
                account_id,
                email,
                device_id,
            } => Reply::Account {
                account_id,
                email,
                device_id,
            },
            HostReply::WorkspaceCreated { doc_id, name, sync } => {
                Reply::WorkspaceCreated { doc_id, name, sync }
            }
            HostReply::WorkspaceDeleted { doc_id, sync } => {
                Reply::WorkspaceDeleted { doc_id, sync }
            }
            HostReply::ShuttingDown => Reply::ShuttingDown,
            HostReply::Err { message } => Reply::Err { message },
        }
    }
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
