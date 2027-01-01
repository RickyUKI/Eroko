import XCTest
import ParkCore

final class MovieTimelineTests: XCTestCase {
  func testAttachmentDragsSeekOnPictureAndPageInMargins() {
    func action(_ region: MovieTimeline.PanRegion, full: Bool = false, x: Double = 195) -> MovieTimeline.PanAction? {
      MovieTimeline.horizontalPan(startX: x, width: 390, fullscreen: full, region: region)
    }
    XCTAssertEqual(action(.attachment(insidePicture: true)), .seek)
    XCTAssertEqual(action(.attachment(insidePicture: false)), .page)
    XCTAssertNil(action(.attachment(insidePicture: true), x: 5))
    XCTAssertEqual(action(.attachment(insidePicture: false), full: true), .seek)
    XCTAssertEqual(action(.standalone), .seek)
    XCTAssertNil(action(.gallery))
    XCTAssertEqual(action(.gallery, full: true), .seek)
  }

  func testInlineSwipeLeavesEdgesAndGalleryPagingAlone() {
    for x in [5.0, 385.0] {
      XCTAssertFalse(MovieTimeline.acceptsPan(startX: x, width: 390, fullscreen: false, inMediaPager: false))
    }
    XCTAssertTrue(MovieTimeline.acceptsPan(startX: 195, width: 390, fullscreen: false, inMediaPager: false))
    XCTAssertFalse(MovieTimeline.acceptsPan(startX: 195, width: 390, fullscreen: false, inMediaPager: true))
    XCTAssertTrue(MovieTimeline.acceptsPan(startX: 195, width: 390, fullscreen: true, inMediaPager: true))
    XCTAssertFalse(MovieTimeline.acceptsPan(startX: 0, width: 0, fullscreen: true, inMediaPager: false))
  }

  func testPictureSwipeScalesWithWidthAndClampsToSeekableWindow() throws {
    let video = try XCTUnwrap(MovieTimeline(now: 300, duration: 5400, seekable: []))
    XCTAssertEqual(video.panTarget(from: 300, translation: 97.5, width: 390), 330)
    XCTAssertEqual(video.panTarget(from: 300, translation: -211, width: 844), 270)
    XCTAssertEqual(video.panTarget(from: 1, translation: -130, width: 390), 0)
    XCTAssertEqual(video.panTarget(from: 5399, translation: 130, width: 390), 5400)
    let live = try XCTUnwrap(MovieTimeline(now: 220, duration: .nan, seekable: [100...160, 200...240]))
    XCTAssertEqual(live.panTarget(from: 220, translation: 100, width: 400), 230)
    XCTAssertEqual(live.panTarget(from: 220, translation: -350, width: 400), 200)
  }

  func testLocalFileWithoutSeekMetadata() throws {
    let timeline = try XCTUnwrap(MovieTimeline(now: .nan, duration: 120, seekable: []))
    XCTAssertFalse(timeline.live)
    XCTAssertEqual(timeline.bounds, 0...120)
    XCTAssertEqual(timeline.fraction(30), 0.25)
    XCTAssertEqual(timeline.time(0.75), 90)
    XCTAssertEqual(timeline.time(-1), 0)
    XCTAssertEqual(timeline.time(2), 120)
  }

  func testDiscontinuousFileShowsWholeDurationButSnapsToNearestTarget() throws {
    let timeline = try XCTUnwrap(MovieTimeline(now: 20, duration: 100, seekable: [70...95, 5...30]))
    XCTAssertEqual(timeline.bounds, 0...100)
    XCTAssertEqual(timeline.fraction(55), 0.55)
    XCTAssertEqual(timeline.time(0.55), 70)
    XCTAssertEqual(timeline.clamped(45), 30)
    XCTAssertEqual(timeline.clamped(50), 30)
    XCTAssertEqual(timeline.clamped(75), 75)
    XCTAssertEqual(timeline.time(0), 5)
    XCTAssertEqual(timeline.time(1), 95)
  }

  func testFileWindowsAreClippedToMedia() throws {
    let timeline = try XCTUnwrap(MovieTimeline(now: 10, duration: 50, seekable: [-5...20, 30...60]))
    XCTAssertEqual(timeline.clamped(-8), 0)
    XCTAssertEqual(timeline.clamped(80), 50)
    XCTAssertNil(MovieTimeline(now: 0, duration: 50, seekable: [60...70]))
  }

