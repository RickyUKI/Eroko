import Foundation
import WebKit

extension TelegramWeb {
    // Telegram routes that can otherwise look like public usernames or post links.
    // https://core.telegram.org/api/links
    private static let reservedRoutes: Set<String> = [
        "addemoji", "addlist", "addstickers", "addstyle", "addtheme", "auction", "auth",
        "boost", "call", "confirmphone", "contact", "giftcode", "invoice", "joinchat",
        "login", "newbot", "oauth", "proxy", "setlanguage", "share", "socks"
    ]

    /// The plugin takes a public handle, even when a user pasted a link to a specific post.
    public static func subscriptionUsername(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 80, value.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let name: String
        if let link = value.wholeMatch(of: #/(?i:https://(?:t\.me|www\.t\.me|telegram\.me)/)(?:s/)?([A-Za-z][A-Za-z0-9_]{3,31})(?:/[1-9][0-9]{0,9})?/?/#) {
            name = link.1.lowercased()
        } else if let handle = value.wholeMatch(of: /@?([A-Za-z][A-Za-z0-9_]{3,31})/) {
            name = handle.1.lowercased()
        } else {
            return nil
        }
        return reservedRoutes.contains(name) ? nil : name
    }

    /// Local-only references into Web K. A peer ID is never a plugin username.
    public struct JoinedChat: Equatable, Sendable {
        public let id: String
        public let title: String
        public let isGroup: Bool
        public let latestID: String?

        public init(id: String, title: String, isGroup: Bool, latestID: String?) {
            self.id = id
            self.title = title
            self.isGroup = isGroup
            self.latestID = latestID
        }
    }

    public static func chatURL(id: String) -> URL? {
        guard id.utf8.count <= 17, id.wholeMatch(of: /-[1-9][0-9]{0,15}/) != nil else { return nil }
        return URL(string: home.absoluteString + "#" + id)
    }

    public enum ChatTarget: Equatable, Sendable {
        case channel(String), chat(JoinedChat), unavailable
    }

    /// A directly opened chat has no trusted selection. Require the channel's subscriber
    /// status as well as a public route, since public discussion groups also have handles.
    @MainActor public static func currentChat(in view: WKWebView) async throws -> ChatTarget {
        try await settledChat(in: view, selection: nil)
    }

    @MainActor public static func currentChat(for channel: JoinedChannel, in view: WKWebView) async throws -> ChatTarget {
        try await settledChat(in: view, selection: channel)
    }

    /// Used during a foreground, user-requested read. Callers must match
    /// the settled chat to the requested subscription before reading messages.
    @MainActor public static func currentJoinedChat(in view: WKWebView, previousPeer: String? = nil) async throws -> JoinedChat? {
        guard case .chat(let chat) = try await settledChat(in: view, selection: nil, localOnly: true, previousPeer: previousPeer) else { return nil }
        return chat
    }

    @MainActor public static func publicUsername(for channel: JoinedChannel, in view: WKWebView) async throws -> String? {
        guard case .channel(let name) = try await settledChat(in: view, selection: channel) else { return nil }
        return name
    }

