import XCTest
import ParkCore

final class MovieLinesTests: XCTestCase {
  private func lines(_ labels: [String], preferred: Int = 0) -> [VideoLine] {
    labels.enumerated().map { VideoLine(label: $0.element, preferred: $0.offset == preferred) }
  }

  func testMirroredLivePlaylistsShowEachQualityOnce() {
    let qualities = ["1440P", "960P", "480P", "240P"]
    let options = lines(qualities + qualities)
    let rows = MovieLines.menuIndices(in: options, selected: 0, live: true)
    XCTAssertEqual(rows.map { options[$0].label }, qualities)
    XCTAssertEqual(rows, [0, 1, 2, 3])
    XCTAssertEqual(MovieLines.menuIndices(in: options, selected: 6, live: true), [0, 1, 6, 3])
    XCTAssertEqual(MovieLines.menuIndices(in: options, selected: 0, live: false), Array(0..<8))
  }

  func testUniqueQualityOnSecondMirrorUsesItsOriginalIndex() {
    let options = lines(["1440P", "960P", "1440P", "960P", "480P", "240P"])
    let rows = MovieLines.menuIndices(in: options, selected: 0, live: true)
    XCTAssertEqual(rows, [0, 1, 4, 5])
    let index = rows[2]
    let choice = MovieLines.Choice(index: index, label: options[index].label)
    XCTAssertEqual(MovieLines.resolve(choice, in: options), 4)
    XCTAssertEqual(MovieLines.resolve(choice, in: lines(["480P", "240P"])), 0)
    XCTAssertEqual(MovieLines.resolve(choice, in: lines(["1440P", "480P", "960P", "240P", "720P"])), 1)
    XCTAssertEqual(MovieLines.resolve(choice, in: lines(["1440P", "960P"], preferred: 1)), 1)
    XCTAssertNil(MovieLines.resolve(choice, in: []))
  }

  func testActiveMirrorTakesPrecedenceOverPreferredThenFirst() {
    let options = lines(["960P", "480P", "960P", "480P", "960P"], preferred: 2)
    XCTAssertEqual(MovieLines.resolve(nil, in: options), 2)
    XCTAssertEqual(MovieLines.menuIndices(in: options, selected: nil, live: true), [2, 1])
    XCTAssertEqual(MovieLines.menuIndices(in: options, selected: 0, live: true), [0, 1])
    XCTAssertEqual(MovieLines.menuIndices(in: options, selected: 4, live: true), [4, 1])
  }

  func testRetryCyclesOnlyThroughMirrorsOfTheSelectedQuality() throws {
    let options = lines(["960P", "480P", "480P", "240P", "480P"])
    for (current, expected) in [(1, 2), (2, 4), (4, 1)] {
      let choice = try XCTUnwrap(MovieLines.nextMirror(in: options, after: current))
      XCTAssertEqual(MovieLines.resolve(choice, in: options), expected)
    }
    XCTAssertNil(MovieLines.nextMirror(in: options, after: 3))
    XCTAssertNil(MovieLines.nextMirror(in: options, after: options.count))
  }

  func testSingleQualityNeedsNoMenuAndDifferentLabelsRemainAvailable() {
    XCTAssertEqual(MovieLines.menuIndices(in: lines(["480P", "480P"]), selected: 0, live: true), [0])
    let options = lines(["Main", "Backup", "900 kbps", "900 kbps", "", ""])
    XCTAssertEqual(MovieLines.menuIndices(in: options, selected: 2, live: true), [0, 1, 2, 4, 5])
    XCTAssertNil(MovieLines.nextMirror(in: options, after: 4))
    XCTAssertTrue(MovieLines.menuIndices(in: [], selected: nil, live: true).isEmpty)
  }
}
