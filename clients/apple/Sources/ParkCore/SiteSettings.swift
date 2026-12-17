import Foundation
import WebKit

public extension Notification.Name {
  static let parkSiteAccountChanged = Notification.Name("ParkSiteAccountChanged")
}

/// 保留插件选项的 JSON 类型。数字、开关及多选值按原类型传回站点。
public enum PluginOptionValue: Hashable, Sendable, Codable {
  case text(String), number(Decimal), flag(Bool), list([PluginOptionValue]), none

  public init(from decoder: Decoder) throws {
    let value = try decoder.singleValueContainer()
    if value.decodeNil() { self = .none }
    else if let flag = try? value.decode(Bool.self) { self = .flag(flag) }
    else if let text = try? value.decode(String.self) { self = .text(text) }
    else if let number = try? value.decode(Decimal.self) { self = .number(number) }
    else { self = .list(try value.decode([PluginOptionValue].self)) }
  }

  public func encode(to encoder: Encoder) throws {
    var box = encoder.singleValueContainer()
    switch self {
    case .text(let x): try box.encode(x)
    case .number(let x): try box.encode(x)
    case .flag(let x): try box.encode(x)
    case .list(let x): try box.encode(x)
    case .none: try box.encodeNil()
    }
  }
}

public struct PluginOption: Decodable, Sendable, Identifiable {
  public struct Choice: Decodable, Sendable {
    public let label: String
    public let value: PluginOptionValue
  }
  public let key: String
  public let label: String?
  public let type: String?
  public let dependsOn: [String]?
  public let keywordDependent: Bool?
  public let min, max, step: Decimal?
  public let dynamic: Bool?
  public let secret: Bool?
  public let values: [Choice]?
  public let defaultValue: PluginOptionValue?
  public var id: String { key }
  private enum CodingKeys: String, CodingKey { case key, label, type, dynamic, dependsOn, keywordDependent, min, max, step, secret, values, defaultValue = "default" }

  func selection(_ previous: PluginOptionValue?) -> PluginOptionValue? {
    guard let previous, previous != .none else { return defaultValue }
    let allowed = Set((values ?? []).map(\.value))
    if type == "multi" {
      if case .list(let chosen) = previous, allowed.isEmpty || chosen.allSatisfy(allowed.contains) { return previous }
    } else if allowed.isEmpty || allowed.contains(previous) { return previous }
    return defaultValue
  }
}


public struct SiteLoginForm: Decodable, Sendable {
  public struct Field: Decodable, Identifiable, Sendable {
    public let key: String
    public let label: String?
    public let optional, secret: Bool?
    public var id: String { key }
  }
  public let title, hint, type: String?
  public let fields: [Field]?
  public let managedAccount: Bool?
  fileprivate let loginUrl, cookieUrl: String?
  fileprivate let loginDomains, requiredCookies, localStorageKeys: [String]?

  public var canOpenWebLogin: Bool {
    guard type == "cookies", localStorageKeys?.isEmpty != false else { return false }
    return [loginUrl, cookieUrl].allSatisfy {
      guard let text = $0, let url = URL(string: text) else { return false }
      return url.scheme == "https" && url.host != nil && (url.port ?? 443) == 443
        && url.user == nil && url.password == nil
    }
  }

  public func accepts(_ values: [String: String]) -> Bool {
    guard let fields, !fields.isEmpty else { return false }
    let used = Set(values.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.keys)
    return !used.isEmpty && Set(values.keys).isSubset(of: Set(fields.map(\.key)))
      && fields.allSatisfy { $0.optional == true || used.contains($0.key) }
  }
}

public struct SiteOptionState: Decodable, Sendable {
  public let values: [String: PluginOptionValue]
  public let configured: [String]
}

public struct SiteSettings: Sendable {
  public let name: String
  public let login: SiteLoginForm?
  public let options: [PluginOption]
  public let checksAccount: Bool
  public let state: SiteOptionState
  private let copy: CopyCatalog
  public func localized(_ key: String) -> String { copy.text(key: key, params: [:]) }

