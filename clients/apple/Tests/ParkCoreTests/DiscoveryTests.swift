import Foundation
import XCTest
@testable import ParkCore

final class DiscoveryTests: XCTestCase {
  func testSectionListingKeepsOriginalFieldsAndTypedSearchMetadata() throws {
    let data = Data(#"""
      {"sections":[{"items":[{"id":"1","title":"Other"},
        {"id":"2","title":"Demo","code":"AB-2","rank":3,"date":1700012345000,
         "presentation":"post","media":[{"previewOnly":true}],"extension":{"id":"002"}}]}]}
      """#.utf8)
    let page = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [[String: [[String: Any]]]]])
    let row = try XCTUnwrap(page["sections"]?.first?["items"]?.last)
    let work = try SiteWork.listing(row, source: "demo", ranking: true)
    let seed = try XCTUnwrap(work.listingSeed)
    XCTAssertFalse(String(decoding: seed.bytes, as: UTF8.self).contains("Other"))
    XCTAssertEqual(work.listingCode, "AB-2")
    XCTAssertEqual(work.listingTimestamp, 1700012345000)
    XCTAssertEqual(work.rankingPosition, 3)
    XCTAssertTrue(work.isListingPost && work.onlyPreviews && work.hasListingSeed)
    XCTAssertEqual((try seed.fields()["extension"] as? [String: String])?["id"], "002")
    XCTAssertThrowsError(try SiteWork.ListingSeed(bytes: Data("[]".utf8)).fields())
  }

  func testBundleRenamesOnlyOlderOfficialScriptsWithMatchingDigest() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let index = #"{"sources":[{"key":"demo","name":"New","version":"0.0.10"}]}"#
    try Data(index.utf8).write(to: directory.appendingPathComponent("index.json"))
    let library = SourceLibrary(resources: directory, cache: directory)
    let rows = #"[{"key":"demo","name":"Old","scriptDigest":"abc"}]"#
    for (origin, version, digest, expected) in [
      ("official", "0.0.9", "abc", "New"), ("builtin", "0.0.9", "abc", "New"),
      ("url", "0.0.9", "abc", "Old"), ("official", "0.0.11", "abc", "Old"),
      ("official", "0.0.9", "other", "Old")
    ] {
      let result = try library.discoveryRows(rows) {
        #"{"sources":[{"key":"demo","origin":"\#(origin)","version":"\#(version)","sha256":"\#(digest)"}]}"#
      }
      XCTAssertEqual(result.first?["name"] as? String, expected)
    }
    _ = try library.discoveryRows(#"[{"key":"demo","name":"New","scriptDigest":"abc"}]"#) {
      XCTFail("Unchanged labels should not issue a second registry read")
      return ""
    }
  }

  func testBundledUpdateListProtectsLocalChoices() throws {
    let cases = [
      ("older", "builtin", "0.0.9", true), ("newer", "builtin", "0.0.11", true),
      ("current", "builtin", "0.0.10", true), ("personal", "url", "0.0.1", true),
      ("remote", "official", "0.0.1", true), ("disabled", "builtin", "0.0.1", false),
      ("invalid", "builtin", "dev", true)
    ]
    let files = (cases.map { $0.0 } + ["removed"]).map {
      ["key": $0, "file": $0 + ".js", "version": "0.0.10"]
    }
    let installed: [[String: Any]] = cases.map {
      ["key": $0.0, "origin": $0.1, "version": $0.2, "enabled": $0.3]
    }
    let index = try JSONSerialization.data(withJSONObject: ["sources": files])
    let registry = try JSONSerialization.data(withJSONObject: ["sources": installed])
    XCTAssertEqual(try ProgressSession.bundledUpdateKeys(index: index, registry: registry), ["older", "remote", "disabled"])
  }

  func testBundledRollbackRequiresExplicitPermissionAndValidVersions() {
    for allow in [true, false] {
      XCTAssertEqual(ProgressSession.bundledChange(from: "0.0.10", to: "0.0.9", allowRollback: allow), allow)
      XCTAssertTrue(ProgressSession.bundledChange(from: "0.0.9", to: "0.0.10", allowRollback: allow))
      for invalid in ["0.0.9", "0.0.09", "0.9", "dev", "0.-1.2", "1..2"] {
        XCTAssertFalse(ProgressSession.bundledChange(from: invalid, to: "0.0.9", allowRollback: allow))
      }
    }
  }

  private func selection(_ manifest: String, from key: String = "popular") throws -> DiscoveryFeedSelection? {
    try SiteBrowseOptions(manifest: manifest, locale: "en").discoverySelection(defaultKey: key)
  }

  func testDiscoveryOrderRespectsPreviousLatestSwitch() throws {
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    XCTAssertEqual(DiscoveryOrder.legacyDefault(in: defaults), .latest)
    defaults.set(false, forKey: "eroko.discovery.preferLatest")
    XCTAssertEqual(DiscoveryOrder.legacyDefault(in: defaults), .siteDefault)
    defaults.set(true, forKey: "eroko.discovery.preferLatest")
    XCTAssertEqual(DiscoveryOrder.legacyDefault(in: defaults), .latest)
  }

  func testPopularPrefersNativeChartAndKeepsItsOwnDefaults() throws {
    let catalog = try SiteBrowseOptions(manifest: """
      {"feeds":[
        {"key":"latest","options":[{"key":"sort","default":"latest","values":[{"value":"score","label":"评分"}]}]},
        {"key":"popular","directory":{"mode":"page","option":"category"}},
        {"key":"ranking","directory":{"mode":"shortcut","option":"period"},"options":[
          {"key":"period","default":"week"},{"key":"all","default":false}
        ]}
      ]}
      """, locale: "en")
    let feed = try XCTUnwrap(catalog.discoverySelection(defaultKey: "latest", order: .popular))
    XCTAssertEqual(feed.key, "ranking")
    XCTAssertEqual(feed.values, ["period": .text("week"), "all": .flag(false)])
    XCTAssertNil(catalog.tabSelection(key: "latest", order: .popular))
    XCTAssertNil(catalog.discoverySelection(defaultKey: "latest", order: .siteDefault))
    XCTAssertNil(catalog.discoverySelection(defaultKey: "ranking", order: .popular))
  }

  func testPopularDistinguishesDailyChartFromDailyUploads() throws {
    for label in ["日榜", "今日上传"] {
      let catalog = try SiteBrowseOptions(manifest: """
        {"feeds":[{"key":"latest"},{"key":"daily","label":"\(label)"},{"key":"weekly"},{"key":"monthly"}]}
        """, locale: "ja")
      let feed = catalog.discoverySelection(defaultKey: "latest", order: .popular)
      XCTAssertEqual(feed?.key, label == "日榜" ? "daily" : nil)
    }
  }

  func testPopularUsesExplicitPopularityBeforeViewsAndKeepsImplicitChartOrder() throws {
    let catalog = try SiteBrowseOptions(manifest: """
      {"feeds":[
        {"key":"popular","options":[{"key":"sort","default":"","values":[
          {"value":"","label":"默认"},{"value":"score","label":"评分"}]}]},
        {"key":"html5","options":[{"key":"sort","default":"","values":[
          {"value":"top-rated","label":"评分"},{"value":"new-and-popular","label":"近期热门"}]}]},
        {"key":"videos","options":[{"key":"sort","default":"views","values":[
          {"value":"views","label":"观看次数"},{"value":"popularity","label":"热门"}]}]}
      ]}
      """, locale: "en")
    XCTAssertNil(catalog.discoverySelection(defaultKey: "popular", order: .popular))
    let tab = try XCTUnwrap(catalog.tabSelection(key: "videos", order: .popular))
    XCTAssertEqual(tab.key, "videos")
    XCTAssertEqual(tab.values["sort"], .text("popularity"))
    XCTAssertEqual(catalog.tabSelection(key: "html5", order: .popular)?.values["sort"], .text("new-and-popular"))
  }

  func testPopularDoesNotBorrowSearchOrOverrideRestrictedFeeds() throws {
    for property in [#""metadataOnly":true"#, #""rankingOnly":true"#, #""anonymousDefaultFeed":"home""#,
                     #""anonymousDefaultFeed":"hot""#] {
      let catalog = try SiteBrowseOptions(manifest: """
        {\(property),"feeds":[{"key":"home"},{"key":"hot"}]}
        """, locale: "en")
      XCTAssertNil(catalog.discoverySelection(defaultKey: "home", order: .popular), property)
    }
    for property in [#""dynamic":true"#, #""secret":true"#, #""keywordDependent":true"#,
                     #""type":"multi""#, #""dependsOn":["category"]"#, #""default":"popular""#] {
      let catalog = try SiteBrowseOptions(manifest: """
        {"feeds":[{"key":"home","options":[{"key":"sort",\(property),"values":[{"value":"popular","label":"热门"}]}]}],
         "searchFilters":[{"key":"sort","values":[{"value":"hot","label":"热门"}]}]}
        """, locale: "en")
      XCTAssertNil(catalog.discoverySelection(defaultKey: "home", order: .popular), property)
    }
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

  func testWeeklyEntrySurvivesRemovalOfRecentFeedAndInvalidatesOldPreviews() throws {
    let manifest = """
      {"key":"supjav","defaultFeed":"hot","feeds":[
        {"key":"hot","label":"本周热门"},{"key":"today-hot","label":"今日热门"},
        {"key":"monthly-hot","label":"本月热门"},{"key":"chinese"},{"key":"uncensored"},{"key":"categories"}
      ]}
      """
    XCTAssertNil(try selection(manifest, from: "hot"))
    let old = try InstalledSite.Feed(key: "hot", defaults: [:], scriptDigest: "old")
    let new = try InstalledSite.Feed(key: "hot", defaults: [:], scriptDigest: "new")
    XCTAssertNotEqual(old.previewIdentity, new.previewIdentity)
    let restored = try JSONDecoder().decode(InstalledSite.Feed.self, from: JSONEncoder().encode(new))
    XCTAssertEqual(restored.previewIdentity, new.previewIdentity)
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
      {"key":"rated-fixture","feeds":[{"key":"popular","options":[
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

  @MainActor
  func testMixedCatalogSelectsReaderAndActionsPerWork() throws {
    let novel = try SiteWork.listing([
      "id": "novel:42", "title": "Story", "mediaKind": "novel",
      "interactionAvailable": false, "relatedAvailable": false
    ], source: "pixiv")
    let art = try SiteWork.listing(["id": "42", "title": "Painting"], source: "pixiv")
    XCTAssertNotEqual(art.id, novel.id)
    XCTAssertEqual(novel.readerMedia(siteMedia: "comic", textChapter: true), "novel")
    XCTAssertEqual(novel.readerMedia(siteMedia: "comic", textChapter: false), "comic")
    XCTAssertEqual(novel.readerMedia(siteMedia: "video", textChapter: true), "video")
    XCTAssertEqual(art.readerMedia(siteMedia: "comic", textChapter: true), "comic")
    XCTAssertEqual(novel.interactionAvailable, false)
    XCTAssertEqual(novel.relatedAvailable, false)
    XCTAssertNil(art.interactionAvailable)
    XCTAssertNil(art.relatedAvailable)
  }

  func testAlbumVisibilityFollowsTheCurrentTabOrSearch() throws {
    let manifest = """
      {"key":"pixiv","feeds":[{"key":"recommended"},{"key":"newNovels","album":false}]}
      """
    let catalog = try SiteBrowseOptions(manifest: manifest, locale: "zh-Hans")
    XCTAssertTrue(catalog.allowsAlbum(feed: "recommended", searching: false, filters: [:]))
    XCTAssertFalse(catalog.allowsAlbum(feed: "newNovels", searching: false, filters: [:]))
    XCTAssertTrue(catalog.allowsAlbum(feed: "newNovels", searching: true, filters: ["content": .text("illust")]))
    XCTAssertFalse(catalog.allowsAlbum(feed: "recommended", searching: true, filters: ["content": .text("novel")]))
  }

  func testYandereDefaultsIncludeAllRatingsAndKeepExplicitPreset() async throws {
    let manifest = """
      {"key":"yandere","feeds":[{"key":"popular","label":"最新上传","options":[
        {"key":"rating","default":"","values":[{"value":"","label":"全部"},{"value":"safe","label":"Safe"}]},
        {"key":"sort","default":"latest","values":[
          {"value":"latest","label":"最新上传"},{"value":"date","label":"官网排序"},{"value":"score","label":"最高评分"}
        ]}
      ]}]}
      """
    let catalog = try SiteBrowseOptions(manifest: manifest, locale: "zh")
    let preferred = catalog.discoverySelection(defaultKey: "popular")
    let options = try XCTUnwrap(catalog.feeds.first?.options)
    XCTAssertNil(preferred, "The site's own defaults already specify latest and all ratings")
    let defaults = SiteBrowseOptions.defaults(options, feed: "popular", preferred: preferred)
    XCTAssertEqual(defaults, ["rating": .text(""), "sort": .text("latest")])
    let popular = try XCTUnwrap(catalog.discoverySelection(defaultKey: "popular", order: .popular))
    XCTAssertEqual(popular.values, ["rating": .text(""), "sort": .text("score")])
    for sort in ["date", "score"] {
      let preset = SiteFilterPreset(filters: ["rating": .text("safe"), "sort": .text(sort)], common: [:], dates: nil)
      for selection in [preferred, popular] {
        let restored = try await preset.restored(source: "yandere", feed: "popular", keyword: "",
                                                 definitions: options, preferred: selection) { _ in
          XCTFail("Static choices do not need a network request")
          return []
        }
        XCTAssertEqual(restored, preset.filters)
      }
    }
    XCTAssertEqual(SiteBrowseOptions.defaults(options, feed: "popular", preferred: preferred), defaults)
  }

  @MainActor
  func testLatestFeedAlsoUsesItsOwnLatestSortAndRestoresPartialPresets() async throws {
    let manifest = """
      {"key":"galgamex","feeds":[{"key":"ranking"},{"key":"latest","label":"资源更新","options":[
        {"key":"section","default":"gal","values":[{"value":"gal","label":"Galgame"},{"value":"tr","label":"同人"}]},
        {"key":"sort","default":"resource_updated","values":[
          {"value":"resource_updated","label":"资源更新"},{"value":"newest","label":"最新"}
        ]}
      ]}],"searchFilters":[{"key":"sort","default":"resource_updated"}]}
      """
    let catalog = try SiteBrowseOptions(manifest: manifest, locale: "en")
    let preferred = try XCTUnwrap(catalog.discoverySelection(defaultKey: "ranking"))
    let options = try XCTUnwrap(catalog.feeds.last?.options)
    XCTAssertEqual(preferred.key, "latest")
    XCTAssertEqual(preferred.values, ["section": .text("gal"), "sort": .text("newest")])
    XCTAssertEqual(SiteBrowseOptions.defaults(options, feed: "latest", preferred: preferred), preferred.values)
    XCTAssertEqual(SiteBrowseOptions.defaults([], feed: "ranking", preferred: preferred), [:])
    XCTAssertEqual(SiteBrowseOptions.defaults(catalog.searchFilters, feed: nil, preferred: preferred),
                   ["sort": .text("resource_updated")])
    for sort in [nil, "obsolete", "resource_updated"] {
      var preset = SiteFilterPreset(filters: ["section": .text("tr")], common: [:], dates: nil)
      if let sort { preset.filters["sort"] = .text(sort) }
      let restored = try await preset.restored(source: "galgamex", feed: "latest", keyword: "",
                                                definitions: options, preferred: preferred) { _ in
        XCTFail("Static choices do not need a network request")
        return []
      }
      let expected = sort == "resource_updated" ? "resource_updated" : "newest"
      XCTAssertEqual(restored, ["section": .text("tr"), "sort": .text(expected)])
    }
  }

  func testPreviewIdentityTracksFilterChangesUnderAnUnchangedFeedKey() throws {
    let old = try InstalledSite.Feed(key: "popular", defaults: ["rating": "safe", "sort": "date"])
    let current = try InstalledSite.Feed(key: "popular", defaults: ["rating": "", "sort": "date"])
    let reordered = try InstalledSite.Feed(key: "popular", defaults: ["sort": "date", "rating": ""])
    let byScore = try InstalledSite.Feed(key: "popular", defaults: ["rating": "", "sort": "score"])
    XCTAssertEqual(current.previewIdentity, reordered.previewIdentity)
    XCTAssertNotEqual(current.previewIdentity, old.previewIdentity)
    XCTAssertNotEqual(current.previewIdentity, byScore.previewIdentity)
  }

  func testContentTabsUseTheirOwnLatestSortWithoutRedirectingToAnotherTab() throws {
    let manifest = """
      {"key":"chub","feeds":[
        {"key":"characters","options":[{"key":"sort","default":"default","values":[{"value":"latest","label":"最新"}]}]},
        {"key":"lorebooks","options":[{"key":"sort","default":"default","values":[{"value":"latest","label":"最新"}]}]},
        {"key":"popular","options":[{"key":"sort","default":"score","values":[{"value":"date","label":"最新"}]}]},
        {"key":"latest","options":[{"key":"sort","default":"date"}]}
      ],"searchFilters":[{"key":"sort","default":"default","values":[{"value":"created_at","label":"最新"}]}]}
      """
    let catalog = try SiteBrowseOptions(manifest: manifest, locale: "en")
    XCTAssertEqual(catalog.discoverySelection(defaultKey: "characters")?.key, "latest")
    for key in ["characters", "lorebooks"] {
      let tab = try XCTUnwrap(catalog.tabSelection(key: key))
      XCTAssertEqual(tab.key, key)
      XCTAssertEqual(tab.values["sort"], .text("latest"))
    }
    XCTAssertNil(catalog.tabSelection(key: "popular"))
    XCTAssertNil(catalog.tabSelection(key: "missing"))
    XCTAssertNil(catalog.tabSelection(key: "latest"))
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

  func testRetryRetainsOnlyDeclaredNonSecretIdentityFields() throws {
    let fields: [[String: Any]] = [["key": "username"], ["key": "email", "secret": true],
                                   ["key": "password"], ["key": "code"]]
    let submitted = ["username": "demo", "email": "private", "password": "dummy",
                     "code": "sample", "login": "undeclared"]
    let password = try form(["type": "password", "fields": fields])
    XCTAssertEqual(password.retryValues(submitted), ["username": "demo"])
    for type in ["cookies", "session", "unknown"] {
      XCTAssertTrue(try form(["type": type, "fields": fields]).retryValues(submitted).isEmpty)
    }
  }

  func testOnlyCookieFormsWithoutBrowserStorageCanOpen() throws {
    XCTAssertTrue(try form().canOpenWebLogin)
    XCTAssertTrue(try form(["localStorageKeys": []]).canOpenWebLogin)
    XCTAssertFalse(try form(["type": "password"]).canOpenWebLogin)
    XCTAssertFalse(try form(["type": NSNull()]).canOpenWebLogin)
    XCTAssertFalse(try form(["localStorageKeys": ["placeholder"]]).canOpenWebLogin)
  }

  func testTelegramUsesOnlyItsOwnWebLoginEvenWithAnOlderPlugin() throws {
    let home = TelegramWeb.home.absoluteString
    for legacy in [false, true] {
      let login = try form([
        "type": "session", "loginUrl": home, "cookieUrl": NSNull(),
        "localStorageKeys": legacy ? ["session"] : [],
        "fields": legacy ? [["key": "session", "secret": true] as [String: Any]] : []
      ])
      let site = try InstalledSite(["key": "telegram", "accountStatus": true, "login": [
        "type": "session", "loginUrl": home, "hasFields": legacy, "usesStorage": legacy
      ] as [String: Any]])
      XCTAssertEqual(login.method, .telegramWeb)
      XCTAssertEqual(site.loginMethod, login.method)
      XCTAssertTrue(site.canSignIn)
      XCTAssertFalse(login.method.usesForm)
      XCTAssertFalse(login.canOpenWebLogin)
    }
  }

  func testTelegramWebOnlyOpensOfficialPagesAndPlainChannelNames() throws {
    for channel in ["public_demo", "@public_demo"] {
      let url = TelegramWeb.page(channel: channel)
      XCTAssertEqual(url.absoluteString, "https://web.telegram.org/k/#@public_demo")
      XCTAssertTrue(TelegramWeb.allows(url))
    }
    for channel in ["", "@", "../name", "abc?query", "@name#other", "https://example.org", String(repeating: "a", count: 33)] {
      XCTAssertEqual(TelegramWeb.page(channel: channel), TelegramWeb.home)
    }
    for address in ["http://web.telegram.org/k/", "https://web.telegram.org.example.org/k/",
                    "https://user@web.telegram.org/k/", "https://web.telegram.org:444/k/",
                    "https://web.telegram.org/elsewhere", "https://web.telegram.org@other.example/k/"] {
      XCTAssertFalse(TelegramWeb.allows(try XCTUnwrap(URL(string: address))))
    }
  }

  @MainActor func testTelegramWebProfileIsSeparateFromPluginCookies() throws {
    let store = try TelegramWeb.store(proxy: nil)
    XCTAssertNotNil(store.identifier)
    XCTAssertNotEqual(store.identifier, SiteBrowserCookies.store(for: "telegram").identifier)
    XCTAssertEqual(store.identifier, try TelegramWeb.store(proxy: nil).identifier)
    XCTAssertThrowsError(try TelegramWeb.store(proxy: "ftp://example.invalid"))
  }

  func testAccountEntryAndSheetOfferExactlyOneSupportedMethod() throws {
    let fields = [["key": "secret", "secret": true] as [String: Any]]
    let cases: [(String, Bool, Bool, SiteLoginMethod)] = [
      ("cookies", false, true, .web), ("cookies", false, false, .web),
      ("cookies", true, true, .unavailable), ("password", false, true, .password),
      ("session", true, true, .session), ("password", false, false, .unavailable)
    ]
    for (type, storage, hasFields, expected) in cases {
      let login = try form(["type": type, "localStorageKeys": storage ? ["session"] : [],
                            "fields": hasFields ? fields : []])
      let site = try InstalledSite(["key": "demo", "accountStatus": true, "login": [
        "type": type, "usesStorage": storage, "hasFields": hasFields,
        "loginUrl": "https://login.example.invalid/start", "cookieUrl": "https://example.invalid:443/account"
      ] as [String: Any]])
      XCTAssertEqual(site.loginMethod, expected)
      XCTAssertEqual(login.method, expected)
      XCTAssertEqual(site.canSignIn, login.canOpenWebLogin || login.method.usesForm)
      XCTAssertFalse(login.canOpenWebLogin && login.method.usesForm)
    }
    XCTAssertFalse(try InstalledSite(["key": "public"]).canSignIn)
    XCTAssertEqual(try form(["fields": fields, "loginUrl": "http://example.invalid"]).method, .unavailable)
  }

  func testManagementSharesLoginAndNeverExposesManualCookieInput() throws {
    let manifest = #"""
      {"name":"demo","capabilities":{"status":true},
       "account":{"type":"cookies","loginUrl":"https://example.invalid/login","cookieUrl":"https://example.invalid/"},
       "settings":[{"key":"siteCookieImport"},{"key":"managedAccount"},{"key":"key","secret":true},
                   {"key":"private","type":"password"},{"key":"sort"}]}
      """#
    for management in [true, false] {
      let settings = try SiteSettings(manifest: manifest, locale: "en", state: .init(values: [:], configured: []),
                                      management: management)
      XCTAssertEqual(settings.login?.method, .web)
      XCTAssertTrue(settings.checksAccount)
      XCTAssertEqual(settings.options.map(\.key), management ? ["sort"] : ["key", "private", "sort"])
    }
  }

  func testAccountStatesDistinguishExpiredFromAnonymous() {
    let guest = SiteAccount(loggedIn: false, name: "", configured: false)
    let expired = SiteAccount(loggedIn: false, name: "", configured: true)
    let active = SiteAccount(loggedIn: true, name: "", configured: false)
    XCTAssertEqual(SiteAccountState.unchecked.checked(guest), .signedOut)
    XCTAssertEqual(SiteAccountState.unchecked.checked(expired), .expired)
    XCTAssertEqual(SiteAccountState.signedIn.checked(guest), .expired)
    XCTAssertEqual(SiteAccountState.expired.checked(guest), .expired)
    XCTAssertEqual(SiteAccountState.expired.checked(active), .signedIn)
    XCTAssertEqual(SiteAccountState.signedOut.checked(guest), .signedOut)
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

  func testDeclaredProvidersPermitOnlyHTTPSAuthoritiesWithDotBoundaries() throws {
    let login = try form(["loginDomains": ["Accounts.EXAMPLE.invalid", "localhost", "127.0.0.1", "test.local"]])
    for host in ["accounts.example.invalid", "id.accounts.example.invalid:443"] {
      XCTAssertTrue(login.permitsProvider(try XCTUnwrap(URL(string: "https://" + host))))
    }
    for url in [
      "https://accounts.example.invalid.other.invalid", "https://badaccounts.example.invalid",
      "http://accounts.example.invalid", "https://accounts.example.invalid:444",
      "https://demo@accounts.example.invalid", "https://localhost", "https://127.0.0.1", "https://test.local"
    ] {
      XCTAssertFalse(login.permitsProvider(try XCTUnwrap(URL(string: url))))
    }
  }

  private func cookie(_ name: String, _ value: String = "demo", domain: String = "example.invalid",
                      path: String = "/", expires: Date? = nil) throws -> HTTPCookie {
    var properties: [HTTPCookiePropertyKey: Any] = [
      .domain: domain, .path: path, .name: name, .value: value, .secure: "TRUE"
    ]
    properties[.expires] = expires
    return try XCTUnwrap(HTTPCookie(properties: properties))
  }

  func testNamedAdapterAlsoRetainsFirstPartyWebSession() throws {
    let login = try form([
      "fields": [["key": "member"], ["key": "optional", "optional": true]],
      "requiredCookies": ["member"]
    ])
    let target = try XCTUnwrap(URL(string: "https://example.invalid:443/account"))
    let cookies = try [
      cookie("member", "base"), cookie("member", "preferred", path: "/account"),
      cookie("context", domain: ".example.invalid"), cookie("discarded", path: "/elsewhere"),
      cookie("foreign", domain: "auth.example.invalid"), cookie("expired", expires: .distantPast)
    ]
    let submission = try login.webSubmission(cookies, at: target)
    XCTAssertEqual(submission.fields, ["member": "preferred"])
    XCTAssertEqual(submission.cookies.map(\.name), ["member", "member", "context"])
    let foreign = try XCTUnwrap(URL(string: "https://auth.example.invalid/"))
    XCTAssertThrowsError(try login.webSubmission(cookies, at: foreign))
  }

  func testMissingExpiredOrEmptyRequiredValuesCannotUseAnonymousCookies() throws {
    let login = try form(["fields": [["key": "member"]], "requiredCookies": ["member"]])
    let target = try XCTUnwrap(URL(string: "https://example.invalid:443/account"))
    let context = try cookie("context")
    XCTAssertThrowsError(try login.webSubmission([context], at: target))
    for invalid in try [
      cookie("member", ""), cookie("member", domain: "provider.invalid"),
      cookie("member", path: "/another"), cookie("member", expires: .distantPast)
    ] {
      XCTAssertThrowsError(try login.webSubmission([context, invalid], at: target))
    }
  }

  func testSessionOnlyAdapterDoesNotSendRawCookiesToManualLoginFields() throws {
    let login = try form(["fields": [["key": "cookie"]], "requiredCookies": []])
    let target = try XCTUnwrap(URL(string: "https://example.invalid:443/account"))
    XCTAssertThrowsError(try login.webSubmission([], at: target))
    let submission = try login.webSubmission([cookie("session"), cookie("context")], at: target)
    XCTAssertNil(submission.fields)
    XCTAssertEqual(submission.cookies.map(\.name), ["session", "context"])
  }

  @MainActor func testWebLoginWaitsForCompleteSnapshotWithoutMixingSessions() async throws {
    let login = try form(["fields": [["key": "member"], ["key": "nonce"]],
                          "requiredCookies": ["member", "nonce"]])
    let target = try XCTUnwrap(URL(string: "https://example.invalid:443/account"))
    let old = try [cookie("nonce", "old"), cookie("member", domain: "other.invalid")]
    let fresh = try [cookie("member"), cookie("nonce", "new")]
    var reads = 0
    let result = try await login.readWebSubmission(at: target, validPage: { true }) {
      reads += 1
      return reads == 1 ? old : fresh
    }
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(result.fields, ["member": "demo", "nonce": "new"])
  }

  @MainActor func testWebLoginDiscardsCompleteSnapshotAfterNavigation() async throws {
    let login = try form(["fields": [["key": "member"]], "requiredCookies": ["member"]])
    let target = try XCTUnwrap(URL(string: "https://example.invalid:443/account"))
    let complete = try [cookie("member")]
    var active = true
    do {
      _ = try await login.readWebSubmission(at: target, validPage: { active }) {
        active = false
        return complete
      }
      XCTFail("Login page changed during the cookie read")
    } catch WebLoginIssue.pageChanged {}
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

final class SiteArtworkTests: XCTestCase {
  func testCoverFallbacksAreOrderedScopedAndDeduplicated() throws {
    let post = ["id": "42", "title": "Example", "cover": " https://img.example.org/list.jpg "]
    let preview = try SiteWork.listing(post, source: "demo")
    let detail = try SiteWork.listing(["id": "42", "title": "Detail",
      "cover": "https://img.example.org/full.jpg", "thumbnails": ["https://img.example.org/first.jpg"]],
      source: "demo")
    let addresses = ["https://img.example.org/full.jpg", "https://img.example.org/list.jpg", "https://img.example.org/first.jpg"]
    XCTAssertEqual(detail.coverAddresses(source: "demo", preview: preview), addresses)
    XCTAssertEqual(detail.coverAddresses(source: "other", preview: preview), [addresses[0], addresses[2]])
    let other = try SiteWork.listing(["id": "43", "title": "Other", "cover": addresses[1]], source: "demo")
    XCTAssertEqual(detail.coverAddresses(source: "demo", preview: other), [addresses[0], addresses[2]])
    XCTAssertEqual(preview.coverAddresses(source: "demo", preview: preview), [addresses[1]])
  }

  func testDetailRejectsCredentialsAndSpriteSheets() throws {
    for bad in ["", "data:image/png,placeholder", "http://img.example.org/a.png", "https://user@img.example.org/b"] {
      let detail = try SiteWork.listing(["id": "42", "title": "Example", "cover": bad,
        "thumbnails": [["url": "https://img.example.org/tiles.jpg", "offsetX": 0, "width": 80]]],
        source: "demo")
      XCTAssertTrue(detail.coverAddresses(source: "demo", preview: nil).isEmpty)
    }
  }

  func testExternalImageOnlyMatchesDeclaredIsolatedHost() {
    let address = "https://cdn.example.org/image.jpg"
    let input: [String: Any] = [
      "url": address, "origin": "https://cdn.example.org/", "method": "GET", "credentials": "omit",
      "allowChallenge": false, "cookies": [[String: String]](), "documentDomains": ["cdn.example.org"],
      "domains": ["cdn.example.org"]
    ]
    XCTAssertEqual(BrowserContext.externalImage(input)?.absoluteString, address)
    XCTAssertFalse(BrowserContext(input).syncCookies)
    let invalid: [[String: Any]] = [
      ["url": "https://other.example.org/image.jpg"], ["method": "POST"], ["mediaSession": "demo"],
      ["url": "https://cdn.example.org:444/image.jpg"], ["url": address + "#fragment"], ["credentials": "same-origin"],
      ["allowChallenge": true], ["cookies": [["header": "demo=test"]]],
      ["domains": ["other.example.org"]], ["documentDomains": ["example.org"]],
      ["origin": "http://cdn.example.org/"], ["origin": "https://cdn.example.org:8443/"],
      ["userAgent": "demo"], ["headers": ["Authorization": "test"]]
    ]
    for change in invalid {
      XCTAssertNil(BrowserContext.externalImage(input.merging(change) { _, new in new }))
    }
  }
}

final class SiteVerificationTests: XCTestCase {
  private let url = URL(string: "https://www.example.org/browse")!

  func testCloudflareWaitsForNewSessionAcrossRedirects() {
    var progress = SiteVerificationProgress()
    progress.navigating(cloudflare: true)
    progress.navigating()
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .fresh))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .fresh))
    XCTAssertTrue(progress.observe(.ready, at: url, clearance: .fresh))
  }

  func testExistingSessionRequiresAStablePageAndManualConsent() {
    var progress = SiteVerificationProgress()
    progress.navigating(cloudflare: true)
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertFalse(progress.canConfirm)
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .existing))
    XCTAssertFalse(progress.canConfirm)
    XCTAssertFalse(progress.stableDocument)
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .existing))
    XCTAssertTrue(progress.canConfirm)
    XCTAssertTrue(progress.stableDocument)
    XCTAssertFalse(progress.observe(.login, at: url, clearance: .existing))
    XCTAssertFalse(progress.canConfirm)
    XCTAssertFalse(progress.stableDocument)
  }

  func testClearanceMustMatchBothDocumentAndRequest() throws {
    let callback = try XCTUnwrap(URL(string: "https://www.example.org/callback"))
    func clearance(path: String = "/", domain: String = ".example.org", initial: Set<String> = [],
                   expires: Date = Date().addingTimeInterval(600)) throws -> SiteClearance {
      let cookie = try XCTUnwrap(HTTPCookie(properties: [
        .domain: domain, .path: path, .name: "cf_clearance", .value: "fixture", .secure: "TRUE", .expires: expires
      ]))
      return SiteWindowCookies.clearance([cookie], initial: initial, document: callback, request: url)
    }
    XCTAssertEqual(try clearance(), .fresh)
    XCTAssertEqual(try clearance(path: "/callback"), .missing)
    XCTAssertEqual(try clearance(path: "/browse"), .missing)
    XCTAssertEqual(try clearance(domain: "other.example.org"), .missing)
    XCTAssertEqual(try clearance(initial: ["fixture"]), .existing)
    XCTAssertEqual(try clearance(expires: Date().addingTimeInterval(-600)), .missing)
  }

  func testJSONFeedDoesNotNavigateAndFetchTheSameURLTwice() throws {
    let address = "https://konachan.com/post.json?tags=order%3Aid_desc&limit=20&page=1"
    var input: [String: Any] = ["url": address, "method": "GET", "origin": "https://konachan.com/"]
    XCTAssertTrue(BrowserContext(input).syncCookies)
    XCTAssertNil(BrowserContext(input).document)
    input["headers"] = ["accept": "text/html"]
    XCTAssertEqual(BrowserContext(input).document?.absoluteString, address)
    input["headers"] = nil
    input["url"] = "https://konachan.com/post?tags=scenic"
    XCTAssertEqual(BrowserContext(input).document?.path, "/post")

    input["url"] = address
    input["verifiedPartition"] = String(repeating: "a", count: 64)
    input["allowDocument"] = false
    input["allowChallenge"] = false
    input["allowConfirmation"] = false
    input["foregroundRecovery"] = false
    input["syncVerifiedSession"] = true
    input["redirect"] = "error"
    let read = try XCTUnwrap(VerifiedSiteSession.Read(source: "konachan", input: input))
    XCTAssertTrue(read.replay)
    XCTAssertEqual(read.address, address)
    input["headers"] = ["referer": "https://konachan.com/"]
    XCTAssertNil(VerifiedSiteSession.Read(source: "konachan", input: input))
    input["headers"] = nil
    input["url"] = "https://cdn.konachan.com/post.json"
    XCTAssertNil(VerifiedSiteSession.Read(source: "konachan", input: input))
  }

  func testOnlyApprovedKonachanReadsUseThePostDocument() {
    let address = "https://konachan.com/post.json?tags=order%3Aid_desc&limit=20&page=1"
    let input: [String: Any] = ["url": address, "method": "GET", "origin": "https://konachan.com/",
                                "headers": [String: String](), "responseType": NSNull(), "body": NSNull()]
    let context = BrowserContext(input, sourceKey: "konachan")
    XCTAssertEqual(context.document?.absoluteString, address)
    XCTAssertNotNil(context.posts)
    XCTAssertNil(BrowserContext(input, sourceKey: "other").document)
    for period in ["day", "week", "month"] {
      var chart = input
      let url = "https://konachan.com/post/popular_by_\(period).json"
      chart["url"] = url
      let request = BrowserContext(chart, sourceKey: "konachan")
      XCTAssertEqual(request.document?.absoluteString, url)
      XCTAssertNotNil(request.posts)
      XCTAssertNil(request.posts?.work)
      XCTAssertNil(BrowserContext(chart, sourceKey: "other").document)
      for invalid in [url + "?page=1", url + "#fragment", url.replacingOccurrences(of: ".com/", with: ".com.example/"),
                      url.replacingOccurrences(of: "https:", with: "http:")] {
        XCTAssertNil(VerifiedPostResponse(source: "konachan", address: invalid))
      }
    }
    var detail = input
    detail["url"] = "https://konachan.com/post.json?tags=id%3A42&limit=1"
    XCTAssertEqual(BrowserContext(detail, sourceKey: "konachan").posts?.work, "42")
    let changes: [String: Any] = [
      "origin": "https://example.org/", "method": "POST", "body": "data", "bodyBase64": "AQ==",
      "headers": ["referer": "https://konachan.com/"], "allowDocument": false, "allowConfirmation": false,
      "allowChallenge": false, "redirect": "error", "hasSiteHeaders": true, "responseType": "base64",
      "credentials": "omit", "mediaSession": "demo", "documentDomains": ["konachan.com"],
      "verifiedPartition": String(repeating: "a", count: 64), "url": address + "&extra=1"
    ]
    for (field, value) in changes {
      var request = input
      request[field] = value
      let rejected = BrowserContext(request, sourceKey: "konachan")
      XCTAssertNil(rejected.posts, field)
      XCTAssertNil(rejected.document, field)
    }
  }

  func testVerifiedReplayCanSyncWithoutNavigationOnlyForSameOriginRead() {
    let request: [String: Any] = [
      "url": url.absoluteString, "origin": "https://www.example.org/", "method": "GET", "body": NSNull(),
      "syncVerifiedSession": true, "allowDocument": false, "allowChallenge": false,
      "allowConfirmation": false, "redirect": "error"
    ]
    let replay = BrowserContext(request)
    XCTAssertTrue(replay.syncCookies)
    XCTAssertNil(replay.document)
    let disallowed: [[String: Any]] = [
      ["syncVerifiedSession": false], ["method": "POST"], ["body": "nonempty"], ["hasSiteHeaders": true],
      ["url": "https://cdn.example.org/browse"], ["url": "http://www.example.org/browse"],
      ["url": "https://www.example.org:8443/browse"], ["allowConfirmation": true], ["allowChallenge": true],
      ["redirect": "follow"], ["credentials": "omit"], ["documentDomains": ["example.org"]], ["mediaSession": "demo"]
    ]
    for change in disallowed {
      let context = BrowserContext(request.merging(change) { _, new in new })
      XCTAssertFalse(context.syncCookies, "\(change.keys)")
      XCTAssertNil(context.document, "\(change.keys)")
    }
  }

  func testOrdinaryLoadOrLoginDoesNotCompleteVerification() {
    var progress = SiteVerificationProgress()
    for state: SiteVerificationState in [.unavailable, .ready, .ready, .login, .login] {
      XCTAssertFalse(progress.observe(state, at: url, clearance: state == .login ? .fresh : .missing))
    }
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .fresh))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .fresh))
    XCTAssertTrue(progress.observe(.ready, at: url, clearance: .fresh))
  }

  func testChallengeMustClearAndSettleOnOneDocument() {
    var progress = SiteVerificationProgress()
    XCTAssertFalse(progress.observe(.pending, at: url, clearance: .fresh))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    progress.navigating()
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertFalse(progress.observe(.login, at: url, clearance: .fresh))
    XCTAssertFalse(progress.observe(.ready, at: url.appendingPathComponent("other"), clearance: .missing))
    XCTAssertFalse(progress.observe(.ready, at: url, clearance: .missing))
    XCTAssertTrue(progress.observe(.ready, at: url, clearance: .missing))
  }

  func testVerificationFrameNeverBecomesTopLevel() {
    let policy = SitePagePolicy.verification(url)
    XCTAssertTrue(policy.permits(url))
    let frame = URL(string: "https://challenges.cloudflare.com/example")
    XCTAssertTrue(policy.permits(frame, subframe: true))
    XCTAssertFalse(policy.permits(frame))
    let captcha = URL(string: "https://www.google.com/recaptcha/api2/anchor")
    XCTAssertTrue(policy.permits(captcha, subframe: true))
    XCTAssertFalse(policy.permits(captcha))
    XCTAssertFalse(policy.permits(URL(string: "https://www.google.com/search"), subframe: true))
    for raw in ["https://example.org/", "https://other.example.org/", "http://www.example.org/",
                "https://user@www.example.org/", "https://www.example.org:8443/",
                "https://challenges.cloudflare.com.other.example.org/"] {
      XCTAssertFalse(policy.permits(URL(string: raw), subframe: true))
    }
  }

  func testVerificationInlineFramesAndWorkerOrigins() throws {
    let policy = SitePagePolicy.verification(url)
    for value in ["about:blank", "about:srcdoc"] {
      let frame = try XCTUnwrap(URL(string: value))
      XCTAssertTrue(policy.permits(frame, subframe: true))
      XCTAssertFalse(policy.permits(frame))
      XCTAssertFalse(SitePagePolicy.confirmation(url).permits(frame, subframe: true))
    }
    for value in ["about:srcdoc?other", "about:config", "blob:https://www.example.org/test",
                  "data:text/html,hello", "https://challenges.cloudflare.com:444/frame"] {
      XCTAssertFalse(policy.permits(URL(string: value), subframe: true))
    }
    let rules = try JSONDecoder().decode([[String: [String: String]]].self, from: Data(policy.resourceRules().utf8))
    let permitsResource = { (url: String) in
      rules.last { rule in
        guard let expression = rule["trigger"]?["url-filter"] else { return false }
        return url.range(of: expression, options: .regularExpression) != nil
      }?["action"]?["type"] == "ignore-previous-rules"
    }
    for value in ["about:blank", "about:srcdoc", "blob:https://www.example.org/test",
                  "blob:https://challenges.cloudflare.com/test", "https://challenges.cloudflare.com/frame"] {
      XCTAssertTrue(permitsResource(value), value)
    }
    for value in ["blob:https://unrelated.example.org/test", "blob:null/test", "about:srcdocs",
                  "blob:https://challenges.cloudflare.com.evil.invalid/test", "https://192.168.1.1/"] {
      XCTAssertFalse(permitsResource(value), value)
    }
  }
}

final class ChartDescriptionTests: XCTestCase {
  func testSourceOrderAndMixedWidthTagRows() {
    let text = """
      【旅の記録】
      ＃空　＃写真
      #春#夏 ＃秋
      一日目。
      二日目。
      「どこへ？」
      『海へ。』
      ※撮影は昨年です。
      """
    XCTAssertEqual(ChartDescription(text).blocks, [
      .heading("【旅の記録】"), .tags(["＃空", "＃写真", "#春", "#夏", "＃秋"]),
      .paragraph("一日目。\n二日目。"), .quote("「どこへ？」"), .quote("『海へ。』"), .note("※撮影は昨年です。")
    ])
  }

  func testOnlyClassifyCompleteLinesAndRetainIndentation() {
    let prose = "【A】后续正文\n#旅行 的记录\n　「出发」之后\nhttps://example.org/notes#photo\nC# & Swift"
    XCTAssertEqual(ChartDescription(prose).blocks, [.paragraph(prose)])
    XCTAssertEqual(ChartDescription(" \r\n　\r\n").blocks, [])
    XCTAssertEqual(ChartDescription("第一行\r\n第二行\r\n\r\n下一段\r\n#朝\r\n\r\n＃夕").blocks, [
      .paragraph("第一行\n第二行"), .paragraph("下一段"), .tags(["#朝"]), .tags(["＃夕"])
    ])
  }

  func testBreaksAndEntitiesAreInterpretedOnlyOnce() {
    let text = "<p>A &amp; B<BR />C &lt;br&gt;</p><p>&#x300C;海&#12301;</p>1 < 2 &amp;lt; &#xD800; &unknown;"
    XCTAssertEqual(ChartDescription(text).blocks, [
      .paragraph("A & B\nC <br>"), .quote("「海」"), .paragraph("1 < 2 &lt; &#xD800; &unknown;")
    ])
  }
}

final class ChartPreviewTests: XCTestCase {
  private func reference(_ fields: [String: Any]) throws -> ChartReference {
    let record = fields.merging(["id": "sample", "title": "Travel"]) { actual, _ in actual }
    return try JSONDecoder().decode(ChartReference.self, from: JSONSerialization.data(withJSONObject: record))
  }

  func testSamplesRetainPairingOrderAndOriginals() throws {
    let base = "https://cdn.example.org/"
    let item = try reference(["cover": base + "cover", "images": [
      ["url": base + "1", "thumbnail": base + "small"],
      base + "2", base + "1", ["url": base + "3", "thumbnail": "http://unsafe.local/x"]
    ] as [Any]])
    XCTAssertEqual(item.cover?.absoluteString, base + "cover")
    XCTAssertEqual(item.gallery().map(\.thumbnail.absoluteString), ["small", "2", "3"].map { base + $0 })
    XCTAssertEqual(item.imageURLs.map(\.absoluteString), ["1", "2", "3"].map { base + $0 })
  }

  func testCoverOnlyAndMissingArt() throws {
    let address = "https://cdn.example.org/fallback"
    let item = try reference(["cover": address])
    XCTAssertEqual(item.gallery().first?.url.absoluteString, address)
    let missing = try reference(["cover": "https://user@example.org/private"])
    XCTAssertNil(missing.cover)
    XCTAssertEqual(missing.gallery(fallbackCover: address).first?.thumbnail.absoluteString, address)
    XCTAssertTrue(missing.gallery(fallbackCover: "file:///private/demo").isEmpty)
    XCTAssertTrue(missing.gallery(fallbackCover: address + "#bad").isEmpty)
    XCTAssertThrowsError(try reference(["images": ["https://127.0.0.1/sample"]]))
    XCTAssertThrowsError(try reference(["images": Array(repeating: address, count: 101)]))
  }
}

extension DiscoveryTests {
  func testDiscoveryPreferenceHonorsFeedDefaultsAndDoesNotEnterDirectory() throws {
    let catalog = try SiteBrowseOptions(manifest: """
      {"key":"example","feeds":[
        {"key":"ranking"},
        {"key":"uploads","directory":{"mode":"page","option":"category"},
         "options":[{"key":"category","dynamic":true}]},
        {"key":"recent","options":[{"key":"sort","default":"score","values":[{"value":"latest","label":"New"}]}]}
      ]}
      """, locale: "en")
    XCTAssertNil(catalog.discoverySelection(defaultKey: "ranking", order: .siteDefault))
    XCTAssertNil(catalog.tabSelection(key: "recent", order: .siteDefault))
    XCTAssertEqual(catalog.discoverySelection(defaultKey: "ranking", order: .latest)?.key, "recent")
    XCTAssertEqual(catalog.tabSelection(key: "recent")?.values["sort"], .text("latest"))
    let myfans = try SiteBrowseOptions(manifest: """
      {"key":"myfans","feeds":[
        {"key":"ranking","directory":{"mode":"shortcut","option":"category"},
         "options":[{"key":"category","dynamic":true,"default":"all"}]},
        {"key":"recommend"}
      ]}
      """, locale: "en")
    XCTAssertNil(myfans.discoverySelection(defaultKey: "ranking"))
    XCTAssertEqual(myfans.feeds.first?.directoryOption?.key, "category")
  }

  @MainActor
  func testDirectoryKeepsParentsAndOverridesOnlyPinnedPresetFields() async throws {
    let catalog = try SiteBrowseOptions(manifest: """
      {"feeds":[{"key":"categories","directory":{"mode":"page","option":"category"},
        "options":[{"key":"group","default":"A","dynamic":true},
                   {"key":"range","default":"0","dynamic":true,"dependsOn":["group"]},
                   {"key":"category","type":"multi","dynamic":true,"dependsOn":["range"]},
                   {"key":"sort","default":"name","values":[{"value":"date","label":"Date"}]}]}]}
      """, locale: "en")
    let feed = try XCTUnwrap(catalog.feeds.first)
    XCTAssertEqual(feed.directoryKeys, ["group", "range", "category"])
    let selected: [String:PluginOptionValue] = [
      "group": .text("B"), "range": .number(5), "category": .list([.number(123), .text("art")])
    ]
    let preset = SiteFilterPreset(filters: ["group": .text("old"), "range": .text("3"),
      "category": .list([.number(1)]), "sort": .text("date")], common: [:], dates: nil)
    let restored = try await preset.restored(source: "example", feed: feed.key, keyword: "",
      definitions: feed.options ?? [], directoryValues: selected) { _ in
        XCTFail("The selected categories are already loaded and validated")
        return []
      }
    XCTAssertEqual(restored, selected.merging(["sort": .text("date")]) { _, value in value })
    var reset = restored
    SiteBrowseOptions.reset(["group"], in: feed.options ?? [], values: &reset)
    XCTAssertEqual(reset, ["group": .text("A"), "range": .text("0"), "sort": .text("date")])
  }

  func testPreviewPartitionDependsOnlyOnContextAndVisibilityRules() throws {
    let original = try ProgressSession.previewDigest(context: "one", settings: ["blockedTags": ["tag"]])
    XCTAssertEqual(original, try ProgressSession.previewDigest(context: "one", settings: [
      "ignored": "preference", "blockedTags": ["tag"]
    ]))
    XCTAssertNotEqual(original, try ProgressSession.previewDigest(context: "two", settings: ["blockedTags": ["tag"]]))
    XCTAssertNotEqual(original, try ProgressSession.previewDigest(context: "one", settings: [:]))
    XCTAssertNotEqual(original, try ProgressSession.previewDigest(context: "one", settings: [
      "blockedTags": ["tag"], "blockedWorks": ["example": "work"]
    ]))
  }
}
