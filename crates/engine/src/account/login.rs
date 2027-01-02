use monoplan_core::Doc;
use monoplan_protocol::{
    DeviceRegistration, LoginRequest, LoginResponse, PreloginRequest, PreloginResponse,
};

use crate::config::{Config, Profile, Secrets};
use crate::host::{HostControl, claim};
use crate::keystore::{derive_master, parse_doc_id, unwrap_home, unwrap_memberships};
use crate::net::{Client, NetError};
use crate::storage::{Account, Identity};

use super::device_kind;

/// What a sign-in needs: prompted for by the CLI, typed into a sheet by
/// the app (`monoplan-ffi::login`).
pub struct Credentials {
    pub server: String,
    pub email: String,
    pub password: String,
    pub device_name: String,
}

pub struct Outcome {
    pub account_id: String,
    pub recovery_present: bool,
}

/// Whether `email` names an account on `server`: the prelogin round
/// trip alone (`spec/auth.md` §Login is two-step, which accepts that the
/// 404 says so). What an email-first form asks before it shows the
/// sign-in or the create-account step. Only the server's own
/// `not_found` is a no; any other failure is an error.
pub async fn account_exists(server: String, email: String) -> anyhow::Result<bool> {
    let client = Client::new(server);
    let pre: Result<PreloginResponse, NetError> = client
        .post("/api/account/prelogin", &PreloginRequest { email })
        .await;
    match pre {
        Ok(_) => Ok(true),
        Err(NetError::Api { status, code, .. })
            if status == reqwest::StatusCode::NOT_FOUND && code == "not_found" =>
        {
            Ok(false)
        }
        Err(e) => Err(e.into()),
    }
}

/// Sign `profile` in: derive the keys, log in and register this
/// device, then write the profile. The profile is claimed
/// (`host::claim`: any host stopped, the lock held) only once the
/// server has accepted the credentials, and released on return, so a
/// wrong password leaves a running host alone and the app (or the
/// caller's sync) hosts the new profile straight after.
pub async fn login(
    profile: &Profile,
    creds: Credentials,
    control: &impl HostControl,
) -> anyhow::Result<Outcome> {
    let Credentials {
        server,
        email,
        password,
        device_name,
    } = creds;
    let client = Client::new(server.clone());
    let pre: PreloginResponse = client
        .post(
            "/api/account/prelogin",
            &PreloginRequest {
                email: email.clone(),
            },
        )
        .await?;

    let master_salt = pre.master_salt.clone();
    let kdf_params = pre.kdf_params;
    let master = tokio::task::spawn_blocking({
        let pw = password;
        move || derive_master(&pw, &master_salt, kdf_params)
    })
    .await??;
    let kek = master.kek()?;
    let auth_secret = master.auth_secret()?;

    let resp: LoginResponse = client
        .post(
            "/api/account/login",
            &LoginRequest {
                email: email.clone(),
                auth_secret: auth_secret.as_bytes().to_vec(),
                register_device: Some(DeviceRegistration {
                    name: device_name,
                    kind: device_kind(),
                }),
            },
        )
        .await?;

    // The primary membership's wrap is under the KEK just derived and
    // yields the Home DEK; every other membership's wrap is under the
    // Home DEK. The primary doc is the one this CLI runs.
    let doc_id = parse_doc_id(&resp.primary_doc_id)?;
    let dek = unwrap_home(&kek, doc_id, &resp.memberships)?;
    let doc_keys = unwrap_memberships(&dek, doc_id, &resp.memberships)?;

    let device = resp.device.ok_or_else(|| {
        anyhow::anyhow!("server did not return a device credential despite register_device")
    })?;

    // A host for a previous login would keep the old doc open under
    // the new credentials: stop it, and hold the profile until the new
    // secrets are written so nothing boots the half-written one.
    let _claim = claim(&profile.dir, control).await?;
    // Empty doc baseline; the initial sync pulls from seq 0, applies
    // device-1's seed + history, and we converge. secrets.toml is
    // written last — it's the "logged in" marker.
    let storage = crate::storage::open_storage(profile)?;
    crate::storage::seed_snapshot(&storage, &dek, doc_id, &Doc::empty())?;
    storage.write_account(&Account {
        primary_doc_id: doc_id,
        identity: Some(Identity {
            account_id: resp.account_id.clone(),
            email,
            device_id: device.device_id,
        }),
    })?;
    profile.write_config(&Config { server_url: server })?;
    profile.write_secrets(&Secrets::new(
        Some(device.device_token),
        doc_keys.iter().map(|(id, dek)| (*id, dek)),
    ))?;

    Ok(Outcome {
        account_id: resp.account_id,
        recovery_present: resp.recovery_present,
    })
}
