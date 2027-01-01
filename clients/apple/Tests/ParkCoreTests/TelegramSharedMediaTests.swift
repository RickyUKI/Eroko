import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class TelegramSharedMediaTests: XCTestCase {
    private let group = TelegramWeb.JoinedChat(id: "-42", title: "News", isGroup: true, latestID: nil)
    private let channel = TelegramWeb.JoinedChat(id: "-42", title: "News", isGroup: false, latestID: nil)

    private func item(_ id: Int, time: String? = nil, flags: String = "", peer: String = "-42") -> String {
        """
        <div class="search-super-item grid-item \(flags)" data-peer-id="\(peer)" data-mid="\(id)" data-timestamp="1710000000">
          <canvas class="grid-item-media" width="16" height="16"></canvas>
          \(time.map { "<span class='video-time'>\($0)</span>" } ?? "")
        </div>
        """
    }

    // Synthetic Web K DOM. A phone hides the chat header after opening the
    // profile, and groups can initially show Members instead of Media.
    @MainActor private func document(_ items: String, isGroup: Bool = true) async throws -> WKWebView {
        #if os(macOS)
        _ = NSApplication.shared
        #endif
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: config)
        view.loadHTMLString("""
          <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'">
          <body><div id="column-center"><div class="chat" data-peer-id="-42">
            <div class="topbar"><div class="chat-info">
              <div class="user-title"><span class="peer-title" data-peer-id="-42">News</span></div>
              <div class="bottom"><div class="info">42 \(isGroup ? "members" : "subscribers")</div></div>
            </div></div>
          </div></div>
          <div id="column-right" hidden><div class="profile-container"><div class="profile-content">
            <div class="profile-name"><span class="peer-title" data-peer-id="-42">News</span></div>
            <div class="search-super scrollable-y">
              <div class="search-super-tabs"><button>Members</button><button id="media">Media</button></div>
              <div class="search-super-tabs-container">
                <div class="search-super-container-members">\(item(50, peer: "-79"))</div>
                <div class="search-super-container-media" hidden>
                  <div class="search-super-content-media">\(items)</div>
                </div>
              </div>
            </div>
          </div></div></div></body>
          """, baseURL: TelegramWeb.home)
        let route = isGroup ? group.id : "@News_1"
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard !view.isLoading else { continue }
            if view.url?.fragment == route { return view }
            if view.url == TelegramWeb.home {
                _ = try await view.callAsyncJavaScript("""
                  const onTap = (sel, fn) => {
                    for (const kind of ['click','mousedown']) document.querySelector(sel).addEventListener(kind, fn);
                  };
                  onTap('.chat-info', () => {
                    document.querySelector('#column-center').hidden = true;
                    document.querySelector('#column-right').hidden = false;
                  });
                  onTap('#media', () => {
                    const pane = document.querySelector('.search-super-container-media');
                    pane.hidden = false;
                    pane.classList.add('active');
                    document.querySelector('#media').classList.add('active');
                  });
                  location.hash = route;
                  """, arguments: ["route": route], in: nil, contentWorld: .page)
            }
        }
        throw URLError(.timedOut)
    }

    @MainActor func testGroupMediaPaginatesAcrossOverlapAndScrollWithNoRenderedBubbles() async throws {
        let content = (4...19).map { item($0) }.joined() + item(20, time: "2:07")
        let view = try await document(content)
        let first = try await TelegramWeb.sharedMedia(in: view, chat: group, before: nil, profileID: nil)
        XCTAssertEqual(first.messages.map(\.id), (6...20).reversed().map(String.init))
        XCTAssertEqual(first.cursor, "6")
        XCTAssertTrue(first.more)
        XCTAssertEqual(first.durations, ["20": "2:07"])
        XCTAssertEqual(first.messages.first?.media.first?.isVideo, true)
        XCTAssertTrue(first.messages.allSatisfy {
            $0.media.count == 1 && $0.media.first?.attachmentID == $0.id && $0.media.first?.thumbnail != nil
        })
        let second = try await TelegramWeb.sharedMedia(in: view, chat: group, before: first.cursor, profileID: nil)
        XCTAssertEqual(second.messages.map(\.id), ["5", "4"])
        _ = try await view.callAsyncJavaScript("""
          document.querySelector('.scrollable-y').addEventListener('scroll', () => {
            document.querySelector('.search-super-content-media').innerHTML = older;
          }, {once:true});
          """, arguments: ["older": item(4) + item(2, time: "1:02:03") + item(1)], in: nil, contentWorld: .page)
        let third = try await TelegramWeb.sharedMedia(in: view, chat: group, before: second.cursor, profileID: nil)
        XCTAssertEqual(third.messages.map(\.id), ["2", "1"])
        XCTAssertEqual(third.durations, ["2": "1:02:03"])
        XCTAssertEqual(third.cursor, "1")
        let end = try await TelegramWeb.sharedMedia(in: view, chat: group, before: third.cursor, profileID: nil)
        XCTAssertFalse(end.more)
        XCTAssertTrue(end.messages.isEmpty)
    }

    @MainActor func testChannelSkipsUnavailableCellsAndDoesNotStopAtProtectedBatch() async throws {
        let flags = ["is-paid-media", "media-spoiler", "no-forwards", "is-deleted", "is-protected"]
        let inaccessible = (3...17).map { item($0, flags: flags[$0 % flags.count]) }.joined()
        let view = try await document(inaccessible + item(2, time: "GIF") + item(1), isGroup: false)
        let first = try await TelegramWeb.sharedMedia(in: view, chat: channel, before: nil, profileID: nil)
        XCTAssertTrue(first.messages.isEmpty)
        XCTAssertTrue(first.more)
        XCTAssertEqual(first.cursor, "3")
        let second = try await TelegramWeb.sharedMedia(in: view, chat: channel, before: first.cursor, profileID: nil)
        XCTAssertEqual(second.messages.map(\.id), ["1"])
        XCTAssertTrue(second.durations.isEmpty)
    }

    @MainActor private func assertDenied(_ view: WKWebView, before: String?, profileID: UUID? = nil,
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await TelegramWeb.sharedMedia(in: view, chat: group, before: before, profileID: profileID)
            XCTFail("Expected access denial", file: file, line: line)
        } catch SourceFailure.AccessDenied {}
    }

    @MainActor func testRequiresPinnedSessionAndRechecksProfileAndGridForEveryPage() async throws {
        let view = try await document(item(2))
        try await assertDenied(view, before: nil, profileID: UUID())
        try await assertDenied(view, before: "3")
        let page = try await TelegramWeb.sharedMedia(in: view, chat: group, before: nil, profileID: nil)
        XCTAssertEqual(page.cursor, "2")
        for mutation in [
            "profile.dataset.peerId = '-43'",
            "profile.dataset.peerId = '-42'; profile.dataset.threadId = '1'",
            "delete profile.dataset.threadId; chat.classList.add('no-forwards')",
            "chat.classList.remove('no-forwards'); grid.parentElement.classList.add('is-protected')",
            "grid.parentElement.classList.remove('is-protected'); grid.firstElementChild.dataset.peerId = '-43'",
            "grid.firstElementChild.dataset.peerId = '-42'; grid.replaceWith(grid.cloneNode(true))"
        ] {
            _ = try await view.callAsyncJavaScript("""
              const profile = document.querySelector('.profile-name .peer-title'), chat = document.querySelector('.chat');
              const grid = document.querySelector('.search-super-content-media');
              \(mutation);
              """, arguments: [:], in: nil, contentWorld: .page)
            try await assertDenied(view, before: page.cursor)
        }
    }

    @MainActor func testGridCannotUsePosterOrDifferentViewerAsPhoto() async throws {
        let view = try await document(item(9) + item(8))
        _ = try await TelegramWeb.sharedMedia(in: view, chat: group, before: nil, profileID: nil)
        let arguments: [String: Any] = [
            "expectedID": group.id, "expectedGroup": true, "fragment": group.id,
            "isGrid": true, "mediaMid": "9", "selectedMember": "9", "operation": "image",
            "viewerApproved": false, "streamKey": "test"
        ]
        let script = TelegramWeb.timelineDOM + TelegramWeb.gridDOM + TelegramTimelineMedia.mediaScript
        let poster = try await view.callAsyncJavaScript(script, arguments: arguments, in: nil,
                                                        contentWorld: .defaultClient) as? [String: Any]
        XCTAssertEqual(poster?["waiting"] as? Bool, true)
        XCTAssertNil(poster?["data"])
        _ = try await view.callAsyncJavaScript("""
          const grid = document.querySelector('.search-super-content-media');
          window.appMediaViewer = {target:{peerId: -42,mid: 8,element:grid.lastElementChild}};
          grid.firstElementChild.classList.add('no-forwards');
          """, arguments: [:], in: nil, contentWorld: .page)
        let status = try await view.callAsyncJavaScript(TelegramTimelineMedia.viewerScript,
            arguments: ["expectedID": group.id, "member": "9", "closing": false], in: nil, contentWorld: .page)
        XCTAssertEqual(status as? String, "mismatch")
        let blocked = try await view.callAsyncJavaScript(script, arguments: arguments, in: nil,
                                                         contentWorld: .defaultClient) as? [String: Any]
        XCTAssertEqual(blocked?["restricted"] as? Bool, true)
    }

    func testGridRejectsAttachmentMismatchAndOutOfWindowResults() throws {
        func batch(id: String = "4", member: String = "4", cursor: String = "4", time: String = "1:00") throws -> String {
            let rows = #"[{"id":"\#(id)","text":"","media":[{"attachmentID":"\#(member)","isVideo":true}]}]"#
            let value: [String: Any] = ["rows": rows, "cursor": cursor, "durations": [id: time]]
            let data = try JSONSerialization.data(withJSONObject: value)
            return String(decoding: data, as: UTF8.self)
        }
        XCTAssertThrowsError(try TelegramWeb.decodeGrid(batch(member: "5"), before: nil))
        XCTAssertThrowsError(try TelegramWeb.decodeGrid(batch(cursor: "5"), before: nil))
        XCTAssertThrowsError(try TelegramWeb.decodeGrid(batch(), before: "4"))
        XCTAssertThrowsError(try TelegramWeb.decodeGrid(batch(), before: "005"))
        XCTAssertThrowsError(try TelegramWeb.decodeGrid(batch(), before: "9007199254740992"))
        XCTAssertThrowsError(try TelegramWeb.decodeGrid(batch(id: "5", member: "5"), before: "5"))
        let page = try TelegramWeb.decodeGrid(batch(time: "5:60"), before: "5")
        XCTAssertTrue(page.durations.isEmpty)
    }
}
