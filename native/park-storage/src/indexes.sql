-- Additive indexes only. The persisted records stay compatible with schema 10.
CREATE INDEX IF NOT EXISTS idx_history_recent ON history(time DESC,source,work_id);
CREATE INDEX IF NOT EXISTS idx_work_categories_category ON work_categories(category_id);
CREATE INDEX IF NOT EXISTS idx_subscription_events_recent ON subscription_events(created_at DESC,event_key);
CREATE INDEX IF NOT EXISTS idx_subscription_targets_identity ON subscription_event_targets(identity);
CREATE INDEX IF NOT EXISTS idx_tavern_sessions_resource ON tavern_sessions(resource_uid);
CREATE INDEX IF NOT EXISTS idx_chapters_order ON chapters(source,work_id,sort,chapter_id);
