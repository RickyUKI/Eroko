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

  /// Bound to a single reusable, unprivileged WebKit page. No store or
  /// cookies travel with the choice. The caller also checks the original
  /// request context, including its cookies, before consuming the page.
  @MainActor struct Rendered91Choice {
    private let partition: String
    private let choice: Choices

    init?(markup: String?, read: Read, view: WKWebView) {
      guard read.source == "porn91", !read.playback, !read.replay, read.detail != nil,
            !view.configuration.websiteDataStore.isPersistent, view.url?.absoluteString == read.address,
            let markup, !markup.isEmpty, markup.utf8.count <= 16384 else { return nil }
      partition = read.partition
      choice = Choices(address: read.address, markup: markup)
    }

    func response(for read: Read, currentAddress: String?) -> String? {
      guard read.source == "porn91", read.playback, read.partition == partition,
            currentAddress == read.address, read.address == choice.address,
            choice.expires > .now else { return nil }
      return VerifiedSiteSession.playbackResponse(choice)
    }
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
  // An original page never donates its WebKit store or verification.
  @MainActor public final class Selection91 {
    fileprivate let key: String
    fileprivate let grant: SiteDocumentSession
    fileprivate let address: String
    fileprivate let media: VerifiedDetail.Playing91
    fileprivate let until = ContinuousClock.now.advanced(by: .seconds(15))
    fileprivate var consumed = false
    private var issuedOpening = false
    public var offsetMS: Int64 { media.offsetMS }
    public var openingDuration: Double? { media.opening?.duration }
    public var wasResolved: Bool { consumed }
    public let runningOpening: Bool
    public let automatic: Bool
    public var prepared: Bool { automatic && media.offsetMS == 0 && !media.running }
    // Only the staged foreground player can offer an already moving feature
    // at its beginning. Manual transfers always follow the displayed time.
    public var fromBeginning: Bool { prepared || (automatic && media.atStart == true && media.running) }
    public var duration: Double { media.duration }

    fileprivate init(key: String, grant: SiteDocumentSession, address: String,
                     media: VerifiedDetail.Playing91, automatic: Bool, runningOpening: Bool = false) {
      self.key = key
      self.grant = grant
      self.address = address
      self.media = media
      self.automatic = automatic
      self.runningOpening = runningOpening
    }

    public func cancel() {
      if VerifiedSiteSession.playing91 === self { VerifiedSiteSession.playing91 = nil }
    }

    /// Only after the main item has resolved through the normal media pipeline.
    /// Keep the lead-in out of the work's selectable lines and download choices.
    public func opening(in view: WKWebView) async throws -> Selection91? {
      guard prepared, let opening = media.opening, !issuedOpening,
            try await position(in: view) == 0, !issuedOpening, VerifiedSiteSession.playing91 == nil,
            !Task.isCancelled, grant.active() else { return nil }
      issuedOpening = true
      let clip = VerifiedDetail.Playing91(markup: opening.markup, offsetMS: 0,
                                         running: false, duration: opening.duration)
      let selection = Selection91(key: key, grant: grant, address: address, media: clip, automatic: false)
      VerifiedSiteSession.playing91 = selection
      VerifiedSiteSession.scheduleCleanup()
      return selection
    }

    /// A warm item is scoped to this lead-in, work and account. The caller
    /// must re-check the real feature before installing it in the reader.
    public func upcoming(in view: WKWebView) async throws -> Selection91? {
      guard runningOpening, consumed, !issuedOpening, grant.browserPartition() == key,
            let page = VerifiedDetail(source: "porn91", address: address),
            let now = try await page.playing91(in: view, lead: true),
            now.markup == media.markup, abs(now.duration - media.duration) < 1,
            let feature = now.upcoming, !Task.isCancelled, !issuedOpening,
            grant.browserPartition() == key, VerifiedSiteSession.playing91 == nil else { return nil }
      issuedOpening = true
      let movie = VerifiedDetail.Playing91(markup: feature.markup, offsetMS: 0,
                                           running: false, duration: feature.duration)
      let result = Selection91(key: key, grant: grant, address: address, media: movie, automatic: true)
      VerifiedSiteSession.playing91 = result
      VerifiedSiteSession.scheduleCleanup()
      return result
    }

    public func matchesStart(in view: WKWebView) async throws -> Bool {
      guard consumed, prepared, grant.browserPartition() == key,
            let page = VerifiedDetail(source: "porn91", address: address),
            let now = try await page.playing91(in: view),
            now.markup == media.markup, now.atStart == true, now.running,
            abs(now.duration - duration) <= 2, !Task.isCancelled, grant.browserPartition() == key else { return false }
      return true
    }

    /// Re-read the actual position after the native asset has prepared.
    /// Never switch if a different stream is playing or the account changed.
    public func position(in view: WKWebView) async throws -> Int64? {
      guard consumed, grant.browserPartition() == key,
            let page = VerifiedDetail(source: "porn91", address: address),
            let current = try await page.playing91(in: view, prepared: prepared, lead: runningOpening),
            current.markup == media.markup, !runningOpening || abs(current.duration - media.duration) < 1,
            current.opening == media.opening, !fromBeginning || abs(current.duration - media.duration) <= 2,
            !automatic || ((fromBeginning || current.running) && current.duration > 30),
            !Task.isCancelled, grant.browserPartition() == key else { return nil }
      if fromBeginning && !prepared {
        // The view was suspended during native preparation. A user action,
        // seek, player replacement or drift out of the opening invalidates it.
        guard current.atStart == true, abs(current.offsetMS - media.offsetMS) < 500 else { return nil }
        return 0
      }
      return current.offsetMS
    }
  }

  private static var playing91: Selection91?

  private static func prune() {
    let now = ContinuousClock.now
    if let item = playing91, item.until <= now || item.grant.browserPartition() != item.key {
      playing91 = nil
    }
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
    var deadlines = entries.values.map { entry in
      min(entry.expires, entry.choices?.expires ?? entry.expires)
    }
    if let playing91 { deadlines.append(playing91.until) }
    guard let deadline = deadlines.min() else { cleanup = nil; return }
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
    playing91 = nil
    entries.removeAll()
  }

  /// A verification performed before a web login may still own a guest
  /// store and a one-shot playback result. Neither belongs to the new login.
  static func discardPreLoginSession(source: String) {
    if source == "porn91" { playing91 = nil }
    entries = entries.filter { $0.value.source != source }
    scheduleCleanup()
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
    prune()
    if read.playback, read.source == "porn91", let item = playing91,
       item.key == read.partition, item.address == read.address {
      playing91 = nil
      item.consumed = true
      return playbackResponse(Choices(address: item.address, markup: item.media.markup))
    }
    guard read.playback, store(for: read) != nil,
          let choices = entries[read.partition]?.choices, choices.address == read.address else { return nil }
    entries[read.partition]?.choices = nil
    return playbackResponse(choices)
  }

  public static func selectPlaying91(in view: WKWebView, session: SiteDocumentSession, work: String,
                                     automatic: Bool = false, prepared: Bool = false, lead: Bool = false,
                                     isCurrent: @MainActor () -> Bool) async throws -> Selection91? {
    let address = "https://91porn.com/view_video.php?viewkey=" + work
    guard let page = VerifiedDetail(source: "porn91", address: address), page.work == work,
          isCurrent(), session.allows(address: address), let key = session.browserPartition(),
          !prepared || automatic, !lead || (!automatic && !prepared),
          var media = try await page.playing91(in: view, prepared: prepared, lead: lead),
          !Task.isCancelled, isCurrent(), session.browserPartition() == key else { return nil }
    if prepared {
      guard media.duration > 30, media.offsetMS == 0, !media.running else { return nil }
    } else if automatic {
      guard media.running, media.duration > 30 else { return nil }
      try await Task.sleep(for: .milliseconds(media.atStart == true ? 120 : 450))
      guard isCurrent(), let next = try await page.playing91(in: view), next.progressing(after: media),
            !Task.isCancelled, isCurrent(), session.browserPartition() == key else { return nil }
      media = next
    }
    prune()
    guard playing91 == nil else { return nil }
    entries[key]?.choices = nil
    let selection = Selection91(key: key, grant: session, address: address, media: media, automatic: automatic,
                                runningOpening: lead)
    playing91 = selection
    scheduleCleanup()
    return selection
  }

  private static func playbackResponse(_ choices: Choices) -> String? {
    let fields: [String: Any] = ["status": 200, "url": choices.address, "verifiedPlayback": true,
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
