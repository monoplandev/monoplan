//! Attachments on the engine loop (`spec/attachments.md` phase 4): the
//! host half in `monoplan_engine::files` against a real server. Attach,
//! open, remove (the loop's housekeeping destroys the blob once the
//! removal has synced), and the blob copy around a cross-doc move.

mod support;

use std::time::Duration;

use monoplan_api as api;
use monoplan_api::moves::ItemRef;
use monoplan_cli::daemon;
use monoplan_core::LIST_INBOX;
use monoplan_engine::files;
use monoplan_engine::host::{HostReply, HostRequest, LocalClient};
use monoplan_protocol::FilesListResponse;
use support::{TestServer, http, materialize_profile, reopen_profile, signup_account};

async fn listed(base: &str, token: &str, doc: &str) -> FilesListResponse {
    http()
        .get(format!("{base}/api/docs/{doc}/files"))
        .bearer_auth(token)
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap()
        .bytes()
        .await
        .map(|bytes| serde_json::from_slice(&bytes).unwrap())
        .unwrap()
}

async fn add_item(local: &LocalClient, workspace: Option<String>, text: &str) -> String {
    let text = text.to_string();
    local
        .call(workspace, move |cx| {
            Ok(api::items::add_items(cx, LIST_INBOX, &[text], false)?.remove(0))
        })
        .await
        .unwrap()
}

async fn files_of(local: &LocalClient, workspace: Option<String>, id: &str) -> Vec<String> {
    let id = id.to_string();
    local
        .call(workspace, move |cx| {
            Ok(api::items::item(cx, &id)?
                .files
                .into_iter()
                .map(|f| f.id)
                .collect())
        })
        .await
        .unwrap()
}

#[tokio::test]
async fn attach_open_remove_and_move_across_workspaces() {
    let server = TestServer::start().await;
    let signup = signup_account(&server, "files-a").await;
    let tmp = tempfile::tempdir().unwrap();
    let profile = materialize_profile(
        tmp.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;
    let mut handle = daemon::spawn(profile).await.unwrap();
    let local = handle.client.clone();
    let profile = reopen_profile(tmp.path());
    let home = signup.primary_doc_id.clone();
    let token = signup.device_token.clone();
    tokio::time::timeout(Duration::from_secs(5), async {
        while !handle.status.borrow().online {
            handle.status.changed().await.unwrap();
        }
    })
    .await
    .expect("daemon online");

    // Attach: the blob is on the server, the entry in the doc, named by
    // no item until some notes name it.
    let scratch = tempfile::tempdir().unwrap();
    let source = scratch.path().join("note.txt");
    let body = b"the plaintext of an attachment".to_vec();
    std::fs::write(&source, &body).unwrap();
    let item = add_item(&local, None, "with a file").await;
    let file_id = files::attach(
        &local,
        &profile,
        None,
        &source,
        " note\u{0}.txt ",
        "text/plain",
        Some((640, 480)),
    )
    .await
    .unwrap();
    assert!(files_of(&local, None, &item).await.is_empty());
    {
        let (item, insert) = (item.clone(), format!("[note.txt](file:{file_id})"));
        local
            .call(None, move |cx| {
                cx.doc
                    .apply_notes_delta(&item, &[monoplan_core::NotesDeltaOp::Insert { insert }])?;
                Ok(())
            })
            .await
            .unwrap();
    }
    assert_eq!(files_of(&local, None, &item).await, vec![file_id.clone()]);
    let info = {
        let item = item.clone();
        local
            .call(None, move |cx| api::items::item(cx, &item))
            .await
            .unwrap()
    };
    assert_eq!(info.files[0].name, "note.txt");
    assert_eq!(info.files[0].mime, "text/plain");
    assert_eq!(info.files[0].size, body.len() as u64);
    assert_eq!(
        info.files[0].width.zip(info.files[0].height),
        Some((640, 480))
    );
    let found = {
        let id = file_id.clone();
        local
            .call(None, move |cx| Ok(api::items::file(cx, &id)))
            .await
            .unwrap()
    };
    assert_eq!(found.as_ref(), Some(&info.files[0]));
    let rows = listed(&server.base, &token, &home).await.files;
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].id, file_id);
    // Sealed: nonce and tag on top of the plaintext.
    assert_eq!(rows[0].bytes, body.len() as u64 + 40);

    // Open: the plaintext comes back.
    let dest = scratch.path().join("opened");
    files::fetch(&local, &profile, None, file_id.clone(), &dest)
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), body);

    // Cross-doc move: the blob is copied first, the entry the notes
    // name travels with the item, and the source keeps its own.
    let work = match local
        .request(HostRequest::CreateWorkspace {
            name: "Work".into(),
        })
        .await
    {
        Ok(HostReply::WorkspaceCreated { doc_id, .. }) => doc_id,
        other => panic!("unexpected: {other:?}"),
    };
    let moving = ItemRef {
        workspace: None,
        id: item.clone(),
    };
    files::copy_for_move(&local, &profile, vec![moving.clone()], Some(work.clone()))
        .await
        .unwrap();
    {
        let work = work.clone();
        local
            .call(None, move |cx| {
                api::moves::move_item_across(cx, &moving, Some(&work), LIST_INBOX)
            })
            .await
            .unwrap();
    }
    assert_eq!(
        files_of(&local, Some(work.clone()), &item).await,
        vec![file_id.clone()]
    );
    let dest = scratch.path().join("opened-after-move");
    files::fetch(&local, &profile, Some(work.clone()), file_id.clone(), &dest)
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), body);
    let kept = {
        let id = file_id.clone();
        local
            .call(None, move |cx| Ok(api::items::file(cx, &id)))
            .await
            .unwrap()
    };
    assert!(kept.is_some(), "the source doc keeps the file");
    let dest = scratch.path().join("opened-at-source");
    files::fetch(&local, &profile, None, file_id.clone(), &dest)
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), body);
    let rows = listed(&server.base, &token, &home).await.files;
    assert!(rows.len() == 1 && rows[0].deleted_at.is_none());

    // Remove: permanent, and the server's row and bytes go once the
    // removal has synced, with the purge mark forgotten after.
    {
        let file_id = file_id.clone();
        local
            .call(Some(work.clone()), move |cx| {
                api::items::remove_file(cx, &file_id)
            })
            .await
            .unwrap();
    }
    assert!(files_of(&local, Some(work.clone()), &item).await.is_empty());
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if listed(&server.base, &token, &work).await.files.is_empty() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the removed blob is destroyed");
    assert!(
        files::fetch(&local, &profile, Some(work.clone()), file_id, &dest)
            .await
            .is_err()
    );

    handle.shutdown().await.unwrap();
}

