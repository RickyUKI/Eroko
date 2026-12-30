import Foundation
import WebKit

/// A completed public post API response can satisfy the pending read itself.
/// Keep this separate from the routes eligible for a reusable browser session.
public struct VerifiedPostResponse: Sendable {
  private let address: String
  private let maximumRows: Int
  public let work: String?

  public init?(source: String, address: String) {
    guard source == "konachan", address.utf8.count <= 8192 else { return nil }
    self.address = address
    // The three current-period charts are fixed, query-free lists of up to 40 posts.
    switch address {
    case "https://konachan.com/post/popular_by_day.json",
         "https://konachan.com/post/popular_by_week.json",
         "https://konachan.com/post/popular_by_month.json":
      work = nil
      maximumRows = 40
      return
    default: break
    }
    guard address.hasPrefix("https://konachan.com/post.json?"),
          let url = URLComponents(string: address), url.string == address, url.fragment == nil,
          let items = url.queryItems, items.count <= 3,
          Set(items.map(\.name)).count == items.count,
          items.allSatisfy({ $0.value != nil }),
          let limit = items.first(where: { $0.name == "limit" })?.value,
          let tags = items.first(where: { $0.name == "tags" })?.value
    else { return nil }
    if limit == "20", items.count == 3,
       let page = items.first(where: { $0.name == "page" })?.value,
       page.wholeMatch(of: /[1-9][0-9]{0,7}/) != nil {
      work = nil
      maximumRows = 20
    } else if limit == "1", items.count == 2, tags.wholeMatch(of: /id:[1-9][0-9]{0,11}/) != nil {
      work = String(tags.dropFirst(3))
      maximumRows = 1
    } else { return nil }
  }

  @MainActor public func capture(in view: WKWebView) async throws -> String? {
    // work is restricted to decimal digits above.
    let script = "const requestedID = \(work ?? "null"), maximumRows = \(maximumRows);\n" + VerifiedPublicAPI.posts
    return try await VerifiedListing.projection(in: view, address: address, script: script)
  }
}

/// Privacy boundary for handing a public catalogue back to its original GET.
/// The app owns this allowlist and script. Downloaded plugins cannot select
/// elements in a verification window or run code there.
public struct VerifiedListing: Sendable {
  let address: String
  let source: String

  public init?(source: String, address: String) {
    self.source = source
    if source != "supjav" {
      guard VerifiedVideoPage.isList(source: source, address: address) else { return nil }
      self.address = address
      return
    }
    guard source == "supjav", address.utf8.count <= 8192,
          address.hasPrefix("https://supjav.com/zh"),
          let url = URLComponents(string: address), url.fragment == nil,
          url.host == "supjav.com", url.user == nil, url.password == nil, url.port == nil
    else { return nil }
    let path = url.percentEncodedPath
    let query = url.percentEncodedQuery
    let page = #"(?:/page/[1-9][0-9]{0,7})?$"#
    if path.range(of: "^/zh/popular" + page, options: .regularExpression) != nil {
      guard let query, ["sort=week", "sort=day", "sort=month"].contains(query) else { return nil }
    } else if path.range(of: "^/zh" + page, options: .regularExpression) != nil {
      guard let query, query.hasPrefix("s="), query.count > 2, !query.contains("&") else { return nil }
    } else {
      let category = #"^/zh/(?:category|tag)(?:/[A-Za-z0-9_+-]+){1,2}"#
      guard query == nil, path.range(of: category + page, options: .regularExpression) != nil else { return nil }
    }
    self.address = address
  }

  /// Only call after the main document has passed the normal verification
  /// checks. Keep the site's own parser responsible for IDs, order and paging.
  @MainActor public func capture(in view: WKWebView) async throws -> String? {
    let script = source == "supjav" ? Self.common + "\n" + Self.cards :
      VerifiedVideoPage.script(source: source, detail: false)
    return try await Self.projection(in: view, address: address, script: script)
  }

