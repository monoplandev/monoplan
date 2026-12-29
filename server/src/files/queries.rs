//! Sqlite reads/writes on `doc_files`.

use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

use super::{FileId, SEAL_OVERHEAD_BYTES};
use crate::db::Db;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileRow {
    pub id: FileId,
    /// Stored (ciphertext) size.
    pub bytes: u64,
    pub created_at: i64,
    pub deleted_at: Option<i64>,
}

/// An account's attachment allowance and what it holds of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Allowance {
    pub used_bytes: u64,
    pub limit_bytes: u64,
}

impl Allowance {
    pub fn fits(&self, bytes: u64) -> bool {
        self.used_bytes.saturating_add(bytes) <= self.limit_bytes
    }

    /// Not even a one-byte file fits.
    pub fn full(&self) -> bool {
        !self.fits(SEAL_OVERHEAD_BYTES + 1)
    }
}

/// What the quota is checked against: every stored byte across **every
/// doc owned by this doc's owner**. The allowance is the owner
/// account's, pooled over its workspaces, so an upload to a shared
/// workspace counts against whoever owns it, not whoever sent it, and
/// creating another workspace adds no space. Tombstoned rows count
/// until they are purged: their bytes are still stored, and leaving
/// them out would let upload / tombstone in a loop store without bound.
/// The limit is the account's own, else `default_limit`. A doc has
/// exactly one active owner; one with none (not a state the server
/// produces) counts as empty, under the default.
fn owner_allowance_in(
    c: &Connection,
    doc_bytes: &[u8],
    default_limit: u64,
) -> rusqlite::Result<Allowance> {
    let owner: Option<Vec<u8>> = c
        .query_row(
            "SELECT account_id FROM doc_members
             WHERE doc_id = ? AND role = 'owner' AND removed_at IS NULL",
            params![doc_bytes],
            |r| r.get(0),
        )
        .optional()?;
    match owner {
        Some(owner) => account_allowance_in(c, &owner, default_limit),
        None => Ok(Allowance {
            used_bytes: 0,
            limit_bytes: default_limit,
        }),
    }
}

fn account_allowance_in(
    c: &Connection,
    account: &[u8],
    default_limit: u64,
) -> rusqlite::Result<Allowance> {
    let used: i64 = c.query_row(
        "SELECT COALESCE(SUM(f.bytes), 0)
         FROM doc_files f
         JOIN doc_members m
           ON m.doc_id = f.doc_id AND m.role = 'owner' AND m.removed_at IS NULL
         WHERE m.account_id = ?",
        params![account],
        |r| r.get(0),
    )?;
    let limit: Option<i64> = c
        .query_row(
            "SELECT max_file_bytes FROM accounts WHERE id = ?",
            params![account],
            |r| r.get(0),
        )
        .optional()?
        .flatten();
    Ok(Allowance {
        used_bytes: used.max(0) as u64,
        limit_bytes: limit.map_or(default_limit, |l| l.max(0) as u64),
    })
}

/// The allowance uploads to `doc_id` count against: its owner's.
pub async fn owner_allowance(
    db: &Db,
    doc_id: Uuid,
    default_limit: u64,
) -> anyhow::Result<Allowance> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| owner_allowance_in(c, &doc_bytes, default_limit))
        .await
}

/// One doc of an account's storage report.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocUsage {
    pub doc_id: Uuid,
    pub bytes: u64,
    /// Whether the account owns it, so that `bytes` is part of its own
    /// usage.
    pub owner: bool,
    /// The owner's allowance is full, whoever that is.
    pub full: bool,
}

