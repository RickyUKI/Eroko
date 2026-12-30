import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class TelegramChannelLinkTests: XCTestCase {
    private let channel = TelegramWeb.JoinedChannel(id: "-42", title: "News")

    func testPublicHandlesAndPostLinksNormalizeToTheSameTarget() {
        for input in ["News_1", " @News_1\n", "https://t.me/NEWS_1", "https://t.me/News_1/",
                      "https://telegram.me/News_1", "https://www.t.me/News_1",
                      "https://t.me/s/NEWS_1", "https://t.me/News_1/17", "HTTPS://T.ME/s/News_1/17/"] {
            XCTAssertEqual(TelegramWeb.subscriptionUsername(input), "news_1", input)
        }
        XCTAssertEqual(TelegramWeb.subscriptionUsername("@abcd"), "abcd")
        let max = String(repeating: "x", count: 32)
        XCTAssertEqual(TelegramWeb.subscriptionUsername(max), max)
    }

    func testPrivateInvitesReservedRoutesAndUntrustedInputsAreRejected() {
        for input in ["", "abc", String(repeating: "x", count: 33), "12345", "-100345", "channel:12345",
                      "@@News_1", "@news 1", "new\u{200B}s", "news.example", "http://t.me/news",
                      "https://t.me.evil.invalid/news", "https://x@t.me/news", "https://t.me:443/news",
                      "https://t.me/%6Eews", "https://t.me/s//news", "https://t.me/@news",
                      "https://t.me/+Abc123", "https://t.me/c/12345/678", "https://t.me/joinchat/12345",
                      "https://t.me/s/Share/123", "@login", "addlist", "https://t.me/boost/123",
                      "https://t.me/news/0", "https://t.me/news/12/13", "https://t.me/news?start=x",
                      "https://t.me/news#other"] {
            XCTAssertNil(TelegramWeb.subscriptionUsername(input), input)
        }
    }

    @MainActor private func document(at origin: String = "https://web.telegram.org/k/") async throws -> WKWebView {
        #if os(macOS)
        _ = NSApplication.shared
        #endif
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: config)
        let url = try XCTUnwrap(URL(string: origin))
        view.loadHTMLString("""
          <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'">
          <body><div id="column-center"><div class="chat tabs-tab">
            <div class="topbar"><div class="chat-info-container"><div class="chat-info"><div class="person"><div class="content">
              <div class="top"><div class="user-title">
              <span class="peer-title" data-peer-id="-42" data-thread-id="0">News</span>
              </div></div>
              <div class="bottom"><div class="info"><span class="i18n"></span></div></div>
            </div></div></div></div></div>
            <div class="bubbles"><a href="https://t.me/other">@other</a></div>
          </div></div></body>
          """, baseURL: url)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard !view.isLoading else { continue }
            if view.url?.fragment == "@News_1" { return view }
            if view.url == url {
                _ = try await view.callAsyncJavaScript("location.hash = '@News_1';", arguments: [:], in: nil, contentWorld: .page)
            }
        }
        throw URLError(.timedOut)
    }

    func testLocalChatURLsCannotBeConvertedToPublicTargets() throws {
        let url = try XCTUnwrap(TelegramWeb.chatURL(id: "-4281"))
        XCTAssertEqual(url.absoluteString, "https://web.telegram.org/k/#-4281")
        XCTAssertTrue(TelegramWeb.allows(url))
        XCTAssertNil(TelegramWeb.subscriptionUsername(url.absoluteString))
        for input in ["42", "-0", "-042", "-4.2", "@name", "-42#-1", "-42/path", "-42?extra", "-42\n", "-12345678901234567"] {
            XCTAssertNil(TelegramWeb.chatURL(id: input), input)
        }
    }

    @MainActor func testDirectOpenKeepsDiscussionGroupsSeparateFromPublicChannels() async throws {
        let view = try await document()
        let unverified = try await TelegramWeb.chatTarget(in: view, profileID: nil)
        XCTAssertEqual(unverified, .unavailable)
        let wrongStore = try await TelegramWeb.currentChat(in: view)
        XCTAssertEqual(wrongStore, .unavailable)
        for status in ["12 345 个订阅者", "1,234 位訂閱者", "1 subscriber", "3 subscribers", "登録者 4 人",
                       "구독자 5명", "6 suscriptores", "7 подписчиков", "٨ مشتركين"] {
            _ = try await view.callAsyncJavaScript("document.querySelector('.info span').textContent = wording;",
                                                   arguments: ["wording": status], in: nil, contentWorld: .page)
            let target = try await TelegramWeb.chatTarget(in: view, profileID: nil)
            XCTAssertEqual(target, .channel("news_1"), status)
        }
        for status in ["720 位成员，40 人在线", "123 位成員", "400 members, 12 online", "5 miembros", "5 участников",
                       "メンバー 2 人", "멤버 20명", "٧ أعضاء"] {
            _ = try await view.callAsyncJavaScript("document.querySelector('.info span').textContent = wording;",
                                                   arguments: ["wording": status], in: nil, contentWorld: .page)
            let target = try await TelegramWeb.chatTarget(in: view, profileID: nil)
            XCTAssertEqual(target, .chat(.init(id: "-42", title: "News", isGroup: true, latestID: nil)), status)
            let fromList = try await TelegramWeb.channelUsername(for: channel, in: view, profileID: nil)
            XCTAssertNil(fromList)
        }
        _ = try await view.callAsyncJavaScript("""
            document.querySelector('.peer-title').dataset.peerId = '42';
            document.querySelector('.info span').textContent = '900 subscribers';
            """, arguments: [:], in: nil, contentWorld: .page)
        let privateChat = try await TelegramWeb.chatTarget(in: view, profileID: nil)
        XCTAssertEqual(privateChat, .unavailable)
    }

    @MainActor func testProfilePublicLinkMustBelongToTheVisibleChannel() async throws {
        let view = try await document()
        _ = try await view.callAsyncJavaScript("""
            location.hash = '-42';
            document.body.insertAdjacentHTML('beforeend', `
              <div id="column-right"><div class="profile-container"><div class="profile-content">
                <div class="profile-name"><span class="peer-title" data-peer-id="-42">News</span></div>
                <div class="profile-subtitle"><span class="profile-subtitle-status">23 subscribers</span></div>
                <div class="row row-with-icon"><div class="row-title">t.me/other</div></div>
                <div class="row row-with-icon"><div class="row-title" id="public">t.me/News_1</div>
                  <div class="row-right"><button>QR</button></div></div>
              </div></div></div>`);
            """, arguments: [:], in: nil, contentWorld: .page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while view.url?.fragment != "-42", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let valid = try await TelegramWeb.chatTarget(in: view, profileID: nil)
        XCTAssertEqual(valid, .channel("news_1"))
        _ = try await view.callAsyncJavaScript("document.querySelector('.profile-name .peer-title').dataset.peerId = '-43';",
                                               arguments: [:], in: nil, contentWorld: .page)
        let stale = try await TelegramWeb.chatTarget(in: view, profileID: nil)
        XCTAssertEqual(stale, .unavailable)
        for change in [
            "document.querySelector('.profile-name .peer-title').dataset.peerId = '-42'; link.textContent = 't.me/+invite';",
            "link.textContent = 't.me/c/42/321';",
            "link.textContent = 't.me/News_1'; document.querySelector('.row-right').remove();"
        ] {
            _ = try await view.callAsyncJavaScript("const link = document.getElementById('public');" + change,
                                                   arguments: [:], in: nil, contentWorld: .page)
            let local = try await TelegramWeb.chatTarget(in: view, profileID: nil)
            XCTAssertEqual(local, .chat(.init(id: "-42", title: "News", isGroup: false, latestID: nil)), change)
        }
    }

    @MainActor func testCurrentChannelReadsOnlyRenderedMessageIDsFromMatchingChat() async throws {
        let view = try await document()
        _ = try await view.callAsyncJavaScript("""
            location.hash = '-42';
            document.querySelector('.info span').textContent = '138 个订阅者';
            document.querySelector('.bubbles').innerHTML = `
              <div class="bubbles-inner">
                <div class="bubble" data-peer-id="-42" data-mid="100">
                  <div class="bubble" data-peer-id="-42" data-mid="801">Quoted</div>
                </div>
                <div class="bubble" data-peer-id="-42" data-mid="99">Earlier</div>
                <div class="bubble" data-peer-id="-44" data-mid="876">Another channel</div>
                <div class="bubble is-sponsored" data-peer-id="-42" data-mid="899">Promotion</div>
                <div class="bubble is-sending" data-peer-id="-42" data-mid="910">Pending</div>
                <div class="bubble" data-peer-id="-42" data-mid="9007199254740992">Invalid</div>
                <div class="bubble" data-peer-id="-42" data-mid="922" hidden>Hidden</div>
              </div>
              <div class="bubbles-remover"><div class="bubble" data-peer-id="-42" data-mid="999"></div></div>`;
            """, arguments: [:], in: nil, contentWorld: .page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while view.url?.fragment != "-42", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let expected = TelegramWeb.ChatTarget.chat(.init(id: "-42", title: "News", isGroup: false, latestID: "100"))
        let channelTarget = try await TelegramWeb.chatTarget(in: view, profileID: nil)
        XCTAssertEqual(channelTarget, expected)
        let selected = try await TelegramWeb.chatTarget(in: view, profileID: nil, selection: channel)
        XCTAssertEqual(selected, expected)
        for change in [
            "chat.dataset.peerId = '-43';",
            "chat.dataset.peerId = '-42'; document.querySelector('.info span').textContent = '3 online';",
            "document.querySelector('.info span').textContent = '45 members'; chat.insertAdjacentHTML('beforeend', '<div class=chat-input-control><button class=\"btn-color-primary chat-input-control-button\">Join</button></div>');",
            "document.querySelector('.chat-input-control').remove(); document.querySelector('.peer-title').dataset.peerId = '-44';"
        ] {
            _ = try await view.callAsyncJavaScript("const chat = document.querySelector('.chat');" + change,
                                                   arguments: [:], in: nil, contentWorld: .page)
            let rejected = try await TelegramWeb.chatTarget(in: view, profileID: nil, localOnly: true)
            XCTAssertEqual(rejected, .unavailable, change)
        }
    }

    @MainActor func testCheckingLocalTargetKeepsNumericIdentityAfterPublicHandleAppears() async throws {
        let view = try await document()
        _ = try await view.callAsyncJavaScript("document.querySelector('.info span').textContent = '42 subscribers';",
                                               arguments: [:], in: nil, contentWorld: .page)
        let local = try await TelegramWeb.chatTarget(in: view, profileID: nil, localOnly: true)
        XCTAssertEqual(local, .chat(.init(id: "-42", title: "News", isGroup: false, latestID: nil)))
        let wrongStore = try await TelegramWeb.currentJoinedChat(in: view)
        XCTAssertNil(wrongStore)
    }

    @MainActor func testPublicChannelPreviewIsNotAJoinedChatEvenWithControlsBelowTheViewport() async throws {
        let view = try await document()
        _ = try await view.callAsyncJavaScript("""
            document.querySelector('.info span').textContent = '42 subscribers';
            document.querySelector('.bubbles').innerHTML = '<div class="bubble" data-peer-id="-42" data-mid="97">Preview</div>';
            document.querySelector('.chat').insertAdjacentHTML('beforeend', '<div id="controls"></div>');
            """, arguments: [:], in: nil, contentWorld: .page)
        for markup in [
            #"<div class="chat-input-control"><button class="chat-input-control-button btn-color-primary">Join</button></div>"#,
            #"<div class="popup-join-chat-invite">Join channel</div>"#
        ] {
            for below in [false, true] {
                let offscreen = try await view.callAsyncJavaScript("""
                    const controls = document.getElementById('controls');
                    controls.innerHTML = (below ? '<br>'.repeat(250) : '') + markup;
                    return controls.lastElementChild.getBoundingClientRect().top >= innerHeight;
                    """, arguments: ["below": below, "markup": markup], in: nil, contentWorld: .page)
                XCTAssertEqual(offscreen as? Bool, below)
                let target = try await TelegramWeb.chatTarget(in: view, profileID: nil, localOnly: true)
                XCTAssertEqual(target, .unavailable, markup)
            }
        }
        _ = try await view.callAsyncJavaScript("""
            document.getElementById('controls').innerHTML = `
              <div class="chat-input-control">
                <button class="chat-input-control-button">Mute</button>
                <button hidden class="chat-input-control-button btn-color-primary">Join</button>
              </div>
              <div class="popup-join-chat-invite" aria-hidden="true">Join channel</div>`;
            """, arguments: [:], in: nil, contentWorld: .page)
        let joined = try await TelegramWeb.chatTarget(in: view, profileID: nil, localOnly: true)
        XCTAssertEqual(joined, .chat(.init(id: "-42", title: "News", isGroup: false, latestID: "97")))
    }

    @MainActor func testOnlyTheSelectedVisibleChannelCanSupplyThePublicRoute() async throws {
        let view = try await document()
        let result = try await TelegramWeb.channelUsername(for: channel, in: view, profileID: nil)
        XCTAssertEqual(result, "news_1")
        let other = TelegramWeb.JoinedChannel(id: "-99", title: "News")
        let stale = try await TelegramWeb.channelUsername(for: other, in: view, profileID: nil)
        XCTAssertNil(stale)
        for change in [
            "title.dataset.threadId = '4';",
            "title.dataset.threadId = '0'; bar.hidden = true;",
            "bar.hidden = false; bar.after(bar.cloneNode(true));",
            "bar.remove(); document.body.classList.add('has-auth-pages');"
        ] {
            _ = try await view.callAsyncJavaScript("""
              const bar = document.querySelector('.topbar'), title = bar.querySelector('.peer-title');
              \(change)
              """, arguments: [:], in: nil, contentWorld: .page)
            let value = try await TelegramWeb.channelUsername(for: channel, in: view, profileID: nil)
            XCTAssertNil(value, change)
        }
    }

    @MainActor func testForeignOriginStoreAndPrivateOrMalformedFragmentsFailClosed() async throws {
        let foreign = try await document(at: "https://web.telegram.org.example.invalid/k/")
        let foreignValue = try await TelegramWeb.channelUsername(for: channel, in: foreign, profileID: nil)
        XCTAssertNil(foreignValue)
        let view = try await document()
        let wrongStore = try await TelegramWeb.publicUsername(for: channel, in: view)
        XCTAssertNil(wrongStore)
        for hash in ["", "-42", "News_1", "@joinchat", "@News_1/42", "@News_1?extra", "@News_1#x"] {
            _ = try await view.callAsyncJavaScript("location.hash = hash;", arguments: ["hash": hash], in: nil, contentWorld: .page)
            let value = try await TelegramWeb.channelUsername(for: channel, in: view, profileID: nil)
            XCTAssertNil(value, hash)
        }
    }
}
