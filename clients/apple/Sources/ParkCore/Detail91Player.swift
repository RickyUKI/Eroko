import Foundation
import WebKit

/// One foreground detail read, one work, one account. Only the detail screen
/// owns this ticket. Background reads and the idle browser pool never own it.
@MainActor public final class Detail91Player: NSObject, WKNavigationDelegate {
  // Multiple windows can request different works concurrently. A match
  // always requires both the approved account partition and the exact URL.
  private static let pending = NSMapTable<NSString, Detail91Player>.strongToWeakObjects()
  private var requestKey: NSString { (partition + address) as NSString }
  private static var compiled: WKContentRuleList?
  public let session: SiteDocumentSession
  public let work: String
  let rules: WKContentRuleList
  private let address: String
  private let partition: String
  private var claimed = false
  public private(set) var view: WKWebView?
  public private(set) var started = false
  private var verifiedRead: VerifiedSiteSession.Read?

  private init(_ session: SiteDocumentSession, work: String, address: String,
               partition: String, rules: WKContentRuleList) {
    self.session = session
    self.work = work
    self.address = address
    self.partition = partition
    self.rules = rules
  }

  public static func reserve(_ session: SiteDocumentSession, work: String) async throws -> Detail91Player? {
    let address = "https://91porn.com/view_video.php?viewkey=" + work
    guard VerifiedVideoPage.work(source: "porn91", address: address) == work,
          let url = URL(string: address), session.allows(address: address),
          let key = session.browserPartition() else { return nil }
    if compiled == nil {
      let json = try SitePagePolicy.original91(url).resourceRules()
      compiled = try await WKContentRuleListStore.default().compileContentRuleList(
        forIdentifier: "Eroko.inline91", encodedContentRuleList: json)
    }
    guard let compiled, !Task.isCancelled, session.browserPartition() == key else { return nil }
    let ticket = Detail91Player(session, work: work, address: address, partition: key, rules: compiled)
    guard pending.object(forKey: ticket.requestKey) == nil else { return nil }
    pending.setObject(ticket, forKey: ticket.requestKey)
    return ticket
  }

  public func stopWaiting() {
    if Self.pending.object(forKey: requestKey) === self { Self.pending.removeObject(forKey: requestKey) }
  }

  private func matches(_ read: VerifiedSiteSession.Read) -> Bool {
    read.source == "porn91" && !read.playback && !read.replay && read.detail?.work == work &&
      read.address == address && read.partition == partition && session.browserPartition() == partition &&
      session.allows(address: address)
  }

  static func claim(_ read: VerifiedSiteSession.Read?) -> Detail91Player? {
    guard let read, read.source == "porn91", let ticket = pending.object(forKey: (read.partition + read.address) as NSString),
          ticket.matches(read) else { return nil }
    ticket.stopWaiting()
    ticket.claimed = true
    return ticket
  }

  func receive(_ webView: WKWebView, read: VerifiedSiteSession.Read, verified: Bool = false) {
    guard claimed, view == nil, matches(read), !webView.configuration.websiteDataStore.isPersistent,
          webView.url?.absoluteString == address, !webView.isLoading else { return }
    if verified {
      guard VerifiedSiteSession.store(for: read) === webView.configuration.websiteDataStore else { return }
      verifiedRead = read
    }
    claimed = false
    view = webView
    webView.navigationDelegate = self
  }

  public var valid: Bool {
    guard let view, view.url?.absoluteString == address, !view.isLoading,
          session.browserPartition() == partition, session.allows(address: address) else { return false }
    if let verifiedRead, !started {
      return VerifiedSiteSession.store(for: verifiedRead) === view.configuration.websiteDataStore
    }
    return true
  }

