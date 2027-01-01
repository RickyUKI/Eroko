import AVKit
import Observation
import ParkCore
import SwiftUI
import WebKit

private enum VerificationState: Error { case pending }
private enum VisitResult: Error { case dismissed, reviewed, repeatedChallenge }
func siteMessage(_ error: Error) -> String {
  switch error {
  case VisitResult.dismissed: return "已取消"
  case VisitResult.reviewed: return "请核对原站操作结果"
  case VisitResult.repeatedChallenge: return "原站再次要求验证，请重试。"
  case SourceFailure.FirewallBlocked: return "站点拒绝了当前网络的访问，请更换网络或代理后重试"
  case SourceFailure.AddressRejected: return "解析地址被安全策略拒绝，请检查 DNS 或代理"
  case SourceFailure.Proxy: return "代理连接失败，请检查代理设置"
  case SourceFailure.AccessDenied: return "访问受限，请在原站检查权限"
  case SourceFailure.Timeout, SourceFailure.ReceiveTimeout: return "请求超时"
  case SourceFailure.Network, SourceFailure.Connection: return "网络连接失败"
  case SourceFailure.Dns: return "无法解析站点域名"
  case SourceFailure.Limit: return "响应大小超出限制"
  case SourceFailure.Configuration: return "请求参数无效"
  case SourceFailure.NotFound: return "内容不存在或已被删除"
  case SourceFailure.LoginRequired: return "这个站点需要登录后才能浏览"
  case SourceFailure.LoginUnavailable: return "此站点暂不支持在应用内登录，请在原站查看受限内容"
  case SourceFailure.SubscriptionRequired: return "此内容需要原站认证或订阅"
  case SourceFailure.UnlockRequired: return "此内容需要在原站解锁"
  case SourceFailure.DirectoryLocked: return "目录需要登录或密码"
  case SourceFailure.ConfirmationRequired, SiteReadError.confirmation: return "站点需要在浏览器中确认后访问"
  case SourceFailure.Cancelled, is CancellationError: return "请求已取消"
  case SourceFailure.Storage: return "无法读取文件，请重试"
  case SourceFailure.Parse, SiteReadError.malformed, is DecodingError: return "站点返回了无效结果"
  default: return "站点加载失败，请重试"
  }
}

extension InstalledSite {
  func offersLogin(for message: String) -> Bool {
    canSignIn && message == siteMessage(SourceFailure.LoginRequired)
  }

  func accessMessage(_ message: String) -> String {
    if !canSignIn, message == siteMessage(SourceFailure.LoginRequired) {
      return siteMessage(SourceFailure.LoginUnavailable)
    }
    return message
  }
}

@MainActor @Observable final class SitePrompt {
  struct Visit: Identifiable {
    let id: UUID
    let read: ManualRead
  }
  private struct Pending {
    let id: UUID
    let read: ManualRead
    let origin: String?
    let startedAt: ContinuousClock.Instant
    let userRetry: Bool
    let response: CheckedContinuation<ManualRead, Error>
  }
  private(set) var visit: Visit?
  @ObservationIgnored private var active: Pending?
  @ObservationIgnored private var queue: [Pending] = []
  @ObservationIgnored private var verifiedAtByOrigin: [String: ContinuousClock.Instant] = [:]
  @ObservationIgnored private var dismissedAtByOrigin: [String: ContinuousClock.Instant] = [:]

  private func originKey(_ raw: String) -> String? {
    guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
          let host = url.host?.lowercased() else { return nil }
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    return "\(scheme)://\(host):\(port)"
  }

  func perform<T>(userRetry: Bool = false, _ call: (ManualRead?) async throws -> T) async throws -> T {
    let startedAt = ContinuousClock.now
    do { return try await call(nil) } catch SiteReadError.confirmation(let read) {
      let id = UUID()
      guard read.canReadAgain() else { throw VisitResult.reviewed }
      let origin = originKey(read.url()).map { read.sourceKey() + "|" + $0 }
      let choice: ManualRead = try await withTaskCancellationHandler {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { response in
          let item = Pending(id: id, read: read, origin: origin, startedAt: startedAt,
                             userRetry: userRetry, response: response)
          enqueue(item)
        }
      } onCancel: {
        Task { @MainActor in self.cancel(id) }
      }
      try Task.checkCancellation()
      do { return try await call(choice) }
      catch SourceFailure.ConfirmationRequired { throw VisitResult.repeatedChallenge }
    }
  }

  private func enqueue(_ item: Pending) {
    if active != nil {
      queue.append(item)
      return
    }
    presentOrResolve(item)
  }

  private func presentOrResolve(_ item: Pending) {
    if let origin = item.origin {
      if let verifiedAt = verifiedAtByOrigin[origin], item.read.canReadAgain(),
         item.startedAt < verifiedAt.advanced(by: .seconds(5)),
         item.startedAt <= verifiedAt || !item.userRetry {
        // Share an in-flight confirmation. Suppress automatic loops, but
        // respect a new Retry tap even immediately after returning.
        if item.startedAt <= verifiedAt { item.response.resume(returning: item.read) }
        else { item.response.resume(throwing: VisitResult.repeatedChallenge) }
        advance()
        return
      }
      if let dismissedAt = dismissedAtByOrigin[origin], dismissedAt >= item.startedAt {
        item.response.resume(throwing: VisitResult.dismissed)
        advance()
        return
      }
    }
    active = item
    visit = Visit(id: item.id, read: item.read)
  }

  private func advance() {
    guard active == nil, !queue.isEmpty else { return }
    let next = queue.removeFirst()
    presentOrResolve(next)
  }

  private func cancel(_ id: UUID) {
    if let idx = queue.firstIndex(where: { $0.id == id }) {
      let removed = queue.remove(at: idx)
      removed.response.resume(throwing: VisitResult.dismissed)
      return
    }
    finish(id, replay: false)
  }

