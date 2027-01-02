//! Files: every attachment of every open workspace as one flat read,
//! and the rename of one (`spec/attachments.md` "Files page"). The
//! web's Files page rows (`js/web/src/filesPage.ts`), with their order
//! and its rules for a preview and for a name's suffix.

use std::collections::HashMap;

use monoplan_protocol::StorageResponse;
use serde::Serialize;

use super::{Ctx, doc_tag, items::ItemFile};

/// An item whose notes name a file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct FileUse {
    pub id: String,
    /// The item's title; empty for an untitled one.
    pub text: String,
}

/// One row of the Files read: the file, its workspace and the items
/// whose notes name it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct FileEntry {
    #[serde(flatten)]
    pub file: ItemFile,
    /// The name's suffix: its last dot and what follows, empty when it
    /// has none ([`split_file_name`]). A rename keeps it.
    pub suffix: String,
    /// Whether the file is worth fetching for a preview: attached as a
    /// picture, or named or typed as a kind that is drawn. What is
    /// drawn is still decided by its bytes.
    pub previewable: bool,
    /// The items of its workspace whose notes name it, binned ones
    /// included, in the workspace's item order. Empty for a file no
    /// item names (its item was deleted, or its line was): it is kept
    /// all the same, until it is deleted here.
    pub items: Vec<FileUse>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub doc_id: Option<String>,
}

/// A file's name as the part that can be renamed and its suffix (the
/// last dot and what follows, empty when there is none):
/// `clean_file_name`'s idea of an extension, so a leading dot or a long
/// tail is no suffix.
pub fn split_file_name(name: &str) -> (&str, &str) {
    match name.rfind('.') {
        Some(dot)
            if dot > 0 && dot < name.len() - 1 && name[dot..].encode_utf16().count() <= 16 =>
        {
            name.split_at(dot)
        }
        _ => (name, ""),
    }
}

fn previewable(file: &ItemFile) -> bool {
    if file.width.is_some_and(|w| w > 0) && file.height.is_some_and(|h| h > 0) {
        return true;
    }
    const KINDS: [&str; 5] = ["png", "jpeg", "jpg", "gif", "webp"];
    let mime = file.mime.to_ascii_lowercase();
    let typed = mime
        .strip_prefix("image/")
        .is_some_and(|kind| kind != "jpg" && KINDS.contains(&kind));
    let name = file.name.to_ascii_lowercase();
    let named = name
        .rsplit_once('.')
        .is_some_and(|(_, ext)| KINDS.contains(&ext));
    typed || named
}

/// Every file of every open workspace, newest attached first (ties by
/// id, so the order is the same on every device), whether or not an
/// item still names it: all are stored, and all count against the
/// quota.
pub fn files(cx: &Ctx) -> anyhow::Result<Vec<FileEntry>> {
    let mut rows: Vec<FileEntry> = Vec::new();
    for (tag, doc) in cx.sources() {
        let doc_id = doc_tag(tag).0;
        let mut uses: HashMap<String, Vec<FileUse>> = HashMap::new();
        for item in doc.all_items() {
            for id in monoplan_core::notes::files(&item.notes) {
                uses.entry(id).or_default().push(FileUse {
                    id: item.id.clone(),
                    text: item.text.clone(),
                });
            }
        }
        for file in doc.files() {
            let file = ItemFile::from(&file);
            rows.push(FileEntry {
                suffix: split_file_name(&file.name).1.to_string(),
                previewable: previewable(&file),
                items: uses.remove(&file.id).unwrap_or_default(),
                file,
                doc_id: doc_id.clone(),
            });
        }
    }
    rows.sort_by(|a, b| {
        b.file
            .created_at
            .cmp(&a.file.created_at)
            .then_with(|| a.file.id.cmp(&b.file.id))
    });
    Ok(rows)
}

