//! Sqlite connection + migration runner.
//!
//! One connection per server for now. `tokio-rusqlite` runs queries on
//! a dedicated background thread, so the runtime is never blocked. WAL
//! mode means we can promote to a pool later without schema changes.

use std::path::Path;

use tokio_rusqlite::Connection;

/// In order, each applied once per database and recorded by name in
/// `_migrations`. Append only: a file a deployed database has run is
/// never edited, since the ledger would skip the edit
/// (spec/storage.md "Migrations").
const MIGRATIONS: &[(&str, &str)] = &[
    ("001_init", include_str!("../migrations/001_init.sql")),
    (
        "002_account_file_limit",
        include_str!("../migrations/002_account_file_limit.sql"),
    ),
];

#[derive(Clone)]
pub struct Db {
    conn: Connection,
}

impl Db {
    pub async fn open(path: &Path) -> anyhow::Result<Self> {
        let conn = Connection::open(path).await?;
        let db = Self { conn };
        db.apply_pragmas().await?;
        db.run_migrations().await?;
        Ok(db)
    }

    /// Used by integration tests so we don't litter temp files.
    pub async fn open_in_memory() -> anyhow::Result<Self> {
        let conn = Connection::open_in_memory().await?;
        let db = Self { conn };
        db.apply_pragmas().await?;
        db.run_migrations().await?;
        Ok(db)
    }

    /// Borrow the underlying connection for an arbitrary closure.
    pub async fn call<F, T>(&self, f: F) -> anyhow::Result<T>
    where
        F: FnOnce(&mut rusqlite::Connection) -> rusqlite::Result<T> + Send + 'static,
        T: Send + 'static,
    {
        Ok(self.conn.call(f).await?)
    }

    async fn apply_pragmas(&self) -> anyhow::Result<()> {
        self.call(|c| {
            // WAL gives us concurrent readers + a single writer without
            // blocking. NORMAL synchrony trades a single fsync per WAL
            // checkpoint for ~10x write throughput; we accept losing
            // the last few seconds of writes on a power-cut crash.
            c.execute_batch(
                "PRAGMA journal_mode=WAL;
                 PRAGMA synchronous=NORMAL;
                 PRAGMA busy_timeout=5000;
                 PRAGMA foreign_keys=ON;",
            )
        })
        .await?;
        Ok(())
    }

    async fn run_migrations(&self) -> anyhow::Result<()> {
        self.call(|c| {
            c.execute_batch(
                "CREATE TABLE IF NOT EXISTS _migrations (
                   name        TEXT PRIMARY KEY,
                   applied_at  INTEGER NOT NULL
                 );",
            )
        })
        .await?;

        for &(name, sql) in MIGRATIONS {
            self.apply_migration(name, sql).await?;
        }
        Ok(())
    }

    async fn apply_migration(&self, name: &'static str, sql: &'static str) -> anyhow::Result<()> {
        self.call(move |c| {
            let already = migration_applied(c, name)?;
            if already {
                return Ok(());
            }
            let tx = c.transaction()?;
            tx.execute_batch(sql)?;
            record_migration(&tx, name)?;
            tx.commit()?;
            Ok(())
        })
        .await
    }
}

fn migration_applied(c: &rusqlite::Connection, name: &str) -> rusqlite::Result<bool> {
    c.query_row("SELECT 1 FROM _migrations WHERE name = ?", [name], |r| {
        r.get::<_, i64>(0)
    })
    .map(|_| true)
    .or_else(|e| match e {
        rusqlite::Error::QueryReturnedNoRows => Ok(false),
        other => Err(other),
    })
}

fn record_migration(c: &rusqlite::Connection, name: &str) -> rusqlite::Result<()> {
    c.execute(
        "INSERT INTO _migrations (name, applied_at) VALUES (?, ?)",
        rusqlite::params![name, now_millis()],
    )?;
    Ok(())
}

pub fn now_millis() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A database that stopped at 001 gains the later migrations and
    /// keeps its rows, and a second run changes nothing.
    #[tokio::test]
    async fn upgrades_a_database_in_place() {
        let conn = Connection::open_in_memory().await.unwrap();
        let db = Db { conn };
        db.apply_pragmas().await.unwrap();
        db.call(|c| {
            c.execute_batch(
                "CREATE TABLE _migrations (name TEXT PRIMARY KEY, applied_at INTEGER NOT NULL);",
            )
        })
        .await
        .unwrap();
        let (name, sql) = MIGRATIONS[0];
        db.apply_migration(name, sql).await.unwrap();
        db.call(|c| {
            c.execute_batch(
                "INSERT INTO docs (id, created_at) VALUES (x'01', 1);
                 INSERT INTO accounts (id, email, password_hash, password_salt,
                     kdf_m_kib, kdf_t, kdf_p, primary_doc_id, created_at)
                 VALUES (x'02', 'a@example.com', x'00', x'00', 1, 1, 1, x'01', 1);",
            )
        })
        .await
        .unwrap();

        db.run_migrations().await.unwrap();
        db.run_migrations().await.unwrap();

        let (limit, applied) = db
            .call(|c| {
                let limit: Option<i64> = c.query_row(
                    "SELECT max_file_bytes FROM accounts WHERE email = 'a@example.com'",
                    [],
                    |r| r.get(0),
                )?;
                let applied: i64 =
                    c.query_row("SELECT COUNT(*) FROM _migrations", [], |r| r.get(0))?;
                Ok((limit, applied))
            })
            .await
            .unwrap();
        assert_eq!(limit, None);
        assert_eq!(applied, MIGRATIONS.len() as i64);
    }
}