  // A card is not a browser. No main-frame navigation or pop-up from the
  // embedded control is allowed, including a reload of the work itself.
  public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
    decisionHandler(.cancel)
  }

  public func prepareButton(label: String) async -> Bool {
    guard let view, valid, !started else { return false }
    // Video.js can install its control several layout passes after the GET.
    // Retry only the DOM inspection, never the request or a playback action.
    for delay in [0, 80, 160, 320, 600] {
      if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
      guard valid, !started, !Task.isCancelled else { return false }
      let state = try? await VerifiedSiteSession.stage91(in: view, session: session, work: work,
        start: false, isCurrent: { self.valid && !self.started })
      guard valid, !Task.isCancelled else { return false }
      if state == .waiting { continue }
      guard state == .ready || state == .nativeCandidate else { return false }
      let ok = try? await view.callAsyncJavaScript(Self.button, arguments: ["address": address, "label": label],
                                                 in: nil, contentWorld: .defaultClient)
      if ok as? Bool == true, valid, !Task.isCancelled { return true }
      if state == .nativeCandidate { break }
    }
    return false
  }

  public func acceptTap() async -> Bool {
    guard valid, !started, let view else { return false }
    let ok = try? await view.callAsyncJavaScript(Self.expand, arguments: ["address": address],
                                               in: nil, contentWorld: .defaultClient)
    guard ok as? Bool == true, valid, !started, !Task.isCancelled else { return false }
    started = true
    return true
  }

  public func close() {
    stopWaiting()
    view?.pauseAllMediaPlayback(completionHandler: nil)
    view?.stopLoading()
    view = nil
  }

  // Present the actual, verified Play button, with a label in the user's
  // language. No overlay, forwarding of touches, synthetic click or autoplay.
  static let button = #"""
    if (location.href!==address) return false;
    const s=globalThis.__eroko91Stage, root=s?.root, v=s?.tech;
    if (!root || s.releaseButton || (!v && root.querySelector('video')) ||
        (v && (!v.paused || v.played.length || v.error ||
         (v.currentSrc && !(v.duration>0 && v.duration<=30) && !(v.currentSrc.startsWith('blob:') && !v.readyState)))) ||
        root.matches('.vjs-ad-loading,.vjs-ad-playing,.vjs-ad-resuming')) return false;
    const button=\#(VerifiedSiteSession.playControl91);
    if (!button) return false;
    const style=new CSSStyleSheet();
    style.replaceSync([
      'html,body {background:transparent!important}',
      '[data-eroko-stage91] {width:100vw!important;height:100dvh!important;background:transparent!important}',
      '[data-eroko-stage91] * {visibility:hidden!important;pointer-events:none!important}',
      '[data-eroko-stage91] button[data-eroko-play91] {visibility:visible!important;pointer-events:auto!important;',
      'position:absolute!important;inset:0!important;width:100%!important;height:100%!important;',
      'box-sizing:border-box!important;display:flex!important;align-items:center!important;justify-content:center!important;',
      'transform:none!important;margin:0!important;padding:0!important;gap:9px!important;opacity:1!important;',
      'color:white!important;background:#5348cb!important;border:1px solid #ffffff32!important;border-radius:999px!important;',
      'font:600 17px -apple-system,sans-serif!important;touch-action:manipulation!important}',
      'button[data-eroko-play91] * {display:none!important}',
      'button[data-eroko-play91]::before {content:""!important;position:static!important;width:0!important;height:0!important;',
      'border:8px solid transparent!important;border-left:13px solid white!important;border-right:none!important}',
      'button[data-eroko-play91]::after {content:attr(aria-label)!important;position:static!important;width:auto!important;height:auto!important}',
      'button[data-eroko-play91]:active {filter:brightness(1.2)!important}'
    ].join(''));
    const previous=button.getAttribute('aria-label');
    button.setAttribute('aria-label',label);
    button.setAttribute('data-eroko-play91','');
    document.adoptedStyleSheets=[...document.adoptedStyleSheets,style];
    const events=new AbortController();
    s.releaseButton=()=>{
      events.abort();
      button.removeAttribute('data-eroko-play91');
      if (previous===null) button.removeAttribute('aria-label');
      else button.setAttribute('aria-label',previous);
      document.adoptedStyleSheets=document.adoptedStyleSheets.filter(sheet=>sheet!==style);
    };
    let point, pending;
    function handoff() {
      if (s.activated || events.signal.aborted || document.hidden || location.href!==address) return;
      s.activated=true;
      window.webkit.messageHandlers.erokoPlay91.postMessage(1);
    }
    function activated(e) {
      if (!e.isTrusted || document.hidden || s.activated || !button.isConnected ||
          !root.contains(button) || !button.contains(e.target) || location.href!==address) return;
      if (e.type==='touchstart') {
        point=e.touches.length===1 ? e.touches[0] : null;
        return;
      }
      if (e.type==='touchend') {
        const end=e.changedTouches[0];
        if (!point || !end || e.touches.length || Math.hypot(end.clientX-point.clientX,end.clientY-point.clientY)>12) return;
      }
      // The click can arrive well after touchend. Reparenting first can
      // drop the site's actual action. Fall back for touch-only controls.
      clearTimeout(pending);
      s.since ??= performance.now();
      pending=setTimeout(handoff,e.type==='click' ? 0 : 450);
    }
    for (const name of ['click','touchstart','touchend'])
      root.addEventListener(name,activated,{capture:true,passive:true,signal:events.signal});
    return true;
    """#

  static let expand = #"""
    const s=globalThis.__eroko91Stage, i=globalThis.__eroko91Intent;
    if (location.href!==address || document.hidden || !s?.activated || !s.releaseButton || !i) return false;
    s.releaseButton();
    delete s.releaseButton;
    s.cinema=true;
    // Receipt of the tap is not evidence that the media clock advanced.
    // Never dispatch the same control gesture again after reparenting.
    i.detailTap=true;
    i.started=false;
    i.user=false;
    return true;
    """#
}
