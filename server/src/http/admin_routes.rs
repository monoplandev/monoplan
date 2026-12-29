//! Operator-only JSON endpoints.

use anyhow::Context;
use axum::Json;
use axum::extract::{Path, State};
use axum::http::header::{AUTHORIZATION, WWW_AUTHENTICATE};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use serde::{Deserialize, Serialize};

use crate::auth::email::normalize_email;
use crate::files::queries::{allowance_by_email, set_limit_by_email};
use crate::state::AppState;

#[derive(Debug, Serialize)]
pub struct AdminStats {
    accounts: u64,
    devices: u64,
}

#[derive(Debug, Serialize)]
struct AdminErrorBody {
    error: &'static str,
}

pub(super) enum AdminError {
    NotFound,
    BadRequest,
    Unauthorized,
    Internal(anyhow::Error),
}

impl IntoResponse for AdminError {
    fn into_response(self) -> Response {
        match self {
            Self::Unauthorized => {
                let mut response = (
                    StatusCode::UNAUTHORIZED,
                    Json(AdminErrorBody {
                        error: "unauthorized",
                    }),
                )
                    .into_response();
                response.headers_mut().insert(
                    WWW_AUTHENTICATE,
                    HeaderValue::from_static("Bearer realm=\"monoplan-admin\""),
                );
                response
            }
            Self::NotFound => (
                StatusCode::NOT_FOUND,
                Json(AdminErrorBody { error: "not_found" }),
            )
                .into_response(),
            Self::BadRequest => (
                StatusCode::BAD_REQUEST,
                Json(AdminErrorBody {
                    error: "bad_request",
                }),
            )
                .into_response(),
            Self::Internal(error) => {
                tracing::error!(error = %error, "admin query failed");
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    Json(AdminErrorBody { error: "internal" }),
                )
                    .into_response()
            }
        }
    }
}

pub async fn stats(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<AdminStats>, AdminError> {
    authorize(&state, &headers).await?;

    let (accounts, devices) = state
        .db
        .call(|connection| {
            connection.query_row(
                "SELECT (SELECT COUNT(*) FROM accounts), (SELECT COUNT(*) FROM devices)",
                [],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
            )
        })
        .await
        .context("admin stats counts")
        .map_err(AdminError::Internal)?;

    Ok(Json(AdminStats {
        accounts: accounts as u64,
        devices: devices as u64,
    }))
}

#[derive(Debug, Serialize)]
pub struct AdminStorage {
    used_bytes: u64,
    limit_bytes: u64,
}

/// `limit_bytes` is required, so an empty body never resets a limit:
/// null is the way back to the server's default.
#[derive(Debug, Deserialize)]
pub struct SetStorage {
    #[serde(deserialize_with = "Option::deserialize")]
    limit_bytes: Option<u64>,
}

pub async fn storage(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(email): Path<String>,
) -> Result<Json<AdminStorage>, AdminError> {
    authorize(&state, &headers).await?;
    account_storage(&state, normalize_email(&email).ok_or(AdminError::NotFound)?).await
}

/// Set one account's attachment limit. Lowering it deletes nothing; the
/// account just cannot add files until it is back under.
pub async fn set_storage(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(email): Path<String>,
    Json(req): Json<SetStorage>,
) -> Result<Json<AdminStorage>, AdminError> {
    authorize(&state, &headers).await?;
    let email = normalize_email(&email).ok_or(AdminError::NotFound)?;
    let limit = req
        .limit_bytes
        .map(i64::try_from)
        .transpose()
        .map_err(|_| AdminError::BadRequest)?;
    if !set_limit_by_email(&state.db, email.clone(), limit)
        .await
        .map_err(AdminError::Internal)?
    {
        return Err(AdminError::NotFound);
    }
    account_storage(&state, email).await
}

async fn account_storage(
    state: &AppState,
    email: String,
) -> Result<Json<AdminStorage>, AdminError> {
    let allowance = allowance_by_email(&state.db, email, state.max_account_file_bytes)
        .await
        .map_err(AdminError::Internal)?
        .ok_or(AdminError::NotFound)?;
    Ok(Json(AdminStorage {
        used_bytes: allowance.used_bytes,
        limit_bytes: allowance.limit_bytes,
    }))
}

async fn authorize(state: &AppState, headers: &HeaderMap) -> Result<(), AdminError> {
    let password = bearer_password(headers).ok_or(AdminError::Unauthorized)?;
    if !state.verify_admin_password(password).await {
        return Err(AdminError::Unauthorized);
    }
    Ok(())
}

fn bearer_password(headers: &HeaderMap) -> Option<&[u8]> {
    headers
        .get(AUTHORIZATION)?
        .as_bytes()
        .strip_prefix(b"Bearer ")
        .filter(|password| !password.is_empty())
}