  fileprivate init(manifest raw: String, locale: String, state: SiteOptionState, management: Bool) throws {
    struct Manifest: Decodable {
      let name: String
      let account: SiteLoginForm?
      let settings: [PluginOption]?
    }
    let data = Data(raw.utf8)
    let manifest = try JSONDecoder().decode(Manifest.self, from: data)
    guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw SiteReadError.malformed }
    let words = try fields["i18n"].map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
    copy = try CopyCatalog(locale: locale, pluginJson: words)
    name = manifest.name; login = management ? nil : manifest.account; options = manifest.settings ?? []
    self.state = state
    checksAccount = !management && (fields["capabilities"] as? [String: Any])?["status"] as? Bool == true
  }
}

extension ProgressSession {
  public func hasSiteSettings(_ library: SourceLibrary, source: String) async throws -> Bool {
    let root = directory
    return try await run { _, request in
      let service = try library.service(directory: root, request: request)
      let raw = try service.sourceManifest(source: source, request: request)
      guard let spec = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { throw SiteReadError.malformed }
      return spec["account"] is [String: Any] || !(spec["settings"] as? [Any] ?? []).isEmpty
    }
  }

  public func siteSettings(_ library: SourceLibrary, source: String, locale: String, management: Bool = false) async throws -> SiteSettings {
    let root = directory
    return try await run { _, request in
      let service = try library.service(directory: root, request: request)
      let manifest = try management ? service.pluginManifest(key: source, request: request) : service.sourceManifest(source: source, request: request)
      let options = try management ? service.pluginOptions(source: source, request: request) : service.sourceOptions(source: source, request: request)
      let state = try JSONDecoder().decode(SiteOptionState.self, from: Data(options.utf8))
      // The account check can need a network round-trip. It must never block login.
      return try SiteSettings(manifest: manifest, locale: locale, state: state, management: management)
    }
  }

  public func currentSiteAccount(_ library: SourceLibrary, source: String) async throws -> SiteAccount {
    let root = directory
    return try await run { _, request in
      try library.service(directory: root, request: request).siteAccount(source: source, request: request)
    }
  }

  public func changeSiteOption(_ library: SourceLibrary, source: String, key: String, value: PluginOptionValue, management: Bool = false) async throws -> SiteOptionState {
    let root = directory
    let encoded = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    return try await run { _, request in
      let service = try library.service(directory: root, request: request)
      let response = try management ? service.setPluginOption(source: source, name: key, jsonValue: encoded, request: request) : service.setSourceOption(source: source, name: key, jsonValue: encoded, request: request)
      return try JSONDecoder().decode(SiteOptionState.self, from: Data(response.utf8))
    }
  }

  public func signIn(_ library: SourceLibrary, source: String, values: [String: String]) async throws -> SiteAccount {
    let root = directory
    let account = try await run { _, request in
      try library.service(directory: root, request: request).signIn(source: source, values: values, request: request)
    }
    await MainActor.run { NotificationCenter.default.post(name: .parkSiteAccountChanged, object: source) }
    return account
  }

  public func signOut(_ library: SourceLibrary, source: String) async throws {
    let root = directory
    try await run { _, request in
      try library.service(directory: root, request: request).signOut(source: source, request: request)
    }
    await MainActor.run { NotificationCenter.default.post(name: .parkSiteAccountChanged, object: source) }
  }
}

/// A login grant belongs to the installed source. Navigation to a declared identity
/// provider does not grant that provider access to the source's cookie partition.
public struct SiteLoginWindow: Sendable {
  public let start: URL
  fileprivate let source: String
  fileprivate let target: URL
  fileprivate let grant: SiteDocumentSession
  fileprivate let form: SiteLoginForm
  fileprivate let checksAccount: Bool

  func permits(_ address: URL, subframe: Bool) -> Bool {
    guard grant.active() else { return false }
    if subframe && address.absoluteString == "about:blank" { return true }
    guard address.scheme == "https", address.user == nil, address.password == nil,
          (address.port ?? 443) == 443, let host = address.host?.lowercased() else { return false }
    if grant.allows(address: address.absoluteString) { return true }
    if subframe && ["challenges.cloudflare.com", "www.google.com", "www.recaptcha.net",
                    "newassets.hcaptcha.com", "hcaptcha.com"].contains(host) { return true }
    return form.loginDomains?.contains(where: { $0.lowercased() == host }) == true
  }

