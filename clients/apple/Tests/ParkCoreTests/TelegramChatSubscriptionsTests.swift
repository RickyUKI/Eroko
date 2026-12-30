import Foundation
import XCTest
@testable import ParkCore

final class TelegramChatSubscriptionsTests: XCTestCase {
  private func chat(_ id: String = "-42", _ mid: String?, group: Bool = true) -> TelegramWeb.JoinedChat {
    .init(id: id, title: "Local", isGroup: group, latestID: mid)
  }

  @MainActor func testLocalChatMarkersSurviveReopenAndNeverMoveBackwards() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TelegramChatSubscriptions(directory: root)
    XCTAssertTrue(try store.add(chat("-42", "90")))
    XCTAssertFalse(try store.add(chat("-42", "96")))
    let target = try XCTUnwrap(store.targets.first)
    XCTAssertFalse(target.updated)
    XCTAssertFalse(try store.observe(chat("-43", "100"), expected: target, opened: false))
    XCTAssertFalse(try store.observe(chat("-42", "100", group: false), expected: target, opened: false))
    XCTAssertFalse(try store.observe(chat("-42", nil), expected: target, opened: false))
    XCTAssertFalse(try store.observe(chat("-42", "12"), expected: target, opened: false))
    XCTAssertTrue(try store.observe(chat("-42", "100"), expected: target, opened: false))
    let restored = TelegramChatSubscriptions(directory: root)
    XCTAssertEqual(restored.updates.map(\.id), ["-42"])
    XCTAssertEqual(restored.targets.first?.latest, 100)
    XCTAssertEqual(restored.targets.first?.updated, true)
    XCTAssertTrue(try restored.observe(chat("-42", "100"), expected: target, opened: false))
    XCTAssertEqual(restored.targets.first?.updated, true)
    XCTAssertFalse(try restored.observe(chat("-42", "99"), expected: target, opened: true))
    XCTAssertEqual(restored.updates.count, 1)
    XCTAssertTrue(try restored.observe(chat("-42", "100"), expected: target, opened: true))
    XCTAssertTrue(restored.updates.isEmpty)
    XCTAssertEqual(restored.targets.first?.updated, false)
    try restored.remove(target)
    XCTAssertFalse(try restored.observe(chat("-42", "101"), expected: target, opened: false))
    XCTAssertTrue(TelegramChatSubscriptions(directory: root).targets.isEmpty)
  }

  func testPublicPreviewDoesNotDiagnoseWebLoginOrSwallowOtherFailures() {
    func target(_ code: String, source: String = "telegram", enabled: Bool = true,
                name: String = "example_news") -> SubscriptionUpdates.Target {
      .init(id: "test", label: "Example", error: code, source: source, target: name,
            dimension: "posts", notify: false, enabled: enabled)
    }
    XCTAssertTrue(target("LOGIN_REQUIRED").telegramPreviewUnavailable)
    XCTAssertEqual(target("LOGIN_REQUIRED").checkStatus, "此频道没有公开预览，点按读取消息")
    XCTAssertEqual(target("LOGIN_REQUIRED", name: "channel:12345").checkStatus, "公开预览不可用，请从已加入的频道中查找。")
    XCTAssertFalse(target("LOGIN_REQUIRED", source: "other").telegramPreviewUnavailable)
    XCTAssertFalse(target("LOGIN_REQUIRED", enabled: false).telegramPreviewUnavailable)
    XCTAssertEqual(target("LOGIN_REQUIRED", enabled: false).checkStatus, "检查已暂停")
    XCTAssertEqual(target("NETWORK").checkStatus, "网络连接失败")
    let restricted = target("LOGIN_REQUIRED")
    XCTAssertTrue(SubscriptionUpdates(targets: [target(""), restricted], events: []).onlyTelegramPreviewFailures)
    XCTAssertFalse(SubscriptionUpdates(targets: [], events: []).onlyTelegramPreviewFailures)
    XCTAssertFalse(SubscriptionUpdates(targets: [restricted, target("HTTP")], events: []).onlyTelegramPreviewFailures)
    for code in ["HTTP", "NOT_FOUND", "PARSE", "UNKNOWN"] {
      XCTAssertFalse(target(code).telegramPreviewUnavailable)
      XCTAssertFalse(target(code).checkStatus.contains(code))
    }
  }

  @MainActor func testPrivateChannelWithoutMarkerEstablishesBaselineAndClears() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TelegramChatSubscriptions(directory: root)
    for key in ["42", "https://t.me/+invite", "-0", "-42#other", "@name"] {
      XCTAssertThrowsError(try store.add(chat(key, nil, group: false)))
    }
    XCTAssertTrue(try store.add(chat("-420", nil, group: false)))
    let target = try XCTUnwrap(store.targets.first)
    XCTAssertTrue(try store.observe(chat("-420", "5", group: false), expected: target, opened: false))
    XCTAssertEqual(store.targets.first?.updated, false)
    XCTAssertTrue(try store.observe(chat("-420", "6", group: false), expected: target, opened: false))
    XCTAssertEqual(store.targets.first?.updated, true)
    try store.clear()
    XCTAssertTrue(TelegramChatSubscriptions(directory: root).targets.isEmpty)
  }
}
