use std::path::Path;
use std::sync::Arc;

use argon2::{Argon2, PasswordHash, PasswordVerifier};

use crate::config::DEFAULT_MAX_WORKSPACES;
use crate::db::Db;
use crate::files::{BlobStore, DEFAULT_MAX_ACCOUNT_FILE_BYTES, DirStore, MemStore};
use crate::sync::{RollupCoordinator, SyncSessions};

#[derive(Clone)]
pub struct AppState {
    pub db: Db,
    pub clock: Arc<dyn Clock>,
    pub sync_sessions: SyncSessions,
    pub rollup_coordinator: RollupCoordinator,
    /// Mirror of `Config::secure_cookies`. Lives on state because the
    /// cookie helpers run from request handlers, not at startup.
    pub secure_cookies: bool,
    /// Mirror of `Config::max_workspaces`: the most docs one account
    /// may own, Home included.
    pub max_workspaces: u32,
    /// Where attachment bytes live (`spec/attachments.md`).
    pub blobs: BlobStore,
    /// Mirror of `Config::max_account_file_bytes`: the most stored
    /// attachment bytes an account may hold across the docs it owns,
    /// unless it has a limit of its own (`accounts.max_file_bytes`).
    pub max_account_file_bytes: u64,
    admin_auth: Option<AdminAuth>,
}

#[derive(Clone)]
struct AdminAuth {
    password_hash: Arc<str>,
}

impl AdminAuth {
    fn new(password_hash: impl Into<Arc<str>>) -> anyhow::Result<Self> {
        let password_hash = password_hash.into();
        let parsed = PasswordHash::new(&password_hash)
            .map_err(|e| anyhow::anyhow!("invalid admin_password_hash PHC string: {e}"))?;
        if parsed.algorithm.as_str() != "argon2id" {
            anyhow::bail!("admin_password_hash must use Argon2id");
        }
        Ok(Self { password_hash })
    }

    fn verify(&self, password: &[u8]) -> bool {
        let Ok(hash) = PasswordHash::new(&self.password_hash) else {
            return false;
        };
        Argon2::default().verify_password(password, &hash).is_ok()
    }
}

impl AppState {
    /// Attachments default to an `attachments` directory beside the
    /// database; `with_blob_store` overrides.
    pub async fn open(path: &Path) -> anyhow::Result<Self> {
        let attachments = path
            .parent()
            .unwrap_or_else(|| Path::new(""))
            .join("attachments");
        Ok(Self {
            blobs: BlobStore::Dir(DirStore::new(attachments)),
            max_account_file_bytes: DEFAULT_MAX_ACCOUNT_FILE_BYTES,
            db: Db::open(path).await?,
            clock: Arc::new(SystemClock),
            sync_sessions: SyncSessions::new(),
            rollup_coordinator: RollupCoordinator::new(),
            secure_cookies: true,
            max_workspaces: DEFAULT_MAX_WORKSPACES,
            admin_auth: None,
        })
    }

    pub async fn open_in_memory() -> anyhow::Result<Self> {
        Ok(Self {
            blobs: BlobStore::Mem(MemStore::default()),
            max_account_file_bytes: DEFAULT_MAX_ACCOUNT_FILE_BYTES,
            db: Db::open_in_memory().await?,
            clock: Arc::new(SystemClock),
            sync_sessions: SyncSessions::new(),
            rollup_coordinator: RollupCoordinator::new(),
            secure_cookies: true,
            max_workspaces: DEFAULT_MAX_WORKSPACES,
            admin_auth: None,
        })
    }

    pub fn with_secure_cookies(mut self, secure: bool) -> Self {
        self.secure_cookies = secure;
        self
    }

    pub fn with_max_workspaces(mut self, max: u32) -> Self {
        self.max_workspaces = max;
        self
    }

    pub fn with_blob_store(mut self, blobs: BlobStore) -> Self {
        self.blobs = blobs;
        self
    }

    pub fn with_max_account_file_bytes(mut self, max: u64) -> Self {
        self.max_account_file_bytes = max;
        self
    }

    pub fn with_rollup_threshold_blobs(mut self, threshold_blobs: u64) -> Self {
        self.rollup_coordinator = RollupCoordinator::with_threshold_blobs(threshold_blobs);
        self
    }

    pub fn with_admin_password_hash(
        mut self,
        password_hash: impl Into<Arc<str>>,
    ) -> anyhow::Result<Self> {
        self.admin_auth = Some(AdminAuth::new(password_hash)?);
        Ok(self)
    }

    pub(crate) fn admin_enabled(&self) -> bool {
        self.admin_auth.is_some()
    }

    pub(crate) async fn verify_admin_password(&self, password: &[u8]) -> bool {
        let Some(auth) = self.admin_auth.clone() else {
            return false;
        };
        let password = password.to_vec();
        tokio::task::spawn_blocking(move || auth.verify(&password))
            .await
            .unwrap_or(false)
    }
}

/// Indirection so tests can fast-forward time without sleeping (used
/// for recovery-session expiry today, will see more use as features
/// land).
pub trait Clock: Send + Sync + std::fmt::Debug + 'static {
    fn now_millis(&self) -> i64;
}

#[derive(Debug)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now_millis(&self) -> i64 {
        crate::db::now_millis()
    }
}
