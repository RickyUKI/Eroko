import Foundation
import XCTest
@testable import ParkCore

final class DiscoveryTests: XCTestCase {
  private func selection(_ manifest: String, from key: String = "popular") throws -> DiscoveryFeedSelection? {
    try SiteBrowseOptions(manifest: manifest, locale: "en").discoverySelection(defaultKey: key)
  }

  func testUploadsTakePriorityOverReleaseDate() throws {
    let manifest = """
      {"key":"hanime1","feeds":[
        {"key":"latest","label":"最新上市"},
        {"key":"ranking","label":"排行榜"},
        {"key":"uploads","label":"最新上传"}
      ]}
      """
    XCTAssertEqual(try selection(manifest, from: "ranking")?.key, "uploads")
    XCTAssertNil(try selection(manifest, from: "uploads"))
    XCTAssertNil(try selection(manifest, from: "absent"))
  }

  func testRecentUpdatesBeatNewReleasesAndKeepFeedDefaults() throws {
    let manifest = """
      {"key":"av123","feeds":[
        {"key":"recommended","options":[{"key":"period","default":"weekly"}]},
        {"key":"new","label":"最新上市"},
        {"key":"recent","label":"最近更新","options":[
          {"key":"language","default":"zh"},{"key":"enabled","default":false},
          {"key":"range","default":[1,3]},{"key":"count","default":0}
        ]}
      ]}
      """
    let feed = try XCTUnwrap(selection(manifest, from: "recommended"))
    XCTAssertEqual(feed.key, "recent")
    XCTAssertEqual(feed.values, [
      "language": .text("zh"), "enabled": .flag(false),
      "range": .list([.number(1), .number(3)]), "count": .number(0)
    ])
  }

  func testStaticSortKeepsRatingAndDoesNotMutateManifestDefaults() throws {
    let manifest = """
      {"key":"yandere","feeds":[{"key":"popular","options":[
        {"key":"rating","default":"safe"},
        {"key":"sort","default":"score","values":[
          {"value":"score","label":"评分"},{"value":"date","label":"最新"}
        ]}
      ]}]}
      """
    let options = try SiteBrowseOptions(manifest: manifest, locale: "ja")
    let feed = try XCTUnwrap(options.discoverySelection(defaultKey: "popular"))
    XCTAssertEqual(feed.key, "popular")
    XCTAssertEqual(feed.values, ["rating": .text("safe"), "sort": .text("date")])
    XCTAssertEqual(SiteBrowseOptions.defaults(options.feeds[0].options ?? [])["sort"], .text("score"))
  }

  func testPreservesCurrentEntryForInapplicableFeeds() throws {
    for manifest in [
      #"{"feeds":[]}"#,
      #"{"feeds":[{"key":"popular"},{"key":"new","label":"最新上市"}]}"#,
      #"{"metadataOnly":true,"feeds":[{"key":"popular"},{"key":"latest"}]}"#,
      #"{"rankingOnly":true,"feeds":[{"key":"popular"},{"key":"latest"}]}"#,
      #"{"anonymousDefaultFeed":"popular","feeds":[{"key":"popular"},{"key":"uploads"}]}"#,
      #"{"feeds":[{"key":"popular"}],"searchFilters":[{"key":"sort","values":[{"value":"date","label":"最新"}]}]}"#,
      #"{"feeds":[{"key":"popular"},{"key":"category","options":[{"key":"sort","values":[{"value":"new","label":"最新"}]}]}]}"#
    ] {
      XCTAssertNil(try selection(manifest), manifest)
    }
  }

  func testDoesNotOverrideUnusableOrAlreadySelectedSort() throws {
    for property in [
      #""dynamic":true"#, #""secret":true"#, #""keywordDependent":true"#,
      #""type":"password""#, #""dependsOn":["category"]"#, #""default":"latest""#
    ] {
      let manifest = """
        {"feeds":[{"key":"popular","options":[
          {"key":"sort",\(property),"values":[{"value":"latest","label":"最新"}]}
        ]}]}
        """
      XCTAssertNil(try selection(manifest), property)
    }
  }

  func testLiteroticaUsesOnlyUnrestrictedCategoriesForNewStories() throws {
    func stories(_ source: String, category: String) throws -> DiscoveryFeedSelection? {
      try selection("""
        {"key":"\(source)","feeds":[
          {"key":"rank"},{"key":"categories","options":[{"key":"category","default":"\(category)"}]}
        ]}
        """, from: "rank")
    }
    let feed = try XCTUnwrap(stories("literotica", category: ""))
    XCTAssertEqual(feed.key, "categories")
    XCTAssertEqual(feed.values["category"], .text(""))
    XCTAssertNil(try stories("other", category: ""))
    XCTAssertNil(try stories("literotica", category: "one"))
  }
}

