use super::*;

fn setup(source: &str) -> (Connection, Vec<Target>) {
    let mut db = Connection::open_in_memory().unwrap();
    db.execute_batch(crate::SCHEMA).unwrap();
    for name in ["first_channel", "second_channel"] {
        save_target(&mut db, None, source, "posts", name, name, 1).unwrap();
    }
    let subscriptions = targets(&db).unwrap();
    for target in &subscriptions {
        record(&mut db, target, "post", "1");
    }
    assert!(event_page(&db, None, "", 10).unwrap().is_empty());
    (db, subscriptions)
}

fn record(db: &mut Connection, target: &Target, kind: &str, id: &str) {
    let lease = acquire(db, &target.id, 10, true).unwrap().unwrap();
    let mut check = begin(db, &target.id, &lease, "fixture").unwrap();
    check.progress.items.push(Item {
        id: id.into(),
        title: target.target.clone(),
        kind: kind.into(),
        work_id: String::new(),
        chapter_id: String::new(),
    });
    assert!(commit(db, target, &lease, check, true, 11, 6).unwrap());
}

#[test]
fn duplicate_insert_keeps_options_history_and_active_lease() {
    let (mut db, accounts) = setup("x");
    let [active, paused] = &accounts[..] else {
        panic!("expected two accounts");
    };
    set_target_option(&mut db, &paused.id, Some(false), None).unwrap();
    set_target_option(&mut db, &active.id, None, Some(false)).unwrap();
    record(&mut db, active, "post", "2");
    let lease = acquire(&db, &active.id, 12, true).unwrap().unwrap();
    let before = db.total_changes();
    for account in &accounts {
        assert!(!insert_target(&mut db, "x", "posts", &account.target, "new", 20).unwrap());
    }
    assert_eq!(db.total_changes(), before);
    let check = begin(&mut db, &active.id, &lease, "fixture").unwrap();
    assert!(check.baseline && check.seen.contains("2"));
}

#[test]
fn insert_scopes_identity_by_source_and_dimension_and_preserves_host_upserts() {
    let mut db = Connection::open_in_memory().unwrap();
    db.execute_batch(crate::SCHEMA).unwrap();
    for (source, dimension) in [("x", "posts"), ("x", "filter"), ("telegram", "posts")] {
        assert!(insert_target(&mut db, source, dimension, "example", "first", 1).unwrap());
    }
    assert!(save_target(&mut db, None, "x", "posts", "example", "updated", 2).unwrap());
    let rows = target_view(&db).unwrap();
    assert_eq!(rows.len(), 3);
    assert_eq!(rows.iter().filter(|r| r["label"] == "updated").count(), 1);
}

#[test]
fn telegram_post_numbers_are_local_to_each_channel() {
    let (mut db, channels) = setup("telegram");
    for target in &channels {
        record(&mut db, target, "post", "42");
        record(&mut db, target, "post", "42");
    }
    let events = event_page(&db, None, "", 10).unwrap();
    assert_eq!(events.len(), 2);
    for target in &channels {
        let event = events.iter().find(|e| e["title"] == target.target).unwrap();
        assert_eq!(event["route"]["id"], "42");
        let owner: String = db
            .query_row(
                "SELECT identity FROM subscription_event_targets WHERE event_key=?",
                [event["key"].as_str().unwrap()],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(owner, target.id);
    }
}

#[test]
fn existing_telegram_event_and_seen_ids_survive_a_new_channel_update() {
    let (mut db, channels) = setup("telegram");
    // The first channel already saw post 1, with a stored pre-upgrade event.
    db.execute(
        "INSERT INTO subscription_events(event_key,source,content_id,identity,title,route,created_at,notification_id)
         VALUES('old-key','telegram','1',?,'existing',?,1,1)",
        params![channels[0].id, r#"{"id":"1","kind":"post"}"#],
    )
    .unwrap();
    record(&mut db, &channels[0], "post", "1");
    record(&mut db, &channels[1], "post", "2");
    let events = event_page(&db, None, "", 10).unwrap();
    assert_eq!(events.len(), 2);
    assert_eq!(events[0]["route"]["id"], "2");
    assert_eq!(events[1]["key"], "old-key");
    assert_eq!(events[1]["route"]["id"], "1");
}

#[test]
fn other_sources_and_non_posts_keep_the_original_event_key() {
    for (source, kind) in [("another", "post"), ("telegram", "work")] {
        let (mut db, targets) = setup(source);
        for target in &targets {
            record(&mut db, target, kind, "42");
        }
        let events = event_page(&db, None, "", 10).unwrap();
        let key = Sha256::digest(serde_json::to_vec(&[source, kind, "42"]).unwrap());
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["key"], format!("{key:x}"));
    }
}

#[test]
fn cursor_seeks_past_ties_without_skipping_older_events() {
    let (mut db, channels) = setup("telegram");
    for channel in &channels {
        record(&mut db, channel, "post", "2");
        record(&mut db, channel, "post", "3");
    }
    db.execute("UPDATE subscription_events SET created_at = 10 WHERE event_key = (SELECT MIN(event_key) FROM subscription_events)", []).unwrap();
    let all = event_page(&db, None, "", 10).unwrap();
    assert_eq!(all.len(), 4);
    assert_eq!(event_page(&db, None, "ignored", 1).unwrap(), all[..1]);
    let key = |i: usize| all[i]["key"].as_str().unwrap();
    assert_eq!(event_page(&db, Some(11), key(0), 3).unwrap(), all[1..]);
    assert_eq!(event_page(&db, Some(11), key(2), 1).unwrap(), all[3..]);
    assert!(event_page(&db, Some(10), key(3), 1).unwrap().is_empty());
}