/// A picture the notes draw is kept sealed on the device once fetched
/// (`spec/attachments.md` "Image cache"), read from there afterwards,
/// and dropped when its file is removed. A file that is no picture is
/// not drawn and not kept.
#[tokio::test]
async fn a_picture_is_cached_and_a_removed_one_leaves_the_cache() {
    use monoplan_engine::image_cache::ImageCache;

    let server = TestServer::start().await;
    let signup = signup_account(&server, "files-img").await;
    let tmp = tempfile::tempdir().unwrap();
    let profile = materialize_profile(
        tmp.path(),
        &server.base,
        &signup.account_id,
        &signup.primary_doc_id,
        &signup.device_id,
        &signup.device_token,
        &signup.dek,
        &signup.email,
        true,
    )
    .await;
    let mut handle = daemon::spawn(profile).await.unwrap();
    let local = handle.client.clone();
    let profile = reopen_profile(tmp.path());
    let home = signup.primary_doc_id.clone();
    let token = signup.device_token.clone();
    tokio::time::timeout(Duration::from_secs(5), async {
        while !handle.status.borrow().online {
            handle.status.changed().await.unwrap();
        }
    })
    .await
    .expect("daemon online");
    let cache = ImageCache::at(&profile.dir);

    let scratch = tempfile::tempdir().unwrap();
    let attach = |name: &'static str, body: Vec<u8>| {
        let path = scratch.path().join(name);
        std::fs::write(&path, body).unwrap();
        let (local, profile) = (local.clone(), reopen_profile(tmp.path()));
        async move {
            // Both say they are pictures; only the bytes are believed.
            files::attach(&local, &profile, None, &path, name, "image/png", None)
                .await
                .unwrap()
        }
    };
    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    png.extend_from_slice(b"the rest of a picture");
    let picture = attach("shot.png", png.clone()).await;
    let text = attach("not.png", b"<svg/>".to_vec()).await;

    // Not a picture by its bytes: not drawn, not kept.
    let drawn = files::fetch_image(&local, &profile, None, text.clone())
        .await
        .unwrap();
    assert_eq!(drawn, None);
    assert_eq!(cache.used(), 0);

    let drawn = files::fetch_image(&local, &profile, None, picture.clone())
        .await
        .unwrap();
    assert_eq!(drawn.as_deref(), Some(&png[..]));
    // Sealed, as the server holds it.
    assert_eq!(cache.used(), png.len() as u64 + 40);

    // With the server's copy gone the device still has it, to draw and
    // to save.
    http()
        .delete(format!("{}/api/docs/{home}/files/{picture}", server.base))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap();
    let again = files::fetch_image(&local, &profile, None, picture.clone())
        .await
        .unwrap();
    assert_eq!(again.as_deref(), Some(&png[..]));
    let dest = scratch.path().join("saved");
    files::fetch(&local, &profile, None, picture.clone(), &dest)
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), png);

    // Removed from the doc: it leaves the cache with the housekeeping.
    {
        let picture = picture.clone();
        local
            .call(None, move |cx| api::items::remove_file(cx, &picture))
            .await
            .unwrap();
    }
    tokio::time::timeout(Duration::from_secs(10), async {
        while cache.used() > 0 {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the removed picture leaves the cache");

    handle.shutdown().await.unwrap();
}
