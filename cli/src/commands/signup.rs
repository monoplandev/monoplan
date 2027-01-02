use clap::Parser;
use dialoguer::Input;
use monoplan_engine::account::signup::{Credentials, signup};
use monoplan_engine::config::Profile;
use monoplan_protocol::KdfParams;

use crate::client::{self, SocketControl, Spawn};

use super::{default_device_name, default_server, prompt_new_password};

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
    let password = prompt_new_password("Password")?;
    let device_name = args.device_name.unwrap_or_else(|| {
        Input::new()
            .with_prompt("Device name")
            .default(default_device_name())
            .interact_text()
            .unwrap_or_else(|_| default_device_name())
    });

    println!("Deriving keys (this takes a moment)…");
    let profile = Profile::create()?;
    let outcome = signup(
        &profile,
        Credentials {
            server: args.server,
            email: email.clone(),
            password,
            device_name,
            kdf_params: KdfParams::DEFAULT,
        },
        &SocketControl,
    )
    .await?;

    println!("Account created: {email} ({})", outcome.account_id);
    if outcome.adopted {
        println!("Your local workspace is now this account's Personal workspace.");
    }
    let code = outcome.recovery_code.as_str();
    println!();
    println!("RECOVERY CODE — write this down NOW. It will not be shown again.");
    println!();
    println!("    {code}");
    println!();
    use std::io::{BufRead, Write};
    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout();
    loop {
        print!("Type the recovery code back to confirm: ");
        stdout.flush()?;
        let mut line = String::new();
        stdin.lock().read_line(&mut line)?;
        let trimmed = line.trim();
        match monoplan_core::parse_recovery_code(trimmed) {
            Ok(parsed) if parsed.as_str() == code => break,
            Ok(_) => println!("does not match the generated code"),
            Err(_) => println!("not a valid 12-word phrase"),
        }
    }
    println!("Recovery code confirmed.");

    // Ship the doc now (the adopted history, or the fresh seed) rather
    // than on the next command; best-effort, the daemon retries.
    println!("Syncing…");
    if let Err(e) = client::sync(&profile, spawn).await {
        eprintln!("offline — sync deferred ({e})");
    }
    Ok(())
}
