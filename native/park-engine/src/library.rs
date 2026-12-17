//! Independent projections of one snapshot. The host owns identity, localized
//! text and account policy. No media titles, URLs, credentials or keys cross C.

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct Row {
    pub visited_ms: i64,
    pub status: i32,
    pub medium: u8,
    pub has_history: u8,
    pub has_chapter: u8,
    pub hidden: u8,
    pub live: u8,
    pub favorite: u8,
    pub downloaded: u8,
    pub damaged: u8,
    pub deleting: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct Match {
    pub favorite: u8,
    pub download: u8,
    pub damaged: u8,
    pub resumable: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub history: usize,
    pub favorites: usize,
    pub downloads: usize,
    pub damaged: usize,
    pub resumable: usize,
    pub active: usize,
    pub complete: usize,
    pub failed: usize,
}

impl Row {
    fn visible(&self) -> bool {
        self.has_history != 0 && self.hidden == 0
    }

    fn classify(&self) -> Match {
        let can_resume = self.visible()
            && self.has_chapter != 0
            && self.live == 0
            && matches!(self.medium, 1..=5);
        Match {
            favorite: u8::from(self.favorite != 0),
            download: u8::from(self.downloaded != 0 && self.damaged == 0),
            damaged: u8::from(self.damaged != 0),
            resumable: u8::from(can_resume),
        }
    }
}

pub fn index(rows: &[Row], matches: &mut [Match], history: &mut [usize]) -> Option<Counts> {
    if matches.len() < rows.len() || history.len() < rows.len() {
        return None;
    }
    let mut counts = Counts::default();
    for (id, row) in rows.iter().enumerate() {
        let flags = row.classify();
        if row.visible() {
            history[counts.history] = id;
            counts.history += 1;
        }
        counts.resumable += usize::from(flags.resumable);
        counts.favorites += usize::from(flags.favorite);
        counts.downloads += usize::from(flags.download);
        counts.damaged += usize::from(flags.damaged);
        if flags.download != 0 && row.deleting == 0 {
            match row.status {
                0 | 1 => counts.active += 1,
                3 => counts.complete += 1,
                4 => counts.failed += 1,
                _ => {} // paused or unknown
            }
        }
        matches[id] = flags;
    }

    // A tie preserves source order without allocating a second sorted buffer.
    history[..counts.history].sort_unstable_by(|&lhs, &rhs| {
        rows[rhs]
            .visited_ms
            .cmp(&rows[lhs].visited_ms)
            .then(lhs.cmp(&rhs))
    });
    Some(counts)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_excludes_hidden_works_and_live_resume_but_not_favorites() {
        let row = Row {
            has_history: 1,
            has_chapter: 1,
            medium: 1,
            visited_ms: 8,
            ..Row::default()
        };
        let rows = [
            row,
            Row {
                hidden: 1,
                favorite: 1,
                visited_ms: 50,
                ..row
            },
            Row {
                live: 1,
                visited_ms: 9,
                ..row
            },
            Row {
                has_history: 0,
                ..row
            },
            Row { medium: 0, ..row },
            Row {
                has_chapter: 0,
                ..row
            },
            Row { medium: 4, ..row },
        ];
        let mut flags = [Match::default(); 7];
        let mut history = [0; 7];
        let counts = index(&rows, &mut flags, &mut history).unwrap();
        assert_eq!(&history[..counts.history], &[2, 0, 4, 5, 6]);
        assert_eq!(counts.resumable, 2);
        assert_eq!(counts.favorites, 1);
        assert_eq!(flags[1].favorite, 1);
        assert_eq!(flags.map(|row| row.resumable), [1, 0, 0, 0, 0, 0, 1]);
    }

    #[test]
    fn download_status_is_separate_from_file_health() {
        let row = Row {
            downloaded: 1,
            ..Row::default()
        };
        let rows = [
            row,
            Row { status: 1, ..row },
            Row { status: 2, ..row },
            Row { status: 3, ..row },
            Row { status: 4, ..row },
            Row {
                status: 4,
                damaged: 1,
                ..row
            },
            Row {
                status: 1,
                deleting: 1,
                ..row
            },
            Row { status: -1, ..row },
        ];
        let counts = index(&rows, &mut [Match::default(); 8], &mut [0; 8]).unwrap();
        assert_eq!(
            counts,
            Counts {
                downloads: 7,
                damaged: 1,
                active: 2,
                complete: 1,
                failed: 1,
                ..Counts::default()
            }
        );
        assert_eq!(index(&rows, &mut [], &mut []), None);
        assert_eq!(index(&[], &mut [], &mut []), Some(Counts::default()));
    }
}
