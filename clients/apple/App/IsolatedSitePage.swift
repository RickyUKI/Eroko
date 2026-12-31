import ParkCore
import SwiftUI
import WebKit

#if os(iOS)
  typealias PlatformWebView = UIViewRepresentable

  /// Keep the real Play control interactive. The rest of the document is
  /// never a touch target on this screen. Only the isolated world can signal
  /// the transfer, and only after a tap in this view while it is on screen.
  @MainActor struct Detail91Button: UIViewRepresentable {
    let ticket: Detail91Player
    let onPlay: () -> Void
    let onFailure: () -> Void

    // WebKit retains registered handlers even while moving the page into the player.
    private final class Handler: NSObject, WKScriptMessageHandler {
      weak var owner: Coordinator?
      init(_ owner: Coordinator) { self.owner = owner }
      func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message)
      }
    }

    @MainActor final class Coordinator {
      weak var ticket: Detail91Player?
      private var transfer: Task<Void, Never>?
      private weak var cover: UIView?
      weak var web: WKWebView?
      weak var host: UIView?
      var onPlay: (() -> Void)?
      var onFailure: (() -> Void)?

      func detach() {
        transfer?.cancel()
        transfer = nil
        cover?.removeFromSuperview()
        web?.configuration.userContentController.removeScriptMessageHandler(
          forName: "erokoPlay91", contentWorld: .defaultClient)
        web = nil
        ticket = nil
        onPlay = nil
        onFailure = nil
      }

      func receive(_ message: WKScriptMessage) {
        guard transfer == nil, message.frameInfo.isMainFrame, message.body as? Int == 1,
              let ticket, let web, message.webView === web, web === ticket.view,
              let host, host.window != nil, host.isUserInteractionEnabled, web.superview === host else { return }
        transfer = Task { @MainActor [weak self] in
          guard let self, !Task.isCancelled else { return }
          // The site restores the full player on activation. Keep it out
          // of the button until the reader has taken ownership of the view.
          let cover = UIView(frame: host.bounds)
          cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
          cover.backgroundColor = UIColor(red: 83/255, green: 72/255, blue: 203/255, alpha: 1)
          let spinner = UIActivityIndicatorView(style: .medium)
          spinner.color = .white
          spinner.center = CGPoint(x: cover.bounds.midX, y: cover.bounds.midY)
          spinner.startAnimating()
          cover.addSubview(spinner)
          cover.isUserInteractionEnabled = false
          host.addSubview(cover)
          self.cover = cover
          let accepted = await ticket.acceptTap()
          let canPlay = accepted && !Task.isCancelled && self.web === web && web.superview === host &&
            host.window != nil && host.isUserInteractionEnabled
          let callback = canPlay ? onPlay : onFailure
          transfer = nil
          detach()
          if !canPlay { ticket.close() }
          callback?()
        }
      }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView {
      let host = UIView()
      host.clipsToBounds = true
      if let web = ticket.view, !ticket.started {
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.bounces = false
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.frame = host.bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(web)
        context.coordinator.ticket = ticket
        context.coordinator.web = web
        context.coordinator.host = host
        web.configuration.userContentController.add(Handler(context.coordinator), contentWorld: .defaultClient, name: "erokoPlay91")
      }
      return host
    }
    func updateUIView(_ host: UIView, context: Context) {
      host.isUserInteractionEnabled = context.environment.isEnabled && !ticket.started
      if context.coordinator.ticket === ticket {
        context.coordinator.onPlay = onPlay
        context.coordinator.onFailure = onFailure
      }
    }
    static func dismantleUIView(_ host: UIView, coordinator: Coordinator) {
      coordinator.detach()
    }
  }
#else
  typealias PlatformWebView = NSViewRepresentable
#endif

