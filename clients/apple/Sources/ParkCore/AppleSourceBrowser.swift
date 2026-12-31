import Foundation
import CryptoKit
import Network
import WebKit
#if canImport(UIKit)
import UIKit
#endif

public enum SiteVerificationState: String, Sendable {
  case unavailable, pending, login, ready
}

public enum SiteClearance: Sendable {
  case missing, existing, fresh
}

/// A normal page alone isn't proof of verification. Require a visible gate
/// followed by a usable document or a newly issued clearance, then stability.
public struct SiteVerificationProgress {
  private var sawChallenge = false
  private var candidate: (url: URL, clearance: SiteClearance)?
  private var requiresClearance = false
  public private(set) var canConfirm = false
  public private(set) var stableDocument = false

  public init() {}

  public mutating func navigating(challenge: Bool = false, cloudflare: Bool = false) {
    candidate = nil
    canConfirm = false
    stableDocument = false
    if cloudflare { requiresClearance = true }
    if challenge || cloudflare { sawChallenge = true }
  }

  public mutating func observe(_ state: SiteVerificationState, at url: URL, clearance: SiteClearance) -> Bool {
    guard state == .ready, !requiresClearance || clearance != .missing else {
      navigating(challenge: state == .pending)
      return false
    }
    stableDocument = candidate?.url == url && candidate?.clearance == clearance
    candidate = (url, clearance)
    // A still-valid existing clearance may be reused with explicit consent.
    // It is not evidence that the current challenge issued a new session.
    canConfirm = !requiresClearance || stableDocument
    return stableDocument && (clearance == .fresh || (sawChallenge && !requiresClearance))
  }
}

public enum SiteWindowCookies {
  static func proxyURL(_ raw: String) throws -> URL {
    guard #available(iOS 17, macOS 14, *),
          let url = URL(string: raw.contains("://") ? raw : "http://" + raw),
          let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
          (1...65535).contains(url.port ?? 80) else { throw SourceFailure.Configuration }
    return url
  }

