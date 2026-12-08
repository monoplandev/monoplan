//! WAL/VV-separation integration tests against real sqlite files
//! (`spec/vv-wal-separation.md`). These cover the storage half of the
//! spec's test list: bounded offline WALs (1), exact restart from
//! snapshot + WAL (2), survival of everything else across snapshot
//! folds and reopens (8/9's observable contract — mid-transaction crash
//! atomicity itself is sqlite's guarantee, exercised here as
//! "reopening at any operation boundary yields a consistent state"),
//! and the fork-check chain (`spec/vv-sync-plan.md` "Device store"):
//! the head and the value at every batch end, written with the batch.

use monoplan_core::{
    BootMeta, ChainHead, Dek, Doc, DocId, LocalSeq, LocalStorage, Replica, boot_doc,
};
use monoplan_protocol::{Chain, EncryptedBlob};
use monoplan_storage_sqlite::SqliteStorage;
use uuid::Uuid;

fn doc_id() -> DocId {
    DocId(Uuid::from_u128(0xA1D0))
}

fn blob(byte: u8) -> EncryptedBlob {
    EncryptedBlob {
        nonce: vec![byte; 24],
        ciphertext: vec![byte; 32],
    }
}

fn head(end: i32, byte: u8) -> ChainHead {
    ChainHead {
        end,
        chain: Chain([byte; 16]),
    }
}

fn replica_over(storage: SqliteStorage, dek: Dek, doc: Doc, meta: &BootMeta) -> Replica {
    let mut eng = Replica::new(doc, doc_id(), dek, Box::new(storage));
    eng.seed_boot(meta);
    eng
}

/// Spec tests 1 + 2: thousands of offline mutations with the CLI's
/// threshold policy keep the WAL bounded, and a restart from snapshot +
/// WAL reconstructs the exact doc state.
#[test]
fn offline_mutations_stay_bounded_and_restart_exactly() {
    const MUTATIONS: usize = 1_000;
    const MAX_ROWS: u64 = 100;
    const MAX_BYTES: u64 = 4 * 1024 * 1024;

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("wal.sqlite");
    let dek = Dek::generate();

    let fingerprint = {
        let storage = SqliteStorage::open(&path).unwrap();
        let mut eng = replica_over(
            storage.clone(),
            dek.clone(),
            Doc::new().unwrap(),
            &BootMeta::default(),
        );
        for i in 0..MUTATIONS {
            eng.doc_mut()
                .add_item("inbox", &format!("offline item {i}"))
                .unwrap();
            // The CLI's per-command rhythm: capture, then evaluate the
            // fold threshold.
            eng.capture_local_ops().unwrap();
            eng.snapshot_if_wal_exceeds(MAX_ROWS, MAX_BYTES).unwrap();
            assert!(
                eng.wal_rows() < MAX_ROWS,
                "WAL must stay bounded (rows = {} at i = {i})",
                eng.wal_rows()
            );
        }
        // Storage agrees with the replica's in-memory stats.
        let boot = storage.boot(doc_id()).unwrap();
        assert!(
            (boot.replay.len() as u64) < MAX_ROWS,
            "persisted WAL rows = {}",
            boot.replay.len()
        );
        assert!(
            boot.snapshot.is_some(),
            "periodic folding produced a snapshot"
        );
        eng.doc().fingerprint()
    };

    // "Restart": fresh connection over the same file, full boot replay.
    let storage = SqliteStorage::open(&path).unwrap();
    let (doc, meta) = boot_doc(&storage, &dek, doc_id(), None).unwrap();
    assert_eq!(doc.fingerprint(), fingerprint, "exact state after restart");
    assert!(
        !doc.has_uncaptured_ops(),
        "boot replay covers the capture cursor"
    );
    assert_eq!(doc.items_in_list("inbox", false).len(), MUTATIONS);
    // Nothing synced in this scenario, so everything still derives as
    // unsent from the (empty) server_known_vv.
    assert!(meta.server_known_vv.is_empty());
}

