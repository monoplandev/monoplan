//! Rollup orchestration: when to ask a device for a rollup, and the
//! one-request-per-doc lease that decides whose answer is taken
//! (`spec/sync-protocol.md` §"Rollups and compaction").
//!
//! The server cannot merge blobs, it cannot read one. When a doc has
//! gathered enough update rows it asks a connected device to export
//! every op between where the latest rollup ends and the server's own
//! vector, and deletes the rows that blob covers when it lands. The
//! server names the cut, not the producer.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;
use std::{collections::HashMap, sync::Mutex, time::Duration};

use uuid::Uuid;

use super::queries::VvMap;

/// Default threshold: a doc holding this many update rows (one row is
/// one stored push) is due a rollup. Compaction deletes the rows a
/// rollup covers, so this is also about how many rows a doc keeps and
/// a pull has to filter. Operators override via
/// `rollup_threshold_blobs` in the server config (or
/// `MONOPLAN_ROLLUP_THRESHOLD_BLOBS`); JS e2e tests drop it to a
/// handful so the path runs in seconds.
pub const ROLLUP_THRESHOLD_BLOBS: u64 = 500;
/// How long a device has to answer before the request is given up and
/// the next trigger may ask again. A device that cannot answer (its
/// doc does not hold all of the cut) sends nothing.
const ROLLUP_TIMEOUT: Duration = Duration::from_secs(5 * 60);

struct ActiveLease {
    lease_id: u64,
    expires_at: Instant,
    request: RollupCut,
}

/// What one request asked for, and so the only thing its answer may be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RollupCut {
    /// Where the latest rollup ends; `None` asks for the head.
    pub base_vv: Option<VvMap>,
    /// The server's vector when it asked.
    pub up_to_vv: VvMap,
}

#[derive(Clone)]
pub struct RollupCoordinator {
    timeout: Duration,
    threshold_blobs: u64,
    leases: Arc<Mutex<HashMap<Uuid, ActiveLease>>>,
    next_lease_id: Arc<AtomicU64>,
}

pub enum Decision {
    Issue { lease_id: u64, cut: RollupCut },
    Skip,
}

pub enum ReleaseResult {
    /// The lease was the doc's current one; it is now free. Carries
    /// what was asked for.
    Accepted(RollupCut),
    /// Wrong lease id, or no request in flight.
    Stale,
}

impl Default for RollupCoordinator {
    fn default() -> Self {
        Self::new()
    }
}

impl RollupCoordinator {
    pub fn new() -> Self {
        Self::with_config(ROLLUP_THRESHOLD_BLOBS, ROLLUP_TIMEOUT)
    }

    pub fn with_threshold_blobs(threshold_blobs: u64) -> Self {
        Self::with_config(threshold_blobs, ROLLUP_TIMEOUT)
    }

    pub fn with_config(threshold_blobs: u64, timeout: Duration) -> Self {
        Self {
            timeout,
            threshold_blobs,
            leases: Arc::new(Mutex::new(HashMap::new())),
            next_lease_id: Arc::new(AtomicU64::new(1)),
        }
    }

    /// Whether a doc with this many update rows is due a rollup. The
    /// cheap half of the trigger, for callers that already hold the
    /// count.
    pub fn due(&self, update_rows: u64) -> bool {
        update_rows >= self.threshold_blobs
    }

    /// Decide whether to ask the calling connection for a rollup.
    ///
    /// Asks when the doc is due (`update_rows` at the threshold), the
    /// server holds something past the latest rollup, and no unexpired
    /// request is in flight for the doc. The cut is the server's own
    /// vector `sv`, which is closed under dependencies because a push
    /// lands whole; a device's idea of what the server holds is not.
    /// The first rollup of a doc is the head (`base_vv: None`), every
    /// later one starts where the latest ends.
    ///
    /// The caller is whichever connection just pushed or just finished
    /// a pull: the two moments a device most likely holds all of `sv`.
    /// Whether it does is the device's to check.
    pub fn evaluate(
        &self,
        doc_id: Uuid,
        update_rows: u64,
        latest_vv: Option<VvMap>,
        sv: VvMap,
        now: Instant,
    ) -> Decision {
        if !self.due(update_rows) {
            return Decision::Skip;
        }
        if sv.is_empty() || latest_vv.as_ref() == Some(&sv) {
            return Decision::Skip;
        }
        let mut leases = self
            .leases
            .lock()
            .expect("rollup coordinator mutex poisoned");
        if let Some(lease) = leases.get(&doc_id)
            && now < lease.expires_at
        {
            return Decision::Skip;
        }
        let lease_id = self.next_lease_id.fetch_add(1, Ordering::Relaxed);
        let cut = RollupCut {
            base_vv: latest_vv,
            up_to_vv: sv,
        };
        leases.insert(
            doc_id,
            ActiveLease {
                lease_id,
                expires_at: now + self.timeout,
                request: cut.clone(),
            },
        );
        Decision::Issue { lease_id, cut }
    }

