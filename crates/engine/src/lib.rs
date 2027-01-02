//! The engine: everything that runs a profile and does IO for it. The
//! WebSocket, the local store, the keys, the host loop and its
//! [`host::LocalClient`], the account flows. `monoplan` (the CLI) and
//! `monoplan-ffi` (the Apple apps) sit on it; it knows no command, no
//! terminal and no Unix socket (`spec/crate-split-plan.md`).

/// `eprintln!` that cannot panic: for anything the engine can reach.
/// `eprintln!` panics when the write fails, and stderr can be dead:
/// an iOS app launched from Xcode has a pty to the debugger as its
/// stderr, and once the debugger is gone every write is EIO. The panic
/// ended the engine loop on each connect, and the app restarted it
/// into the same panic (2026-11-22).
#[macro_export]
macro_rules! note {
    ($($arg:tt)*) => {{
        use ::std::io::Write as _;
        let _ = ::std::writeln!(::std::io::stderr(), $($arg)*);
    }};
}

pub mod account;
pub mod bootstrap;
pub mod config;
pub mod files;
pub mod host;
pub mod image_cache;
#[cfg(target_vendor = "apple")]
pub mod keychain;
pub mod keystore;
pub mod net;
pub mod sharing;
pub mod status;
pub mod storage;
pub mod sync;
