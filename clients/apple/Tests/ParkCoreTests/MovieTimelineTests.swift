import XCTest
import ParkCore

final class MovieTimelineTests: XCTestCase {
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
