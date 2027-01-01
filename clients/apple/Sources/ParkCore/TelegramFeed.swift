import Foundation

extension TelegramWeb {
    /// Only these two kinds of targets can be read with the local Web K profile.
    /// A numeric peer cannot be supplied by a portable subscription.
    public enum FeedTarget: Identifiable, Sendable {
        case local(TelegramChatSubscriptions.Target)
        case channel(String)

        public init?(subscription: SubscriptionUpdates.Target) {
            guard subscription.source == "telegram", subscription.dimension == "posts",
                  let handle = TelegramWeb.subscriptionUsername(subscription.target) else { return nil }
            self = .channel(handle)
        }

        public var id: String {
            switch self {
            case .local(let target): target.id
            case .channel(let name): "@" + name
            }
        }

        public var title: String {
            if case .local(let target) = self { return target.title }
            return id
        }

        public var url: URL? {
            switch self {
            case .local(let target): TelegramWeb.chatURL(id: target.id)
            case .channel(let name): TelegramWeb.subscriptionUsername(name).map { TelegramWeb.page(channel: $0) }
            }
        }

        public func matches(_ chat: JoinedChat, at url: URL) -> Bool {
            guard TelegramWeb.allows(url), TelegramWeb.chatURL(id: chat.id) != nil,
                  let route = url.fragment(percentEncoded: true) else { return false }
            switch self {
            case .local(let target):
                // Web K rewrites a numeric hash to the chat's active public handle.
                // The settled numeric peer and kind remain authoritative.
                return TelegramWeb.sameChat(chat, id: target.id, isGroup: target.isGroup, at: url)
            case .channel(let name):
                return !chat.isGroup && TelegramWeb.subscriptionUsername(name) != nil
                    && route.lowercased() == "@" + name.lowercased()
            }
        }
    }

    public static func sameChat(_ chat: JoinedChat, id: String, isGroup: Bool, at url: URL) -> Bool {
        guard chat.id == id, chat.isGroup == isGroup, chatURL(id: id) != nil,
              allows(url), let route = url.fragment(percentEncoded: true) else { return false }
        return route == id || (route.hasPrefix("@") && subscriptionUsername(route) != nil)
    }

    /// In-memory only. Grouped messages and overlapping local/public subscriptions
    /// share a peer ID. Message numbers alone are not unique across channels.
    public struct FeedEntry: Identifiable, Sendable {
        public let chat: JoinedChat
        public let message: TimelineMessage
        public let address: URL?
        public let sharedMedia: Bool
        public init(chat: JoinedChat, message: TimelineMessage, address: URL?, sharedMedia: Bool = false) {
            self.chat = chat
            self.message = message
            self.address = address
            self.sharedMedia = sharedMedia
        }
        public var id: String { chat.id + "/" + message.id }
    }

    public struct FeedBuffer: Sendable {
        public private(set) var entries: [FeedEntry] = []
        public init() {}

        public mutating func include(_ messages: [TimelineMessage], from chat: JoinedChat, at address: URL? = nil) {
            var byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            for message in messages {
                let entry = FeedEntry(chat: chat, message: message, address: address ?? TelegramWeb.chatURL(id: chat.id))
                byID[entry.id] = entry
            }
            let recent = byID.values.sorted { a, b in
                let l = a.message.date ?? .distantPast, r = b.message.date ?? .distantPast
                if l != r { return l > r }
                if a.chat.id != b.chat.id { return a.chat.id < b.chat.id }
                return (UInt64(a.message.id) ?? 0) > (UInt64(b.message.id) ?? 0)
            }
            var remaining = 12 * 1024 * 1024
            entries = Array(recent.prefix(100).prefix { entry in
                remaining -= entry.message.text.utf8.count
                for media in entry.message.media { remaining -= media.thumbnail?.count ?? 0 }
                return remaining >= 0
            })
        }
    }
}