/// An account's allowance, and every doc it is a member of.
pub async fn account_storage(
    db: &Db,
    account_id: Uuid,
    default_limit: u64,
) -> anyhow::Result<(Allowance, Vec<DocUsage>)> {
    let account = account_id.as_bytes().to_vec();
    db.call(move |c| {
        let own = account_allowance_in(c, &account, default_limit)?;
        let mut stmt = c.prepare(
            "SELECT m.doc_id, m.role = 'owner',
                    (SELECT COALESCE(SUM(f.bytes), 0) FROM doc_files f WHERE f.doc_id = m.doc_id)
             FROM doc_members m
             WHERE m.account_id = ? AND m.removed_at IS NULL
             ORDER BY m.added_at, m.doc_id",
        )?;
        let rows = stmt
            .query_map(params![account], |r| {
                Ok((
                    r.get::<_, Vec<u8>>(0)?,
                    r.get::<_, bool>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let mut docs = Vec::with_capacity(rows.len());
        for (doc, owner, bytes) in rows {
            let full = if owner {
                own.full()
            } else {
                owner_allowance_in(c, &doc, default_limit)?.full()
            };
            let Ok(doc_id) = Uuid::from_slice(&doc) else {
                continue;
            };
            docs.push(DocUsage {
                doc_id,
                bytes: bytes.max(0) as u64,
                owner,
                full,
            });
        }
        Ok((own, docs))
    })
    .await
}

/// The allowance of the account with this (canonical) email, for the
/// operator. `None` when there is no such account.
pub async fn allowance_by_email(
    db: &Db,
    email: String,
    default_limit: u64,
) -> anyhow::Result<Option<Allowance>> {
    db.call(move |c| {
        let account: Option<Vec<u8>> = c
            .query_row(
                "SELECT id FROM accounts WHERE email = ?",
                params![email],
                |r| r.get(0),
            )
            .optional()?;
        account
            .map(|a| account_allowance_in(c, &a, default_limit))
            .transpose()
    })
    .await
}

/// Give the account its own limit, or with `None` put it back on the
/// server's. Files already stored are never touched. `false` when there
/// is no such account.
pub async fn set_limit_by_email(
    db: &Db,
    email: String,
    limit_bytes: Option<i64>,
) -> anyhow::Result<bool> {
    db.call(move |c| {
        let n = c.execute(
            "UPDATE accounts SET max_file_bytes = ? WHERE email = ?",
            params![limit_bytes, email],
        )?;
        Ok(n > 0)
    })
    .await
}

/// What `GET .../files` reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileListing {
    /// Stored bytes in this doc alone, tombstoned files included.
    pub doc_bytes: u64,
    /// The owner's pooled allowance, only when the caller is that owner: to
    /// anyone else it would say something about workspaces they are
    /// not in.
    pub owner: Option<Allowance>,
    pub files: Vec<FileRow>,
}

pub async fn find_file(db: &Db, doc_id: Uuid, file_id: FileId) -> anyhow::Result<Option<FileRow>> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        c.query_row(
            "SELECT bytes, created_at, deleted_at FROM doc_files
             WHERE doc_id = ? AND id = ?",
            params![doc_bytes, file_id.as_bytes().as_slice()],
            |r| {
                Ok(FileRow {
                    id: file_id,
                    bytes: r.get::<_, i64>(0)?.max(0) as u64,
                    created_at: r.get(1)?,
                    deleted_at: r.get(2)?,
                })
            },
        )
        .optional()
    })
    .await
}

