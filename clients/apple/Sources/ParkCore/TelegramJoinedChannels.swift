import Foundation
import WebKit

extension TelegramWeb {
    /// A selection lives only in the sheet that rendered it. Web K's peer IDs
    /// are not public usernames and must never become subscription targets.
    public struct JoinedChannel: Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String
        /// Present only when Web K displays a public address in this row.
        public let username: String?

        public init(id: String, title: String, username: String? = nil) {
            self.id = id
            self.title = title
            self.username = username
        }
    }

    public enum ChannelPage: Equatable, Sendable {
        case loading, focused, selected, login, unavailable, list([JoinedChannel]), opened
    }

    /// Only the foreground, user-requested channel picker may drive the two
    /// navigation controls. The official page owns its account and all data.
    @MainActor public static func joinedChannels(in view: WKWebView) async throws -> ChannelPage {
        var focused = false, selected = false
        for step in 0..<48 {
            try Task.checkCancellation()
            let result = try await channelPage(in: view, profileID: profile, focus: !focused, select: !selected)
            switch result {
            case .loading: break
            case .login where step < 8: break // Web K also shows auth markup during startup.
            case .login, .unavailable, .list, .opened: return result
            case .focused: focused = true
            case .selected: selected = true
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        return .unavailable
    }

    /// Re-read the current tab after manual navigation, without changing the search or reloading Web K.
    @MainActor public static func visibleJoinedChannels(in view: WKWebView) async throws -> ChannelPage {
        try await channelPage(in: view, profileID: profile)
    }

    @MainActor public static func open(_ channel: JoinedChannel, in view: WKWebView) async throws -> Bool {
        try await channelPage(in: view, profileID: profile, opening: channel) == .opened
    }

    @MainActor static func channelPage(in view: WKWebView, profileID: UUID?, focus: Bool = false, select: Bool = false,
                                       opening: JoinedChannel? = nil) async throws -> ChannelPage {
        guard !view.isLoading, let url = view.url, allows(url),
              view.configuration.websiteDataStore.identifier == profileID else { return .unavailable }
        let value = try await view.callAsyncJavaScript(channelScript, arguments: [
            "focusSearch": focus, "selectTab": select,
            "openID": opening?.id ?? "", "openTitle": opening?.title ?? ""
        ], in: nil, contentWorld: .defaultClient)
        try Task.checkCancellation()
        guard let current = view.url, allows(current), let data = value as? [String: Any],
              let status = data["status"] as? String else { return .unavailable }
        if opening != nil { return status == "opened" ? .opened : .unavailable }
        guard current == url else { return .unavailable }
        switch status {
        case "loading": return .loading
        case "login": return .login
        case "focused": return .focused
        case "selected": return .selected
        case "list":
            guard let entries = data["channels"] as? [[String: String]], entries.count <= 2_000 else { return .unavailable }
            var seen = Set<String>()
            let rows = entries.compactMap { item -> JoinedChannel? in
                guard let id = item["id"], id.wholeMatch(of: /-[1-9][0-9]{0,15}/) != nil,
                      let title = item["title"], !title.isEmpty, title.utf8.count <= 1024,
                      seen.insert(id).inserted else { return nil }
                let username = item["username"].flatMap(subscriptionUsername)
                return JoinedChannel(id: id, title: title, username: username)
            }
            return rows.isEmpty ? .unavailable : .list(rows)
        default: return .unavailable
        }
    }

    // Web K's blank Channels tab has two groups with identical classes.
    // Positively identify the joined heading, never fall back to group order,
    // global search, conversation previews, or the recommendations group.
    static let channelScript = #"""
      const wait = {status: 'loading'}, stop = {status: 'unavailable'};
      if (location.origin !== 'https://web.telegram.org' || !/^\/k\/?$/.test(location.pathname)) return stop;
      if (document.body.classList.contains('has-auth-pages')) return {status: 'login'};
      const main = document.querySelector('#page-chats #column-left .item-main.active');
      const input = main?.querySelector('.main-search-row input.input-search-input, .main-search-row .input-search input, .sidebar-header input.input-search-input');
      const root = main?.querySelector('#search-container');
      if (!input || !root || !input.getClientRects().length) return wait;
      if (input.value || input.closest('.is-picked')) return stop;
      const panel = root.querySelector('.search-super-tabs-container .search-super-container-channels');
      if (!panel) {
        if (!openID && focusSearch) {
          input.focus({preventScroll: true});
          return {status: 'focused'};
        }
        return wait;
      }
      const tabs = root.querySelector('.search-super-tabs');
      if (!tabs) return wait;
      // Count only actual tabs and panels. Web K also inserts transition layers.
      const buttons = Array.from(tabs.querySelectorAll('[role="tab"], .menu-horizontal-div-item'));
      const pages = Array.from(panel.parentElement.children).filter(el => el.matches('.search-super-tab-container, .tabs-tab'));
      const byName = buttons.filter(el => /^(频道|頻道|channels|チャンネル|채널|canales|каналы|القنوات)$/i.test(el.textContent.trim()));
      const tab = buttons.find(el => panel.id && el.getAttribute('aria-controls') === panel.id) ||
        (byName.length === 1 && byName[0]) || (buttons.length === pages.length && buttons[pages.indexOf(panel)]);
      if (!tab || tab.matches('.hide, [hidden], [aria-disabled="true"]') || !tab.getClientRects().length) return wait;
      if (!tab.matches('.active, [aria-selected="true"]')) {
        if (openID || !selectTab) return wait;
        tab.dispatchEvent(new MouseEvent('mousedown', {button: 0, bubbles: true, cancelable: true}));
        if (!tab.classList.contains('active')) tab.click();
        return {status: 'selected'};
      }
      const hidden = '.hide, [hidden], [aria-hidden="true"], .is-holding, .search-super-ghost';
      if (panel.closest(hidden) || !panel.getClientRects().length) return wait;
      const headings = new Set(['channels you joined', 'joined channels', 'my channels',
        '已加入的频道','已加入频道','你加入的频道','您加入的频道','我加入的频道','我的频道',
        '已加入的頻道','已加入頻道','你加入的頻道','您加入的頻道','我加入的頻道','我的頻道',
        '参加中のチャンネル', '参加したチャンネル', '가입한 채널', '참여한 채널',
        'canales a los que te uniste', 'canales a los que te has unido', 'mis canales',
        'мои каналы', 'каналы, на которые вы подписаны', 'القنوات التي انضممت إليها']);
      const matches = Array.from(panel.querySelectorAll('.search-group-channels'))
        .filter(group => {
          const heading = group.querySelector('.sidebar-left-section-name, .sidebar-left-h2');
          if (!heading || heading.closest('.search-group') !== group || heading.closest(hidden) ||
              !heading.getClientRects().length || getComputedStyle(heading).visibility !== 'visible') return false;
          // Only the section name identifies membership. Exclude the Show More / Less action.
          const name = heading.cloneNode(true);
          name.querySelectorAll('.sidebar-left-section-name-right, [data-text-link]').forEach(node => node.remove());
          const text = name.textContent.replace(/[\u200b-\u200f\u2066-\u2069\ufeff]/g, '').trim().toLowerCase();
          return headings.has(text);
        });
      if (matches.length !== 1) return wait;
      // Web K renders all cached broadcasts into this group. Its is-short-5
      // style only hides rows 6+ with CSS. Read them too, without clicking
      // Show More or falling back to the mixed chat list or recommendations.
      const rows = matches[0].querySelectorAll('.chatlist .chatlist-chat[data-peer-id]');
      if (!rows.length) return wait;
      if (rows.length > 2000) return stop;
      // renderPeerDialogs shows either a subscriber count or a username.
      // Titles, peer numbers, invites and post links are never public addresses.
      const publicName = row => {
        const subtitle = row.querySelector('.dialog-subtitle .row-subtitle') || row.querySelector('.dialog-subtitle');
        const handle = subtitle && !subtitle.closest(hidden) &&
          /^@([a-z][a-z0-9_]{3,31})$/i.exec(subtitle.textContent.trim())?.[1];
        const address = row.getAttribute('href') || '';
        const link = /^(?:https:\/\/t\.me\/|#@)([a-z][a-z0-9_]{3,31})\/?$/i.exec(address)?.[1];
        if (link && handle && link.toLowerCase() !== handle.toLowerCase()) return '';
        return link || handle || '';
      };
      const channels = [];
      for (const row of rows) {
        const id = row.dataset.peerId;
        if (!/^-[1-9]\d{0,15}$/.test(id) || row.matches('[data-sponsored], [data-mid], [data-thread-id]') ||
            row.closest('.search-group') !== matches[0] || row.closest(hidden)) continue;
        const label = row.querySelector('.dialog-title .peer-title, .user-title .peer-title');
        if (!label || (label.dataset.peerId && label.dataset.peerId !== id)) continue;
        const title = (label.querySelector('.peer-title-inner') || label).textContent
          .replace(/[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]/g, '').trim();
        if (!title || title.length > 256) continue;
        if (openID) {
          if (id !== openID || title !== openTitle) continue;
          // Delegate to the original list, with the same account and peer.
          row.dispatchEvent(new MouseEvent('mousedown', {button: 0, bubbles: true, cancelable: true}));
          return {status: 'opened'};
        }
        channels.push({id, title, username: publicName(row)});
      }
      return openID ? stop : {status: 'list', channels};
      """#
}
