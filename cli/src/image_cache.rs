//! The device's cache of the pictures in the notes
//! (`spec/attachments.md` "Image cache"): each blob as the server sent
//! it, still sealed under its file key, in a directory of its own in
//! the profile, apart from the doc store. A file id never changes its
//! bytes, so nothing is ever refreshed; a blob only leaves:
//!
//!   - by the cap, least recently drawn first,
//!   - when its doc no longer has a live entry for it ([`retain`]), or
//!     the doc is closed on this device ([`remove_doc`]),
//!   - with the profile, on sign-out.
//!
//! The cap is a setting of the device's, kept here beside the blobs.
//! Every call is best effort: a cache that cannot be read or written is
//! a fetch from the server, never an error.
//!
//! [`retain`]: ImageCache::retain
//! [`remove_doc`]: ImageCache::remove_doc

use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use monoplan_core::DocId;

const DIR: &str = "image-cache";
const LIMIT_FILE: &str = "limit";
const MIB: u64 = 1024 * 1024;

/// The cap of a device that has set none.
pub const DEFAULT_LIMIT: u64 = 500 * MIB;

#[derive(Debug, Clone)]
pub struct ImageCache {
    dir: PathBuf,
}

/// An id that is safe as a file name. The core's own ids are hex; an
/// entry another member's client wrote may hold anything.
fn is_plain(file_id: &str) -> bool {
    !file_id.is_empty() && file_id.len() <= 64 && file_id.bytes().all(|b| b.is_ascii_alphanumeric())
}

struct Blob {
    path: PathBuf,
    bytes: u64,
    used: SystemTime,
}

impl ImageCache {
    pub fn at(profile_dir: &Path) -> Self {
        ImageCache {
            dir: profile_dir.join(DIR),
        }
    }

