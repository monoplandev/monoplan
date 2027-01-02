use monoplan_engine::account::logout::{Revocation, logout};
use monoplan_engine::config::Profile;

use crate::client::SocketControl;

pub async fn run() -> anyhow::Result<()> {
    match Profile::active()? {
        Some(p) if p.has_account()? => match logout(&p, &SocketControl).await? {
            Revocation::Unreached(why) => {
                println!("Signed out (local state wiped).");
                eprintln!(
                    "warning: could not reach the server to revoke this device ({why}). \
                     Its token is gone from this machine, but the device stays listed on \
                     the account; remove it from another device's Settings › Devices."
                );
            }
            _ => println!("Signed out (device revoked, local state wiped)."),
        },
        // A local-only workspace has nothing to log out of, and
        // nothing a sign-out should destroy.
        Some(_) => println!("Not logged in (the local workspace is kept)."),
        None => println!("Not logged in."),
    }
    Ok(())
}
