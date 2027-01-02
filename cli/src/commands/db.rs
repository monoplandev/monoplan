//! `monoplan db` — local database inspection and reset. Local-only; never opens a WS.

use std::io::IsTerminal;

use clap::{Parser, Subcommand};
use dialoguer::Confirm;
use serde::Serialize;

use monoplan_engine::config::Profile;

use super::items::print_json;

#[derive(Parser, Debug)]
#[command(subcommand_required = true, arg_required_else_help = true)]
pub struct DbArgs {
    #[command(subcommand)]
    pub cmd: DbCmd,
}

#[derive(Subcommand, Debug)]
pub enum DbCmd {
    /// Show database location and size.
    Status {
        #[arg(long)]
        json: bool,
    },
    /// Delete the local doc database and reset the sync cursor. The next
    /// command starts a daemon that rehydrates from the server. On a
    /// local-only workspace this erases it and starts a fresh one.
    Clear {
        /// Skip the confirmation prompt when there are unsynced ops.
        #[arg(long)]
        force: bool,
    },
}

pub async fn run(args: DbArgs) -> anyhow::Result<()> {
    match args.cmd {
        DbCmd::Status { json } => status(json).await,
        DbCmd::Clear { force } => clear(force).await,
    }
}

#[derive(Serialize)]
struct DbStatusJson<'a> {
    profile_dir: &'a str,
    db_path: &'a str,
    db_bytes: Option<u64>,
}

async fn status(json: bool) -> anyhow::Result<()> {
    let profile = Profile::require_active()?;
    let db_path = profile.db_path();
    let db_bytes = std::fs::metadata(&db_path).ok().map(|m| m.len());

    if json {
        print_json(&DbStatusJson {
            profile_dir: profile.dir.to_string_lossy().as_ref(),
            db_path: db_path.to_string_lossy().as_ref(),
            db_bytes,
        })?;
    } else {
        println!("Profile dir:  {}", profile.dir.display());
        println!("Database:     {}", db_path.display());
        println!(
            "Size:         {}",
            db_bytes.map(format_bytes).unwrap_or_else(|| "—".into())
        );
    }
    Ok(())
}

async fn clear(force: bool) -> anyhow::Result<()> {
    let profile = Profile::require_active()?;
    // Held to the end: nothing may boot the docs while their rows go
    // (and, for a local-only workspace, while the fresh one is seeded).
    let Some(_lock) = monoplan_engine::host::try_acquire(&profile.dir)? else {
        anyhow::bail!("monoplan daemon is running; `monoplan daemon stop` first");
    };

    // The doc store (wal + snapshot) and sync cursor live in the sqlite
    // db; account identity lives there too, so we truncate the doc
    // tables rather than unlink the file — clearing the db must not
    // log the user out.
    let storage = monoplan_engine::storage::open_storage(&profile)?;
    let account = storage.read_account()?;
    let doc_id = account.primary_doc_id;

    // Local operations the server has no proof of would be lost by a
    // db wipe. A local-only workspace has no server at all: the
    // wipe is the whole workspace, so it always asks.
    let secrets = profile.read_secrets()?;
    let dek = monoplan_engine::keystore::dek_for_doc(&secrets, doc_id)?;
    let local_only = account.is_local_only();
    let pending = local_only
        || monoplan_engine::storage::has_unsynced_ops(&storage, &dek, doc_id)
            .map_err(|e| anyhow::anyhow!("read pending state: {e}"))?;

    if pending && !force {
        if !std::io::stdin().is_terminal() {
            if local_only {
                anyhow::bail!(
                    "this is a local-only workspace; clearing it erases everything in it. Pass --force to do that, or `monoplan workspace export-json` first"
                );
            }
            anyhow::bail!(
                "local db has unsynced changes; let a daemon push them first (`monoplan daemon status` shows when it is online) or pass --force"
            );
        }
        let prompt = if local_only {
            "This local-only workspace will be erased (nothing has ever synced). Clear anyway?"
        } else {
            "Local db has unsynced changes that will be lost. Clear anyway?"
        };
        let proceed = Confirm::new()
            .with_prompt(prompt)
            .default(false)
            .interact()?;
        if !proceed {
            println!("aborted");
            return Ok(());
        }
    }

    storage.clear_db(doc_id)?;

    if local_only {
        // Nothing will rehydrate it: start over from the onboarding
        // doc under the same id and key, as a wiped anonymous web
        // session does.
        let doc = monoplan_engine::bootstrap::welcome_doc(storage.doc_peer_id(doc_id)?)?;
        monoplan_engine::storage::seed_snapshot(&storage, &dek, doc_id, &doc)?;
        println!("Local workspace erased; a fresh one is ready.");
    } else {
        println!("Db cleared. The next command starts a daemon that rehydrates from the server.");
    }
    Ok(())
}

fn format_bytes(n: u64) -> String {
    const KB: u64 = 1024;
    const MB: u64 = KB * 1024;
    const GB: u64 = MB * 1024;
    if n >= GB {
        format!("{:.2} GiB", n as f64 / GB as f64)
    } else if n >= MB {
        format!("{:.2} MiB", n as f64 / MB as f64)
    } else if n >= KB {
        format!("{:.1} KiB", n as f64 / KB as f64)
    } else {
        format!("{n} B")
    }
}
