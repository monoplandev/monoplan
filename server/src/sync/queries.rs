//! Sqlite reads/writes for the sync store: update rows, rollups, and
//! where the server stands on each Loro peer (`spec/sync-protocol.md`).
//!
//! The server reads the plaintext header on a blob (spans, vectors)
//! and never the blob. Everything is keyed by `doc_id`. There is no
//! sequence number: `updates.id` and `rollups.id` are arrival order,
//! private to this file's callers and never on the wire.

use std::collections::BTreeMap;

use monoplan_protocol::{Chain, EncryptedBlob, Header, Row, Span, Sv, Vv};
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

use crate::db::{Db, now_millis};

/// Hard caps per `UpdatesBatch` frame of update rows. The byte cap is
/// the safety net; the count cap is the common one. A rollup always
/// travels alone in its frame, whatever its size.
pub const MAX_UPDATES_PER_BATCH: usize = 500;
pub const MAX_BYTES_PER_BATCH: usize = 256 * 1024;

/// A version vector as a map, peers at 0 left out. The form vectors
/// are compared and stored in: two wire `Vv`s that mean the same thing
/// (order, explicit zeroes) are one `VvMap`.
pub type VvMap = BTreeMap<u64, i32>;

/// Wire vector to map. A peer listed twice keeps its highest counter;
/// counters at or below 0 mean "nothing" and are dropped.
pub fn vv_map(vv: &Vv) -> VvMap {
    let mut out = VvMap::new();
    for &(peer, counter) in vv {
        if counter > 0 {
            let e = out.entry(peer).or_insert(0);
            *e = (*e).max(counter);
        }
    }
    out
}

pub fn vv_wire(vv: &VvMap) -> Vv {
    vv.iter().map(|(&p, &c)| (p, c)).collect()
}

pub fn sv_vv(sv: &Sv) -> VvMap {
    sv.iter()
        .filter(|&&(_, c, _)| c > 0)
        .map(|&(p, c, _)| (p, c))
        .collect()
}

/// Does `outer` hold everything `inner` does?
pub fn vv_contains(outer: &VvMap, inner: &VvMap) -> bool {
    inner
        .iter()
        .all(|(p, &c)| outer.get(p).copied().unwrap_or(0) >= c)
}

fn span_past(span: &Span, vv: &VvMap) -> bool {
    span.end > vv.get(&span.peer).copied().unwrap_or(0)
}

fn encode<T: serde::Serialize>(v: &T) -> rusqlite::Result<Vec<u8>> {
    rmp_serde::to_vec(v).map_err(|e| rusqlite::Error::ToSqlConversionFailure(Box::new(e)))
}

fn decode<T: serde::de::DeserializeOwned>(col: usize, bytes: &[u8]) -> rusqlite::Result<T> {
    rmp_serde::from_slice(bytes).map_err(|e| {
        rusqlite::Error::FromSqlConversionFailure(col, rusqlite::types::Type::Blob, Box::new(e))
    })
}

fn encode_vv(vv: &VvMap) -> rusqlite::Result<Vec<u8>> {
    encode(&vv_wire(vv))
}

fn decode_vv(col: usize, bytes: &[u8]) -> rusqlite::Result<VvMap> {
    Ok(vv_map(&decode::<Vv>(col, bytes)?))
}

/// Where the server stands on every peer of a doc.
fn read_peers(c: &Connection, doc_bytes: &[u8]) -> rusqlite::Result<BTreeMap<u64, (i32, Chain)>> {
    let mut stmt = c.prepare("SELECT peer, counter, chain FROM doc_peers WHERE doc_id = ?")?;
    let rows = stmt.query_map([doc_bytes], |r| {
        let chain: Vec<u8> = r.get(2)?;
        let chain: [u8; 16] = chain.as_slice().try_into().map_err(|_| {
            rusqlite::Error::FromSqlConversionFailure(
                2,
                rusqlite::types::Type::Blob,
                "doc_peers.chain is not 16 bytes".into(),
            )
        })?;
        Ok((
            r.get::<_, i64>(0)? as u64,
            (r.get::<_, i32>(1)?, Chain(chain)),
        ))
    })?;
    rows.collect()
}

fn peers_sv(peers: &BTreeMap<u64, (i32, Chain)>) -> Sv {
    peers.iter().map(|(&p, &(c, ch))| (p, c, ch)).collect()
}