  func finish(_ id: UUID, replay: Bool, reviewed: Bool = false) {
    guard let current = active, current.id == id else { return }
    active = nil
    visit = nil
    let now = ContinuousClock.now
    if let origin = current.origin {
      if replay && reviewed && current.read.canReadAgain() {
        verifiedAtByOrigin[origin] = now
        ParkArtwork.shared.verified(source: current.read.sourceKey())
      } else if !replay && !reviewed {
        dismissedAtByOrigin[origin] = now
      }
    }
    if replay && current.read.canReadAgain() {
      current.response.resume(returning: current.read)
    } else {
      current.response.resume(throwing: reviewed ? VisitResult.reviewed : VisitResult.dismissed)
    }
    advance()
  }
}

extension View {
  @MainActor func siteConfirmation(_ prompt: SitePrompt, tr: @escaping (String) -> String)
    -> some View
  {
    modifier(SiteVisitSheet(prompt: prompt, tr: tr))
  }
}

@MainActor private struct SiteVisitSheet: ViewModifier {
  let prompt: SitePrompt
  let tr: (String) -> String
  @Environment(\.privacyObscured) var obscured
  func body(content: Content) -> some View {
    let presentedID = prompt.visit?.id
    content.sheet(
      item: Binding(
        get: { prompt.visit },
        set: { value in
          if value == nil, let presentedID { prompt.finish(presentedID, replay: false) }
        })
    ) { visit in
      SiteVisit(
        visit: visit, tr: tr,
        finish: { replay, reviewed in prompt.finish(visit.id, replay: replay, reviewed: reviewed) }
      )
      .id(visit.id)
      .opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
    }.onChange(of: obscured) { _, hidden in
      if hidden, let visit = prompt.visit { prompt.finish(visit.id, replay: false) }
    }
  }
}

/// 只在本次可见窗口与核心批准的原站之间同步。导航、取消和注销使在途检查失效。
@MainActor @Observable final class VerificationWindow {
  @ObservationIgnored private let read: ManualRead?
  @ObservationIgnored private let playback: PlaybackConfirmation?
  @ObservationIgnored private let imageHost: ImageHostVisit?
  @ObservationIgnored private var inspection: SiteDocumentSession?
  @ObservationIgnored private(set) var launched91: Detail91Player?
  @ObservationIgnored private var session: SiteDocumentSession?
  @ObservationIgnored private weak var view: WKWebView?
  @ObservationIgnored private var initialRequest: URLRequest?
  private(set) var stepTitle = "正在加载验证页"
  private(set) var pendingPosts: VerifiedPostResponse?
  @ObservationIgnored private(set) var returnedPostsOnly = false
  @ObservationIgnored private var progress = SiteVerificationProgress()
  @ObservationIgnored private var initialClearance = Set<String>()
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var successfulResponse = false
  @ObservationIgnored private var movieHTML = false
  @ObservationIgnored private(set) var awaitingListing = false
  @ObservationIgnored private(set) var awaitingDetail = false
  @ObservationIgnored private var finished = false

  init(_ read: ManualRead) { self.read = read; playback = nil; imageHost = nil }
  init(playback: PlaybackConfirmation) { read = nil; self.playback = playback; imageHost = nil }
  init(image: ImageHostVisit) { read = nil; playback = nil; imageHost = image }
  init(inspection: SiteDocumentSession) {
    read = nil; playback = nil; imageHost = nil; self.inspection = inspection
  }
  func adopt(_ ticket: Detail91Player) -> Bool {
    guard !finished, view == nil, canResume, ticket.started, ticket.valid,
          inspection === ticket.session, let page = ticket.view,
          !page.configuration.websiteDataStore.isPersistent else { return false }
    launched91 = ticket
    session = ticket.session
    view = page
    successfulResponse = true
    movieHTML = true
    return true
  }
  var address: String { read?.url() ?? playback?.url ?? imageHost?.url.absoluteString ?? "" }
  var canResume: Bool { read?.canReadAgain() ?? playback?.session.active() ?? imageHost?.active ?? inspection?.active() ?? false }

