use dialoguer::{Input, Password};
use monoplan_engine::account::delete_account::delete_account;
use monoplan_engine::config::Profile;

use crate::client::SocketControl;

/// `monoplan auth delete-account` (`spec/auth.md` §Account deletion):
/// spell out what goes, make the user type their email, re-verify the
/// password with the server, then wipe the profile as `logout` does.
pub async fn run() -> anyhow::Result<()> {
    let profile = Profile::require_active()?;
    // No token, no account: fail before asking anything.
    profile.read_secrets()?.device_token()?;
    let storage = monoplan_engine::storage::open_storage(&profile)?;
    let account = storage.read_account()?;
    let identity = account.identity()?.clone();
    drop(storage);

    println!(
        "This deletes the account {} and cannot be undone.",
        identity.email
    );
    println!();
    println!("  - Your Personal workspace and every workspace you own are erased from the");
    println!("    server for everyone, including anyone they are shared with.");
    println!("  - You leave every workspace shared with you.");
    println!("  - All your devices are signed out; the local copy here is wiped.");
    println!();
    println!("To keep a copy first: monoplan [-w <workspace>] workspace export-json --out FILE");
    println!();

    let typed: String = Input::new()
        .with_prompt(format!("Type {} to confirm", identity.email))
        .allow_empty(true)
        .interact_text()?;
    if typed.trim().to_lowercase() != identity.email.trim().to_lowercase() {
        println!("Email did not match; nothing was deleted.");
        return Ok(());
    }
    let password: String = Password::new().with_prompt("Password").interact()?;
    println!("Verifying password…");
    delete_account(&profile, &password, &SocketControl).await?;
    println!("Account deleted. Local state wiped.");
    Ok(())
}
