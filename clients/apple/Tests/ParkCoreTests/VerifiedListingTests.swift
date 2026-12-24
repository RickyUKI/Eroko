import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

private final class TestWindowGrant: SiteDocumentSession, @unchecked Sendable {
  override func active() -> Bool { true }
  override func allows(address: String) -> Bool { address.hasPrefix("https://supjav.com/zh/") }
  override func browserPartition() -> String? { String(repeating: "a", count: 64) }
}

final class VerifiedListingTests: XCTestCase {
  private let weekly = "https://supjav.com/zh/popular?sort=week"
  private let workURL = "https://supjav.com/zh/123.html"

  func testOnlyPublicListingAddressesAreEligible() {
    for path in ["/zh/popular?sort=day", "/zh/popular/page/2?sort=month", "/zh?s=demo",
                 "/zh/page/3?s=demo%20text", "/zh/category/chinese-subtitles", "/zh/tag/demo/page/2"] {
      XCTAssertNotNil(VerifiedListing(source: "supjav", address: "https://supjav.com" + path))
    }
    XCTAssertNil(VerifiedListing(source: "other", address: weekly))
    for url in [weekly + "#fragment", weekly + "&extra=1", weekly + "&__cf_chl_tk=demo",
                "https://supjav.com/zh/123.html", "https://supjav.com/zh/login",
                "https://supjav.com/zh?s=demo&next=1", "https://supjav.com/zh/category/../account",
                "https://supjav.com/zh/tag/demo%2Fprivate", "https://supjav.com/zh/popular/page/0?sort=week",
                "https://supjav.com.example.org/zh/popular?sort=week", "http://supjav.com/zh/popular?sort=week"] {
      XCTAssertNil(VerifiedListing(source: "supjav", address: url))
    }
  }