@MainActor @Observable final class OriginalNavigation {
  @ObservationIgnored weak var page: WKWebView?
  private(set) var host: String?
  private(set) var back = false
  private(set) var forward = false
  var loginDocumentReady = false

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
  var inline91Playback = false
  var suspended = false
  @Binding var ready: Bool
  @Binding var failed: Bool
  func makeCoordinator() -> Delegate {
    let delegate = Delegate(policy: policy, originalSite: originalSite, controls: controls, verification: verification) { loaded, error in
      ready = loaded
      failed = error
    }
    delegate.originalNavigation = navigation
    if case .original91 = policy, verification != nil { delegate.inline91Playback = inline91Playback }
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
    var inline91Playback = false
    let policy: SitePagePolicy
    let originalSite: String?
    let controls: GamePageControls?
    let verification: VerificationWindow?
    let state: (Bool, Bool) -> Void
    private var active = true
    private var suspended = false
    private var mainNavigation: WKNavigation?
    #if os(iOS)
      private var videoDocument: URL?
    #endif
    func setSuspended(_ value: Bool, _ view: WKWebView) {
      guard active, value != suspended else { return }
      suspended = value
      if value { controls?.releaseKeys() }
      if inline91Playback, let verification {
        verification.setMediaSuspended91(value, in: view)
      } else {
        view.setAllMediaPlaybackSuspended(value, completionHandler: nil)
      }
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
      #if os(iOS)
      if let ticket = verification?.launched91 {
        guard inline91Playback, case .original91(let url) = policy, ticket.valid,
              let view = ticket.view, view.url == url else {
          Task { @MainActor in if active { state(false, true) } }
          let empty = WKWebViewConfiguration()
          empty.websiteDataStore = .nonPersistent()
          return WKWebView(frame: .zero, configuration: empty)
        }
        view.removeFromSuperview()
        view.autoresizingMask = []
        view.scrollView.isScrollEnabled = true
        view.backgroundColor = .black
        view.navigationDelegate = self
        return view
      }
      #endif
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
      // Only the reader's explicit Play request may start the inline movie.
      // Verification, login and the original-page inspector retain tap-to-play.
      config.mediaTypesRequiringUserActionForPlayback = inline91Playback ? [] : .all
      if inline91Playback, case .original91(let url) = policy {
        VerifiedSiteSession.installPlayback91(in: config, address: url.absoluteString)
      }
      let view = WKWebView(frame: .zero, configuration: config)
      if inline91Playback {
        setSuspended(true, view)
        #if os(iOS)
          view.isOpaque = false
          view.backgroundColor = .black
          view.scrollView.bounces = false
        #endif
      }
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
        let compiled = try await policy.compiledResourceRules()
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
      if inline91Playback, frame.isMainFrame, !allowed, action.navigationType == .linkActivated,
         !view.isLoading, policy.permits(view.url) {
        decisionHandler(.cancel)
        return
      }
      if frame.isMainFrame, !allowed, (verification != nil || originalNavigation != nil) { state(false, true) }
      decisionHandler(allowed ? .allow : .cancel)
    }
    func webView(
      _ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
      guard active else { decisionHandler(.cancel); return }
      if !response.isForMainFrame, SitePagePolicy.isInlineFrame(response.response.url),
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
        verification?.response(view, status: status, challenge: challenge, mimeType: response.response.mimeType)
        #if os(iOS)
          if case .video = policy, verification == nil, !challenge,
             response.response.mimeType?.lowercased() == "text/html" {
            videoDocument = response.response.url
          }
        #endif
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
      #if os(iOS)
        videoDocument = nil
      #endif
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
        #if os(iOS)
          if case .video = policy, let videoDocument, view.url == videoDocument {
            WebVideoGestures.attach(to: view)
          }
        #endif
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

#if os(iOS)
/// Handle direct touches on an inline HTML video. No page-world scripts,
/// subframes, message handlers, media addresses or site controls are involved.
@MainActor private enum WebVideoGestures {
  static func attach(to view: WKWebView) {
    view.evaluateJavaScript(script, in: nil, in: .world(name: "app.eroko.videoGestures"), completionHandler: nil)
  }

  private static let script = #"""
    (() => {
      const restricted = () => document.hidden ||
        /\/(?:cdn-cgi|login|signin|verify|challenge|captcha|auth)(?:\/|$)/i.test(location.pathname) ||
        document.querySelector('input[type=password],#challenge-form,#challenge-stage,.cf-turnstile,iframe[src*="challenges.cloudflare.com"]');
      if (window !== window.top || restricted() || globalThis.videoGesturesActive) return;
      globalThis.videoGesturesActive = true;
      let last, touch;
      const reset = () => {
        const t = touch;
        touch = last = null;
        if (!t) return;
        t.events.abort();
        clearTimeout(t.timer);
        if (t.holding) {
          if (t.video.playbackRate === 2) t.video.playbackRate = t.rate;
          if (t.paused) t.video.pause();
        }
      };
      const seek = (video, seconds) => {
        const now = video.currentTime;
        for (let i = 0; i < video.seekable.length; i++) {
          const lo = video.seekable.start(i), hi = video.seekable.end(i);
          if (lo <= now && now <= hi) {
            video.currentTime = Math.max(lo, Math.min(now + seconds, hi));
            break;
          }
        }
      };
      document.addEventListener('touchstart', e => {
        if (!e.isTrusted) return;
        if (touch) reset();
        const video = e.target;
        if (!(video instanceof HTMLVideoElement) || e.touches.length !== 1 ||
            e.defaultPrevented || !video.readyState || restricted()) { last = null; return; }
        const box = video.getBoundingClientRect();
        const {clientX: x, clientY: y} = e.touches[0];
        // Leave progress, volume, fullscreen controls and small thumbnails alone.
        if (box.width < 150 || box.height < 90 || y < box.top + 32 || y > box.bottom - 44) {
          last = null; return;
        }
        const time = performance.now(), third = Math.floor(3 * (x - box.left) / box.width);
        const near = p => Math.hypot(p.clientX - x, p.clientY - y) <= 14;
        const t = touch = { video, x, y, third, time, paused: video.paused,
                            events: new AbortController() };
        const options = {signal: t.events.signal};
        t.timer = setTimeout(() => {
          if (touch !== t || !video.isConnected || video.ended || restricted() ||
              !Number.isFinite(video.duration)) return;
          t.holding = true;
          t.rate = video.playbackRate;
          video.playbackRate = 2;
          if (video.paused) video.play().catch(() => { if (touch === t) reset(); });
        }, 400);
        video.addEventListener('touchmove', ev => {
          if (ev.touches.length !== 1 || !near(ev.touches[0])) reset();
        }, {...options, passive:true});
        video.addEventListener('touchcancel', reset, options);
        video.addEventListener('emptied', reset, options);
        video.addEventListener('touchend', ev => {
          const previous = last;
          reset();
          if (!ev.isTrusted || ev.defaultPrevented || !video.isConnected || restricted()) return;
          if (t.holding) { if (ev.cancelable) ev.preventDefault(); return; }
          if (!near(ev.changedTouches[0]) || performance.now() - time > 300) return;
          if (!previous || previous.video !== video || previous.third !== third ||
              time - previous.time > 350 || Math.hypot(x - previous.x, y - previous.y) > 35) {
            last = t; return;
          }
          if (ev.cancelable) ev.preventDefault();
          if (third !== 1) seek(video, third === 0 ? -10 : 10);
          else if (previous.paused) video.play().catch(() => {});
          else video.pause();
        }, {...options, passive:false});
      }, {passive:true});
      document.addEventListener('visibilitychange', reset);
      window.addEventListener('pagehide', reset);
      window.addEventListener('blur', reset);
    })();
    """#
}
#endif
