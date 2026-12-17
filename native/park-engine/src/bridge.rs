//! The only unsafe layer in the engine. See include/park_engine.h for ownership.
//! No callback, retained handle, global state, Rust allocation or exceptions.

use crate::{
    library::{self, Counts, Match, Row},
    media::{self, Target},
    reader::{Layout, Spread},
};
use std::{mem::size_of, slice};

fn valid<T>(ptr: *const T, count: usize) -> bool {
    !ptr.is_null() && ptr.is_aligned() && count <= isize::MAX as usize / size_of::<T>()
}

#[no_mangle]
pub extern "C" fn park_engine_seconds(value: f64, duration: i64) -> i64 {
    media::seconds(value, duration).unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn park_engine_milliseconds(value: f64) -> i64 {
    media::milliseconds(value).unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn park_engine_resume_ms(duration: i64, saved: i64, explicit_ms: i64) -> i64 {
    media::resume_ms(duration, saved, (explicit_ms >= 0).then_some(explicit_ms))
}

#[no_mangle]
pub extern "C" fn park_engine_progress(done: u64, total: u64) -> f64 {
    media::progress(done, total).unwrap_or(-1.0)
}

/// # Safety
/// `lengths` points to `count` initialized, exclusive i64 values.
#[no_mangle]
pub unsafe extern "C" fn park_engine_clock(lengths: *mut i64, count: usize) -> i64 {
    if count == 0 || !valid(lengths, count) {
        return 0;
    }
    // SAFETY: the caller provides the exclusive buffer for this call only.
    media::build_clock(unsafe { slice::from_raw_parts_mut(lengths, count) }).unwrap_or(0)
}

/// # Safety
/// `ends` points to `count` immutable entries from a successful clock build.
#[no_mangle]
pub unsafe extern "C" fn park_engine_target(
    ends: *const i64,
    count: usize,
    time_ms: i64,
) -> Target {
    const INVALID: Target = Target {
        track: 0,
        milliseconds: -1,
    };
    if count == 0 || !valid(ends, count) {
        return INVALID;
    }
    // SAFETY: lifetime and initialization are guaranteed by the caller.
    media::target(unsafe { slice::from_raw_parts(ends, count) }, time_ms).unwrap_or(INVALID)
}

/// # Safety
/// `ends` points to `count` immutable entries from a successful clock build.
#[no_mangle]
pub unsafe extern "C" fn park_engine_position(
    ends: *const i64,
    count: usize,
    track: usize,
    time_ms: i64,
) -> i64 {
    if count == 0 || !valid(ends, count) {
        return -1;
    }
    // SAFETY: lifetime and initialization are guaranteed by the caller.
    media::position(
        unsafe { slice::from_raw_parts(ends, count) },
        track,
        time_ms,
    )
    .unwrap_or(-1)
}

/// # Safety
/// All three buffers are distinct and contain count initialized elements.
/// Input is read-only and output buffers are exclusively borrowed for this call.
#[no_mangle]
pub unsafe extern "C" fn park_engine_index(
    rows: *const Row,
    count: usize,
    matches: *mut Match,
    history: *mut usize,
) -> Counts {
    if count == 0 || !valid(rows, count) || !valid(matches, count) || !valid(history, count) {
        return Counts::default();
    }
    // SAFETY: buffer size checked above, remaining requirements are caller contracts.
    let (rows, matches, history) = unsafe {
        (
            slice::from_raw_parts(rows, count),
            slice::from_raw_parts_mut(matches, count),
            slice::from_raw_parts_mut(history, count),
        )
    };
    library::index(rows, matches, history).unwrap_or_default()
}

/// # Safety
/// Input and output must not overlap, and must contain `count` and `capacity`
/// initialized elements respectively. Output is exclusively borrowed.
#[no_mangle]
pub unsafe extern "C" fn park_engine_spreads(
    aspects: *const f64,
    count: usize,
    dual: u8,
    single_cover: u8,
    split: u8,
    rtl: u8,
    out: *mut Spread,
    capacity: usize,
) -> usize {
    if count == 0 || !valid(aspects, count) || !valid(out, capacity) {
        return 0;
    }
    let layout = Layout {
        dual: dual != 0,
        single_cover: single_cover != 0,
        split: split != 0,
        rtl: rtl != 0,
    };
    // SAFETY: see caller contract. Layout checks output capacity before writing.
    let (ratios, output) = unsafe {
        (
            slice::from_raw_parts(aspects, count),
            slice::from_raw_parts_mut(out, capacity),
        )
    };
    layout.arrange(ratios, output).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr::{null, null_mut};

    #[test]
    fn null_and_oversized_arguments_fail_without_dereference() {
        let mut word = 1;
        unsafe {
            assert_eq!(park_engine_clock(null_mut(), 0), 0);
            assert_eq!(park_engine_clock(&mut word, usize::MAX), 0);
            assert_eq!(park_engine_position(null(), 3, 0, 0), -1);
            assert_eq!(park_engine_target(null(), 1, 0).milliseconds, -1);
            assert_eq!(
                park_engine_index(null(), 0, null_mut(), null_mut()),
                Counts::default()
            );
            assert_eq!(park_engine_spreads(null(), 1, 0, 0, 0, 0, null_mut(), 0), 0);
        }
    }
}

/// # Safety
/// The caller exclusively owns count initialized heights, including page gaps.
#[no_mangle]
pub unsafe extern "C" fn park_engine_strip_build(tree: *mut f64, count: usize) -> u8 {
    if !valid(tree, count) {
        return 0;
    }
    // SAFETY: the caller exclusively lends the live buffer for this call.
    crate::strip::build(unsafe { slice::from_raw_parts_mut(tree, count) }) as u8
}

/// # Safety
/// Exclusive borrow of an index previously built from count heights.
#[no_mangle]
pub unsafe extern "C" fn park_engine_strip_replace(
    tree: *mut f64,
    count: usize,
    page: usize,
    height: f64,
) -> u8 {
    if !valid(tree, count) {
        return 0;
    }
    // SAFETY: the caller exclusively lends the live buffer for this call.
    crate::strip::replace(
        unsafe { slice::from_raw_parts_mut(tree, count) },
        page,
        height,
    ) as u8
}

/// # Safety
/// Shared borrow of a live count-element strip index.
#[no_mangle]
pub unsafe extern "C" fn park_engine_strip_prefix(
    tree: *const f64,
    count: usize,
    pages: usize,
) -> f64 {
    if !valid(tree, count) {
        return 0.0;
    }
    // SAFETY: the caller retains the immutable index for this call.
    crate::strip::prefix(unsafe { slice::from_raw_parts(tree, count) }, pages)
}

/// # Safety
/// Shared borrow of a live count-element strip index.
#[no_mangle]
pub unsafe extern "C" fn park_engine_strip_visible(
    tree: *const f64,
    count: usize,
    gap: f64,
    scroll: f64,
    viewport: f64,
) -> i32 {
    if !valid(tree, count) {
        return -1;
    }
    // SAFETY: the caller retains the immutable index for this call.
    crate::strip::visible(
        unsafe { slice::from_raw_parts(tree, count) },
        gap,
        scroll,
        viewport,
    )
    .unwrap_or(-1)
}