  func prepare(_ view: WKWebView, url: URL) async throws -> URLRequest {
    guard !finished else { throw CancellationError() }
    self.view = view
    initialRequest = nil
    session = nil
    progress = SiteVerificationProgress()
    initialClearance.removeAll()
    navigating(view)
    guard canResume, !view.configuration.websiteDataStore.isPersistent else { throw CancellationError() }
    if let imageHost {
      guard url == imageHost.url else { throw SiteReadError.malformed }
      try imageHost.prepare(view)
      let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
      initialRequest = request
      return request
    }
    guard let grant = try read?.session(request: Request()) ?? playback?.session ?? inspection else { throw CancellationError() }
    guard grant.allows(address: url.absoluteString) else { throw SiteReadError.malformed }
    try SiteWindowCookies.configureProxy(grant.proxyUrl(), in: view)
    view.customUserAgent = grant.userAgent()
    for row in try grant.forWebview() {
      guard let url = URL(string: row.address) else { throw SiteReadError.malformed }
      for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": row.header], for: url) {
        guard self.view === view else { throw CancellationError() }
        if cookie.name == "cf_clearance" { initialClearance.insert(cookie.value) }
        await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
      }
    }
    guard self.view === view, canResume, grant.active() else { throw CancellationError() }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    for (name, value) in try grant.requestHeaders() {
      request.setValue(value, forHTTPHeaderField: name)
    }
    session = grant
    initialRequest = request
    return request
  }

  // Start at the approved GET, never a challenge callback or a submitted form.
  // Reuse this window's temporary store so a manual refresh keeps its session.
  func reloadStartPage() -> Bool {
    guard !finished, canResume, let view,
          let request = initialRequest, let url = request.url,
          request.httpMethod == "GET", imageHost?.url == url || session?.allows(address: url.absoluteString) == true,
          !view.configuration.websiteDataStore.isPersistent else { return false }
    navigating(view)
    view.stopLoading()
    return view.load(request) != nil
  }

  func navigating(_ view: WKWebView) {
    guard self.view === view else { return }
    generation += 1
    stepTitle = "正在加载验证页"
    successfulResponse = false
    movieHTML = false
    pendingPosts = nil
    awaitingListing = false
    awaitingDetail = false
    progress.navigating()
  }

  func response(_ view: WKWebView, status: Int, challenge: Bool, mimeType: String? = nil) {
    guard self.view === view else { return }
    stepTitle = challenge ? "需要通过人机验证" : "正在确认站点响应"
    successfulResponse = (200..<300).contains(status) && !challenge
    pendingPosts = nil
    // A public post array can also be served as JavaScript. Keep HTML
    // verification pages interactive. The exact URL, DOM and JSON schema
    // are checked again before a single result can leave the window.
    let mime = mimeType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
    movieHTML = inspection != nil && successfulResponse && (mime == "text/html" || mime == "application/xhtml+xml")
    if status == 200, !challenge, let read, mime != "text/html", mime != "application/xhtml+xml" {
      pendingPosts = VerifiedPostResponse(source: read.sourceKey(), address: read.url())
    }
    if imageHost != nil {
      successfulResponse = successfulResponse && mimeType?.lowercased().hasPrefix("image/") == true
      return
    }
    // The response flag comes specifically from the cf-mitigated header.
    // Generic verification screens may complete without setting a cookie.
    progress.navigating(cloudflare: challenge)
  }

  func cancel() {
    finished = true
    if let view { close(view) }
  }

  func close(_ view: WKWebView) {
    guard self.view === view else { return }
    launched91?.close()
    launched91 = nil
    navigating(view)
    self.view = nil
    session = nil
    initialRequest = nil
    initialClearance.removeAll()
  }

  private var mediaTransition = 0
  private var mediaReady = true
  func setMediaSuspended91(_ suspended: Bool, in view: WKWebView) {
    mediaTransition += 1
    let ticket = mediaTransition
    mediaReady = false
    view.setAllMediaPlaybackSuspended(suspended) { [weak self, weak view] in
      guard let self, let view, self.view === view, self.mediaTransition == ticket, !self.finished else { return }
      self.mediaReady = !suspended
    }
  }

  func stage91(work: String, start: Bool) async -> VerifiedSiteSession.Stage91 {
    guard let inspection, let view, session === inspection, movieHTML, canResume, !finished else { return .blocked }
    if start && !mediaReady { return .ready }
    let version = generation
    let ticket = mediaTransition
    return (try? await VerifiedSiteSession.stage91(in: view, session: inspection, work: work, start: start, cinema: true) {
      self.view === view && self.generation == version && self.movieHTML && !self.finished && self.canResume &&
        (!start || (self.mediaReady && self.mediaTransition == ticket))
    }) ?? .blocked
  }

  func transport91(work: String, pause: Bool? = nil) async -> VerifiedSiteSession.Transport91? {
    guard let inspection, let view, session === inspection, movieHTML, mediaReady, canResume, !finished else { return nil }
    let version = generation
    let result = try? await VerifiedSiteSession.transport91(in: view, session: inspection, work: work, pause: pause)
    guard self.view === view, generation == version, mediaReady, !finished, canResume else { return nil }
    return result
  }

  func restore91(work: String) async -> Bool {
    guard let inspection, let view, session === inspection, !finished, canResume else { return false }
    // Interstitials are never styled. Only show them at the user's request.
    guard movieHTML else { return true }
    let version = generation
    let result = try? await VerifiedSiteSession.stage91(in: view, session: inspection, work: work,
                                                       start: false, original: true) {
      self.view === view && self.generation == version && !self.finished && self.canResume
    }
    return result == .ready
  }

  func mirror91(work: String, _ action: VerifiedSiteSession.OpeningAction91) async -> VerifiedSiteSession.OpeningState91 {
    guard let view, let inspection, !finished, movieHTML, canResume else { return .blocked }
    let version = generation
    let state = try? await VerifiedSiteSession.mirror91(in: view, session: inspection, work: work, action: action)
    guard self.view === view, generation == version, !finished, canResume else { return .blocked }
    return state ?? .blocked
  }

  func upcoming91(_ lead: VerifiedSiteSession.Selection91) async -> VerifiedSiteSession.Selection91? {
    guard let view, !finished, movieHTML, canResume else { return nil }
    let version = generation
    let result = try? await lead.upcoming(in: view)
    guard self.view === view, generation == version, !finished, movieHTML, canResume else {
      result?.cancel()
      return nil
    }
    return result
  }

  func matchesStart91(_ movie: VerifiedSiteSession.Selection91) async -> Bool {
    guard let view, !finished, movieHTML, canResume else { return false }
    let version = generation
    let match = try? await movie.matchesStart(in: view)
    return match == true && self.view === view && generation == version && !finished && movieHTML && canResume
  }

  func selectPlaying91(work: String, automatic: Bool, prepared: Bool = false, lead: Bool = false) async -> VerifiedSiteSession.Selection91? {
    guard let inspection, let view, session === inspection, successfulResponse, !finished else { return nil }
    let version = generation
    return try? await VerifiedSiteSession.selectPlaying91(in: view, session: inspection, work: work,
                                                         automatic: automatic, prepared: prepared, lead: lead) {
      self.view === view && self.generation == version && self.successfulResponse && !self.finished && self.canResume
    }
  }

  func position91(_ selection: VerifiedSiteSession.Selection91) async -> Int64? {
    guard let view, !finished, successfulResponse, canResume else { return nil }
    let version = generation
    let position = try? await selection.position(in: view)
    guard self.view === view, generation == version, !finished, successfulResponse, canResume else { return nil }
    return position
  }

  func opening91(_ selection: VerifiedSiteSession.Selection91) async -> VerifiedSiteSession.Selection91? {
    guard let view, !finished, movieHTML, canResume else { return nil }
    let version = generation
    let opening = try? await selection.opening(in: view)
    guard self.view === view, version == generation, !finished, movieHTML, canResume else {
      opening?.cancel()
      return nil
    }
    return opening
  }

  func pauseForNative91() {
    guard let view, !finished, movieHTML, canResume else { return }
    view.pauseAllMediaPlayback(completionHandler: nil)
  }

  func commitIfReady(automatic: Bool) async throws -> Bool {
    guard inspection == nil else { throw CancellationError() }
    if let imageHost {
      // An HTML challenge, redirect or error page cannot complete an image visit.
      try Task.checkCancellation()
      guard !finished, successfulResponse, let view, view.url == imageHost.url, !view.isLoading
      else { throw VerificationState.pending }
      try imageHost.finish(view)
      finished = true
      return true
    }
    guard let view, !view.isLoading, let url = view.url, let session,
          session.allows(address: url.absoluteString), let host = url.host?.lowercased(),
          let origin = URL(string: address), SitePagePolicy.verification(origin).permits(url)
    else { throw VerificationState.pending }
    let version = generation
    func checkCurrent() throws {
      try Task.checkCancellation()
      guard !finished, self.view === view, version == generation, !view.isLoading, view.url == url,
            canResume, session.active() else { throw VerificationState.pending }
    }
    try checkCurrent()
    let state = try await SiteWindowCookies.verificationState(in: view)
    try checkCurrent()
    if state == .pending { stepTitle = "需要通过人机验证" }
    guard state == .ready, successfulResponse else {
      progress.navigating(challenge: state == .pending)
      throw VerificationState.pending
    }
    stepTitle = "正在确认站点响应"
    let userAgent = try await SiteWindowCookies.userAgent(in: view)
    try checkCurrent()
    let finalState = try await SiteWindowCookies.verificationState(in: view)
    try checkCurrent()
    guard finalState == .ready else {
      progress.navigating(challenge: finalState == .pending)
      throw VerificationState.pending
    }
    // Read the jar last. WebKit may finish committing the verification
    // response while the final document is becoming interactive.
    let jar = view.configuration.websiteDataStore.httpCookieStore
    let cookies: [HTTPCookie] = await withCheckedContinuation { done in
      jar.getAllCookies { done.resume(returning: $0) }
    }
    try checkCurrent()
    let clearance = SiteWindowCookies.clearance(cookies, initial: initialClearance, document: url, request: origin)
    let confirmed = progress.observe(finalState, at: url, clearance: clearance)
    guard progress.canConfirm else { throw VerificationState.pending }
    awaitingListing = false
    awaitingDetail = false
    // A direct 200 can arrive without a new clearance. Deliver that exact
    // public response once, without authorizing other reads or changing the
    // session unless the ordinary verification flow independently succeeded.
    if let posts = pendingPosts, let read, url.absoluteString == address,
       posts.work.map({ read.canStageVerifiedDetail(work: $0) }) ?? read.canStageVerifiedListing() {
      guard !automatic || progress.stableDocument else { throw VerificationState.pending }
      let result = try await posts.capture(in: view)
      try checkCurrent()
      guard let result else { throw SourceFailure.Parse }
      if confirmed || !automatic {
        let rows = SiteWindowCookies.headers(cookies, host: host, url: url)
        try session.finishVerification(address: address, cookies: rows, userAgent: userAgent)
      }
      let staged: Bool
      if let work = posts.work {
        staged = read.stageVerifiedDetail(address: address, work: work, html: result)
      } else {
        staged = read.stageVerifiedListing(address: address, html: result)
      }
      guard staged else { throw SourceFailure.Cancelled }
      returnedPostsOnly = automatic && !confirmed
      finished = true
      return true
    }
    if automatic && !confirmed { return false }
    // The visible browser may already have the exact requested catalogue.
    // Keep it open while cards are missing or the user has navigated away.
    // Explicit "Read again" can still use the ordinary single-use retry.
    var listing: String?
    if let read, read.canStageVerifiedListing(),
       let page = VerifiedListing(source: read.sourceKey(), address: read.url()) {
      listing = try await page.capture(in: view)
      try checkCurrent()
      if automatic && listing == nil {
        awaitingListing = true
        return false
      }
    }
    let source = read?.sourceKey() ?? playback?.sourceKey ?? ""
    var detail: VerifiedDetail.Snapshot?
    if let page = VerifiedDetail(source: source, address: address),
       read?.canStageVerifiedDetail(work: page.work) == true || playback?.verifiedWork == page.work {
      detail = try await page.capture(in: view)
      try checkCurrent()
      if automatic && (detail == nil || (playback != nil && detail?.hasChoices != true)) {
        awaitingDetail = true
        return false
      }
    }
    let rows = SiteWindowCookies.headers(cookies, host: host, url: url)
    try session.finishVerification(address: url.absoluteString, cookies: rows, userAgent: userAgent)
    if let read, let listing, !read.stageVerifiedListing(address: url.absoluteString, html: listing) {
      throw SourceFailure.Cancelled
    }
    if let read, let detail, !read.stageVerifiedDetail(address: url.absoluteString, work: detail.work, html: detail.html) {
      throw SourceFailure.Cancelled
    }
    VerifiedSiteSession.remember(session: session, in: view, source: source, address: address, detail: detail,
                                 allowReplay: read != nil && listing == nil && detail == nil)
    finished = true
    return true
  }
}

