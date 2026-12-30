import Foundation
import Observation

/// Numeric peers belong to the local Web K profile. Never send them to the
/// public t.me plugin, the portable subscription database or a notification.
@MainActor @Observable public final class TelegramChatSubscriptions {
  public struct Target: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String
    public let isGroup: Bool
    public private(set) var latest: UInt64?
    public private(set) var updated = false

    fileprivate init(chat: TelegramWeb.JoinedChat) {
      id = chat.id
      title = chat.title
      isGroup = chat.isGroup
      latest = Self.marker(chat.latestID)
    }

    private static func marker(_ text: String?) -> UInt64? {
      guard let text, let number = UInt64(text), number > 0, String(number) == text else { return nil }
      return number
    }

    fileprivate mutating func observe(_ chat: TelegramWeb.JoinedChat, opened: Bool) -> Bool {
      guard id == chat.id, isGroup == chat.isGroup, let next = Self.marker(chat.latestID),
            next >= (latest ?? 0) else { return false }
      if opened { updated = false }
      else if let latest, next > latest { updated = true }
      latest = next
      return true
    }
  }

  public static let shared = TelegramChatSubscriptions(
    directory: URL.applicationSupportDirectory.appendingPathComponent("TelegramWebSubscriptions", isDirectory: true))
  public private(set) var targets: [Target] = []
  /// Local changes are shown alongside the first page of the inbox. Their IDs
  /// and titles never become portable events or notification payloads.
  public var updates: [Target] { targets.filter(\.updated) }
  private let directory: URL
  private var file: URL { directory.appendingPathComponent("peers.json") }

  init(directory: URL) {
    self.directory = directory
    guard let data = try? Data(contentsOf: file),
          let saved = try? JSONDecoder().decode([Target].self, from: data) else { return }
    var unique = Set<String>()
    targets = saved.filter { TelegramWeb.chatURL(id: $0.id) != nil && unique.insert($0.id).inserted }
  }

  @discardableResult public func add(_ chat: TelegramWeb.JoinedChat) throws -> Bool {
    guard TelegramWeb.chatURL(id: chat.id) != nil, !chat.title.isEmpty, chat.title.count <= 256
    else { throw SiteReadError.malformed }
    guard !targets.contains(where: { $0.id == chat.id }) else { return false }
    try replace([Target(chat: chat)] + targets)
    return true
  }

  @discardableResult public func observe(_ chat: TelegramWeb.JoinedChat, expected: Target, opened: Bool) throws -> Bool {
    guard let index = targets.firstIndex(where: { $0.id == expected.id && $0.isGroup == expected.isGroup })
    else { return false }
    var items = targets
    guard items[index].observe(chat, opened: opened) else { return false }
    if items != targets { try replace(items) }
    return true
  }

  public func remove(_ item: Target) throws { try replace(targets.filter { $0.id != item.id }) }

  public func clear() throws { try replace([]) }

  private func replace(_ items: [Target]) throws {
    var folder = directory
    if items.isEmpty {
      if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    } else {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
      var flags = URLResourceValues()
      flags.isExcludedFromBackup = true
      try folder.setResourceValues(flags)
      let data = try JSONEncoder().encode(items)
      #if os(iOS)
      try data.write(to: file, options: [.atomic, .completeFileProtection])
      #else
      try data.write(to: file, options: .atomic)
      #endif
    }
    targets = items
  }
}
