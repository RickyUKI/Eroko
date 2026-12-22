import Foundation

public enum SitePagePolicy: Sendable {
  case login(SiteLoginWindow)
  case verification(URL)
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
    case .verification(let url), .confirmation(let url): return url
    case .game(let game): return URL(string: game.url())
    case .video(let video): return URL(string: video.url())
    }
  }

  public func permits(_ address: URL?, subframe: Bool = false) -> Bool {
    guard let address else { return false }
    switch self {
    case .login(let window):
      return window.permits(address, subframe: subframe)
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

  public func resourceRules() throws -> String {
    guard let url, permits(url), let host = url.host else { throw SiteReadError.malformed }
    func rule(_ pattern: String, _ action: String) -> [String: [String: String]] {
      ["trigger": ["url-filter": pattern], "action": ["type": action]]
    }
    var rules = [rule(".*", "block")]
    switch self {
    case .verification, .login:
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
    case .confirmation, .verification:
      if case .verification = self {
        var resources = Self.widgetPaths
        resources["www.gstatic.com"] = "/recaptcha/"
        resources["js.hcaptcha.com"] = "/"
        for (domain, path) in resources.sorted(by: { $0.key < $1.key }) {
          let pattern = "^https://" + NSRegularExpression.escapedPattern(for: domain) + "(:443)?" + path
          rules.append(rule(pattern, "ignore-previous-rules"))
        }
      }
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
    return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
  }
}