final class SiteWebLoginTests: XCTestCase {
  private func form(_ changes: [String: Any] = [:]) throws -> SiteLoginForm {
    var fields: [String: Any] = [
      "type": "cookies", "loginUrl": "https://login.example.invalid/start",
      "cookieUrl": "https://example.invalid:443/account"
    ]
    fields.merge(changes) { _, new in new }
    return try JSONDecoder().decode(SiteLoginForm.self, from: JSONSerialization.data(withJSONObject: fields))
  }

  func testOnlyCookieFormsWithoutBrowserStorageCanOpen() throws {
    XCTAssertTrue(try form().canOpenWebLogin)
    XCTAssertTrue(try form(["localStorageKeys": []]).canOpenWebLogin)
    XCTAssertFalse(try form(["type": "password"]).canOpenWebLogin)
    XCTAssertFalse(try form(["type": NSNull()]).canOpenWebLogin)
    XCTAssertFalse(try form(["localStorageKeys": ["placeholder"]]).canOpenWebLogin)
  }

  func testBothLoginAndCookieEndpointsRequirePlainHTTPSAuthority() throws {
    let invalid: [Any] = [
      NSNull(), "", "/relative", "https:///missing-host", "http://example.invalid",
      "https://example.invalid:8443", "https://demo@example.invalid", "https://demo:dummy@example.invalid"
    ]
    for field in ["loginUrl", "cookieUrl"] {
      for endpoint in invalid {
        XCTAssertFalse(try form([field: endpoint]).canOpenWebLogin, "\(field) accepted \(endpoint)")
      }
    }
  }
}

final class SiteWindowCookieTests: XCTestCase {
  private func cookie(_ domain: String, path: String = "/") throws -> HTTPCookie {
    try XCTUnwrap(HTTPCookie(properties: [
      .domain: domain, .path: path, .name: "sample", .value: "placeholder", .secure: "TRUE"
    ]))
  }

  private func matches(_ cookie: HTTPCookie, _ target: String, host: String? = nil) throws -> Bool {
    let url = try XCTUnwrap(URL(string: "https://" + target))
    let urlHost = try XCTUnwrap(url.host)
    return SiteWindowCookies.matches(cookie, host: host ?? urlHost, url: url)
  }

  func testHostOnlyCookieNeverCrossesHosts() throws {
    let local = try cookie("example.invalid")
    XCTAssertTrue(try matches(local, "example.invalid"))
    XCTAssertFalse(try matches(local, "sub.example.invalid/"))
    XCTAssertFalse(try matches(local, "unrelated.invalid/", host: "example.invalid"))
  }

  func testSecureCookieCannotBeSentOverHTTP() throws {
    let url = try XCTUnwrap(URL(string: "http://example.invalid/"))
    let secure = try cookie("example.invalid")
    XCTAssertTrue(secure.isSecure)
    XCTAssertFalse(SiteWindowCookies.matches(secure, host: "example.invalid", url: url))
  }

  func testDomainCookieRequiresADotBoundary() throws {
    let parent = try cookie(".example.invalid")
    XCTAssertTrue(try matches(parent, "example.invalid/"))
    XCTAssertTrue(try matches(parent, "a.b.example.invalid/"))
    XCTAssertFalse(try matches(parent, "otherexample.invalid/"))
    XCTAssertFalse(try matches(parent, "example.invalid.other.invalid/"))
  }

  func testPathMatchingPreservesSlashBoundariesAndEncodedSeparators() throws {
    let account = try cookie("example.invalid", path: "/account")
    XCTAssertTrue(try matches(account, "example.invalid/account?next=/other"))
    XCTAssertTrue(try matches(account, "example.invalid/account/profile"))
    XCTAssertFalse(try matches(account, "example.invalid/accounting"))
    XCTAssertFalse(try matches(account, "example.invalid/account%2Fprofile"))
    XCTAssertFalse(try matches(account, "example.invalid/Account"))
    let directory = try cookie("example.invalid", path: "/account/")
    XCTAssertTrue(try matches(directory, "example.invalid/account/"))
    XCTAssertTrue(try matches(directory, "example.invalid/account/profile"))
    XCTAssertFalse(try matches(directory, "example.invalid/account"))
  }

  func testHeadersIncludeOnlyTheTargetDomainAndPath() throws {
    let cookies = try [
      cookie("account.example.invalid"), cookie("other.invalid"),
      cookie(".example.invalid", path: "/private")
    ]
    let url = try XCTUnwrap(URL(string: "https://account.example.invalid/public"))
    let headers = SiteWindowCookies.headers(cookies, host: "account.example.invalid", url: url)
    XCTAssertEqual(headers.count, 1)
    XCTAssertTrue(try XCTUnwrap(headers.first).hasPrefix("sample=placeholder; Path=/; Secure"))
  }
}
