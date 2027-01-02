//! The account flows with no prompt in them (`spec/auth.md`): what the
//! CLI's `auth` commands run once they have asked, and what the apps'
//! sheets run through `monoplan-ffi`. Each rewrites the profile, so
//! each takes a [`HostControl`](crate::host::HostControl) to claim it.

pub mod delete_account;
pub mod login;
pub mod logout;
pub mod signup;

/// The `kind` this client registers under (`DeviceRegistration::kind`):
/// the CLI is the desktop app's front door, so it reports the host
/// platform rather than "cli".
pub fn device_kind() -> String {
    std::env::consts::OS.to_string()
}
