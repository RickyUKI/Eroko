import Foundation
import WebKit

/// Keep only the temporary store, never the presented web view. Its key is
/// assigned by the core and changes with the source, session and installation.
@MainActor public enum VerifiedSiteSession {
  struct Read: Sendable {
    let partition: String
    let source: String
    let address: String
    let detail: VerifiedDetail?
    let playback: Bool
    let replay: Bool

    nonisolated init?(source: String, input: [String: Any]) {
      let replay = input["verifiedPartition"] != nil
      guard !source.isEmpty, !replay || input["browserPartition"] == nil,
            let key = input[replay ? "verifiedPartition" : "browserPartition"] as? String, key.utf8.count == 64,
            key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            let address = input["url"] as? String, address.utf8.count <= 8192,
            let url = URL(string: address), let host = url.host, url.absoluteString == address,
            address.hasPrefix("https://\(host)/"), url.user == nil, url.password == nil,
            url.port == nil, url.fragment == nil, input["origin"] as? String == "https://\(host)/",
            input["headers"] == nil || input["headers"] is [String: String],
            input["hasSiteHeaders"] == nil, input["method"] as? String == "GET",
            input["body"] == nil || input["body"] is NSNull,
            input["bodyBase64"] == nil, input["responseType"] == nil ||
              input["responseType"] is NSNull || input["responseType"] as? String == "text"
      else { return nil }
      let context = BrowserContext(input)
      let acceptsHTML = context.headers["accept"]?.split(separator: ",").contains {
        $0.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() == "text/html"
      } ?? false
      guard context.allowsReuse, context.syncCookies, context.headers.isEmpty ||
              (context.headers.count == 1 && acceptsHTML)
      else { return nil }
      let hasWork = input["detailWork"] != nil || input["playbackWork"] != nil
      let page = hasWork ? VerifiedDetail(source: source, address: address) : nil
      if replay {
        // The core authorizes a single same-address fetch, never a new
        // navigation or another challenge, after an explicit user action.
        guard !hasWork, input["allowDocument"] as? Bool == false, context.document == nil,
              input["foregroundRecovery"] as? Bool == false,
              input["syncVerifiedSession"] as? Bool == true else { return nil }
      } else {
        guard context.document?.absoluteString == address, input["syncVerifiedSession"] == nil,
              input["allowChallenge"] as? Bool != false, input["allowConfirmation"] as? Bool != false
        else { return nil }
        if let page {
          guard (input["detailWork"] as? String == page.work && input["playbackWork"] == nil) ||
                (input["playbackWork"] as? String == page.work && input["detailWork"] == nil)
          else { return nil }
        } else {
          // A cursor can use the same path as a detail page, but the
          // catalogue must never consume or populate player choices.
          guard !hasWork, VerifiedListing(source: source, address: address) != nil else { return nil }
        }
      }
      self.partition = key
      self.source = source
      self.replay = replay
      self.address = address
      self.detail = page
      self.playback = page != nil && input["playbackWork"] != nil
    }
  }

  private struct Choices {
    let address: String
    let markup: String
    let expires = ContinuousClock.now.advanced(by: .seconds(120))
  }

  private struct Entry {
    let source: String
    let grant: SiteDocumentSession
    let store: WKWebsiteDataStore
    let expires = ContinuousClock.now.advanced(by: .seconds(600))
    var pendingAddress: String?
    var choices: Choices?
  }

  private static var entries = [String: Entry]()
  private static var cleanup: Task<Void, Never>?

  private static func prune() {
    let now = ContinuousClock.now
    for (key, entry) in entries {
      if entry.expires <= now || entry.grant.browserPartition() != key {
        entries.removeValue(forKey: key)
      } else if let choices = entry.choices, choices.expires <= now {
        entries[key]?.choices = nil
      }
    }
  }

  private static func scheduleCleanup() {
    cleanup?.cancel()
    let deadline = entries.values.map { entry in
      min(entry.expires, entry.choices?.expires ?? entry.expires)
    }.min()
    guard let deadline else { cleanup = nil; return }
    cleanup = Task {
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard !Task.isCancelled else { return }
      prune()
      scheduleCleanup()
    }
  }

  static func reset() {
    cleanup?.cancel()
    cleanup = nil
    entries.removeAll()
  }

  /// Called synchronously after confirmation, once the requested page has
  /// been accepted. A later verification replaces the previous grant.
  public static func remember(session: SiteDocumentSession, in view: WKWebView, source: String,
                              address: String, detail: VerifiedDetail.Snapshot?, allowReplay: Bool = false) {
    let store = view.configuration.websiteDataStore
    guard !source.isEmpty, !store.isPersistent, !view.isLoading, view.url?.absoluteString == address,
          session.allows(address: address), let key = session.browserPartition() else { return }
    if let detail {
      guard detail.address == address, VerifiedDetail(source: source, address: address)?.work == detail.work else { return }
    } else if !allowReplay && VerifiedListing(source: source, address: address) == nil { return }
    prune()
    if entries[key] == nil, entries.count >= 3,
       let first = entries.min(by: { $0.value.expires < $1.value.expires }) {
      entries.removeValue(forKey: first.key)
    }
    entries[key] = Entry(source: source, grant: session, store: store,
                         pendingAddress: allowReplay && detail == nil ? address : nil, choices: detail?.playback.map {
      Choices(address: address, markup: $0)
    })
    scheduleCleanup()
  }

  static func store(for read: Read) -> WKWebsiteDataStore? {
    prune()
    guard let entry = entries[read.partition], entry.source == read.source,
          entry.grant.allows(address: read.address) else { return nil }
    if read.replay {
      guard entry.pendingAddress == read.address else { return nil }
      entries[read.partition]?.pendingAddress = nil
    }
    return entry.store
  }

  static func rememberChoices(_ markup: String?, for read: Read, in view: WKWebView) {
    guard !read.playback, read.detail != nil, view.url?.absoluteString == read.address,
          store(for: read) === view.configuration.websiteDataStore else { return }
    entries[read.partition]?.choices = markup.map { Choices(address: read.address, markup: $0) }
    scheduleCleanup()
  }

  /// Serve just the first matching videos GET. The player must still resolve
  /// and check each selected server through its usual network permissions.
  static func takePlayback(for read: Read) -> String? {
    guard read.playback, store(for: read) != nil,
          let choices = entries[read.partition]?.choices, choices.address == read.address else { return nil }
    entries[read.partition]?.choices = nil
    let fields: [String: Any] = ["status": 200, "url": read.address, "verifiedPlayback": true,
      "headers": ["content-type": "text/html; charset=utf-8"],
      "bodyBase64": Data(choices.markup.utf8).base64EncodedString()]
    guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  static func store(source: String, input: [String: Any]) -> WKWebsiteDataStore? {
    guard let read = Read(source: source, input: input) else { return nil }
    return store(for: read)
  }

  static func takePlayback(source: String, input: [String: Any]) -> String? {
    guard let read = Read(source: source, input: input) else { return nil }
    return takePlayback(for: read)
  }
}