    /// The directory itself, for a host that marks it as not to be
    /// backed up.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    fn doc_dir(&self, doc: DocId) -> PathBuf {
        self.dir.join(doc.0.to_string())
    }

    fn path(&self, doc: DocId, file_id: &str) -> Option<PathBuf> {
        is_plain(file_id).then(|| self.doc_dir(doc).join(file_id))
    }

    /// The cap in bytes; 0 is off.
    pub fn limit(&self) -> u64 {
        fs::read_to_string(self.dir.join(LIMIT_FILE))
            .ok()
            .and_then(|text| text.trim().parse().ok())
            .unwrap_or(DEFAULT_LIMIT)
    }

    /// Set the cap, and bring what is held under it at once: 0 empties
    /// the cache and keeps it empty.
    pub fn set_limit(&self, bytes: u64) -> std::io::Result<()> {
        fs::create_dir_all(&self.dir)?;
        fs::write(self.dir.join(LIMIT_FILE), bytes.to_string())?;
        self.evict(bytes);
        Ok(())
    }

    /// The sealed blob, if it is held. Counts as a use.
    pub fn get(&self, doc: DocId, file_id: &str) -> Option<Vec<u8>> {
        let path = self.path(doc, file_id)?;
        let sealed = fs::read(&path).ok()?;
        if let Ok(file) = fs::File::options().write(true).open(&path) {
            let _ = file.set_modified(SystemTime::now());
        }
        Some(sealed)
    }

    /// Keep a sealed blob, and put out the least recently used ones
    /// over the cap. One that alone is over the cap is not kept.
    pub fn put(&self, doc: DocId, file_id: &str, sealed: &[u8]) {
        let limit = self.limit();
        let Some(path) = self.path(doc, file_id) else {
            return;
        };
        if sealed.len() as u64 > limit {
            return;
        }
        let dir = self.doc_dir(doc);
        // Whole or not at all: a reader never sees half a blob.
        let tmp = dir.join(format!(
            ".{file_id}.{}",
            hex::encode(monoplan_core::random_bytes::<4>())
        ));
        let written = fs::create_dir_all(&dir)
            .and_then(|()| fs::write(&tmp, sealed))
            .and_then(|()| fs::rename(&tmp, &path));
        if let Err(e) = written {
            tracing::warn!("image cache: {e}");
            let _ = fs::remove_file(&tmp);
            return;
        }
        self.evict(limit);
    }

    /// Drop one blob: it did not open, or its file is gone.
    pub fn remove(&self, doc: DocId, file_id: &str) {
        if let Some(path) = self.path(doc, file_id) {
            let _ = fs::remove_file(path);
        }
    }

    /// Drop a doc's blobs but those `live` says are still its files.
    pub fn retain(&self, doc: DocId, live: impl Fn(&str) -> bool) {
        let Ok(entries) = fs::read_dir(self.doc_dir(doc)) else {
            return;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let keep = name.to_str().is_some_and(|id| is_plain(id) && live(id));
            if !keep {
                let _ = fs::remove_file(entry.path());
            }
        }
    }

    /// The doc is closed on this device: nothing of it stays.
    pub fn remove_doc(&self, doc: DocId) {
        let _ = fs::remove_dir_all(self.doc_dir(doc));
    }

    /// Empty the cache. The cap stays as it is set.
    pub fn clear(&self) {
        self.evict(0);
    }

    /// The bytes held.
    pub fn used(&self) -> u64 {
        self.blobs().iter().map(|b| b.bytes).sum()
    }

    fn blobs(&self) -> Vec<Blob> {
        let mut out = Vec::new();
        let Ok(docs) = fs::read_dir(&self.dir) else {
            return out;
        };
        for doc in docs.flatten() {
            let Ok(files) = fs::read_dir(doc.path()) else {
                continue;
            };
            for file in files.flatten() {
                let Ok(meta) = file.metadata() else { continue };
                if meta.is_file() {
                    out.push(Blob {
                        path: file.path(),
                        bytes: meta.len(),
                        used: meta.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                    });
                }
            }
        }
        out
    }

    fn evict(&self, limit: u64) {
        let mut blobs = self.blobs();
        let mut total: u64 = blobs.iter().map(|b| b.bytes).sum();
        if total <= limit {
            return;
        }
        blobs.sort_by_key(|b| b.used);
        for blob in blobs {
            if total <= limit {
                break;
            }
            if fs::remove_file(&blob.path).is_ok() {
                total -= blob.bytes;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn doc(n: u128) -> DocId {
        DocId(uuid::Uuid::from_u128(n))
    }

    /// As if last drawn `secs` ago.
    fn age(cache: &ImageCache, doc: DocId, id: &str, secs: u64) {
        let file = fs::File::options()
            .write(true)
            .open(cache.path(doc, id).unwrap())
            .unwrap();
        file.set_modified(SystemTime::now() - Duration::from_secs(secs))
            .unwrap();
    }

    #[test]
    fn holds_a_blob_until_it_is_dropped() {
        let dir = tempfile::tempdir().unwrap();
        let cache = ImageCache::at(dir.path());
        assert_eq!(cache.get(doc(1), "aa"), None);
        cache.put(doc(1), "aa", b"sealed");
        assert_eq!(cache.get(doc(1), "aa").as_deref(), Some(&b"sealed"[..]));
        // Another doc's file of the same id is another blob.
        assert_eq!(cache.get(doc(2), "aa"), None);
        assert_eq!(cache.used(), 6);
        cache.remove(doc(1), "aa");
        assert_eq!(cache.get(doc(1), "aa"), None);
        assert_eq!(cache.used(), 0);
    }

    #[test]
    fn an_id_that_is_no_file_name_is_never_kept() {
        let dir = tempfile::tempdir().unwrap();
        let cache = ImageCache::at(dir.path());
        for id in ["../limit", "a/b", "", ".", &"a".repeat(65)] {
            cache.put(doc(1), id, b"x");
            assert_eq!(cache.get(doc(1), id), None, "{id}");
        }
        assert_eq!(cache.used(), 0);
        assert_eq!(cache.limit(), DEFAULT_LIMIT);
    }

    #[test]
    fn the_cap_puts_out_the_least_recently_used() {
        let dir = tempfile::tempdir().unwrap();
        let cache = ImageCache::at(dir.path());
        cache.set_limit(10).unwrap();
        cache.put(doc(1), "a", b"1234");
        cache.put(doc(1), "b", b"1234");
        age(&cache, doc(1), "a", 60);
        age(&cache, doc(1), "b", 30);
        // Drawn again: `b` is now the older.
        assert!(cache.get(doc(1), "a").is_some());
        cache.put(doc(2), "c", b"1234");
        assert!(cache.get(doc(1), "a").is_some());
        assert_eq!(cache.get(doc(1), "b"), None);
        assert!(cache.get(doc(2), "c").is_some());
        // One that alone is over the cap is not kept, and costs nothing.
        cache.put(doc(2), "big", &[0; 11]);
        assert_eq!(cache.get(doc(2), "big"), None);
        assert_eq!(cache.used(), 8);
    }

    #[test]
    fn a_lower_cap_takes_effect_at_once_and_zero_is_off() {
        let dir = tempfile::tempdir().unwrap();
        let cache = ImageCache::at(dir.path());
        cache.put(doc(1), "a", b"1234");
        cache.put(doc(1), "b", b"1234");
        age(&cache, doc(1), "a", 60);
        cache.set_limit(5).unwrap();
        assert_eq!(cache.limit(), 5);
        assert_eq!(cache.get(doc(1), "a"), None);
        assert!(cache.get(doc(1), "b").is_some());
        cache.set_limit(0).unwrap();
        assert_eq!(cache.used(), 0);
        cache.put(doc(1), "c", b"1");
        assert_eq!(cache.get(doc(1), "c"), None);
    }

    #[test]
    fn clear_keeps_the_cap() {
        let dir = tempfile::tempdir().unwrap();
        let cache = ImageCache::at(dir.path());
        cache.set_limit(100).unwrap();
        cache.put(doc(1), "a", b"1234");
        cache.clear();
        assert_eq!(cache.used(), 0);
        assert_eq!(cache.limit(), 100);
        cache.put(doc(1), "a", b"1234");
        assert_eq!(cache.used(), 4);
    }

    #[test]
    fn retain_and_remove_doc_drop_what_is_gone() {
        let dir = tempfile::tempdir().unwrap();
        let cache = ImageCache::at(dir.path());
        cache.put(doc(1), "keep", b"1");
        cache.put(doc(1), "gone", b"1");
        cache.put(doc(2), "other", b"1");
        cache.retain(doc(1), |id| id == "keep");
        assert!(cache.get(doc(1), "keep").is_some());
        assert_eq!(cache.get(doc(1), "gone"), None);
        assert!(cache.get(doc(2), "other").is_some());
        cache.remove_doc(doc(2));
        assert_eq!(cache.get(doc(2), "other"), None);
        assert_eq!(cache.used(), 1);
    }
}