/// Spec test 9's observable contract: after a snapshot fold commits,
/// rows past the cutoff survive a reopen, and so does everything that
/// is not a WAL row (what the server is believed to hold, the chain
/// head, the chain value at every batch end); rows at or below the
/// cutoff are gone.
#[test]
fn snapshot_fold_preserves_tail_sync_state_and_chain_across_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("fold.sqlite");
    {
        let storage = SqliteStorage::open(&path).unwrap();
        storage
            .append_local_wal(doc_id(), blob(1), head(3, 1))
            .unwrap();
        storage
            .append_local_wal(doc_id(), blob(2), head(8, 2))
            .unwrap();
        storage
            .write_sync_state(doc_id(), b"known-bytes", b"seen-bytes")
            .unwrap();
        // Fold through row 1 only — row 2 is the surviving tail.
        storage
            .write_snapshot(doc_id(), LocalSeq(1), blob(0xFF))
            .unwrap();
    } // drop = "crash after the fold committed"

    let storage = SqliteStorage::open(&path).unwrap();
    let boot = storage.boot(doc_id()).unwrap();
    let snap = boot.snapshot.expect("snapshot survived");
    assert_eq!(snap.up_to_local_seq, LocalSeq(2), "high-water, not cutoff");
    assert_eq!(boot.replay.len(), 1, "tail row survived the fold");
    assert_eq!(boot.replay[0].local_seq, LocalSeq(2));
    assert_eq!(boot.last_local_seq, LocalSeq(2));
    assert_eq!(boot.server_known_vv, b"known-bytes");
    assert_eq!(boot.peer_chains, b"seen-bytes");
    assert_eq!(boot.chain_head, head(8, 2));
    // The value at the end of the folded batch is still there.
    assert_eq!(storage.chain_at(doc_id(), 3).unwrap(), Some(Chain([1; 16])));
    assert_eq!(storage.chain_at(doc_id(), 8).unwrap(), Some(Chain([2; 16])));
    assert_eq!(storage.chain_at(doc_id(), 5).unwrap(), None);

    // Post-prune appends stay monotonic past the pruned max.
    let next = storage
        .append_local_wal(doc_id(), blob(3), head(9, 3))
        .unwrap();
    assert_eq!(next, LocalSeq(3));
}

/// Spec test 8's observable contract: `write_snapshot` is one sqlite
/// transaction, so a failure before commit leaves the previous
/// snapshot + full WAL untouched. Simulated at the API boundary: state
/// before the fold is fully recoverable from a parallel connection.
#[test]
fn state_before_fold_is_consistent_from_a_second_connection() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("prefold.sqlite");
    let storage = SqliteStorage::open(&path).unwrap();
    storage
        .append_local_wal(doc_id(), blob(1), head(1, 1))
        .unwrap();
    storage
        .write_snapshot(doc_id(), LocalSeq(1), blob(0xAA))
        .unwrap();
    storage
        .append_local_wal(doc_id(), blob(2), head(2, 2))
        .unwrap();

    // A second connection (≙ the post-crash process) sees exactly the
    // old snapshot + the surviving tail.
    let reopened = SqliteStorage::open(&path).unwrap();
    let boot = reopened.boot(doc_id()).unwrap();
    assert_eq!(boot.snapshot.unwrap().payload, blob(0xAA));
    assert_eq!(boot.replay.len(), 1);
    assert_eq!(boot.replay[0].payload, blob(2));
}

/// A fresh doc stands at the empty chain; remote rows share the WAL
/// and its counter and leave the chain alone; adopting a head sets it
/// and records its value in one write.
#[test]
fn the_chain_moves_only_with_own_batches_and_adoption() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("chain.sqlite");
    let storage = SqliteStorage::open(&path).unwrap();

    let boot = storage.boot(doc_id()).unwrap();
    assert_eq!(boot.chain_head, ChainHead::default());
    assert_eq!(boot.chain_head.chain, Chain::EMPTY);
    assert!(boot.server_known_vv.is_empty() && boot.peer_chains.is_empty());

    assert_eq!(
        storage.append_remote_wal(doc_id(), blob(1)).unwrap(),
        LocalSeq(1)
    );
    assert_eq!(storage.boot(doc_id()).unwrap().chain_head.end, 0);
    assert_eq!(
        storage
            .append_local_wal(doc_id(), blob(2), head(4, 0xA))
            .unwrap(),
        LocalSeq(2)
    );
    // A duplicate remote blob is a second row: the replica appends only
    // what brought something new, the store does not judge.
    assert_eq!(
        storage.append_remote_wal(doc_id(), blob(1)).unwrap(),
        LocalSeq(3)
    );
    let boot = storage.boot(doc_id()).unwrap();
    assert_eq!(boot.replay.len(), 3);
    assert_eq!(boot.chain_head, head(4, 0xA));

    storage.adopt_chain(doc_id(), head(9, 0xB)).unwrap();
    let reopened = SqliteStorage::open(&path).unwrap();
    assert_eq!(reopened.boot(doc_id()).unwrap().chain_head, head(9, 0xB));
    assert_eq!(
        reopened.chain_at(doc_id(), 4).unwrap(),
        Some(Chain([0xA; 16]))
    );
    assert_eq!(
        reopened.chain_at(doc_id(), 9).unwrap(),
        Some(Chain([0xB; 16]))
    );
}