  static func proxyConfiguration(for proxy: URL) -> ProxyConfiguration? {
    guard let host = proxy.host, !host.isEmpty else { return nil }
    let secure = proxy.scheme?.lowercased() == "https"
    guard let number = UInt16(exactly: proxy.port ?? (secure ? 443 : 80)),
          let port = NWEndpoint.Port(rawValue: number) else { return nil }
    let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
    return ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: secure ? NWProtocolTLS.Options() : nil)
  }

  @MainActor fileprivate static func configure(_ store: WKWebsiteDataStore, proxy: URL?) {
    guard let proxy, let configuration = proxyConfiguration(for: proxy) else { return }
    store.proxyConfigurations = [configuration]
  }

  @MainActor public static func configureProxy(_ address: String?, in view: WKWebView) throws {
    guard let address, !address.isEmpty else { return }
    let store = view.configuration.websiteDataStore
    guard !store.isPersistent else { throw SourceFailure.Unsupported }
    configure(store, proxy: try proxyURL(address))
  }

  /// The isolated content world returns one status string. No form values,
  /// page content, script state, or third-party frame contents leave WebKit.
  @MainActor public static func verificationState(in view: WKWebView) async throws -> SiteVerificationState {
    try await inspectDocument(in: view, loginSource: nil).state
  }

  /// Only an explicit login submission may recognize an account. Normal
  /// verification windows always use the original whole-document gate checks.
  @MainActor static func inspectDocument(in view: WKWebView, loginSource: String?) async throws
    -> (state: SiteVerificationState, signedIn: Bool, name: String) {
    let proof = loginSource == "porn91" ? SiteLoginWindow.account91Proof : "false"
    let script = #"""
      (() => {
        if (document.readyState !== 'complete' || !document.body ||
            document.querySelector('#cf-error-details, #cf-error-title')) return 'unavailable';
        const visible = node => {
          for (let el = node; el; el = el.parentElement) {
            const style = getComputedStyle(el);
            if (el.hidden || style.display === 'none' || style.visibility === 'hidden' ||
                Number(style.opacity) === 0) return false;
          }
          return Array.from(node.getClientRects()).some(rect => rect.width > 0 && rect.height > 0);
        };
        const shown = selector => Array.from(document.querySelectorAll(selector)).some(visible);
        const title = document.title.trim();
        if (location.pathname.startsWith('/cdn-cgi/challenge-platform/') ||
            /^(Just a moment|Checking your browser|Verify you are human|请稍候|請稍候|请稍等|請稍等|しばらくお待ちください|잠시만 기다리세요|Un momento|Einen Moment|Один момент|لحظة واحدة)[\s.…!！]*$/i.test(title) ||
            /^Attention Required!?\s*\|\s*Cloudflare/i.test(title) ||
            shown('#challenge-form, #cf-challenge-running, #challenge-running, #challenge-stage'))
          return 'pending';
        const login = shown('input[type="password"], input[autocomplete="one-time-code"]');
        const account = !login && (\#(proof));
        const widgets = '.cf-turnstile, iframe[src^="https://challenges.cloudflare.com/"], iframe[src*="/recaptcha/api2/anchor"], iframe[src^="https://newassets.hcaptcha.com/"]';
        for (const el of document.querySelectorAll(account ? widgets + ', .g-recaptcha, .h-captcha' : widgets)) {
          if (!visible(el)) continue;
          const r = el.getBoundingClientRect();
          if (!account || el.closest('dialog, [role="dialog"], [aria-modal="true"]') ||
              (r.bottom > 0 && r.top < innerHeight && r.left < innerWidth && r.right > 0)) return 'pending';
        }
        if (login) return 'login';
        if (account) return 'signedIn:' + account.name;
        return document.body.childElementCount || document.body.textContent.trim() ? 'ready' : 'unavailable';
      })()
      """#
    return try await withCheckedThrowingContinuation { continuation in
      view.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
        switch result {
        case .success(let value):
          let status = value as? String ?? ""
          if loginSource == "porn91", status.hasPrefix("signedIn:") {
            continuation.resume(returning: (.ready, true, String(status.dropFirst("signedIn:".count))))
          } else {
            continuation.resume(returning: (SiteVerificationState(rawValue: status) ?? .unavailable, false, ""))
          }
        case .failure(let error): continuation.resume(throwing: error)
        }
      }
    }
  }

  /// An explicit result callback avoids selecting WebKit's Void overload on newer SDKs.
  @MainActor public static func userAgent(in view: WKWebView) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      view.evaluateJavaScript("navigator.userAgent", in: nil, in: .defaultClient) { result in
        switch result {
        case .success(let value):
          guard let agent = value as? String, !agent.isEmpty else {
            continuation.resume(throwing: SiteReadError.malformed)
            return
          }
          continuation.resume(returning: agent)
        case .failure(let error): continuation.resume(throwing: error)
        }
      }
    }
  }

  public static func matches(_ cookie: HTTPCookie, host: String, url: URL) -> Bool {
    guard url.host?.lowercased() == host, !cookie.isSecure || url.scheme?.lowercased() == "https" else { return false }
    let domain = cookie.domain.lowercased()
    guard domain == host ||
      (domain.hasPrefix(".") && (host == String(domain.dropFirst()) || host.hasSuffix(domain))) else { return false }
    let raw = url.path(percentEncoded: true)
    let path = raw.isEmpty ? "/" : raw
    return path == cookie.path || path.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/")
  }

  /// A token for a callback path alone cannot authorize the original request.
  public static func clearance(_ cookies: [HTTPCookie], initial: Set<String>,
                               document: URL, request: URL) -> SiteClearance {
    guard let host = request.host?.lowercased(), request.scheme == "https", document.scheme == "https",
          (document.port ?? 443) == (request.port ?? 443) else { return .missing }
    var result = SiteClearance.missing
    for cookie in cookies where cookie.name == "cf_clearance" && !cookie.value.isEmpty {
      guard (cookie.expiresDate ?? .distantFuture) > Date(), matches(cookie, host: host, url: document),
            matches(cookie, host: host, url: request) else { continue }
      if !initial.contains(cookie.value) { return .fresh }
      result = .existing
    }
    return result
  }

  public static func headers(_ cookies: [HTTPCookie], host: String, url: URL) -> [String] {
    var rows = [String]()
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    for cookie in cookies {
      let domain = cookie.domain.lowercased()
      guard matches(cookie, host: host, url: url) else { continue }
      var fields = ["\(cookie.name)=\(cookie.value)", "Path=" + cookie.path]
      if domain.hasPrefix(".") { fields.append("Domain=" + domain) }
      if cookie.isSecure { fields.append("Secure") }
      if cookie.isHTTPOnly { fields.append("HttpOnly") }
      if let expires = cookie.expiresDate { fields.append("Expires=" + formatter.string(from: expires)) }
      if let sameSite = cookie.properties?[HTTPCookiePropertyKey(rawValue: "SameSite")] as? String {
        fields.append("SameSite=" + sameSite)
      }
      rows.append(fields.joined(separator: "; "))
    }
    return rows
  }
}

public enum SiteImageVerification: Sendable {
  case site(PlaybackConfirmation)
  case external(ImageHostVisit)
}

/// A user-opened image host has its own temporary WebKit store. It never
/// imports or exports cookies, including those belonging to the source.
@MainActor public final class ImageHostVisit {
  fileprivate struct Scope: Hashable {
    let service: UUID
    let source: String
    let host: String
  }
  private struct Pending: Hashable {
    let scope: Scope
    let digest: SHA256.Digest
    init(_ scope: Scope, _ url: URL) {
      self.scope = scope
      digest = SHA256.hash(data: Data(url.absoluteString.utf8))
    }
  }
  private static var generation = UUID()
  private static var sourceGenerations: [String: UUID] = [:]
  fileprivate static func generation(for source: String) -> UUID { sourceGenerations[source] ?? generation }
  private static var pending: [Pending: ContinuousClock.Instant] = [:]
  private static var grants: [Scope: WKWebsiteDataStore] = [:]
  private let epoch: UUID
  private let key: Pending
  private let scope: Scope
  private let proxy: URL?
  public let url: URL
  public var active: Bool {
    guard epoch == Self.generation(for: scope.source), let expiry = Self.pending[key] else { return false }
    return expiry > .now
  }

  fileprivate static func record(_ scope: Scope, url: URL, generation: UUID) {
    guard generation == Self.generation(for: scope.source) else { return }
    let now = ContinuousClock.now
    pending = pending.filter { $0.value > now }
    if pending.count >= 128, let oldest = pending.min(by: { $0.value < $1.value }) {
      pending[oldest.key] = nil
    }
    pending[Pending(scope, url)] = now.advanced(by: .seconds(300))
  }

  fileprivate init?(scope: Scope, url: URL, proxy: URL?) {
    let key = Pending(scope, url)
    guard let expiry = Self.pending[key], expiry > .now else { return nil }
    self.key = key
    self.epoch = Self.generation(for: scope.source)
    self.scope = scope
    self.url = url
    self.proxy = proxy
  }

  public static func reset(source: String) {
    VerifiedSiteSession.discardPreLoginSession(source: source)
    sourceGenerations[source] = UUID()
    pending = pending.filter { $0.key.scope.source != source }
    grants = grants.filter { $0.key.source != source }
  }

  public static func reset() {
    VerifiedSiteSession.reset()
    sourceGenerations.removeAll()
    generation = UUID()
    pending.removeAll()
    grants.removeAll()
  }

  public func prepare(_ view: WKWebView) throws {
    let store = view.configuration.websiteDataStore
    guard active, !store.isPersistent else { throw CancellationError() }
    SiteWindowCookies.configure(store, proxy: proxy)
  }

  public func finish(_ view: WKWebView) throws {
    let store = view.configuration.websiteDataStore
    guard active, !store.isPersistent, view.url == url, !view.isLoading else { throw CancellationError() }
    Self.pending = Self.pending.filter { $0.key.scope != scope }
    if Self.grants.count >= 4, let first = Self.grants.keys.first { Self.grants[first] = nil }
    Self.grants[scope] = store
    Task { @MainActor [scope, weak store] in
      try? await Task.sleep(for: .seconds(900))
      if Self.grants[scope] === store { Self.grants[scope] = nil }
    }
  }

  fileprivate static func grant(for scope: Scope) -> WKWebsiteDataStore? { grants[scope] }
}

/// UniFFI invokes the synchronous callback on a worker thread. WebKit stays on the main actor.
final class AppleSourceBrowser: SourceBrowser, @unchecked Sendable {
  private final class Reply: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    var value = #"{"error":"NETWORK"}"#
    func send(_ response: String) {
      value = response
      ready.signal()
    }
  }

  private struct Session: Hashable {
    let source: String
    let id: String
  }

  private let serviceID = UUID()

  @MainActor func imageVisit(source: String, url: URL) -> ImageHostVisit? {
    guard let host = url.host?.lowercased() else { return nil }
    let scope = ImageHostVisit.Scope(service: serviceID, source: source, host: host)
    return ImageHostVisit(scope: scope, url: url, proxy: proxy)
  }

  @MainActor private var pages: [String: BrowserPage] = [:]
  @MainActor private var idle: [Session: (page: BrowserPage, request: String)] = [:]
  @MainActor private var mediaPages: [Session: BrowserPage] = [:]
  @MainActor private var cancelled: Set<String> = []
  @MainActor private var closed: Set<Session> = []
  private var availableSlots = 3
  private let admission = NSCondition()
  private var busy = Set<Session>()
  private var interrupted = Set<String>()
  private var background = false
  private var epoch = 0
  private var observers = [NSObjectProtocol]()

  private func setBackground(_ value: Bool) {
    admission.lock()
    if background != value { epoch += 1 }
    background = value
    admission.broadcast()
    admission.unlock()
  }

  private func observeLifecycle() {
    #if canImport(UIKit)
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                         object: nil, queue: .main) { [weak self] _ in self?.setBackground(true) },
      center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                         object: nil, queue: .main) { [weak self] _ in self?.setBackground(false) },
      center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                         object: nil, queue: .main) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.trimMediaPages(to: 0)
          let previous = self.idle
          self.idle.removeAll()
          for entry in previous.values { entry.page.close(#"{"error":"CANCELLED"}"#) }
        }
      }
    ]
    #endif
  }

  deinit {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  private func isInterrupted(_ id: String) -> Bool {
    admission.lock()
    defer { admission.unlock() }
    return interrupted.contains(id)
  }

  // All changes to admission (including cancellation) broadcast under the same lock.
  private func waitUntil(_ deadline: DispatchTime) {
    let now = DispatchTime.now()
    guard now < deadline else { return }
    let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    _ = admission.wait(until: Date(timeIntervalSinceNow: remaining))
  }

  // Waiting readers for an existing origin must not occupy all browser slots.
  private func reserve(_ key: Session?, id: String, until deadline: DispatchTime) -> Bool {
    admission.lock()
    defer { admission.unlock() }
    while availableSlots == 0 || key.map(busy.contains) == true {
      if interrupted.contains(id) || DispatchTime.now() >= deadline { return false }
      waitUntil(deadline)
    }
    guard !interrupted.contains(id), DispatchTime.now() < deadline else { return false }
    availableSlots -= 1
    if let key { busy.insert(key) }
    return true
  }

  private func release(_ key: Session?) {
    admission.lock()
    availableSlots += 1
    if let key { busy.remove(key) }
    admission.broadcast()
    admission.unlock()
  }
  private let proxy: URL?

  init?(proxy address: String) {
    let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty { proxy = nil; observeLifecycle(); return }
    guard let url = try? SiteWindowCookies.proxyURL(raw) else { return nil }
    proxy = url
    observeLifecycle()
  }

  func request(source: String, payload: String) -> String {
    guard let input = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
    else { return #"{"error":"CONFIG"}"# }
    if let id = input["cancelRequest"] as? String {
      admission.lock()
      interrupted.insert(id)
      admission.broadcast()
      admission.unlock()
      DispatchQueue.main.async { self.cancel(id) }
      DispatchQueue.global().asyncAfter(deadline: .now() + 60) { [weak self] in
        guard let self else { return }
        self.admission.lock()
        self.interrupted.remove(id)
        self.admission.unlock()
      }
      return "{}"
    }
    if let id = input["closeSession"] as? String {
      DispatchQueue.main.async { self.close(Session(source: source, id: id)) }
      return "{}"
    }
    guard !Thread.isMainThread, let id = input["requestId"] as? String,
          let origin = input["origin"] as? String, let url = URL(string: origin),
          let domains = (input["documentDomains"] ?? input["domains"]) as? [String]
    else { return #"{"error":"CONFIG"}"# }
    guard url.scheme == "https", url.port == nil || url.port == 443,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          url.path.isEmpty || url.path == "/", let host = url.host?.lowercased(),
          domains.contains(where: { domain in
            let name = domain.lowercased()
            return !name.isEmpty && (host == name || host.hasSuffix("." + name))
          }) else { return #"{"error":"BLOCKED"}"# }
    let start = DispatchTime.now()
    let hasAutoConfirmation = (input["confirmation"] as? [String: Any])?["auto"] is [String: Any]
    let deadline = start + (hasAutoConfirmation ? 45 : 35)
    let cancelledResult = #"{"error":"CANCELLED"}"#
    admission.lock()
    let originalEpoch = epoch
    let startedHidden = background
    admission.unlock()
    func run(until end: DispatchTime) -> String {
      if isInterrupted(id) { return cancelledResult }
      return perform(source: source, id: id, input: input, payload: payload, origin: origin,
                     url: url, domains: domains, deadline: end)
    }
    let raw = run(until: deadline)
    guard input["foregroundRecovery"] as? Bool == true, input["mediaSession"] == nil,
          let failure = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
          let code = failure["error"] as? String,
          ["CONNECTION", "NETWORK", "RECEIVE_TIMEOUT"].contains(code) else { return raw }
    let limit = start + (hasAutoConfirmation ? 55 : 45)
    admission.lock()
    let crossedBackground = startedHidden || originalEpoch != epoch
    while background && !interrupted.contains(id) && DispatchTime.now() < limit {
      waitUntil(limit)
    }
    admission.unlock()
    guard crossedBackground, DispatchTime.now() < limit else { return raw }
    return run(until: limit)
  }

  private func perform(source: String, id: String, input: [String: Any], payload: String,
                       origin: String, url: URL, domains: [String], deadline: DispatchTime) -> String {
    let reply = Reply()
    let session = (input["mediaSession"] as? String).map { Session(source: source, id: $0) }
    let reusable = session == nil && input["documentDomains"] == nil &&
      input["allowDocument"] as? Bool != false && input["redirect"] as? String != "error"
    let key = Session(source: source, id: origin)
    let exclusive = reusable ? key : nil
    guard reserve(exclusive, id: id, until: deadline) else {
      return isInterrupted(id) ? #"{"error":"CANCELLED"}"# : #"{"error":"TIMEOUT"}"#
    }
    defer { release(exclusive) }
    let context = BrowserContext(input, sourceKey: source)
    let verifiedRead = VerifiedSiteSession.Read(source: source, input: input)
    // Only an exact, approved external image origin may use a temporary
    // viewer. The default route stays credential-free, even for redirects.
    let external = BrowserContext.externalImage(input)
    let scope = (external?.host?.lowercased()).map { ImageHostVisit.Scope(service: serviceID, source: source, host: $0) }
    DispatchQueue.main.async { [self] in
      if self.cancelled.remove(id) != nil || session.map({ self.closed.contains($0) }) == true {
        reply.send(#"{"error":"CANCELLED"}"#)
        return
      }
      if let verifiedRead, let result = VerifiedSiteSession.takePlayback(for: verifiedRead) {
        if verifiedRead.source == "porn91" {
          self.idle.removeValue(forKey: key)?.page.close(#"{"error":"CANCELLED"}"#)
        }
        reply.send(result)
        return
      }
      let verifiedStore = verifiedRead.flatMap { VerifiedSiteSession.store(for: $0) }
      let imageGeneration = ImageHostVisit.generation(for: source)
      let imageStore = scope.flatMap { ImageHostVisit.grant(for: $0) }
      let page: BrowserPage
      if let session, let existing = self.mediaPages[session], !existing.closed {
        guard existing.origin == url && existing.domains == domains else {
          reply.send(#"{"error":"BLOCKED"}"#)
          return
        }
        existing.lastUse = .now
        page = existing
      } else {
        if session != nil { self.trimMediaPages(to: 5) }
        let previous = reusable ? self.idle.removeValue(forKey: key)?.page : nil
        let detailPlayer = reusable && imageStore == nil
          ? Detail91Player.claim(verifiedRead) : nil
        if let previous, detailPlayer == nil, verifiedStore == nil, previous.canReuse(context, domains: domains) {
          if let verifiedRead, let result = previous.takeRendered91Choice(for: verifiedRead) {
            previous.close(#"{"error":"CANCELLED"}"#)
            reply.send(result)
            return
          }
          page = previous
        } else {
          previous?.close(#"{"error":"CANCELLED"}"#)
          page = BrowserPage(origin: url, domains: domains, media: session != nil, proxy: self.proxy,
                             imageStore: imageStore, verifiedStore: verifiedStore,
                             verifiedRead: verifiedStore == nil ? nil : verifiedRead, detailPlayer: detailPlayer)
        }
        if let session { self.mediaPages[session] = page }
        page.start(input: context, deadline: deadline, read: verifiedRead)
      }
      self.pages[id] = page
      page.enqueue(id: id, payload: payload) { [weak self, weak page] value in
        if let scope, let external, value.utf8.count <= 65536,
           let result = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
           result["confirmationRequired"] as? Bool == true, result["url"] as? String == external.absoluteString {
          ImageHostVisit.record(scope, url: external, generation: imageGeneration)
        }
        if let self, let page, reusable, verifiedStore == nil, page.reusable, self.idle.count < 3,
           self.idle[key] == nil {
          self.idle[key] = (page, id)
          DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.idle[key]?.request == id else { return }
            self.idle.removeValue(forKey: key)?.page.close(#"{"error":"CANCELLED"}"#)
          }
        }
        self?.pages.removeValue(forKey: id)
        if let session, let page, page.closed, self?.mediaPages[session] === page {
          self?.mediaPages.removeValue(forKey: session)
        }
        reply.send(value)
      }
    }
    guard reply.ready.wait(timeout: deadline) == .success else {
      DispatchQueue.main.async { self.cancel(id) }
      return #"{"error":"TIMEOUT"}"#
    }
    return reply.value
  }

  @MainActor private func cancel(_ id: String) {
    if let page = pages[id] { page.cancel(id); return }
    cancelled.insert(id)
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.cancelled.remove(id) }
  }

  // Browser media is bootstrapped on demand. Only release sessions between
  // requests. The three admission slots always fit within the six-page cap.
  @MainActor private func trimMediaPages(to limit: Int) {
    guard mediaPages.count > limit else { return }
    let active = Set(pages.values.map(ObjectIdentifier.init))
    let candidates = mediaPages.filter { !active.contains(ObjectIdentifier($0.value)) }
      .sorted { $0.value.lastUse < $1.value.lastUse }
    for entry in candidates.prefix(mediaPages.count - limit) {
      mediaPages.removeValue(forKey: entry.key)?.close(#"{"error":"CANCELLED"}"#)
    }
  }

  @MainActor private func close(_ session: Session) {
    closed.insert(session)
    mediaPages.removeValue(forKey: session)?.close(#"{"error":"CANCELLED"}"#)
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.closed.remove(session) }
  }
}

@MainActor private final class BrowserPage: NSObject, WKNavigationDelegate {
  struct Job {
    let id: String
    let payload: String
    let completion: (String) -> Void
  }
  let origin: URL
  let domains: [String]
  private let media: Bool
  private let view: WKWebView
  private var queue: [Job] = []
  private var current: Job?
  private var ready = false
  private(set) var closed = false
  var lastUse = ContinuousClock.now
  private var status = 200
  private var syncSession = false
  private var documentURL: URL?
  private var posts: VerifiedPostResponse?
  private var challenged = false
  private var recovering = false
  private var challengeRetried = false
  private var submittedGeneration: Int?
  private var submissions = 0
  private var confirmationDeadline = DispatchTime.now()
  private var confirmationFailure = ""
  private var generation = 0
  private var activeNavigation: WKNavigation?
  private var inspectingGeneration: Int?
  private var documentDeadline = DispatchTime.now()
  private var requestDeadline = DispatchTime.now()
  private var seed: [[String: String]] = []
  private(set) var reusable = false
  private var bootstrapURL: URL { origin.appendingPathComponent("robots.txt") }

  func canReuse(_ input: BrowserContext, domains: [String]) -> Bool {
    reusable && !closed && !view.isLoading && domains == self.domains &&
      (!restricted91 || (rendered91 != nil && input.document == documentURL)) &&
      input.allowsReuse && view.customUserAgent == input.agent && seed == input.cookies
  }

  private let isolatedImage: Bool
  private let verifiedRead: VerifiedSiteSession.Read?
  private var ordinary91: VerifiedSiteSession.Read?
  private var rendered91: VerifiedSiteSession.Rendered91Choice?
  private weak var detailPlayer: Detail91Player?
  private let restricted91: Bool
  private var isHTML91 = false

  func takeRendered91Choice(for read: VerifiedSiteSession.Read) -> String? {
    defer { rendered91 = nil }
    return rendered91?.response(for: read, currentAddress: view.url?.absoluteString)
  }

  init(origin: URL, domains: [String], media: Bool, proxy: URL?, imageStore: WKWebsiteDataStore? = nil,
       verifiedStore: WKWebsiteDataStore? = nil, verifiedRead: VerifiedSiteSession.Read? = nil,
       detailPlayer: Detail91Player? = nil) {
    let configuration = WKWebViewConfiguration()
    isolatedImage = imageStore != nil
    self.verifiedRead = verifiedRead
    self.detailPlayer = detailPlayer
    restricted91 = detailPlayer != nil
    if let detailPlayer {
      VerifiedSiteSession.installPlayback91(in: configuration, address: "https://91porn.com/view_video.php?viewkey=" + detailPlayer.work)
      configuration.userContentController.add(detailPlayer.rules)
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
      configuration.mediaTypesRequiringUserActionForPlayback = .all
    }
    configuration.websiteDataStore = imageStore ?? verifiedStore ?? .nonPersistent()
    if imageStore == nil && verifiedStore == nil {
      SiteWindowCookies.configure(configuration.websiteDataStore, proxy: proxy)
    }
    #if os(iOS)
    if origin.host == "91porn.com", !media { configuration.allowsInlineMediaPlayback = true }
    #endif
    view = WKWebView(frame: .zero, configuration: configuration)
    self.origin = origin
    self.domains = domains
    self.media = media
    super.init()
    view.navigationDelegate = self
  }

  func start(input: BrowserContext, deadline: DispatchTime, read: VerifiedSiteSession.Read?) {
    rendered91 = nil
    ordinary91 = verifiedRead == nil && read?.source == "porn91" ? read : nil
    requestDeadline = deadline
    ready = false
    reusable = false
    recovering = false
    challengeRetried = false
    submittedGeneration = nil
    submissions = 0
    documentURL = nil
    posts = nil
    status = 200
    syncSession = !media && input.syncCookies
    view.customUserAgent = input.agent
    if media {
      view.load(URLRequest(url: bootstrapURL, timeoutInterval: 15))
      return
    }
    let headers = input.headers
    if syncSession, let url = input.document, url.scheme == "https",
       url.host == origin.host, url.user == nil, url.password == nil,
       (url.port ?? 443) == (origin.port ?? 443) {
      documentURL = url
      posts = input.posts
    }
    // A zero-size viewport can leave a responsive player uninitialized.
    if origin.host == "91porn.com" {
      let work = VerifiedVideoPage.work(source: "porn91", address: documentURL?.absoluteString ?? "")
      view.frame = work == nil ? .zero : CGRect(x: 0, y: 0, width: 390, height: 844)
    }
    // The confirmed store already has WebKit's latest cookies. Re-seeding
    // it from an earlier request can overwrite a rotation by the website.
    let rows = verifiedRead == nil ? input.cookies : []
    seed = rows
    Task { @MainActor in
      for row in rows {
        guard !closed, let address = row["url"], let url = URL(string: address),
              url.scheme == "https", let header = row["header"] else { continue }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url) {
          await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        }
      }
      guard !closed else { return }
      if let url = documentURL {
        var request = URLRequest(url: url)
        request.setValue(headers["accept"], forHTTPHeaderField: "Accept")
        view.load(request)
      } else {
        view.loadHTMLString("<!doctype html><body></body>", baseURL: origin)
      }
    }
  }

  func enqueue(id: String, payload: String, completion: @escaping (String) -> Void) {
    guard !closed else { completion(#"{"error":"CANCELLED"}"#); return }
    queue.append(Job(id: id, payload: payload, completion: completion))
    runNext()
  }

  func cancel(_ id: String) {
    if let index = queue.firstIndex(where: { $0.id == id }) {
      let job = queue.remove(at: index)
      if queue.isEmpty && current == nil && !ready { close(#"{"error":"CANCELLED"}"#) }
      job.completion(#"{"error":"CANCELLED"}"#)
    } else if current?.id == id {
      view.evaluateJavaScript("globalThis.controller?.abort()", in: nil, in: .defaultClient) { _ in }
      complete(id, #"{"error":"CANCELLED"}"#)
    }
  }

  func close(_ response: String) {
    guard !closed else { return }
    closed = true
    view.navigationDelegate = nil
    view.stopLoading()
    let pending = queue
    queue.removeAll()
    let job = current
    current = nil
    job?.completion(response)
    for queued in pending { queued.completion(response) }
  }

  private func complete(_ id: String, _ response: String) {
    guard let job = current, job.id == id else { return }
    current = nil
    job.completion(response)
    runNext()
  }

  private func runNext() {
    guard ready, !closed, current == nil, !queue.isEmpty else { return }
    let job = queue.removeFirst()
    current = job
    view.callAsyncJavaScript(Self.script, arguments: ["payload": job.payload, "isolatedImage": isolatedImage],
                             in: nil, in: .defaultClient) { [weak self] result in
      guard let self, self.current?.id == job.id else { return }
      let raw = (try? result.get() as? String) ?? #"{"error":"NETWORK"}"#
      if self.syncSession {
        self.finishRead(job.id, raw)
      } else {
        self.complete(job.id, raw)
      }
    }
  }

  private func finishRead(_ id: String, _ raw: String) {
    guard var value = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
          let status = value["status"] as? Int,
          let address = value["url"] as? String, let url = URL(string: address),
          url.scheme == "https", url.user == nil, url.password == nil,
          let host = url.host?.lowercased(), host == origin.host?.lowercased(),
          (url.port ?? 443) == (origin.port ?? 443) else { complete(id, raw); return }
    if value["_needsChallenge"] as? Bool == true {
      let embedded = value["_embeddedTurnstile"] as? Bool == true
      let cap: Double = embedded ? 10 : 22
      let targetDeadline = min(requestDeadline - 2, .now() + cap)
      if syncSession, !recovering, !challengeRetried, let job = current,
         let input = try? JSONSerialization.jsonObject(with: Data(job.payload.utf8)) as? [String: Any],
         input["method"] as? String == "GET", input["body"] == nil || input["body"] is NSNull,
         input["allowChallenge"] as? Bool != false, input["redirect"] as? String != "error",
         let requested = input["url"] as? String, let target = URL(string: requested),
         target.scheme == "https", target.host?.lowercased() == host, (target.port ?? 443) == 443,
         target.user == nil, target.password == nil,
         targetDeadline > .now() + 3 {
        challengeRetried = true
        reusable = false
        ready = false
        current = nil
        queue.insert(job, at: 0)
        documentURL = target
        documentDeadline = targetDeadline
        view.load(URLRequest(url: target, timeoutInterval: 15))
        return
      }
      let fallback: [String: Any] = ["status": status, "url": address, "headers": [:],
                                     "bodyBase64": "", "confirmationRequired": true]
      let encoded = try? JSONSerialization.data(withJSONObject: fallback)
      complete(id, encoded.map { String(decoding: $0, as: UTF8.self) } ?? raw)
      return
    }
    guard (200..<300).contains(status) else { complete(id, raw); return }
    if value["confirmationRequired"] as? Bool == true {
      guard !recovering, let job = current,
            let input = try? JSONSerialization.jsonObject(with: Data(job.payload.utf8)) as? [String: Any],
            input["method"] as? String == "GET", input["body"] == nil || input["body"] is NSNull,
            input["allowConfirmation"] as? Bool != false, input["redirect"] as? String != "error",
            let rule = input["confirmation"] as? [String: Any], let auto = rule["auto"] as? [String: Any],
            let requested = input["url"] as? String, let target = URL(string: requested),
            target.scheme == "https", target.host?.lowercased() == host, (target.port ?? 443) == 443,
            target.user == nil, target.password == nil else { complete(id, raw); return }
      let isMultiStage = auto["questionnaire"] is [String: Any]
      let targetDeadline = min(requestDeadline - 2, .now() + (isMultiStage ? 24 : 18))
      guard targetDeadline > .now() + 4 else { complete(id, raw); return }
      // Keep the original read queued across the form's navigation. Its single replay
      // uses the original request headers and address, never the form's submission URL.
      recovering = true
      reusable = false
      submittedGeneration = nil
      submissions = 0
      confirmationDeadline = targetDeadline
      confirmationFailure = raw
      ready = false
      current = nil
      queue.insert(job, at: 0)
      documentURL = url
      DispatchQueue.main.asyncAfter(deadline: confirmationDeadline) { [weak self] in
        guard let self, self.recovering, !self.closed, self.queue.first?.id == id else { return }
        self.close(self.confirmationFailure)
      }
      if view.url == url && !view.isLoading { inspectConfirmation(job, stable: nil) }
      else { view.load(URLRequest(url: url, timeoutInterval: 15)) }
      return
    }
    if recovering || challengeRetried { value["recoveryAttempted"] = true }
    Task { @MainActor in
      let jar = view.configuration.websiteDataStore.httpCookieStore
      let cookies: [HTTPCookie] = await withCheckedContinuation { done in
        jar.getAllCookies { done.resume(returning: $0) }
      }
      guard !closed, current?.id == id else { return }
      let agent = try? await SiteWindowCookies.userAgent(in: view)
      guard !closed, current?.id == id else { return }
      let headers = SiteWindowCookies.headers(cookies, host: host, url: url)
      if value.removeValue(forKey: "_hiddenGate") as? Bool == true || recovering,
         let payload = current?.payload,
         let input = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
         let rule = input["confirmation"] as? [String: Any],
         let required = rule["requiredCookies"] as? [String] {
        let names = Set(headers.compactMap { header -> String? in
          let pair = header.prefix { $0 != ";" }.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          guard pair.count == 2, !pair[1].isEmpty else { return nil }
          return String(pair[0])
        })
        if !required.allSatisfy(names.contains) {
          value["confirmationRequired"] = true
          value["bodyBase64"] = ""
          let encoded = try? JSONSerialization.data(withJSONObject: value)
          complete(id, encoded.map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"CONFIG"}"#)
          return
        }
      }
      var transferable: VerifiedSiteSession.Read?
      if let read = verifiedRead ?? ordinary91, !read.playback, let page = read.detail, read.address == address,
         value["confirmationRequired"] as? Bool != true, !recovering, documentURL == url {
        let version = generation
        let choices = try? await page.captureChoices(in: view)
        guard !closed, current?.id == id else { return }
        if generation == version {
          if ordinary91 != nil {
            rendered91 = VerifiedSiteSession.Rendered91Choice(markup: choices, read: read, view: view)
          } else {
            VerifiedSiteSession.rememberChoices(choices, for: read, in: view)
          }
          // A verified foreground detail may use its own approved temporary
          // store. Never adopt a replay, a superseded grant or a native choice.
          if choices?.isEmpty ?? true, !read.replay, read.source == "porn91" { transferable = read }
        }
      }
      value["cookies"] = headers
      value["userAgent"] = agent
      // An interactive detail document is never returned to the idle pool.
      // It may be adopted only when the standard native route has no URL.
      reusable = !recovering && posts == nil && (!restricted91 || rendered91 != nil)
      if let detailPlayer, let read = transferable, rendered91 == nil, !recovering,
         !challengeRetried, !challenged, isHTML91, (200..<300).contains(self.status),
         !view.isLoading, !closed, documentURL == url, view.url == url,
         value["confirmationRequired"] as? Bool != true {
        detailPlayer.receive(view, read: read, verified: verifiedRead != nil)
      }
      let encoded = try? JSONSerialization.data(withJSONObject: value)
      complete(id, encoded.map { String(decoding: $0, as: UTF8.self) } ?? raw)
    }
  }

  private func inspectConfirmation(_ job: Job, stable: (marker: String, since: DispatchTime)?) {
    guard !closed, queue.first?.id == job.id, recovering else { return }
    guard DispatchTime.now() < confirmationDeadline, let target = documentURL,
          let url = view.url, allowed(url), (200..<300).contains(status) else {
      close(confirmationFailure)
      return
    }
    let version = generation
    let alreadySubmitted = submittedGeneration == version || submissions >= 4
    let script = "return " + documentConfirmationScript() +
      "(JSON.parse(payload).confirmation, target, submitted)"
    view.callAsyncJavaScript(script, arguments: ["payload": job.payload, "target": target.absoluteString,
                                                 "submitted": alreadySubmitted], in: nil, in: .defaultClient) { [weak self] result in
      guard let self, !self.closed, self.recovering, self.queue.first?.id == job.id else { return }
      guard DispatchTime.now() < self.confirmationDeadline else {
        self.close(self.confirmationFailure)
        return
      }
      let state = try? result.get() as? String
      if state == "SUBMITTED" {
        self.submittedGeneration = version
        self.submissions += 1
      } else if state == nil || version != self.generation || self.view.url != url {
        self.submittedGeneration = version
      }
      guard version == self.generation else { return }
      var next: (marker: String, since: DispatchTime)?
      if let state, state.hasPrefix("READY:"), self.view.url == url {
        if let stable, stable.marker == state {
          if DispatchTime.now() >= stable.since + 0.5 {
            self.ready = true
            self.runNext()
            return
          }
          next = stable
        } else { next = (state, .now()) }
      }
      let observation = next
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
        guard let self, self.generation == version else { return }
        self.inspectConfirmation(job, stable: observation)
      }
    }
  }

  private func allowed(_ url: URL?) -> Bool {
    guard let url else { return false }
    if !media && documentURL == nil { return url == origin || url.absoluteString == "about:blank" }
    guard url.scheme == "https", url.port == nil || url.port == 443,
          url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
    if !media { return host == origin.host?.lowercased() }
    return domains.contains { domain in
      let name = domain.lowercased()
      return !name.isEmpty && (host == name || host.hasSuffix("." + name))
    }
  }

  // Apply the same narrow subframe rules before and after redirects. A child
  // response must never replace the status or terminate the main document.
  private func allowedSubframe(_ url: URL?) -> Bool {
    guard let url else { return false }
    if SitePagePolicy.isInlineFrame(url) { return true }
    return url.scheme?.lowercased() == "https" && url.host?.lowercased() == "challenges.cloudflare.com"
      && url.user == nil && url.password == nil && (url.port ?? 443) == 443
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
    guard let frame = action.targetFrame, !action.shouldPerformDownload else {
      decisionHandler(.cancel)
      return
    }
    if !frame.isMainFrame {
      decisionHandler(!closed && allowedSubframe(action.request.url) ? .allow : .cancel)
      return
    }
    guard !closed, allowed(action.request.url) else {
      decisionHandler(.cancel)
      close(#"{"error":"BLOCKED"}"#)
      return
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
               decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
    if !response.isForMainFrame {
      decisionHandler(!closed && response.canShowMIMEType && allowedSubframe(response.response.url) ? .allow : .cancel)
      return
    }
    guard !closed, allowed(response.response.url) else {
      decisionHandler(.cancel)
      close(#"{"error":"BLOCKED"}"#)
      return
    }
    let http = response.response as? HTTPURLResponse
    status = http?.statusCode ?? 200
    isHTML91 = http?.mimeType == "text/html" || http?.mimeType == "application/xhtml+xml"
    challenged = http?.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge"
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    activeNavigation = navigation
    generation += 1
    isHTML91 = false
    ready = false
    status = 200
    challenged = false
    if let job = current { complete(job.id, #"{"error":"CONNECTION"}"#) }
  }

  // A server-rendered GET can be read once its DOM is interactive. Waiting
  // for unrelated images and media to finish can exhaust the request deadline.
  // Preserve the full navigation lifecycle for verification, forms and media.
  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    guard !closed, navigation === activeNavigation, !media, !recovering, !challengeRetried, !restricted91,
          documentURL != nil, posts == nil, (200..<300).contains(status), allowed(webView.url),
          let job = queue.first, let input = try? JSONSerialization.jsonObject(with: Data(job.payload.utf8)) as? [String:Any],
          input["confirmation"] as? [String:Any] == nil else { return }
    let version = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, id = job.id] in
      self?.checkDOM(version, id: id)
    }
  }

  private func checkDOM(_ version: Int, id: String) {
    guard !closed, generation == version, inspectingGeneration != version,
          current == nil, let job = queue.first, job.id == id, DispatchTime.now() < requestDeadline - 1 else { return }
    let probe = """
      document.contentType === 'text/html' && document.readyState !== 'loading' &&
        !!document.body && document.links.length >= 12
      """
    view.evaluateJavaScript(probe, in: nil, in: .defaultClient) { [weak self] result in
      guard let self, !self.closed, self.generation == version, self.inspectingGeneration != version,
            self.queue.first?.id == job.id, self.current == nil else { return }
      if (try? result.get() as? Bool) == true, self.allowed(self.view.url) {
        self.inspectingGeneration = version
        self.documentDeadline = min(self.requestDeadline - 2, .now() + 25)
        self.inspectDocument(job, stable: false)
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.checkDOM(version, id: id) }
      }
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !closed, navigation === activeNavigation else { return }
    guard allowed(webView.url) else { close(#"{"error":"BLOCKED"}"#); return }
    if recovering, let job = queue.first {
      inspectConfirmation(job, stable: nil)
      return
    }
    guard inspectingGeneration != generation else { return }
    if !challengeRetried {
      documentDeadline = min(requestDeadline - 2, .now() + 25)
    }
    if documentURL != nil, let job = queue.first {
      inspectingGeneration = generation
      if let posts {
        if challenged {
          rejectDocument(blocked: false, confirmation: true)
          return
        }
        if status == 200, webView.url == documentURL {
          readPosts(posts, job: job)
          return
        }
      }
      inspectDocument(job, stable: false)
      return
    }
    guard media else { ready = true; runNext(); return }
    inspectMediaDocument(until: min(documentDeadline, .now() + 3))
  }

  // A completed public API document is already the response. Consume it
  // once, using the same restricted projection as the visible sheet.
  private func readPosts(_ posts: VerifiedPostResponse, job: Job) {
    let version = generation
    Task { @MainActor in
      // WebKit can deliver didFinish just before isLoading settles. Wait
      // only for this document, never across a reload or a cancellation.
      while view.isLoading {
        guard !closed, version == generation, queue.first?.id == job.id else { return }
        guard DispatchTime.now() < documentDeadline else {
          close(#"{"error":"RECEIVE_TIMEOUT"}"#)
          return
        }
        try? await Task.sleep(for: .milliseconds(50))
      }
      guard !closed, version == generation, queue.first?.id == job.id else { return }
      let body = try? await posts.capture(in: view)
      guard !closed, version == generation, queue.first?.id == job.id else { return }
      guard let body, let url = documentURL, view.url == url else {
        // An HTML challenge or access-denied page still needs normal handling.
        inspectDocument(job, stable: false)
        return
      }
      let response: [String: Any] = ["status": status, "url": url.absoluteString,
        "headers": ["content-type": "application/json"], "bodyBase64": Data(body.utf8).base64EncodedString()]
      guard let bytes = try? JSONSerialization.data(withJSONObject: response) else {
        rejectDocument(blocked: false, confirmation: false)
        return
      }
      current = queue.removeFirst()
      finishRead(job.id, String(decoding: bytes, as: UTF8.self))
    }
  }

  private func inspectDocument(_ job: Job, stable: Bool, challengeSince: DispatchTime? = nil,
                               settleChecks: Int = 0, sampled: Bool = false) {
    guard !closed, queue.first?.id == job.id else { return }
    let version = generation
    let document91 = stable && (200..<300).contains(status) &&
      VerifiedVideoPage.work(source: "porn91", address: view.url?.absoluteString ?? "") != nil
    let waitForPlayer = document91 && settleChecks < 12 && DispatchTime.now() + 1 < documentDeadline
    // A preroll is often a perfectly valid MP4. Check the player's state
    // before accepting the first URL, including when it already has a src.
    if document91, !sampled, [0, 3, 8, 11, 12].contains(settleChecks),
       let url = documentURL, view.url == url {
      Task { @MainActor [weak self] in
        guard let self, !self.closed, self.generation == version, self.queue.first?.id == job.id else { return }
        try? await Rendered91Player.sample(in: self.view, url: url)
        guard self.generation == version else { return }
        self.inspectDocument(job, stable: stable, challengeSince: challengeSince, settleChecks: settleChecks, sampled: true)
      }
      return
    }
    let script = #"""
      if (document.contentType !== 'text/html') return null;
      if (document.readyState === 'loading') return 'LOADING';
      const html = document.documentElement?.outerHTML || '';
      const firewallBlocked = status === 403 && /cf-error-details/i.test(html) &&
        /you have been blocked|why have i been blocked|error(?:\s+code)?[\s:]*10(?:0[69]|20)\b/i.test(html.replace(/<[^>]+>/g, ' '));
      if (firewallBlocked) return 'BLOCKED';
      const title = (document.title || '').trim();
      const verificationTitle = !(/cf-error-details/i.test(html) &&
        /you have been blocked|why have i been blocked|error(?:\s+code)?[\s:]*10(?:0[69]|20)\b/i.test(html.replace(/<[^>]+>/g, ' '))) &&
        (/^(?:Just a moment(?:\.{3}|…)?\s*$|Attention Required!?\s*\|\s*Cloudflare\b)/i.test(title) ||
         (/cloudflare/i.test(html) && /^(?:请稍候|請稍候|请稍等|請稍等|しばらくお待ちください|잠시만 기다리세요|Un momento|Einen Moment|Один момент|لحظة واحدة)[\s.…!！]*$/i.test(title)));
      if (/(?:window\.)?_cf_chl_opt\s*=|\bid\s*=\s*["'](?:challenge-form|cf-challenge-running)["']/i.test(html) ||
          verificationTitle) return 'CONFIRM';
      const {selector, readySelector} = JSON.parse(payload).confirmation || {};
      let confirmationRequired = false;
      let _hiddenGate = false;
      try {
        const view = document.defaultView;
        const hiddenEl = el => {
          if (el.closest('[hidden]') || el.style?.display === 'none') return true;
          if (view && typeof view.getComputedStyle === 'function') {
            const style = view.getComputedStyle(el);
            if (style && (style.display === 'none' || style.visibility === 'hidden' || Number(style.opacity) === 0)) return true;
          }
          if (view && typeof el.getClientRects === 'function') {
            const rects = el.getClientRects();
            if (rects && rects.length === 0) return true;
          }
          return false;
        };
        const hasReady = !!(readySelector && document.querySelector(readySelector));
        if (!hasReady) {
          const tsSel = 'iframe[src^="https://challenges.cloudflare.com/"], .cf-turnstile, input[name="cf-turnstile-response"]';
          const hasTs = /challenges\.cloudflare\.com\/turnstile|\bcf-turnstile\b|name\s*=\s*["']cf-turnstile-response["']/i.test(html) ||
            !!document.querySelector(tsSel);
          if (hasTs) {
            const widgets = [...document.querySelectorAll(tsSel)];
            const anyVisible = widgets.length === 0 || widgets.some(el => (el.tagName === 'INPUT' && el.type === 'hidden') || !hiddenEl(el));
            const bodyText = (document.body && (document.body.innerText || document.body.textContent) || '').replace(/\s+/g, ' ').trim();
            if (anyVisible && bodyText.length < 1500 && document.querySelectorAll('article, video, audio').length === 0 &&
                document.querySelectorAll('a[href]').length < 25) return 'TURNSTILE';
          }
        }
        if (selector && document.querySelector(selector)) {
          _hiddenGate = hasReady && [...document.querySelectorAll(selector)].every(hiddenEl);
          confirmationRequired = !_hiddenGate;
        } else if (status >= 200 && status < 300 && readySelector && !hasReady) {
          return 'LOADING';
        }
      }
      catch { return JSON.stringify({error:'CONFIG'}); }
      // A page full of navigation links may still be waiting for its main player.
      // Only sample the original document. Never refresh a counted video view.
      const pageHTML = !confirmationRequired && location.href === JSON.parse(payload).url ?
        \#(document91 ? VerifiedVideoPage.document91 : "html") : html;
      if (pageHTML === 'SETTLING' || pageHTML === 'PREROLL') return pageHTML;
      const bytes = new TextEncoder().encode(pageHTML);
      if (bytes.length > 16777216) return JSON.stringify({error:'LIMIT'});
      const chunks = [];
      for (let i = 0; i < bytes.length; i += 32768)
        chunks.push(String.fromCharCode(...bytes.subarray(i, i + 32768)));
      return JSON.stringify({status, url:location.href, confirmationRequired, _hiddenGate,
        headers:{'content-type':'text/html; charset=utf-8'},bodyBase64:btoa(chunks.join(''))});
      """#
    view.callAsyncJavaScript(script, arguments: ["status": status, "payload": job.payload, "waitForPlayer": waitForPlayer],
                             in: nil, in: .defaultClient) { [weak self] result in
      guard let self, !self.closed, self.generation == version, self.queue.first?.id == job.id else { return }
      if let raw = try? result.get() as? String {
        if raw == "BLOCKED" {
          self.rejectDocument(blocked: true, confirmation: false)
          return
        }
        if raw == "CONFIRM" || raw == "TURNSTILE" {
          let firstSeen = challengeSince ?? .now()
          // Give a transient interstitial time to settle. A human cannot interact with this hidden view.
          let waitLimit = min(self.documentDeadline, firstSeen + 3)
          if DispatchTime.now() < waitLimit {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
              guard let self, self.generation == version else { return }
              self.inspectDocument(job, stable: false, challengeSince: firstSeen)
            }
            return
          }
          self.rejectDocument(blocked: false, confirmation: true)
          return
        }
        if raw == "SETTLING" || raw == "PREROLL" {
          // Only extend the wait when the page itself is advancing. Keep
          // the original request deadline and never start or seek the ad.
          let playing = raw == "PREROLL"
          let next = playing ? 11 : settleChecks + 1
          DispatchQueue.main.asyncAfter(deadline: .now() + (playing ? 0.5 : 0.3)) { [weak self] in
            guard let self, self.generation == version else { return }
            self.inspectDocument(job, stable: true, challengeSince: challengeSince, settleChecks: next)
          }
          return
        }
        let loading = raw == "LOADING"
        if loading || (!stable && (200..<300).contains(self.status)) {
          guard DispatchTime.now() < self.documentDeadline else {
            self.close(#"{"error":"RECEIVE_TIMEOUT"}"#)
            return
          }
          DispatchQueue.main.asyncAfter(deadline: .now() + (loading ? 0.25 : 0.5)) { [weak self] in
            guard let self, self.generation == version else { return }
            self.inspectDocument(job, stable: !loading, challengeSince: challengeSince)
          }
          return
        }
        self.current = self.queue.removeFirst()
        self.finishRead(job.id, raw)
      } else if self.posts != nil {
        // Preserve the HTTP status but withhold unsafe content. The plugin
        // reports invalid JSON without a transport error triggering a retry.
        self.rejectDocument(blocked: false, confirmation: false)
      } else {
        self.ready = true
        self.runNext()
      }
    }
  }

  private func inspectMediaDocument(until deadline: DispatchTime) {
    let version = generation
    let missingBootstrap = status == 404 && view.url == bootstrapURL
    let inspect = #"""
      const html = document.documentElement?.outerHTML || '';
      const blocked = /cf-error-details/i.test(html) &&
        /you have been blocked|why have i been blocked|error(?:\s+code)?[\s:]*10(?:0[69]|20)\b/i.test(html.replace(/<[^>]+>/g, ' '));
      if (status === 403 && blocked) return 'blocked';
      const title = (document.title || '').trim();
      const verifyTitle = !blocked && (/^(?:Just a moment(?:\.{3}|…)?\s*$|Attention Required!?\s*\|\s*Cloudflare\b)/i.test(title) ||
        (/cloudflare/i.test(html) && /^(?:请稍候|請稍候|请稍等|請稍等|しばらくお待ちください|잠시만 기다리세요|Un momento|Einen Moment|Один момент|لحظة واحدة)[\s.…!！]*$/i.test(title)));
      const tsSel = 'iframe[src^="https://challenges.cloudflare.com/"], .cf-turnstile, input[name="cf-turnstile-response"]';
      const bodyText = (document.body && (document.body.innerText || document.body.textContent) || '').replace(/\s+/g, ' ').trim();
      const turnstile = (/challenges\.cloudflare\.com\/turnstile|\bcf-turnstile\b|name\s*=\s*["']cf-turnstile-response["']/i.test(html) ||
        !!document.querySelector(tsSel)) && bodyText.length < 1500 &&
        document.querySelectorAll('article, video, audio').length === 0 && document.querySelectorAll('a[href]').length < 25;
      if (document.querySelector('#challenge-form,#cf-challenge-running') ||
          verifyTitle || /_cf_chl_opt\s*=/i.test(html) || turnstile) return 'confirm';
      return status < 400 && html.length > 0 ? 'ready' : 'error';
      """#
    view.callAsyncJavaScript(inspect, arguments: ["status": missingBootstrap ? 200 : status],
                                in: nil, in: .defaultClient) { [weak self] result in
      guard let self, !self.closed, version == self.generation else { return }
      let state = try? result.get() as? String
      if state == "confirm", DispatchTime.now() < deadline {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
          guard let self, !self.closed, version == self.generation else { return }
          self.inspectMediaDocument(until: deadline)
        }
        return
      }
      if state == "confirm" || state == "blocked" || (self.status >= 400 && !missingBootstrap) {
        self.rejectDocument(blocked: state == "blocked", confirmation: state == "confirm")
        return
      }
      guard state == "ready" else { self.close(#"{"error":"BLOCKED"}"#); return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        guard let self, !self.closed, version == self.generation, !self.view.isLoading else { return }
        self.ready = true
        self.runNext()
      }
    }
  }

  private func rejectDocument(blocked: Bool, confirmation: Bool) {
    let pending = queue
    queue.removeAll()
    close(#"{"error":"BLOCKED"}"#)
    for job in pending {
      guard let input = try? JSONSerialization.jsonObject(with: Data(job.payload.utf8)) as? [String: Any],
            let target = input["url"] as? String else { job.completion(#"{"error":"CONFIG"}"#); continue }
      let response: [String: Any] = ["url": target, "status": status,
        "firewallBlocked": blocked, "confirmationRequired": confirmation, "bodyBase64": ""]
      let bytes = try? JSONSerialization.data(withJSONObject: response)
      job.completion(bytes.map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"BLOCKED"}"#)
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    navigationFailed(navigation, error)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
               withError error: Error) {
    navigationFailed(navigation, error)
  }

  private func navigationFailed(_ navigation: WKNavigation?, _ error: Error) {
    guard !closed, navigation === activeNavigation else { return }
    let code: String
    switch (error as? URLError)?.code {
    case .cancelled: code = "CANCELLED"
    case .cannotFindHost, .dnsLookupFailed: code = "DNS"
    case .timedOut: code = "RECEIVE_TIMEOUT"
    case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet: code = "CONNECTION"
    case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
         .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
         .clientCertificateRequired: code = "BLOCKED"
    default: code = "NETWORK"
    }
    close(#"{"error":"\#(code)"}"#)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    close(#"{"error":"NETWORK"}"#)
  }

  private static let script = #"""
    const p = JSON.parse(payload);
    const controller = globalThis.controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), p.timeoutMs || 30000);
    try {
      const redirect = isolatedImage || p.redirect === 'error' ? 'manual' : 'follow';
      const r = await fetch(p.url, {
        method: p.method, headers: p.headers, body: p.body ?? undefined,
        cache: p.refreshListing === true && !isolatedImage ? 'no-cache' : 'default',
        credentials: isolatedImage ? 'same-origin' : (p.credentials || 'include'), redirect,
        signal: controller.signal
      });
      if (redirect === 'manual' &&
          (r.type === 'opaqueredirect' || [301,302,303,307,308].includes(r.status))) {
        return JSON.stringify({error:'BLOCKED'});
      }
      const reader = r.body?.getReader();
      const chunks = [];
      let size = 0;
      while (reader) {
        const {done, value} = await reader.read();
        if (done) break;
        size += value.length;
        if (size > (p.maxBytes || 16777216)) {
          await reader.cancel();
          return JSON.stringify({error:'LIMIT'});
        }
        for (let i=0; i<value.length; i+=32768)
          chunks.push(String.fromCharCode(...value.subarray(i, i+32768)));
      }
      const body = chunks.join('');
      if (r.status === 403 && /cf-error-details/i.test(body) &&
          /you have been blocked|why have i been blocked|error(?:\s+code)?[\s:]*10(?:0[69]|20)\b/i.test(body.replace(/<[^>]+>/g, ' '))) {
        return JSON.stringify({status:403, url:r.url, headers:{}, bodyBase64:'', firewallBlocked:true});
      }
      const contentType = r.headers.get('content-type') || '';
      const html = /^text\/html\b/i.test(contentType);
      const selector = p.confirmation?.selector;
      const readySelector = p.confirmation?.readySelector;
      let text = '';
      if (html && body.length <= 2097152) {
        const charset = /(?:^|;)\s*charset\s*=\s*["']?([^;"'\s]+)/i.exec(contentType)?.[1];
        let decoder;
        try { decoder = new TextDecoder(charset); }
        catch { decoder = new TextDecoder(); }
        text = decoder.decode(Uint8Array.from(body, ch => ch.charCodeAt(0)));
      }
      const head = text.slice(0, 65536);
      const titleMatch = html && /<title[^>]*>([^<]*)<\/title>/i.exec(head)?.[1]?.trim();
      const verifyTitle = !!(titleMatch && (
        /^(?:Just a moment(?:\.{3}|…)?\s*$|Attention Required!?\s*\|\s*Cloudflare\b)/i.test(titleMatch) ||
        (/cloudflare/i.test(head) && /^(?:请稍候|請稍候|请稍等|請稍等|しばらくお待ちください|잠시만 기다리세요|Un momento|Einen Moment|Один момент|لحظة واحدة)[\s.…!！]*$/i.test(titleMatch))));
      const maybeTurnstile = html && /challenges\.cloudflare\.com\/turnstile|\bcf-turnstile\b|name\s*=\s*["']cf-turnstile-response["']/i.test(head);
      let doc = null;
      if (text && (selector || maybeTurnstile)) {
        doc = new DOMParser().parseFromString(text, 'text/html');
      }
      let turnstile = false;
      if (maybeTurnstile && doc) {
        let hasReady = false;
        if (readySelector) { try { hasReady = !!doc.querySelector(readySelector); } catch (_) {} }
        if (!hasReady) {
          const tsSel = 'iframe[src^="https://challenges.cloudflare.com/"], .cf-turnstile, input[name="cf-turnstile-response"]';
          const widgets = [...doc.querySelectorAll(tsSel)];
          const anyVisible = widgets.length === 0 || widgets.some(el =>
            (el.tagName === 'INPUT' && el.type === 'hidden') || !(el.closest('[hidden]') || el.style?.display === 'none'));
          const bodyText = (doc.body && (doc.body.innerText || doc.body.textContent) || '').replace(/\s+/g, ' ').trim();
          turnstile = anyVisible && bodyText.length < 1500 &&
            doc.querySelectorAll('article, video, audio').length === 0 && doc.querySelectorAll('a[href]').length < 25;
        }
      }
      const marked = r.headers.get('cf-mitigated') === 'challenge' ||
        (html && /_cf_chl_opt\s*=|\bid\s*=\s*["'](?:challenge-form|cf-challenge-running)["']/i.test(head)) ||
        turnstile;
      if (p.method === 'GET' && p.allowChallenge !== false && marked) {
        return JSON.stringify({_needsChallenge:true, _embeddedTurnstile:turnstile, status:r.status, url:r.url});
      }
      if (verifyTitle || marked) {
        return JSON.stringify({status:r.status, url:r.url, headers:{}, bodyBase64:'', confirmationRequired:true});
      }
      let confirmationRequired = false;
      let _hiddenGate = false;
      if (html && selector && doc) {
        try {
          if (doc.querySelector(selector)) {
            _hiddenGate = !!(readySelector && doc.querySelector(readySelector)) &&
              [...doc.querySelectorAll(selector)].every(el => el.closest('[hidden]') || el.style.display === 'none');
            confirmationRequired = !_hiddenGate;
          }
        } catch { return JSON.stringify({error:'CONFIG'}); }
      }
      return JSON.stringify({status:r.status, url:r.url, headers:Object.fromEntries(r.headers),
        bodyBase64:btoa(body), confirmationRequired, _hiddenGate});
    } catch (error) {
      return JSON.stringify({error:error.name === 'AbortError' ? 'RECEIVE_TIMEOUT' : 'NETWORK'});
    } finally { clearTimeout(timer); }
    """#
}


// Construct this value before crossing into the WebKit actor. Never send
// untyped JSON, cookie jars or request bodies across executors.
struct BrowserContext: Sendable {
  let allowsReuse: Bool
  let syncCookies: Bool
  let agent: String?
  let cookies: [[String: String]]
  let headers: [String: String]
  let document: URL?
  let posts: VerifiedPostResponse?

  init(_ input: [String: Any], sourceKey: String = "") {
    allowsReuse = input["resetContext"] as? Bool != true
    let allowDocument = input["allowDocument"] as? Bool != false
    let source = input["documentDomains"] == nil && input["mediaSession"] == nil &&
      input["credentials"] as? String != "omit"
    syncCookies = source && (allowDocument || Self.verifiedReplay(input))
    agent = input["userAgent"] as? String
    cookies = input["cookies"] as? [[String: String]] ?? []
    headers = input["headers"] as? [String: String] ?? [:]
    if allowDocument, input["method"] as? String == "GET", input["redirect"] as? String != "error",
       input["responseType"] as? String != "base64", input["body"] == nil || input["body"] is NSNull,
       headers.isEmpty || (headers.count == 1 && headers["accept"]?.lowercased().contains("text/html") == true),
       let address = input["url"] as? String, let url = URL(string: address) {
      // Only the exact, public, header-free post routes have a document
      // reader. Other JSON APIs remain fetch-only, including manual replays.
      if source, headers.isEmpty, input["headers"] == nil || input["headers"] is [String: String],
         input["origin"] as? String == "https://konachan.com/", input["hasSiteHeaders"] == nil,
         input["bodyBase64"] == nil, input["confirmation"] == nil, input["verifiedPartition"] == nil,
         input["responseType"] == nil || input["responseType"] is NSNull || input["responseType"] as? String == "text",
         input["allowChallenge"] as? Bool != false, input["allowConfirmation"] as? Bool != false {
        posts = VerifiedPostResponse(source: sourceKey, address: address)
      } else { posts = nil }
      document = posts != nil || !headers.isEmpty || url.pathExtension.lowercased() != "json" ? url : nil
    } else {
      posts = nil
      document = nil
    }
  }

  static func externalImage(_ input: [String: Any]) -> URL? {
    let headers = input["headers"] as? [String: String] ?? [:]
    guard headers.keys.allSatisfy({ ["accept", "accept-language", "origin", "referer"].contains($0.lowercased()) }),
          input["userAgent"] == nil, input["hasSiteHeaders"] == nil, input["mediaSession"] == nil,
          input["credentials"] as? String == "omit", input["allowChallenge"] as? Bool == false,
          input["method"] as? String == "GET", input["body"] == nil,
          (input["cookies"] as? [[String: String]])?.isEmpty == true,
          let raw = input["url"] as? String, let url = URL(string: raw), raw.utf8.count <= 8192, url.fragment == nil,
          let base = input["origin"] as? String, let origin = URL(string: base),
          origin.scheme == "https", (origin.port ?? 443) == 443, origin.user == nil, origin.password == nil,
          origin.query == nil, origin.fragment == nil, origin.path.isEmpty || origin.path == "/",
          let host = url.host?.lowercased(), input["documentDomains"] as? [String] == [host],
          (input["domains"] as? [String])?.contains(host) == true,
          SitePagePolicy.verification(origin).permits(url) else { return nil }
    return url
  }

  // A successful read may renew the verified session without permitting a
  // top-level navigation, redirect, form submission or a second challenge.
  private static func verifiedReplay(_ input: [String: Any]) -> Bool {
    guard input["syncVerifiedSession"] as? Bool == true, input["hasSiteHeaders"] as? Bool != true,
          input["method"] as? String == "GET", input["body"] == nil || input["body"] is NSNull,
          input["redirect"] as? String == "error", input["allowChallenge"] as? Bool == false,
          input["allowConfirmation"] as? Bool == false,
          let address = input["url"] as? String, let url = URL(string: address),
          let base = input["origin"] as? String, let origin = URL(string: base),
          let host = origin.host?.lowercased(), host == url.host?.lowercased(),
          origin.scheme == "https", url.scheme == "https", (origin.port ?? 443) == (url.port ?? 443),
          url.user == nil, url.password == nil else { return false }
    return true
  }
}
