import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class VerifiedShortVideoTests: XCTestCase {
  private let tik = "https://tik.porn/"
  private let av = "https://123av.com/cn/"

  func testOnlyPublicReadsAreEligible() {
    for path in ["", "?s=demo", "?s=a%20b&page=2", "video/42"] {
      XCTAssertNotNil(VerifiedListing(source: "tikporn", address: tik + path))
    }
    for path in ["hot", "new?page=3", "recent", "actresses/demo", "genres/demo?page=12",
                 "tags/%E4%B8%AD%E6%96%87", "search?keyword=a+b&sort=release_date&page=2"] {
      XCTAssertNotNil(VerifiedListing(source: "av123", address: av + path))
    }
    for url in ["https://123av.com/cn", "https://rec2.123av.com/items", av + "hot?token=demo",
                av + "hot#page", av + "hot?page=2&page=3", av + "genres/foo%2Flogin", av + "tags/../edit",
                av + "search?keyword=demo&sort=other", av + "search?keyword=demo&sort=hot&key=discard"] {
      XCTAssertNil(VerifiedListing(source: "av123", address: url))
    }
    for path in ["?s=demo&s=discard", "?page=1", "video/0", "video/042", "video/42?token=discard",
                 "video/42\n", "video/9999999999999", "login"] {
      XCTAssertNil(VerifiedListing(source: "tikporn", address: tik + path))
      XCTAssertNil(VerifiedDetail(source: "tikporn", address: tik + path))
    }
    XCTAssertEqual(VerifiedDetail(source: "tikporn", address: tik + "video/42")?.work, "42")
    XCTAssertEqual(VerifiedDetail(source: "av123", address: av + "v/demo-42")?.work, "demo-42")
    for url in [av + "v/demo-42?x", av + "v/demo-42#x", av + "v/ABC", av + "v/a", av + "v/demo-42/",
                "https://123av.com.example.org/cn/v/demo-42", "https://user@123av.com/cn/v/demo-42"] {
      XCTAssertNil(VerifiedDetail(source: "av123", address: url))
    }
    XCTAssertNil(VerifiedDetail(source: "av123", address: tik + "video/42"))
  }

  @MainActor private func view(_ body: String, at address: String) async throws -> WKWebView {
    #if os(macOS)
    _ = NSApplication.shared
    #endif
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
    let base = try XCTUnwrap(URL(string: address))
    let policy = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'">"#
    view.loadHTMLString("<!doctype html><head>" + policy + "</head><body>" + body + "</body>", baseURL: base)
    let limit = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(50))
      if !view.isLoading, view.url == base { return view }
    }
    throw URLError(.timedOut)
  }

  private func data(_ props: String) -> String {
    """
    <script type="application/json" id="__NEXT_DATA__">
    {"props":{"pageProps":\(props),"user":"discard"},"token":"discard"}</script>
    """
  }

  @MainActor func testRankingHasOnlyPublicOutgoingLinksAndExactNextPage() async throws {
    let url = "https://www.ixxx.com/rating"
    let page = try XCTUnwrap(VerifiedListing(source: "ixxx", address: url))
    XCTAssertNotNil(VerifiedListing(source: "ixxx", address: url + "?page=2"))
    for suffix in ["/", "?page=01", "?page=2&key=discard", "?page=2#fragment", "?id=42"] {
      XCTAssertNil(VerifiedListing(source: "ixxx", address: url + suffix))
    }
    let target = "https://www.eporner.com/video-42/demo/"
    XCTAssertNil(VerifiedDetail(source: "ixxx", address: target))
    XCTAssertNil(VerifiedListing(source: "ixxx", address: target))
    func out(_ destination: String) -> String {
      let value = Data(destination.utf8).base64EncodedString()
      return "/out/?l=" + (value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }
    let body = """
      <div class="card"><a class="item-link" href="\(out(target))" title="Demo &amp; Title">
      <img data-src="/images/42.jpg"><span class="badge">1:20</span></a>
      <span class="badge">Trailer</span></div>
      <a class="item-link" href="\(out("https://user:pass@www.eporner.com/video-1/"))" title="discard"></a>
      <a class="item-link" href="\(out(target + "?token=abc"))" title="discard"></a>
      <a class="item-link" href="\(out("https://example.org/video-1/"))" title="discard"></a>
      <a class="item-link" href="\(out(target))&amp;key=bad" title="discard"></a>
      <a class="item-link" href="https://example.org\(out(target))" title="discard"></a>
      <form><a class="item-link" href="\(out(target))" title="discard"></a></form>
      <a href="?page=2">2</a><a href="/rating?page=3">3</a>
      """
    let result = try await page.capture(in: view(body, at: url))
    let html = try XCTUnwrap(result)
    XCTAssertTrue(html.contains(out(target)))
    XCTAssertTrue(html.contains("Demo &amp; Title"))
    XCTAssertTrue(html.contains("Preview"))
    XCTAssertTrue(html.contains("/rating?page=2"))
    XCTAssertFalse(html.contains("discard"))
    XCTAssertFalse(html.contains("page=3"))
    let next = try XCTUnwrap(VerifiedListing(source: "ixxx", address: url + "?page=2"))
    let nextResult = try await next.capture(in: view(body, at: url + "?page=2"))
    XCTAssertTrue(nextResult?.contains("/rating?page=3") == true)
    for gate in ["<dialog id='splash-page' open></dialog>", "<dialog id='age-verification' open></dialog>",
                 "<div id='age-verification'></div>"] {
      let blocked = try await page.capture(in: view(gate + body, at: url))
      XCTAssertNil(blocked)
    }
  }

  @MainActor func testTikListAndSearchOnlyExposePublicRows() async throws {
    let rows = #"[{"video_id":42,"texts":{"title":"Demo"},"poster_url":"https://image-cdn.tik.porn/42.jpg","secret":"discard","source":{"src":"https://cdn.tik.porn/discard.mp4"}}]"#
    let body = data(#"{"videos":{"data":\#(rows)},"initialRelatedVideos":{"data":[]},"session":"discard"}"#)
    let home = try XCTUnwrap(VerifiedListing(source: "tikporn", address: tik))
    let result = try await home.capture(in: view(body, at: tik))
    let html = try XCTUnwrap(result)
    XCTAssertTrue(html.contains("42.jpg"))
    XCTAssertTrue(html.contains("Demo"))
    XCTAssertFalse(html.contains("discard"))
    XCTAssertFalse(html.contains("<script"))
    let url = tik + "?s=demo&page=2"
    let search = try XCTUnwrap(VerifiedListing(source: "tikporn", address: url))
    let response = data(#"{"initialVideoResults":{"data":\#(rows),"pagination":{"page":2,"hasMore":true,"totalPages":3,"user":"discard"}}}"#)
    let page = try await search.capture(in: view(response, at: url))
    XCTAssertTrue(page?.contains(#""hasMore":true"#) == true)
    XCTAssertFalse(page?.contains("discard") == true)
    let wrong = try await search.capture(in: view(response.replacingOccurrences(of: #""page":2"#, with: #""page":3"#), at: url))
    XCTAssertNil(wrong)
  }

  @MainActor func testTikCursorDetailAndMovieStaySeparate() async throws {
    let url = tik + "video/42"
    let body = data("""
      {"firstVideo":{"id":42,"metadata":{"title":"Demo <title>","account":"discard"},
        "source":{"src":"https://cdn.tik.porn/42.mp4","password":"discard"},
        "sources":[{"src":"file:///discard.mp4"},{"src":"https://example.org/discard.m3u8"}],
        "tags":[{"name":"Tag","private":"discard"}]},
      "initialRelatedVideos":{"data":[{"id":43,"action_name":"Related"}]}}
      """)
    let document = try await view(body, at: url)
    let listing = try XCTUnwrap(VerifiedListing(source: "tikporn", address: url))
    let cursor = try await listing.capture(in: document)
    XCTAssertTrue(cursor?.contains("Related") == true)
    XCTAssertFalse(cursor?.contains("firstVideo") == true)
    let page = try XCTUnwrap(VerifiedDetail(source: "tikporn", address: url))
    let result = try await page.capture(in: document)
    let detail = try XCTUnwrap(result)
    XCTAssertTrue(detail.html.contains("Demo"))
    XCTAssertFalse(detail.html.contains("<title>"))
    XCTAssertFalse(detail.html.contains("Related"))
    XCTAssertFalse(detail.html.contains("discard"))
    XCTAssertFalse(detail.html.contains(".mp4"))
    let playback = try XCTUnwrap(detail.playback)
    XCTAssertTrue(playback.contains("42.mp4"))
    XCTAssertFalse(playback.contains("discard"))
    XCTAssertFalse(playback.contains("Demo"))
    let choices = try await page.captureChoices(in: document)
    XCTAssertEqual(choices, playback)
    let mismatch = try await page.capture(in: view(body.replacingOccurrences(of: #""id":42"#, with: #""id":99"#), at: url))
    XCTAssertNil(mismatch)
  }

  @MainActor func testAVCardsHaveNoRecommendationSettings() async throws {
    let url = av + "hot"
    let page = try XCTUnwrap(VerifiedListing(source: "av123", address: url))
    let body = """
    <div x-data="recSections(discard)"></div>
    <div class="card"><h3 class="card__title"><a href="/cn/v/demo-42">Demo &amp; title</a></h3>
      <img class="card__img" data-src="https://icdn.123av.me/cover.jpg?discard=1"></div>
    <div class="card"><h3 class="card__title"><a href="https://example.org/cn/v/other">discard</a></h3></div>
    <a href="?page=3">discard</a>
    """
    let result = try await page.capture(in: view(body, at: url))
    let html = try XCTUnwrap(result)
    XCTAssertTrue(html.contains("/cn/v/demo-42"))
    XCTAssertTrue(html.contains("Demo &amp; title"))
    XCTAssertTrue(html.contains("cover.jpg"))
    XCTAssertTrue(html.contains("?page=3"))
    XCTAssertFalse(html.contains("discard"))
    XCTAssertFalse(html.contains("x-data"))
  }

  @MainActor func testAVEpisodeIsStrictAndInert() async throws {
    let url = av + "v/demo-42"
    let page = try XCTUnwrap(VerifiedDetail(source: "av123", address: url))
    let body = """
      <h1>Demo &amp; title</h1>
      <div class="watch__main" x-data="player(JSON.parse('[{&quot;url&quot;:&quot;https://sadie-shop.site/e/demo_42?poster=https%3A%2F%2Ficdn.123av.me%2Fcover.jpg&amp;key=discard&quot;,&quot;session&quot;:&quot;discard&quot;}]'),discard)"></div>
      <div x-data="recommendation(discard)"></div>
      """
    let document = try await view(body, at: url)
    let result = try await page.capture(in: document)
    let detail = try XCTUnwrap(result)
    XCTAssertTrue(detail.html.contains("Demo &amp; title"))
    XCTAssertTrue(detail.html.contains("cover.jpg"))
    XCTAssertFalse(detail.html.contains("discard"))
    let choices = try await page.captureChoices(in: document)
    XCTAssertEqual(choices, detail.playback)
    XCTAssertTrue(choices?.contains("https://sadie-shop.site/e/demo_42") == true)
    XCTAssertFalse(choices?.contains("poster") == true)
    XCTAssertFalse(choices?.contains("discard") == true)
    let wrong = try await page.capture(in: view(body.replacingOccurrences(of: "sadie-shop.site", with: "example.org"), at: url))
    XCTAssertNil(wrong)
    let blocked = try await page.capture(in: view(body + "<div id='cf-error-details'></div>", at: url))
    XCTAssertNil(blocked)
  }
}
