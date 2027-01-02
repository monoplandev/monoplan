//! Phase 1 of `spec/daemon-plan.md`: the resident host holds the
//! profile, stays connected, applies peer broadcasts live, and refuses
//! one-shot access while it runs.

mod support;

use std::time::Duration;

use monoplan_api::ApiError;
use monoplan_cli::commands::DocCmd;
use monoplan_cli::daemon;
use monoplan_cli::ipc::{self, Reply, Request, read_frame, write_frame};
use monoplan_core::LIST_INBOX;
use monoplan_engine::config::Profile;
use monoplan_engine::host::{self, HostReply, HostRequest};
use monoplan_engine::status::WatchEvent;
use monoplan_engine::sync::{Engine, SyncError};
use support::{
    SignedUpAccount, TEST_PASSWORD, TestServer, login_device, materialize_profile, reopen_profile,
    signup_account,
};
use tokio::net::UnixStream;
use uuid::Uuid;

async fn wait_until(
    rx: &mut tokio::sync::watch::Receiver<host::DaemonStatus>,
    what: &str,
    pred: impl Fn(&host::DaemonStatus) -> bool,
) {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if pred(&rx.borrow()) {
                return;
            }
            rx.changed().await.expect("daemon status channel closed");
        }
    })
    .await
    .unwrap_or_else(|_| panic!("timed out waiting for {what}: {:?}", *rx.borrow()));
}

