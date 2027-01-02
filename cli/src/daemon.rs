//! `monoplan daemon …`: the host (`monoplan_engine::host`) as a process
//! of its own, serving the CLI over the profile's Unix socket.
//!
//! The loop knows no socket. This binds one while it holds the profile,
//! and gives each connection a task with a [`LocalClient`]: frames in,
//! requests to the loop, replies and watch events out. A doc command
//! runs on the loop as a typed call, rendering included.

use std::path::{Path, PathBuf};

use clap::{Parser, Subcommand};
use monoplan_api::ApiError;
use monoplan_engine::config::Profile;
use monoplan_engine::host::{
    self, DaemonStatus, HostRequest, LocalClient, Serving, Started, is_running, try_acquire,
};
use monoplan_engine::note;
use monoplan_engine::status::{WatchEvent, build_id};
use monoplan_engine::sync::SyncError;
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{broadcast, mpsc, oneshot, watch};

use crate::client::SocketControl;
use crate::commands::{DocCmd, run_doc};
use crate::ipc::{self, Reply, Request, read_frame, write_frame};

#[derive(Parser, Debug)]
#[command(subcommand_required = true, arg_required_else_help = true)]
pub struct DaemonArgs {
    #[command(subcommand)]
    pub sub: DaemonSub,
}

#[derive(Subcommand, Debug)]
pub enum DaemonSub {
    /// Run the resident process attached to the terminal. Refuses if
    /// one already holds the profile.
    Start {
        /// Started by a client: report readiness as one line on stdout
        /// (`ready`, `already-running`, or `error: …`) and keep running.
        /// Without it the daemon stays attached to the terminal.
        #[arg(long)]
        detach: bool,
    },
    /// Ask the running daemon to exit and wait until it has.
    Stop,
    /// Is a daemon running for this profile?
    Status,
    /// Run the daemon at login: a launchd agent (macOS) or systemd user
    /// unit (Linux) pointing at this executable. Idempotent; also
    /// (re)starts it now.
    Install,
    /// Remove the login agent / unit and stop the daemon it runs.
    Uninstall,
}

/// Control handle for an in-process host (tests, and later the tray /
/// GUI hosts that embed the loop instead of spawning it).
pub struct DaemonHandle {
    pub status: watch::Receiver<DaemonStatus>,
    /// The in-process client path, as the app uses it.
    pub client: LocalClient,
    shutdown: Option<oneshot::Sender<()>>,
    task: tokio::task::JoinHandle<Result<(), SyncError>>,
}

impl DaemonHandle {
    /// Ask the host to exit cleanly and wait for it: persists, folds,
    /// closes the socket, releases the lock.
    pub async fn shutdown(mut self) -> Result<(), SyncError> {
        if let Some(tx) = self.shutdown.take() {
            let _ = tx.send(());
        }
        self.task
            .await
            .map_err(|e| SyncError::Engine(format!("daemon task: {e}")))?
    }
}

/// A booted host and the socket its clients will reach it on.
struct Listening {
    started: Started,
    socket: Socket,
}

struct Socket {
    listener: UnixListener,
    path: PathBuf,
}

/// Claim the profile, bind the socket and boot the doc. `Ok(None)` when
/// another process holds the lock.
async fn start(profile: Profile) -> anyhow::Result<Option<Listening>> {
    let Some(lock) = try_acquire(&profile.dir)? else {
        return Ok(None);
    };
    let socket = bind(&profile.dir)?;
    let started = host::boot(lock, profile).await?;
    Ok(Some(Listening { started, socket }))
}

/// Wire the loop and start accepting socket connections. The accept
/// task is the caller's to abort once the loop has ended: the socket
/// file is gone by then, and nothing it accepted could be answered.
fn wire(listening: Listening) -> (Serving, LocalClient, tokio::task::JoinHandle<()>) {
    let Listening { started, socket } = listening;
    let (mut serving, client) = Serving::new(started);
    serving.at_exit(move || {
        let _ = std::fs::remove_file(&socket.path);
    });
    let accept = tokio::spawn(accept_loop(socket.listener, client.clone()));
    (serving, client, accept)
}

/// Serve until `shutdown` fires or a client asks (`Request::Shutdown`).
/// Installs no signal handlers; `run` does that itself.
async fn serve(listening: Listening, shutdown: oneshot::Receiver<()>) -> anyhow::Result<()> {
    let (serving, client, accept) = wire(listening);
    if client.sync_status().local_only {
        note!("monoplan daemon: listening; local-only workspace, no server");
    } else {
        note!("monoplan daemon: listening, connecting to server…");
    }
    let result = serving.run(shutdown).await;
    accept.abort();
    note!("monoplan daemon: stopped");
    Ok(result?)
}