fn count_updates(c: &Connection, doc_bytes: &[u8]) -> rusqlite::Result<u64> {
    c.query_row(
        "SELECT COUNT(*) FROM updates WHERE doc_id = ?",
        [doc_bytes],
        |r| r.get::<_, i64>(0),
    )
    .map(|n| n as u64)
}

/// Outcome of [`push_update`].
#[derive(Debug)]
pub enum PushOutcome {
    /// The row is stored and every span's peer now stands at its `end`
    /// and `to_chain`.
    Stored {
        /// The doc's update rows after this one, for the rollup trigger.
        update_rows: u64,
    },
    /// Some span did not extend exactly from where the server stands
    /// on its peer (or the push was malformed). Nothing was written.
    Rejected { sv: Sv },
}

/// Store one push, whole or not at all. Every span must extend exactly
/// from where the server stands on that peer: `start` equals its count
/// and `from_chain` its chain value (a peer never seen stands at 0
/// with the empty value). All spans are checked before anything is
/// written, in the transaction that writes.
///
/// A push with no spans, a peer named twice, or a span that does not
/// run forwards is refused the same way: the reply is the server's
/// vector either way, and the device's next push is built from it.
pub async fn push_update(
    db: &Db,
    doc_id: Uuid,
    device_id: Uuid,
    spans: Vec<Span>,
    blob: EncryptedBlob,
) -> anyhow::Result<PushOutcome> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    let dev_bytes = device_id.as_bytes().to_vec();
    let now = now_millis();
    db.call(move |c| {
        let tx = c.transaction()?;
        let peers = read_peers(&tx, &doc_bytes)?;
        let mut seen = std::collections::BTreeSet::new();
        let extends = !spans.is_empty()
            && spans.iter().all(|s| {
                let (counter, chain) = peers.get(&s.peer).copied().unwrap_or((0, Chain::EMPTY));
                seen.insert(s.peer)
                    && s.end > s.start
                    && s.start == counter
                    && s.from_chain == chain
            });
        if !extends {
            return Ok(PushOutcome::Rejected {
                sv: peers_sv(&peers),
            });
        }
        tx.execute(
            "INSERT INTO updates (doc_id, spans, device_id, payload, payload_nonce, created_at)
             VALUES (?, ?, ?, ?, ?, ?)",
            params![
                doc_bytes,
                encode(&spans)?,
                dev_bytes,
                blob.ciphertext,
                blob.nonce,
                now
            ],
        )?;
        for s in &spans {
            tx.execute(
                "INSERT INTO doc_peers (doc_id, peer, counter, chain) VALUES (?, ?, ?, ?)
                 ON CONFLICT(doc_id, peer) DO UPDATE
                   SET counter = excluded.counter, chain = excluded.chain",
                params![doc_bytes, s.peer as i64, s.end, s.to_chain.0.as_slice()],
            )?;
        }
        let update_rows = count_updates(&tx, &doc_bytes)?;
        tx.commit()?;
        Ok(PushOutcome::Stored { update_rows })
    })
    .await
}

/// The server's vector for a doc, with each peer's chain value.
pub async fn doc_sv(db: &Db, doc_id: Uuid) -> anyhow::Result<Sv> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| Ok(peers_sv(&read_peers(c, &doc_bytes)?)))
        .await
}

/// What a pull for some vector must send, read at one moment: row ids
/// only, so the payloads (a head can be tens of MiB) are fetched one
/// frame's worth at a time.
pub struct PullPlan {
    /// Rollups whose vector the device's does not contain, in order.
    pub rollups: Vec<i64>,
    /// Update rows with a span ending past the device's vector, in
    /// arrival order, each with its payload size for batching.
    pub updates: Vec<(i64, usize)>,
    pub sv: Sv,
}

