//! End-to-end WS sync: real server, real sqlite, real msgpack frames
//! (HTTP setup calls are JSON like every other client).
//!
//! Blobs in these tests are filler bytes and their headers (spans,
//! vectors) are made up to suit: the server reads the header and never
//! the blob, so no Loro doc and no real DEK is needed. Signup still needs valid
//! crypto material because the auth route checks shape; we use the
//! weak Argon2 params from the auth tests so the suite stays fast.

use futures_util::{SinkExt, StreamExt};
use http::header::AUTHORIZATION;
use monoplan_core::{
    Dek, derive_password_master, derive_recovery_master, generate_recovery_code, random_bytes,
};
use monoplan_protocol::{
    Chain, ClientFrame, CreateDocRequest, CreateDocResponse, DeleteAccountRequest,
    DeviceCredential, DeviceRegistration, EncryptedBlob, Header, Hello, HelloAck, HelloRejected,
    KdfParams, PROTOCOL_VERSION, PresentAccount, RecoveryMaterial, Row, ServerFrame, SignupRequest,
    SignupResponse, Span, Sv, Vv,
};
use monoplan_server::sync::{RollupCoordinator, queries};
use monoplan_server::{AppState, router};
use reqwest::header::CONTENT_TYPE;
use serde::Serialize;
use serde::de::DeserializeOwned;
use std::sync::OnceLock;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use uuid::Uuid;

const JSON: &str = "application/json";

fn weak_params() -> KdfParams {
    KdfParams {
        m_kib: 8,
        t: 1,
        p: 1,
    }
}

/// Signup enrols a recovery code unconditionally; sync tests never
/// redeem it, so only the material is kept.
fn enrol_recovery(dek: &Dek, kdf_params: KdfParams) -> RecoveryMaterial {
    let code = generate_recovery_code().unwrap();
    let salt: [u8; 16] = random_bytes();
    let r_master = derive_recovery_master(code.as_str(), &salt, kdf_params).unwrap();
    let r_wrapped = r_master.kek().unwrap().wrap(dek).unwrap();
    RecoveryMaterial {
        recovery_salt: salt.to_vec(),
        recovery_auth_secret: r_master.auth_secret().unwrap().as_bytes().to_vec(),
        recovery_wrapped_dek: r_wrapped.ciphertext,
        recovery_wrapped_dek_nonce: r_wrapped.nonce.to_vec(),
    }
}

struct TestServer {
    base: String,
    ws_base: String,
    state: AppState,
    handle: tokio::task::JoinHandle<()>,
}

impl TestServer {
    async fn start() -> Self {
        Self::start_inner(None).await
    }

    async fn start_with_rollup_config(threshold_blobs: u64, timeout: std::time::Duration) -> Self {
        Self::start_inner(Some(RollupCoordinator::with_config(
            threshold_blobs,
            timeout,
        )))
        .await
    }

    async fn start_inner(rollup_coord: Option<RollupCoordinator>) -> Self {
        let mut state = AppState::open_in_memory().await.unwrap();
        if let Some(coord) = rollup_coord {
            state.rollup_coordinator = coord;
        }
        let app = router(state.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let base = format!("http://{}", addr);
        let ws_base = format!("ws://{}", addr);
        let handle = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        Self {
            base,
            ws_base,
            state,
            handle,
        }
    }
}

impl Drop for TestServer {
    fn drop(&mut self) {
        self.handle.abort();
    }
}

fn http() -> &'static reqwest::Client {
    static C: OnceLock<reqwest::Client> = OnceLock::new();
    C.get_or_init(reqwest::Client::new)
}

async fn post_json<Req, Resp>(url: &str, body: &Req) -> Resp
where
    Req: Serialize,
    Resp: DeserializeOwned,
{
    post_json_authed(url, body, None).await
}