#[tokio::test]
async fn daemon_owns_profile_and_applies_peer_ops_live() {
    let server = TestServer::start().await;
    let signup = signup_account(&server, "daemon-a").await;

    let tmp_a = tempfile::tempdir().unwrap();
    let profile_a = materialize_profile(
        tmp_a.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;

    // Resident host on A: comes up offline, connects, finishes its
    // initial pull.
    let mut handle = daemon::spawn(profile_a).await.unwrap();
    wait_until(&mut handle.status, "daemon online", |s| s.online).await;

    // While it runs, a one-shot on the same profile is refused.
    let err = Engine::open_with_profile(reopen_profile(tmp_a.path()), false)
        .await
        .err()
        .expect("one-shot must be refused while the daemon holds the profile");
    assert!(matches!(err, SyncError::DaemonRunning), "{err}");
    assert!(daemon::spawn(reopen_profile(tmp_a.path())).await.is_err());

    // Device B (one-shot) pushes an item.
    let login = login_device(&server.base, &signup.email, TEST_PASSWORD, "daemon-b")
        .await
        .unwrap();
    let tmp_b = tempfile::tempdir().unwrap();
    let profile_b = materialize_profile(
        tmp_b.path(),
        &server.base,
        &login.account_id,
        &login.primary_doc_id,
        &login.device_id,
        &login.device_token,
        &login.dek,
        &signup.email,
        false,
    )
    .await;
    let applied_before = handle.status.borrow().remote_applied;
    let engine_b = Engine::open_with_profile(profile_b, true).await.unwrap();
    assert!(engine_b.is_online());
    let item_id = engine_b
        .doc()
        .add_item(LIST_INBOX, "from-device-b")
        .unwrap();
    engine_b.flush().await.unwrap();

    // The daemon sees the broadcast without anyone asking it to sync.
    wait_until(&mut handle.status, "broadcast applied", |s| {
        s.remote_applied > applied_before
    })
    .await;

    // Clean shutdown releases the profile; the applied op is on disk.
    handle.shutdown().await.unwrap();
    assert!(!host::is_running(tmp_a.path()).unwrap());
    let engine_a = Engine::open_with_profile(reopen_profile(tmp_a.path()), false)
        .await
        .unwrap();
    let item = engine_a
        .doc()
        .get_item(&item_id)
        .expect("peer item persisted by the daemon");
    assert_eq!(item.text, "from-device-b");
}

/// Read frames until one satisfies `pred`, bounded. Events and replies
/// share a connection, so a test reading for one may skip the other.
async fn expect_frame(stream: &mut UnixStream, what: &str, pred: impl Fn(&Reply) -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let reply: Reply = read_frame(stream)
                .await
                .unwrap()
                .unwrap_or_else(|| panic!("connection closed waiting for {what}"));
            if pred(&reply) {
                return;
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("timed out waiting for {what}"));
}

async fn connect(dir: &std::path::Path) -> UnixStream {
    let mut stream = UnixStream::connect(ipc::socket_path(dir)).await.unwrap();
    write_frame(
        &mut stream,
        &Request::Hello {
            build_id: "test".into(),
        },
    )
    .await
    .unwrap();
    expect_frame(&mut stream, "hello", |r| matches!(r, Reply::Hello { .. })).await;
    stream
}

/// The projection tier of `spec/daemon-plan.md`: a watching connection
/// hears about the sync state coming up, a local command committed on
/// another connection, and a remote device's push, each as one
/// payload-free event, and can run requests of its own meanwhile.
#[tokio::test]
async fn watcher_hears_sync_local_and_remote_changes() {
    let server = TestServer::start().await;
    let signup = signup_account(&server, "watch-a").await;
    let tmp_a = tempfile::tempdir().unwrap();
    let profile_a = materialize_profile(
        tmp_a.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;
    let mut handle = daemon::spawn(profile_a).await.unwrap();

    // Watch straight away, before the daemon is online, so the
    // transition itself is observed as an event.
    let mut watcher = connect(tmp_a.path()).await;
    write_frame(&mut watcher, &Request::Watch).await.unwrap();
    expect_frame(&mut watcher, "watching", |r| {
        matches!(r, Reply::Watching { .. })
    })
    .await;
    expect_frame(
        &mut watcher,
        "online event",
        |r| matches!(r, Reply::Event(WatchEvent::Sync(s)) if s.online),
    )
    .await;
    wait_until(&mut handle.status, "daemon online", |s| s.online).await;

    // A local command on a second connection.
    let mut cli = connect(tmp_a.path()).await;
    write_frame(
        &mut cli,
        &Request::Doc {
            workspace: None,
            cmd: DocCmd::Add {
                list: LIST_INBOX.to_string(),
                texts: vec!["from-the-cli".into()],
                top: false,
            },
        },
    )
    .await
    .unwrap();
    expect_frame(&mut cli, "add output", |r| {
        matches!(r, Reply::Output { .. })
    })
    .await;
    expect_frame(&mut watcher, "changed after local add", |r| {
        matches!(r, Reply::Event(WatchEvent::Changed))
    })
    .await;

    // A read on the watching connection itself gets a reply, not an
    // event, and sees the item.
    write_frame(
        &mut watcher,
        &Request::Doc {
            workspace: None,
            cmd: DocCmd::Agenda(monoplan_cli::commands::agenda::AgendaArgs {
                days: 0,
                past: 0,
                today: None,
                json: true,
                all: false,
            }),
        },
    )
    .await
    .unwrap();
    expect_frame(
        &mut watcher,
        "agenda output",
        |r| matches!(r, Reply::Output { stdout, .. } if stdout.starts_with('[')),
    )
    .await;

    // A remote device pushes; the broadcast applies and is reported.
    let login = login_device(&server.base, &signup.email, TEST_PASSWORD, "watch-b")
        .await
        .unwrap();
    let tmp_b = tempfile::tempdir().unwrap();
    let profile_b = materialize_profile(
        tmp_b.path(),
        &server.base,
        &login.account_id,
        &login.primary_doc_id,
        &login.device_id,
        &login.device_token,
        &login.dek,
        &signup.email,
        false,
    )
    .await;
    let engine_b = Engine::open_with_profile(profile_b, true).await.unwrap();
    engine_b
        .doc()
        .add_item(LIST_INBOX, "from-device-b")
        .unwrap();
    engine_b.flush().await.unwrap();
    expect_frame(&mut watcher, "changed after remote push", |r| {
        matches!(r, Reply::Event(WatchEvent::Changed))
    })
    .await;

    handle.shutdown().await.unwrap();
}

/// The app's own client path (`spec/mac-window-plan.md`, phase 1): an
/// in-process `LocalClient` answers `Hello` itself, runs doc commands
/// through the same loop as the socket, hears the same watch events
/// as a socket watcher (a local command on either path, in order), and
/// reports the loop's end instead of hanging.
#[tokio::test]
async fn local_client_shares_the_loop_with_the_socket() {
    let server = TestServer::start().await;
    let signup = signup_account(&server, "local-a").await;
    let tmp = tempfile::tempdir().unwrap();
    let profile = materialize_profile(
        tmp.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;
    let handle = daemon::spawn(profile).await.unwrap();
    let local = handle.client.clone();

    // Hello needs no loop and says what the socket's hello says.
    assert!(matches!(
        daemon::answer(
            &local,
            Request::Hello {
                build_id: "app".into()
            }
        )
        .await,
        Ok(Reply::Hello { .. })
    ));
    assert!(!local.is_stopped());

    // The session the apps read (`Engine::account` / `workspaces`):
    // the identity the loop booted with, the server, and the open
    // docs, Home first. In process only; the socket has no frame.
    let info = local.session().await.unwrap();
    assert_eq!(info.account_id, signup.account_id);
    assert_eq!(info.email, signup.email);
    assert_eq!(info.device_id, signup.device_id);
    assert_eq!(info.primary_doc_id.0.to_string(), signup.primary_doc_id);
    assert_eq!(info.server_url, server.base);
    assert!(!info.local_only);
    assert_eq!(info.docs.len(), 1);
    assert_eq!(info.docs[0].doc_id, info.primary_doc_id);
    assert_eq!(info.docs[0].name, None);

    // Watch in process and over the socket; both hear both paths.
    let (_sync, mut events) = local.watch();
    let mut socket_watcher = connect(tmp.path()).await;
    write_frame(&mut socket_watcher, &Request::Watch)
        .await
        .unwrap();
    expect_frame(&mut socket_watcher, "watching", |r| {
        matches!(r, Reply::Watching { .. })
    })
    .await;

    let add = |text: &str| Request::Doc {
        workspace: None,
        cmd: DocCmd::Add {
            list: LIST_INBOX.to_string(),
            texts: vec![text.into()],
            top: false,
        },
    };
    assert!(matches!(
        daemon::answer(&local, add("from-the-app")).await,
        Ok(Reply::Output { .. })
    ));
    let ev = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(WatchEvent::Changed) = events.recv().await {
                return WatchEvent::Changed;
            }
        }
    })
    .await
    .expect("local watcher hears the local command");
    assert_eq!(ev, WatchEvent::Changed);
    expect_frame(&mut socket_watcher, "changed after app add", |r| {
        matches!(r, Reply::Event(WatchEvent::Changed))
    })
    .await;

    // The other way round: a socket command is seen in process, and a
    // read in process sees what it committed.
    write_frame(&mut socket_watcher, &add("from-the-cli"))
        .await
        .unwrap();
    expect_frame(&mut socket_watcher, "add output", |r| {
        matches!(r, Reply::Output { .. })
    })
    .await;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(WatchEvent::Changed) = events.recv().await {
                return;
            }
        }
    })
    .await
    .expect("local watcher hears the socket command");
    let listing = daemon::answer(
        &local,
        Request::Doc {
            workspace: None,
            cmd: DocCmd::Ls(monoplan_cli::commands::items::LsArgs {
                list: LIST_INBOX.to_string(),
                done: false,
                json: true,
                newest: false,
            }),
        },
    )
    .await
    .unwrap();
    match listing {
        Reply::Output { stdout, .. } => {
            assert!(stdout.contains("from-the-app"), "{stdout}");
            assert!(stdout.contains("from-the-cli"), "{stdout}");
        }
        other => panic!("unexpected: {other:?}"),
    }

    // The blocking form, from a thread that is not on the runtime.
    let off_runtime = local.clone();
    let account =
        tokio::task::spawn_blocking(move || off_runtime.request_blocking(HostRequest::Account))
            .await
            .unwrap();
    assert!(matches!(account, Ok(HostReply::Account { .. })));

    // After the loop ends: stopped, no reply, a closed stream.
    handle.shutdown().await.unwrap();
    assert!(local.is_stopped());
    assert!(matches!(
        daemon::answer(&local, add("too late")).await,
        Err(ApiError::Stopped)
    ));
    // Events the exit queued (the sync status flipping) come first;
    // then the stream closes, which is what tells an FFI watcher
    // `stopped`.
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Err(tokio::sync::broadcast::error::RecvError::Closed) = events.recv().await {
                return;
            }
        }
    })
    .await
    .expect("watch stream closes once the loop has ended");
}