/// Rename a file by the part of its name before the suffix, which is
/// kept: the name is `stem` cleaned as an attached name is, then the
/// suffix. One undo step. A stem that cleans to nothing, or to the one
/// the file has, changes nothing. The notes draw a file by its entry's
/// name, so they follow.
pub fn rename_file(cx: &Ctx, file_id: &str, stem: &str) -> anyhow::Result<()> {
    let Some(file) = cx.doc.file(file_id) else {
        anyhow::bail!("no such file: {file_id}");
    };
    let stem: String = stem.chars().filter(|c| !c.is_control()).collect();
    let stem = stem.trim();
    if stem.is_empty() {
        return Ok(());
    }
    let suffix = split_file_name(&file.name).1;
    let name = clean_file_name(&format!("{stem}{suffix}"));
    if name != file.name {
        cx.doc.rename_file(file_id, &name)?;
    }
    Ok(())
}

/// A name the core accepts for what the platform reported: control
/// characters out, trimmed, and cut to 255 bytes with the extension
/// kept. Empty comes back as `file`. The web's `cleanFileName`.
pub fn clean_file_name(raw: &str) -> String {
    const MAX: usize = monoplan_core::MAX_FILE_NAME_BYTES;
    let name: String = raw.chars().filter(|c| !c.is_control()).collect();
    let name = name.trim();
    if name.is_empty() {
        return "file".into();
    }
    if name.len() <= MAX {
        return name.to_string();
    }
    let ext = match name.rfind('.') {
        Some(dot) if dot > 0 && name[dot..].chars().count() <= 16 => &name[dot..],
        _ => "",
    };
    let mut stem: Vec<char> = name[..name.len() - ext.len()].chars().collect();
    loop {
        let cut: String = stem.iter().collect();
        let cut = cut.trim_end();
        if stem.len() <= 1 || cut.len() + ext.len() <= MAX {
            return format!("{cut}{ext}");
        }
        stem.pop();
    }
}

/// The account's attachment allowance and what each workspace it is in
/// has of it (`GET /api/account/storage`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct StorageUsage {
    /// Stored bytes over every workspace the account owns.
    pub used_bytes: u64,
    pub limit_bytes: u64,
    pub docs: Vec<DocStorage>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct DocStorage {
    pub doc_id: String,
    pub bytes: u64,
    /// The account owns it, so its files use the account's allowance.
    pub owner: bool,
    /// No file at all can be added: its owner's allowance is full.
    pub full: bool,
}

/// What sealing adds to a stored file.
const SEAL_OVERHEAD: u64 = 40;

impl StorageUsage {
    /// Whether a file of `size` bytes may go into `doc_id`, as far as
    /// this account can know: another owner's room is not told.
    pub fn fits(&self, doc_id: &str, size: u64) -> bool {
        match self.docs.iter().find(|d| d.doc_id == doc_id) {
            Some(d) if d.full => false,
            Some(d) if d.owner => {
                self.used_bytes.saturating_add(size + SEAL_OVERHEAD) <= self.limit_bytes
            }
            _ => true,
        }
    }
}

