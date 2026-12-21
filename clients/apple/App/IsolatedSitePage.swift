import ParkCore
import SwiftUI
import WebKit

#if os(iOS)
  typealias PlatformWebView = UIViewRepresentable
#else
  typealias PlatformWebView = NSViewRepresentable
#endif

@MainActor final class OriginalNavigation: ObservableObject {
  weak var page: WKWebView?
  @Published private(set) var host: String?
  @Published private(set) var back = false
  @Published private(set) var forward = false
  @Published var loginDocumentReady = false

  func update(_ view: WKWebView) {
    page = view
    host = view.url?.host
    back = view.canGoBack
    forward = view.canGoForward
  }

  func reset() {
    page = nil
    loginDocumentReady = false
    host = nil
    back = false
    forward = false
  }
}

@MainActor struct IsolatedSitePage: PlatformWebView {
  let policy: SitePagePolicy
  var originalSite: String? = nil
  var verification: VerificationWindow? = nil
  var controls: GamePageControls? = nil
  var navigation: OriginalNavigation? = nil
  var suspended = false
  @Binding var ready: Bool
  @Binding var failed: Bool
  func makeCoordinator() -> Delegate {
    let delegate = Delegate(policy: policy, originalSite: originalSite, controls: controls, verification: verification) { loaded, error in
      ready = loaded
      failed = error
    }
    delegate.originalNavigation = navigation
    return delegate
  }
  #if os(iOS)
    func makeUIView(context: Context) -> WKWebView { context.coordinator.open() }
    func updateUIView(_ view: WKWebView, context: Context) {
      context.coordinator.setSuspended(suspended, view)
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Delegate) {
      coordinator.close(view)
    }
  #else
    func makeNSView(context: Context) -> WKWebView { context.coordinator.open() }
    func updateNSView(_ view: WKWebView, context: Context) {
      context.coordinator.setSuspended(suspended, view)
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Delegate) {
      coordinator.close(view)
    }
  #endif