/// Every row of the doc, tombstoned ones included, oldest first, with
/// the usage figures read in the same call.
pub async fn list_files(
    db: &Db,
    doc_id: Uuid,
    account_id: Uuid,
    default_limit: u64,
) -> anyhow::Result<FileListing> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    let acc_bytes = account_id.as_bytes().to_vec();
    db.call(move |c| {
        let is_owner: i64 = c.query_row(
            "SELECT COUNT(*) FROM doc_members
             WHERE doc_id = ? AND account_id = ? AND role = 'owner' AND removed_at IS NULL",
            params![doc_bytes, acc_bytes],
            |r| r.get(0),
        )?;
        let owner = if is_owner > 0 {
            Some(account_allowance_in(c, &acc_bytes, default_limit)?)
        } else {
            None
        };
        let mut stmt = c.prepare(
            "SELECT id, bytes, created_at, deleted_at FROM doc_files
             WHERE doc_id = ? ORDER BY created_at, id",
        )?;
        let rows = stmt
            .query_map(params![doc_bytes], |r| {
                let id_bytes: Vec<u8> = r.get(0)?;
                let id = FileId::from_bytes(&id_bytes).ok_or_else(|| {
                    rusqlite::Error::InvalidColumnType(0, "id".into(), rusqlite::types::Type::Blob)
                })?;
                Ok(FileRow {
                    id,
                    bytes: r.get::<_, i64>(1)?.max(0) as u64,
                    created_at: r.get(2)?,
                    deleted_at: r.get(3)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let doc_bytes = rows.iter().map(|r| r.bytes).sum();
        Ok(FileListing {
            doc_bytes,
            owner,
            files: rows,
        })
    })
    .await
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InsertFile {
    Inserted,
    /// A row with this id is already there, live or tombstoned.
    Exists,
    /// The row would take the doc's owner over this limit.
    OverQuota(u64),
}

/// Record a body that is already in the blob store. The existence and
/// quota checks share the transaction with the insert, so concurrent
/// uploads cannot overshoot the limit.
pub async fn insert_file(
    db: &Db,
    doc_id: Uuid,
    file_id: FileId,
    bytes: u64,
    device_id: Uuid,
    now: i64,
    default_limit: u64,
) -> anyhow::Result<InsertFile> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    let device_bytes = device_id.as_bytes().to_vec();
    db.call(move |c| {
        let tx = c.transaction()?;
        let exists: i64 = tx.query_row(
            "SELECT COUNT(*) FROM doc_files WHERE doc_id = ? AND id = ?",
            params![doc_bytes, file_id.as_bytes().as_slice()],
            |r| r.get(0),
        )?;
        if exists > 0 {
            return Ok(InsertFile::Exists);
        }
        let allowance = owner_allowance_in(&tx, &doc_bytes, default_limit)?;
        if !allowance.fits(bytes) {
            return Ok(InsertFile::OverQuota(allowance.limit_bytes));
        }
        tx.execute(
            "INSERT INTO doc_files (doc_id, id, bytes, device_id, created_at)
             VALUES (?, ?, ?, ?, ?)",
            params![
                doc_bytes,
                file_id.as_bytes().as_slice(),
                bytes as i64,
                device_bytes,
                now
            ],
        )?;
        tx.commit()?;
        Ok(InsertFile::Inserted)
    })
    .await
}

/// Stamp `deleted_at`. `false` when there is no such row. A row that
/// is already tombstoned keeps its original stamp, so repeating the
/// call never extends the grace period.
pub async fn tombstone_file(
    db: &Db,
    doc_id: Uuid,
    file_id: FileId,
    now: i64,
) -> anyhow::Result<bool> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        let n = c.execute(
            "UPDATE doc_files SET deleted_at = COALESCE(deleted_at, ?)
             WHERE doc_id = ? AND id = ?",
            params![now, doc_bytes, file_id.as_bytes().as_slice()],
        )?;
        Ok(n > 0)
    })
    .await
}

/// Delete a row outright, tombstoned or not: the record half of a
/// `DELETE`. `false` when there is no such row.
pub async fn delete_file_row(db: &Db, doc_id: Uuid, file_id: FileId) -> anyhow::Result<bool> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        let n = c.execute(
            "DELETE FROM doc_files WHERE doc_id = ? AND id = ?",
            params![doc_bytes, file_id.as_bytes().as_slice()],
        )?;
        Ok(n > 0)
    })
    .await
}

/// Clear a tombstone (a no-op on a live file). Never refused for want of
/// room: the bytes counted towards the quota all along. `false` when
/// there is no such row.
pub async fn restore_file(db: &Db, doc_id: Uuid, file_id: FileId) -> anyhow::Result<bool> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        let n = c.execute(
            "UPDATE doc_files SET deleted_at = NULL WHERE doc_id = ? AND id = ?",
            params![doc_bytes, file_id.as_bytes().as_slice()],
        )?;
        Ok(n > 0)
    })
    .await
}

/// Rows tombstoned at or before `cutoff`, across every doc.
pub async fn expired_tombstones(db: &Db, cutoff: i64) -> anyhow::Result<Vec<(Uuid, FileId)>> {
    db.call(move |c| {
        let mut stmt = c.prepare(
            "SELECT doc_id, id FROM doc_files
             WHERE deleted_at IS NOT NULL AND deleted_at <= ?",
        )?;
        let rows = stmt
            .query_map(params![cutoff], |r| {
                Ok((r.get::<_, Vec<u8>>(0)?, r.get::<_, Vec<u8>>(1)?))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows
            .into_iter()
            .filter_map(|(doc, id)| Some((Uuid::from_slice(&doc).ok()?, FileId::from_bytes(&id)?)))
            .collect())
    })
    .await
}

/// Delete one row, only if it is still tombstoned at or before
/// `cutoff`: a restore that landed since the scan keeps its row.
pub async fn delete_expired_row(
    db: &Db,
    doc_id: Uuid,
    file_id: FileId,
    cutoff: i64,
) -> anyhow::Result<bool> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        let n = c.execute(
            "DELETE FROM doc_files
             WHERE doc_id = ? AND id = ? AND deleted_at IS NOT NULL AND deleted_at <= ?",
            params![doc_bytes, file_id.as_bytes().as_slice(), cutoff],
        )?;
        Ok(n > 0)
    })
    .await
}
