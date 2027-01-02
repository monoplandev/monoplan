use monoplan_protocol::{DeleteAccountRequest, PreloginRequest, PreloginResponse};
use reqwest::StatusCode;

use crate::config::Profile;
use crate::host::HostControl;
use crate::keystore::derive_master;
use crate::net::{Client, NetError};

/// The server half and the wipe, once the user has confirmed: re-derive
/// the auth secret from `password`, `DELETE /api/account`, then the
/// local half of `logout`. A wrong password changes nothing. Shared
/// with the apps' Settings (`monoplan-ffi::delete_account`), which stop
/// their own engine first.
pub async fn delete_account(
    profile: &Profile,
    password: &str,
    control: &impl HostControl,
) -> anyhow::Result<()> {
    let secrets = profile.read_secrets()?;
    let device_token = secrets.device_token()?.to_string();
    let config = profile.read_config()?;
    let storage = crate::storage::open_storage(profile)?;
    let email = storage.read_account()?.identity()?.email.clone();
    drop(storage);

    let client = Client::new(config.server_url.clone());
    let pre: PreloginResponse = client
        .post("/api/account/prelogin", &PreloginRequest { email })
        .await?;
    let master = {
        let password = password.to_string();
        let salt = pre.master_salt.clone();
        let params = pre.kdf_params;
        tokio::task::spawn_blocking(move || derive_master(&password, &salt, params)).await??
    };
    let auth = master.auth_secret()?;

    match client
        .delete_authed_with_body(
            "/api/account",
            &device_token,
            &DeleteAccountRequest {
                current_auth_secret: auth.as_bytes().to_vec(),
            },
        )
        .await
    {
        Ok(()) => {}
        Err(NetError::Api { status, .. }) if status == StatusCode::UNAUTHORIZED => {
            anyhow::bail!("wrong password; nothing was deleted");
        }
        Err(e) => return Err(e.into()),
    }

    // The server has already forgotten this device, so this is the
    // local half of `logout`: stop the host, drop the agent, wipe.
    super::logout::logout_local(profile, control).await
}
