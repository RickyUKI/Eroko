import XCTest
@testable import ParkCore

final class TelegramFeedTests: XCTestCase {
    private let channel = TelegramWeb.JoinedChat(id: "-42", title: "News", isGroup: false, latestID: nil)
    private let group = TelegramWeb.JoinedChat(id: "-39", title: "Group", isGroup: true, latestID: nil)

    private func message(_ id: Int, _ text: String, date: Double? = nil,
                         bytes: Int = 0) -> TelegramWeb.TimelineMessage {
        .init(id: String(id), text: text, date: date.map(Date.init(timeIntervalSince1970:)),
              media: bytes == 0 ? [] : [.init(isVideo: false, thumbnail: Data(count: bytes))])
    }

    func testPortableTargetsRequirePublicTelegramChannelAndExactRoute() throws {
        func portable(_ handle: String, source: String = "telegram", dimension: String = "posts") -> TelegramWeb.FeedTarget? {
            .init(subscription: .init(id: "target", label: "News", error: "", source: source,
                                      target: handle, dimension: dimension, notify: false, enabled: true))
        }
        XCTAssertNil(portable("-42"))
        XCTAssertNil(portable("t.me/+Invite123"))
        XCTAssertNil(portable("demo_channel", source: "other"))
        XCTAssertNil(portable("demo_channel", dimension: "author"))
        let target = try XCTUnwrap(portable("demo_channel"))
        let address = try XCTUnwrap(target.url)
        XCTAssertTrue(target.matches(channel, at: address))
        XCTAssertFalse(target.matches(group, at: address))
        XCTAssertFalse(target.matches(channel, at: TelegramWeb.page(channel: "another")))
        XCTAssertFalse(target.matches(channel, at: try XCTUnwrap(URL(string: "https://example.org/#@demo_channel"))))
    }

    func testLocalTargetChecksPeerAndChatKind() throws {
        let data = Data(#"{"id":"-39","title":"Group","isGroup":true,"updated":false}"#.utf8)
        let local = TelegramWeb.FeedTarget.local(try JSONDecoder().decode(TelegramChatSubscriptions.Target.self, from: data))
        let address = try XCTUnwrap(local.url)
        XCTAssertTrue(local.matches(group, at: address))
        XCTAssertFalse(local.matches(channel, at: address))
        XCTAssertFalse(local.matches(.init(id: "-39", title: "Group", isGroup: false, latestID: nil), at: address))
        let canonical = TelegramWeb.page(channel: "demo_channel")
        XCTAssertTrue(local.matches(group, at: canonical))
        XCTAssertFalse(local.matches(channel, at: canonical))
        XCTAssertFalse(local.matches(.init(id: "-38", title: "Group", isGroup: true, latestID: nil), at: canonical))
        XCTAssertFalse(local.matches(group, at: try XCTUnwrap(TelegramWeb.chatURL(id: "-38"))))
        XCTAssertFalse(local.matches(group, at: try XCTUnwrap(URL(string: "https://web.telegram.org/k/#@joinchat"))))
    }

    func testMergeByPeerAndMessageInsteadOfIDAlone() {
        var buffer = TelegramWeb.FeedBuffer()
        buffer.include([message(33, "old"), message(34, "one", date: 33)], from: channel)
        buffer.include([message(34, "two", date: 35)], from: group)
        buffer.include([message(34, "edited", date: 34)], from: channel)
        XCTAssertEqual(buffer.entries.map(\.id), ["-39/34", "-42/34", "-42/33"])
        XCTAssertEqual(buffer.entries.map(\.message.text), ["two", "edited", "old"])
    }

    func testKeepsNewestRowsWithinBothBudgets() {
        var buffer = TelegramWeb.FeedBuffer()
        buffer.include((1...120).map { message($0, "a") }, from: channel)
        XCTAssertEqual(buffer.entries.count, 100)
        XCTAssertEqual(buffer.entries.last?.message.id, "21")
        buffer.include((1...15).map { message($0, "b", date: Double($0), bytes: 1024 * 1024) }, from: group)
        XCTAssertEqual(buffer.entries.count, 11)
        XCTAssertEqual(buffer.entries.first?.message.id, "15")
    }
}
