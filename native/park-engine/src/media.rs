//! Time conversions at the boundary between AVFoundation and persistent state.
//! Library checkpoints are integral seconds. Caption seeks stay in milliseconds.

const EXCLUSIVE_I64_LIMIT: f64 = 9_223_372_036_854_775_808.0;
const EXCLUSIVE_VOICE_SECONDS: f64 = 315_576_000.0;

pub fn seconds(value: f64, duration: i64) -> Option<i64> {
    if !(0.0..EXCLUSIVE_I64_LIMIT).contains(&value) {
        return None;
    }
    let whole = value as i64;
    Some(if duration > 0 {
        whole.min(duration)
    } else {
        whole
    })
}

pub fn milliseconds(value: f64) -> Option<i64> {
    (0.0..EXCLUSIVE_VOICE_SECONDS)
        .contains(&value)
        .then(|| (value * 1_000.0).round() as i64)
}

/// Explicit cue positions take precedence. A stale checkpoint must never seek
/// a live item, and a finished item reopens at the beginning.
pub fn resume_ms(duration: i64, saved: i64, explicit: Option<i64>) -> i64 {
    if let Some(target) = explicit {
        return if duration > 0 && target / 1_000 >= duration {
            (duration - 1).saturating_mul(1_000)
        } else {
            target.max(0)
        };
    }
    if saved > 0 && saved < duration {
        saved.saturating_mul(1_000)
    } else {
        0
    }
}

/// The caller owns one contiguous prefix table and can reuse it on every tick.
pub fn build_clock(lengths: &mut [i64]) -> Option<i64> {
    let mut end = 0i64;
    for length in lengths {
        if *length <= 0 {
            return None;
        }
        end = end.checked_add(*length)?;
        *length = end;
    }
    (end > 0).then_some(end)
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Target {
    pub track: usize,
    pub milliseconds: i64,
}

fn bounds(ends: &[i64], track: usize) -> Option<(i64, i64)> {
    let &end = ends.get(track)?;
    let start = if track == 0 { 0 } else { ends[track - 1] };
    (start >= 0 && start < end).then_some((start, end))
}

pub fn target(ends: &[i64], ms: i64) -> Option<Target> {
    let &duration = ends.last().filter(|&&value| value > 0)?;
    // All intervals are half-open except the very last endpoint.
    let at = ms.clamp(0, duration);
    let track = ends.partition_point(|end| *end <= at).min(ends.len() - 1);
    let (start, end) = bounds(ends, track)?;
    (start..=end).contains(&at).then_some(Target {
        track,
        milliseconds: at - start,
    })
}

pub fn position(ends: &[i64], track: usize, ms: i64) -> Option<i64> {
    let (start, end) = bounds(ends, track)?;
    Some(start + ms.clamp(0, end - start))
}

pub fn progress(done: u64, total: u64) -> Option<f64> {
    if total == 0 {
        return None;
    }
    if done >= total {
        return Some(1.0);
    }
    // Large byte counters can round to the same f64 before the last byte arrives.
    Some((done as f64 / total as f64).min(f64::from_bits(1.0_f64.to_bits() - 1)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clocks_reject_non_finite_and_overflow() {
        for n in [
            f64::NAN,
            f64::INFINITY,
            f64::NEG_INFINITY,
            -0.01,
            EXCLUSIVE_I64_LIMIT,
        ] {
            assert_eq!(seconds(n, 60), None);
            assert_eq!(milliseconds(n), None);
        }
        assert_eq!(seconds(59.99, 0), Some(59));
        assert_eq!(seconds(60.5, 20), Some(20));
        assert_eq!(milliseconds(59.9996), Some(60_000));
        assert_eq!(milliseconds(EXCLUSIVE_VOICE_SECONDS), None);
    }

    #[test]
    fn resume_preserves_explicit_seeks_without_replaying_live_progress() {
        assert_eq!(resume_ms(0, 59, None), 0);
        assert_eq!(resume_ms(90, 90, None), 0);
        assert_eq!(resume_ms(90, 89, None), 89_000);
        assert_eq!(resume_ms(90, 89, Some(7)), 7);
        assert_eq!(resume_ms(90, 89, Some(-8)), 0);
        assert_eq!(resume_ms(90, 89, Some(90_000)), 89_000);
        assert_eq!(resume_ms(90, 89, Some(89_999)), 89_999);
        assert_eq!(resume_ms(0, 45, Some(234)), 234);
        assert_eq!(resume_ms(i64::MAX, i64::MAX - 1, None), i64::MAX);
    }

    #[test]
    fn boundaries_and_round_trips() {
        let mut table = [7, 10, 1, 98];
        assert_eq!(build_clock(&mut table), Some(116));
        assert_eq!(
            target(&table, -1),
            Some(Target {
                track: 0,
                milliseconds: 0
            })
        );
        assert_eq!(
            target(&table, 7),
            Some(Target {
                track: 1,
                milliseconds: 0
            })
        );
        assert_eq!(
            target(&table, i64::MAX),
            Some(Target {
                track: 3,
                milliseconds: 98
            })
        );
        for at in 0..=116 {
            let hit = target(&table, at).unwrap();
            assert_eq!(position(&table, hit.track, hit.milliseconds), Some(at));
        }
        assert_eq!(position(&table, 1, 100), Some(17));
        assert_eq!(position(&table, 2, -1), Some(17));
        assert_eq!(position(&table, 4, 0), None);
    }

    #[test]
    fn invalid_or_partial_timelines_are_not_seekable() {
        assert_eq!(build_clock(&mut []), None);
        assert_eq!(build_clock(&mut [1, 0, 2]), None);
        assert_eq!(build_clock(&mut [-1, 1]), None);
        assert_eq!(build_clock(&mut [i64::MAX, 1]), None);
        assert_eq!(target(&[], 0), None);
        assert_eq!(target(&[-1], i64::MAX), None);
        assert_eq!(position(&[7, 2], 1, 0), None);
    }

    #[test]
    fn unknown_and_large_byte_counts() {
        assert_eq!(progress(42, 0), None);
        assert_eq!(progress(3, 4), Some(0.75));
        assert_eq!(progress(4, 3), Some(1.0));
        assert!(progress(u64::MAX - 1, u64::MAX).unwrap() < 1.0);
    }
}