impl From<StorageResponse> for StorageUsage {
    fn from(r: StorageResponse) -> Self {
        StorageUsage {
            used_bytes: r.used_bytes,
            limit_bytes: r.limit_bytes,
            docs: r
                .docs
                .into_iter()
                .map(|d| DocStorage {
                    doc_id: d.doc_id,
                    bytes: d.bytes,
                    owner: d.owner,
                    full: d.full,
                })
                .collect(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::Lens;
    use monoplan_core::{Doc, LIST_INBOX};

    fn fid(n: u8) -> String {
        format!("{n:032x}")
    }

    fn attach(doc: &Doc, id: &str, name: &str, mime: &str) {
        doc.attach_file(id, name, mime, 10, &[7u8; 32], None)
            .unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
    }

    /// Have `item`'s notes name `file` and nothing else.
    fn name_in_notes(doc: &Doc, item: &str, file: &str) {
        let insert = format!("[f](file:{file})");
        doc.apply_notes_delta(item, &[monoplan_core::NotesDeltaOp::Insert { insert }])
            .unwrap();
    }

    #[test]
    fn splits_a_name_at_its_suffix() {
        assert_eq!(split_file_name("report.pdf"), ("report", ".pdf"));
        assert_eq!(split_file_name("a.tar.gz"), ("a.tar", ".gz"));
        assert_eq!(split_file_name(".profile"), (".profile", ""));
        assert_eq!(split_file_name("notes"), ("notes", ""));
        assert_eq!(split_file_name("ends."), ("ends.", ""));
        assert_eq!(
            split_file_name("v1.a-very-long-tail-indeed"),
            ("v1.a-very-long-tail-indeed", "")
        );
    }

    #[test]
    fn spans_docs_newest_first_with_the_items_that_name_each() {
        let home = Doc::new().unwrap();
        let work = Doc::new().unwrap();
        let a = home.add_item(LIST_INBOX, "a").unwrap();
        let a2 = home.add_item(LIST_INBOX, "a2").unwrap();
        let b = work.add_item(LIST_INBOX, "").unwrap();
        attach(&home, &fid(1), "one.txt", "text/plain");
        attach(&work, &fid(2), "two.PNG", "");
        attach(&home, &fid(3), "three", "image/jpeg");
        // One file named by two items, one by a binned item, one by none.
        name_in_notes(&home, &a, &fid(1));
        name_in_notes(&home, &a2, &fid(1));
        name_in_notes(&work, &b, &fid(2));
        work.set_item_binned(&b, true).unwrap();

        let lens = Lens::home(&home);
        let docs = [&home, &work];
        let cx = Ctx::bare(&home, &docs, &lens);
        let rows = files(&cx).unwrap();
        let ids: Vec<String> = rows.iter().map(|r| r.file.id.clone()).collect();
        assert_eq!(ids, [fid(3), fid(2), fid(1)]);
        assert!(rows[0].items.is_empty());
        assert_eq!(rows[1].items.len(), 1);
        assert_eq!(
            (rows[1].items[0].id.as_str(), rows[1].items[0].text.as_str()),
            (b.as_str(), "")
        );
        let mut named: Vec<&str> = rows[2].items.iter().map(|i| i.id.as_str()).collect();
        named.sort();
        let mut both = [a.as_str(), a2.as_str()];
        both.sort();
        assert_eq!(named, both);
        assert_eq!(rows[1].suffix, ".PNG");
        let previews: Vec<bool> = rows.iter().map(|r| r.previewable).collect();
        assert_eq!(previews, [true, true, false]);
    }

    #[test]
    fn rename_keeps_the_suffix() {
        let home = Doc::new().unwrap();
        attach(&home, &fid(1), "one.txt", "text/plain");
        let lens = Lens::home(&home);
        let docs = [&home];
        let cx = Ctx::bare(&home, &docs, &lens);

        rename_file(&cx, &fid(1), "  uno.md ").unwrap();
        assert_eq!(home.file(&fid(1)).unwrap().name, "uno.md.txt");
        // Nothing to call it: left as it is.
        rename_file(&cx, &fid(1), " \n ").unwrap();
        assert_eq!(home.file(&fid(1)).unwrap().name, "uno.md.txt");
        assert!(rename_file(&cx, &fid(9), "x").is_err());
    }

    #[test]
    fn clean_file_name_strips_trims_and_keeps_the_extension() {
        assert_eq!(clean_file_name("  a\u{0}b.txt \n"), "ab.txt");
        assert_eq!(clean_file_name("\u{7}"), "file");
        let long = format!("{}.pdf", "é".repeat(200));
        let cut = clean_file_name(&long);
        assert!(cut.len() <= 255, "{}", cut.len());
        assert!(cut.ends_with(".pdf"));
        assert!(cut.starts_with('é'));
        // No extension worth keeping: cut on a character boundary.
        let cut = clean_file_name(&"é".repeat(200));
        assert_eq!(cut.len(), 254);
    }

    #[test]
    fn a_file_fits_by_the_owners_room() {
        let doc = |doc_id: &str, owner, full| DocStorage {
            doc_id: doc_id.into(),
            bytes: 0,
            owner,
            full,
        };
        let usage = StorageUsage {
            used_bytes: 100,
            limit_bytes: 200,
            docs: vec![
                doc("own", true, false),
                doc("open", false, false),
                doc("full", false, true),
            ],
        };
        // 40 bytes of sealing are stored too.
        assert!(usage.fits("own", 60));
        assert!(!usage.fits("own", 61));
        // Someone else's room is not known, only whether there is any.
        assert!(usage.fits("open", 5000));
        assert!(!usage.fits("full", 1));
        assert!(usage.fits("unlisted", 5000));
    }
}
