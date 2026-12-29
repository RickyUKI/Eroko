import XCTest
@testable import ParkCore

final class DanmakuQueueTests: XCTestCase {
    private func messages(_ count: Int) -> [ChatMessage] {
        (0..<count).map { ChatMessage(id: "\($0)", text: "Line \($0)", author: "") }
    }

    func testResizeKeepsVisibleFlightsAndReleasesClippedLanes() {
        var queue = DanmakuQueue()
        queue.append(messages(16), at: 0)
        queue.advance(at: 0, viewport: 800, lanes: 16, gap: 20, reduceMotion: false) { _ in 60 }
        let first = queue.flights.first
        XCTAssertEqual(queue.flights.count, 16)

        queue.advance(at: 0.5, viewport: 0, lanes: 0, gap: 20, reduceMotion: false) { _ in 60 }
        XCTAssertEqual(queue.flights.count, 16)
        queue.advance(at: 1, viewport: 360, lanes: 2, gap: 20, reduceMotion: false) { _ in 60 }
        XCTAssertEqual(queue.flights.map(\.lane), [0, 1])
        XCTAssertEqual(queue.flights.first?.id, first?.id)
        XCTAssertEqual(queue.flights.first?.x(at: 1, viewport: 360, reduceMotion: false), 275)

        queue.append(messages(1), at: 1)
        queue.advance(at: 1, viewport: 360, lanes: 2, gap: 20, reduceMotion: false) { _ in 60 }
        XCTAssertEqual(queue.flights.count, 3)
    }

    func testMessagesWaitForVideoAndRespectReducedMotion() {
        var queue = DanmakuQueue()
        queue.append(messages(2), at: 0)
        queue.advance(at: 0, viewport: 0, lanes: 0, gap: 20, reduceMotion: true) { _ in 60 }
        XCTAssertTrue(queue.flights.isEmpty)
        queue.advance(at: 1, viewport: 360, lanes: 2, gap: 20, reduceMotion: true) { _ in 60 }
        XCTAssertEqual(queue.flights.map(\.text), ["Line 0", "Line 1"])
        queue.advance(at: 2, viewport: 800, lanes: 1, gap: 20, reduceMotion: true) { _ in 60 }
        XCTAssertEqual(queue.flights.map(\.text), ["Line 0"])
        queue.advance(at: 5, viewport: 800, lanes: 1, gap: 20, reduceMotion: true) { _ in 60 }
        XCTAssertTrue(queue.isEmpty)
    }
}
