import XCTest
@testable import ParkCore

final class SubscriptionBrowseTests: XCTestCase {
  private let source = #"[{"id":"sunrise","label":"晨光 · @sunrise"},{"id":"blue_hour","label":"暮色日记 · @blue_hour"},{"id":"blue_hour"},{"id":""}]"#

  func testLegacyListAndHandles() throws {
    for term in ["@BLUE_hour", "  ＠blue_hour  ", "暮色", "blue"] {
      let page = try SubscriptionJoinedPage.decode(source, query: term, cursor: nil)
      XCTAssertEqual(page.rows.map(\.id), ["blue_hour"])
      XCTAssertNil(page.next)
    }
    XCTAssertEqual(try SubscriptionJoinedPage.decode(source, query: "", cursor: nil).rows.count, 2)
  }

  func testEmptyFilteredPageStillAdvances() throws {
    let raw = #"{"targets":\#(source),"cursor":"next","hasNext":true,"queryApplied":false}"#
    let page = try SubscriptionJoinedPage.decode(raw, query: "not_present", cursor: nil)
    XCTAssertTrue(page.rows.isEmpty)
    XCTAssertEqual(page.next, "next")
    XCTAssertThrowsError(try SubscriptionJoinedPage.decode(raw, query: "", cursor: "next"))
    XCTAssertThrowsError(try SubscriptionJoinedPage.decode(#"{"targets":[],"hasNext":true}"#, query: "", cursor: nil))
  }

  func testTerminalCursorAndServerSideSearch() throws {
    let raw = #"{"targets":[{"id":"1234"}],"hasNext":false,"cursor":"end","queryApplied":true}"#
    let page = try SubscriptionJoinedPage.decode(raw, query: "kept by server", cursor: "end")
    XCTAssertEqual(page.rows.map(\.id), ["1234"])
    XCTAssertNil(page.next)
  }
}
