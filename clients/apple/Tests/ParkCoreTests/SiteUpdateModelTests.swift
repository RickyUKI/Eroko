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

  @MainActor func testScopedResultsMergeAndInstallFromEitherEntry() async throws {
    let model = Model()
    model.checkSite("one", load: { ([Item(id: "one")], false) }, message: { _ in "offline" })
    await model.waitForCheck()
    XCTAssertNil(model.status)
    XCTAssertEqual(model.offer("one")?.id, "one")
    model.check(load: { ([Item(id: "one"), Item(id: "two")], false) }, message: { _ in "offline" })
    await model.waitForCheck()
    let one = try XCTUnwrap(model.offer("one"))
    try await model.install([one]) { _ in
      XCTAssertEqual(model.installing, ["one"])
      XCTAssertEqual(model.progress?.current, 1)
    } changed: { XCTAssertEqual($0, ["one"]) }
    XCTAssertNil(model.offer("one"))
    XCTAssertEqual(model.revision("one"), 1)
    XCTAssertEqual(model.revision("two"), 0)
    XCTAssertEqual(model.updates.map(\.id), ["two"])
    try await model.install(model.updates) { _ in } changed: { XCTAssertEqual($0, ["two"]) }
    XCTAssertNil(model.offer("two"))
    XCTAssertNil(model.progress)
    XCTAssertEqual(model.revision("two"), 1)
    XCTAssertEqual(model.status, .current)
  }

  @MainActor func testSingleEmptyOrFailedCheckNeverClaimsGlobalSuccess() async {
    let model = Model()
    var calls = 0
    model.checkSite("a", load: { calls += 1; return ([], false) }, message: { _ in "offline" })
    model.checkSite("a", load: { calls += 1; return ([], true) }, message: { _ in "offline" })
    model.checkSite("b", load: { ([Item(id: "b")], false) }, message: { _ in "offline" })
    await model.waitForCheck()
    XCTAssertEqual(calls, 1)
    XCTAssertNil(model.status)
    XCTAssertFalse(model.shouldCheck("a"))
    XCTAssertTrue(model.shouldCheck("a", now: .now.advanced(by: .seconds(301))))
    XCTAssertTrue(model.shouldCheck("c"))
    for (items, partial) in [([Item(id: "wrong")], false), ([], true)] {
      var failed = false
      model.checkSite("a", load: { (items, partial) }, message: { _ in "offline" }) {
        if case .failed = $0 { failed = true }
      }
      await model.waitForCheck()
      XCTAssertTrue(failed)
      XCTAssertTrue(model.failed("a"))
      XCTAssertFalse(model.failed("b"))
      XCTAssertNotEqual(model.status, .current)
      XCTAssertEqual(model.updates.map(\.id), ["b"])
    }
    model.checkSite("a", load: { ([], false) }, message: { _ in "failed" })
    await model.waitForCheck()
    XCTAssertFalse(model.failed("a"))
    XCTAssertNil(model.status)
    XCTAssertEqual(model.updates.map(\.id), ["b"])
  }

  @MainActor func testLateSiteCheckCannotUndoInvalidationOrOverwriteBatch() async {
    let model = Model()
    let (started, start) = AsyncStream<Void>.makeStream()
    var blocked: CheckedContinuation<Void, Never>?
    model.checkSite("old", load: {
      await withCheckedContinuation { blocked = $0; start.finish() }
      return ([Item(id: "old")], false)
    }, message: { _ in "failed" }) { _ in XCTFail("Obsolete check") }
    for await _ in started {}
    model.invalidate()
    model.check(load: { ([Item(id: "new")], false) }, message: { _ in "failed" })
    blocked?.resume()
    await model.waitForCheck()
    XCTAssertEqual(model.updates.map(\.id), ["new"])
    XCTAssertFalse(model.checking)
  }

  @MainActor func testBundledRestoreRefreshesOnlyThatSiteAndDoesNotClaimAllAreCurrent() async throws {
    let model = Model()
    model.check(load: { ([Item(id: "a"), Item(id: "b")], false) }, message: { _ in "failed" })
    await model.waitForCheck()
    do {
      try await model.installBundled("a") { throw Failure.offline }
      XCTFail("Failed restore should report the error")
    } catch Failure.offline {}
    XCTAssertTrue(model.installing.isEmpty)
    XCTAssertEqual(model.revision("a"), 0)
    XCTAssertEqual(model.updates.map(\.id), ["a", "b"])
    try await model.installBundled("a") {
      XCTAssertTrue(model.installing.contains("a"))
      model.checkSite("a", load: { XCTFail("Unexpected concurrent check"); return ([], false) }, message: { _ in "failed" })
    }
    XCTAssertEqual(model.updates.map(\.id), ["b"])
    XCTAssertEqual(model.revision("a"), 1)
    XCTAssertEqual(model.revision("b"), 0)
    XCTAssertTrue(model.shouldCheck("a"))
    try await model.install(model.updates) { _ in } changed: { XCTAssertEqual($0, ["b"]) }
    XCTAssertNil(model.status)
    model.checkSite("a", load: { ([Item(id: "a")], false) }, message: { _ in "failed" })
    await model.waitForCheck()
    XCTAssertEqual(model.updates.map(\.id), ["a"])
  }

  @MainActor func testRecheckedOfferCannotBeInstalledWithOldConfirmation() async throws {
    struct Version: Identifiable {
      let id = "site"
      let version: Int
    }
    let model = SiteUpdateModel<Version> { $0.version == $1.version }
    model.check(load: { ([Version(version: 1)], false) }, message: { _ in "failed" })
    await model.waitForCheck()
    let snapshot = model.updates
    model.checkSite("site", load: { ([Version(version: 2)], false) }, message: { _ in "failed" })
    await model.waitForCheck()
    do {
      try await model.install(snapshot) { _ in XCTFail("Stale offer") } changed: { _ in XCTFail() }
      XCTFail("Confirmation must match")
    } catch SiteUpdateModel<Version>.InstallError.changed {}
    XCTAssertEqual(model.offer("site")?.version, 2)
    let candidate = model.updates
    try await model.install(candidate) { _ in throw Failure.offline } changed: { _ in XCTFail() }
    XCTAssertEqual(model.status, .partial)
    XCTAssertTrue(model.failed("site"))
    XCTAssertEqual(model.updates.count, 1)
    try await model.install(candidate) { _ in } changed: { XCTAssertEqual($0, ["site"]) }
    XCTAssertFalse(model.failed("site"))
    XCTAssertEqual(model.status, .current)
  }
}
