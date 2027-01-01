import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class TelegramTimelineTests: XCTestCase {
    private let channel = TelegramWeb.JoinedChat(id: "-42", title: "News", isGroup: false, latestID: nil)

    private func bubble(_ id: Int, _ classes: String = "", peer: String = "-42",
                        text: String = "", attachment: String = "", timestamp: String = "1710000000") -> String {
        """
        <div class="bubble \(classes)" data-mid="\(id)" data-peer-id="\(peer)" data-timestamp="\(timestamp)">
          <div class="bubble-content-wrapper"><div class="bubble-content">
            <div class="message spoilers-container">\(text)</div>\(attachment)
          </div></div>
        </div>
        """
    }

    @MainActor private func document(_ rows: String, route: String = "@News_1",
                                     status: String = "42 subscribers") async throws -> WKWebView {
        #if os(macOS)
        _ = NSApplication.shared
        #endif
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: config)
        view.loadHTMLString("""
          <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:">
          <body><div id="column-center"><div class="chat" data-peer-id="-42">
            <div class="topbar"><div class="chat-info">
              <div class="user-title"><span class="peer-title" data-peer-id="-42">News</span></div>
              <div class="bottom"><div class="info">\(status)</div></div>
            </div></div>
            <div class="bubbles"><div class="bubbles-inner">\(rows)</div></div>
          </div></div></body>
          """, baseURL: TelegramWeb.home)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard !view.isLoading else { continue }
            if view.url?.fragment == route { return view }
            if view.url == TelegramWeb.home {
                _ = try await view.callAsyncJavaScript("location.hash = route;", arguments: ["route": route],
                                                       in: nil, contentWorld: .page)
            }
        }
        throw URLError(.timedOut)
    }

    @MainActor private func assertDenied(_ view: WKWebView, chat: TelegramWeb.JoinedChat,
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await TelegramWeb.timeline(in: view, chat: chat, profileID: nil)
            XCTFail("Expected access denial", file: file, line: line)
        } catch SourceFailure.AccessDenied {}
    }

    @MainActor func testPublicAlbumReadsOnlyOwnCaptionAndLocatesMediaInRenderedOrder() async throws {
        let album = """
          <div class="attachment">
            <div class="album-item" data-peer-id="-42" data-mid="7"><div class="album-item-media">
              <img class="media-photo" id="outside">
              <div class="media-container-aspecter">
                <img class="media-photo thumbnail"><img class="media-photo audio-thumb">
                <img class="media-photo" id="first">
              </div>
            </div></div>
            <div class="album-item" data-peer-id="-42" data-mid="8"><div class="album-item-media" id="second">
              <span class="video-time">0:15</span><img class="media-photo"><button class="inline-video-play">Play</button>
            </div></div>
          </div>
          """
        let caption = """
          <span class="reply">Quoted</span><span class="name">Name</span><blockquote>Quote</blockquote>One<br>Two<span class="time">12:59</span><span hidden>Hidden</span><div class="webpage">Preview</div>
          """
        let view = try await document(bubble(4, text: "Previous") + bubble(8, "is-album photo", text: caption, attachment: album))
        _ = try await view.callAsyncJavaScript("""
          const canvas = document.createElement('canvas');
          canvas.width = 40; canvas.height = 20;
          canvas.getContext('2d').fillRect(0,0,40,20);
          for (const img of document.querySelectorAll('img')) {
            img.src = canvas.toDataURL();
            await img.decode();
          }
          """, arguments: [:], in: nil, contentWorld: .page)
        _ = try await view.callAsyncJavaScript("""
          globalThis.encodes = 0;
          const encode = HTMLCanvasElement.prototype.toDataURL;
          HTMLCanvasElement.prototype.toDataURL = function(...args) {
            globalThis.encodes++;
            return encode.apply(this, args);
          };
          """, arguments: [:], in: nil, contentWorld: .defaultClient)
        for operation in ["ready", "attachment", "ready"] {
            let result = try await TelegramWeb.sample(in: view, chat: channel, profileID: nil, operation: operation,
                                                      mid: "8", index: 0, isVideo: false)
            XCTAssertEqual(result, "yes")
        }
        let messages = try await TelegramWeb.timeline(in: view, chat: channel, profileID: nil)
        let encodes = try await view.callAsyncJavaScript("return globalThis.encodes", arguments: [:], in: nil,
                                                         contentWorld: .defaultClient)
        XCTAssertEqual(encodes as? Int, 2)
        XCTAssertEqual(messages.map(\.id), ["8", "4"])
        let latest = try XCTUnwrap(messages.first)
        XCTAssertEqual(latest.text, "One\nTwo")
        XCTAssertEqual(latest.date?.timeIntervalSince1970, 1_710_000_000)
        XCTAssertEqual(latest.media.map(\.isVideo), [false, true])
        XCTAssertEqual(latest.media.map(\.attachmentID), ["7", "8"])
        for item in latest.media {
            let data = try XCTUnwrap(item.thumbnail)
            XCTAssertTrue(data.starts(with: [0xff, 0xd8, 0xff]))
            XCTAssertLessThanOrEqual(data.count, 65_536)
        }
        let located = try await view.callAsyncJavaScript(TelegramWeb.timelineDOM + """

          const ids = [mediaFor('8', 0, false)?.id, mediaFor('8', 1, true)?.id];
          if (mediaFor('8', 1, false) || mediaFor('8', 2, true) || mediaFor('7', 0, false)) return [];
          document.querySelector('.is-album').classList.add('no-forwards');
          if (mediaFor('8', 0, false)) return [];
          return ids;
          """, arguments: ["expectedID": "-42", "expectedGroup": false, "fragment": "@News_1"],
          in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(located as? [String], ["first", "second"])
    }

    @MainActor func testAlbumPhotoIDsSurviveReorderingAndTimeIncludesMilliseconds() async throws {
        let photos = (7...9).map { id in
            """
            <div class="album-item" data-peer-id="-42" data-mid="\(id)"><div class="album-item-media">
              <canvas class="canvas-thumbnail" width="8" height="8"></canvas>
              <canvas id="photo\(id)" class="media-photo" width="\(id * 10)" height="20"></canvas>
            </div></div>
            """
        }.joined()
        let album = bubble(9, "is-album photo", text: "Album", attachment: "<div class='attachment'>\(photos)</div>",
                           timestamp: "1710000000123")
        let view = try await document(bubble(4, text: "Old", timestamp: "171000000012") + album)
        let messages = try await TelegramWeb.timeline(in: view, chat: channel, profileID: nil)
        let latest = try XCTUnwrap(messages.first)
        XCTAssertEqual(try XCTUnwrap(latest.date).timeIntervalSince1970, 1_710_000_000.123, accuracy: 0.0001)
        XCTAssertNil(messages.last?.date)
        XCTAssertEqual(latest.media.map(\.attachmentID), ["7", "8", "9"])
        XCTAssertTrue(latest.media.allSatisfy { !$0.isVideo && $0.thumbnail != nil })
        let located = try await view.callAsyncJavaScript(TelegramWeb.timelineDOM + """

          const album = document.querySelector('.attachment');
          album.prepend(album.lastElementChild);
          const select = member => mediaFor('9', 0, false, undefined, member);
          return [mediaFor('9', 0, false)?.id, select('7')?.id, select('8')?.id, select('9')?.id,
                  select('4') === null ? 'missing' : 'wrong'];
          """, arguments: ["expectedID": "-42", "expectedGroup": false, "fragment": "@News_1"],
          in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(located as? [String], ["photo9", "photo7", "photo8", "photo9", "missing"])
        for update in ["item.dataset.mid = '7'", "item.dataset.mid = '9'; item.dataset.peerId = '-43'"] {
            _ = try await view.callAsyncJavaScript("const item = document.querySelector('.album-item'); " + update,
                                                   arguments: [:], in: nil, contentWorld: .page)
            let rows = try await TelegramWeb.timeline(in: view, chat: channel, profileID: nil)
            XCTAssertEqual(rows.first?.text, "Album")
            XCTAssertEqual(rows.first?.media.count, 0)
        }
    }

    @MainActor func testGroupSkipsOtherPeersPreviewsAndProtectedMessages() async throws {
        let group = TelegramWeb.JoinedChat(id: "-42", title: "News", isGroup: true, latestID: nil)
        let excluded = ["is-ephemeral", "forwarded", "is-sponsored", "is-date", "is-sending", "is-error",
                        "service", "is-expired", "is-blurred", "no-forwards", "is-spoiler-pending", "is-buy"]
        let rows = excluded.enumerated().map { bubble($0.offset + 10, $0.element, text: "Excluded") }.joined()
            + bubble(50, peer: "42", text: "Private") + bubble(51, peer: "-99", text: "Other")
            + bubble(52, text: "<span class='spoiler-text'>Spoiler</span>")
            + bubble(53, "video", attachment: "<div class='attachment'><div class='media-spoiler-container'>Spoiler</div></div>")
            + bubble(54, "photo", attachment: "<div class='attachment'><span class='extended-media-buy'>Paid</span></div>")
            + bubble(55, text: "<div class='reply'>Reply\(bubble(56, text: "Nested"))</div>Current")
        let view = try await document(rows, route: "-42", status: "800 位成员")
        let messages = try await TelegramWeb.timeline(in: view, chat: group, profileID: nil)
        XCTAssertEqual(messages.map(\.text), ["Current"])
        try await assertDenied(view, chat: channel)
    }

    @MainActor func testRenderedVideoLookupRechecksTheChatAfterNavigation() async throws {
        let attachment = """
          <div class="bubble__media-container">
            <video class="media-video" id="movie" width="40" height="30"></video>
          </div>
          """
        let view = try await document(bubble(9, "video", attachment: attachment), route: "-42")
        for operation in ["ready", "attachment"] {
            let status = try await TelegramWeb.sample(in: view, chat: channel, profileID: nil, operation: operation,
                                                      mid: "9", index: 0, isVideo: true)
            XCTAssertEqual(status, "yes")
        }
        let wrongType = try await TelegramWeb.sample(in: view, chat: channel, profileID: nil, operation: "attachment",
                                                      mid: "9", index: 0, isVideo: false)
        XCTAssertEqual(wrongType, "[]")
        let messages = try await TelegramWeb.timeline(in: view, chat: channel, profileID: nil)
        XCTAssertEqual(messages.first?.media.first?.isVideo, true)
        XCTAssertEqual(messages.first?.media.first?.attachmentID, "9")
        XCTAssertNil(messages.first?.media.first?.thumbnail)
        let checked = try await view.callAsyncJavaScript(TelegramWeb.timelineDOM + """

          if (mediaFor('9', 0, true)?.id !== 'movie') return false;
          const header = document.querySelector('.peer-title');
          header.dataset.peerId = '-43';
          if (mediaFor('9', 0, true)) return false;
          header.dataset.peerId = '-42';
          document.querySelector('.bubble').dataset.peerId = '-43';
          return mediaFor('9', 0, true) === null;
          """, arguments: ["expectedID": "-42", "expectedGroup": false, "fragment": "-42"],
          in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(checked as? Bool, true)
    }

    @MainActor func testEmptyMessageWaitsAndPreviousPeerRequiresPublicLink() async throws {
        let view = try await document(bubble(6))
        let ready = try await TelegramWeb.sample(in: view, chat: channel, profileID: nil, operation: "ready")
        XCTAssertEqual(ready, "[]")
        let stale = try await TelegramWeb.chatTarget(in: view, profileID: nil, localOnly: true, previousPeer: channel.id)
        XCTAssertEqual(stale, .unavailable)
        _ = try await view.callAsyncJavaScript("document.querySelector('.message').textContent = 'News';",
                                              arguments: [:], in: nil, contentWorld: .page)
        let populated = try await TelegramWeb.sample(in: view, chat: channel, profileID: nil, operation: "ready")
        XCTAssertEqual(populated, "yes")
    }

    @MainActor func testProtectedChatWrongAccountStalePeerAndInvitationAreRejected() async throws {
        let view = try await document(bubble(2, "no-forwards", text: "Protected"))
        do {
            _ = try await TelegramWeb.sample(in: view, chat: channel, profileID: nil, operation: "attachment", mid: "2")
            XCTFail("Expected denied attachment")
        } catch SourceFailure.AccessDenied {}
        try await assertDenied(view, chat: channel)
        do {
            _ = try await TelegramWeb.timeline(in: view, chat: channel)
            XCTFail("Expected wrong data store to be rejected")
        } catch SourceFailure.AccessDenied {}
        let another = TelegramWeb.JoinedChat(id: "-43", title: channel.title, isGroup: false, latestID: nil)
        try await assertDenied(view, chat: another)
        for update in [
            "document.querySelector('.bubble').classList.remove('no-forwards'); document.body.classList.add('has-auth-pages');",
            "document.body.classList.remove('has-auth-pages'); document.querySelector('.peer-title').dataset.peerId = '42';",
            "document.querySelector('.peer-title').dataset.peerId = '-42'; document.body.insertAdjacentHTML('beforeend', '<div class=popup-join-chat-invite>Join</div>');"
        ] {
            _ = try await view.callAsyncJavaScript(update, arguments: [:], in: nil, contentWorld: .page)
            try await assertDenied(view, chat: channel)
        }
    }

    @MainActor func testNewestFifteenRenderedMessagesAndTextBudget() async throws {
        let view = try await document((1...20).map { bubble($0, text: String(repeating: "a", count: 5_000)) }.joined())
        let messages = try await TelegramWeb.timeline(in: view, chat: channel, profileID: nil)
        XCTAssertEqual(messages.map(\.id), (6...20).reversed().map(String.init))
        XCTAssertTrue(messages.allSatisfy { $0.text.count == 4096 })
        _ = try await view.callAsyncJavaScript("document.querySelector('.bubbles').replaceChildren();",
                                               arguments: [:], in: nil, contentWorld: .page)
        let empty = try await TelegramWeb.timeline(in: view, chat: channel, profileID: nil)
        XCTAssertTrue(empty.isEmpty)
    }

    @MainActor func testHistoryFollowsMessageIDsAcrossTextAndUnsupportedRows() async throws {
        let recent = (21...35).map { bubble($0, text: "Text") }.joined()
        let middle = (2...20).map { bubble($0, "forwarded", text: "Excluded") }.joined()
        let photo = bubble(1, "photo", attachment: "<div class='attachment'><canvas class='media-photo'></canvas></div>")
        let view = try await document(photo + middle + recent)
        let first = try await TelegramWeb.olderTimeline(in: view, chat: channel, before: nil, profileID: nil)
        XCTAssertEqual(first.messages.map(\.id), (21...35).reversed().map(String.init))
        XCTAssertTrue(first.more)
        XCTAssertEqual(first.cursor, "21")
        let second = try await TelegramWeb.olderTimeline(in: view, chat: channel, before: first.cursor, profileID: nil)
        XCTAssertEqual(second.messages.map(\.id), ["1"])
        XCTAssertNotNil(second.messages.first?.media.first?.thumbnail)
        XCTAssertFalse(second.more)
        let skipped = try await TelegramWeb.locateTimeline(in: view, chat: channel, mid: "5", profileID: nil)
        XCTAssertFalse(skipped)
    }

    @MainActor func testHistoryWaitsForLazyAlbumBeforeAdvancingCursor() async throws {
        let view = try await document(bubble(2, "is-album photo", text: "Caption", attachment: "<div class='attachment'></div>"))
        let pending = try await TelegramWeb.sample(in: view, chat: channel, profileID: nil, operation: "history", attempt: 2)
        XCTAssertEqual(pending, "[]")
        let album = (1...2).map { id in
            """
            <div class="album-item" data-peer-id="-42" data-mid="\(id)"><div class="album-item-media">
              <canvas class="media-photo"></canvas>
            </div></div>
            """
        }.joined()
        _ = try await view.callAsyncJavaScript("document.querySelector('.attachment').innerHTML = html;",
                                               arguments: ["html": album], in: nil, contentWorld: .defaultClient)
        let page = try await TelegramWeb.olderTimeline(in: view, chat: channel, before: nil, profileID: nil)
        XCTAssertEqual(page.messages.first?.media.compactMap(\.attachmentID), ["1", "2"])
    }

    @MainActor func testVirtualizedGroupReachesLatestLoadsOlderAndRelocatesEvictedMedia() async throws {
        let group = TelegramWeb.JoinedChat(id: "-42", title: "News", isGroup: true, latestID: nil)
        let album = "<div class='attachment'><canvas class='media-photo'></canvas></div>"
        let recent = bubble(8, text: "Eight") + bubble(9, "photo", attachment: album)
        let earlier = bubble(1, "photo", attachment: album) + bubble(8, text: "Eight")
        let view = try await document(earlier, route: "-42", status: "35 members")
        _ = try await view.callAsyncJavaScript("""
          const chat = document.querySelector('.chat'), scroller = document.querySelector('.bubbles-inner');
          scroller.classList.add('bubbles-scrollable');
          chat.classList.add('is-go-down-visible');
          const jump = document.createElement('button');
          jump.className = 'bubbles-go-down bubbles-corner-button chat-secondary-button';
          jump.textContent = 'Latest';
          chat.prepend(jump);
          jump.onclick = () => {
            scroller.innerHTML = recent;
            chat.classList.remove('is-go-down-visible');
          };
          Object.defineProperty(scroller, 'scrollHeight', {get: () => 500});
          Object.defineProperty(scroller, 'scrollTop', {
            get: () => 500,
            set: value => { scroller.innerHTML = value === 0 ? earlier : recent; }
          });
          """, arguments: ["recent": recent, "earlier": earlier], in: nil, contentWorld: .defaultClient)
        let first = try await TelegramWeb.olderTimeline(in: view, chat: group, before: nil, profileID: nil)
        XCTAssertEqual(first.messages.map(\.id), ["9", "8"])
        XCTAssertTrue(first.more)
        let next = try await TelegramWeb.olderTimeline(in: view, chat: group, before: first.cursor, profileID: nil)
        XCTAssertEqual(next.messages.map(\.id), ["1"])
        XCTAssertFalse(next.more)
        let found = try await TelegramWeb.locateTimeline(in: view, chat: group, mid: "9", profileID: nil)
        XCTAssertTrue(found)
        let previous = try await TelegramWeb.locateTimeline(in: view, chat: group, mid: "1", profileID: nil)
        XCTAssertTrue(previous)
    }

    @MainActor func testHistoryRejectsOtherPeerAndProtectedRowsDuringPagination() async throws {
        let view = try await document(bubble(4, text: "Old"))
        _ = try await view.callAsyncJavaScript("""
          const scroller = document.querySelector('.bubbles-inner');
          scroller.classList.add('bubbles-scrollable');
          Object.defineProperty(scroller, 'scrollTop', {
            get: () => 0, set: () => { document.querySelector('.peer-title').dataset.peerId = '-99'; }
          });
          """, arguments: [:], in: nil, contentWorld: .defaultClient)
        do {
            _ = try await TelegramWeb.olderTimeline(in: view, chat: channel, before: "4", profileID: nil)
            XCTFail("Expected a changed chat to abort pagination")
        } catch SourceFailure.AccessDenied {}
        let restricted = try await document(bubble(8, "no-forwards", text: "Protected"))
        do {
            _ = try await TelegramWeb.locateTimeline(in: restricted, chat: channel, mid: "8", profileID: nil)
            XCTFail("Expected a protected chat to be rejected")
        } catch SourceFailure.AccessDenied {}
    }

    func testHistoryRejectsNonAdvancingOrOutOfWindowCursors() throws {
        let json = #"{"rows":[{"id":"8","text":"News","media":[]}],"cursor":"8","more":true}"#
        XCTAssertThrowsError(try TelegramWeb.decodeHistory(json, before: "8"))
        XCTAssertThrowsError(try TelegramWeb.decodeHistory(json, before: "009"))
        let skipped = json.replacingOccurrences(of: #""cursor":"8""#, with: #""cursor":"9""#)
        XCTAssertThrowsError(try TelegramWeb.decodeHistory(skipped, before: "10"))
        let newer = json.replacingOccurrences(of: #""id":"8""#, with: #""id":"10""#)
        XCTAssertThrowsError(try TelegramWeb.decodeHistory(newer, before: "10"))
    }

    func testMalformedAndExcessiveTimelinePayloadsAreRejected() throws {
        let valid = #"{"id":"12","text":"News","media":[]}"#
        let invalid = #"[{"id":"2","text":"","media":[{"isVideo":true,"thumbnail":"invalid"}]}]"#
        XCTAssertThrowsError(try TelegramWeb.decodeTimeline("[\(valid),\(valid)]"))
        XCTAssertThrowsError(try TelegramWeb.decodeTimeline(invalid))
        for id in ["0", "01", "-1", "9007199254740992", "2"] {
            let duplicateOrInvalid = """
            [{"id":"2","text":"","media":[{"isVideo":false,"attachmentID":"2"},{"isVideo":false,"attachmentID":"\(id)"}]}]
            """
            XCTAssertThrowsError(try TelegramWeb.decodeTimeline(duplicateOrInvalid), id)
        }
        XCTAssertThrowsError(try TelegramWeb.decodeTimeline(String(repeating: "a", count: 2_000_001)))
        var payload = Data([0xff, 0xd8, 0xff])
        payload.append(Data(repeating: 0, count: 65_533))
        let item = #"{"isVideo":false,"thumbnail":"\#(payload.base64EncodedString())"}"#
        let media = Array(repeating: item, count: 9).joined(separator: ",")
        let overBudget = #"[{"id":"2","text":"","media":[\#(media)]},{"id":"1","text":"","media":[\#(media)]}]"#
        XCTAssertLessThan(overBudget.utf8.count, 2_000_000)
        XCTAssertThrowsError(try TelegramWeb.decodeTimeline(overBudget))
    }
}