/// The detail inspector never starts playback or completes verification.
/// The reader can keep this page alive while it prepares the native player.
/// The two opening paths share the same native transport, with no scrubbing
/// or progress writes until the actual movie takes over.
@MainActor private struct OpeningPicture91: UIViewRepresentable {
  final class Picture: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var video: AVPlayerLayer { layer as! AVPlayerLayer }
  }
  let player: AVPlayer
  func makeUIView(context: Context) -> Picture {
    let view = Picture()
    view.backgroundColor = .black
    view.video.videoGravity = .resizeAspect
    view.video.player = player
    return view
  }
  func updateUIView(_ view: Picture, context: Context) { view.video.player = player }
  static func dismantleUIView(_ view: Picture, coordinator: ()) { view.video.player = nil }
}

@MainActor struct Original91Page: View {
  let session: ProgressSession
  let library: SourceLibrary
  let work: String
  let tr: (String) -> String
  var inline = false
  var autoSwitch = false
  var launched91: Detail91Player? = nil
  var onNative: (@MainActor (VerifiedSiteSession.Selection91, VerificationWindow, @MainActor (AVPlayer, Bool) async -> Bool) async -> Bool)? = nil
  @State private var triedLead = false
  @State private var useStagedPlayer = false
  @State private var opening: AVPlayer?
  @State private var openingEvents: AsyncStream<Void>.Continuation?
  @State private var transportRevision = 0
  @State private var openingEnded = false
  @State private var openingStarted = false
  @State private var openingFailed = false
  @State private var openingSuspended = false
  @State private var holding = false
  @State private var transport: VerifiedSiteSession.Transport91?
  @State private var controlBusy = false
  @State private var switching = false
  @State private var needsContent = false
  @State private var manual = false
  @State private var autoTried = false
  private enum Layout { case preparing, video, unavailable, original }
  @State private var layout = Layout.preparing
  @State private var showOriginal = false
  private struct Watch: Equatable {
    let id: ObjectIdentifier
    let manual: Bool
    let original: Bool
    let revision: Int
  }
  private var watch: Watch? {
    guard ready, !failed, (opening != nil || (!obscured && phase == .active)), let window, onNative != nil else { return nil }
    return Watch(id: ObjectIdentifier(window), manual: manual, original: showOriginal, revision: transportRevision)
  }
  private var masked: Bool {
    inline && (!ready || holding || layout == .preparing || layout == .unavailable)
  }
  // Hiding the WebKit surface must not suspend the site's real source
  // changes. Only a verified clip with Eroko transport can show through.
  private var cinema: Bool { inline && autoSwitch && layout != .original && !useStagedPlayer }
  private var coverPage: Bool { masked || (cinema && (transport == nil || opening != nil)) }
  @Environment(\.dismiss) private var dismiss
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var phase
  @State private var window: VerificationWindow?
  @State private var ready = false
  @State private var failed = false
  @State private var attempt = 0

