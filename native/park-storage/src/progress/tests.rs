use super::*;
use std::cell::Cell;

fn key() -> ChapterKey {
    ChapterKey {
        source: "demo".into(),
        work_id: "book".into(),
        chapter_id: "part".into(),
    }
}

fn page(page_index: i64, updated_ms: i64) -> PageTurn {
    PageTurn {
        key: key(),
        page_index,
        page_count: 4,
        updated_ms,
        history_chapter_id: Some("part".into()),
        chapter_title: Some("Chapter".into()),
    }
}

fn media(seconds: i64, duration_seconds: Option<i64>, updated_ms: i64) -> MediaPosition {
    MediaPosition {
        key: key(),
        chapter_title: "Track".into(),
        seconds,
        duration_seconds,
        updated_ms,
    }
}

fn ledger(with_work: bool) -> Ledger {
    let db = Connection::open_in_memory().unwrap();
    db.execute_batch(crate::SCHEMA).unwrap();
    if with_work {
        db.execute("INSERT INTO works(source,id) VALUES('demo','book')", [])
            .unwrap();
    }
    Ledger::new(db).unwrap()
}

fn assert_empty(store: &Ledger) {
    let snapshot = store.snapshot(&|| false).unwrap();
    assert_eq!(snapshot.revision, 0);
    assert!(snapshot.chapters.is_empty());
    let count: i64 = store
        .lock()
        .unwrap()
        .query_row("SELECT count(*) FROM history", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn rejects_bad_checkpoints_before_authorizing() {
    let store = ledger(false);
    for turn in [
        page(4, 1),
        page(-1, 0),
        page(0, -1),
        PageTurn {
            page_count: 0,
            ..page(0, 1)
        },
    ] {
        assert!(matches!(
            store.turn_page(turn, &|| false),
            Err(Error::InvalidProgress)
        ));
    }
    for position in [
        media(-1, None, 1),
        media(1, Some(-1), 0),
        media(1, None, -1),
    ] {
        assert!(matches!(
            store.save_position(position, &|| false),
            Err(Error::InvalidProgress)
        ));
    }
    assert!(matches!(
        store.set_reader_mode(&key(), Some(3)),
        Err(Error::InvalidProgress)
    ));
    assert!(matches!(
        store.turn_page(page(1, 1), &|| false),
        Err(Error::MissingWork)
    ));
    assert_empty(&store);
}

#[test]
fn first_completion_is_sticky_and_retries_emit_no_event() -> Result<()> {
    let store = ledger(true);
    let write = |index, at| store.turn_page_with_read_event(page(index, at), &|| false);
    assert!(!write(0, 0)?.1);
    let (chapter, first) = write(3, 5)?;
    assert!(first && chapter.read);
    assert_eq!(write(3, 5)?, (chapter, false));
    assert!(matches!(write(1, 5), Err(Error::Conflict)));
    assert!(matches!(write(3, 4), Err(Error::Conflict)));
    assert!(write(0, 6)?.0.read);
    let (chapter, first) = write(3, 7)?;
    assert!(!first);
    assert_eq!(chapter.date_read_ms, Some(5));
    assert_eq!(store.snapshot(&|| false)?.revision, 4);
    Ok(())
}

#[test]
fn independent_clocks_share_history_and_completion() -> Result<()> {
    let store = ledger(true);
    store.turn_page(page(2, 100), &|| false)?;
    let save = |sec, duration, at| store.save_position(media(sec, duration, at), &|| false);
    let start = save(3, Some(10), 30)?;
    assert_eq!(save(3, None, 30)?, start);
    assert!(matches!(save(3, Some(9), 30), Err(Error::Conflict)));
    assert!(matches!(save(4, Some(10), 29), Err(Error::Conflict)));
    assert_eq!(save(5, None, 31)?.duration_seconds, 10);
    let history: (i64, i64, Option<i64>) =
        store
            .lock()?
            .query_row("SELECT time,page,position FROM history", [], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })?;
    assert_eq!(history, (100, 2, None));
    let finish = save(11, Some(10), 120)?;
    assert_eq!(finish.page_updated_ms, Some(100));
    assert!(finish.read);
    let (chapter, event) = store.turn_page_with_read_event(page(3, 110), &|| false)?;
    assert!(!event);
    assert_eq!(chapter.date_read_ms, Some(120));
    assert_eq!(chapter.position_updated_ms, Some(120));
    assert_eq!(store.snapshot(&|| false)?.revision, 5);
    Ok(())
}

#[test]
fn media_fills_empty_history_without_reordering_it() -> Result<()> {
    let store = ledger(true);
    store.lock()?.execute(
        "INSERT INTO history(source,work_id,time) VALUES('demo','book',400)",
        [],
    )?;
    store.save_position(media(9, None, 50), &|| false)?;
    let history: (i64, String, i64) =
        store
            .lock()?
            .query_row("SELECT time,chapter_id,position FROM history", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })?;
    assert_eq!(history, (400, "part".into(), 9));
    Ok(())
}

