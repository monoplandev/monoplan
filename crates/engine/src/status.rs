//! What a host says about itself to every client, in process or over
//! the CLI's socket: its sync state, its watch events, its build.

use serde::{Deserialize, Serialize};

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

#[cfg(test)]
mod tests {
    use super::*;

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
}
