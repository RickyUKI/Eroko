import Foundation
import XCTest
@testable import ParkCore

final class VersionedFileCacheTests: XCTestCase {
  func testDerivedSettingsRefreshOnReplacementOrRemoval() throws {
    final class Snapshot: Sendable {
      let data: Data
      init(_ bytes: Data) { data = bytes }
    }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("settings.json")
    let cache = VersionedFileCache<Snapshot> { Snapshot($0) }
    XCTAssertEqual(try cache.read(url).data, Data("{}".utf8))
    try Data(#"{"proxy":"a"}"#.utf8).write(to: url, options: .atomic)
    let first = try cache.read(url)
    XCTAssertTrue(try cache.read(url) === first)
    let second = Data(#"{"proxy":"b"}"#.utf8)
    try second.write(to: url, options: .atomic)
    XCTAssertEqual(try cache.read(url).data, second)
    try FileManager.default.removeItem(at: url)
    XCTAssertEqual(try cache.read(url).data, Data("{}".utf8))
  }

  func testWorldbookUsesCurrentLanguageAndRetainsTranslatedNamesAndAliases() throws {
    let resources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = resources.appendingPathComponent("worldbook_terms")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: resources) }
    for (locale, name) in [("zh-Hans", "演示作品"), ("en", "Demo")] {
      let term = ["translation": name, "aliases": ["Legacy"]] as [String: Any]
      let pack: [String: Any] = ["locale": locale, "terms": ["demo": term]]
      try JSONSerialization.data(withJSONObject: pack).write(to: root.appendingPathComponent(locale + ".json"))
    }
    for (locale, name) in [("zh-Hans", "演示作品"), ("en", "Demo"), ("zh-Hans", "演示作品")] {
      let result = try WorldbookTerms.read(resources: resources, locale: locale)
      XCTAssertTrue(result.contains(name))
      XCTAssertTrue(result.contains("Legacy"))
    }
    try FileManager.default.copyItem(at: root.appendingPathComponent("en.json"), to: root.appendingPathComponent("es.json"))
    XCTAssertThrowsError(try WorldbookTerms.read(resources: resources, locale: "es"))
    XCTAssertThrowsError(try WorldbookTerms.read(resources: resources, locale: "../en"))
  }
}