async fn post_json_authed<Req, Resp>(url: &str, body: &Req, token: Option<&str>) -> Resp
where
    Req: Serialize,
    Resp: DeserializeOwned,
{
    let bytes = serde_json::to_vec(body).unwrap();
    let mut req = http().post(url).header(CONTENT_TYPE, JSON).body(bytes);
    if let Some(t) = token {
        req = req.bearer_auth(t);
    }
    let resp = req.send().await.unwrap();
    assert!(
        resp.status().is_success(),
        "expected 2xx, got {}: {}",
        resp.status(),
        resp.text().await.unwrap_or_default()
    );
    let bytes = resp.bytes().await.unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

struct Account {
    server: TestServer,
    device_token: String,
    device_id: Uuid,
    account_id: Uuid,
    primary_doc_id: Uuid,
    /// Password material, for the calls that re-verify the password.
    master_salt: Vec<u8>,
    kdf_params: KdfParams,
}

const PASSWORD: &[u8] = b"correct horse battery staple";

struct ExtraDevice {
    device_token: String,
    device_id: Uuid,
}

async fn register_second_device(acc: &Account, name: &str) -> ExtraDevice {
    let resp: DeviceCredential = post_json_authed(
        &format!("{}/api/devices", acc.server.base),
        &DeviceRegistration {
            name: name.into(),
            kind: "linux".into(),
        },
        Some(&acc.device_token),
    )
    .await;
    ExtraDevice {
        device_token: resp.device_token,
        device_id: Uuid::parse_str(&resp.device_id).unwrap(),
    }
}

/// Create a second doc the account owns through the real endpoint.
/// The wrap (nominally the doc's DEK under the Home DEK) is fake bytes:
/// the server stores it opaquely and these tests never unwrap.
async fn create_doc(acc: &Account) -> Uuid {
    let resp: CreateDocResponse = post_json_authed(
        &format!("{}/api/docs", acc.server.base),
        &CreateDocRequest {
            wrapped_dek: vec![7u8; 48],
            wrapped_dek_nonce: vec![6u8; 24],
        },
        Some(&acc.device_token),
    )
    .await;
    Uuid::parse_str(&resp.doc_id).unwrap()
}

/// `OpenDoc` on an already-handshaken connection; returns the epoch.
async fn open_doc(ws: &mut WsStream, doc_id: Uuid) -> u64 {
    send_msgpack(ws, &ClientFrame::OpenDoc { doc_id }).await;
    match recv_msgpack::<ServerFrame>(ws).await {
        ServerFrame::DocOpened {
            doc_id: opened,
            epoch,
        } => {
            assert_eq!(opened, doc_id);
            epoch
        }
        other => panic!("expected DocOpened, got {other:?}"),
    }
}

/// The next frame must be a `Presence` for `doc_id`; returns its
/// accounts sorted by id so two lists compare regardless of open order.
async fn expect_presence(ws: &mut WsStream, doc_id: Uuid) -> Vec<PresentAccount> {
    match recv_msgpack::<ServerFrame>(ws).await {
        ServerFrame::Presence {
            doc_id: d,
            mut accounts,
        } => {
            assert_eq!(d, doc_id);
            accounts.sort_by_key(|a| a.account_id);
            accounts
        }
        other => panic!("expected Presence, got {other:?}"),
    }
}

fn account_ids(accounts: &[PresentAccount]) -> Vec<Uuid> {
    accounts.iter().map(|a| a.account_id).collect()
}

/// Fail if any frame at all arrives within `window`.
async fn assert_no_frame(ws: &mut WsStream, window: std::time::Duration) {
    match tokio::time::timeout(window, recv_msgpack::<ServerFrame>(ws)).await {
        Ok(frame) => panic!("unexpected frame: {frame:?}"),
        Err(_) => {}
    }
}

async fn signup_account() -> Account {
    signup_into(TestServer::start().await).await
}

async fn signup_account_with_rollup_config(
    threshold_blobs: u64,
    timeout: std::time::Duration,
) -> Account {
    signup_into(TestServer::start_with_rollup_config(threshold_blobs, timeout).await).await
}

async fn signup_into(server: TestServer) -> Account {
    let email = format!("user-{}@example.com", Uuid::now_v7());
    let kdf_params = weak_params();
    let master_salt: [u8; 16] = random_bytes();
    let master = derive_password_master(PASSWORD, &master_salt, kdf_params).unwrap();
    let kek = master.kek().unwrap();
    let auth_secret = master.auth_secret().unwrap();
    let dek = Dek::generate();
    let wrapped = kek.wrap(&dek).unwrap();

    let resp: SignupResponse = post_json(
        &format!("{}/api/account/signup", server.base),
        &SignupRequest {
            email,
            master_salt: master_salt.to_vec(),
            kdf_params,
            auth_secret: auth_secret.as_bytes().to_vec(),
            wrapped_dek: wrapped.ciphertext,
            wrapped_dek_nonce: wrapped.nonce.to_vec(),
            recovery: enrol_recovery(&dek, kdf_params),
            device_name: "sync-test".into(),
            device_kind: "linux".into(),
            primary_doc_id: None,
        },
    )
    .await;
    Account {
        device_id: Uuid::parse_str(&resp.device_id).unwrap(),
        account_id: Uuid::parse_str(&resp.account_id).unwrap(),
        primary_doc_id: Uuid::parse_str(&resp.primary_doc_id).unwrap(),
        device_token: resp.device_token,
        server,
        master_salt: master_salt.to_vec(),
        kdf_params,
    }
}

type WsStream =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn connect_ws(server: &TestServer, token: &str) -> WsStream {
    let url = format!("{}/api/sync", server.ws_base);
    let mut req = url.into_client_request().unwrap();
    req.headers_mut()
        .insert(AUTHORIZATION, format!("Bearer {token}").parse().unwrap());
    let (ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    ws
}

async fn send_msgpack<T: Serialize>(ws: &mut WsStream, value: &T) {
    let bytes = rmp_serde::to_vec_named(value).unwrap();
    ws.send(Message::Binary(bytes.into())).await.unwrap();
}

async fn recv_msgpack<T: DeserializeOwned>(ws: &mut WsStream) -> T {
    loop {
        let msg = ws.next().await.expect("stream closed").unwrap();
        match msg {
            Message::Binary(bytes) => return rmp_serde::from_slice(&bytes).unwrap(),
            Message::Ping(_) | Message::Pong(_) => continue,
            other => panic!("unexpected ws message: {:?}", other),
        }
    }
}

/// Version handshake only: `Hello` → `HelloAck`. No doc is open yet.
async fn hello(ws: &mut WsStream) -> HelloAck {
    send_msgpack(
        ws,
        &Hello {
            client: "monoplan-cli-test".into(),
            client_version: env!("CARGO_PKG_VERSION").into(),
            supported_protocol_versions: vec![PROTOCOL_VERSION],
        },
    )
    .await;
    recv_msgpack(ws).await
}

/// Full connection setup as a client does it: version handshake, then
/// `OpenDoc` for `doc_id`. Returns the doc's epoch from `DocOpened`.
/// The server subscribes the connection before replying, so once this
/// returns the connection receives every later broadcast on the doc.
async fn handshake(ws: &mut WsStream, doc_id: Uuid) -> u64 {
    hello(ws).await;
    send_msgpack(ws, &ClientFrame::OpenDoc { doc_id }).await;
    match recv_msgpack::<ServerFrame>(ws).await {
        ServerFrame::DocOpened {
            doc_id: opened,
            epoch,
        } => {
            assert_eq!(opened, doc_id);
            epoch
        }
        other => panic!("expected DocOpened, got {other:?}"),
    }
}

fn fake_blob(seed: u8) -> EncryptedBlob {
    EncryptedBlob {
        nonce: vec![seed; 24],
        ciphertext: vec![seed; 64],
    }
}

/// The chain value a test peer has at `count` ops. Any fixed function
/// does: the server only stores and compares. No ops is the empty value.
fn chain_at(peer: u64, count: i32) -> Chain {
    if count == 0 {
        return Chain::EMPTY;
    }
    let mut b = [0xC4u8; 16];
    b[..8].copy_from_slice(&peer.to_le_bytes());
    b[8..12].copy_from_slice(&count.to_le_bytes());
    Chain(b)
}

/// Ops `start+1..=end` of `peer`, with the chain values a well-behaved
/// device would state.
fn span(peer: u64, start: i32, end: i32) -> Span {
    Span {
        peer,
        start,
        end,
        from_chain: chain_at(peer, start),
        to_chain: chain_at(peer, end),
    }
}

fn update_row(spans: Vec<Span>, seed: u8) -> Row {
    Row {
        header: Header::Update { spans },
        blob: fake_blob(seed),
    }
}

/// Send one push and return the server's reply to it.
async fn push(ws: &mut WsStream, doc_id: Uuid, spans: Vec<Span>, seed: u8) -> ServerFrame {
    send_msgpack(
        ws,
        &ClientFrame::PushUpdates {
            doc_id,
            spans,
            blob: fake_blob(seed),
        },
    )
    .await;
    recv_msgpack(ws).await
}

/// A push that must be stored: the ack names the doc and echoes the spans.
async fn push_ok(ws: &mut WsStream, doc_id: Uuid, spans: Vec<Span>, seed: u8) {
    match push(ws, doc_id, spans.clone(), seed).await {
        ServerFrame::PushAck {
            doc_id: d,
            spans: s,
        } => {
            assert_eq!(d, doc_id);
            assert_eq!(s, spans);
        }
        other => panic!("expected PushAck, got {other:?}"),
    }
}

/// A push that must be refused: returns where the server says it stands.
async fn push_refused(ws: &mut WsStream, doc_id: Uuid, spans: Vec<Span>, seed: u8) -> Sv {
    match push(ws, doc_id, spans, seed).await {
        ServerFrame::PushRejected { doc_id: d, sv } => {
            assert_eq!(d, doc_id);
            sv
        }
        other => panic!("expected PushRejected, got {other:?}"),
    }
}

/// The server's vector with every peer at the chain value `span` gives it.
fn sv_of(entries: &[(u64, i32)]) -> Sv {
    entries
        .iter()
        .map(|&(p, c)| (p, c, chain_at(p, c)))
        .collect()
}

/// One pull, start to finish: every frame's rows in the order sent, and
/// the vector from the last frame. Checks the framing contract on the
/// way: `sv` on the `complete` frame and on no other.
async fn pull_frames(ws: &mut WsStream, doc_id: Uuid, vv: Vv) -> (Vec<Vec<Row>>, Sv) {
    send_msgpack(ws, &ClientFrame::Pull { doc_id, vv }).await;
    let mut frames = Vec::new();
    loop {
        match recv_msgpack::<ServerFrame>(ws).await {
            ServerFrame::UpdatesBatch {
                doc_id: d,
                rows,
                complete,
                sv,
            } => {
                assert_eq!(d, doc_id);
                assert_eq!(sv.is_some(), complete, "sv rides the last frame only");
                frames.push(rows);
                if let Some(sv) = sv {
                    return (frames, sv);
                }
            }
            other => panic!("expected UpdatesBatch, got {other:?}"),
        }
    }
}

async fn pull(ws: &mut WsStream, doc_id: Uuid, vv: Vv) -> (Vec<Row>, Sv) {
    let (frames, sv) = pull_frames(ws, doc_id, vv).await;
    (frames.into_iter().flatten().collect(), sv)
}

async fn expect_rollup_request(ws: &mut WsStream, doc_id: Uuid) -> (Option<Vv>, Vv) {
    let frame = tokio::time::timeout(
        std::time::Duration::from_secs(2),
        recv_msgpack::<ServerFrame>(ws),
    )
    .await
    .expect("RollupRequest never arrived");
    match frame {
        ServerFrame::RollupRequest {
            doc_id: d,
            base_vv,
            up_to_vv,
        } => {
            assert_eq!(d, doc_id);
            (base_vv, up_to_vv)
        }
        other => panic!("expected RollupRequest, got {other:?}"),
    }
}

async fn send_rollup(ws: &mut WsStream, doc_id: Uuid, from_vv: Option<Vv>, vv: Vv, seed: u8) {
    send_msgpack(
        ws,
        &ClientFrame::PushRollup {
            doc_id,
            from_vv,
            vv,
            blob: fake_blob(seed),
        },
    )
    .await;
}

/// Poll until the doc holds `target` rollups (a `PushRollup` has no
/// reply to wait on), then return their headers.
async fn wait_for_rollups(acc: &Account, doc_id: Uuid, target: usize) -> Vec<queries::RollupMeta> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    loop {
        let rollups = queries::list_rollups(&acc.server.state.db, doc_id)
            .await
            .unwrap();
        if rollups.len() >= target {
            assert_eq!(rollups.len(), target);
            return rollups;
        }
        if std::time::Instant::now() > deadline {
            panic!("rollup {target} never landed (have {})", rollups.len());
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
}

async fn update_rows(acc: &Account, doc_id: Uuid) -> u64 {
    queries::update_row_count(&acc.server.state.db, doc_id)
        .await
        .unwrap()
}

fn vvm(entries: &[(u64, i32)]) -> queries::VvMap {
    entries.iter().copied().collect()
}

// ---------- push ----------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_must_extend_exactly_from_where_the_server_stands() {
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;

    // A peer the server has never seen stands at 0 with the empty value.
    assert_eq!(
        push_refused(&mut ws, doc, vec![span(1, 2, 3)], 1).await,
        vec![]
    );
    let mut wrong_empty = span(1, 0, 3);
    wrong_empty.from_chain = chain_at(1, 9);
    assert_eq!(
        push_refused(&mut ws, doc, vec![wrong_empty], 1).await,
        vec![]
    );

    push_ok(&mut ws, doc, vec![span(1, 0, 3)], 1).await;
    let at3 = sv_of(&[(1, 3)]);

    // A gap, an overlap, and a replay of the very same push.
    assert_eq!(
        push_refused(&mut ws, doc, vec![span(1, 5, 6)], 2).await,
        at3
    );
    assert_eq!(
        push_refused(&mut ws, doc, vec![span(1, 2, 4)], 2).await,
        at3
    );
    assert_eq!(
        push_refused(&mut ws, doc, vec![span(1, 0, 3)], 1).await,
        at3
    );

    // The right count over a different run of the peer's ops: the
    // counters cannot tell, the chain value does.
    let mut forked = span(1, 3, 5);
    forked.from_chain = chain_at(1, 77);
    assert_eq!(push_refused(&mut ws, doc, vec![forked], 2).await, at3);

    // Nothing of the refused pushes was stored.
    assert_eq!(update_rows(&acc, doc).await, 1);

    push_ok(&mut ws, doc, vec![span(1, 3, 5)], 2).await;
    assert_eq!(update_rows(&acc, doc).await, 2);
    assert_eq!(
        queries::doc_sv(&acc.server.state.db, doc).await.unwrap(),
        sv_of(&[(1, 5)])
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn retry_after_a_lost_ack_is_refused_stores_nothing_and_is_not_rebroadcast() {
    // There is no push id. A device that never saw its ack sends the
    // same push again; it no longer extends from where the server
    // stands, so it is refused, and the reply's vector shows the ops
    // arrived the first time.
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let device_b = register_second_device(&acc, "device-b").await;
    let mut ws_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws_a, doc).await;
    let mut ws_b = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut ws_b, doc).await;
    wait_for_subscribers(&acc, 2).await;

    push_ok(&mut ws_a, doc, vec![span(1, 0, 2)], 3).await;
    match recv_msgpack::<ServerFrame>(&mut ws_b).await {
        ServerFrame::UpdatesBroadcast { rows, .. } => assert_eq!(rows.len(), 1),
        other => panic!("expected UpdatesBroadcast on B, got {other:?}"),
    }

    let sv = push_refused(&mut ws_a, doc, vec![span(1, 0, 2)], 3).await;
    assert_eq!(sv, sv_of(&[(1, 2)]), "the retry learns its ops are held");
    assert_eq!(update_rows(&acc, doc).await, 1, "no second row");
    assert_no_frame(&mut ws_b, std::time::Duration::from_millis(200)).await;

    // The device carries on from there.
    push_ok(&mut ws_a, doc, vec![span(1, 2, 3)], 4).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_push_lands_whole_or_not_at_all() {
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;

    push_ok(&mut ws, doc, vec![span(1, 0, 2)], 1).await;
    let before = sv_of(&[(1, 2)]);

    // One good span and one that does not extend: neither is stored,
    // and the good span's peer does not move.
    let sv = push_refused(&mut ws, doc, vec![span(2, 0, 4), span(1, 3, 5)], 2).await;
    assert_eq!(sv, before);
    assert_eq!(
        queries::doc_sv(&acc.server.state.db, doc).await.unwrap(),
        before
    );

    // Malformed pushes are refused the same way: no spans, a peer named
    // twice, a span that does not run forwards.
    assert_eq!(push_refused(&mut ws, doc, vec![], 2).await, before);
    assert_eq!(
        push_refused(&mut ws, doc, vec![span(1, 2, 3), span(1, 3, 4)], 2).await,
        before
    );
    assert_eq!(
        push_refused(&mut ws, doc, vec![span(1, 2, 2)], 2).await,
        before
    );
    assert_eq!(
        push_refused(&mut ws, doc, vec![span(3, 0, -1)], 2).await,
        before
    );
    assert_eq!(update_rows(&acc, doc).await, 1);

    // Spans are not tied to the pushing device's own peer: a push may
    // carry several peers' ops (what restores a server after a rewind)
    // and every one of them advances together.
    push_ok(&mut ws, doc, vec![span(2, 0, 4), span(1, 2, 5)], 3).await;
    assert_eq!(
        queries::doc_sv(&acc.server.state.db, doc).await.unwrap(),
        sv_of(&[(1, 5), (2, 4)])
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn handshake_rejected_when_no_shared_protocol_version() {
    let acc = signup_account().await;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;

    send_msgpack(
        &mut ws,
        &Hello {
            client: "monoplan-cli-test".into(),
            client_version: "0.0.0".into(),
            supported_protocol_versions: vec![999],
        },
    )
    .await;
    let rejected: HelloRejected = recv_msgpack(&mut ws).await;
    assert!(rejected.reason.contains("no shared protocol version"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ws_upgrade_without_token_is_rejected() {
    let server = TestServer::start().await;
    let url = format!("{}/api/sync", server.ws_base);
    let req = url.into_client_request().unwrap();
    let err = tokio_tungstenite::connect_async(req).await.unwrap_err();
    let msg = err.to_string();
    assert!(
        msg.contains("401") || msg.contains("Unauthorized"),
        "expected 401 in error, got: {msg}"
    );
}

// ---------- broadcast ----------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_on_a_broadcasts_to_b_not_a() {
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let device_b = register_second_device(&acc, "device-b").await;

    let mut ws_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws_a, doc).await;
    let mut ws_b = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut ws_b, doc).await;
    wait_for_subscribers(&acc, 2).await;

    push_ok(&mut ws_a, doc, vec![span(1, 0, 2)], 7).await;

    // B receives the row as stored: header and blob.
    match recv_msgpack::<ServerFrame>(&mut ws_b).await {
        ServerFrame::UpdatesBroadcast { doc_id, rows } => {
            assert_eq!(doc_id, doc);
            assert_eq!(rows, vec![update_row(vec![span(1, 0, 2)], 7)]);
        }
        other => panic!("expected UpdatesBroadcast on B, got {other:?}"),
    }

    // A must not hear its own push. A refused push reaches nobody.
    assert_no_frame(&mut ws_a, std::time::Duration::from_millis(200)).await;
    push_refused(&mut ws_a, doc, vec![span(1, 5, 6)], 8).await;
    assert_no_frame(&mut ws_b, std::time::Duration::from_millis(200)).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_on_one_tab_broadcasts_to_other_tab_same_device() {
    // Multi-tab on the same device: two WS connections share the
    // device cookie. Broadcast must exclude only the originating
    // *connection*, not every connection sharing the device id —
    // otherwise tab→tab updates silently drop.
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;

    let mut tab_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut tab_a, doc).await;
    let mut tab_b = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut tab_b, doc).await;
    wait_for_subscribers(&acc, 2).await;

    push_ok(&mut tab_a, doc, vec![span(1, 0, 1)], 11).await;

    match recv_msgpack::<ServerFrame>(&mut tab_b).await {
        ServerFrame::UpdatesBroadcast { rows, .. } => {
            assert_eq!(rows, vec![update_row(vec![span(1, 0, 1)], 11)]);
        }
        other => panic!("expected UpdatesBroadcast on B, got {other:?}"),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn subscriber_unregisters_on_disconnect() {
    let acc = signup_account().await;
    let _device_b = register_second_device(&acc, "device-b").await;

    let mut ws_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws_a, acc.primary_doc_id).await;
    wait_for_subscribers(&acc, 1).await;
    drop(ws_a);
    wait_for_subscribers(&acc, 0).await;
}

// ---------- pull ----------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pull_sends_the_rows_past_the_vector_in_arrival_order_then_the_servers_vector() {
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;

    // An empty doc: one empty, complete frame.
    let (frames, sv) = pull_frames(&mut ws, doc, vec![]).await;
    assert_eq!(frames, vec![Vec::<Row>::new()]);
    assert_eq!(sv, vec![]);

    let r1 = vec![span(1, 0, 2)];
    let r2 = vec![span(2, 0, 1)];
    let r3 = vec![span(1, 2, 3), span(2, 1, 4)];
    push_ok(&mut ws, doc, r1.clone(), 1).await;
    push_ok(&mut ws, doc, r2.clone(), 2).await;
    push_ok(&mut ws, doc, r3.clone(), 3).await;
    let all = sv_of(&[(1, 3), (2, 4)]);

    // A fresh device is a pull with an empty vector: everything.
    let (rows, sv) = pull(&mut ws, doc, vec![]).await;
    assert_eq!(
        rows,
        vec![
            update_row(r1.clone(), 1),
            update_row(r2.clone(), 2),
            update_row(r3.clone(), 3)
        ]
    );
    assert_eq!(sv, all);

    // Holding peer 1's first two ops: the first row is left out.
    let (rows, sv) = pull(&mut ws, doc, vec![(1, 2)]).await;
    assert_eq!(
        rows,
        vec![update_row(r2.clone(), 2), update_row(r3.clone(), 3)]
    );
    assert_eq!(sv, all);

    // A row goes out if any one of its spans ends past the vector.
    let (rows, _) = pull(&mut ws, doc, vec![(1, 3), (2, 1)]).await;
    assert_eq!(rows, vec![update_row(r3.clone(), 3)]);

    // Holding everything, or more than the server does (a device ahead
    // of a rewound server): nothing but the vector. Order and explicit
    // zeroes in the request carry no meaning.
    for vv in [vec![(2, 4), (1, 3)], vec![(1, 9), (2, 9), (3, 0), (7, 5)]] {
        let (rows, sv) = pull(&mut ws, doc, vv).await;
        assert!(rows.is_empty());
        assert_eq!(sv, all);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pull_splits_update_rows_across_frames_at_the_byte_cap() {
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;

    // Three rows of 120 KiB against a 256 KiB frame: two, then one.
    let big = |seed: u8| EncryptedBlob {
        nonce: vec![seed; 24],
        ciphertext: vec![seed; 120 * 1024],
    };
    for i in 0..3i32 {
        send_msgpack(
            &mut ws,
            &ClientFrame::PushUpdates {
                doc_id: doc,
                spans: vec![span(1, i, i + 1)],
                blob: big(i as u8),
            },
        )
        .await;
        assert!(matches!(
            recv_msgpack::<ServerFrame>(&mut ws).await,
            ServerFrame::PushAck { .. }
        ));
    }

    let (frames, sv) = pull_frames(&mut ws, doc, vec![]).await;
    assert_eq!(frames.iter().map(Vec::len).collect::<Vec<_>>(), vec![2, 1]);
    assert_eq!(frames[1][0].blob, big(2));
    assert_eq!(sv, sv_of(&[(1, 3)]));
}

// ---------- rollups and compaction ----------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn no_rollup_request_below_threshold() {
    let acc = signup_account_with_rollup_config(5, std::time::Duration::from_secs(60)).await;
    let doc = acc.primary_doc_id;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;

    for i in 0..4 {
        push_ok(&mut ws, doc, vec![span(1, i, i + 1)], i as u8).await;
    }
    pull(&mut ws, doc, vec![]).await;
    assert_no_frame(&mut ws, std::time::Duration::from_millis(200)).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_at_threshold_asks_for_the_head_at_the_servers_vector_and_it_compacts() {
    let acc = signup_account_with_rollup_config(3, std::time::Duration::from_secs(60)).await;
    let doc = acc.primary_doc_id;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;

    push_ok(&mut ws, doc, vec![span(1, 0, 2)], 1).await;
    push_ok(&mut ws, doc, vec![span(2, 0, 1)], 2).await;
    // The third row reaches the threshold. The ack comes first, then
    // the request: no rollup yet, so the head, cut at the server's own
    // vector, which includes the push just acked.
    push_ok(&mut ws, doc, vec![span(1, 2, 5)], 3).await;
    let (base_vv, up_to_vv) = expect_rollup_request(&mut ws, doc).await;
    assert_eq!(base_vv, None);
    assert_eq!(up_to_vv, vec![(1, 5), (2, 1)]);

    // One request in flight per doc: more pushes ask for nothing.
    push_ok(&mut ws, doc, vec![span(1, 5, 6)], 4).await;
    assert_no_frame(&mut ws, std::time::Duration::from_millis(200)).await;

    send_rollup(&mut ws, doc, None, up_to_vv.clone(), 0xAA).await;
    let rollups = wait_for_rollups(&acc, doc, 1).await;
    assert_eq!(rollups[0].from_vv, None);
    assert_eq!(rollups[0].vv, vvm(&[(1, 5), (2, 1)]));

    // Compaction rode the same transaction: the three rows under the
    // cut are gone, the one pushed after the request stays.
    assert_eq!(update_rows(&acc, doc).await, 1);

    // A fresh device now gets the head, then the row past it. The
    // server's vector is untouched by any of this.
    let (frames, sv) = pull_frames(&mut ws, doc, vec![]).await;
    assert_eq!(
        frames,
        vec![
            vec![Row {
                header: Header::Rollup {
                    from_vv: None,
                    vv: vec![(1, 5), (2, 1)],
                },
                blob: fake_blob(0xAA),
            }],
            vec![update_row(vec![span(1, 5, 6)], 4)],
        ],
        "a rollup travels alone in its frame"
    );
    assert_eq!(sv, sv_of(&[(1, 6), (2, 1)]));

    // A device that holds everything under the head is not sent it.
    let (rows, _) = pull(&mut ws, doc, vec![(1, 5), (2, 1)]).await;
    assert_eq!(rows, vec![update_row(vec![span(1, 5, 6)], 4)]);
    // One that holds less than the head on any peer downloads it whole.
    let (rows, _) = pull(&mut ws, doc, vec![(1, 6)]).await;
    assert_eq!(rows.len(), 1);
    assert!(matches!(rows[0].header, Header::Rollup { .. }));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rollups_link_each_to_the_one_before_and_a_pull_gets_the_ones_it_lacks() {
    let acc = signup_account_with_rollup_config(2, std::time::Duration::from_secs(60)).await;
    let doc = acc.primary_doc_id;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;

    push_ok(&mut ws, doc, vec![span(1, 0, 1)], 1).await;
    push_ok(&mut ws, doc, vec![span(1, 1, 2)], 2).await;
    let (base, cut1) = expect_rollup_request(&mut ws, doc).await;
    assert_eq!((base, cut1.clone()), (None, vec![(1, 2)]));
    send_rollup(&mut ws, doc, None, cut1.clone(), 0xA1).await;
    wait_for_rollups(&acc, doc, 1).await;

    // The next request starts where the head ends.
    push_ok(&mut ws, doc, vec![span(1, 2, 3)], 3).await;
    push_ok(&mut ws, doc, vec![span(2, 0, 4)], 4).await;
    let (base, cut2) = expect_rollup_request(&mut ws, doc).await;
    assert_eq!(base, Some(cut1.clone()));
    assert_eq!(cut2, vec![(1, 3), (2, 4)]);
    send_rollup(&mut ws, doc, Some(cut1.clone()), cut2.clone(), 0xA2).await;
    let rollups = wait_for_rollups(&acc, doc, 2).await;
    assert_eq!(rollups[1].from_vv, Some(rollups[0].vv.clone()));
    assert_eq!(update_rows(&acc, doc).await, 0);

    let head = Row {
        header: Header::Rollup {
            from_vv: None,
            vv: cut1.clone(),
        },
        blob: fake_blob(0xA1),
    };
    let second = Row {
        header: Header::Rollup {
            from_vv: Some(cut1.clone()),
            vv: cut2.clone(),
        },
        blob: fake_blob(0xA2),
    };

    // Empty vector: both, in order. Holding the head: the second only.
    // Holding both: nothing.
    let (rows, _) = pull(&mut ws, doc, vec![]).await;
    assert_eq!(rows, vec![head, second.clone()]);
    let (rows, _) = pull(&mut ws, doc, cut1).await;
    assert_eq!(rows, vec![second]);
    let (rows, sv) = pull(&mut ws, doc, cut2).await;
    assert!(rows.is_empty());
    assert_eq!(sv, sv_of(&[(1, 3), (2, 4)]));
    // Nothing is past the latest rollup, so nothing more is asked for.
    assert_no_frame(&mut ws, std::time::Duration::from_millis(200)).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_the_requested_cut_from_the_lease_holder_is_taken() {
    let acc = signup_account_with_rollup_config(2, std::time::Duration::from_secs(60)).await;
    let doc = acc.primary_doc_id;
    let device_b = register_second_device(&acc, "device-b").await;
    let mut ws_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws_a, doc).await;

    // Unsolicited: no request is in flight.
    send_rollup(&mut ws_a, doc, None, vec![(1, 1)], 0xE0).await;

    push_ok(&mut ws_a, doc, vec![span(1, 0, 1)], 1).await;
    push_ok(&mut ws_a, doc, vec![span(1, 1, 2)], 2).await;
    let (_, cut) = expect_rollup_request(&mut ws_a, doc).await;

    // Another connection answers a request it was not sent.
    let mut ws_b = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut ws_b, doc).await;
    send_rollup(&mut ws_b, doc, None, cut.clone(), 0xE1).await;
    // The server serves B's frames in order, so by the time this pull
    // is answered the rollup above has been dealt with.
    let (rows, _) = pull(&mut ws_b, doc, vec![]).await;
    assert_eq!(rows.len(), 2, "B's rollup was not taken");
    assert_eq!(wait_for_rollups(&acc, doc, 0).await.len(), 0);

    // The holder answers with a cut of its own choosing (short of the
    // server's vector, as a cut at its own `known` could be): dropped,
    // and the request is spent.
    send_rollup(&mut ws_a, doc, None, vec![(1, 1)], 0xE2).await;
    pull(&mut ws_a, doc, vec![(1, 2)]).await;
    // That pull found the doc still due and the lease free: asked again.
    let (base, again) = expect_rollup_request(&mut ws_a, doc).await;
    assert_eq!((base, again.clone()), (None, cut));
    assert_eq!(wait_for_rollups(&acc, doc, 0).await.len(), 0);

    // A head offered as a later rollup: not the cut either.
    send_rollup(&mut ws_a, doc, Some(vec![(1, 1)]), again.clone(), 0xE3).await;
    pull(&mut ws_a, doc, vec![(1, 2)]).await;
    let (_, third) = expect_rollup_request(&mut ws_a, doc).await;
    send_rollup(&mut ws_a, doc, None, third, 0xAA).await;
    wait_for_rollups(&acc, doc, 1).await;
    assert_eq!(update_rows(&acc, doc).await, 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rollup_answered_after_its_lease_expired_is_ignored() {
    // Lease timeout 300ms. A is asked and sits on it; once the lease
    // has expired B's push is asked instead. A's late answer is dropped
    // even though it is a well-formed head, and does not disturb B's
    // lease; B's answer lands.
    let acc = signup_account_with_rollup_config(2, std::time::Duration::from_millis(300)).await;
    let doc = acc.primary_doc_id;
    let device_b = register_second_device(&acc, "device-b").await;
    let mut ws_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws_a, doc).await;
    let mut ws_b = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut ws_b, doc).await;

    push_ok(&mut ws_a, doc, vec![span(1, 0, 1)], 1).await;
    push_ok(&mut ws_a, doc, vec![span(1, 1, 2)], 2).await;
    let (_, a_cut) = expect_rollup_request(&mut ws_a, doc).await;
    assert_eq!(a_cut, vec![(1, 2)]);
    for _ in 0..2 {
        assert!(matches!(
            recv_msgpack::<ServerFrame>(&mut ws_b).await,
            ServerFrame::UpdatesBroadcast { .. }
        ));
    }

    tokio::time::sleep(std::time::Duration::from_millis(400)).await;

    push_ok(&mut ws_b, doc, vec![span(2, 0, 1)], 3).await;
    let (base, b_cut) = expect_rollup_request(&mut ws_b, doc).await;
    assert_eq!(base, None);
    assert_eq!(b_cut, vec![(1, 2), (2, 1)]);

    // A hears B's push, then answers late. The refused push after it is
    // only a round trip: the server serves A's frames in order, so its
    // reply means the rollup has been dealt with.
    assert!(matches!(
        recv_msgpack::<ServerFrame>(&mut ws_a).await,
        ServerFrame::UpdatesBroadcast { .. }
    ));
    send_rollup(&mut ws_a, doc, None, a_cut, 0xA0).await;
    push_refused(&mut ws_a, doc, vec![span(1, 9, 10)], 0).await;
    assert_eq!(wait_for_rollups(&acc, doc, 0).await.len(), 0);

    send_rollup(&mut ws_b, doc, None, b_cut.clone(), 0xB0).await;
    let rollups = wait_for_rollups(&acc, doc, 1).await;
    assert_eq!(queries::vv_wire(&rollups[0].vv), b_cut);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_pull_is_asked_for_the_rollup_a_dropped_connection_owed() {
    // Long lease timeout, so only an explicit release can free it.
    // Connection 1 has A and B open and is asked for a rollup of B.
    // It drops without answering. Device b, pulling B, must be asked
    // at once: the lease was handed back for every open doc, and a
    // completed pull is a moment the server asks.
    let acc = signup_account_with_rollup_config(3, std::time::Duration::from_secs(30)).await;
    let doc_a = acc.primary_doc_id;
    let doc_b = create_doc(&acc).await;
    let device_b = register_second_device(&acc, "device-b").await;

    let mut ws1 = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws1, doc_a).await;
    open_doc(&mut ws1, doc_b).await;
    for i in 0..3 {
        push_ok(&mut ws1, doc_b, vec![span(1, i, i + 1)], i as u8).await;
    }
    let (_, cut) = expect_rollup_request(&mut ws1, doc_b).await;
    assert_eq!(cut, vec![(1, 3)]);

    drop(ws1);
    wait_for_subscribers(&acc, 0).await;
    wait_for_subscribers_on(&acc, doc_b, 0).await;

    let mut ws2 = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut ws2, doc_b).await;
    // The reply to the pull comes first, the request after it.
    let (rows, _) = pull(&mut ws2, doc_b, vec![]).await;
    assert_eq!(rows.len(), 3);
    let (base, b_cut) = expect_rollup_request(&mut ws2, doc_b).await;
    assert_eq!((base, b_cut), (None, cut));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn insert_rollup_checks_the_link_and_the_servers_vector_under_the_write() {
    // The store's own backstop, below the lease.
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let db = &acc.server.state.db;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;
    push_ok(&mut ws, doc, vec![span(1, 0, 2)], 1).await;
    push_ok(&mut ws, doc, vec![span(2, 0, 2)], 2).await;
    push_ok(&mut ws, doc, vec![span(1, 2, 4)], 3).await;

    let insert = |from: Option<queries::VvMap>, vv: queries::VvMap| {
        queries::insert_rollup(db, doc, from, vv, fake_blob(9))
    };
    let mismatch = |r: queries::InsertRollup| matches!(r, queries::InsertRollup::Mismatch { .. });

    // No head yet: a later rollup has nothing to start from; a head
    // cannot claim ops the server does not hold, or none at all.
    assert!(mismatch(
        insert(Some(vvm(&[(1, 1)])), vvm(&[(1, 2)])).await.unwrap()
    ));
    assert!(mismatch(insert(None, vvm(&[(1, 5)])).await.unwrap()));
    assert!(mismatch(insert(None, vvm(&[])).await.unwrap()));

    // A head cut through the first row (no request ever names such a
    // cut; the store's rule does not lean on that). Only a row whose
    // spans all END under the cut is covered: the first row starts
    // under it and ends past it, and stays.
    let head = vvm(&[(1, 1), (2, 2)]);
    match insert(None, head.clone()).await.unwrap() {
        queries::InsertRollup::Inserted {
            updates_deleted, ..
        } => assert_eq!(updates_deleted, 1),
        other => panic!("head rejected: {other:?}"),
    }
    assert_eq!(update_rows(&acc, doc).await, 2);
    let (rows, _) = pull(&mut ws, doc, vec![(2, 2)]).await;
    assert_eq!(rows.len(), 3, "the head and both rows past it");
    assert_eq!(rows[1], update_row(vec![span(1, 0, 2)], 1));

    // A second head, a rollup from the wrong place, one that goes
    // nowhere, one that goes backwards on a peer: all refused.
    assert!(mismatch(
        insert(None, vvm(&[(1, 4), (2, 2)])).await.unwrap()
    ));
    assert!(mismatch(
        insert(Some(vvm(&[(1, 2)])), vvm(&[(1, 4), (2, 2)]))
            .await
            .unwrap()
    ));
    assert!(mismatch(
        insert(Some(head.clone()), head.clone()).await.unwrap()
    ));
    assert!(mismatch(
        insert(Some(head.clone()), vvm(&[(1, 4), (2, 1)]))
            .await
            .unwrap()
    ));
    assert_eq!(queries::list_rollups(db, doc).await.unwrap().len(), 1);

    match insert(Some(head), vvm(&[(1, 4), (2, 2)])).await.unwrap() {
        queries::InsertRollup::Inserted {
            updates_deleted, ..
        } => assert_eq!(updates_deleted, 2),
        other => panic!("second rollup rejected: {other:?}"),
    }
    assert_eq!(update_rows(&acc, doc).await, 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rows_compacted_after_a_pull_was_planned_come_back_short() {
    // What `pull` in ws.rs leans on to notice a rollup landing between
    // its plan and its fetch: the fetch returns fewer rows than ids,
    // and a fresh plan lists the new rollup with what is left.
    let acc = signup_account().await;
    let doc = acc.primary_doc_id;
    let db = &acc.server.state.db;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc).await;
    push_ok(&mut ws, doc, vec![span(1, 0, 1)], 1).await;
    push_ok(&mut ws, doc, vec![span(1, 1, 2)], 2).await;
    push_ok(&mut ws, doc, vec![span(1, 2, 3)], 3).await;

    let plan = queries::plan_pull(db, doc, vvm(&[])).await.unwrap();
    assert!(plan.rollups.is_empty());
    let ids: Vec<i64> = plan.updates.iter().map(|&(id, _)| id).collect();
    assert_eq!(ids.len(), 3);

    queries::insert_rollup(db, doc, None, vvm(&[(1, 2)]), fake_blob(9))
        .await
        .unwrap();
    let rows = queries::fetch_update_rows(db, doc, ids.clone())
        .await
        .unwrap();
    assert_eq!(rows, vec![update_row(vec![span(1, 2, 3)], 3)]);

    let plan = queries::plan_pull(db, doc, vvm(&[])).await.unwrap();
    assert_eq!(plan.rollups.len(), 1);
    assert_eq!(
        plan.updates.iter().map(|&(id, _)| id).collect::<Vec<_>>(),
        vec![ids[2]]
    );
    assert_eq!(plan.sv, sv_of(&[(1, 3)]));
}

/// Poll until the hub holds at least `target` subscribers for the
/// account's doc. The server subscribes before it replies `DocOpened`,
/// so after `handshake` this is immediate; it still earns its keep for
/// `target == 0` (waiting for a disconnect to deregister).
async fn wait_for_subscribers(acc: &Account, target: usize) {
    wait_for_subscribers_on(acc, acc.primary_doc_id, target).await
}

async fn wait_for_subscribers_on(acc: &Account, doc_id: Uuid, target: usize) {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    loop {
        let count = acc.server.state.sync_sessions.subscriber_count(doc_id);
        if (target == 0 && count == 0) || (target > 0 && count >= target) {
            return;
        }
        if std::time::Instant::now() > deadline {
            panic!("subscriber count never reached {target} (stuck at {count})");
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
}

/// Drain until the server closes the socket. Tolerates a late
/// `DocRejected`/close handshake; panics on any other payload frame.
async fn expect_closed(ws: &mut WsStream) {
    let deadline = std::time::Duration::from_secs(2);
    loop {
        match tokio::time::timeout(deadline, ws.next()).await {
            Ok(None) | Ok(Some(Err(_))) | Ok(Some(Ok(Message::Close(_)))) => return,
            Ok(Some(Ok(Message::Ping(_)))) | Ok(Some(Ok(Message::Pong(_)))) => continue,
            Ok(Some(Ok(other))) => panic!("expected close, got {other:?}"),
            Err(_) => panic!("socket still open after {deadline:?}"),
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn open_doc_for_foreign_doc_is_rejected_and_closes() {
    let acc = signup_account().await;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    hello(&mut ws).await;

    let foreign = Uuid::now_v7();
    send_msgpack(&mut ws, &ClientFrame::OpenDoc { doc_id: foreign }).await;
    match recv_msgpack::<ServerFrame>(&mut ws).await {
        ServerFrame::DocRejected { doc_id, reason } => {
            assert_eq!(doc_id, foreign);
            assert!(reason.contains("member"), "reason: {reason}");
        }
        other => panic!("expected DocRejected, got {other:?}"),
    }
    expect_closed(&mut ws).await;
    assert_eq!(
        acc.server.state.sync_sessions.subscriber_count(foreign),
        0,
        "a refused open must not subscribe"
    );
}

/// Seed a second doc and an active `doc_members` row for `acc` directly
/// — the invite flow does not exist yet, but access is already decided
/// by membership rather than by "is the primary doc".
async fn seed_membership(acc: &Account, role: &str) -> Uuid {
    let doc_id = Uuid::now_v7();
    let account_id = acc.account_id;
    let role = role.to_string();
    acc.server
        .state
        .db
        .call(move |c| {
            let tx = c.transaction()?;
            tx.execute(
                "INSERT INTO docs (id, created_at) VALUES (?, 1)",
                [doc_id.as_bytes().as_slice()],
            )?;
            tx.execute(
                "INSERT INTO doc_members (
                    doc_id, account_id, role, wrapped_dek, wrapped_dek_nonce, added_at
                 ) VALUES (?, ?, ?, ?, ?, 2)",
                rusqlite::params![
                    doc_id.as_bytes().as_slice(),
                    account_id.as_bytes().as_slice(),
                    role,
                    vec![9u8; 48],
                    vec![8u8; 24],
                ],
            )?;
            tx.commit()?;
            Ok(())
        })
        .await
        .unwrap();
    doc_id
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn open_doc_for_seeded_membership_succeeds_and_the_server_stands_per_doc() {
    let acc = signup_account().await;
    let second = seed_membership(&acc, "member").await;

    // Both docs on one connection: the primary takes a peer to 3 first,
    // so where the server stands is visibly per doc when the same peer
    // starts from nothing on the seeded one.
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, acc.primary_doc_id).await;
    push_ok(&mut ws, acc.primary_doc_id, vec![span(1, 0, 3)], 1).await;

    let epoch = open_doc(&mut ws, second).await;
    assert_eq!(epoch, 0);
    assert_eq!(
        push_refused(&mut ws, second, vec![span(1, 3, 4)], 2).await,
        vec![]
    );
    push_ok(&mut ws, second, vec![span(1, 0, 1)], 2).await;
    assert_eq!(update_rows(&acc, second).await, 1);
    assert_eq!(
        queries::doc_sv(&acc.server.state.db, second).await.unwrap(),
        sv_of(&[(1, 1)])
    );
    assert_eq!(
        queries::doc_sv(&acc.server.state.db, acc.primary_doc_id)
            .await
            .unwrap(),
        sv_of(&[(1, 3)])
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn two_docs_open_on_one_connection_interleave_independently() {
    let acc = signup_account().await;
    let doc_a = acc.primary_doc_id;
    let doc_b = create_doc(&acc).await;

    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, doc_a).await;
    open_doc(&mut ws, doc_b).await;
    assert_eq!(acc.server.state.sync_sessions.subscriber_count(doc_a), 1);
    assert_eq!(acc.server.state.sync_sessions.subscriber_count(doc_b), 1);

    // A, B, A: every ack names its doc (`push_ok` checks) and each doc
    // counts the peer's ops on its own.
    push_ok(&mut ws, doc_a, vec![span(1, 0, 1)], 1).await;
    push_ok(&mut ws, doc_b, vec![span(1, 0, 1)], 2).await;
    push_ok(&mut ws, doc_a, vec![span(1, 1, 2)], 3).await;

    // Pull on the second-opened doc is served on the same connection.
    let (rows, sv) = pull(&mut ws, doc_b, vec![]).await;
    assert_eq!(rows, vec![update_row(vec![span(1, 0, 1)], 2)]);
    assert_eq!(sv, sv_of(&[(1, 1)]));
    let (rows, sv) = pull(&mut ws, doc_a, vec![]).await;
    assert_eq!(rows.len(), 2);
    assert_eq!(sv, sv_of(&[(1, 2)]));

    // Closing the connection drops both subscriptions.
    drop(ws);
    wait_for_subscribers(&acc, 0).await;
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    while acc.server.state.sync_sessions.subscriber_count(doc_b) != 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "doc_b subscriber lingered"
        );
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn broadcasts_route_per_doc_on_a_multiplexed_connection() {
    // Connection 1 (device a) has A and B open. Connection 2 (device b)
    // has only A; connection 3 (device c) has only B. A push from 2
    // must reach 1 and not 3; a push from 3 must reach 1 and not 2 —
    // and 1 must see both, tagged with the right doc.
    let acc = signup_account().await;
    let doc_a = acc.primary_doc_id;
    let doc_b = create_doc(&acc).await;
    let device_b = register_second_device(&acc, "device-b").await;
    let device_c = register_second_device(&acc, "device-c").await;

    let mut ws1 = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws1, doc_a).await;
    open_doc(&mut ws1, doc_b).await;
    let mut ws2 = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut ws2, doc_a).await;
    let mut ws3 = connect_ws(&acc.server, &device_c.device_token).await;
    handshake(&mut ws3, doc_b).await;
    assert_eq!(acc.server.state.sync_sessions.subscriber_count(doc_a), 2);
    assert_eq!(acc.server.state.sync_sessions.subscriber_count(doc_b), 2);

    push_ok(&mut ws2, doc_a, vec![span(2, 0, 1)], 0xA1).await;
    match recv_msgpack::<ServerFrame>(&mut ws1).await {
        ServerFrame::UpdatesBroadcast { doc_id, rows } => {
            assert_eq!(doc_id, doc_a);
            assert_eq!(rows[0].blob, fake_blob(0xA1));
        }
        other => panic!("expected UpdatesBroadcast on doc_a, got {other:?}"),
    }
    assert_no_frame(&mut ws3, std::time::Duration::from_millis(200)).await;

    push_ok(&mut ws3, doc_b, vec![span(3, 0, 1)], 0xB1).await;
    match recv_msgpack::<ServerFrame>(&mut ws1).await {
        ServerFrame::UpdatesBroadcast { doc_id, rows } => {
            assert_eq!(doc_id, doc_b);
            assert_eq!(rows[0].blob, fake_blob(0xB1));
        }
        other => panic!("expected UpdatesBroadcast on doc_b, got {other:?}"),
    }
    assert_no_frame(&mut ws2, std::time::Duration::from_millis(200)).await;

    // The multiplexed connection's own push on B is excluded from
    // itself and reaches only the B subscriber.
    push_ok(&mut ws1, doc_b, vec![span(1, 0, 1)], 0xB2).await;
    match recv_msgpack::<ServerFrame>(&mut ws3).await {
        ServerFrame::UpdatesBroadcast { doc_id, rows } => {
            assert_eq!(doc_id, doc_b);
            assert_eq!(rows, vec![update_row(vec![span(1, 0, 1)], 0xB2)]);
        }
        other => panic!("expected UpdatesBroadcast on doc_b, got {other:?}"),
    }
    assert_no_frame(&mut ws2, std::time::Duration::from_millis(200)).await;
    assert_no_frame(&mut ws1, std::time::Duration::from_millis(200)).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn removed_membership_cannot_open_doc() {
    let acc = signup_account().await;
    let second = seed_membership(&acc, "member").await;
    let account_id = acc.account_id;
    acc.server
        .state
        .db
        .call(move |c| {
            c.execute(
                "UPDATE doc_members SET removed_at = 3 WHERE doc_id = ? AND account_id = ?",
                rusqlite::params![
                    second.as_bytes().as_slice(),
                    account_id.as_bytes().as_slice()
                ],
            )
        })
        .await
        .unwrap();
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    hello(&mut ws).await;
    send_msgpack(&mut ws, &ClientFrame::OpenDoc { doc_id: second }).await;
    match recv_msgpack::<ServerFrame>(&mut ws).await {
        ServerFrame::DocRejected { doc_id, .. } => assert_eq!(doc_id, second),
        other => panic!("expected DocRejected, got {other:?}"),
    }
    expect_closed(&mut ws).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn payload_frame_before_open_doc_closes_session() {
    let acc = signup_account().await;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    hello(&mut ws).await;

    // Right doc, but never opened on this connection.
    send_msgpack(
        &mut ws,
        &ClientFrame::PushUpdates {
            doc_id: acc.primary_doc_id,
            spans: vec![span(1, 0, 1)],
            blob: fake_blob(1),
        },
    )
    .await;
    expect_closed(&mut ws).await;
    assert_eq!(
        update_rows(&acc, acc.primary_doc_id).await,
        0,
        "nothing may be inserted before OpenDoc"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn payload_frame_for_another_doc_closes_session() {
    let acc = signup_account().await;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, acc.primary_doc_id).await;
    wait_for_subscribers(&acc, 1).await;

    send_msgpack(
        &mut ws,
        &ClientFrame::Pull {
            doc_id: Uuid::now_v7(),
            vv: vec![],
        },
    )
    .await;
    expect_closed(&mut ws).await;
    wait_for_subscribers(&acc, 0).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reopening_the_same_doc_is_idempotent() {
    let acc = signup_account().await;
    let mut ws = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws, acc.primary_doc_id).await;
    send_msgpack(
        &mut ws,
        &ClientFrame::OpenDoc {
            doc_id: acc.primary_doc_id,
        },
    )
    .await;
    match recv_msgpack::<ServerFrame>(&mut ws).await {
        ServerFrame::DocOpened { doc_id, .. } => assert_eq!(doc_id, acc.primary_doc_id),
        other => panic!("expected DocOpened, got {other:?}"),
    }
    assert_eq!(
        acc.server
            .state
            .sync_sessions
            .subscriber_count(acc.primary_doc_id),
        1,
        "re-open must not double-subscribe"
    );
}

/// A second account on `acc`'s server, for cross-account tests.
async fn signup_second(acc: &Account) -> (Uuid, String) {
    let kdf_params = weak_params();
    let master_salt: [u8; 16] = random_bytes();
    let master =
        derive_password_master(b"another password entirely", &master_salt, kdf_params).unwrap();
    let kek = master.kek().unwrap();
    let dek = Dek::generate();
    let wrapped = kek.wrap(&dek).unwrap();
    let resp: SignupResponse = post_json(
        &format!("{}/api/account/signup", acc.server.base),
        &SignupRequest {
            email: format!("second-{}@example.com", Uuid::now_v7()),
            master_salt: master_salt.to_vec(),
            kdf_params,
            auth_secret: master.auth_secret().unwrap().as_bytes().to_vec(),
            wrapped_dek: wrapped.ciphertext,
            wrapped_dek_nonce: wrapped.nonce.to_vec(),
            recovery: enrol_recovery(&dek, kdf_params),
            device_name: "second-device".into(),
            device_kind: "linux".into(),
            primary_doc_id: None,
        },
    )
    .await;
    (
        Uuid::parse_str(&resp.account_id).unwrap(),
        resp.device_token,
    )
}

/// Seed an active `member` row for `account_id` on `doc_id` directly
/// (the shape an accepted invite leaves behind).
async fn seed_member_row(acc: &Account, doc_id: Uuid, account_id: Uuid) {
    acc.server
        .state
        .db
        .call(move |c| {
            c.execute(
                "INSERT INTO doc_members (
                    doc_id, account_id, role, wrapped_dek, wrapped_dek_nonce, added_at
                 ) VALUES (?, ?, 'member', ?, ?, 2)",
                rusqlite::params![
                    doc_id.as_bytes().as_slice(),
                    account_id.as_bytes().as_slice(),
                    vec![9u8; 48],
                    vec![8u8; 24],
                ],
            )?;
            Ok(())
        })
        .await
        .unwrap();
}

/// Live revocation (`spec/sharing-plan.md` §Member removal): the owner
/// removes a member over HTTP while that member has the doc open. The
/// member's connection gets `DocClosed` for that doc and nothing else;
/// the rest of the connection (its Home doc) keeps working; the
/// owner's own open is untouched and its next push is not broadcast
/// to the removed member; and a later frame from the removed member
/// naming the doc ends its session like any frame for an unopened doc.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn removing_a_member_closes_the_doc_on_its_live_connection() {
    let owner = signup_account().await;
    let shared = create_doc(&owner).await;
    let (member_id, member_token) = signup_second(&owner).await;
    seed_member_row(&owner, shared, member_id).await;

    let mut ws_owner = connect_ws(&owner.server, &owner.device_token).await;
    handshake(&mut ws_owner, shared).await;
    let mut ws_member = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_member).await;
    open_doc(&mut ws_member, shared).await;
    // The member's open puts a second account on the doc: both sides
    // hear the new present set (read here so nothing is left queued
    // ahead of the frames asserted below).
    expect_presence(&mut ws_member, shared).await;
    expect_presence(&mut ws_owner, shared).await;
    // The member's Home is a different doc; it must survive the close.
    let member_home = {
        let state = owner.server.state.clone();
        let rows = monoplan_server::auth::queries::list_memberships(&state.db, member_id)
            .await
            .unwrap();
        rows.into_iter()
            .map(|m| m.doc_id)
            .find(|d| *d != shared)
            .expect("member has a Home doc")
    };
    open_doc(&mut ws_member, member_home).await;
    wait_for_subscribers_on(&owner, shared, 2).await;

    let status = http()
        .delete(format!(
            "{}/api/docs/{shared}/members/{member_id}",
            owner.server.base
        ))
        .bearer_auth(&owner.device_token)
        .send()
        .await
        .unwrap()
        .status();
    assert!(status.is_success(), "remove member: {status}");

    match recv_msgpack::<ServerFrame>(&mut ws_member).await {
        ServerFrame::DocClosed { doc_id, reason } => {
            assert_eq!(doc_id, shared);
            assert!(reason.contains("removed"), "reason: {reason}");
        }
        other => panic!("expected DocClosed, got {other:?}"),
    }
    assert_eq!(
        owner.server.state.sync_sessions.subscriber_count(shared),
        1,
        "only the owner's session stays subscribed"
    );
    // The removed account leaves the present set; the owner is told.
    let left = expect_presence(&mut ws_owner, shared).await;
    assert_eq!(account_ids(&left), vec![owner.account_id]);

    // The owner's push is acked and reaches nobody else.
    push_ok(&mut ws_owner, shared, vec![span(1, 0, 1)], 1).await;
    assert_no_frame(&mut ws_member, std::time::Duration::from_millis(200)).await;

    // The member's other doc still syncs on the same connection.
    push_ok(&mut ws_member, member_home, vec![span(2, 0, 1)], 2).await;

    // Naming the closed doc again ends the session, as for any doc
    // the connection never opened.
    send_msgpack(
        &mut ws_member,
        &ClientFrame::Pull {
            doc_id: shared,
            vv: vec![],
        },
    )
    .await;
    expect_closed(&mut ws_member).await;

    // And a reconnect is refused outright.
    let mut ws_again = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_again).await;
    send_msgpack(&mut ws_again, &ClientFrame::OpenDoc { doc_id: shared }).await;
    match recv_msgpack::<ServerFrame>(&mut ws_again).await {
        ServerFrame::DocRejected { doc_id, .. } => assert_eq!(doc_id, shared),
        other => panic!("expected DocRejected, got {other:?}"),
    }
    expect_closed(&mut ws_again).await;
}

/// `MembershipsChanged` (`spec/sync-protocol.md`): creating a doc over
/// HTTP nudges every live connection of that account, with or without
/// a doc open, and nobody else's. Joining through an invite goes
/// through the same call (`server/tests/auth.rs` covers the accept).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn creating_a_doc_nudges_the_accounts_live_connections() {
    let owner = signup_account().await;
    let (_other_id, other_token) = signup_second(&owner).await;

    // One connection with Home open, one with nothing open yet.
    let mut ws_open = connect_ws(&owner.server, &owner.device_token).await;
    handshake(&mut ws_open, owner.primary_doc_id).await;
    let mut ws_bare = connect_ws(&owner.server, &owner.device_token).await;
    hello(&mut ws_bare).await;
    let mut ws_other = connect_ws(&owner.server, &other_token).await;
    hello(&mut ws_other).await;

    create_doc(&owner).await;

    for ws in [&mut ws_open, &mut ws_bare] {
        match recv_msgpack::<ServerFrame>(ws).await {
            ServerFrame::MembershipsChanged => {}
            other => panic!("expected MembershipsChanged, got {other:?}"),
        }
    }
    assert_no_frame(&mut ws_other, std::time::Duration::from_millis(200)).await;
    // One nudge per change, not a stream of them.
    assert_no_frame(&mut ws_open, std::time::Duration::from_millis(100)).await;
}

/// Leave (`spec/sharing-plan.md` §Member removal): a member removes
/// themself over HTTP while they have the doc open. Their own
/// connection, the one whose device asked, gets `DocClosed` (reason
/// "left") like every other session of theirs; the owner stays
/// subscribed and sees them leave the present set; a reconnect is
/// refused.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn leaving_a_doc_closes_it_on_the_leavers_live_connection() {
    let owner = signup_account().await;
    let shared = create_doc(&owner).await;
    let (member_id, member_token) = signup_second(&owner).await;
    seed_member_row(&owner, shared, member_id).await;

    let mut ws_owner = connect_ws(&owner.server, &owner.device_token).await;
    handshake(&mut ws_owner, shared).await;
    let mut ws_member = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_member).await;
    open_doc(&mut ws_member, shared).await;
    expect_presence(&mut ws_member, shared).await;
    expect_presence(&mut ws_owner, shared).await;
    wait_for_subscribers_on(&owner, shared, 2).await;

    let status = http()
        .delete(format!(
            "{}/api/docs/{shared}/members/{member_id}",
            owner.server.base
        ))
        .bearer_auth(&member_token)
        .send()
        .await
        .unwrap()
        .status();
    assert!(status.is_success(), "leave: {status}");

    match recv_msgpack::<ServerFrame>(&mut ws_member).await {
        ServerFrame::DocClosed { doc_id, reason } => {
            assert_eq!(doc_id, shared);
            assert_eq!(reason, "left");
        }
        other => panic!("expected DocClosed, got {other:?}"),
    }
    assert_eq!(
        owner.server.state.sync_sessions.subscriber_count(shared),
        1,
        "only the owner's session stays subscribed"
    );
    let present = expect_presence(&mut ws_owner, shared).await;
    assert_eq!(account_ids(&present), vec![owner.account_id]);

    let mut ws_again = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_again).await;
    send_msgpack(&mut ws_again, &ClientFrame::OpenDoc { doc_id: shared }).await;
    match recv_msgpack::<ServerFrame>(&mut ws_again).await {
        ServerFrame::DocRejected { doc_id, .. } => assert_eq!(doc_id, shared),
        other => panic!("expected DocRejected, got {other:?}"),
    }
    expect_closed(&mut ws_again).await;
}

/// Unilateral delete (`spec/sharing-plan.md` §Deletion): the owner
/// deletes a shared doc over HTTP while a member has it open. The
/// member's connection gets `DocClosed` for that doc and keeps serving
/// its Home; the owner's own connection, the one that asked, hears
/// nothing (it tears the doc down itself on the HTTP reply); nobody is
/// left subscribed; and the member's reconnect is refused.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn deleting_a_doc_closes_it_on_other_members_live_connections() {
    let owner = signup_account().await;
    let shared = create_doc(&owner).await;
    let (member_id, member_token) = signup_second(&owner).await;
    seed_member_row(&owner, shared, member_id).await;

    let mut ws_owner = connect_ws(&owner.server, &owner.device_token).await;
    handshake(&mut ws_owner, shared).await;
    let mut ws_member = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_member).await;
    open_doc(&mut ws_member, shared).await;
    expect_presence(&mut ws_member, shared).await;
    expect_presence(&mut ws_owner, shared).await;
    let member_home = {
        let state = owner.server.state.clone();
        let rows = monoplan_server::auth::queries::list_memberships(&state.db, member_id)
            .await
            .unwrap();
        rows.into_iter()
            .map(|m| m.doc_id)
            .find(|d| *d != shared)
            .expect("member has a Home doc")
    };
    open_doc(&mut ws_member, member_home).await;
    wait_for_subscribers_on(&owner, shared, 2).await;

    let status = http()
        .delete(format!("{}/api/docs/{shared}", owner.server.base))
        .bearer_auth(&owner.device_token)
        .send()
        .await
        .unwrap()
        .status();
    assert!(status.is_success(), "delete doc: {status}");

    match recv_msgpack::<ServerFrame>(&mut ws_member).await {
        ServerFrame::DocClosed { doc_id, reason } => {
            assert_eq!(doc_id, shared);
            assert!(reason.contains("deleted"), "reason: {reason}");
        }
        other => panic!("expected DocClosed, got {other:?}"),
    }
    assert_no_frame(&mut ws_owner, std::time::Duration::from_millis(200)).await;
    assert_eq!(
        owner.server.state.sync_sessions.subscriber_count(shared),
        0,
        "nobody stays subscribed to a deleted doc"
    );

    // The member's Home still syncs on the same connection.
    push_ok(&mut ws_member, member_home, vec![span(2, 0, 1)], 2).await;

    // A reconnect naming the deleted doc is refused outright.
    let mut ws_again = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_again).await;
    send_msgpack(&mut ws_again, &ClientFrame::OpenDoc { doc_id: shared }).await;
    match recv_msgpack::<ServerFrame>(&mut ws_again).await {
        ServerFrame::DocRejected { doc_id, .. } => assert_eq!(doc_id, shared),
        other => panic!("expected DocRejected, got {other:?}"),
    }
    expect_closed(&mut ws_again).await;
}

/// Presence (`sync-protocol.md` §Presence): the set of accounts with a
/// doc open is announced to a doc's subscribers when it changes, and
/// to a newcomer who finds others already there. One account on
/// several connections counts once; a connection alone on a doc hears
/// nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn presence_lists_the_accounts_with_the_doc_open() {
    let owner = signup_account().await;
    let shared = create_doc(&owner).await;
    let (member_id, member_token) = signup_second(&owner).await;
    seed_member_row(&owner, shared, member_id).await;
    let owner_laptop = register_second_device(&owner, "laptop").await;
    let quiet = std::time::Duration::from_millis(150);

    // Alone on the doc: nothing is said.
    let mut ws_owner = connect_ws(&owner.server, &owner.device_token).await;
    handshake(&mut ws_owner, shared).await;
    assert_no_frame(&mut ws_owner, quiet).await;

    // A second device of the same account: still one account, still
    // nothing, on either connection.
    let mut ws_owner2 = connect_ws(&owner.server, &owner_laptop.device_token).await;
    handshake(&mut ws_owner2, shared).await;
    wait_for_subscribers_on(&owner, shared, 2).await;
    assert_no_frame(&mut ws_owner, quiet).await;
    assert_no_frame(&mut ws_owner2, quiet).await;
    assert_eq!(
        account_ids(&owner.server.state.sync_sessions.present_accounts(shared)),
        vec![owner.account_id]
    );

    // A second account opens: every connection on the doc, the new one
    // included, hears the two-account set with emails.
    let mut ws_member = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_member).await;
    open_doc(&mut ws_member, shared).await;
    let mut expected = vec![owner.account_id, member_id];
    expected.sort();
    for ws in [&mut ws_owner, &mut ws_owner2, &mut ws_member] {
        let who = expect_presence(ws, shared).await;
        assert_eq!(account_ids(&who), expected);
        for a in &who {
            let prefix = if a.account_id == member_id {
                "second-"
            } else {
                "user-"
            };
            assert!(
                a.email.starts_with(prefix) && a.email.ends_with("@example.com"),
                "email on the frame: {}",
                a.email
            );
        }
    }

    // A second tab of the member: the set is unchanged, so only that
    // tab is told (it needs the list; the others already have it).
    let mut ws_member2 = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_member2).await;
    open_doc(&mut ws_member2, shared).await;
    assert_eq!(
        account_ids(&expect_presence(&mut ws_member2, shared).await),
        expected
    );
    assert_no_frame(&mut ws_owner, quiet).await;
    assert_no_frame(&mut ws_member, quiet).await;

    // That tab goes away: the member is still present on its first
    // connection, so nobody hears anything.
    drop(ws_member2);
    wait_for_subscribers_on(&owner, shared, 3).await;
    assert_no_frame(&mut ws_owner, quiet).await;

    // The member's last connection goes away: the owner's connections
    // hear the one-account set, and the registry agrees.
    drop(ws_member);
    wait_for_subscribers_on(&owner, shared, 2).await;
    for ws in [&mut ws_owner, &mut ws_owner2] {
        let who = expect_presence(ws, shared).await;
        assert_eq!(account_ids(&who), vec![owner.account_id]);
    }
    assert_eq!(
        account_ids(&owner.server.state.sync_sessions.present_accounts(shared)),
        vec![owner.account_id]
    );
}

