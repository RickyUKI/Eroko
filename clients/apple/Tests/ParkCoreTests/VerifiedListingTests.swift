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

  @MainActor private func document(_ body: String, at address: String? = nil, mimeType: String = "text/html", headHTML: String = "") async throws -> WKWebView {
    #if os(macOS)
    _ = NSApplication.shared
    #endif
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
    let url = try XCTUnwrap(URL(string: address ?? weekly))
    let head = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'">"#
    if mimeType == "text/html" {
      view.loadHTMLString("<!doctype html><head>" + head + headHTML + "</head><body>" + body + "</body>", baseURL: url)
    } else {
      view.load(Data(body.utf8), mimeType: mimeType, characterEncodingName: "utf-8", baseURL: url)
    }
    // A cold simulator can take several seconds just to launch WebContent.
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
      if !view.isLoading, view.url == url { return view }
    }
    throw URLError(.timedOut)
  }

  private let home91 = "https://91porn.com/"
  private let account91 = """
    <div>测试 <a href="/mail.php">(0)</a> <a href="/logout.php">退 出</a></div>
    <div>保护未成年人（18岁以下）</div>
    <section>最后登录本站时间 <a href="/devices.php">账号在其它设备登录情况</a>
    <p>您已经有 <b>0</b> 新消息</p></section>
    """

  @MainActor func test91AccountIsConfirmedInTheLoginWindowOnly() async throws {
    let page = try await document(account91 + """
      <div hidden><input type="password"><div class="cf-turnstile">Hidden</div></div>
      \(String(repeating: "<br>", count: 350))<div class="cf-turnstile">Footer widget</div>
      """, at: home91 + "index.php?lang=zh")
    let result = try await SiteWindowCookies.inspectDocument(in: page, loginSource: "porn91")
    XCTAssertEqual(result.state, .ready)
    XCTAssertTrue(result.signedIn)
    XCTAssertEqual(result.name, "测试")
    let ordinary = try await SiteWindowCookies.verificationState(in: page)
    XCTAssertEqual(ordinary, .pending)
    let other = try await SiteWindowCookies.inspectDocument(in: page, loginSource: "pixiv")
    XCTAssertEqual(other.state, .pending)
    XCTAssertFalse(other.signedIn)
    XCTAssertEqual(other.name, "")
  }

  @MainActor func test91DisplayNameOnlyComesFromVerifiedAccountUI() async throws {
    let unnamed = account91.replacingOccurrences(of: "测试", with: "")
    for (body, expected) in [
      (unnamed + "<h3>欢迎, Sample_9</h3><article><h3>欢迎, Other</h3></article>", "Sample_9"),
      (unnamed + "<div>欢迎, Sample_9</div><div>用户状态：正常</div><div>欢迎, Other</div>", "Sample_9"),
      (account91 + "<div class='panel-heading'>欢迎, Other</div>", ""),
      (unnamed + "<h4>欢迎, 192.0.2.1</h4>", ""),
      (unnamed + "<h4 hidden>欢迎, Hidden</h4>", ""),
      (unnamed + "<p>欢迎, Example</p>", "")
    ] {
      let page = try await document(body, at: home91)
      let result = try await SiteWindowCookies.inspectDocument(in: page, loginSource: "porn91")
      XCTAssertTrue(result.signedIn)
      XCTAssertEqual(result.name, expected)
    }
  }

  @MainActor func test91AccountProofRejectsGuestContentAndWrongOrigin() async throws {
    for (address, body) in [
      (home91 + "view_video.php", account91),
      ("https://91porn.com.example.org/", account91),
      (home91, "<a href='/login.php'>登录</a>" + account91),
      (home91, "<div hidden>" + account91 + "</div>Guest"),
      (home91, "<article>" + account91 + "</article>"),
      (home91, "<a href='/logout.php'>退出</a>"),
      (home91, "<p>请确认您已满18岁</p>" + account91),
      (home91, account91.replacingOccurrences(of: "/logout.php", with: "https://example.org/logout.php"))
    ] {
      let page = try await document(body, at: address)
      let result = try await SiteWindowCookies.inspectDocument(in: page, loginSource: "porn91")
      XCTAssertFalse(result.signedIn, address)
      XCTAssertEqual(result.name, "")
    }
  }

  @MainActor func test91RealGateAlwaysTakesPrecedenceOverAccount() async throws {
    for (html, expected) in [
      ("<div class='cf-turnstile'>Verify</div>", SiteVerificationState.pending),
      (String(repeating: "<br>", count: 350) + "<form id='challenge-form'>Verify</form>", .pending),
      ("<input type='password'>", .login),
      ("<div id='cf-error-details'>Error</div>", .unavailable)
    ] {
      let page = try await document(html + account91, at: home91)
      let result = try await SiteWindowCookies.inspectDocument(in: page, loginSource: "porn91")
      XCTAssertEqual(result.state, expected)
      XCTAssertFalse(result.signedIn)
    }
  }

  private let postsURL = "https://konachan.com/post.json?tags=order%3Aid_desc&limit=20&page=1"

  func testPostHandoffIsLimitedToThePluginsPublicRequests() throws {
    XCTAssertNil(VerifiedPostResponse(source: "other", address: postsURL))
    XCTAssertNil(VerifiedListing(source: "konachan", address: postsURL))
    let category = "https://konachan.com/post.json?tags=scenic%20order%3Aid_desc&limit=20&page=2"
    let request = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: category))
    XCTAssertNil(request.work)
    for address in [
      postsURL + "&page=2", postsURL + "&user=demo", postsURL + "#fragment",
      postsURL.replacingOccurrences(of: "konachan.com", with: "konachan.com.example.org"),
      postsURL.replacingOccurrences(of: "post.json", with: "tag.json"),
      postsURL.replacingOccurrences(of: "page=1", with: "page=0"),
      postsURL.replacingOccurrences(of: "limit=20", with: "limit=1"),
      "https://konachan.com/post.json?tags=id%3A42%20other&limit=1"
    ] {
      XCTAssertNil(VerifiedPostResponse(source: "konachan", address: address), address)
    }
  }

  @MainActor func testCompletedPostJSONProjectsOnlyPublicListAndImageFields() async throws {
    let body = #"""
      [{"id":42,"tags":"sky scenic","rating":"s","created_at":1700000000,"score":-1,"status":"pending",
        "preview_url":"https://konachan.com/data/preview/demo.jpg","preview_width":150,"preview_height":92,
        "file_url":"https://konachan.com/image/42/demo%20sky.png","width":2400,"height":1600,
        "source":"discard","author":"discard","creator_id":123,"sample_url":"https://invalid.example/sample/discard",
        "jpeg_url":"https://konachan.com/jpeg/demo.jpg?private=discard"},
       {"id":41,"status":"deleted","tags":"discard"}]
      """#
    let view = try await document(body, at: postsURL, mimeType: "application/json")
    let page = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: postsURL))
    let captured = try await page.capture(in: view)
    let result = try XCTUnwrap(captured)
    XCTAssertFalse(result.contains("discard"))
    XCTAssertFalse(result.contains("creator_id"))
    let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]])
    XCTAssertEqual(rows.compactMap { $0["id"] as? Int }, [42, 41])
    XCTAssertEqual(rows[0]["file_url"] as? String, "https://konachan.com/image/42/demo%20sky.png")
    XCTAssertEqual(rows[0]["score"] as? Int, -1)
    XCTAssertEqual(rows[0]["preview_height"] as? Int, 92)
    XCTAssertEqual(rows[1]["status"] as? String, "deleted")
    let next = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: String(postsURL.dropLast()) + "2"))
    let mismatched = try await next.capture(in: view)
    XCTAssertNil(mismatched)
  }

  @MainActor func testChartHandoffAcceptsFortyPostsOnlyForTheRequestedChart() async throws {
    let day = "https://konachan.com/post/popular_by_day.json"
    let week = "https://konachan.com/post/popular_by_week.json"
    let chart = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: day))
    let input = (1...41).map { id in
      #"{"id":\#(id),"tags":"sky","rating":"s","preview_url":"/data/preview/\#(id).jpg"}"#
    }
    func body(_ count: Int) -> String { "[" + input.prefix(count).joined(separator: ",") + "]" }
    let full = try await document(body(40), at: day, mimeType: "application/javascript")
    let captured = try await chart.capture(in: full)
    let result = try XCTUnwrap(captured)
    let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]])
    XCTAssertEqual(rows.compactMap { $0["id"] as? Int }, Array(1...40))
    let other = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: week))
    let mismatched = try await other.capture(in: full)
    XCTAssertNil(mismatched)
    for (url, count) in [(day, 41), (postsURL, 21)] {
      let view = try await document(body(count), at: url, mimeType: "application/json")
      let request = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: url))
      let oversized = try await request.capture(in: view)
      XCTAssertNil(oversized)
    }
  }

  @MainActor func testMixedPostPageKeepsOrderAndOnlyMinimalPaginationPlaceholders() async throws {
    let input: [[String: Any]] = (0..<20).map { index in
      let id = 150 - index
      var post: [String: Any] = [
        "id": id, "tags": "sky", "rating": "q", "status": "pending",
        "preview_url": "https://konachan.com/data/preview/\(id).jpg"
      ]
      switch index {
      case 2: post.removeValue(forKey: "rating")
      case 7: post.removeValue(forKey: "preview_url")
      case 13: post["private"] = true
      case 18: post["status"] = "deleted"
      default: break
      }
      return post
    }
    let body = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
    let view = try await document(body, at: postsURL, mimeType: "application/json")
    let page = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: postsURL))
    let captured = try await page.capture(in: view)
    let result = try XCTUnwrap(captured)
    let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]])
    XCTAssertEqual(rows.count, 20)
    XCTAssertEqual(rows.compactMap { $0["id"] as? Int }, Array((131...150).reversed()))
    for (index, row) in rows.prefix(input.count).enumerated() {
      if [2, 7, 13, 18].contains(index) {
        XCTAssertEqual(Set(row.keys), ["id", "status"])
        XCTAssertEqual(row["status"] as? String, "deleted")
      } else {
        XCTAssertEqual(row["preview_url"] as? String, input[index]["preview_url"] as? String)
        XCTAssertEqual(row["rating"] as? String, "q")
      }
    }
  }

  @MainActor func testPostListAcceptsBOMAndPlainText() async throws {
    let page = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: postsURL))
    let body = #"[{"id":42,"tags":"sky","rating":"s","file_url":"/image/42/demo.png"}]"#
    for (prefix, mime) in [("\u{FEFF}", "application/json"), ("", "text/plain"),
                           ("", "application/javascript"), ("", "text/javascript")] {
      let view = try await document(prefix + body, at: postsURL, mimeType: mime)
      let captured = try await page.capture(in: view)
      let result = try XCTUnwrap(captured, mime)
      let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]])
      XCTAssertEqual(rows.compactMap { $0["id"] as? Int }, [42], mime)
      XCTAssertEqual(rows.first?["file_url"] as? String, "https://konachan.com/image/42/demo.png", mime)
    }
  }

  @MainActor func testPostListDistinguishesEmptyFromEntirelyInvalidOrPrivate() async throws {
    let page = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: postsURL))
    for body in [
      #"[{"id":42,"tags":"sky","rating":"s"},{"id":41,"tags":"sea","file_url":"/image/41/demo.png"}]"#,
      #"[{"id":42,"tags":"sky","rating":"s","file_url":"/image/42/demo.png","private":true}]"#
    ] {
      let view = try await document(body, at: postsURL, mimeType: "application/json")
      let captured = try await page.capture(in: view)
      XCTAssertNil(captured, body)
    }
    let empty = try await document("[]", at: postsURL, mimeType: "application/json")
    let captured = try await page.capture(in: empty)
    XCTAssertEqual(captured, "[]")
  }

  @MainActor func testPostHandoffRejectsHTMLAndWrongWorkAndAcceptsEmptyJSON() async throws {
    let address = "https://konachan.com/post.json?tags=id%3A42&limit=1"
    let detail = try XCTUnwrap(VerifiedPostResponse(source: "konachan", address: address))
    XCTAssertEqual(detail.work, "42")
    let row = #"[{"id":42,"tags":"sky","rating":"s","file_url":"/image/42/demo.png"}]"#
    for (body, mime, valid) in [
      (row, "application/json", true), ("[]", "text/plain", true),
      (row.replacingOccurrences(of: "42", with: "43"), "application/json", false),
      ("callback(" + row + ")", "application/javascript", false),
      ("window.data = " + row, "text/javascript", false),
      ("<pre>" + row + "</pre>", "text/html", false), ("{", "application/json", false),
      (#"{"message":"login"}"#, "application/json", false)
    ] {
      let view = try await document(body, at: address, mimeType: mime)
      let result = try await detail.capture(in: view)
      XCTAssertEqual(result != nil, valid, mime)
    }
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
    VerifiedSiteSession.discardPreLoginSession(source: "porn91")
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

    VerifiedSiteSession.remember(session: grant, in: view, source: "supjav", address: workURL, detail: detail)
    VerifiedSiteSession.discardPreLoginSession(source: "supjav")
    XCTAssertNil(VerifiedSiteSession.store(source: "supjav", input: input))
    XCTAssertNil(VerifiedSiteSession.takePlayback(source: "supjav", input: input))
    VerifiedSiteSession.remember(session: grant, in: view, source: "supjav", address: workURL, detail: detail)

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

  @MainActor func test91DetailWithoutPosterKeepsOnlyThisPlayersSource() async throws {
    let url = "https://91porn.com/view_video.php?viewkey=demo01"
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: url))
    let body = """
      <aside><video poster="/wrong.jpg"><source src="https://example.org/wrong.mp4"></video></aside>
      <div id="videodetails"><h2>Demo</h2><video src="https://example.org/right.mp4"></video></div>
      """
    let view = try await document(body, at: url)
    let result = try await page.capture(in: view)
    let detail = try XCTUnwrap(result)
    XCTAssertTrue(detail.html.contains("<h4>Demo</h4>"))
    XCTAssertFalse(detail.html.contains("wrong"))
    XCTAssertFalse(detail.html.contains("mp4"))
    let choices = try XCTUnwrap(detail.playback?.removingPercentEncoding)
    XCTAssertTrue(choices.contains("right.mp4"))
    XCTAssertFalse(choices.contains("wrong.mp4"))
    let unrelated = try await document("<video src='https://example.org/wrong.mp4'></video>", at: url)
    let ignored = try await page.capture(in: unrelated)
    XCTAssertNil(ignored)
  }

  @MainActor func test91RenderedPlayerAndPublicTitleFallbacks() async throws {
    let url = "https://91porn.com/view_video.php?viewkey=demo01"
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: url))
    let preview = """
      <aside><video src="/wrong.mp4"></video></aside>
      <div class="thumbnail"><video id="player" src="/wrong.mp4"></video></div>
      <div aria-hidden="true"><video id="vid" src="/wrong.mp4"></video></div>
      <main><h1 hidden>wrong</h1><form><h1>wrong</h1></form></main>
      """
    for (markup, title) in [
      ("<main><h1>Heading</h1><div id='vid'><video id='vid_html5_api'><source src='/right.mp4'></video></div></main>", "Heading"),
      ("<video id='player_html5_api' src='/right.mp4'></video>", "Page"),
      ("<div class='video-js'><video src='/right.mp4'></video></div><div id='videodetails'><h4>Mobile</h4></div>", "Mobile"),
      ("<video src='/right.mp4'></video>", "OpenGraph")
    ] {
      let head = title == "OpenGraph" ? #"<meta property="og:title" content="OpenGraph">"# : "<title>Page</title>"
      let view = try await document(preview + markup, at: url, headHTML: head)
      let result = try await page.capture(in: view)
      let detail = try XCTUnwrap(result)
      XCTAssertTrue(detail.html.contains("<h4>\(title)</h4>"))
      XCTAssertFalse(detail.html.contains("wrong"))
      XCTAssertFalse(detail.html.contains("mp4"))
      let choice = try XCTUnwrap(detail.playback?.removingPercentEncoding)
      XCTAssertTrue(choice.contains("right.mp4"))
      XCTAssertFalse(choice.contains("wrong"))
    }
  }

  @MainActor func test91NoTitleFallbackForUnrelatedOrAmbiguousPlayers() async throws {
    let url = "https://91porn.com/view_video.php?viewkey=demo01"
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: url))
    for markup in [
      "<div class='related'><video id='vid' src='/wrong.mp4'></video></div>",
      "<div hidden><video id='player_html5_api' src='/wrong.mp4'></video></div>",
      "<video id='vid' src='/first.mp4'></video><video id='player' src='/second.mp4'></video>",
      "<main><h1>Demo</h1><video></video></main>",
      "<main><h1>Demo</h1><video src='/wrong.mp4'></video><video src='/other.mp4'></video></main>",
      "<main><h1 hidden>Hidden</h1><video src='/wrong.mp4'></video></main>",
      "<video src='/wrong.mp4'></video>"
    ] {
      let view = try await document("<main><h1>Unrelated</h1></main>" + markup, at: url, headHTML: "<title>Unrelated</title>")
      let result = try await page.capture(in: view)
      XCTAssertNil(result)
    }
  }

  @MainActor func test91WaitsForTheWorkInsteadOfHiddenGatesOrPreviews() async throws {
    let url = "https://91porn.com/view_video.php?viewkey=demo01"
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: url))
    let decoys = """
      <div id="inactive-login"><form><input type="password"></form>
        <div role="alert">请先登录后观看</div></div>
      <div hidden class="alert">已达到今日观看上限</div>
      <aside><video id="vid" src="/wrong.mp4"></video></aside>
      <section class="related-videos"><h1>wrong</h1><video id="player" src="/wrong.mp4"></video></section>
      <div class="ads"><video src="/wrong.mp4"></video></div>
      """
    let view = try await document(decoys, at: url)
    // The fixture's default-src 'none' blocks inline style attributes.
    // Hide the login panel via the DOM without weakening the test CSP.
    let ready = """
      const panel = document.getElementById('inactive-login');
      panel.style.display = 'none';
      if (getComputedStyle(panel).display !== 'none') throw Error('Login fixture is visible');
      return \(VerifiedVideoPage.ready91);
      """
    let before = try await view.callAsyncJavaScript(ready, arguments: [:], in: nil, contentWorld: .defaultClient)
    XCTAssertEqual(before as? Bool, false)
    let empty = try await page.capture(in: view)
    XCTAssertNil(empty)
    for (start, end) in [("<main>", "</main>"), ("<section role='main'>", "</section>")] {
      let body = start + "<h1>Demo</h1><video><source src='/right.mp4'></video>" + end
      let work = try await document(decoys + body, at: url)
      let after = try await work.callAsyncJavaScript(ready, arguments: [:], in: nil, contentWorld: .defaultClient)
      XCTAssertEqual(after as? Bool, true)
      let captured = try await page.capture(in: work)
      let detail = try XCTUnwrap(captured)
      XCTAssertTrue(detail.html.contains("<h4>Demo</h4>"))
      XCTAssertFalse(detail.html.contains("wrong"))
      XCTAssertFalse(detail.html.contains("mp4"))
      XCTAssertTrue(detail.playback?.removingPercentEncoding?.contains("right.mp4") == true)
    }
  }

  @MainActor func test91VisibleAccessWarningsBlockManualDetails() async throws {
    let url = "https://91porn.com/view_video.php?viewkey=demo01"
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: url))
    for notice in ["<input type='password'>", "<div role='alert'>请先登录后观看</div>",
                   "<div class='alert'>您已达到今日观看上限</div>", "<p>您已达到今日观看上限</p>",
                   "<form id='challenge-form'></form>"] {
      let view = try await document("<main><h1>Demo</h1>\(notice)<video src='/wrong.mp4'></video></main>", at: url)
      let result = try await page.capture(in: view)
      XCTAssertNil(result)
      let choice = try await page.captureChoices(in: view)
      XCTAssertNil(choice)
    }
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
