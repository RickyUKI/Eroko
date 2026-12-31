import WebKit
import XCTest
@testable import ParkCore

final class Original91PagePolicyTests: XCTestCase {
  private let work = URL(string: "https://91porn.com/view_video.php?viewkey=Test123")!

  func testOnlyCurrentWorkAndVerificationFrames() throws {
    let policy = SitePagePolicy.original91(work)
    XCTAssertEqual(policy.url, work)
    XCTAssertTrue(policy.permits(work))
    XCTAssertFalse(policy.permits(work, subframe: true))
    for value in ["about:blank", "about:srcdoc", "https://challenges.cloudflare.com/widget",
                  "https://www.google.com/recaptcha/api2/anchor"] {
      let frame = try XCTUnwrap(URL(string: value))
      XCTAssertTrue(policy.permits(frame, subframe: true), value)
      XCTAssertFalse(policy.permits(frame), value)
    }
    for value in ["https://91porn.com/view_video.php?viewkey=Other123", "https://91porn.com/account",
                  "https://www.google.com/account", "https://cdn.example.org/movie.mp4",
                  "https://user@challenges.cloudflare.com/widget"] {
      XCTAssertFalse(policy.permits(URL(string: value)), value)
      XCTAssertFalse(policy.permits(URL(string: value), subframe: true), value)
    }
    for value in ["http://91porn.com/view_video.php?viewkey=Test123", "https://91porn.com/",
                  "https://other.example.org/view_video.php?viewkey=Test123",
                  work.absoluteString + "&extra=1", work.absoluteString + "#other"] {
      let url = try XCTUnwrap(URL(string: value))
      let invalid = SitePagePolicy.original91(url)
      XCTAssertFalse(invalid.permits(url))
      XCTAssertThrowsError(try invalid.resourceRules())
    }
  }

  func testOnlyMediaAndHLSMayLoadFromCDNWithoutCookies() throws {
    let rules = try ResourceRules(.original91(work))
    let verification = try ResourceRules(.verification(work))
    for (url, type) in [
      ("https://cdn.example.org/path/movie.mp4?sig=a", "media"),
      ("https://media.91porn.com/master.m3u8?sig=a", "raw"),
      ("https://cdn.example.org:443/stream/chunk.ts", "raw"),
      ("https://cdn.example.org/stream/init.mp4", "raw"),
      ("https://cdn.example.org/stream/segment.m4s?part=3", "raw")
    ] {
      XCTAssertEqual(rules.access(url, type), .withoutCookies, url)
      XCTAssertEqual(verification.access(url, type), .blocked, url)
      for other in ["script", "document", "image", "style-sheet"] {
        XCTAssertEqual(rules.access(url, other), .blocked, other)
      }
    }
    for value in ["http://cdn.example.org/a.ts", "https://user:pass@cdn.example.org/a.ts",
                  "https://cdn.example.org:8080/a.ts", "https://127.0.0.1/a.ts",
                  "https://[::1]/a.ts", "https://localhost/a.ts", "https://server.local/a.ts",
                  "https://media.home.arpa/a.ts", "https://cdn.example.org/a.ts?x=1&sessionid=abc"] {
      for type in ["raw", "media"] { XCTAssertEqual(rules.access(value, type), .blocked, value) }
    }
    for value in ["player.js", "master.m3u8.js", "embed.html?next=movie.mp4", "api/messages"] {
      XCTAssertEqual(rules.access("https://cdn.example.org/" + value, "raw"), .blocked)
    }
    XCTAssertEqual(rules.access("https://91porn.com/player.js", "script"), .allowed)
    XCTAssertEqual(rules.access("https://91porn.com/a.mp4", "media"), .allowed)
    XCTAssertEqual(rules.access("https://challenges.cloudflare.com/widget", "document"), .allowed)
  }

  @MainActor func testCompiledRulesReuseOnlyIdenticalPolicies() async throws {
    let another = try XCTUnwrap(URL(string: "https://91porn.com/view_video.php?viewkey=Other123"))
    let first = try await SitePagePolicy.original91(work).compiledResourceRules()
    let second = try await SitePagePolicy.original91(another).compiledResourceRules()
    let verification = try await SitePagePolicy.verification(work).compiledResourceRules()
    XCTAssertTrue(first === second)
    XCTAssertNotEqual(first.identifier, verification.identifier)
    XCTAssertFalse(first.identifier.contains("Test123"))
    XCTAssertFalse(first.identifier.contains("91porn"))
    let invalid = try XCTUnwrap(URL(string: "https://91porn.com/account"))
    do {
      _ = try await SitePagePolicy.original91(invalid).compiledResourceRules()
      XCTFail("Previously cached rules must not authorize another URL")
    } catch SiteReadError.malformed {}
  }

  @MainActor func testOriginalRulesCompileInWebKit() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
    let json = try SitePagePolicy.original91(work).resourceRules()
    let _: WKContentRuleList = try await withCheckedThrowingContinuation { result in
      store.compileContentRuleList(forIdentifier: "original91", encodedContentRuleList: json) { list, error in
        if let list { result.resume(returning: list) }
        else { result.resume(throwing: error ?? SiteReadError.malformed) }
      }
    }
  }

  private struct ResourceRules {
    enum Access { case blocked, allowed, withoutCookies }
    let rules: [[String: [String: Any]]]
    init(_ policy: SitePagePolicy) throws {
      let data = Data(try policy.resourceRules().utf8)
      rules = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: [String: Any]]])
    }
    func access(_ url: String, _ type: String) -> Access {
      var access = Access.allowed
      for rule in rules {
        guard let trigger = rule["trigger"], let pattern = trigger["url-filter"] as? String,
              (trigger["resource-type"] as? [String])?.contains(type) != false,
              url.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else { continue }
        switch rule["action"]?["type"] as? String {
        case "ignore-previous-rules": access = .allowed
        case "block": access = .blocked
        case "block-cookies": if access == .allowed { access = .withoutCookies }
        default: XCTFail("Unexpected rule")
        }
      }
      return access
    }
  }
}
