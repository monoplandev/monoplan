//! WebSocket sync endpoint: handshake → open doc → push / pull loop
//! with peer broadcast on push, and rollup requests when a doc has
//! gathered enough update rows (`spec/sync-protocol.md`).
//!
//! Auth happens on the upgrade via the same bearer extractor used by
//! HTTP routes — token validation runs *before* the upgrade response
//! goes out, so an unauthorized client never gets a socket.
//!
//! The connection is `(account, device)`-bound; docs are bound per
//! frame. After the version handshake the client sends `OpenDoc` for
//! each doc it wants to sync, the server checks access and subscribes
//! the connection to that doc's broadcasts, and every payload frame
//! after that names the doc it is about. A connection multiplexes any
//! number of open docs: one subscription per open doc, one rollup
//! lease slot per open doc, and the session loop polls every
//! subscription for broadcasts (`spec/sharing-plan.md`).
use std::collections::{HashMap, HashSet};
use std::task::Poll;
use std::time::Instant;

use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Extension, Query, State};
use axum::http::{Extensions, HeaderMap};
use axum::response::Response;
use monoplan_protocol::{
    ClientFrame, EncryptedBlob, Header, Hello, HelloAck, HelloRejected, PROTOCOL_VERSION, Row,
    ServerFrame, Span, Vv,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use tracing::Instrument;
use uuid::Uuid;

use crate::auth::DeviceAuth;
use crate::auth::client_ip::{client_ip, peer_ip};
use crate::auth::cookie;
use crate::auth::queries::{
    self as queries_auth, find_device_by_token_hash, touch_device_last_seen,
};
use crate::auth::tokens::{decode_token, sha256};
use crate::error::ApiError;
use crate::http::request_id::RequestId;
use crate::state::AppState;
use crate::sync::rollup::{Decision, ReleaseResult, RollupCut};
use crate::sync::sessions::{Connection, Outbound, Subscription};

use super::queries;

/// Server's reported version on `HelloAck`. Bumped manually for now;
/// when there's a build-info crate we'll plumb `CARGO_PKG_VERSION`.
const SERVER_VERSION: &str = env!("CARGO_PKG_VERSION");

/// `?token=...` is a non-browser fallback (e.g. test clients that can't
/// set headers on WS upgrades). Browsers use the `monoplan_device` cookie,
/// which the user-agent attaches to the upgrade request automatically;
/// CLI uses the `Authorization` header.
#[derive(Deserialize)]
pub struct WsAuthQuery {
    token: Option<String>,
}

/// A doc bound to this connection by `OpenDoc`. Keyed by doc id in
/// `WSSession::open`.
struct OpenDoc {
    sub: Subscription,
    rollup_lease: Option<u64>,
}

struct WSSession {
    auth: DeviceAuth,
    /// The docs this connection has opened, keyed by doc id. A payload
    /// frame must name one of them; anything else ends the session.
    open: HashMap<Uuid, OpenDoc>,
}

impl WSSession {
    /// The open doc a payload frame for `doc_id` may act on.
    fn open_doc(&mut self, doc_id: Uuid) -> Result<&mut OpenDoc, SessionError> {
        let open: Vec<Uuid> = self.open.keys().copied().collect();
        self.open
            .get_mut(&doc_id)
            .ok_or(SessionError::DocNotOpen { doc_id, open })
    }

    /// Poll every open doc's broadcast subscription. Resolves with the
    /// first doc that has a frame ready (or whose channel closed);
    /// pends forever while no doc is open, so the session loop's
    /// broadcast arm parks until an `OpenDoc` lands.
    fn poll_broadcast(
        &mut self,
        cx: &mut std::task::Context<'_>,
    ) -> Poll<(Uuid, Option<Outbound>)> {
        for (doc_id, open) in self.open.iter_mut() {
            if let Poll::Ready(msg) = open.sub.rx.poll_recv(cx) {
                return Poll::Ready((*doc_id, msg));
            }
        }
        Poll::Pending
    }
}

/// May this device open `doc_id`? An active `doc_members` row for the
/// device's account is the one and only access decision; keep every
/// such check behind this function.
async fn can_open(state: &AppState, auth: &DeviceAuth, doc_id: Uuid) -> anyhow::Result<bool> {
    queries_auth::is_member(&state.db, doc_id, auth.account_id).await
}

pub async fn ws_handler(
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
    Query(q): Query<WsAuthQuery>,
    headers: HeaderMap,
    Extension(request_id): Extension<RequestId>,
    extensions: Extensions,
) -> Result<Response, ApiError> {
    // Preference order: bearer header (CLI) → cookie (web) → query param
    // (test fallback). All three reach the same hash lookup.
    let bearer = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer "))
        .map(str::to_owned);
    let cookie_token = cookie::token_from_cookies(&headers).map(str::to_owned);
    let raw_hex = bearer
        .or(cookie_token)
        .or(q.token)
        .ok_or(ApiError::Unauthorized)?;
    let raw = decode_token(&raw_hex).ok_or(ApiError::Unauthorized)?;
    let hash = sha256(&raw).to_vec();
    let lookup = find_device_by_token_hash(&state.db, hash.clone())
        .await?
        .ok_or(ApiError::Unauthorized)?;
    // Registered for the socket's lifetime so a revoke can end it
    // (`spec/sync-protocol.md` §Revocation). The token is checked once
    // more after registering: a revoke that slipped in between the
    // lookup above and the registration found nothing to close, and
    // this is what refuses it.
    let conn = state
        .sync_sessions
        .connect(lookup.device_id, lookup.account_id);
    if find_device_by_token_hash(&state.db, hash).await?.is_none() {
        return Err(ApiError::Unauthorized);
    }
    let ip = client_ip(&headers, peer_ip(&extensions));
    let _ = touch_device_last_seen(&state.db, lookup.device_id, ip).await;
    let auth = DeviceAuth {
        account_id: lookup.account_id,
        device_id: lookup.device_id,
        primary_doc_id: lookup.primary_doc_id,
        email: lookup.email,
    };
    let session_id = Uuid::now_v7().to_string();
    let upgrade_request_id = request_id.0;
    Ok(ws.on_upgrade(move |socket| async move {
        let span = tracing::info_span!(
            "ws.session",
            session_id = %session_id,
            upgrade_request_id = %upgrade_request_id,
            account_id = %auth.account_id,
            device_id = %auth.device_id,
        );
        async move {
            tracing::info!("ws session started");
            match run_session(socket, state, auth, conn).await {
                Ok(()) => tracing::info!("ws session closed"),
                Err(SessionError::Closed) => tracing::info!("ws session closed"),
                Err(e) => tracing::warn!(error = %e, "ws session ended with error"),
            }
        }
        .instrument(span)
        .await
    }))
}

/// WS close code sent when the connection's device token is revoked
/// mid-session (private-use range; mirrors HTTP 401).
pub const CLOSE_DEVICE_REVOKED: u16 = 4401;

#[derive(Debug, thiserror::Error)]
enum SessionError {
    #[error("connection closed")]
    Closed,
    #[error("ws error: {0}")]
    Ws(#[from] axum::Error),
    #[error("expected binary frame, got text")]
    UnexpectedTextFrame,
    #[error("decode: {0}")]
    Decode(#[from] rmp_serde::decode::Error),
    #[error("encode: {0}")]
    Encode(#[from] rmp_serde::encode::Error),
    #[error(transparent)]
    Sql(#[from] anyhow::Error),
    #[error("handshake failed: {0}")]
    Handshake(String),
    #[error("open doc {doc_id} refused: {reason}")]
    OpenRefused { doc_id: Uuid, reason: String },
    #[error("payload frame for doc {doc_id} but open docs are {open:?}")]
    DocNotOpen { doc_id: Uuid, open: Vec<Uuid> },
    #[error("broadcast channel for doc {0} dropped — slow client")]
    BroadcastLagged(Uuid),
}

async fn run_session(
    mut socket: WebSocket,
    state: AppState,
    auth: DeviceAuth,
    conn: Connection,
) -> Result<(), SessionError> {
    let handshake_span = tracing::info_span!("ws.handshake");
    let _hello: Hello = async {
        let hello: Hello = recv_msgpack(&mut socket).await?;
        if !hello
            .supported_protocol_versions
            .contains(&PROTOCOL_VERSION)
        {
            let _ = send_msgpack(
                &mut socket,
                &HelloRejected {
                    reason: format!(
                        "no shared protocol version (server speaks {PROTOCOL_VERSION})"
                    ),
                },
            )
            .await;
            tracing::warn!(
                offered_versions = ?hello.supported_protocol_versions,
                protocol_version = PROTOCOL_VERSION,
                "ws handshake rejected"
            );
            return Err(SessionError::Handshake(format!(
                "client offered {:?}, server speaks {}",
                hello.supported_protocol_versions, PROTOCOL_VERSION
            )));
        }
        send_msgpack(
            &mut socket,
            &HelloAck {
                server_version: SERVER_VERSION.into(),
                protocol_version: PROTOCOL_VERSION,
            },
        )
        .await?;
        tracing::info!(protocol_version = PROTOCOL_VERSION, "ws handshake accepted");
        Ok(hello)
    }
    .instrument(handshake_span)
    .await?;

    let mut ws_session = WSSession {
        auth,
        open: HashMap::new(),
    };

    let result = loop {
        tokio::select! {
            // The device's token was revoked: the socket was only
            // authenticated at upgrade, so it ends here. The close
            // frame is a courtesy; the client's reconnect is refused
            // with 401 either way, which is what tells it why.
            _ = conn.revoked() => {
                close_revoked(&mut socket).await;
                break Ok(());
            }
            // The account gained a membership on some device: nudge
            // this one to re-list (`GET /api/docs`). Account-scoped,
            // so it goes out whatever docs the connection has open.
            _ = conn.memberships_changed() => {
                if conn.is_revoked() {
                    close_revoked(&mut socket).await;
                    break Ok(());
                }
                send_msgpack(&mut socket, &ServerFrame::MembershipsChanged).await?;
                tracing::debug!("ws memberships-changed nudge sent");
            }
            client_frame = recv_msgpack::<ClientFrame>(&mut socket) => {
                // Nothing is served on a dead token, even a frame that
                // raced the revoke.
                if conn.is_revoked() {
                    close_revoked(&mut socket).await;
                    break Ok(());
                }
                match client_frame {
                    Ok(frame) => handle_frame(&mut socket, &state, &mut ws_session, frame).await?,
                    Err(SessionError::Closed) => break Ok(()),
                    Err(e) => break Err(e),
                }
            }
            // Every open doc's subscription is polled; with none open
            // the arm parks until an `OpenDoc` lands. A closed channel
            // on any one doc ends the whole session: the client
            // reconnects and re-pulls every doc from its cursor.
            (doc_id, broadcast) = std::future::poll_fn(|cx| ws_session.poll_broadcast(cx)) => {
                if conn.is_revoked() {
                    close_revoked(&mut socket).await;
                    break Ok(());
                }
                match broadcast.ok_or(SessionError::BroadcastLagged(doc_id))? {
                    Outbound::Frame(bytes) => {
                        let broadcast_span = tracing::info_span!(
                            "ws.broadcast_send",
                            doc_id = %doc_id,
                            message_bytes = bytes.len()
                        );
                        socket.send(Message::Binary(bytes.into())).await?;
                        tracing::debug!(parent: &broadcast_span, "ws broadcast delivered");
                    }
                    // Live revocation: the doc leaves this connection.
                    // Unbind first so nothing else is served for it
                    // even if the send below fails; the subscription
                    // drops with the entry (the registry already
                    // forgot it) and a rollup lease goes back to the
                    // coordinator. A later client frame naming the doc
                    // is `DocNotOpen` and ends the session, exactly as
                    // for a doc never opened.
                    Outbound::Close(bytes) => {
                        unbind_doc(&state, &mut ws_session, doc_id);
                        tracing::info!(doc_id = %doc_id, "ws doc closed by the server");
                        socket.send(Message::Binary(bytes.into())).await?;
                    }
                    // This device deleted the doc itself: unbind quietly.
                    Outbound::Unbind => {
                        unbind_doc(&state, &mut ws_session, doc_id);
                        tracing::info!(doc_id = %doc_id, "ws doc unbound: deleted by this device");
                    }
                }
            }
        }
    };
    // Dropping each open doc's subscription deregisters the
    // subscriber; any unfinished rollup lease goes back to the
    // coordinator so another producer can be picked.
    for (doc_id, open) in ws_session.open.drain() {
        if let Some(lease_id) = open.rollup_lease {
            state.rollup_coordinator.release(doc_id, lease_id);
        }
    }
    result
}

/// End a connection whose device token was revoked.
async fn close_revoked(socket: &mut WebSocket) {
    tracing::info!("ws session closed: device revoked");
    let _ = socket
        .send(Message::Close(Some(CloseFrame {
            code: CLOSE_DEVICE_REVOKED,
            reason: "device revoked".into(),
        })))
        .await;
}

/// Drop a doc from the connection: the subscription goes with the entry
/// (the registry has already forgotten it) and an unfinished rollup
/// lease goes back to the coordinator so another producer can be picked.
fn unbind_doc(state: &AppState, ws_session: &mut WSSession, doc_id: Uuid) {
    if let Some(lease_id) = ws_session
        .open
        .remove(&doc_id)
        .and_then(|open| open.rollup_lease)
    {
        state.rollup_coordinator.release(doc_id, lease_id);
    }
}

async fn handle_frame(
    socket: &mut WebSocket,
    state: &AppState,
    ws_session: &mut WSSession,
    frame: ClientFrame,
) -> Result<(), SessionError> {
    match frame {
        ClientFrame::OpenDoc { doc_id } => open_doc(socket, state, ws_session, doc_id).await,
        ClientFrame::PushUpdates {
            doc_id,
            spans,
            blob,
        } => push_updates(socket, state, ws_session, doc_id, spans, blob).await,
        ClientFrame::Pull { doc_id, vv } => {
            ws_session.open_doc(doc_id)?;
            pull(socket, state, doc_id, vv).await?;
            // A device that has just pulled is about to hold all of
            // the server's vector: a good one to ask.
            request_rollup_if_due(socket, state, ws_session, doc_id).await
        }
        ClientFrame::PushRollup {
            doc_id,
            from_vv,
            vv,
            blob,
        } => push_rollup(state, ws_session, doc_id, from_vv, vv, blob).await,
    }
}

/// Bind `doc_id` to the connection: access check, broadcast
/// subscription, `DocOpened`. Any number of docs may be open at once;
/// re-opening one already open is idempotent. A refusal sends
/// `DocRejected` and then ends the session — a client that asked for
/// a doc it cannot have is confused about its memberships, and a loud
/// close beats a silent ignore.
async fn open_doc(
    socket: &mut WebSocket,
    state: &AppState,
    ws_session: &mut WSSession,
    doc_id: Uuid,
) -> Result<(), SessionError> {
    let span = tracing::info_span!("ws.open_doc", doc_id = %doc_id);
    async {
        let refusal = if !can_open(state, &ws_session.auth, doc_id).await? {
            Some("not a member of this doc")
        } else {
            None
        };
        if let Some(reason) = refusal {
            tracing::warn!(reason, "ws open_doc refused");
            let _ = send_msgpack(
                socket,
                &ServerFrame::DocRejected {
                    doc_id,
                    reason: reason.into(),
                },
            )
            .await;
            return Err(SessionError::OpenRefused {
                doc_id,
                reason: reason.into(),
            });
        }
        let epoch = queries::doc_epoch(&state.db, doc_id).await?;
        if !ws_session.open.contains_key(&doc_id) {
            // Subscribe *before* replying: once the client sees
            // `DocOpened` it may rely on broadcasts for everything
            // after its pull, so there must be no window in which a
            // peer's push could slip past unregistered. A `Presence`
            // frame the registry queues for this connection on
            // subscribe is delivered by the session loop, i.e. after
            // the `DocOpened` below.
            let sub = state.sync_sessions.subscribe(
                doc_id,
                ws_session.auth.device_id,
                ws_session.auth.account_id,
                ws_session.auth.email.clone(),
            );
            ws_session.open.insert(
                doc_id,
                OpenDoc {
                    sub,
                    rollup_lease: None,
                },
            );
        }
        send_msgpack(socket, &ServerFrame::DocOpened { doc_id, epoch }).await?;
        tracing::info!(epoch, "ws doc opened");
        Ok(())
    }
    .instrument(span)
    .await
}

/// Ask this connection for a rollup if the doc is due one and no
/// request is in flight (`RollupCoordinator::evaluate`). Called after
/// the reply to a push or a pull has gone out, so the request is never
/// the first thing a device hears about ops it has just been handed.
async fn request_rollup_if_due(
    socket: &mut WebSocket,
    state: &AppState,
    ws_session: &mut WSSession,
    doc_id: Uuid,
) -> Result<(), SessionError> {
    let rollup = queries::rollup_state(&state.db, doc_id).await?;
    let decision = state.rollup_coordinator.evaluate(
        doc_id,
        rollup.update_rows,
        rollup.latest_vv,
        rollup.sv,
        Instant::now(),
    );
    let Decision::Issue { lease_id, cut } = decision else {
        return Ok(());
    };
    let open = ws_session.open_doc(doc_id)?;
    // A lease this connection still held has just been superseded
    // (it expired); only the new one is its to give back.
    open.rollup_lease = Some(lease_id);
    let RollupCut { base_vv, up_to_vv } = cut;
    send_msgpack(
        socket,
        &ServerFrame::RollupRequest {
            doc_id,
            base_vv: base_vv.as_ref().map(queries::vv_wire),
            up_to_vv: queries::vv_wire(&up_to_vv),
        },
    )
    .await?;
    tracing::info!(
        doc_id = %doc_id,
        lease_id,
        update_rows = rollup.update_rows,
        head = base_vv.is_none(),
        "ws rollup requested"
    );
    Ok(())
}

async fn push_updates(
    socket: &mut WebSocket,
    state: &AppState,
    ws_session: &mut WSSession,
    doc_id: Uuid,
    spans: Vec<Span>,
    blob: EncryptedBlob,
) -> Result<(), SessionError> {
    let sub_id = ws_session.open_doc(doc_id)?.sub.sub_id();
    let push_span = tracing::info_span!(
        "ws.push_updates",
        span_count = spans.len(),
        blob_bytes = blob.ciphertext.len()
    );
    async {
        let outcome = queries::push_update(
            &state.db,
            doc_id,
            ws_session.auth.device_id,
            spans.clone(),
            blob.clone(),
        )
        .await?;
        let update_rows = match outcome {
            queries::PushOutcome::Rejected { sv } => {
                tracing::info!("ws push_updates refused: does not extend the server's vector");
                send_msgpack(socket, &ServerFrame::PushRejected { doc_id, sv }).await?;
                return Ok(());
            }
            queries::PushOutcome::Stored { update_rows } => update_rows,
        };

        // Post-commit fan-out, before acking the originator. Both
        // orders are correct (the originator's ack and peer broadcasts
        // are independent), but queueing first means peers don't race
        // the originator's "I'm done pushing" signal.
        state.sync_sessions.broadcast(
            doc_id,
            sub_id,
            vec![Row {
                header: Header::Update {
                    spans: spans.clone(),
                },
                blob,
            }],
        );
        tracing::info!(update_rows, "ws push_updates persisted");

        send_msgpack(socket, &ServerFrame::PushAck { doc_id, spans }).await?;

        // After the ack: the device counts its own push as held by the
        // server only once acked, and a rollup cut at the server's
        // vector includes it.
        if state.rollup_coordinator.due(update_rows) {
            request_rollup_if_due(socket, state, ws_session, doc_id).await?;
        }
        Ok(())
    }
    .instrument(push_span)
    .await
}

/// Answer a `Pull`: the rollups the device's vector does not contain,
/// one per frame, then the update rows with a span ending past it, in
/// arrival order, then the server's vector on the last frame.
///
/// What to send is planned in one read and the payloads fetched a
/// frame's worth at a time. A rollup landing in between deletes update
/// rows the plan listed; the fetch comes back short, and the pull
/// plans again, skipping what it has already sent. The new rollup then
/// goes out ahead of the rows after it, and the vector on the last
/// frame is the last plan's, so everything under it has been sent.
async fn pull(
    socket: &mut WebSocket,
    state: &AppState,
    doc_id: Uuid,
    vv: Vv,
) -> Result<(), SessionError> {
    let pull_span = tracing::info_span!("ws.pull");
    async {
        let vv = queries::vv_map(&vv);
        let mut sent_rollups: HashSet<i64> = HashSet::new();
        let mut sent_updates: HashSet<i64> = HashSet::new();
        let mut frames = 0u64;
        'plan: loop {
            let plan = queries::plan_pull(&state.db, doc_id, vv.clone()).await?;
            for id in plan.rollups {
                if sent_rollups.contains(&id) {
                    continue;
                }
                let Some(row) = queries::fetch_rollup(&state.db, doc_id, id).await? else {
                    continue;
                };
                // One rollup per frame, fire-and-forget: the head can
                // be tens of MiB and the client imports each row as it
                // lands. TCP flow control paces a slow reader.
                send_msgpack(
                    socket,
                    &ServerFrame::UpdatesBatch {
                        doc_id,
                        rows: vec![row],
                        complete: false,
                        sv: None,
                    },
                )
                .await?;
                sent_rollups.insert(id);
                frames += 1;
            }

            let pending: Vec<(i64, usize)> = plan
                .updates
                .into_iter()
                .filter(|(id, _)| !sent_updates.contains(id))
                .collect();
            let mut at = 0;
            while at < pending.len() {
                let mut ids = Vec::new();
                let mut bytes = 0usize;
                while at < pending.len() && ids.len() < queries::MAX_UPDATES_PER_BATCH {
                    let (id, size) = pending[at];
                    if !ids.is_empty() && bytes + size > queries::MAX_BYTES_PER_BATCH {
                        break;
                    }
                    ids.push(id);
                    bytes += size;
                    at += 1;
                }
                let rows = queries::fetch_update_rows(&state.db, doc_id, ids.clone()).await?;
                if rows.len() < ids.len() {
                    tracing::debug!("ws pull: rows compacted mid-pull; planning again");
                    continue 'plan;
                }
                let complete = at == pending.len();
                send_msgpack(
                    socket,
                    &ServerFrame::UpdatesBatch {
                        doc_id,
                        rows,
                        complete,
                        sv: complete.then(|| plan.sv.clone()),
                    },
                )
                .await?;
                sent_updates.extend(ids);
                frames += 1;
            }
            if pending.is_empty() {
                send_msgpack(
                    socket,
                    &ServerFrame::UpdatesBatch {
                        doc_id,
                        rows: Vec::new(),
                        complete: true,
                        sv: Some(plan.sv),
                    },
                )
                .await?;
                frames += 1;
            }
            tracing::info!(
                frames,
                rollup_count = sent_rollups.len(),
                update_count = sent_updates.len(),
                "ws pull completed"
            );
            return Ok(());
        }
    }
    .instrument(pull_span)
    .await
}

/// Take the answer to a `RollupRequest`. Accepted only from the
/// connection holding the doc's current lease, only for exactly the
/// cut that was asked for, and only if it still links to the latest
/// rollup (checked under the write). Anything else is dropped without
/// a reply: rollups are best-effort and must never wedge sync.
async fn push_rollup(
    state: &AppState,
    ws_session: &mut WSSession,
    doc_id: Uuid,
    from_vv: Option<Vv>,
    vv: Vv,
    blob: EncryptedBlob,
) -> Result<(), SessionError> {
    let open = ws_session.open_doc(doc_id)?;
    let span = tracing::info_span!(
        "ws.push_rollup",
        head = from_vv.is_none(),
        blob_bytes = blob.ciphertext.len(),
    );
    async {
        let Some(lease_id) = open.rollup_lease.take() else {
            tracing::warn!("ignoring unsolicited PushRollup");
            return Ok(());
        };
        let ReleaseResult::Accepted(cut) = state.rollup_coordinator.release(doc_id, lease_id)
        else {
            tracing::warn!("ignoring PushRollup for a lease that expired");
            return Ok(());
        };
        let from_vv = from_vv.as_ref().map(queries::vv_map);
        let vv = queries::vv_map(&vv);
        if from_vv != cut.base_vv || vv != cut.up_to_vv {
            tracing::warn!("ignoring PushRollup that is not the cut that was asked for");
            return Ok(());
        }
        // One lease per doc means at most one producer reaches this
        // insert at a time; the link check inside `insert_rollup` is
        // the backstop. Compaction is part of the same transaction.
        match queries::insert_rollup(&state.db, doc_id, from_vv, vv, blob).await? {
            queries::InsertRollup::Inserted {
                id,
                updates_deleted,
            } => {
                tracing::info!(
                    rollup_row_id = id,
                    updates_deleted,
                    "ws push_rollup persisted"
                );
            }
            queries::InsertRollup::Mismatch { latest_vv } => {
                tracing::warn!(
                    has_latest = latest_vv.is_some(),
                    "ignoring rollup that does not link to the latest one"
                );
            }
        }
        Ok(())
    }
    .instrument(span)
    .await
}

async fn recv_msgpack<T: DeserializeOwned>(socket: &mut WebSocket) -> Result<T, SessionError> {
    loop {
        let msg = socket
            .recv()
            .await
            .ok_or(SessionError::Closed)?
            .map_err(SessionError::Ws)?;
        return match msg {
            Message::Binary(bytes) => Ok(rmp_serde::from_slice(&bytes)?),
            Message::Close(_) => Err(SessionError::Closed),
            // Pings are answered by axum transparently; we just keep
            // looping until a payload arrives.
            Message::Ping(_) | Message::Pong(_) => continue,
            Message::Text(_) => Err(SessionError::UnexpectedTextFrame),
        };
    }
}

async fn send_msgpack<T: Serialize>(socket: &mut WebSocket, value: &T) -> Result<(), SessionError> {
    let bytes = rmp_serde::to_vec_named(value)?;
    socket.send(Message::Binary(bytes.into())).await?;
    Ok(())
}