  @MainActor fileprivate static func projection(in view: WKWebView, address: String, script: String,
                                                choicesOnly: Bool = false) async throws -> String? {
    guard !view.configuration.websiteDataStore.isPersistent, choicesOnly || !view.isLoading,
          view.url?.absoluteString == address else { return nil }
    let result: String? = try await withCheckedThrowingContinuation { continuation in
      view.callAsyncJavaScript(script, arguments: ["expected": address, "choicesOnly": choicesOnly],
                               in: nil, in: .defaultClient) { result in
        continuation.resume(with: result.map { $0 as? String })
      }
    }
    guard choicesOnly || !view.isLoading, view.url?.absoluteString == address,
          let result, !result.isEmpty, result.utf8.count <= 512 * 1024 else { return nil }
    return result
  }

  // Build fresh inert markup. Never serialize a live node, a frame, a form,
  // raw scripts, storage or cookies. A blocked thumbnail can still have a
  // perfectly usable lazy-load URL, even when its rendered size is zero.
  static let common = #"""
    if (location.href !== expected || (document.readyState !== 'complete' &&
        !(choicesOnly && document.readyState === 'interactive')) ||
        document.contentType !== 'text/html' ||
        document.querySelector('.e404,#cf-error-details,#challenge-form,#cf-challenge-running,#av-wrapper') ||
        Array.from(document.querySelectorAll('input[type=password]')).some(n => n.getClientRects().length))
      return null;
    function link(raw) {
      const text = raw?.trim();
      if (!text || text.length > 4096 || /^[?#]/.test(text) || !/[/.]/.test(text) ||
          /[\x00-\x20\x7f\\]/.test(text)) return null;
      try {
        const url = new URL(text, expected);
        if (url.protocol !== 'https:' || url.username || url.password || url.port ||
            !/\.[a-z]{2,}$/.test(url.hostname) || /\.(localhost|local)$/.test(url.hostname) ||
            Array.from(url.searchParams.keys()).some(key =>
              /^(?:__cf_|cf_clearance|auth(?:orization)?|password|cookie|csrf|session(?:id)?|access_token|refresh_token)/i.test(key)))
          return null;
        url.hash = '';
        return url;
      } catch { return null; }
    }
    const escape = s => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;')
                         .replaceAll('>', '&gt;').replaceAll('"', '&quot;');
    function coverURL(img, fallback) {
      const candidates = ['data-original','data-src','data-lazy-src','src'].map(key => img?.getAttribute(key));
      candidates.push(img?.currentSrc, fallback);
      return candidates.map(link).find(url => url &&
        !/(?:\/|\.html?|\/(?:blank|placeholder|spacer|transparent|loading|pixel|lazy|no[-_]?image)\.(?:png|gif|webp|jpe?g|svg))$/i.test(url.pathname));
    }
    """#

  fileprivate static let cards = #"""
    let html = '';
    for (const card of Array.from(document.querySelectorAll('div.post')).slice(0, 100)) {
      const a = card.querySelector('h3 a[href]'), img = card.querySelector('img.thumb');
      if (!(a instanceof HTMLAnchorElement) || !(img instanceof HTMLImageElement) ||
          a.closest('form, [hidden], [contenteditable]') || img.closest('form, [contenteditable]') ||
          a.querySelector('script, style, input, textarea, select, iframe')) continue;
      const target = link(a.getAttribute('href'));
      if (target?.origin !== location.origin || !/^\/(?:zh\/)?\d{1,12}\.html$/.test(target.pathname)) continue;
      const title = a.innerText.trim();
      if (!title || title.length > 2048) continue;
      const cover = coverURL(img);
      if (!cover) continue;
      html += '<div class="post"><h3><a href="' + target.pathname + '">' + escape(title) +
              '</a></h3><img class="thumb" src="' + escape(cover.href) + '"></div>';
      if (html.length > 524288) return null;
    }
    if (!html) return null;
    html += '<div class="pagination">';
    for (const a of Array.from(document.querySelectorAll('.pagination a[href], .wp-pagenavi a[href]')).slice(0, 100)) {
      const url = link(a.getAttribute('href'));
      if (url?.origin !== location.origin) continue;
      const page = /\/page\/(\d{1,8})\/?$/.exec(url.pathname);
      if (page) html += '<a href="/page/' + page[1] + '/"></a>';
    }
    return html + '</div>';
    """#
}

/// Only the requested public work can supply a detail. The core separately
/// matches its ID to the original invocation before accepting the result.
public struct VerifiedDetail: Sendable {
  public let work: String
  let address: String
  let source: String

  public init?(source: String, address: String) {
    self.source = source
    if source != "supjav" {
      guard let id = VerifiedVideoPage.work(source: source, address: address) else { return nil }
      self.address = address
      self.work = id
      return
    }
    let prefix = "https://supjav.com/zh/", suffix = ".html"
    guard source == "supjav", address.hasPrefix(prefix), address.hasSuffix(suffix) else { return nil }
    let id = address.dropFirst(prefix.count).dropLast(suffix.count)
    guard (1...12).contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    self.address = address
    work = String(id)
  }

  public struct Snapshot: Sendable {
    public let html: String
    public let work: String
    public var hasChoices: Bool { playback != nil }
    let address: String
    let playback: String?
  }

  @MainActor public func capture(in view: WKWebView) async throws -> Snapshot? {
    struct Fields: Decodable { let html: String; let playback: String? }
    guard let result = try await VerifiedListing.projection(in: view, address: address, script: documentScript)
    else { return nil }
    let fields = try JSONDecoder().decode(Fields.self, from: Data(result.utf8))
    guard !fields.html.isEmpty, (fields.playback?.utf8.count ?? 0) <= 128 * 1024 else { return nil }
    return Snapshot(html: fields.html, work: work, address: address, playback: fields.playback)
  }

  // An ordinary browser read can finish while images are still loading.
  // Never use this fast path to confirm the user's verification window.
  @MainActor func captureChoices(in view: WKWebView) async throws -> String? {
    try await VerifiedListing.projection(in: view, address: address, script: documentScript, choicesOnly: true)
  }

  struct Playing91: Decodable {
    struct Opening: Decodable, Equatable {
      let markup: String
      let duration: Double
    }
    let markup: String
    let offsetMS: Int64
    let running: Bool
    let duration: Double
    var opening: Opening? = nil
    var atStart: Bool? = nil
    var upcoming: Opening? = nil

    // Automatic switching needs a moving, full-length source. A genuinely
    // short clip remains available for a user-initiated handoff.
    func progressing(after previous: Self) -> Bool {
      running && previous.running && duration > 30 && previous.duration > 30 &&
        markup == previous.markup && offsetMS > previous.offsetMS && offsetMS - previous.offsetMS < 5000
    }
  }

  @MainActor func playing91(in view: WKWebView, prepared: Bool = false, lead: Bool = false) async throws -> Playing91? {
    guard source == "porn91", let url = URL(string: address), view.url == url, !view.isLoading,
          !view.configuration.websiteDataStore.isPersistent else { return nil }
    try await Rendered91Player.sample(in: view, url: url)
    let script = lead ? VerifiedVideoPage.runningOpening91 :
      (prepared ? VerifiedVideoPage.prepared91 : VerifiedVideoPage.playing91)
    guard let result = try await VerifiedListing.projection(in: view, address: address, script: script),
          let media = try? JSONDecoder().decode(Playing91.self, from: Data(result.utf8)),
          (0..<315576000000).contains(media.offsetMS), media.markup.utf8.count <= 16384 else { return nil }
    if lead {
      guard !prepared, media.running, media.opening == nil, media.duration > 0, media.duration <= 30,
            Double(media.offsetMS) < media.duration * 1000 else { return nil }
    }
    if let upcoming = media.upcoming {
      guard lead, upcoming.duration > 30, upcoming.duration > 2 * media.duration,
            upcoming.markup != media.markup, upcoming.markup.utf8.count <= 16384 else { return nil }
    }
    if let opening = media.opening {
      guard prepared, !media.running, media.offsetMS == 0, media.duration > 30,
            opening.duration > 0, opening.duration <= 30, media.duration > 2 * opening.duration,
            opening.markup != media.markup, opening.markup.utf8.count <= 16384 else { return nil }
    }
    return media
  }

  private var documentScript: String {
    source == "supjav" ? Self.script : VerifiedVideoPage.script(source: source, detail: true)
  }

  // The detail parser gets only public metadata. Keep the server choices
  // separate for the player's next read of this exact same document.
  private static let script = VerifiedListing.common + "\nfunction related() {\n" + VerifiedListing.cards + "\n}\n" + #"""
    function label(node, max) {
      if (!(node instanceof HTMLElement) || node.closest('form, [hidden], [contenteditable]') ||
          node.querySelector('script, style, input, textarea, select, iframe, [contenteditable]')) return '';
      const text = node.innerText.trim();
      return text.length <= max ? text : '';
    }
    const title = label(document.querySelector('.archive-title h1'), 2048);
    const player = document.querySelector('.video-wrap, .cd-server, a.btn-server[data-link]');
    if (!title || !player || player.closest('form, [contenteditable]')) return null;
    const parts = Array.from(document.querySelectorAll('.cd-server')).slice(0, 99);
    const playback = choices();
    if (choicesOnly) return playback;
    let html = '<div class="archive-title"><h1>' + escape(title) + '</h1></div>';
    const img = document.querySelector('.video-wrap img.img') || document.querySelector('img.img');
    const cover = coverURL(img?.closest('form, [contenteditable]') ? null : img,
      document.head.querySelector('meta[property="og:image"]')?.getAttribute('content'));
    if (cover) html += '<div class="video-wrap"><img class="img" src="' + escape(cover.href) + '"></div>';
    html += '<div class="post-meta">';
    for (const group of ['cats', 'tags']) {
      html += '<div class="' + group + '">';
      for (const a of Array.from(document.querySelectorAll('.post-meta .' + group + ' a[href]')).slice(0, 64)) {
        const url = link(a.getAttribute('href')), name = label(a, 256);
        if (!name || url?.origin !== location.origin || url.search || url.pathname.length > 512 ||
            !/^\/zh\/(?:category|tag)(?:\/[a-zA-Z0-9_%+-]+){1,2}\/?$/.test(url.pathname)) continue;
        html += '<a href="' + escape(url.href) + '">' + escape(name) + '</a>';
      }
      html += '</div>';
    }
    html += '</div>';
    html += '<div class="cd-server"></div>'.repeat(parts.length);
    const cards = related();
    if (cards && cards.length < 65536) html += cards;
    return JSON.stringify({html, playback});
    function choices() {
      let markup = '', count = 0;
      for (const part of (parts.length ? parts : [document])) {
        const seen = new Set();
        markup += '<div class="cd-server">';
        for (const a of Array.from(part.querySelectorAll('a.btn-server[data-link]')).slice(0, 24)) {
          const name = label(a, 3), id = a.getAttribute('data-link') || '';
          if (!['VAS','EVS','FST','LUC','VOE','ST'].includes(name) || seen.has(name) ||
              !/^[a-zA-Z0-9]{32,512}$/.test(id)) continue;
          seen.add(name);
          markup += '<a class="btn-server" data-link="' + id + '">' + name + '</a>';
          count++;
        }
        markup += '</div>';
      }
      return count && markup.length <= 131072 ? markup : null;
    }
    """#
}
