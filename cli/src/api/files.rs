//! Files: every attachment of every open workspace as one flat read,
//! and the rename of one (`spec/attachments.md` "Files page"). The
//! web's Files page rows (`js/web/src/filesPage.ts`), with their order
//! and its rules for a preview and for a name's suffix.

use serde::Serialize;

use super::{Ctx, doc_tag, items::ItemFile};
use crate::files::clean_file_name;

/// One row of the Files read: the file, the item it is on and that
/// item's workspace.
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
    pub item_id: String,
    /// The item's title; empty for an untitled one.
    pub item_text: String,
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

/// Every file of every open workspace's items, newest attached first
/// (ties by id, so the order is the same on every device). Binned
/// items' files are among them: they are still stored, and still count
/// against the quota.
pub fn files(cx: &Ctx) -> anyhow::Result<Vec<FileEntry>> {
    let mut rows: Vec<FileEntry> = Vec::new();
    for (tag, doc) in cx.sources() {
        let doc_id = doc_tag(tag).0;
        for item in doc.all_items() {
            for file in &item.files {
                let file = ItemFile::from(file);
                rows.push(FileEntry {
                    suffix: split_file_name(&file.name).1.to_string(),
                    previewable: previewable(&file),
                    file,
                    item_id: item.id.clone(),
                    item_text: item.text.clone(),
                    doc_id: doc_id.clone(),
                });
            }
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commands::focus::Lens;
    use monoplan_core::{Doc, LIST_INBOX};

    fn fid(n: u8) -> String {
        format!("{n:032x}")
    }

    fn attach(doc: &Doc, item: &str, id: &str, name: &str, mime: &str) {
        doc.attach_file(item, id, name, mime, 10, &[7u8; 32], None)
            .unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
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
    fn spans_docs_newest_first_with_binned_items_files() {
        let home = Doc::new().unwrap();
        let work = Doc::new().unwrap();
        let a = home.add_item(LIST_INBOX, "a").unwrap();
        let b = work.add_item(LIST_INBOX, "").unwrap();
        attach(&home, &a, &fid(1), "one.txt", "text/plain");
        attach(&work, &b, &fid(2), "two.PNG", "");
        attach(&home, &a, &fid(3), "three", "image/jpeg");
        work.set_item_binned(&b, true).unwrap();

        let lens = Lens::home(&home);
        let docs = [&home, &work];
        let cx = Ctx::bare(&home, &docs, &lens);
        let rows = files(&cx).unwrap();
        let ids: Vec<String> = rows.iter().map(|r| r.file.id.clone()).collect();
        assert_eq!(ids, [fid(3), fid(2), fid(1)]);
        assert_eq!(rows[1].item_id, b);
        assert_eq!(rows[1].item_text, "");
        assert_eq!(rows[1].suffix, ".PNG");
        let previews: Vec<bool> = rows.iter().map(|r| r.previewable).collect();
        assert_eq!(previews, [true, true, false]);
    }

    #[test]
    fn rename_keeps_the_suffix() {
        let home = Doc::new().unwrap();
        let a = home.add_item(LIST_INBOX, "a").unwrap();
        attach(&home, &a, &fid(1), "one.txt", "text/plain");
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
}
