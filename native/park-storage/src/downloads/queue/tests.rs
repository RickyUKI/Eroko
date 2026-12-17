use super::*;
use serde_json::json;

fn fixture(media: &str) -> (Connection, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Connection::open_in_memory().unwrap();
    db.execute_batch(crate::SCHEMA).unwrap();
    let tx = db.transaction().unwrap();
    enqueue_chapters(
        &tx,
        "demo",
        &json!({"source":"demo","id":"book"}),
        &[
            json!({"id":"a","title":"One"}),
            json!({"id":"b","title":"Two"}),
        ],
        dir.path(),
        media,
        None,
        1,
    )
    .unwrap();
    tx.commit().unwrap();
    (db, dir)
}
fn snapshot(db: &Connection) -> Value {
    task(db, "demo:book", "demo", "book").unwrap().1
}

#[test]
fn pause_resume_and_finish_are_checked_against_the_committed_task() -> Result<()> {
    let (mut db, _dir) = fixture("comic");
    let initial = plan(&db, "demo", "book")?;
    let path = with_chapter(
        &mut db,
        "demo",
        "book",
        "a",
        &initial.directory,
        None,
        |p| Ok(p.to_owned()),
    )?;
    assert!(path.is_dir());
    change_status(&mut db, "demo", "book", false)?;
    assert!(!record_failure(&mut db, "demo", "book", None)?);
    assert!(finish_chapter(&mut db, "demo", "book", "a", 10, None, None).is_err());
    let entries = [
        ("demo".to_owned(), "book".to_owned()),
        ("demo".into(), "missing".into()),
        ("demo".into(), "book".into()),
    ];
    assert_eq!(change_queue_batch(&mut db, &entries, true)?, entries[..1]);
    for _ in 0..2 {
        assert!(!finish_chapter(
            &mut db, "demo", "book", "a", 10, None, None
        )?);
    }
    assert_eq!(snapshot(&db)["bytes"], 10);
    assert_eq!(
        plan(&db, "demo", "book")?.chapters,
        vec![("b".into(), "Two".into())]
    );
    assert!(with_chapter::<()>(
        &mut db,
        "demo",
        "book",
        "a",
        &initial.directory,
        None,
        |_| unreachable!()
    )
    .is_err());
    assert!(finish_chapter(&mut db, "demo", "book", "b", 5, None, None)?);
    let data = snapshot(&db);
    assert_eq!(data["done"], 2);
    assert_eq!(data["bytes"], 15);
    assert_eq!(data["status"], 3);
    assert!(change_queue_batch(&mut db, &entries, true)?.is_empty());
    assert!(change_status(&mut db, "demo", "book", true).is_err());
    Ok(())
}

#[test]
fn partial_removal_recounts_remaining_items() -> Result<()> {
    let (mut db, _dir) = fixture("comic");
    finish_chapter(&mut db, "demo", "book", "a", 10, None, None)?;
    assert!(!delete(&mut db, "demo", "book", &["b".into()])?);
    let data = snapshot(&db);
    assert_eq!(data["total"], 1);
    assert_eq!(data["done"], 1);
    assert_eq!(data["status"], 3);
    Ok(())
}

#[test]
fn failed_selection_and_corrupt_video_map_cannot_publish_a_file() -> Result<()> {
    let (mut db, _dir) = fixture("video");
    let choice = json!({"episode":"a","quality":1080});
    choose_video_line(&mut db, "demo", "book", "a", choice.clone())?;
    let stale = json!({"episode":"a","quality":720});
    assert!(!record_failure(&mut db, "demo", "book", Some(&stale))?);
    assert!(video_pending(&db, "demo", "book", &choice)?);
    for file in ["", "../video.mp4", "/video.mp4"] {
        assert!(
            finish_chapter(&mut db, "demo", "book", "a", 4, Some(file), Some(&choice)).is_err()
        );
    }
    let mut malformed = snapshot(&db);
    malformed["videoFiles"] = "broken".into();
    db.execute("UPDATE download_tasks SET json=?", [malformed.to_string()])?;
    assert!(matches!(
        finish_chapter(
            &mut db,
            "demo",
            "book",
            "a",
            4,
            Some("a.mp4"),
            Some(&choice)
        ),
        Err(Error::Invalid)
    ));
    assert_eq!(snapshot(&db), malformed);
    Ok(())
}

#[test]
fn large_indexes_keep_original_order_and_ignore_duplicate_completed_ids() -> Result<()> {
    let chapters: Vec<_> = (0..10_000)
        .map(|n| json!({"id":n.to_string(),"title":"Demo"}))
        .collect();
    let mut ids: Vec<_> = (0..10_000).step_by(2).map(|n| n.to_string()).collect();
    ids.extend(["0".to_owned(), "removed".to_owned()]);
    let mut data = json!({"chapters":chapters,"completed":ids});
    assert!(!refresh_counts(&mut data)?);
    assert_eq!(data["done"], 5000);
    let complete = completed(&data)?;
    let left = pending(&data, &complete)?.collect::<Result<Vec<_>>>()?;
    assert_eq!(left.len(), 5000);
    assert_eq!(left[0].0, "1");
    assert_eq!(left.last().unwrap().0, "9999");
    Ok(())
}
