//! The rows of sharing a workspace (`spec/sharing-plan.md`): plain
//! data. The calls that return them go over the network, so they are
//! not in this crate: `monoplan_engine::sharing`.

use serde::Serialize;

/// One active member of a workspace (`GET /api/docs/:id/members`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct WorkspaceMember {
    pub account_id: String,
    pub email: String,
    pub owner: bool,
    /// Unix millis.
    pub added_at: i64,
}

/// An issued invite link nobody has used yet and that has not expired
/// (`GET /api/docs/:id/invites`, owner only). The server holds no
/// secret, so it cannot be shown as a link again, only revoked.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct PendingInvite {
    pub invite_id: String,
    /// Unix millis.
    pub created_at: i64,
    /// Unix millis.
    pub expires_at: i64,
}

/// A link just issued: the only copy of it there will ever be.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct IssuedInvite {
    /// `<server>/#invite_<secret>`.
    pub link: String,
    pub invite_id: String,
    /// Unix millis.
    pub expires_at: i64,
}