  func testLivePlaybackUsesOnlyTheActiveWindow() throws {
    let ranges: [ClosedRange<Double>] = [100...160, 200...240]
    let timeline = try XCTUnwrap(MovieTimeline(now: 210, duration: .nan, seekable: ranges))
    XCTAssertTrue(timeline.live)
    XCTAssertEqual(timeline.bounds, 200...240)
    XCTAssertEqual(timeline.fraction(210), 0.25)
    XCTAssertEqual(timeline.time(0.75), 230)
    XCTAssertEqual(timeline.clamped(140), 200)
    XCTAssertEqual(MovieTimeline(now: 172, duration: .infinity, seekable: ranges)?.bounds, 100...160)
    XCTAssertEqual(MovieTimeline(now: 250, duration: 0, seekable: ranges)?.bounds, 200...240)
  }

  func testUnseekableLiveAndInvalidWindowsAreRejected() {
    XCTAssertNil(MovieTimeline(now: 99, duration: .infinity, seekable: []))
    XCTAssertNil(MovieTimeline(now: .nan, duration: .nan, seekable: [0...50]))
    XCTAssertNil(MovieTimeline(now: 0, duration: .nan, seekable: [5...5, 0...Double.infinity]))
  }

  func testNonFiniteInputNeverProducesAnInvalidTarget() throws {
    let timeline = try XCTUnwrap(MovieTimeline(now: 10, duration: 50, seekable: [5...40]))
    XCTAssertEqual(timeline.fraction(.nan), 0)
    XCTAssertEqual(timeline.fraction(.infinity), 1)
    XCTAssertEqual(timeline.time(.nan), 5)
    XCTAssertEqual(timeline.time(.infinity), 40)
    XCTAssertEqual(timeline.clamped(-.infinity), 5)
    XCTAssertEqual(timeline.clamped(.nan), 5)
  }
}

final class ShortMoviePlanTests: XCTestCase {
  private struct Clip: Identifiable { let id: String }
  private let clips = (0..<40).map { Clip(id: String($0)) }

  func testOnlyLookAheadCanFetchAndRecentOnlyRetains() throws {
    let plan = try XCTUnwrap(ShortMoviePlan(rows: clips, focus: "3", recent: ["3", "2", "1", "0"],
      preload: 2, retained: 2, constrained: false))
    XCTAssertEqual(plan.selected.id, "3")
    XCTAssertEqual(plan.upcoming.map(\.id), ["4", "5"])
    XCTAssertEqual(plan.keep, ["1", "2", "3", "4", "5"])
  }

  func testLimitsAndPowerPressure() throws {
    for (preload, retained, constrained) in [(0, 0, false), (-1, -1, false), (20, 5, true)] {
      let plan = try XCTUnwrap(ShortMoviePlan(rows: clips, focus: "3", recent: ["2"],
        preload: preload, retained: retained, constrained: constrained))
      XCTAssertTrue(plan.upcoming.isEmpty)
      XCTAssertEqual(plan.keep, ["3"])
    }
    let plan = try XCTUnwrap(ShortMoviePlan(rows: clips, focus: "10", recent: clips.prefix(10).map(\.id),
      preload: .max, retained: .max, constrained: false))
    XCTAssertEqual(plan.upcoming.count, 20)
    XCTAssertEqual(plan.keep.count, 26)
  }

  func testStaleAndDuplicatePageEntries() throws {
    let rows = [clips[1], clips[1], clips[2], clips[2]]
    let plan = try XCTUnwrap(ShortMoviePlan(rows: rows, focus: "1", recent: ["missing"],
      preload: 6, retained: 5, constrained: false))
    XCTAssertEqual(plan.upcoming.map(\.id), ["2"])
    XCTAssertEqual(plan.keep, ["1", "2"])
    XCTAssertNil(ShortMoviePlan(rows: rows, focus: "3", recent: [], preload: 1, retained: 1, constrained: false))
  }
}

final class VoiceCueLookupTests: XCTestCase {
  func testLookupRespectsGapsAndSeeks() {
    let lines = [VoiceCue(startMs: 100, endMs: 250, text: "A"),
                 VoiceCue(startMs: 300, endMs: nil, text: "B"),
                 VoiceCue(startMs: 500, endMs: nil, text: "C")]
    XCTAssertNil([VoiceCue]().voiceCueIndex(at: 100))
    XCTAssertNil(lines.voiceCueIndex(at: 99))
    XCTAssertEqual(lines.voiceCueIndex(at: 100), 0)
    XCTAssertNil(lines.voiceCueIndex(at: 250))
    XCTAssertEqual(lines.voiceCueIndex(at: 250, includeExpired: true), 0)
    XCTAssertEqual(lines.voiceCueIndex(at: 500), 2)
    XCTAssertEqual(lines.voiceCueIndex(at: 499), 1)
  }
}