/// `monoplan daemon …` entry point.
pub async fn run(args: DaemonArgs) -> anyhow::Result<()> {
    let detach = match args.sub {
        DaemonSub::Stop => return stop().await,
        DaemonSub::Status => return status().await,
        DaemonSub::Install => return crate::service::install().await,
        DaemonSub::Uninstall => return crate::service::uninstall().await,
        DaemonSub::Start { detach } => detach,
    };
    // Everything up to "listening" is startup; in detach mode its
    // outcome is the one line the spawning client reads from stdout.
    // A fresh install gets its local-only workspace here, as it would
    // from any doc command.
    let started =
        async { start(monoplan_engine::bootstrap::open_or_init(&SocketControl).await?).await }
            .await;
    let started = match started {
        Ok(Some(parts)) => parts,
        Ok(None) => {
            if detach {
                ready_line("already-running");
                return Ok(());
            }
            anyhow::bail!("monoplan daemon is already running for this profile");
        }
        Err(e) => {
            if detach {
                ready_line(&format!("error: {e:#}"));
            }
            return Err(e);
        }
    };
    if detach {
        ready_line("ready");
    }
    let (shutdown_tx, shutdown_rx) = oneshot::channel();
    tokio::spawn(async move {
        wait_for_signal().await;
        let _ = shutdown_tx.send(());
    });
    serve(started, shutdown_rx).await
}

/// The one line a spawning client reads. Written with the error
/// ignored: if the client already went away the pipe is closed, and a
/// `println!` would panic on EPIPE and take the daemon down with it.
fn ready_line(line: &str) {
    use std::io::Write;
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{line}");
    let _ = out.flush();
}

async fn stop() -> anyhow::Result<()> {
    let profile = Profile::require_active()?;
    if crate::client::stop_if_running(&profile.dir).await? {
        println!("stopped");
    } else {
        println!("not running");
    }
    Ok(())
}

async fn status() -> anyhow::Result<()> {
    let profile = Profile::require_active()?;
    if !is_running(&profile.dir)? {
        if crate::service::is_installed_for(&profile.dir) {
            println!(
                "not running  (installed; starts at login, or now with `monoplan daemon install`)"
            );
        } else {
            println!("not running");
        }
        return Ok(());
    }
    let path = ipc::socket_path(&profile.dir);
    let mut stream = UnixStream::connect(&path).await?;
    write_frame(
        &mut stream,
        &Request::Hello {
            build_id: build_id(),
        },
    )
    .await?;
    match read_frame::<_, Reply>(&mut stream).await? {
        Some(Reply::Hello {
            build_id,
            pid,
            sync,
        }) => {
            let mine = monoplan_engine::status::build_id();
            let note = if build_id == mine {
                ""
            } else {
                "  (different build; the next command restarts it)"
            };
            let link = if sync.local_only {
                "local only (no account)".to_string()
            } else if sync.online {
                "online".to_string()
            } else {
                sync.offline_notice(monoplan_engine::sync::now_millis())
                    .unwrap_or_default()
            };
            println!("running  pid {pid}  build {build_id}  {link}{note}");
            if let Some(line) = sync.forked_notice() {
                println!("{line}");
            }
        }
        other => println!("running but not answering hello: {other:?}"),
    }
    Ok(())
}

