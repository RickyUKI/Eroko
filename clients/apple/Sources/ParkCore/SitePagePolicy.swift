import Foundation
import CryptoKit
import WebKit

public enum SitePagePolicy: Sendable {
  case login(SiteLoginWindow)
  case verification(URL)
  case original91(URL)
  case confirmation(URL)
  case game(OnlineGame)
  case video(WebPlayback)

  // Verification providers can render a widget, never replace the original site.
  private static let widgetPaths = [
    "challenges.cloudflare.com": "/",
    "www.google.com": "/recaptcha/", "www.recaptcha.net": "/recaptcha/",
    "newassets.hcaptcha.com": "/", "hcaptcha.com": "/"
  ]

  // These documents inherit the parent frame's context. They are never
  // navigation destinations for the top-level verification or login page.
  public static func isInlineFrame(_ url: URL?) -> Bool {
    url?.absoluteString == "about:blank" || url?.absoluteString == "about:srcdoc"
  }

  public var url: URL? {
    switch self {
    case .login(let window): return window.start
    case .verification(let url), .original91(let url), .confirmation(let url): return url
    case .game(let game): return URL(string: game.url())
    case .video(let video): return URL(string: video.url())
    }
  }

  public func permits(_ address: URL?, subframe: Bool = false) -> Bool {
    guard let address else { return false }
    switch self {
    case .login(let window):
      return window.permits(address, subframe: subframe)
    case .original91(let work):
      guard VerifiedVideoPage.work(source: "porn91", address: work.absoluteString) != nil else { return false }
      if !subframe { return address.absoluteString == work.absoluteString }
      if Self.isInlineFrame(address) { return true }
      guard let host = address.host?.lowercased(), Self.widgetPaths[host] != nil else { return false }
      return SitePagePolicy.verification(work).permits(address, subframe: true)
    case .verification(let origin):
      if subframe && Self.isInlineFrame(address) { return true }
      if subframe, address.scheme == "https", let host = address.host?.lowercased(),
         let path = Self.widgetPaths[host], address.path.hasPrefix(path),
         (address.port ?? 443) == 443, address.user == nil, address.password == nil { return true }
      return SitePagePolicy.confirmation(origin).permits(address)
    case .confirmation(let origin):
      return address.scheme?.lowercased() == "https"
        && address.host?.lowercased() == origin.host?.lowercased()
        && (address.port ?? 443) == 443 && address.user == nil && address.password == nil
    case .game(let game): return game.allowsDocument(address: address.absoluteString)
    case .video(let video):
      return video.allowsNavigation(url: address.absoluteString, subframe: subframe)
    }
  }

  @MainActor public func compiledResourceRules() async throws -> WKContentRuleList {
    try await ContentRuleCache.rules(for: resourceRules())
  }

  public func resourceRules() throws -> String {
    guard let url, permits(url), let host = url.host else { throw SiteReadError.malformed }
    func rule(_ pattern: String, _ action: String, types: [String]? = nil) -> [String: [String: Any]] {
      var trigger: [String: Any] = ["url-filter": pattern]
      if let types { trigger["resource-type"] = types }
      return ["trigger": trigger, "action": ["type": action]]
    }
    var rules = [rule(".*", "block")]
    if case .original91 = self {
      // A video element requests media directly. HLS players can also fetch
      // manifests and chunks via XHR. Neither needs a CDN script or frame.
      let domain = #"^https://([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+"#
      let publicHost = domain + "[a-z][a-z]+(:443)?/"
      rules.append(rule(publicHost, "ignore-previous-rules", types: ["media"]))
      for ext in ["m3u8", "ts", "m4s", "mp4", "m4a", "m4v", "aac"] {
        let path = publicHost + #"[^?#]*\."# + ext + #"(\?[^#]*)?$"#
        rules.append(rule(path, "ignore-previous-rules", types: ["raw"]))
      }
      // Only the original host and the existing verification exceptions
      // below retain their normal cookie handling in this temporary view.
      rules.append(rule(publicHost, "block-cookies", types: ["media", "raw"]))
      for suffix in ["internal", "test", "invalid", "localhost", "local", "arpa", "lan", "onion"] {
        rules.append(rule(domain + suffix + "(:443)?/", "block"))
      }
      for key in ["__cf_", "cf_clearance", "auth", "password", "cookie", "csrf", "session", "access_token", "refresh_token"] {
        rules.append(rule(publicHost + ".*[?&]" + key, "block"))
      }
    }
    switch self {
    case .verification, .original91, .login:
      // Keep inline documents and origin-bound worker scripts usable. The
      // navigation delegate still denies blob URLs as main or child frames.
      for pattern in ["^about:blank$", "^about:srcdoc$"] {
        rules.append(rule(pattern, "ignore-previous-rules"))
      }
      for domain in Set([host, "challenges.cloudflare.com"]).sorted() {
        let prefix = "^blob:https://" + NSRegularExpression.escapedPattern(for: domain) + "(:443)?/"
        rules.append(rule(prefix, "ignore-previous-rules"))
      }
    default: break
    }
    switch self {
    case .verification, .original91:
      var resources = Self.widgetPaths
      resources["www.gstatic.com"] = "/recaptcha/"
      resources["js.hcaptcha.com"] = "/"
      for (domain, path) in resources.sorted(by: { $0.key < $1.key }) {
        let pattern = "^https://" + NSRegularExpression.escapedPattern(for: domain) + "(:443)?" + path
        rules.append(rule(pattern, "ignore-previous-rules"))
      }
      fallthrough
    case .confirmation:
      rules.append(
        rule(
          "^https://" + NSRegularExpression.escapedPattern(for: host) + "(:443)?/",
          "ignore-previous-rules"))
    case .login, .game, .video:
      let label = "[a-z0-9]([a-z0-9-]*[a-z0-9])?"
      let prefix = "^https://(" + label + "\\.)+"
      rules.append(rule(prefix + "[a-z][a-z]+(:443)?/", "ignore-previous-rules"))
      for suffix in ["internal", "test", "invalid", "localhost", "local"] {
        rules.append(rule(prefix + suffix + "(:443)?/", "block"))
      }
    }
    return String(decoding: try JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]), as: UTF8.self)
  }
}

/// Only deterministic resource rules are shared. No cookies or page URLs.
@MainActor private enum ContentRuleCache {
  private static let cache = NSCache<NSString, WKContentRuleList>()
  private static var compiling: [String: Task<WKContentRuleList, Error>] = [:]

  static func rules(for json: String) async throws -> WKContentRuleList {
    let key = "Eroko.resources." + SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
    if let hit = cache.object(forKey: key as NSString) { return hit }
    if let task = compiling[key] { return try await task.value }
    let task = Task { @MainActor () throws -> WKContentRuleList in
      guard let store = WKContentRuleListStore.default() else { throw SiteReadError.malformed }
      if let existing = try? await store.contentRuleList(forIdentifier: key) { return existing }
      guard let compiled = try await store.compileContentRuleList(forIdentifier: key, encodedContentRuleList: json)
      else { throw SiteReadError.malformed }
      return compiled
    }
    compiling[key] = task
    defer { compiling[key] = nil }
    let rules = try await task.value
    cache.countLimit = 24
    cache.setObject(rules, forKey: key as NSString)
    return rules
  }
}
