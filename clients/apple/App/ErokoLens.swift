import SwiftUI
import Observation
import ParkCore
import WebKit

/// The image is kept out of the document and JavaScript context. Only the
/// app's explicit upload button can construct the one multipart request.
@MainActor @Observable private final class LensVisit: NSObject, WKNavigationDelegate {
    enum Phase { case loading, ready, submitted, parsing, manual, closed }
    private(set) var phase: Phase = .loading
    private(set) var message: String?
    private let plan: AppleLensPlan
    private let batch: AppleReverseBatch
    private let session: ProgressSession
    private let complete: (AppleReverseBatch) -> Void
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    @ObservationIgnored private weak var browser: WKWebView?
    @ObservationIgnored private var admitted = false
    @ObservationIgnored private var adjustedSession: String?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(plan: AppleLensPlan, batch: AppleReverseBatch, session: ProgressSession,
         complete: @escaping (AppleReverseBatch) -> Void) {
        self.plan = plan
        self.batch = batch
        self.session = session
        self.complete = complete
    }

    func makeBrowser() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsBackForwardNavigationGestures = false
        view.allowsLinkPreview = false
        view.navigationDelegate = self
        browser = view
        armTimeout(seconds: 90)
        reading = Task { [weak self, weak view] in
            guard let self, let view else { return }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard let store = WKContentRuleListStore(url: directory) else { throw SiteReadError.malformed }
                // No user content, cookies, image or result URL is persisted.
                // The temporary rule file contains only static host restrictions.
                let rules = #"""
                [
                  {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^https://www\\.google\\.com/"},"action":{"type":"ignore-previous-rules"}},
                  {"trigger":{"url-filter":"^https://lens\\.google\\.com/v3/upload[?]"},"action":{"type":"ignore-previous-rules"}},
                  {"trigger":{"url-filter":"^https://([a-z0-9-]+[.])*gstatic[.]com/","resource-type":["style-sheet","script","font","image"]},"action":{"type":"ignore-previous-rules"}},
                  {"trigger":{"url-filter":"^https://([a-z0-9-]+[.])*googleusercontent[.]com/","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}},
                  {"trigger":{"url-filter":"^https://([a-z0-9-]+[.])*gstatic[.]com/recaptcha/"},"action":{"type":"ignore-previous-rules"}},
                  {"trigger":{"url-filter":"^data:image/","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}
                ]
                """#
                let compiled: WKContentRuleList = try await withCheckedThrowingContinuation { output in
                    store.compileContentRuleList(forIdentifier: "lens", encodedContentRuleList: rules) { rules, error in
                        if let rules { output.resume(returning: rules) }
                        else { output.resume(throwing: error ?? SiteReadError.malformed) }
                    }
                }
                guard !Task.isCancelled, phase == .loading, browser === view else { return }
                view.configuration.userContentController.add(compiled)
                view.load(URLRequest(url: plan.start, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
            } catch { if !Task.isCancelled { fail() } }
        }
        return view
    }

    func upload(_ image: Data) {
        guard phase == .ready, !admitted, let view = browser,
              let current = view.url, Self.isHome(current), !view.isLoading,
              image.count <= 1_800_000, image.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        else { return }
        phase = .submitted
        armTimeout(seconds: 120)
        let boundary = "Eroko" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var multipart = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"encoded_image\"; filename=\"image.png\"\r\nContent-Type: image/png\r\n\r\n".utf8)
        multipart.append(image)
        multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: plan.upload, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 70)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = multipart
        if view.load(request) == nil { fail() }
    }

    private static func isHome(_ url: URL) -> Bool {
        url.absoluteString.hasPrefix("https://www.google.com/") && url.path == "/" &&
        url.user == nil && url.password == nil && url.port == nil && url.fragment == nil
    }

    private func allows(_ url: URL?, main: Bool) -> Bool {
        guard phase != .closed, let url else { return false }
        if !main, url.absoluteString == "about:blank" { return true }
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil, url.absoluteString.utf8.count <= 4096 else { return false }
        if !main {
            return url.absoluteString.hasPrefix("https://www.google.com/recaptcha/") ||
                   url.absoluteString.hasPrefix("https://www.gstatic.com/recaptcha/")
        }
        if url == plan.upload { return phase == .submitted }
        guard url.absoluteString.hasPrefix("https://www.google.com/") else { return false }
        if url.path.hasPrefix("/sorry/") || url.path.hasPrefix("/recaptcha/") { return true }
        if Self.isHome(url) { return phase == .loading || phase == .ready }
        return (phase == .submitted || phase == .manual) && AppleLensPlan.matches(url)
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let frame = action.targetFrame, !action.shouldPerformDownload,
              let url = action.request.url, allows(url, main: frame.isMainFrame) else {
            decisionHandler(.cancel)
            return
        }
        let method = action.request.httpMethod ?? "GET"
        if url == plan.upload {
            guard method == "POST", frame.isMainFrame, !admitted else { decisionHandler(.cancel); return }
            admitted = true
        } else if method != "GET" {
            // Permit only user-operated verification forms. Never authorize
            // another upload, a redirect replay or an unrelated form submit.
            guard method == "POST", action.navigationType == .formSubmitted,
                  url.path.hasPrefix("/sorry/") || url.path.hasPrefix("/recaptcha/"),
                  action.request.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("multipart/") != true
            else { decisionHandler(.cancel); return }
        }
        decisionHandler(.allow)
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let status = (response.response as? HTTPURLResponse)?.statusCode ?? 0
        let verification = response.response.url?.path.hasPrefix("/sorry/") == true
        let allowed = allows(response.response.url, main: response.isForMainFrame) && response.canShowMIMEType &&
                      ((200..<400).contains(status) || verification && [403, 429].contains(status) ||
                       !response.isForMainFrame && response.response.url?.absoluteString == "about:blank")
        decisionHandler(allowed ? .allow : .cancel)
        if !allowed && response.isForMainFrame { fail() }
    }

    func webView(_ view: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        reading?.cancel()
        if phase == .ready { phase = .loading }
        if phase == .manual { phase = .submitted; armTimeout(seconds: 90) }
    }

    func webView(_ view: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if !allows(view.url, main: true) { fail() }
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = view.url, allows(url, main: true) else { fail(); return }
        if phase == .loading, Self.isHome(url) { phase = .ready; return }
        guard phase == .submitted, admitted, let exact = AppleLensPlan.exactResults(url) else { return }
        // The live service can canonicalize its own query string. Ask for
        // exact matches once, then accept a redirect only within this search.
        guard let id = AppleLensPlan.searchID(url) else { fail(); return }
        if let adjustedSession {
            guard id == adjustedSession else { fail(); return }
        } else if exact != url {
            adjustedSession = id
            view.load(URLRequest(url: exact, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
            return
        }
        adjustedSession = id
        readResults(view, url: url)
    }

    // Fixed, read-only code in an isolated content world. Collect result
    // anchors, not form fields, scripts, session data or verification pages.
    private static let snapshot = #"""
    (() => {
      if (document.readyState !== 'complete' || !document.body) return '';
      const text = document.body.innerText;
      if (/unusual traffic|enable javascript|expired visual search/i.test(text)) return '';
      const empty = text.match(/No matches for your search|No exact matches found|No results found|No matching images found|couldn't find any results/i);
      const links = document.querySelectorAll('#rso a[href], #search a[href^="/goto?"], #search a[href^="/url?"], #search a[href^="/imgres?"], #search a[href^="http"]');
      if (!links.length && !empty) return '';
      const root = document.createElement('div');
      root.id = 'search';
      if (empty) root.textContent = empty[0];
      let length = 0;
      for (const source of links) {
        const a = document.createElement('a');
        a.setAttribute('href', source.getAttribute('href'));
        a.textContent = source.textContent || source.getAttribute('aria-label') || '';
        const thumb = source.querySelector('img');
        if (thumb) {
          const img = document.createElement('img');
          img.setAttribute('alt', thumb.getAttribute('alt') || '');
          img.setAttribute('data-src', thumb.getAttribute('src') || thumb.getAttribute('data-src') || '');
          a.append(img);
        }
        length += a.outerHTML.length;
        if (length > 4194304) return 'limit';
        root.append(a);
      }
      return '<html><body>' + root.outerHTML + '</body></html>';
    })()
    """#

    func inspectCurrentPage() {
        guard phase == .manual, let view = browser, let url = view.url,
              let id = adjustedSession, AppleLensPlan.searchID(url) == id else { return }
        phase = .submitted
        readResults(view, url: url)
    }

    private func readResults(_ view: WKWebView, url: URL) {
        reading?.cancel()
        guard let id = AppleLensPlan.searchID(url) else { fail(); return }
        deadline?.cancel()
        // An unmatched page stays readable. No polling until the user asks
        // for another read, and a retry never resubmits the original image.
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard let self, phase == .submitted || phase == .parsing else { return }
            reading?.cancel()
            phase = .manual
        }
        reading = Task { [weak self, weak view] in
            guard let self, let view else { return }
            do {
                var last = ""
                while phase == .submitted, browser === view {
                    try await Task.sleep(for: .milliseconds(550))
                    guard !view.isLoading, let active = view.url, AppleLensPlan.searchID(active) == id else { continue }
                    let html: String = try await withCheckedThrowingContinuation { output in
                        view.evaluateJavaScript(Self.snapshot, in: nil, in: .defaultClient) { result in
                            switch result {
                            case .success(let html as String): output.resume(returning: html)
                            default: output.resume(throwing: SiteReadError.malformed)
                            }
                        }
                    }
                    try Task.checkCancellation()
                    guard phase == .submitted, view.url == active, !view.isLoading else { continue }
                    guard html != "limit", html.utf8.count <= 4 * 1024 * 1024 else { throw SiteReadError.malformed }
                    if !html.isEmpty && html == last {
                        phase = .parsing
                        let value = try await session.finishLens(batch, resultURL: active, html: html)
                        try Task.checkCancellation()
                        guard phase == .parsing, let final = view.url, AppleLensPlan.searchID(final) == id else { return }
                        close()
                        complete(value)
                        return
                    }
                    last = html
                }
            } catch {
                if !Task.isCancelled { deadline?.cancel(); phase = .manual }
            }
        }
    }

    private func armTimeout(seconds: Int) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.fail("请求超时")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as? URLError)?.code != .cancelled { fail() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as? URLError)?.code != .cancelled { fail() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }

    private func fail(_ text: String = "反搜页面加载失败，请重试") {
        guard phase != .closed else { return }
        message = text
        close()
    }

    func close() {
        phase = .closed
        reading?.cancel()
        deadline?.cancel()
        browser?.navigationDelegate = nil
        browser?.stopLoading()
        browser = nil
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

#if os(iOS)
private struct LensWebView: UIViewRepresentable {
    let visit: LensVisit
    func makeUIView(context: Context) -> WKWebView { visit.makeBrowser() }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct LensWebView: NSViewRepresentable {
    let visit: LensVisit
    func makeNSView(context: Context) -> WKWebView { visit.makeBrowser() }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif

@MainActor struct ErokoLens: View {
    let image: Data
    let tr: (String) -> String
    let close: () -> Void
    @State private var visit: LensVisit
    @Environment(\.privacyObscured) private var obscured

    init(plan: AppleLensPlan, batch: AppleReverseBatch, session: ProgressSession, image: Data,
         tr: @escaping (String) -> String, close: @escaping () -> Void, complete: @escaping (AppleReverseBatch) -> Void) {
        self.image = image
        self.tr = tr
        self.close = close
        _visit = State(initialValue: LensVisit(plan: plan, batch: batch, session: session, complete: complete))
    }

    var body: some View {
        ErokoSheet(title: "Google Lens", closeTitle: tr("取消"), close: cancel, actions: {}) {
            VStack(spacing: 10) {
                if let message = visit.message {
                    ScrollView {
                        ParkEmptyState(icon: "exclamationmark.triangle", title: tr(message))
                    }
                } else {
                    LensWebView(visit: visit)
                        .allowsHitTesting(visit.phase == .loading || visit.phase == .submitted || visit.phase == .manual)
                        .accessibilityHidden(visit.phase == .ready || visit.phase == .parsing)
                    controls
                }
            }
        }.onDisappear { visit.close() }
         .onChange(of: obscured) { if obscured { cancel() } }
         .opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
    }

    // Let long notices scroll independently of the action. Keep the same
    // web view alive when a verification page changes phase or the device rotates.
    private var controls: some View {
        VStack(spacing: 10) {
            ViewThatFits(in: .vertical) {
                notice.fixedSize(horizontal: false, vertical: true)
                ScrollView { notice }.scrollBounceBehavior(.basedOnSize)
            }.frame(maxHeight: 140)
            if visit.phase == .ready {
                ReversePrimaryAction(title: tr("开始反搜"), icon: "viewfinder") { visit.upload(image) }
                    .accessibilityIdentifier("lens-upload")
            } else if visit.phase == .manual {
                ReversePrimaryAction(title: tr("重试"), icon: "arrow.clockwise", action: visit.inspectCurrentPage)
                    .accessibilityIdentifier("lens-reread")
            } else {
                ProgressView()
            }
        }
        .padding(.horizontal, ParkGap.page).padding(.bottom, 10)
        .frame(maxWidth: 600).frame(maxWidth: .infinity)
    }

    private var notice: some View {
        VStack(spacing: 6) {
            if visit.phase == .ready {
                Label("lens.google.com", systemImage: "lock.fill").font(.headline)
                Text(tr("点击搜索后，图片会上传至所选服务；请勿上传私人或敏感图片"))
            } else if visit.phase == .manual {
                Text(tr("此反搜服务需要在应用内打开浏览器"))
            } else {
                Text(tr("这个站点通过内置浏览器访问，遇到验证时在这里完成"))
            }
        }.font(.footnote).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    private func cancel() { visit.close(); close() }
}