pub async fn plan_pull(db: &Db, doc_id: Uuid, vv: VvMap) -> anyhow::Result<PullPlan> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        // One call on the one connection: the three reads see the same
        // store, so every op under `sv` is in a row listed here or
        // already under `vv`.
        let mut rollups = Vec::new();
        {
            let mut stmt = c.prepare("SELECT id, vv FROM rollups WHERE doc_id = ? ORDER BY id")?;
            let mut rows = stmt.query([&doc_bytes])?;
            while let Some(r) = rows.next()? {
                let row_vv = decode_vv(1, &r.get::<_, Vec<u8>>(1)?)?;
                if !vv_contains(&vv, &row_vv) {
                    rollups.push(r.get::<_, i64>(0)?);
                }
            }
        }
        let mut updates = Vec::new();
        {
            let mut stmt = c.prepare(
                "SELECT id, spans, length(payload) + length(payload_nonce)
                 FROM updates WHERE doc_id = ? ORDER BY id",
            )?;
            let mut rows = stmt.query([&doc_bytes])?;
            while let Some(r) = rows.next()? {
                let spans: Vec<Span> = decode(1, &r.get::<_, Vec<u8>>(1)?)?;
                if spans.iter().any(|s| span_past(s, &vv)) {
                    updates.push((r.get::<_, i64>(0)?, r.get::<_, i64>(2)? as usize));
                }
            }
        }
        let sv = peers_sv(&read_peers(c, &doc_bytes)?);
        Ok(PullPlan {
            rollups,
            updates,
            sv,
        })
    })
    .await
}

/// One rollup as a wire row. `None` only if the doc was deleted since
/// the plan: rollups are otherwise never removed.
pub async fn fetch_rollup(db: &Db, doc_id: Uuid, id: i64) -> anyhow::Result<Option<Row>> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        c.query_row(
            "SELECT from_vv, vv, payload, payload_nonce FROM rollups WHERE doc_id = ? AND id = ?",
            params![doc_bytes, id],
            |r| {
                let from_vv = r
                    .get::<_, Option<Vec<u8>>>(0)?
                    .map(|b| decode_vv(0, &b))
                    .transpose()?;
                let vv = decode_vv(1, &r.get::<_, Vec<u8>>(1)?)?;
                Ok(Row {
                    header: Header::Rollup {
                        from_vv: from_vv.as_ref().map(vv_wire),
                        vv: vv_wire(&vv),
                    },
                    blob: EncryptedBlob {
                        ciphertext: r.get(2)?,
                        nonce: r.get(3)?,
                    },
                })
            },
        )
        .optional()
    })
    .await
}

/// The update rows with these ids, in arrival order. Fewer rows than
/// ids means a rollup landed since the plan and compaction took some:
/// the caller plans again.
pub async fn fetch_update_rows(db: &Db, doc_id: Uuid, ids: Vec<i64>) -> anyhow::Result<Vec<Row>> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        let mut stmt = c.prepare(
            "SELECT spans, payload, payload_nonce FROM updates WHERE doc_id = ? AND id = ?",
        )?;
        let mut out = Vec::with_capacity(ids.len());
        for id in ids {
            let row = stmt
                .query_row(params![doc_bytes, id], |r| {
                    Ok(Row {
                        header: Header::Update {
                            spans: decode(0, &r.get::<_, Vec<u8>>(0)?)?,
                        },
                        blob: EncryptedBlob {
                            ciphertext: r.get(1)?,
                            nonce: r.get(2)?,
                        },
                    })
                })
                .optional()?;
            if let Some(row) = row {
                out.push(row);
            }
        }
        Ok(out)
    })
    .await
}

/// What the rollup trigger looks at.
pub struct RollupState {
    pub update_rows: u64,
    /// Where the latest rollup ends; `None` when the doc has no head.
    pub latest_vv: Option<VvMap>,
    pub sv: VvMap,
}

fn read_latest_rollup_vv(c: &Connection, doc_bytes: &[u8]) -> rusqlite::Result<Option<VvMap>> {
    c.query_row(
        "SELECT vv FROM rollups WHERE doc_id = ? ORDER BY id DESC LIMIT 1",
        [doc_bytes],
        |r| decode_vv(0, &r.get::<_, Vec<u8>>(0)?),
    )
    .optional()
}

pub async fn rollup_state(db: &Db, doc_id: Uuid) -> anyhow::Result<RollupState> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        Ok(RollupState {
            update_rows: count_updates(c, &doc_bytes)?,
            latest_vv: read_latest_rollup_vv(c, &doc_bytes)?,
            sv: sv_vv(&peers_sv(&read_peers(c, &doc_bytes)?)),
        })
    })
    .await
}

/// Outcome of [`insert_rollup`].
#[derive(Debug)]
pub enum InsertRollup {
    Inserted {
        id: i64,
        /// Update rows the new rollup covers, deleted with the insert.
        updates_deleted: u64,
    },
    /// `from_vv` is not where the latest rollup ends (or a head was
    /// offered to a doc that has one), or `vv` is not within what the
    /// server holds, or does not reach past `from_vv`. Nothing was
    /// written: a rollup that does not link to the one before would
    /// break every later pull from an empty vector.
    Mismatch { latest_vv: Option<VvMap> },
}