/// Listen on the profile's socket. Holding `engine.lock` means any
/// existing socket file is stale (its owner is gone), so unlink first.
fn bind(profile_dir: &Path) -> anyhow::Result<Socket> {
    let path = ipc::socket_path(profile_dir);
    match std::fs::remove_file(&path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    let listener = UnixListener::bind(&path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    }
    Ok(Socket { listener, path })
}

/// One task per connection, each a client of the loop.
async fn accept_loop(listener: UnixListener, client: LocalClient) {
    loop {
        let (stream, _) = match listener.accept().await {
            Ok(c) => c,
            Err(e) => {
                tracing::warn!("accept: {e}");
                continue;
            }
        };
        if !peer_is_us(&stream) {
            tracing::warn!("rejected connection from another uid");
            continue;
        }
        let client = client.clone();
        tokio::spawn(async move {
            if let Err(e) = serve_conn(stream, client).await {
                tracing::debug!("conn: {e}");
            }
        });
    }
}

#[cfg(unix)]
fn peer_is_us(stream: &UnixStream) -> bool {
    // SAFETY: getuid has no preconditions.
    let me = unsafe { libc::getuid() };
    stream.peer_cred().map(|c| c.uid() == me).unwrap_or(false)
}

/// The reply to one request, over the client the connection holds.
/// `Err` is always `ApiError::Stopped`: the loop ended first.
pub async fn answer(client: &LocalClient, req: Request) -> Result<Reply, ApiError> {
    let req = match req {
        Request::Hello { .. } => {
            return Ok(Reply::Hello {
                build_id: build_id(),
                pid: std::process::id(),
                sync: client.sync_status(),
            });
        }
        Request::Doc { workspace, cmd } => return answer_doc(client, workspace, cmd).await,
        // A subscription, not a request: `serve_conn` answers it.
        Request::Watch => {
            return Ok(Reply::Err {
                message: "watch is handled per connection".into(),
            });
        }
        Request::Sync => HostRequest::Sync,
        Request::Reconnect => HostRequest::Reconnect,
        Request::Account => HostRequest::Account,
        Request::CreateWorkspace { name } => HostRequest::CreateWorkspace { name },
        Request::DeleteWorkspace { workspace } => HostRequest::DeleteWorkspace { workspace },
        Request::Shutdown => HostRequest::Shutdown,
    };
    client.request(req).await.map(Reply::from)
}

/// Run a doc command on the loop and render it there. The reply is
/// made once what the command committed is durable (`LocalClient::call`).
async fn answer_doc(
    client: &LocalClient,
    workspace: Option<String>,
    cmd: DocCmd,
) -> Result<Reply, ApiError> {
    // The reads that span every open doc (`agenda --all`, `starred
    // --all`, `find`) run from Home like any other command; they have
    // no workspace to be told.
    if workspace.is_some()
        && let Some(message) = cmd.spans_workspaces()
    {
        return Ok(Reply::Err {
            message: message.into(),
        });
    }
    // The command's own failure stays a value inside the call, so that
    // an `Err` from the call is the host's.
    let ran = client
        .call(workspace, move |cx| {
            let mut buf = Vec::new();
            Ok(run_doc(cmd, cx, &mut buf)
                .map(|()| String::from_utf8_lossy(&buf).into_owned())
                .map_err(|e| format!("{e:#}")))
        })
        .await;
    Ok(match ran {
        Ok(Ok(stdout)) => Reply::Output {
            stdout,
            sync: client.sync_status(),
        },
        Ok(Err(message)) => Reply::Err { message },
        Err(ApiError::Stopped) => return Err(ApiError::Stopped),
        Err(e) => Reply::Err {
            message: e.to_string(),
        },
    })
}

/// Requests are read by a separate task and handed over a channel, so
/// the `select!` below never cancels a half-read frame (a `read_frame`
/// future dropped between its length prefix and payload would
/// desynchronise the stream). The loop then interleaves replies with
/// watch events on the one write half.
async fn serve_conn(stream: UnixStream, client: LocalClient) -> anyhow::Result<()> {
    let (mut rd, mut wr) = stream.into_split();
    let (in_tx, mut in_rx) = mpsc::channel::<Request>(1);
    let reader = tokio::spawn(async move {
        loop {
            match read_frame::<_, Request>(&mut rd).await {
                Ok(Some(req)) => {
                    if in_tx.send(req).await.is_err() {
                        return Ok(());
                    }
                }
                Ok(None) => return Ok(()),
                Err(e) => return Err(e),
            }
        }
    });
    let mut events: Option<broadcast::Receiver<WatchEvent>> = None;
    loop {
        tokio::select! {
            req = in_rx.recv() => {
                let Some(req) = req else { break };
                let reply = match req {
                    Request::Watch => {
                        // Subscribed before replying: nothing that
                        // happens after `Watching` can be missed.
                        let (sync, rx) = client.watch();
                        events = Some(rx);
                        Reply::Watching { sync }
                    }
                    other => match answer(&client, other).await {
                        Ok(reply) => reply,
                        Err(_) => break,
                    },
                };
                write_frame(&mut wr, &reply).await?;
            }
            ev = async { events.as_mut().expect("guarded").recv().await }, if events.is_some() => {
                let ev = match ev {
                    Ok(ev) => ev,
                    // Behind by more than the buffer: the backlog
                    // collapses to "something changed", which is all
                    // a payload-free stream ever said anyway.
                    Err(broadcast::error::RecvError::Lagged(_)) => WatchEvent::Changed,
                    Err(broadcast::error::RecvError::Closed) => break,
                };
                write_frame(&mut wr, &Reply::Event(ev)).await?;
            }
        }
    }
    reader.abort();
    Ok(())
}

/// Spawn the host on the current runtime for a given profile. Fails
/// fast if a daemon already holds the profile. Used by tests; `run` is
/// the binary's path.
pub async fn spawn(profile: Profile) -> Result<DaemonHandle, SyncError> {
    let lock = try_acquire(&profile.dir)
        .map_err(SyncError::Lock)?
        .ok_or(SyncError::DaemonRunning)?;
    let socket = bind(&profile.dir).map_err(|e| SyncError::Engine(format!("bind: {e}")))?;
    let started = host::boot(lock, profile).await?;
    let (shutdown_tx, shutdown_rx) = oneshot::channel();
    let (serving, client, accept) = wire(Listening { started, socket });
    let status = client.status();
    let task = tokio::spawn(async move {
        let result = serving.run(shutdown_rx).await;
        accept.abort();
        result
    });
    Ok(DaemonHandle {
        status,
        client,
        shutdown: Some(shutdown_tx),
        task,
    })
}

async fn wait_for_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut term = match signal(SignalKind::terminate()) {
            Ok(s) => s,
            Err(_) => {
                let _ = tokio::signal::ctrl_c().await;
                return;
            }
        };
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = term.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
