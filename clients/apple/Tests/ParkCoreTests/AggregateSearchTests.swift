import XCTest
@testable import ParkCore

final class AggregateSearchTests: XCTestCase {
  private func work(_ id: String, _ title: String, _ fields: [String: Any] = [:]) throws -> SiteWork {
    var listing = fields
    listing["id"] = id
    listing["title"] = title
    return try SiteWork.listing(listing, source: "fixture")
  }

  func testExactMatchesOutrankSubstringsAcrossLanguagesAndKeepSourceOrderWithinTies() throws {
    let items = try [
      work("other", "Rain"),
      work("tag", "Light", ["tags": ["Cloudscape"]]),
      work("code", "Wind", ["workCode": "CLOUD"]),
      work("title", "云朵"),
      work("partial", "彩色云朵"),
      work("Cloud", "Sky"),
      work("last", "Snow")
    ]
    let result = SiteSearchSection.ranked(items, terms: ["云朵", "cloud"])
    XCTAssertEqual(result.items.map(\.id), ["code", "title", "Cloud", "tag", "partial", "other", "last"])
    XCTAssertEqual(result.bestMatch, 0)
    XCTAssertEqual(result.bestNonPreviewMatch, 0)
  }

  func testPreviewMatchesDoNotImproveTheFullResultsScore() throws {
    let preview = try work("preview", "Moon", ["previewOnly": true])
    let clips = try work("clips", "Moon", ["media": [["previewOnly": true], ["previewOnly": true]]])
    let mixed = try work("mixed", "Full moon", ["media": [["previewOnly": true], ["previewOnly": false]]])
    let result = SiteSearchSection.ranked([mixed, preview, clips], terms: ["moon"])
    XCTAssertEqual(result.items.map(\.id), ["preview", "clips", "mixed"])
    XCTAssertEqual(result.bestMatch, 0)
    XCTAssertEqual(result.bestNonPreviewMatch, 1)
    let previews = SiteSearchSection.ranked([preview, clips], terms: ["moon"])
    XCTAssertEqual(previews.bestMatch, 0)
    XCTAssertEqual(previews.bestNonPreviewMatch, 3)
  }

  func testEmptySectionRanksBelowUnmatchedResults() throws {
    let item = try work("other", "Rain", ["media": [], "previewOnly": 1])
    let unmatched = SiteSearchSection.ranked([item], terms: ["sun"])
    XCTAssertEqual(unmatched.bestMatch, 2)
    XCTAssertEqual(unmatched.bestNonPreviewMatch, 2)
    let empty = SiteSearchSection.ranked([], terms: ["sun"])
    XCTAssertTrue(empty.items.isEmpty)
    XCTAssertEqual(empty.bestMatch, 3)
    XCTAssertEqual(empty.bestNonPreviewMatch, 3)
  }

  func testAutomaticTranslationRequiresOptInAndANonemptyOriginal() {
    let off = AggregateSearch.searchPlan(keyword: "  Snow\n", translatedKeywords: [], autoTranslate: false)
    XCTAssertEqual(off.words, ["Snow"])
    XCTAssertFalse(off.autoTranslate)
    let on = AggregateSearch.searchPlan(keyword: "  Snow\n", translatedKeywords: [" ", "snow", " SNOW "], autoTranslate: true)
    XCTAssertEqual(on.words, ["Snow"])
    XCTAssertTrue(on.autoTranslate)
    let blank = AggregateSearch.searchPlan(keyword: "\t\n", translatedKeywords: ["stale"], autoTranslate: true)
    XCTAssertTrue(blank.words.isEmpty)
    XCTAssertFalse(blank.autoTranslate)
  }

  func testManualTranslationsDisableAutomaticTranslationAndLimitUniqueTerms() {
    let plan = AggregateSearch.searchPlan(
      keyword: " 云朵 ",
      translatedKeywords: ["", "云朵", " Cloud\n", "CLOUD", "雲", "구름", "سحابة", "nube",
                           "облако", "nuage", "Wolke", "extra"],
      autoTranslate: true)
    XCTAssertFalse(plan.autoTranslate)
    XCTAssertEqual(plan.words, ["云朵", "Cloud", "雲", "구름", "سحابة", "nube", "облако", "nuage", "Wolke"])
  }
}