#[test]
fn parent_download_authorizes_child_only_for_same_work_and_source() -> Result<()> {
    let store = ledger(false);
    let origin = ChapterKey {
        chapter_id: "bundle".into(),
        ..key()
    };
    let save = |parent| store.save_position_with_origin(media(1, None, 1), parent, &|| false);
    let task = |deleting: Option<Vec<&str>>| -> Result<()> {
        let json = serde_json::json!({"item":{"source":"demo","id":"book","title":"Book"}, "completed":["bundle"], "deletingChapters":deleting});
        store.lock()?.execute(
            "INSERT OR REPLACE INTO download_tasks VALUES('demo:book','demo',?,'',1)",
            [json.to_string()],
        )?;
        Ok(())
    };
    for deleting in [vec![], vec!["bundle"]] {
        task(Some(deleting))?;
        assert!(matches!(save(Some(&origin)), Err(Error::MissingWork)));
    }
    task(None)?;
    assert!(matches!(save(None), Err(Error::MissingWork)));
    assert_eq!(save(Some(&origin))?.key, key());
    for wrong in [
        ChapterKey {
            work_id: "x".into(),
            ..origin.clone()
        },
        ChapterKey {
            source: "x".into(),
            ..origin.clone()
        },
    ] {
        assert!(matches!(
            store.save_position_with_origin(media(1, None, 1), Some(&wrong), &|| false),
            Err(Error::InvalidProgress)
        ));
    }
    assert!(store.read(origin)?.is_none());
    let id: String = store
        .lock()?
        .query_row("SELECT chapter_id FROM history", [], |r| r.get(0))?;
    assert_eq!(id, "part");
    Ok(())
}

#[test]
fn cancellation_and_failed_insert_roll_back_all_tables_and_revision() -> Result<()> {
    let store = ledger(true);
    let calls = Cell::new(0);
    let cancelled = || {
        calls.set(calls.get() + 1);
        calls.get() == 3
    };
    assert!(matches!(
        store.turn_page(page(3, 1), &cancelled),
        Err(Error::Cancelled)
    ));
    assert_empty(&store);
    store.lock()?.execute_batch("CREATE TRIGGER deny BEFORE INSERT ON park_progress_events BEGIN SELECT RAISE(ABORT,'fail'); END;")?;
    assert!(matches!(
        store.save_position(media(2, Some(2), 3), &|| false),
        Err(Error::Database(_))
    ));
    assert_empty(&store);
    store.lock()?.execute_batch("DROP TRIGGER deny")?;
    let written = store.save_position(media(2, Some(2), 3), &|| false)?;
    let Changes::Events { revision, items } = store.changes_since(0)? else {
        panic!()
    };
    assert_eq!(revision, 1);
    assert_eq!(items[0].chapter, written);
    Ok(())
}

