import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class TelegramJoinedChannelsTests: XCTestCase {
    private typealias Channel = TelegramWeb.JoinedChannel

    private func row(_ id: String, _ title: String, labelID: String? = nil, attributes: String = "") -> String {
        """
        <a class="chatlist-chat chatlist-chat-abitbigger" data-peer-id="\(id)" \(attributes)>
          <div class="dialog-title"><div class="user-title">
            <span class="peer-title" data-peer-id="\(labelID ?? id)">\(title)</span>
          </div></div>
          <div class="dialog-subtitle">Ignore this subtitle</div>
        </a>
        """
    }

    private func group(_ heading: String, _ rows: String, classes: String = "") -> String {
        """
        <div class="sidebar-left-section-container search-group search-group-channels \(classes)">
          <div class="sidebar-left-section search-group-inner">
            <div class="sidebar-left-section-content search-group-content">
              <div class="sidebar-left-h2 sidebar-left-section-name"><span class="i18n">\(heading)</span>
                <div class="sidebar-left-section-name-right"><span class="i18n">Show More</span></div>
              </div>
              <ul class="chatlist" role="presentation">\(rows)</ul>
            </div>
          </div>
        </div>
        """
    }

    @MainActor private func document(_ groups: String, at url: URL = TelegramWeb.home) async throws -> WKWebView {
        #if os(macOS)
        _ = NSApplication.shared
        #endif
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        view.loadHTMLString("""
          <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'">
          <body><div id="page-chats"><div id="column-left"><div class="item-main active">
            <div class="main-search-row"><div class="input-search"><input class="input-search-input"></div></div>
            <div id="search-container">
              <div class="search-super-tabs" role="tablist">
                <div role="tab" class="menu-horizontal-div-item">Chats</div>
                <div role="tab" class="menu-horizontal-div-item active">Channels</div>
              </div>
              <div class="search-super-tabs-container">
                <div class="search-super-tab-container search-super-container-chats"></div>
                <div class="search-super-tab-container search-super-container-channels active">
                  <div class="search-super-content-channels">\(groups)</div>
                </div>
              </div>
            </div>
          </div></div></div></body>
          """, baseURL: url)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            if !view.isLoading, view.url == url { return view }
        }
        throw URLError(.timedOut)
    }

    @MainActor func testBlankSearchFocusAndChannelTabSelection() async throws {
        let view = try await document(group("Channels you joined", row("-21", "Demo")))
        // Web K installs the search tabs lazily. The real page handles tab selection.
        _ = try await view.callAsyncJavaScript("""
          const root = document.querySelector('#search-container');
          const tab = root.querySelector('[role=tab].active');
          tab.classList.remove('active');
          tab.addEventListener('mousedown', () => tab.classList.add('active'));
          tab.addEventListener('click', () => tab.classList.add('active'));
          window.installTabs = () => root.append(...saved);
          const saved = Array.from(root.children);
          root.replaceChildren();
          """, arguments: [:], in: nil, contentWorld: .page)
        let focused = try await TelegramWeb.channelPage(in: view, profileID: nil, focus: true)
        XCTAssertEqual(focused, .focused)
        _ = try await view.callAsyncJavaScript("window.installTabs()", arguments: [:], in: nil, contentWorld: .page)
        let inactive = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(inactive, .loading)
        let selected = try await TelegramWeb.channelPage(in: view, profileID: nil, select: true)
        XCTAssertEqual(selected, .selected)
        let loaded = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(loaded, .list([Channel(id: "-21", title: "Demo")]))
    }

    @MainActor func testOnlyJoinedChannelsAndDistinctValidTitlesAreReturned() async throws {
        let rows = [
            row("-23", "<span class='peer-title-inner'> News </span><span>Badge</span>"),
            row("-23", "Duplicate"), row("47", "User"), row("-0", "Invalid"),
            row("-8", "Stale title", labelID: "-9"), row("-12", "Promoted", attributes: "data-sponsored"),
            row("-44", "Thread", attributes: "data-thread-id='3'"), row("-76", "Post", attributes: "data-mid='4'"),
            row("-100", "   "), row("-12345678901234567", "Too long"), row("-35", "Updates")
        ].joined()
        let view = try await document(
            group("Similar Channels", row("-1", "Recommendation")) +
            group("已加入的频道", row("-2", "Stale"), classes: "hide") +
            group("已加入的频道", rows, classes: "is-short-5")
        )
        let result = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(result, .list([Channel(id: "-23", title: "News"), Channel(id: "-35", title: "Updates")]))
    }

    @MainActor func testManualChineseTabCanBeReadAgainAfterGroupsRender() async throws {
        let view = try await document("")
        let waiting = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(waiting, .loading)
        let joined = group("您加入的频道", """
          <li>
            <div class="chatlist-chat chatlist-chat-abitbigger" data-peer-id="-33">
              <div class="row-title-row dialog-title"><span class="row-title user-title">
                <span class="peer-title"><span class="peer-title-inner">Demo</span></span>
              </span></div>
              <div class="dialog-subtitle"><span class="row-subtitle">108 216 个订阅者</span></div>
            </div>
          </li>
          """, classes: "is-short-5")
          .replacingOccurrences(of: "<span class=\"i18n\">您加入的频道</span>", with: "\u{200e}您加入的频道")
          .replacingOccurrences(of: "Show More", with: "显示更多")
        _ = try await view.callAsyncJavaScript("""
          document.querySelector('.search-super-tabs').prepend(document.createElement('div'));
          document.querySelector('.search-super-content-channels').innerHTML = html;
          document.addEventListener('mousedown', e => {
            const row = e.target.closest('.chatlist-chat');
            document.body.dataset.opened = row?.dataset.peerId || 'tab';
          });
          """, arguments: ["html": joined + group("相似频道", row("-34", "Recommendation"))],
          in: nil, contentWorld: .page)
        let expected = Channel(id: "-33", title: "Demo")
        let result = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(result, .list([expected]))
        let untouched = try await view.evaluateJavaScript("!document.body.dataset.opened")
        XCTAssertEqual(untouched as? Bool, true)
        let opened = try await TelegramWeb.channelPage(in: view, profileID: nil, opening: expected)
        XCTAssertEqual(opened, .opened)
        let target = try await view.evaluateJavaScript("document.body.dataset.opened")
        XCTAssertEqual(target as? String, "-33")
    }

    @MainActor func testSelectedChannelTabSurvivesHiddenExtraTabsAndSiblingHeading() async throws {
        let view = try await document(group("相似频道", row("-2", "Other")) + group("您加入的频道", row("-5", "Demo")))
        _ = try await view.callAsyncJavaScript("""
          const tabs = document.querySelector('.search-super-tabs');
          tabs.querySelector('.active').textContent = '频道';
          tabs.insertAdjacentHTML('afterbegin','<div role="tab" hidden>Apps</div>');
          for (const h of document.querySelectorAll('.sidebar-left-section-name')) {
            h.parentElement.before(h);
          }
          """, arguments: [:], in: nil, contentWorld: .page)
        let result = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(result, .list([Channel(id: "-5", title: "Demo")]))
    }

    @MainActor func testCollapsedJoinedGroupIncludesAllCachedChannelsWithoutReadingOtherGroups() async throws {
        let channels = (1...8).map { Channel(id: "-\($0)", title: "Channel \($0)") }
        let joined = group("您加入的频道", channels.map { row($0.id, $0.title) }.joined(), classes: "is-short-5")
            .replacingOccurrences(of: "Show More", with: "显示更多")
        let chats = group("聊天", row("-20", "Group chat"))
            .replacingOccurrences(of: "search-group-channels", with: "search-group-chats")
        let view = try await document(
            chats + joined + group("相似频道", row("-21", "Suggestion")) + group("频道", row("-22", "Search result"))
        )
        let visible = try await view.callAsyncJavaScript("""
          const style = new CSSStyleSheet();
          style.replaceSync('.search-group.is-short-5 .chatlist-chat:nth-child(n+6) { display: none }');
          document.adoptedStyleSheets = [style];
          document.addEventListener('click', () => document.body.dataset.clicked = 'yes', true);
          const rows = document.querySelectorAll('.is-short-5 .chatlist-chat');
          return Array.from(rows).filter(row => row.getClientRects().length).length;
          """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(visible as? Int, 5)
        let collapsed = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(collapsed, .list(channels))
        let untouched = try await view.evaluateJavaScript("!document.body.dataset.clicked")
        XCTAssertEqual(untouched as? Bool, true)

        // The web user's Show More action changes presentation, not membership.
        _ = try await view.callAsyncJavaScript("""
          const group = document.querySelector('.is-short-5');
          group.classList.remove('is-short-5');
          group.querySelector('.sidebar-left-section-name-right').textContent = '收起';
          """, arguments: [:], in: nil, contentWorld: .page)
        let expanded = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(expanded, collapsed)
    }

    @MainActor func testOnlyExplicitPublicAddressesBelongingToJoinedRowsAreReturned() async throws {
        let rows = [
            row("-10", "News").replacingOccurrences(of: "Ignore this subtitle", with: "@news_feed"),
            row("-11", "Updates", attributes: "href='https://t.me/team_updates'"),
            row("-12", "@notAnAddress", attributes: "href='#-12'"),
            row("-13", "Invite", attributes: "href='https://t.me/+invite'"),
            row("-14", "Post", attributes: "href='https://t.me/other/44'"),
            row("-15", "Different host", attributes: "href='https://t.me.invalid/public'"),
            row("-16", "Ambiguous", attributes: "href='#@another_name'")
                .replacingOccurrences(of: "Ignore this subtitle", with: "@news_feed"),
            row("-17", "Private", attributes: "href='https://t.me/share'"),
            row("-18", "Hidden", attributes: "hidden")
        ].joined()
        let view = try await document(
            group("您加入的频道", rows) +
            group("相似频道", row("-1", "Other", attributes: "href='https://t.me/other'"))
        )
        let result = try await TelegramWeb.channelPage(in: view, profileID: nil)
        guard case let .list(channels) = result else { return XCTFail("Expected joined rows") }
        XCTAssertEqual(channels.count, 8)
        XCTAssertEqual(channels.compactMap(\.username), ["news_feed", "team_updates"])
    }

    @MainActor func testSameWindowSelectionRechecksTheJoinedRow() async throws {
        let view = try await document(group("已加入的頻道", row("-33", "Demo")) +
                                      group("Similar Channels", row("-44", "Suggestion")))
        _ = try await view.callAsyncJavaScript("""
          document.addEventListener('mousedown', event => {
            const row = event.target.closest('.chatlist-chat');
            if (row) document.body.dataset.opened = row.dataset.peerId;
          });
          """, arguments: [:], in: nil, contentWorld: .page)
        let initial = try await TelegramWeb.channelPage(in: view, profileID: nil)
        guard case .list(let rows) = initial else { return XCTFail("Expected a joined channel") }
        let channel = try XCTUnwrap(rows.first)
        let opened = try await TelegramWeb.channelPage(in: view, profileID: nil, opening: channel)
        XCTAssertEqual(opened, .opened)
        let tapped = try await view.callAsyncJavaScript("""
          document.querySelector('.peer-title').textContent = 'Different channel';
          return document.body.dataset.opened;
          """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(tapped as? String, "-33")
        for item in [channel, Channel(id: "-44", title: "Suggestion")] {
            let rejected = try await TelegramWeb.channelPage(in: view, profileID: nil, opening: item)
            XCTAssertEqual(rejected, .unavailable)
        }
    }

    @MainActor func testWrongOriginProfileLoginAndNonemptySearchFailClosed() async throws {
        let markup = group("Channels you joined", row("-35", "Updates"))
        let other = try await document(markup, at: XCTUnwrap(URL(string: "https://web.telegram.org.example.invalid/k/")))
        let foreign = try await TelegramWeb.channelPage(in: other, profileID: nil)
        XCTAssertEqual(foreign, .unavailable)
        let view = try await document(markup)
        let wrongProfile = try await TelegramWeb.joinedChannels(in: view)
        XCTAssertEqual(wrongProfile, .unavailable)
        let wrongVisibleProfile = try await TelegramWeb.visibleJoinedChannels(in: view)
        XCTAssertEqual(wrongVisibleProfile, .unavailable)
        _ = try await view.callAsyncJavaScript("document.body.classList.add('has-auth-pages')",
                                               arguments: [:], in: nil, contentWorld: .page)
        let login = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(login, .login)
        _ = try await view.callAsyncJavaScript("""
          document.body.classList.remove('has-auth-pages');
          document.querySelector('input').value = 'query';
          """, arguments: [:], in: nil, contentWorld: .page)
        let search = try await TelegramWeb.channelPage(in: view, profileID: nil, focus: true, select: true)
        XCTAssertEqual(search, .unavailable)
    }

    @MainActor func testStaleOrAmbiguousSearchResultsAreNotUsed() async throws {
        let joined = group("Channels you joined", row("-3", "Joined"))
        let suggestions = group("Similar Channels", row("-4", "Other"))
        let view = try await document(suggestions)
        let recommendedOnly = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(recommendedOnly, .loading)
        _ = try await view.callAsyncJavaScript("""
          document.querySelector('.search-super-container-channels').classList.add('is-holding');
          document.querySelector('.search-super-content-channels').innerHTML = joined;
          """, arguments: ["joined": joined], in: nil, contentWorld: .page)
        let held = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(held, .loading)
        _ = try await view.callAsyncJavaScript("""
          document.querySelector('.search-super-container-channels').classList.remove('is-holding');
          document.querySelector('.search-super-content-channels').insertAdjacentHTML('beforeend', joined);
          """, arguments: ["joined": joined], in: nil, contentWorld: .page)
        let ambiguous = try await TelegramWeb.channelPage(in: view, profileID: nil)
        XCTAssertEqual(ambiguous, .loading)
    }
}