  public func canFinish(at url: URL) -> Bool {
    grant.allows(address: url.absoluteString) && permits(url, subframe: false)
  }

  @MainActor public func prepare(_ view: WKWebView) async throws -> URLRequest {
    guard canFinish(at: start) else { throw SourceFailure.Cancelled }
    let store = view.configuration.websiteDataStore.httpCookieStore
    guard !view.configuration.websiteDataStore.isPersistent else { throw SourceFailure.Unsupported }
    for entry in try grant.forWebview() {
      guard let url = URL(string: entry.address), canFinish(at: url) else { continue }
      for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": entry.header], for: url) {
        await store.setCookie(cookie)
      }
    }
    try Task.checkCancellation()
    guard grant.active() else { throw SourceFailure.Cancelled }
    return URLRequest(url: start)
  }

  /// Called only by the visible window's Done button. No access to Safari, form
  /// contents, provider cookies, JavaScript storage, or other apps' web sessions.
  @MainActor public func finish(in view: WKWebView, session: ProgressSession, library: SourceLibrary) async throws -> SiteAccount? {
    guard !view.isLoading, let page = view.url, canFinish(at: page),
          let host = target.host?.lowercased(), canFinish(at: target),
          !view.configuration.websiteDataStore.isPersistent else { throw SourceFailure.LoginRequired }
    let store = view.configuration.websiteDataStore.httpCookieStore
    let cookies: [HTTPCookie] = await withCheckedContinuation { done in
      store.getAllCookies { done.resume(returning: $0) }
    }
    let scoped = cookies.filter { cookie in
      guard cookie.expiresDate.map({ $0 > Date() }) ?? true else { return false }
      return SiteWindowCookies.matches(cookie, host: host, url: target)
    }
    try Task.checkCancellation()
    guard view.url == page, !view.isLoading, canFinish(at: page), !scoped.isEmpty,
          Set(form.requiredCookies ?? []).isSubset(of: Set(scoped.map(\.name))) else {
      throw SourceFailure.LoginRequired
    }
    // Some adapters also initialize local account state in their declared
    // login method. Let that method validate only the named fields it expects.
    if let required = form.requiredCookies, !required.isEmpty {
      let keys = Set((form.fields ?? []).map(\.key))
      let values = Dictionary(scoped.filter { keys.contains($0.name) }.map { ($0.name, $0.value) },
                              uniquingKeysWith: { first, _ in first })
      guard form.accepts(values) else { throw SourceFailure.LoginRequired }
      return try await session.signIn(library, source: source, values: values)
    }
    let rows = SiteWindowCookies.headers(scoped, host: host, url: target)
    try grant.finishLogin(address: target.absoluteString, cookies: rows)
    let account: SiteAccount?
    if checksAccount {
      let result = try await session.currentSiteAccount(library, source: source)
      guard result.loggedIn else { throw SourceFailure.LoginRequired }
      account = result
    } else {
      // The source can use its session but has no endpoint for checking identity.
      account = nil
    }
    NotificationCenter.default.post(name: .parkSiteAccountChanged, object: source)
    return account
  }
}

extension ProgressSession {
  public func siteLoginWindow(_ library: SourceLibrary, source: String) async throws -> SiteLoginWindow {
    let root = directory
    return try await run { _, request in
      struct Manifest: Decodable {
        struct Capabilities: Decodable { let status: Bool? }
        let account: SiteLoginForm?
        let capabilities: Capabilities?
      }
      let service = try library.service(directory: root, request: request)
      let raw = try service.sourceManifest(source: source, request: request)
      let manifest = try JSONDecoder().decode(Manifest.self, from: Data(raw.utf8))
      guard let form = manifest.account, form.canOpenWebLogin,
            let start = URL(string: form.loginUrl ?? ""), let target = URL(string: form.cookieUrl ?? "") else {
        throw SourceFailure.Unsupported
      }
      let grant = try service.siteDocument(source: source, address: start.absoluteString, login: true, request: request)
      guard grant.allows(address: start.absoluteString), grant.allows(address: target.absoluteString) else {
        throw SourceFailure.Unsupported
      }
      return SiteLoginWindow(start: start, source: source, target: target, grant: grant, form: form,
                             checksAccount: manifest.capabilities?.status == true)
    }
  }
}