/// The replica's own captures drive the chain through a real file: one
/// value per batch, the head the latest, all of it back after a reopen.
#[test]
fn captures_advance_the_stored_chain_and_a_restart_resumes_it() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("capture.sqlite");
    let dek = Dek::generate();
    const PEER: u64 = 7;

    let first = {
        let storage = SqliteStorage::open(&path).unwrap();
        let mut eng = replica_over(
            storage.clone(),
            dek.clone(),
            Doc::new_with_peer(PEER).unwrap(),
            &BootMeta::default(),
        );
        eng.doc_mut().add_item("inbox", "one").unwrap();
        eng.capture_local_ops().unwrap();
        let head = storage.boot(doc_id()).unwrap().chain_head;
        assert_eq!(head.end, eng.doc().oplog_vv().get(&PEER).copied().unwrap());
        assert_ne!(head.chain, Chain::EMPTY);
        head
    };

    let storage = SqliteStorage::open(&path).unwrap();
    let (doc, meta) = boot_doc(&storage, &dek, doc_id(), Some(PEER)).unwrap();
    assert_eq!(meta.chain_head, first);
    assert!(!doc.has_uncaptured_ops());
    let mut eng = replica_over(storage.clone(), dek, doc, &meta);
    eng.doc_mut().add_item("inbox", "two").unwrap();
    eng.capture_local_ops().unwrap();
    let second = storage.boot(doc_id()).unwrap().chain_head;
    assert!(second.end > first.end);
    assert_ne!(second.chain, first.chain);
    assert_eq!(
        storage.chain_at(doc_id(), first.end).unwrap(),
        Some(first.chain)
    );
    assert_eq!(
        storage.chain_at(doc_id(), second.end).unwrap(),
        Some(second.chain)
    );
}

/// spec/peer-id-plan.md: a doc booted with its stored peer id resumes
/// that peer's counter from replayed history, so sequential invocations
/// leave exactly one peer entry in the version vector instead of one
/// per invocation.
#[test]
fn leased_peer_is_stable_across_restarts() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("peer.sqlite");
    let dek = Dek::generate();
    const PEER: u64 = 42;

    // Invocation 1: fresh profile, seeded doc, one mutation, persisted.
    let counter_first = {
        let storage = SqliteStorage::open(&path).unwrap();
        let mut eng = replica_over(
            storage,
            dek.clone(),
            Doc::new_with_peer(PEER).unwrap(),
            &BootMeta::default(),
        );
        eng.doc_mut().add_item("inbox", "first run").unwrap();
        eng.capture_local_ops().unwrap();
        eng.doc().oplog_vv().get(&PEER).copied().unwrap()
    };
    assert!(counter_first > 0);

    // Invocation 2: boot from storage under the same peer, mutate again.
    let storage = SqliteStorage::open(&path).unwrap();
    let (doc, meta) = boot_doc(&storage, &dek, doc_id(), Some(PEER)).unwrap();
    assert_eq!(doc.peer_id(), PEER);
    let mut eng = replica_over(storage, dek, doc, &meta);
    eng.doc_mut().add_item("inbox", "second run").unwrap();
    eng.capture_local_ops().unwrap();
    let vv = eng.doc().oplog_vv();
    assert!(
        vv.get(&PEER).copied().unwrap() > counter_first,
        "counter resumes past replayed history, never rewinds"
    );
    assert_eq!(
        vv.iter().count(),
        1,
        "sequential invocations add no new peers"
    );
}