/// Account deletion (`spec/auth.md` §Account deletion) on live
/// connections: the owner of a shared doc deletes their account from one
/// device while a member has the shared doc open and the owner's other
/// device has Home open. The member gets `DocClosed` for the shared doc
/// (it was purged with the account), the other device gets `DocClosed`
/// for Home, the device that asked hears nothing, and nobody stays
/// subscribed to either doc.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn deleting_an_account_closes_its_docs_on_live_connections() {
    let owner = signup_account().await;
    let shared = create_doc(&owner).await;
    let (member_id, member_token) = signup_second(&owner).await;
    seed_member_row(&owner, shared, member_id).await;
    let extra = register_second_device(&owner, "laptop").await;

    let mut ws_owner = connect_ws(&owner.server, &owner.device_token).await;
    handshake(&mut ws_owner, shared).await;
    let mut ws_member = connect_ws(&owner.server, &member_token).await;
    hello(&mut ws_member).await;
    open_doc(&mut ws_member, shared).await;
    expect_presence(&mut ws_member, shared).await;
    expect_presence(&mut ws_owner, shared).await;
    let mut ws_extra = connect_ws(&owner.server, &extra.device_token).await;
    hello(&mut ws_extra).await;
    open_doc(&mut ws_extra, owner.primary_doc_id).await;
    wait_for_subscribers_on(&owner, shared, 2).await;
    wait_for_subscribers_on(&owner, owner.primary_doc_id, 1).await;

    let master = derive_password_master(PASSWORD, &owner.master_salt, owner.kdf_params).unwrap();
    let body = serde_json::to_vec(&DeleteAccountRequest {
        current_auth_secret: master.auth_secret().unwrap().as_bytes().to_vec(),
    })
    .unwrap();
    let status = http()
        .delete(format!("{}/api/account", owner.server.base))
        .bearer_auth(&owner.device_token)
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(body)
        .send()
        .await
        .unwrap()
        .status();
    assert!(status.is_success(), "delete account: {status}");

    match recv_msgpack::<ServerFrame>(&mut ws_member).await {
        ServerFrame::DocClosed { doc_id, reason } => {
            assert_eq!(doc_id, shared);
            assert!(reason.contains("account deleted"), "reason: {reason}");
        }
        other => panic!("expected DocClosed on the member, got {other:?}"),
    }
    // The account's own devices are revoked with it: their sockets end
    // with the revocation close, not a `DocClosed`.
    expect_revoked_close(&mut ws_extra).await;
    expect_revoked_close(&mut ws_owner).await;
    assert_eq!(owner.server.state.sync_sessions.subscriber_count(shared), 0);
    assert_eq!(
        owner
            .server
            .state
            .sync_sessions
            .subscriber_count(owner.primary_doc_id),
        0
    );
    // The deleted account's tokens are dead for any new connection.
    let resp = http()
        .get(format!("{}/api/devices", owner.server.base))
        .bearer_auth(&extra.device_token)
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), reqwest::StatusCode::UNAUTHORIZED);
}