  var body: some View {
    if inline {
      page.environment(\.colorScheme, .dark).parkFoldSafePane()
    } else {
      ErokoSheet(title: "91porn.com", closeTitle: tr("关闭"), close: { dismiss() }, utilityActions: true) {
        Button { attempt += 1 } label: {
          Label(tr("刷新"), systemImage: "arrow.clockwise").labelStyle(.iconOnly)
        }
      } content: { page }
    }
  }

  private var page: some View {
      ZStack {
        if failed {
          ParkEmptyState(icon: "wifi.exclamationmark", title: tr("无法打开原站，请稍后重试"),
                         actionTitle: tr("重试"), action: { attempt += 1 })
        } else if let window, let url = URL(string: "https://91porn.com/view_video.php?viewkey=" + work) {
          IsolatedSitePage(policy: .original91(url), verification: window,
                           inline91Playback: inline && autoSwitch,
                           suspended: masked || obscured || phase != .active, ready: $ready, failed: $failed)
            .id(ObjectIdentifier(window))
            .allowsHitTesting(!masked && !cinema).accessibilityHidden(masked || cinema)
          if coverPage { Color.black }
          if let opening {
            Group {
              OpeningPicture91(player: opening)
            }
            .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification,
                                                            object: opening.currentItem)) { _ in openingEnded = true; openingEvents?.yield(()) }
            .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                            object: opening.currentItem)) { _ in openingFailed = true; openingEvents?.yield(()) }
          } else if inline && ready && layout == .unavailable {
            VStack(spacing: 14) {
              Text(tr("此影片暂无可用播放地址")).multilineTextAlignment(.center)
              Button { showOriginal = true } label: {
                Label(tr("在应用内查看原页"), systemImage: "globe").frame(maxWidth: .infinity)
              }.parkPrimary()
              Button(tr("重试")) { attempt += 1 }
            }.padding().frame(maxWidth: 440)
          } else if inline && ready && layout == .video && !holding && !cinema {
            Button { showOriginal = true } label: { ParkControlIcon(symbol: "globe") }
              .parkRoundButton().accessibilityLabel(Text(tr("在应用内查看原页")))
              .disabled(switching).padding(12)
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
          }
          if let transport, opening != nil || (!masked && layout == .video && !showOriginal) {
            openingControls(transport, window: window)
          }
        }
        if opening == nil && !failed && (!ready || (inline && (layout == .preparing || holding ||
            (cinema && layout == .video && transport == nil)))) {
          ProgressView().allowsHitTesting(false)
        }
      }
      .background(inline ? Color.black : Color.clear)
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if ready, !failed, onNative != nil, !inline || layout == .original {
          VStack(spacing: 8) {
            if !switching {
              Text(tr(needsContent ? "请在正片开始后再试，或继续在网页播放。" : "请在网页中播放。正片开始后，可切换到原生播放。"))
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button { manual = true } label: {
              if switching { ProgressView().frame(maxWidth: .infinity) }
              else { Label(tr("切换到原生播放"), systemImage: "play.rectangle.fill").frame(maxWidth: .infinity) }
            }.parkPrimary().disabled(manual || switching || phase != .active || obscured)
          }.padding(.horizontal).padding(.vertical, 8)
        }
      }
      .privacySensitive().opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
      .onChange(of: ready) { _, loaded in
        if !loaded { layout = .preparing; transport = nil }
      }
      .onChange(of: obscured || phase != .active) { _, suspended in
        openingSuspended = suspended
        if suspended { opening?.pause() }
        openingEvents?.yield(())
      }
      .task(id: watch) {
        guard let watch, let window else { return }
        if watch.manual {
          defer { manual = false }
          _ = await transfer(window, automatic: false)
        } else if inline {
          await presentPlayer(window, original: watch.original)
        }
      }
      .task(id: attempt) {
        needsContent = false
        transport = nil
        layout = .preparing
        showOriginal = false
        autoTried = false
        triedLead = false
        useStagedPlayer = false
        manual = false
        window?.cancel()
        window = nil
        failed = false
        ready = false
        if attempt == 0, inline, autoSwitch, let launched91, launched91.work == work {
          let existing = VerificationWindow(inspection: launched91.session)
          guard existing.adopt(launched91) else { failed = true; return }
          layout = .video
          window = existing
          ready = true
          return
        }
        do {
          let document = try await session.original91Page(library, work: work)
          try Task.checkCancellation()
          window = VerificationWindow(inspection: document)
        } catch { if !Task.isCancelled { failed = true } }
      }
      .onDisappear { opening?.pause(); window?.cancel() }
  }

  private func openingControls(_ state: VerifiedSiteSession.Transport91, window: VerificationWindow) -> some View {
    HStack(spacing: 14) {
      Button {
        guard phase == .active, !obscured else { return }
        if let opening {
          if state.paused { opening.play() } else { opening.pause() }
        } else {
          controlBusy = true
          Task { @MainActor in
            defer { controlBusy = false }
            guard self.window === window, phase == .active, !obscured, !masked, !showOriginal else { return }
            let result = await window.transport91(work: work, pause: !state.paused)
            if self.window === window && !masked {
              transport = result
              if state.paused { transportRevision &+= 1 }
            }
          }
        }
      } label: {
        ParkControlIcon(symbol: state.paused ? "play.fill" : "pause.fill")
      }.parkRoundButton().disabled(controlBusy)
        .accessibilityLabel(Text(tr(state.paused ? "播放" : "暂停")))
      ProgressView(value: state.elapsed, total: state.duration)
        .progressViewStyle(.linear).tint(.white)
      Text(verbatim: String(format: "0:%02d", Int(ceil(state.duration - state.elapsed))))
        .font(.subheadline.monospacedDigit().weight(.semibold))
    }
    .foregroundStyle(.white).padding(18)
    .background(LinearGradient(colors: [.clear,.black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .accessibilityIdentifier("movie-opening-transport")
  }

  private func playOpening(_ player: AVPlayer, mirrored: Bool) async -> Bool {
    guard let item = player.currentItem, let window, item.status == .readyToPlay, !Task.isCancelled,
          phase == .active, !obscured, !openingSuspended, holding || mirrored else { return false }
    if mirrored {
      guard await window.mirror91(work: work, .begin) == .running, !Task.isCancelled, !obscured,
            phase == .active, self.window === window else {
        _ = await window.mirror91(work: work, .end)
        return false
      }
    }
    let completed = await runOpening(player, item: item, window: window, mirrored: mirrored)
    // A successful lead can finish just before the page switches sources.
    // Leave its audio muted through native preparation. restore91 releases
    // the mute if the user explicitly chooses to open this same page.
    if mirrored && !completed { _ = await window.mirror91(work: work, .end) }
    return completed
  }

  private func runOpening(_ player: AVPlayer, item: AVPlayerItem, window: VerificationWindow,
                          mirrored: Bool) async -> Bool {
    openingStarted = true
    opening = player
    let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    openingEvents = sink
    let observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { _ in
      sink.yield(())
    }
    let status = player.observe(\.timeControlStatus, options: [.new]) { _, _ in sink.yield(()) }
    let itemStatus = item.observe(\.status, options: [.new]) { _, _ in sink.yield(()) }
    var timeout: Task<Void, Never>?
    defer {
      timeout?.cancel()
      status.invalidate()
      itemStatus.invalidate()
      player.removeTimeObserver(observer)
      sink.finish()
      player.pause()
      if opening === player { openingEvents = nil; opening = nil; transport = nil }
    }
    MovieAudioMix.apply(to: player)
    player.play()
    sink.yield(())
    var waitingSince: ContinuousClock.Instant?
    var pausedSite = false
    var replaced = false
    var nextPoll = ContinuousClock.now
    for await _ in events {
      guard !Task.isCancelled, self.window === window, window.canResume, ready, !failed,
            !openingFailed, player.currentItem === item, item.status == .readyToPlay else { return false }
      if openingSuspended || obscured || phase != .active {
        player.pause()
        timeout?.cancel()
        waitingSince = nil
      } else if openingEnded {
        if mirrored && pausedSite { _ = await window.mirror91(work: work, .play) }
        return true
      } else {
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
          if let waitingSince, ContinuousClock.now - waitingSince > .seconds(20) { return false }
          if waitingSince == nil {
            waitingSince = .now
            timeout = Task {
              do { try await Task.sleep(for: .seconds(20)) } catch { return }
              sink.yield(())
            }
          }
        } else { timeout?.cancel(); waitingSince = nil }
        let seconds = item.duration.seconds
        guard seconds.isFinite, seconds > 0, seconds <= 30 else { return false }
        let time = player.currentTime().seconds
        transport = .init(elapsed: time.isFinite ? min(max(time, 0), seconds) : 0,
                          duration: seconds, paused: player.timeControlStatus == .paused)
        if mirrored && !replaced {
          // Initial AV buffering is not a user pause. Suspending the site
          // here could leave both players waiting on the first frame.
          let pause = player.timeControlStatus == .paused
          let action: VerifiedSiteSession.OpeningAction91 = pause == pausedSite ? .poll : (pause ? .pause : .play)
          if action == .poll && (pause || ContinuousClock.now < nextPoll) { continue }
          nextPoll = .now.advanced(by: .milliseconds(750))
          switch await window.mirror91(work: work, action) {
          case .changed: replaced = true
          case .paused:
            if !pause { player.pause() }
            pausedSite = true
          case .running: pausedSite = false
          case .blocked, .missing, .closed: return false
          }
        }
      }
    }
    return false
  }

  // Keep the same verified player if a native switch isn't possible. The
  // page remains cropped to the media surface, with no navigation/reload.
  private func continueStaged(_ window: VerificationWindow) async {
    guard cinema, self.window === window, !Task.isCancelled else { return }
    if triedLead { _ = await window.mirror91(work: work, .end) }
    guard self.window === window, !Task.isCancelled, !showOriginal else { return }
    useStagedPlayer = true
  }

  private func presentPlayer(_ window: VerificationWindow, original: Bool) async {
    func current() -> Bool {
      !Task.isCancelled && self.window === window && ready && !failed && !obscured && phase == .active
    }
    if !original, useStagedPlayer, transport == nil { return }
    if original {
      transport = nil
      let restored = await window.restore91(work: work)
      guard current() else { return }
      guard restored else { failed = true; return }
      layout = .original
    }
    var missingSince: ContinuousClock.Instant?
    let started = ContinuousClock.now
    var samples = 0
    var initialPolls = 0
    var lastLeadTime: Double?
    var checkedBeforeLoad = false
    while current() {
      if !original {
        // The media stays suspended behind black until the same document's
        // player fills the viewport. Never start while loading or obscured.
        let result = await window.stage91(work: work, start: layout == .video && autoSwitch)
        guard current() else { return }
        switch result {
        case .blocked:
          layout = .unavailable
          return
        case .waiting:
          transport = nil
          lastLeadTime = nil
          let now = ContinuousClock.now
          if let missingSince {
            if now - missingSince >= .seconds(10) { layout = .unavailable; return }
          } else { missingSince = now }
          let earlyTap = window.launched91 != nil && now - started < .seconds(1)
          try? await Task.sleep(for: .milliseconds(earlyTap ? 60 : 250))
          continue
        case .nativeCandidate:
          // A second, visible load can resolve the full movie before
          // playback starts. Try the native path at zero while still masked.
          checkedBeforeLoad = true
          if autoSwitch, !autoTried, await transfer(window, automatic: true, prepared: true) { return }
          continue
        case .ready, .playing:
          missingSince = nil
          if layout != .video {
            // A preload=none player can expose the feature through the site's
            // public API before its video element has selected a currentSrc.
            // Check while still masked. AVFoundation must verify its duration.
            if autoSwitch, !autoTried, !checkedBeforeLoad, result == .ready {
              checkedBeforeLoad = true
              if await transfer(window, automatic: true, prepared: true) { return }
              guard current() else { return }
            }
            layout = .video
            await Task.yield()
            continue
          }
          if autoSwitch && !controlBusy {
            let status = await window.transport91(work: work)
            guard current() else { return }
            if !controlBusy { transport = status }
          }
          if let transport {
            initialPolls = 0
            // A paused clip resumes sampling only on an explicit Play action.
            if transport.paused && !controlBusy { return }
            let moving = lastLeadTime.map { transport.elapsed > $0 } == true
            lastLeadTime = transport.paused ? nil : transport.elapsed
            if moving && !triedLead && !controlBusy && !transport.paused && !useStagedPlayer {
              triedLead = true
              if await transfer(window, automatic: false, lead: true) { return }
              continue
            }
            try? await Task.sleep(for: .milliseconds(triedLead ? 500 : 200))
            continue
          }
          lastLeadTime = nil
          if result == .ready {
            initialPolls += 1
            if initialPolls >= 7 { await continueStaged(window) }
            // Allow late control binding and the final 8.5-second source
            // check. A settled fallback then belongs to the site's controls.
            if useStagedPlayer && ContinuousClock.now - started >= .seconds(10) { return }
            if !autoSwitch { return }
            try? await Task.sleep(for: .milliseconds(initialPolls <= 8 ? 200 : 700))
            continue
          }
        }
      }
      guard autoSwitch, !autoTried, samples < 60 else {
        await continueStaged(window)
        return
      }
      samples += 1
      if await transfer(window, automatic: true) { return }
      if samples >= 7 {
        await continueStaged(window)
        if useStagedPlayer && ContinuousClock.now - started >= .seconds(10) { return }
      }
      // At a source change Video.js briefly reports time zero or unknown
      // duration. Recheck promptly while the first frames arrive.
      try? await Task.sleep(for: .milliseconds(samples < 8 ? 150 : 1000))
    }
  }

  private func transfer(_ window: VerificationWindow, automatic: Bool, prepared: Bool = false, lead: Bool = false) async -> Bool {
    guard let onNative, !switching, !obscured, phase == .active, !Task.isCancelled else { return false }
    guard let selection = await window.selectPlaying91(work: work, automatic: automatic, prepared: prepared, lead: lead) else {
      if !automatic && !lead && !Task.isCancelled { needsContent = true }
      return false
    }
    defer { selection.cancel() }
    guard self.window === window, !Task.isCancelled, !obscured, phase == .active else { return false }
    if !prepared && !lead { autoTried = true }
    switching = true
    holding = selection.fromBeginning
    if holding { transport = nil }
    openingStarted = false
    openingFailed = false
    openingEnded = false
    defer { switching = false }
    if await onNative(selection, window, playOpening) { return true }
    holding = false
    if lead {
      // No early declaration, or the verified stream changed. Follow the
      // original handoff on this same document without restarting the ad.
      if openingStarted { transport = nil }
      return false
    }
    if openingStarted {
      // Once playback has begun, never replay the clip in WebKit on failure.
      if self.window === window && !Task.isCancelled { layout = .unavailable }
      return true
    }
    if prepared { return false }
    if self.window === window, !Task.isCancelled {
      needsContent = true
      await continueStaged(window)
    }
    return true
  }
}

@MainActor struct SiteVisit: View {
  let tr: (String) -> String
  let finish: (Bool, Bool) -> Void
  @State private var window: VerificationWindow
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var phase
  @State private var committing = false
  @State private var message: String?
  @State private var ready = false
  @State private var failed = false
  @State private var attempt = 0
  @State private var slow = false
  @State private var canConfirm = false
  @State private var reloadID = 0

  init(visit: SitePrompt.Visit, tr: @escaping (String) -> String, finish: @escaping (Bool, Bool) -> Void) {
    self.tr = tr
    self.finish = finish
    _window = State(initialValue: VerificationWindow(visit.read))
  }
  init(playback: PlaybackConfirmation, tr: @escaping (String) -> String, finish: @escaping (Bool) -> Void) {
    self.tr = tr
    self.finish = { resume, _ in finish(resume) }
    _window = State(initialValue: VerificationWindow(playback: playback))
  }

  init(image: ImageHostVisit, tr: @escaping (String) -> String, finish: @escaping (Bool) -> Void) {
    self.tr = tr
    self.finish = { resume, _ in finish(resume) }
    _window = State(initialValue: VerificationWindow(image: image))
  }

  private var foreground: Bool { !obscured && phase == .active }
  private var visible: Bool { foreground && ready && !failed }

  private func reload() {
    guard foreground, !committing else { return }
    ready = false
    slow = false
    message = nil
    canConfirm = false
    reloadID += 1
    if failed || !window.reloadStartPage() { attempt += 1 }
    failed = false
  }

  @Environment(\.dynamicTypeSize) private var typeSize

  private var useSubtitle: Bool {
    if #available(iOS 26, *) { return !typeSize.isAccessibilitySize }
    return false
  }

  private var needsAction: Bool { failed || committing || (canConfirm && visible) }

  private var status: String {
    if let message { return tr(message) }
    if slow { return tr("验证较慢，可尝试刷新") }
    return tr(ready || !useSubtitle ? "验证通过后自动返回" : window.stepTitle)
  }

  private var statusBar: some View {
    VStack(spacing: 8) {
      if needsAction {
        // Keep the action reachable even if a long explanation needs to scroll.
        if failed {
          Button(action: reload) { Label(tr("重试"), systemImage: "arrow.clockwise") }
            .parkSecondary().controlSize(.large).accessibilityLabel(tr("重新加载验证页"))
        } else if committing {
          ProgressView(tr("重新读取原内容"))
        } else {
          Button { committing = true } label: {
            Label(tr(typeSize.isAccessibilitySize ? "重新读取" : "重新读取原内容"), systemImage: "arrow.turn.up.left")
          }
          .parkSecondary().controlSize(.large)
          .accessibilityLabel(tr("重新读取原内容"))
          .accessibilityIdentifier("verification-resume")
        }
        if !committing, let explanation = message ?? (failed ? "站点加载失败，请重试" : nil) {
          Text(tr(explanation)).font(.footnote).foregroundStyle(.secondary)
        }
      } else {
        // Measure both hints so a timeout never moves the web page under a tap.
        ZStack {
          Text(tr("验证通过后自动返回")).hidden()
          Text(tr("验证较慢，可尝试刷新")).hidden()
          Text(status)
        }.font(.footnote).foregroundStyle(.secondary)
      }
    }
    .multilineTextAlignment(.center)
    .padding(.horizontal, 16).padding(.vertical, 10)
    .frame(maxWidth: .infinity, minHeight: 44)
  }

  var body: some View {
    ErokoSheet(title: URL(string: window.address)?.host ?? tr("打开原站"),
               closeTitle: tr("取消"), close: { window.cancel(); finish(false, false) }, utilityActions: true) {
      if window.canResume {
        Button(action: reload) { Label(tr("重新加载验证页"), systemImage: "arrow.clockwise") }
          .labelStyle(.iconOnly).disabled(!foreground || committing)
          .accessibilityIdentifier("verification-reload")
          .accessibilityHint(slow && !needsAction ? tr("验证用时较长。若页面没有变化，请点右上角刷新或检查网络。") : "")
      }
    } content: {
      if let url = URL(string: window.address), window.canResume {
        VStack(spacing: 0) {
          IsolatedSitePage(policy: .verification(url), verification: window, ready: $ready, failed: $failed)
            .id(attempt)
            .accessibilityHidden(window.pendingPosts != nil)
            .accessibilityHint(needsAction ? "" : tr("请在网页中完成验证，通过后将自动返回。"))
            .overlay(alignment: .top) {
              if window.pendingPosts != nil {
                ZStack {
                  Rectangle().fill(.background)
                  if failed || canConfirm {
                    Image(systemName: failed ? "exclamationmark.triangle" : "photo.on.rectangle")
                      .font(.largeTitle).foregroundStyle(.secondary)
                  } else {
                    ProgressView(tr("正在确认站点响应"))
                  }
                }
              } else if !ready && !failed && !slow {
                ProgressView().progressViewStyle(.linear).allowsHitTesting(false)
              }
            }
          if needsAction || !useSubtitle {
            Divider()
            ViewThatFits(in: .vertical) {
              statusBar.fixedSize(horizontal: false, vertical: true)
              ScrollView { statusBar }
            }
          }
        }
        .verificationSubtitle(useSubtitle && !needsAction ? status : "")
      } else {
        ContentUnavailableView(tr("请核对原站操作结果"), systemImage: "lock.shield")
      }
    }
    .interactiveDismissDisabled(committing).disabled(committing)
    .onDisappear { window.cancel() }
    .onChange(of: ready) { _, loaded in
      if !loaded { message = nil; committing = false; canConfirm = false }
    }
    // Keep a separate timer across redirects and documents that never finish
    // loading. Waiting for didFinish to start it would miss the stuck case.
    .task(id: foreground ? reloadID : nil) {
      guard foreground else { return }
      do { try await Task.sleep(for: .seconds(15)) } catch { return }
      slow = true
    }
    .task(id: [visible, committing]) {
      guard visible else { committing = false; return }
      let manual = committing
      var step = 0
      while !Task.isCancelled {
        do {
          if !manual {
            try await Task.sleep(for: .milliseconds(step < 10 ? 450 : step < 50 ? 1200 : 3000))
            step += 1
          }
          guard visible, !Task.isCancelled, manual == committing else { return }
          if try await window.commitIfReady(automatic: !manual) {
            finish(true, !window.returnedPostsOnly)
            return
          }
          // A normal document may still be populating the requested work.
          if window.awaitingDetail {
            message = "影片信息尚未就绪。你可以继续浏览网页，或重新读取原内容。"
          } else {
            message = window.awaitingListing ? "列表尚未就绪。你可以继续浏览网页，或重新读取原列表。" : nil
          }
          canConfirm = true
        } catch is CancellationError { return }
        catch VerificationState.pending {
          guard !Task.isCancelled else { return }
          canConfirm = false
          if manual { message = "站点验证暂未完成" }
        } catch is WKError {
          // Navigation can destroy a JavaScript context between two reads.
          guard !Task.isCancelled else { return }
          canConfirm = false
          slow = true
        } catch {
          if !Task.isCancelled { message = siteMessage(error); committing = false; failed = true }
          return
        }
        if manual { committing = false; return }
      }
    }
  }
}

private extension View {
  @ViewBuilder func verificationSubtitle(_ text: String) -> some View {
    if #available(iOS 26, *) {
      navigationSubtitle(Text(verbatim: text))
    } else {
      self
    }
  }
}