/// Append a rollup and compact under it, in one transaction: every
/// update row whose spans all sit under the new rollup's vector is
/// deleted, since the rollup holds those ops. Rollups themselves are
/// never deleted. The lease (`RollupCoordinator`) is checked by the
/// caller; the link to the latest rollup is checked here, under the
/// write.
pub async fn insert_rollup(
    db: &Db,
    doc_id: Uuid,
    from_vv: Option<VvMap>,
    vv: VvMap,
    blob: EncryptedBlob,
) -> anyhow::Result<InsertRollup> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    let now = now_millis();
    db.call(move |c| {
        let tx = c.transaction()?;
        let latest_vv = read_latest_rollup_vv(&tx, &doc_bytes)?;
        let sv = sv_vv(&peers_sv(&read_peers(&tx, &doc_bytes)?));
        let reaches_past = match &from_vv {
            Some(from) => vv_contains(&vv, from) && vv != *from,
            None => !vv.is_empty(),
        };
        if latest_vv != from_vv || !reaches_past || !vv_contains(&sv, &vv) {
            return Ok(InsertRollup::Mismatch { latest_vv });
        }
        tx.execute(
            "INSERT INTO rollups (doc_id, from_vv, vv, payload, payload_nonce, created_at)
             VALUES (?, ?, ?, ?, ?, ?)",
            params![
                doc_bytes,
                from_vv.as_ref().map(encode_vv).transpose()?,
                encode_vv(&vv)?,
                blob.ciphertext,
                blob.nonce,
                now,
            ],
        )?;
        let id = tx.last_insert_rowid();
        let covered: Vec<i64> = {
            let mut stmt = tx.prepare("SELECT id, spans FROM updates WHERE doc_id = ?")?;
            let mut rows = stmt.query([&doc_bytes])?;
            let mut covered = Vec::new();
            while let Some(r) = rows.next()? {
                let spans: Vec<Span> = decode(1, &r.get::<_, Vec<u8>>(1)?)?;
                if !spans.iter().any(|s| span_past(s, &vv)) {
                    covered.push(r.get::<_, i64>(0)?);
                }
            }
            covered
        };
        {
            let mut del = tx.prepare("DELETE FROM updates WHERE id = ?")?;
            for row_id in &covered {
                del.execute([row_id])?;
            }
        }
        tx.commit()?;
        Ok(InsertRollup::Inserted {
            id,
            updates_deleted: covered.len() as u64,
        })
    })
    .await
}

/// A doc's rollups, in order, headers only. Tests and diagnostics.
pub struct RollupMeta {
    pub id: i64,
    pub from_vv: Option<VvMap>,
    pub vv: VvMap,
}

pub async fn list_rollups(db: &Db, doc_id: Uuid) -> anyhow::Result<Vec<RollupMeta>> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        let mut stmt =
            c.prepare("SELECT id, from_vv, vv FROM rollups WHERE doc_id = ? ORDER BY id")?;
        let rows = stmt.query_map([&doc_bytes], |r| {
            Ok(RollupMeta {
                id: r.get(0)?,
                from_vv: r
                    .get::<_, Option<Vec<u8>>>(1)?
                    .map(|b| decode_vv(1, &b))
                    .transpose()?,
                vv: decode_vv(2, &r.get::<_, Vec<u8>>(2)?)?,
            })
        })?;
        rows.collect()
    })
    .await
}

/// How many update rows a doc holds. Tests and diagnostics.
pub async fn update_row_count(db: &Db, doc_id: Uuid) -> anyhow::Result<u64> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| count_updates(c, &doc_bytes)).await
}

/// A doc's history epoch. Reserved: every doc is in epoch 0 and
/// nothing advances it (history trimming is not built).
pub async fn doc_epoch(db: &Db, doc_id: Uuid) -> anyhow::Result<u64> {
    let doc_bytes = doc_id.as_bytes().to_vec();
    db.call(move |c| {
        c.query_row("SELECT epoch FROM docs WHERE id = ?", [doc_bytes], |r| {
            r.get::<_, i64>(0)
        })
        .optional()
        .map(|v| v.unwrap_or(0) as u64)
    })
    .await
}