    // The header and fragment can change on different frames without a navigation callback.
    @MainActor private static func settledChat(in view: WKWebView, selection: JoinedChannel?,
                                               localOnly: Bool = false, previousPeer: String? = nil) async throws -> ChatTarget {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var previous: ChatTarget = .unavailable
        var previousURL: URL?
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard view.configuration.websiteDataStore.identifier == profile,
                  let url = view.url, allows(url) else { return .unavailable }
            let candidate = try await chatTarget(in: view, profileID: profile, selection: selection, localOnly: localOnly, previousPeer: previousPeer)
            if previousURL == url {
                switch (previous, candidate) {
                case (.chat(let a), .chat(let b)) where a.id == b.id && a.title == b.title && a.isGroup == b.isGroup:
                    // Busy groups can receive new messages between two header checks.
                    return candidate
                case (.channel(let a), .channel(let b)) where a == b: return candidate
                default: break
                }
            }
            previous = candidate
            previousURL = url
            try await Task.sleep(for: .milliseconds(150))
        }
        return .unavailable
    }

    @MainActor static func channelUsername(for channel: JoinedChannel, in view: WKWebView, profileID: UUID?) async throws -> String? {
        guard case .channel(let name) = try await chatTarget(in: view, profileID: profileID, selection: channel) else { return nil }
        return name
    }

    @MainActor static func chatTarget(in view: WKWebView, profileID: UUID?, selection: JoinedChannel? = nil,
                                     localOnly: Bool = false, previousPeer: String? = nil) async throws -> ChatTarget {
        guard !view.isLoading, let url = view.url, allows(url),
              view.configuration.websiteDataStore.identifier == profileID else { return .unavailable }
        if let selection, chatURL(id: selection.id) == nil { return .unavailable }
        let fragment = url.fragment(percentEncoded: true) ?? ""
        guard fragment.isEmpty || fragment.wholeMatch(of: /(?:@[A-Za-z][A-Za-z0-9_]{3,31}|-[1-9][0-9]{0,15})/) != nil
        else { return .unavailable }
        // Only the active Web K header, matching profile's public link row and
        // numerical IDs from the rendered bubbles. Do not inspect message contents.
        let value = try await view.callAsyncJavaScript(#"""
          if (location.origin !== 'https://web.telegram.org' || !/^\/k\/?$/.test(location.pathname) ||
              location.hash.slice(1) !== fragment ||
              document.body.classList.contains('has-auth-pages')) return null;
          const shown = (node, inViewport) => {
            if (!node || node.closest('.hide, [hidden], [aria-hidden="true"]')) return false;
            const rect = node.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0 && getComputedStyle(node).visibility === 'visible' &&
              (!inViewport || (rect.left < innerWidth && rect.right > 0 && rect.top < innerHeight && rect.bottom > 0));
          };
          const visible = node => shown(node, true);
          const matching = (root, selector) => Array.from(root.querySelectorAll(selector)).filter(visible);
          const headers = matching(document, '#column-center .chat > .topbar .chat-info .user-title > .peer-title[data-peer-id]');
          const profiles = matching(document, '#column-right .profile-container .profile-content .profile-name > .peer-title[data-peer-id]');
          if (headers.length > 1 || profiles.length > 1 || !(headers.length || profiles.length)) return null;
          const id = (headers[0] || profiles[0]).dataset.peerId;
          if (!/^-[1-9]\d{0,15}$/.test(id) || (expectedID && id !== expectedID) ||
              [...headers, ...profiles].some(t => t.dataset.peerId !== id || (t.dataset.threadId || '0') !== '0')) return null;

          const route = /^#@([A-Za-z][A-Za-z0-9_]{3,31})$/.exec(location.hash)?.[1];
          const profile = profiles[0]?.closest('.profile-content');
          if (!route && location.hash && location.hash !== '#' + id) return null;
          if (!headers.length && !expectedID && location.hash !== '#' + id) return null;
          const status = node => visible(node) && !node.querySelector('.peer-typing-container') ?
            node.textContent.slice(0, 150).toLowerCase() : '';
          const summary = [status(headers[0]?.closest('.chat-info').querySelector('.bottom .info')),
            status(profile?.querySelector('.profile-subtitle .profile-subtitle-status'))]
            .filter(text => /[0-9٠-٩۰-۹]/.test(text)).join(' ');
          const group = /成员|成員|メンバー|멤버|회원|\b(?:members?|miembros?)\b|участник|أعضاء/.test(summary);
          const channel = /订阅者|訂閱者|订阅人数|訂閱人數|訂戶|订户|登録者|購読者|구독자|\b(?:subscribers?|suscriptor(?:es)?)\b|подписчик|مشترك/.test(summary);
          if ((channel && group) || (!channel && !group && !expectedID) || (expectedID && group)) return null;

          // Reused Web K may show the previous peer under a new hash. For a
          // public handle pointing to that peer require a matching profile link.
          if (route && id === previousPeer && !profile) return null;
          let name = route;
          if (profile) {
            const links = matching(profile, '.row.row-with-icon > .row-right button')
              .map(button => button.closest('.row').querySelector('.row-title'))
              .filter(title => visible(title) && !title.children.length)
              .map(title => /^t\.me\/([A-Za-z][A-Za-z0-9_]{3,31})$/.exec(title.textContent.trim())?.[1])
              .filter(Boolean);
            if (route && id === previousPeer && !links.length) return null;
            if (links.length > 1 || (links[0] && route && links[0].toLowerCase() !== route.toLowerCase())) return null;
            if (!route && (location.hash === '#' + id || (!location.hash && headers.length))) name = links[0];
          }
          if (name && !group && !localOnly) return {kind: 'channel', name};
          // Do not save a suggestion, an invitation preview or a username guessed
          // from a message. A public group also follows this local-only path.
          const header = headers[0];
          const chat = header?.closest('.chat');
          // A join control below the viewport still indicates a preview. Keep
          // the primary-button check so a joined channel's Mute action is allowed.
          const rendered = node => shown(node, false);
          if (!chat || !(channel || group) || (!fragment && !expectedID) ||
              (chat.dataset.peerId && chat.dataset.peerId !== id) ||
              Array.from(chat.querySelectorAll('.chat-input-control .chat-input-control-button.btn-color-primary')).some(rendered) ||
              Array.from(document.querySelectorAll('.popup-join-chat-invite')).some(rendered)) return null;
          const title = (header.querySelector('.peer-title-inner') || header).textContent
            .replace(/[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]/g, '').trim();
          if (!title || title.length > 256) return null;
          let latest = '';
          const candidates = chat.querySelectorAll('.bubbles .bubble[data-peer-id][data-mid]');
          for (const row of candidates) {
            if (row.dataset.peerId !== id || row.closest('.chat') !== chat ||
                row.closest('.bubbles-remover, .is-date, .is-sponsored, .is-sending, .is-error, .is-ephemeral, .service, .hide, [hidden], [aria-hidden="true"]') ||
                row.parentElement?.closest('.bubble') || !row.getClientRects().length) continue;
            const mid = row.dataset.mid;
            if (/^[1-9][0-9]{0,15}$/.test(mid) && Number.isSafeInteger(Number(mid)) &&
                Number(mid) > Number(latest)) latest = mid;
          }
          return {kind: group ? 'group' : 'local', id, title, latest};
          """#, arguments: ["expectedID": selection?.id ?? "", "fragment": fragment, "localOnly": localOnly, "previousPeer": previousPeer ?? ""],
          in: nil, contentWorld: .defaultClient)
        try Task.checkCancellation()
        guard !view.isLoading, view.url == url, let result = value as? [String: String] else { return .unavailable }
        if let kind = result["kind"], kind == "group" || kind == "local",
           let id = result["id"], chatURL(id: id) != nil, let title = result["title"], !title.isEmpty, let latest = result["latest"] {
            return .chat(JoinedChat(id: id, title: title, isGroup: kind == "group", latestID: latest.isEmpty ? nil : latest))
        }
        guard !localOnly, result["kind"] == "channel",
              let handle = result["name"], let username = subscriptionUsername(handle) else { return .unavailable }
        return .channel(username)
    }
}
