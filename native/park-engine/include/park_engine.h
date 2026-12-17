#ifndef PARK_ENGINE_H
#define PARK_ENGINE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// All arrays are caller-owned, properly aligned, non-overlapping, and live only
// for one call. No pointer or identifier is retained. Counts are element counts.
// Empty arrays may be NULL. Capacity errors leave no usable result.
typedef struct {
    int64_t visited_ms;
    int32_t status;
    uint8_t medium;
    uint8_t has_history, has_chapter, hidden, live;
    uint8_t favorite, downloaded, damaged, deleting;
} ParkEngineRow;

enum {
    PARK_MEDIA_OTHER = 0, PARK_MEDIA_COMIC = 1, PARK_MEDIA_NOVEL = 2,
    PARK_MEDIA_VIDEO = 3, PARK_MEDIA_VOICE = 4, PARK_MEDIA_BUNDLE = 5
};

typedef struct {
    uint8_t favorite, download, damaged, resumable;
} ParkEngineMatch;

typedef struct {
    size_t history, favorites, downloads, damaged, resumable;
    size_t active, complete, failed;
} ParkEngineCounts;

// Both output buffers hold count elements. The history prefix contains input
// indices, newest first. Matches follow input order.
ParkEngineCounts park_engine_index(const ParkEngineRow *rows, size_t count,
                                   ParkEngineMatch *matches, size_t *history);

// Return -1 for unavailable values. For resume, -1 means no explicit selection.
double park_engine_progress(uint64_t done, uint64_t total);
int64_t park_engine_seconds(double value, int64_t duration);
int64_t park_engine_milliseconds(double value);
int64_t park_engine_resume_ms(int64_t duration, int64_t saved, int64_t explicit_ms);

typedef struct {
    size_t track;
    int64_t milliseconds;
} ParkEngineTarget;

// Replace positive durations with cumulative ends. Return 0 on failure,
// otherwise the total duration. Only pass successful results to target/position.
int64_t park_engine_clock(int64_t *lengths, size_t count);
ParkEngineTarget park_engine_target(const int64_t *ends, size_t count, int64_t time_ms);
int64_t park_engine_position(const int64_t *ends, size_t count, size_t track, int64_t time_ms);

typedef struct {
    int32_t first;
    int32_t second; // -1 for a single page
    uint8_t half;   // 0: whole page, 1: left, 2: right
} ParkEngineSpread;

// At most count entries, or twice count for split single-page layout.
size_t park_engine_spreads(const double *aspects, size_t count, uint8_t dual,
                           uint8_t single_cover, uint8_t split, uint8_t rtl,
                           ParkEngineSpread *out, size_t capacity);

// Heights include the following gap. Build in place. Use this buffer for the
// remaining calls until the viewport width or gap changes. Errors return 0
// for build/replace and -1 for visible.
uint8_t park_engine_strip_build(double *tree, size_t count);
uint8_t park_engine_strip_replace(double *tree, size_t count, size_t page, double height);
double park_engine_strip_prefix(const double *tree, size_t count, size_t pages);
int32_t park_engine_strip_visible(const double *tree, size_t count, double gap, double scroll, double viewport);

#ifdef __cplusplus
}
#endif
#endif