/// The close a revoked connection receives: code 4401, then the end of
/// the stream.
async fn expect_revoked_close(ws: &mut WsStream) {
    let deadline = std::time::Duration::from_secs(2);
    loop {
        match tokio::time::timeout(deadline, ws.next()).await {
            Ok(Some(Ok(Message::Close(Some(frame))))) => {
                assert_eq!(u16::from(frame.code), 4401, "close code");
                return;
            }
            Ok(Some(Ok(Message::Ping(_)))) | Ok(Some(Ok(Message::Pong(_)))) => continue,
            Ok(other) => panic!("expected a 4401 close, got {other:?}"),
            Err(_) => panic!("socket still open after {deadline:?}"),
        }
    }
}

/// `POST /api/account/logout` (`spec/sync-protocol.md` §Revocation):
/// the token is only checked at upgrade, so signing out ends every live
/// socket that authenticated with it: both tabs of the device, one of
/// which never opened a doc. Another device of the account is left
/// alone, and the dead token cannot reconnect.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn logout_closes_every_live_socket_of_the_device() {
    let acc = signup_account().await;
    let device_b = register_second_device(&acc, "device-b").await;
    let doc = acc.primary_doc_id;
    let sessions = &acc.server.state.sync_sessions;

    let mut tab_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut tab_a, doc).await;
    let mut tab_b = connect_ws(&acc.server, &acc.device_token).await;
    hello(&mut tab_b).await;
    let mut other = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut other, doc).await;
    assert_eq!(sessions.connection_count(acc.device_id), 2);

    let resp = http()
        .post(format!("{}/api/account/logout", acc.server.base))
        .bearer_auth(&acc.device_token)
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "logout: {}", resp.status());

    expect_revoked_close(&mut tab_a).await;
    expect_revoked_close(&mut tab_b).await;
    assert_no_frame(&mut other, std::time::Duration::from_millis(200)).await;
    assert_eq!(sessions.connection_count(device_b.device_id), 1);

    // The registry forgets the closed connections, and the token is
    // refused at the next upgrade.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    while sessions.connection_count(acc.device_id) != 0 {
        assert!(std::time::Instant::now() < deadline, "connections linger");
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    let url = format!("{}/api/sync", acc.server.ws_base);
    let mut req = url.into_client_request().unwrap();
    req.headers_mut().insert(
        AUTHORIZATION,
        format!("Bearer {}", acc.device_token).parse().unwrap(),
    );
    let err = tokio_tungstenite::connect_async(req).await.unwrap_err();
    assert!(err.to_string().contains("401"), "{err}");
}

/// `DELETE /api/devices/:id`: revoking another device ends its live
/// socket at once; the device that asked keeps its own.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn revoking_a_device_closes_its_live_socket() {
    let acc = signup_account().await;
    let device_b = register_second_device(&acc, "device-b").await;
    let doc = acc.primary_doc_id;

    let mut ws_a = connect_ws(&acc.server, &acc.device_token).await;
    handshake(&mut ws_a, doc).await;
    let mut ws_b = connect_ws(&acc.server, &device_b.device_token).await;
    handshake(&mut ws_b, doc).await;

    let resp = http()
        .delete(format!(
            "{}/api/devices/{}",
            acc.server.base, device_b.device_id
        ))
        .bearer_auth(&acc.device_token)
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "revoke: {}", resp.status());

    expect_revoked_close(&mut ws_b).await;
    assert_no_frame(&mut ws_a, std::time::Duration::from_millis(200)).await;
    // A still syncs.
    push_ok(&mut ws_a, doc, vec![span(1, 0, 1)], 1).await;
}
