pub mod json;
pub mod request_id;

mod admin_routes;
mod auth_routes;
mod device_routes;
mod doc_routes;
mod file_routes;
mod invite_routes;
#[cfg(feature = "bundled-web")]
mod web;

use axum::Router;
use axum::http::{Method, header};
use axum::middleware;
use axum::routing::{any, delete, get, patch, post, put};
use tower_http::cors::{Any, CorsLayer};

use crate::state::AppState;
use crate::sync::ws_handler;

pub fn router(state: AppState) -> Router {
    // Permissive CORS for local development: the web client runs on
    // localhost:5173 and talks to localhost:8000. Tighten when we add
    // a hosted deployment.
    let cors = CorsLayer::new()
        .allow_origin(Any)
        .allow_methods([
            Method::GET,
            Method::POST,
            Method::PATCH,
            Method::PUT,
            Method::DELETE,
            Method::OPTIONS,
        ])
        .allow_headers([
            header::AUTHORIZATION,
            header::CONTENT_TYPE,
            request_id::REQUEST_ID_HEADER,
        ])
        .expose_headers([request_id::REQUEST_ID_HEADER]);

    let mut app = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/api/account/signup", post(auth_routes::signup))
        .route("/api/account/prelogin", post(auth_routes::prelogin))
        .route("/api/account/login", post(auth_routes::login))
        .route("/api/account/recover", post(auth_routes::recover))
        .route("/api/account/logout", post(auth_routes::logout))
        .route("/api/account", delete(auth_routes::delete))
        .route("/api/account/storage", get(file_routes::storage))
        .route(
            "/api/account/password/change",
            post(auth_routes::password_change),
        )
        .route(
            "/api/account/password/reset",
            post(auth_routes::password_reset),
        )
        .route(
            "/api/devices",
            get(device_routes::list).post(device_routes::register),
        )
        .route(
            "/api/devices/{device_id}",
            patch(device_routes::rename).delete(device_routes::revoke),
        )
        .route("/api/docs", get(doc_routes::list).post(doc_routes::create))
        .route("/api/docs/{doc_id}", delete(doc_routes::delete))
        .route(
            "/api/docs/{doc_id}/invites",
            get(invite_routes::list).post(invite_routes::create),
        )
        .route(
            "/api/docs/{doc_id}/invites/{invite_id}",
            delete(invite_routes::revoke),
        )
        .route("/api/docs/{doc_id}/members", get(invite_routes::members))
        .route(
            "/api/docs/{doc_id}/members/{account_id}",
            delete(invite_routes::remove_member_route),
        )
        .route("/api/docs/{doc_id}/files", get(file_routes::list))
        .route(
            "/api/docs/{doc_id}/files/{file_id}",
            put(file_routes::upload)
                .get(file_routes::download)
                .delete(file_routes::delete),
        )
        .route(
            "/api/docs/{doc_id}/files/{file_id}/tombstone",
            post(file_routes::tombstone),
        )
        .route(
            "/api/docs/{doc_id}/files/{file_id}/restore",
            post(file_routes::restore),
        )
        .route(
            "/api/docs/{doc_id}/files/{file_id}/copy",
            post(file_routes::copy),
        )
        .route("/api/invites/{invite_id}", get(invite_routes::fetch))
        .route(
            "/api/invites/{invite_id}/accept",
            post(invite_routes::accept),
        )
        .route("/api/sync", any(ws_handler));

    if state.admin_enabled() {
        app = app.route("/admin/stats", get(admin_routes::stats)).route(
            "/admin/accounts/{email}/storage",
            get(admin_routes::storage).put(admin_routes::set_storage),
        );
    }

    // Serve the embedded web client when built with `--features bundled-web`.
    #[cfg(feature = "bundled-web")]
    let app = app.merge(web::routes());

    app.layer(middleware::from_fn(request_id::middleware))
        .layer(cors)
        .with_state(state)
}