  @MainActor private func document(_ body: String, at address: String? = nil) async throws -> WKWebView {
    #if os(macOS)
    _ = NSApplication.shared
    #endif
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
    let url = try XCTUnwrap(URL(string: address ?? weekly))
    let head = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'">"#
    view.loadHTMLString("<!doctype html><head>" + head + "</head><body>" + body + "</body>", baseURL: url)
    // A cold simulator can take several seconds just to launch WebContent.
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
      if !view.isLoading, view.url == url { return view }
    }
    throw URLError(.timedOut)
  }

  @MainActor func testLazyCardAndPaginationWithoutPageOrFormData() async throws {
    let view = try await document("""
      <div class="post"><h3><a href="123.html?discard=1">Demo &amp; &lt;title&gt;</a></h3>
        <img class="thumb" data-original="/placeholder.jpg" data-src="covers/demo.jpg?size=1&amp;v=2"
          src="/loading.gif" onerror="discard"></div>
      <form><input value="discard"><div class="post"><h3><a href="/456.html">discard</a></h3>
        <img class="thumb" data-src="/discard.png"></div></form>
      <div class="post"><h3><a href="https://example.org/123.html">discard</a></h3>
        <img class="thumb" data-src="/discard.png"></div>
      <div class="wp-pagenavi"><a href="/zh/popular/page/4?sort=week">discard</a></div>
      <script type="application/json">{"discard":true}</script>
      """)
    let page = try XCTUnwrap(VerifiedListing(source: "supjav", address: weekly))
    let html = try await page.capture(in: view)
    let cards = try XCTUnwrap(html)
    XCTAssertTrue(cards.contains(#"href="/zh/123.html""#))
    XCTAssertTrue(cards.contains("Demo &amp; &lt;title&gt;"))
    XCTAssertTrue(cards.contains("https://supjav.com/zh/covers/demo.jpg?size=1&amp;v=2"))
    XCTAssertTrue(cards.contains(#"href="/page/4/""#))
    XCTAssertFalse(cards.contains("discard"))
    XCTAssertFalse(cards.contains("placeholder"))
    let day = try XCTUnwrap(VerifiedListing(source: "supjav", address: "https://supjav.com/zh/popular?sort=day"))
    let wrongPage = try await day.capture(in: view)
    XCTAssertNil(wrongPage)
  }

  @MainActor func testPlaceholderDoesNotQualifyAsACompletedList() async throws {
    let view = try await document("""
      <div class="post"><h3><a href="/zh/123.html">Demo</a></h3>
        <img class="thumb" data-original="data:image/gif;base64,AAAA" src="/loading.gif"></div>
      <div class="pagination"><a href="/zh/popular/page/2">2</a></div>
      """)
    let page = try XCTUnwrap(VerifiedListing(source: "supjav", address: weekly))
    let html = try await page.capture(in: view)
    XCTAssertNil(html)
  }

  func testDetailOnlyMatchesCanonicalPublicWorkURL() throws {
    XCTAssertEqual(try XCTUnwrap(VerifiedDetail(source: "supjav", address: workURL)).work, "123")
    XCTAssertNil(VerifiedDetail(source: "other", address: workURL))
    for url in [weekly, workURL + "?s=1", workURL + "#other", workURL + "\n",
                "http://supjav.com/zh/123.html", "https://supjav.com:443/zh/123.html",
                "https://supjav.com/zh/1234567890123.html", "https://supjav.com/zh/１２３.html",
                "https://supjav.com/zh/%31.html", "https://user@supjav.com/zh/123.html",
                "https://supjav.com.example.org/zh/123.html", "https://supjav.com/zh/tag/123.html"] {
      XCTAssertNil(VerifiedDetail(source: "supjav", address: url))
    }
  }

  @MainActor func testDetailSeparatesPublicMetadataFromPlaybackChoices() async throws {
    let first = String(repeating: "A", count: 32)
    let second = String(repeating: "B", count: 32)
    let view = try await document("""
      <div class="archive-title"><h1>Demo &amp; &lt;title&gt;</h1></div>
      <div class="video-wrap"><img class="img" src="/loading.gif" data-src="/demo.jpg"></div>
      <div class="post-meta"><div class="cats"><a href="/zh/category/cast/demo">Demo</a>
        <a href="https://example.org/zh/tag/demo">discard</a></div>
        <div class="tags"><a href="/zh/tag/film">Film</a></div></div>
      <div class="cd-server"><a class="btn-server" data-link="\(first)" onclick="discard">EVS</a>
        <a class="btn-server" data-link="https://example.org/discard">VAS</a></div>
      <div class="cd-server"><a class="btn-server" data-link="\(second)">VAS</a>
        <form><a class="btn-server" data-link="\(first)">LUC</a><input value="discard"></form></div>
      <div class="post"><h3><a href="/zh/456.html">Related</a></h3><img class="thumb" src="/rel.png"></div>
      <script type="application/json">{"discard":true}</script>
      """, at: workURL)
    let page = try XCTUnwrap(VerifiedDetail(source: "supjav", address: workURL))
    let capture = try await page.capture(in: view)
    let detail = try XCTUnwrap(capture)
    XCTAssertEqual(detail.work, "123")
    XCTAssertTrue(detail.html.contains("Demo &amp; &lt;title&gt;"))
    XCTAssertTrue(detail.html.contains("https://supjav.com/demo.jpg"))
    XCTAssertTrue(detail.html.contains("https://supjav.com/zh/category/cast/demo"))
    XCTAssertTrue(detail.html.contains("https://supjav.com/zh/tag/film"))
    XCTAssertTrue(detail.html.contains("Related"))
    XCTAssertEqual(detail.html.components(separatedBy: "cd-server").count, 3)
    for denied in ["discard", "input", "data-link", first, second] {
      XCTAssertFalse(detail.html.contains(denied))
    }
    XCTAssertEqual(detail.playback, """
      <div class="cd-server"><a class="btn-server" data-link="\(first)">EVS</a></div>\
      <div class="cd-server"><a class="btn-server" data-link="\(second)">VAS</a></div>
      """)
    let other = try XCTUnwrap(VerifiedDetail(source: "supjav", address: "https://supjav.com/zh/456.html"))
    let wrong = try await other.capture(in: view)
    XCTAssertNil(wrong)
  }

  @MainActor func testDetailRejectsInterstitialAndHandlesUngroupedServers() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source: "supjav", address: workURL))
    let heading = #"<div class="archive-title"><h1>Demo</h1></div>"#
    let unready = try await document(heading, at: workURL)
    let noPlayer = try await page.capture(in: unready)
    XCTAssertNil(noPlayer)
    let server = #"<a class="btn-server" data-link="0123456789abcdef0123456789abcdef">ST</a>"#
    let blocked = try await document(heading + server + "<div id='cf-error-details'></div>", at: workURL)
    let error = try await page.capture(in: blocked)
    XCTAssertNil(error)
    let ready = try await document(heading + server, at: workURL)
    let result = try await page.capture(in: ready)
    XCTAssertEqual(result?.playback, #"<div class="cd-server">"# + server + "</div>")
  }

  func testSharedStoreRequiresOrdinarySameWorkReads() {
    let base: [String: Any] = ["browserPartition": String(repeating: "a", count: 64),
      "url": workURL, "origin": "https://supjav.com/", "method": "GET", "playbackWork": "123",
      "body": NSNull(), "responseType": NSNull(), "headers": ["accept": "text/html"]]
    typealias Read = VerifiedSiteSession.Read
    XCTAssertNotNil(Read(source: "supjav", input: base))
    XCTAssertNil(Read(source: "other", input: base))
    let invalid: [[String: Any]] = [
      ["browserPartition": ""], ["detailWork": "123"], ["playbackWork": "456"], ["url": weekly],
      ["origin": "https://other.example/"], ["method": "POST"], ["headers": ["authorization": "discard"]],
      ["resetContext": true], ["mediaSession": "demo"], ["documentDomains": ["supjav.com"]],
      ["allowChallenge": false], ["allowConfirmation": false], ["hasSiteHeaders": true],
      ["redirect": "error"], ["allowDocument": false], ["syncVerifiedSession": true],
      ["credentials": "omit"], ["body": "demo"], ["responseType": "base64"]
    ]
    for change in invalid {
      XCTAssertNil(Read(source: "supjav", input: base.merging(change) { _, new in new }))
    }
  }

  @MainActor func testPlaybackHandoffIsForOneReadOfOneWorkAndClearsOnReset() async throws {
    defer { VerifiedSiteSession.reset() }
    let view = try await document("""
      <div class="archive-title"><h1>Demo</h1></div>
      <a class="btn-server" data-link="0123456789abcdef0123456789abcdef">VAS</a>
      """, at: workURL)
    let grant = TestWindowGrant(noHandle: .init())
    let page = try XCTUnwrap(VerifiedDetail(source: "supjav", address: workURL))
    let result = try await page.capture(in: view)
    let detail = try XCTUnwrap(result)
    let input: [String: Any] = ["browserPartition": try XCTUnwrap(grant.browserPartition()),
      "url": workURL, "origin": "https://supjav.com/", "method": "GET", "playbackWork": "123"]
    VerifiedSiteSession.remember(session: grant, in: view, source: "supjav", address: workURL, detail: detail)
    XCTAssertTrue(VerifiedSiteSession.store(source: "supjav", input: input) === view.configuration.websiteDataStore)
    var other = input
    other["playbackWork"] = "456"
    other["url"] = "https://supjav.com/zh/456.html"
    XCTAssertNil(VerifiedSiteSession.takePlayback(source: "supjav", input: other))
    let response = try XCTUnwrap(VerifiedSiteSession.takePlayback(source: "supjav", input: input))
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    XCTAssertEqual(json["verifiedPlayback"] as? Bool, true)
    let body = try XCTUnwrap(json["bodyBase64"] as? String)
    XCTAssertEqual(Data(base64Encoded: body), detail.playback.map { Data($0.utf8) })
    XCTAssertNil(VerifiedSiteSession.takePlayback(source: "supjav", input: input))

    var ordinary = input
    ordinary.removeValue(forKey: "playbackWork")
    ordinary["detailWork"] = "123"
    let read = try XCTUnwrap(VerifiedSiteSession.Read(source: "supjav", input: ordinary))
    let choices = try await page.captureChoices(in: view)
    XCTAssertEqual(choices, detail.playback)
    VerifiedSiteSession.rememberChoices(choices, for: read, in: view)
    XCTAssertNotNil(VerifiedSiteSession.takePlayback(source: "supjav", input: input))
    VerifiedSiteSession.rememberChoices(choices, for: read, in: view)
    ImageHostVisit.reset()
    XCTAssertNil(VerifiedSiteSession.store(source: "supjav", input: input))
    XCTAssertNil(VerifiedSiteSession.takePlayback(source: "supjav", input: input))
  }

  @MainActor func testRestrictedReplayIsOneExactReadAndCannotTakeChoices() async throws {
    defer { VerifiedSiteSession.reset() }
    let view = try await document("<main>Demo</main>")
    let grant = TestWindowGrant(noHandle: .init())
    let key = try XCTUnwrap(grant.browserPartition())
    let input: [String: Any] = ["verifiedPartition": key, "url": weekly, "origin": "https://supjav.com/",
      "method": "GET", "redirect": "error", "allowDocument": false, "allowChallenge": false,
      "allowConfirmation": false, "foregroundRecovery": false, "syncVerifiedSession": true]
    VerifiedSiteSession.remember(session: grant, in: view, source: "supjav", address: weekly,
                                 detail: nil, allowReplay: true)
    let invalid: [[String: Any]] = [
      ["browserPartition": key], ["verifiedPartition": "demo"], ["detailWork": "123"],
      ["playbackWork": "123"], ["method": "HEAD"], ["body": ""], ["bodyBase64": ""],
      ["responseType": "base64"], ["allowChallenge": true], ["allowConfirmation": true],
      ["allowDocument": true], ["syncVerifiedSession": false], ["foregroundRecovery": true],
      ["redirect": "follow"], ["headers": ["accept": "application/not-text/html"]],
      ["hasSiteHeaders": true], ["mediaSession": "demo"], ["documentDomains": ["supjav.com"]],
      ["origin": "https://example.org/"], ["url": weekly + "#demo"], ["resetContext": true]
    ]
    for change in invalid {
      XCTAssertNil(VerifiedSiteSession.Read(source: "supjav", input: input.merging(change) { _, new in new }))
    }
    let day = weekly.replacingOccurrences(of: "week", with: "day")
    XCTAssertNil(VerifiedSiteSession.store(source: "supjav", input: input.merging(["url": day]) { _, v in v }))
    XCTAssertNil(VerifiedSiteSession.store(source: "other", input: input))
    XCTAssertNil(VerifiedSiteSession.takePlayback(source: "supjav", input: input))
    XCTAssertTrue(VerifiedSiteSession.store(source: "supjav", input: input) === view.configuration.websiteDataStore)
    XCTAssertNil(VerifiedSiteSession.store(source: "supjav", input: input))
  }

  func testPublicWorkRoutesNeverAcceptOtherOriginsOrUnrelatedRequests() throws {
    let works = [
      ("hanime1","https://hanime1.me/watch?v=42","42"),
      ("jable","https://jable.tv/videos/demo-42/","demo-42"),
      ("missav","https://missav.ai/cn/demo-42","demo-42"),
      ("iwara","https://api.iwara.tv/video/DEMO0042","DEMO0042"),
      ("spankbang","https://spankbang.com/abc/video/public+demo","abc/public+demo"),
      ("hentaihaven","https://hentaihaven.xxx/watch/demo-42/","demo-42"),
      ("koreanbj_recording","https://ww1.koreanbj.club/video/%ED%95%9C-demo/","%ED%95%9C-demo"),
      ("porn91","https://91porn.com/view_video.php?viewkey=demo01","demo01"),
      ("literotica_audio","https://www.literotica.com/s/demo-42","demo-42")
    ]
    for (source,address,id) in works {
      let host = try XCTUnwrap(URL(string: address)?.host)
      XCTAssertEqual(VerifiedDetail(source: source, address: address)?.work, id)
      XCTAssertNil(VerifiedDetail(source: "unrelated", address: address))
      for url in [address + "#demo", address + (address.contains("?") ? "&" : "?") + "extra=1",
                  address.replacingOccurrences(of: host, with: host + ".example.org")] {
        XCTAssertNil(VerifiedDetail(source: source, address: url))
      }
      let request: [String: Any] = ["browserPartition": String(repeating: "a", count: 64),
        "url": address, "origin": "https://\(host)/", "method": "GET", "playbackWork": id]
      XCTAssertNotNil(VerifiedSiteSession.Read(source: source, input: request))
      XCTAssertNil(VerifiedSiteSession.Read(source: source, input: request.merging(["playbackWork": "other"]) { _, v in v }))
    }
    XCTAssertNil(VerifiedDetail(source: "iwara", address: "https://www.iwara.tv/video/DEMO0042"))
    XCTAssertNil(VerifiedDetail(source: "koreanbj_recording", address: "https://ww1.koreanbj.club/video/a%252Fb/"))
    XCTAssertNil(VerifiedListing(source: "hanime1", address: "https://hanime1.me/search?sort=x&sort=y"))
    XCTAssertNil(VerifiedListing(source: "jable", address: "https://jable.tv/hot/?sort_by=unknown"))
  }

  @MainActor func testOnlyPublicMediaFieldsLeaveTheSelectedWork() async throws {
    let url = "https://jable.tv/videos/demo-42/"
    let page = try XCTUnwrap(VerifiedDetail(source: "jable", address: url))
    let body = """
      <div class="video-info"><h4>Demo &amp; Title</h4>
      <div class="tags"><a href="/tags/demo/?discard=1">Demo</a></div>
      <div class="desc"><textarea>discard</textarea></div></div>
      <form><script type="text/plain">hlsUrl='https://example.org/discard.m3u8'</script></form>
      <script type="text/plain">var hlsUrl='https://example.org/a.m3u8?session=discard'</script>
      <script type="text/plain">var hlsUrl='https://example.org/demo.m3u8'; var privateInfo='discard'</script>
      """
    let view = try await document(body, at: url)
    let result = try await page.capture(in: view)
    let snapshot = try XCTUnwrap(result)
    XCTAssertFalse(snapshot.html.contains("discard"))
    XCTAssertFalse(snapshot.html.contains("m3u8"))
    XCTAssertTrue(snapshot.html.contains("Demo &amp; Title"))
    XCTAssertEqual(snapshot.playback, "hlsUrl = 'https://example.org/demo.m3u8'")
    let pending = try await document(body + "<form id='challenge-form'></form>", at: url)
    let blocked = try await page.capture(in: pending)
    XCTAssertNil(blocked)
  }
}