#[test]
fn retention_and_incomplete_streams_require_a_snapshot() -> Result<()> {
    let store = ledger(true);
    for at in 1..=258 {
        store.turn_page(page(at % 4, at), &|| false)?;
    }
    for token in [-1, 0, 1, 259] {
        assert!(matches!(
            store.changes_since(token)?,
            Changes::SnapshotRequired { revision: 258 }
        ));
    }
    let Changes::Events { revision, items } = store.changes_since(2)? else {
        panic!()
    };
    assert_eq!(revision, 258);
    assert_eq!(items.len(), 256);
    for (expected, event) in (3..=258).zip(items) {
        assert_eq!(event.revision, expected);
        assert_eq!(event.chapter.page_updated_ms, Some(expected));
    }
    assert!(matches!(store.changes_since(258)?, Changes::Events{items,..} if items.is_empty()));
    store
        .lock()?
        .execute("DELETE FROM park_progress_events WHERE revision=255", [])?;
    assert!(matches!(
        store.changes_since(253)?,
        Changes::SnapshotRequired { revision: 258 }
    ));
    store.lock()?.execute(
        "UPDATE park_progress_events SET payload='null' WHERE revision=257",
        [],
    )?;
    assert!(matches!(
        store.changes_since(255)?,
        Changes::SnapshotRequired { revision: 258 }
    ));
    store.lock()?.execute(
        "UPDATE park_progress_events SET payload='{' WHERE revision=258",
        [],
    )?;
    assert!(matches!(
        store.changes_since(257),
        Err(Error::CorruptDatabase)
    ));
    Ok(())
}

#[test]
fn concurrent_retries_finish_once() -> Result<()> {
    let store = ledger(true);
    let workers = std::sync::Barrier::new(8);
    let finished = std::thread::scope(|scope| {
        let attempts: Vec<_> = (0..8)
            .map(|_| {
                scope.spawn(|| {
                    workers.wait();
                    store
                        .turn_page_with_read_event(page(3, 5), &|| false)
                        .unwrap()
                        .1
                })
            })
            .collect();
        attempts
            .into_iter()
            .map(|attempt| attempt.join().unwrap())
            .filter(|finish| *finish)
            .count()
    });
    assert_eq!(finished, 1);
    assert_eq!(store.snapshot(&|| false)?.revision, 1);
    Ok(())
}

#[test]
fn snapshot_is_ordered_and_recoverable_after_cancel() -> Result<()> {
    let store = ledger(true);
    for id in ["b", "a", "c"] {
        let mut turn = page(1, 1);
        turn.key.chapter_id = id.into();
        store.turn_page(turn, &|| false)?;
    }
    let calls = Cell::new(0);
    let cancel = || {
        calls.set(calls.get() + 1);
        calls.get() >= 3
    };
    assert!(matches!(store.snapshot(&cancel), Err(Error::Cancelled)));
    let snapshot = store.snapshot(&|| false)?;
    assert_eq!(snapshot.revision, 3);
    assert_eq!(
        snapshot
            .chapters
            .iter()
            .map(|c| c.key.chapter_id.as_str())
            .collect::<Vec<_>>(),
        ["a", "b", "c"]
    );
    Ok(())
}

#[test]
fn caller_owned_transaction_controls_event_visibility() -> Result<()> {
    let store = ledger(true);
    let original = store.turn_page(page(0, 1), &|| false)?;
    {
        let mut db = store.lock()?;
        let tx = db.transaction()?;
        tx.execute("UPDATE chapters SET last_page=2", [])?;
        let proposed = record_chapter(&tx, &LIBRARY, &key())?;
        assert_eq!(proposed.page_index, 2);
        assert_eq!(revision(&tx)?, 2);
        tx.rollback()?;
    }
    assert_eq!(store.read(key())?, Some(original));
    assert_eq!(store.snapshot(&|| false)?.revision, 1);
    Ok(())
}
