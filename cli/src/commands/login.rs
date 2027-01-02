use clap::Parser;
use dialoguer::{Input, Password};
use monoplan_engine::account::login::{Credentials, login};
use monoplan_engine::config::Profile;

use crate::client::{self, SocketControl, Spawn};

use super::{default_device_name, default_server};

#[derive(Parser, Debug)]
pub struct Args {
    #[arg(long, default_value_t = default_server())]
    pub server: String,
    #[arg(long)]
    pub email: Option<String>,
    #[arg(long)]
    pub device_name: Option<String>,
}

pub async fn run(args: Args, spawn: Spawn) -> anyhow::Result<()> {
    let email = match args.email {
        Some(e) => e,
        None => Input::new().with_prompt("Email").interact_text()?,
    };
    let password: String = Password::new().with_prompt("Password").interact()?;
    let device_name = args.device_name.unwrap_or_else(|| {
        Input::new()
            .with_prompt("Device name")
            .default(default_device_name())
            .interact_text()
            .unwrap_or_else(|_| default_device_name())
    });

    let profile = Profile::create()?;
    super::confirm_discard_local_workspace(&profile)?;
    println!("Deriving keys…");
    let outcome = login(
        &profile,
        Credentials {
            server: args.server,
            email,
            password,
            device_name,
        },
        &SocketControl,
    )
    .await?;

    println!("Syncing…");
    if let Err(e) = client::sync(&profile, spawn).await {
        eprintln!("offline — sync deferred ({e})");
    }

    println!("Logged in to account {}", outcome.account_id);
    if !outcome.recovery_present {
        println!(
            "(this account has opted out of a recovery code — losing your password loses your data)"
        );
    }
    Ok(())
}
