//! Page and media timestamps are separate clocks. Only an accepted value can
//! affect history, the shared read flag, or the revision stream.
use super::{ChapterKey, ChapterProgress, Error, MediaPosition, PageTurn, Result};
use std::cmp::Ordering;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Lane {
    Page,
    Media,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Decision {
    Apply,
    Replay,
}

/// An immutable, validated write. The authorization key may address a downloaded
/// parent bundle, but the chapter and history always refer to the played node.
pub(super) struct Checkpoint<'a> {
    pub lane: Lane,
    pub key: &'a ChapterKey,
    pub authorization_key: &'a ChapterKey,
    pub history_id: Option<&'a str>,
    pub title: Option<&'a str>,
    pub at: i64,
    pub value: i64,
    pub total: i64,
}

impl<'a> Checkpoint<'a> {
    pub fn page(turn: &'a PageTurn) -> Result<Self> {
        if turn.updated_ms < 0 || !(0..turn.page_count).contains(&turn.page_index) {
            return Err(Error::InvalidProgress);
        }
        Ok(Self {
            lane: Lane::Page,
            key: &turn.key,
            authorization_key: &turn.key,
            history_id: turn.history_chapter_id.as_deref(),
            title: turn.chapter_title.as_deref(),
            at: turn.updated_ms,
            value: turn.page_index,
            total: turn.page_count,
        })
    }

    pub fn media(position: &'a MediaPosition, origin: Option<&'a ChapterKey>) -> Result<Self> {
        let key = &position.key;
        let parent = origin.unwrap_or(key);
        let total = position.duration_seconds.unwrap_or(0);
        if parent.source != key.source
            || parent.work_id != key.work_id
            || position.updated_ms < 0
            || position.seconds < 0
            || total < 0
        {
            return Err(Error::InvalidProgress);
        }
        Ok(Self {
            lane: Lane::Media,
            key,
            authorization_key: parent,
            history_id: Some(&key.chapter_id),
            title: Some(&position.chapter_title),
            at: position.updated_ms,
            value: position.seconds,
            total,
        })
    }

    pub fn finished(&self) -> bool {
        match self.lane {
            Lane::Page => self.value == self.total - 1,
            Lane::Media => self.total > 0 && self.value >= self.total,
        }
    }

    pub fn decide(&self, old: &ChapterProgress) -> Result<Decision> {
        let (stamp, value, total) = match self.lane {
            Lane::Page => (old.page_updated_ms, old.page_index, old.page_count),
            Lane::Media => (
                old.position_updated_ms,
                old.position_seconds,
                old.duration_seconds,
            ),
        };
        // A stream can lose its duration between a successful save and a retry.
        let same_total = self.total == total || (self.lane == Lane::Media && self.total == 0);
        match Some(self.at).cmp(&stamp) {
            Ordering::Greater => Ok(Decision::Apply),
            Ordering::Equal if self.value == value && same_total => Ok(Decision::Replay),
            _ => Err(Error::Conflict),
        }
    }
}