    /// Give a lease back: its answer arrived, or its connection went
    /// away. Frees the doc for the next trigger only if `lease_id` is
    /// the doc's current lease; a lease that timed out and was
    /// reissued to someone else is not disturbed.
    pub fn release(&self, doc_id: Uuid, lease_id: u64) -> ReleaseResult {
        let mut leases = self
            .leases
            .lock()
            .expect("rollup coordinator mutex poisoned");
        match leases.get(&doc_id) {
            Some(lease) if lease.lease_id == lease_id => {
                let lease = leases.remove(&doc_id).expect("checked above");
                ReleaseResult::Accepted(lease.request)
            }
            _ => ReleaseResult::Stale,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn vv(entries: &[(u64, i32)]) -> VvMap {
        entries.iter().copied().collect()
    }

    #[test]
    fn asks_once_when_due_and_again_after_release_or_expiry() {
        let coord = RollupCoordinator::with_config(10, Duration::from_secs(60));
        let doc_id = Uuid::now_v7();
        let now = Instant::now();
        let sv = vv(&[(1, 40), (2, 7)]);

        // Under the threshold: nothing.
        assert!(matches!(
            coord.evaluate(doc_id, 9, None, sv.clone(), now),
            Decision::Skip
        ));

        // Due: the head, cut at the server's vector.
        let Decision::Issue { lease_id, cut } = coord.evaluate(doc_id, 10, None, sv.clone(), now)
        else {
            panic!("should issue")
        };
        assert_eq!(
            cut,
            RollupCut {
                base_vv: None,
                up_to_vv: sv.clone()
            }
        );

        // One request in flight per doc.
        assert!(matches!(
            coord.evaluate(doc_id, 50, None, sv.clone(), now),
            Decision::Skip
        ));
        // Another doc is not held up by it.
        assert!(matches!(
            coord.evaluate(Uuid::now_v7(), 50, None, sv.clone(), now),
            Decision::Issue { .. }
        ));

        assert!(matches!(
            coord.release(doc_id, lease_id),
            ReleaseResult::Accepted(c) if c == cut
        ));
        let Decision::Issue {
            lease_id: second, ..
        } = coord.evaluate(doc_id, 50, None, sv.clone(), now)
        else {
            panic!("should issue after release")
        };

        // Expired: reissued, and the old holder's answer is stale.
        let later = now + Duration::from_secs(61);
        let Decision::Issue {
            lease_id: third, ..
        } = coord.evaluate(doc_id, 50, None, sv.clone(), later)
        else {
            panic!("should issue after expiry")
        };
        assert!(matches!(
            coord.release(doc_id, second),
            ReleaseResult::Stale
        ));
        assert!(matches!(
            coord.release(doc_id, third),
            ReleaseResult::Accepted(_)
        ));
    }

    #[test]
    fn later_rollups_start_where_the_latest_ends() {
        let coord = RollupCoordinator::with_threshold_blobs(1);
        let doc_id = Uuid::now_v7();
        let latest = vv(&[(1, 40)]);
        let sv = vv(&[(1, 55), (2, 3)]);
        let Decision::Issue { cut, .. } =
            coord.evaluate(doc_id, 1, Some(latest.clone()), sv.clone(), Instant::now())
        else {
            panic!("should issue")
        };
        assert_eq!(cut.base_vv, Some(latest));
        assert_eq!(cut.up_to_vv, sv);
    }

    #[test]
    fn nothing_to_roll_up_is_a_skip() {
        let coord = RollupCoordinator::with_threshold_blobs(1);
        let now = Instant::now();
        // An empty doc.
        assert!(matches!(
            coord.evaluate(Uuid::now_v7(), 5, None, VvMap::new(), now),
            Decision::Skip
        ));
        // The latest rollup already ends at the server's vector.
        let sv = vv(&[(1, 9)]);
        assert!(matches!(
            coord.evaluate(Uuid::now_v7(), 5, Some(sv.clone()), sv, now),
            Decision::Skip
        ));
    }

    #[test]
    fn stale_releases_are_ignored() {
        let coord = RollupCoordinator::with_threshold_blobs(1);
        let doc_id = Uuid::now_v7();
        assert!(matches!(coord.release(doc_id, 100), ReleaseResult::Stale));
        let Decision::Issue { lease_id, .. } =
            coord.evaluate(doc_id, 1, None, vv(&[(1, 1)]), Instant::now())
        else {
            panic!("should issue")
        };
        assert!(matches!(
            coord.release(doc_id, lease_id + 1),
            ReleaseResult::Stale
        ));
        assert!(matches!(
            coord.release(doc_id, lease_id),
            ReleaseResult::Accepted(_)
        ));
    }
}
