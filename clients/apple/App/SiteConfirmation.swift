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
  case SourceFailure.ConfirmationRequired, SiteReadError.confirmation: return "站点需要在浏览器中确认后访问"
  case SourceFailure.Cancelled, is CancellationError: return "请求已取消"
  case SourceFailure.Storage: return "无法读取文件，请重试"
  case SourceFailure.Parse, SiteReadError.malformed, is DecodingError: return "站点返回了无效结果"
  default: return "站点加载失败，请重试"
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
@MainActor final class VerificationWindow: ObservableObject {
  private let read: ManualRead?
  private let playback: PlaybackConfirmation?
  private let imageHost: ImageHostVisit?
  private var session: SiteDocumentSession?
  private weak var view: WKWebView?
  private var initialRequest: URLRequest?
  @Published private(set) var stepTitle = "正在加载验证页"
  @Published private(set) var pendingPosts: VerifiedPostResponse?
  private(set) var returnedPostsOnly = false
  private var progress = SiteVerificationProgress()
  private var initialClearance = Set<String>()
  private var generation = 0
  private var successfulResponse = false
  private(set) var awaitingListing = false
  private(set) var awaitingDetail = false
  private var finished = false

  init(_ read: ManualRead) { self.read = read; playback = nil; imageHost = nil }
  init(playback: PlaybackConfirmation) { read = nil; self.playback = playback; imageHost = nil }
  init(image: ImageHostVisit) { read = nil; playback = nil; imageHost = image }
  var address: String { read?.url() ?? playback?.url ?? imageHost?.url.absoluteString ?? "" }
  var canResume: Bool { read?.canReadAgain() ?? playback?.session.active() ?? imageHost?.active ?? false }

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
    guard let grant = try read?.session(request: Request()) ?? playback?.session else { throw CancellationError() }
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
    navigating(view)
    self.view = nil
    session = nil
    initialRequest = nil
    initialClearance.removeAll()
  }

  func commitIfReady(automatic: Bool) async throws -> Bool {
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

@MainActor struct SiteVisit: View {
  let tr: (String) -> String
  let finish: (Bool, Bool) -> Void
  @StateObject private var window: VerificationWindow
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
    _window = StateObject(wrappedValue: VerificationWindow(visit.read))
  }
  init(playback: PlaybackConfirmation, tr: @escaping (String) -> String, finish: @escaping (Bool) -> Void) {
    self.tr = tr
    self.finish = { resume, _ in finish(resume) }
    _window = StateObject(wrappedValue: VerificationWindow(playback: playback))
  }

  init(image: ImageHostVisit, tr: @escaping (String) -> String, finish: @escaping (Bool) -> Void) {
    self.tr = tr
    self.finish = { resume, _ in finish(resume) }
    _window = StateObject(wrappedValue: VerificationWindow(image: image))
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

  var body: some View {
    ErokoSheet(title: URL(string: window.address)?.host ?? tr("打开原站"),
               closeTitle: tr("取消"), close: { window.cancel(); finish(false, false) }) {
      if window.canResume {
        Button(action: reload) { Label(tr("重新加载验证页"), systemImage: "arrow.clockwise") }
          .labelStyle(.iconOnly).disabled(!foreground || committing)
          .accessibilityIdentifier("verification-reload")
      }
    } content: {
      if let url = URL(string: window.address), window.canResume {
        VStack(spacing: 0) {
          IsolatedSitePage(policy: .verification(url), verification: window, ready: $ready, failed: $failed)
            .id(attempt)
            .accessibilityHidden(window.pendingPosts != nil)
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
          if failed {
            Text(tr(message ?? "站点加载失败，请重试")).font(.callout).padding(.top, 8)
            Button(action: reload) { Label(tr("重新加载验证页"), systemImage: "arrow.clockwise") }
              .parkSecondary().padding()
          } else if committing {
            ProgressView(tr("重新读取原内容")).padding()
          } else if canConfirm && visible {
            if let message {
              Text(tr(message))
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.top, 10)
            }
            Button { committing = true } label: {
              Label(tr("重新读取原内容"), systemImage: "arrow.turn.up.left")
            }.parkSecondary().padding(.vertical, 10).accessibilityIdentifier("verification-resume")
          } else {
            if !slow && message == nil {
              Text(tr(window.stepTitle)).font(.subheadline.weight(.semibold)).padding(.top, 10)
            }
            Text(tr(message ?? (slow ? "验证用时较长。若页面没有变化，请点右上角刷新或检查网络。" : "请在网页中完成验证，通过后将自动返回。")))
              .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
              .padding(.horizontal, 16).padding(.vertical, 10)
          }
        }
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
