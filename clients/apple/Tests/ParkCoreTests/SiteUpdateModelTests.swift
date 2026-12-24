import ParkCore
import XCTest

final class SiteUpdateModelTests: XCTestCase {
  private struct Item: Identifiable {
    let id: String
  }
  private enum Failure: Error { case offline }
  private typealias Model = SiteUpdateModel<Item>

  @MainActor func testConcurrentChecksShareAReadAndReportEmptyResults() async {
    let model = Model()
    var calls = 0
    for _ in 0..<4 {
      model.check(load: { calls += 1; return ([], false) }, message: { _ in "failed" })
    }
    XCTAssertTrue(model.checking)
    await model.waitForCheck()
    XCTAssertEqual(calls, 1)
    XCTAssertEqual(model.status, .current)
    model.check(load: { throw Failure.offline }, message: { _ in "offline" })
    await model.waitForCheck()
    XCTAssertEqual(model.status, .unavailable("offline"))
  }

  @MainActor func testCancelledReadCannotOverwriteNewOffers() async {
    let model = Model()
    let (started, start) = AsyncStream<Void>.makeStream()
    var blocked: CheckedContinuation<Void, Never>?
    model.check(load: {
      await withCheckedContinuation { blocked = $0; start.finish() }
      return ([Item(id: "stale")], false)
    }, message: { _ in "failed" })
    for await _ in started {}
    let first = Task { await model.waitForCheck() }
    await Task.yield()
    model.cancel()
    XCTAssertFalse(model.checking)
    model.check(load: { ([Item(id: "new")], true) }, message: { _ in "failed" })
    await model.waitForCheck()
    blocked?.resume()
    await first.value
    XCTAssertEqual(model.status, .partial)
    XCTAssertEqual(model.updates.map(\.id), ["new"])
    model.invalidate()
    XCTAssertTrue(model.updates.isEmpty)
    XCTAssertNil(model.status)
  }

  @MainActor func testBatchReportsSuccessfulSitesOnceAndKeepsFailures() async throws {
    let model = Model()
    let list = ["a", "b", "c"].map(Item.init)
    model.check(load: { (list, false) }, message: { _ in "failed" })
    await model.waitForCheck()
    var changes: [[String]] = []
    try await model.install(list) { item in
      if item.id == "b" { throw Failure.offline }
    } changed: { changes.append($0) }
    XCTAssertEqual(changes, [["a", "c"]])
    XCTAssertEqual(model.updates.map(\.id), ["b"])
    XCTAssertEqual(model.status, .partial)
  }

  @MainActor func testCancellationStillPublishesAlreadyAppliedUpdates() async {
    let model = Model()
    let list = ["one", "two"].map(Item.init)
    model.check(load: { (list, false) }, message: { _ in "failed" })
    await model.waitForCheck()
    var changes: [[String]] = []
    let operation = Task {
      try await model.install(list) { _ in
        withUnsafeCurrentTask { $0?.cancel() }
      } changed: { changes.append($0) }
    }
    do { try await operation.value; XCTFail("Expected cancellation") }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertEqual(changes, [["one"]])
    XCTAssertEqual(model.updates.map(\.id), ["two"])
  }
}