  @MainActor final class Delegate: NSObject, WKNavigationDelegate {
    weak var originalNavigation: OriginalNavigation?
    let policy: SitePagePolicy
    let originalSite: String?
    let controls: GamePageControls?
    let verification: VerificationWindow?
    let state: (Bool, Bool) -> Void
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    private var active = true
    private var suspended = false
    private var mainNavigation: WKNavigation?
    func setSuspended(_ value: Bool, _ view: WKWebView) {
      guard active, value != suspended else { return }
      suspended = value
      if value { controls?.releaseKeys() }
      view.setAllMediaPlaybackSuspended(value, completionHandler: nil)
    }
    init(policy: SitePagePolicy, originalSite: String?, controls: GamePageControls?, verification: VerificationWindow?, state: @escaping (Bool, Bool) -> Void)
    {
      self.verification = verification
      self.originalSite = originalSite
      self.policy = policy
      self.controls = controls
      self.state = state
    }
    func open() -> WKWebView {
      let config = WKWebViewConfiguration()
      if case .game(let game) = policy, #available(iOS 17, macOS 14, *),
        let id = game.websiteDataIdentifier
      {
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
      } else if case .confirmation = policy, let originalSite {
        // 关联到站点的原站窗口共用同一分区。临时验证和无痕窗口不传入站点标识。
        config.websiteDataStore = SiteBrowserCookies.store(for: originalSite)
      } else {
        config.websiteDataStore = .nonPersistent()
      }
      #if os(iOS)
        config.allowsInlineMediaPlayback = true
      #endif
      config.preferences.javaScriptCanOpenWindowsAutomatically = false
      config.mediaTypesRequiringUserActionForPlayback = .all
      let view = WKWebView(frame: .zero, configuration: config)
      view.navigationDelegate = self
      Task { await prepare(view) }
      return view
    }
    private func prepare(_ view: WKWebView) async {
      guard active else { return }
      guard let url = policy.url, policy.permits(url) else {
        state(false, true)
        return
      }
      if case .game(let game) = policy {
        guard #available(iOS 17, macOS 14, *), let id = game.websiteDataIdentifier,
          view.configuration.websiteDataStore.identifier == id
        else {
          state(false, true)
          return
        }
      }
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: directory) else {
          throw SiteReadError.malformed
        }
        let json = try policy.resourceRules()
        let compiled: WKContentRuleList = try await withCheckedThrowingContinuation { result in
          store.compileContentRuleList(forIdentifier: "resources", encodedContentRuleList: json) {
            list, error in
            if let list {
              result.resume(returning: list)
            } else {
              result.resume(throwing: error ?? SiteReadError.malformed)
            }
          }
        }
        guard active else { return }
        view.configuration.userContentController.add(compiled)
        let request: URLRequest
        if case .login(let window) = policy {
          request = try await window.prepare(view)
        } else {
          request = try await verification?.prepare(view, url: url) ?? URLRequest(url: url)
        }
        guard active else { return }
        view.load(request)
      } catch { if active { state(false, true) } }
    }
    func close(_ view: WKWebView) {
      active = false
      verification?.close(view)
      controls?.detach(view)
      view.navigationDelegate = nil
      view.stopLoading()
      view.pauseAllMediaPlayback(completionHandler: nil)
      view.configuration.userContentController.removeAllContentRuleLists()
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    func webView(
      _ view: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      guard active else { decisionHandler(.cancel); return }
      if case .login = policy, action.targetFrame == nil, action.sourceFrame.isMainFrame,
         !action.shouldPerformDownload, policy.permits(action.request.url) {
        decisionHandler(.cancel)
        view.load(action.request)
        return
      }
      guard let frame = action.targetFrame, !action.shouldPerformDownload else {
        decisionHandler(.cancel)
        return
      }
      let allowed = policy.permits(action.request.url, subframe: !frame.isMainFrame)
      if frame.isMainFrame, !allowed, (verification != nil || originalNavigation != nil) { state(false, true) }
      decisionHandler(allowed ? .allow : .cancel)
    }
    func webView(
      _ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
      guard active else { decisionHandler(.cancel); return }
      if !response.isForMainFrame, response.response.url?.absoluteString == "about:blank",
        policy.permits(response.response.url, subframe: true)
      {
        decisionHandler(.allow)
        return
      }
      let http = response.response as? HTTPURLResponse
      let status = http?.statusCode ?? 0
      let challenge = http?.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge"
      let interactive: Bool
      if case .login = policy { interactive = true } else { interactive = verification != nil }
      // Some providers serve the verification form as HTML without cf-mitigated.
      // An error page can be displayed but can never by itself complete a read.
      let interstitial = interactive && (challenge ||
        ([403, 429, 503].contains(status) && http?.mimeType?.lowercased() == "text/html"))
      let permit = policy.permits(response.response.url, subframe: !response.isForMainFrame)
        && ((200..<400).contains(status) || interstitial) && response.canShowMIMEType
      if response.isForMainFrame && permit {
        verification?.response(view, status: status, challenge: challenge)
        if case .login = policy {
          originalNavigation?.loginDocumentReady = (200..<300).contains(status) && !challenge
        }
      }
      if !permit && response.isForMainFrame { state(false, true) }
      decisionHandler(permit ? .allow : .cancel)
    }
    func webView(_ view: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
      guard active else { return }
      mainNavigation = navigation
      verification?.navigating(view)
      controls?.detach(view)
      if case .login = policy {
        originalNavigation?.loginDocumentReady = false
        originalNavigation?.update(view)
      }
      state(false, false)
    }
    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
      if active, case .login = policy { originalNavigation?.update(view) }
    }
    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
      guard active, navigation === mainNavigation else { return }
      if policy.permits(view.url) {
        controls?.attach(view)
        originalNavigation?.update(view)
      }
      state(policy.permits(view.url), !policy.permits(view.url))
    }
    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      guard active, navigation === mainNavigation, (error as? URLError)?.code != .cancelled else { return }
      state(false, true)
    }
    func webView(
      _ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error
    ) {
      guard active, navigation === mainNavigation, (error as? URLError)?.code != .cancelled else { return }
      state(false, true)
    }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
      guard active else { return }
      verification?.navigating(view)
      controls?.detach(view)
      state(false, true)
    }
  }
}