/// `client::claim`, which `login`, `signup`, `logout` and `password`
/// hold while they rewrite the profile: free now when nothing hosts
/// it, a running host is stopped first, and while it is held no host
/// can start.
#[tokio::test]
async fn claim_stops_a_host_and_keeps_others_out() {
    let server = TestServer::start().await;
    let signup = signup_account(&server, "claim-a").await;
    let tmp = tempfile::tempdir().unwrap();
    let profile = materialize_profile(
        tmp.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;
    drop(profile);

    // Nothing running: held at once, and no host can start meanwhile.
    let claim = monoplan_cli::client::claim(tmp.path()).await.unwrap();
    assert!(matches!(
        daemon::spawn(Profile::new(tmp.path().to_path_buf())).await,
        Err(SyncError::DaemonRunning)
    ));
    drop(claim);

    // A running host is stopped first.
    let handle = daemon::spawn(Profile::new(tmp.path().to_path_buf()))
        .await
        .unwrap();
    let claim = monoplan_cli::client::claim(tmp.path()).await.unwrap();
    assert!(
        host::is_running(tmp.path()).unwrap(),
        "claim holds the lock"
    );
    handle.shutdown().await.unwrap();
    drop(claim);
    assert!(!host::is_running(tmp.path()).unwrap());
}

/// `Request::Reconnect` (the app's wake / foreground / network-change
/// path) drops a live socket and dials again. The host must come back
/// online on that second socket and keep applying peer broadcasts: a
/// host-initiated disconnect leaves the replica's `ConnStateChanged {
/// online: false }` queued, and the pump after the next connect must
/// not mistake that stale event for the *new* socket's replica going
/// offline (which once dropped the fresh socket and left the replica
/// `Opening` with no socket, cycling "replica disconnected" /
/// "handle_connected called while already connected" forever).
#[tokio::test]
async fn reconnect_request_comes_back_online_and_stays_live() {
    let server = TestServer::start().await;
    let signup = signup_account(&server, "reconnect-a").await;
    let tmp_a = tempfile::tempdir().unwrap();
    let profile_a = materialize_profile(
        tmp_a.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;
    let mut handle = daemon::spawn(profile_a).await.unwrap();
    wait_until(&mut handle.status, "daemon online", |s| s.online).await;
    assert_eq!(handle.status.borrow().connects, 1);

    let mut stream = connect(tmp_a.path()).await;
    write_frame(&mut stream, &Request::Reconnect).await.unwrap();
    expect_frame(&mut stream, "reconnect reply", |r| {
        matches!(r, Reply::Synced { .. })
    })
    .await;

    // Back on a second socket, with the doc open on it.
    wait_until(&mut handle.status, "online after reconnect", |s| {
        s.online && s.connects == 2
    })
    .await;

    // And still live: a peer push arrives without anyone asking.
    let login = login_device(&server.base, &signup.email, TEST_PASSWORD, "reconnect-b")
        .await
        .unwrap();
    let tmp_b = tempfile::tempdir().unwrap();
    let profile_b = materialize_profile(
        tmp_b.path(),
        &server.base,
        &login.account_id,
        &login.primary_doc_id,
        &login.device_id,
        &login.device_token,
        &login.dek,
        &signup.email,
        false,
    )
    .await;
    let applied_before = handle.status.borrow().remote_applied;
    let engine_b = Engine::open_with_profile(profile_b, true).await.unwrap();
    engine_b
        .doc()
        .add_item(LIST_INBOX, "after-reconnect")
        .unwrap();
    engine_b.flush().await.unwrap();
    wait_until(
        &mut handle.status,
        "broadcast applied after reconnect",
        |s| s.remote_applied > applied_before,
    )
    .await;
    // One socket per connect, no reconnect storm behind the scenes,
    // and the status shows nothing wrong.
    let status = handle.status.borrow().clone();
    assert_eq!(status.connects, 2, "{status:?}");
    assert!(
        status.online && status.offline_reason.is_none(),
        "{status:?}"
    );

    handle.shutdown().await.unwrap();
}

/// Poll until `pred` holds, bounded: for effects with no status field.
async fn eventually(what: &str, pred: impl Fn() -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !pred() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("timed out waiting for {what}"));
}

/// A workspace the account gains on another device reaches a resident
/// host without a new sign-in (`spec/sharing-plan.md` §Learning about
/// memberships): one that appeared while the host was away is picked up
/// by the re-list on connect, one that appears while it is connected by
/// the server's `MembershipsChanged` nudge. Either way the key lands in
/// `secrets.toml` and the doc is opened on the live socket.
#[tokio::test]
async fn daemon_adopts_workspaces_gained_on_another_device() {
    let server = TestServer::start().await;
    let signup = signup_account(&server, "daemon-a").await;
    let tmp_a = tempfile::tempdir().unwrap();
    let profile_a = materialize_profile(
        tmp_a.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;
    // Device B: HTTP only, the account's other device.
    let login = login_device(&server.base, &signup.email, TEST_PASSWORD, "daemon-b")
        .await
        .unwrap();
    let holds = |doc_id: &str| {
        reopen_profile(tmp_a.path())
            .read_secrets()
            .is_ok_and(|s| s.docs.contains_key(doc_id))
    };
    let open_on_server = |doc_id: &str| {
        server
            .state
            .sync_sessions
            .subscriber_count(Uuid::parse_str(doc_id).unwrap())
            == 1
    };

    // Created before A's host ever connects: the connect re-list.
    let (before, _) = support::create_doc(&server.base, &login.device_token, &login.dek)
        .await
        .unwrap();
    assert!(!holds(&before));
    let mut handle = daemon::spawn(profile_a).await.unwrap();
    wait_until(&mut handle.status, "daemon online", |s| s.online).await;
    eventually("the doc created while away is adopted", || holds(&before)).await;
    eventually("and opened on the socket", || open_on_server(&before)).await;

    // Created while A is connected: the nudge.
    let connects = handle.status.borrow().connects;
    let (live, _) = support::create_doc(&server.base, &login.device_token, &login.dek)
        .await
        .unwrap();
    eventually("the doc created live is adopted", || holds(&live)).await;
    eventually("and opened on the socket", || open_on_server(&live)).await;
    assert_eq!(
        handle.status.borrow().connects,
        connects,
        "adopting a doc must not cycle the socket"
    );

    // Both survive a restart as ordinary docs of the profile.
    handle.shutdown().await.unwrap();
    let engine_a = Engine::open_with_profile(reopen_profile(tmp_a.path()), false)
        .await
        .unwrap();
    assert_eq!(engine_a.doc_ids().len(), 3);
}

/// Presence (`spec/sync-protocol.md` §Presence) as the host keeps it:
/// the other accounts with a doc open, never its own, gone when they
/// leave and told to watchers each time.
#[tokio::test]
async fn daemon_tracks_who_else_has_a_workspace_open() {
    async fn profile_of(
        dir: &std::path::Path,
        server: &TestServer,
        account: &SignedUpAccount,
    ) -> Profile {
        materialize_profile(
            dir,
            &server.base,
            &account.account_id,
            &account.primary_doc_id,
            &account.device_id,
            &account.device_token,
            &account.dek,
            &account.email,
            true,
        )
        .await
    }
    let server = TestServer::start().await;
    let owner = signup_account(&server, "owner").await;
    let member = signup_account(&server, "member").await;
    let (shared, dek) = support::create_doc(&server.base, &owner.device_token, &owner.dek)
        .await
        .unwrap();
    let shared = Uuid::parse_str(&shared).unwrap();
    // The row an accepted invite leaves behind.
    let wrapped = member.dek.wrap_dek(&dek).unwrap();
    let member_id = Uuid::parse_str(&member.account_id).unwrap();
    server
        .state
        .db
        .call(move |c| {
            c.execute(
                "INSERT INTO doc_members (
                    doc_id, account_id, role, wrapped_dek, wrapped_dek_nonce, added_at
                 ) VALUES (?, ?, 'member', ?, ?, 2)",
                rusqlite::params![
                    shared.as_bytes().as_slice(),
                    member_id.as_bytes().as_slice(),
                    wrapped.ciphertext,
                    wrapped.nonce.to_vec(),
                ],
            )?;
            Ok(())
        })
        .await
        .unwrap();

    let others = |s: &host::DaemonStatus| -> Vec<(Uuid, Vec<String>)> {
        s.present
            .iter()
            .map(|(doc, who)| (doc.0, who.iter().map(|a| a.email.clone()).collect()))
            .collect()
    };
    let tmp_owner = tempfile::tempdir().unwrap();
    let mut at_owner = daemon::spawn(profile_of(tmp_owner.path(), &server, &owner).await)
        .await
        .unwrap();
    eventually("the owner has the workspace open", || {
        server.state.sync_sessions.subscriber_count(shared) == 1
    })
    .await;
    assert!(at_owner.status.borrow().present.is_empty());
    let (_, mut events) = at_owner.client.watch();

    let tmp_member = tempfile::tempdir().unwrap();
    let mut at_member = daemon::spawn(profile_of(tmp_member.path(), &server, &member).await)
        .await
        .unwrap();
    wait_until(&mut at_owner.status, "the owner sees the member", |s| {
        others(s) == [(shared, vec![member.email.clone()])]
    })
    .await;
    wait_until(&mut at_member.status, "the member sees the owner", |s| {
        others(s) == [(shared, vec![owner.email.clone()])]
    })
    .await;
    tokio::time::timeout(Duration::from_secs(5), async {
        while events.recv().await.unwrap() != WatchEvent::Presence {}
    })
    .await
    .expect("watchers are told");

    at_member.shutdown().await.unwrap();
    wait_until(&mut at_owner.status, "the member has left", |s| {
        s.present.is_empty()
    })
    .await;
    at_owner.shutdown().await.unwrap();
}
