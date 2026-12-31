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


public enum WebLoginIssue: Error {
  case pageChanged, incompleteSession
}

/// The catalog and the settings sheet use the same decision. Cookie fields
/// describe the adapter's input, not an alternative form to show to the user.
public enum SiteLoginMethod: String, Codable, Sendable {
  case web, telegramWeb, password, session, unavailable

  init(type: String?, loginUrl: String?, cookieUrl: String?, usesStorage: Bool, hasFields: Bool) {
    if type == "cookies", !usesStorage, [loginUrl, cookieUrl].allSatisfy({
      guard let text = $0, let url = URL(string: text) else { return false }
      return SiteLoginForm.webHost(url) != nil
    }) {
      self = .web
    } else if type == "session", loginUrl == TelegramWeb.home.absoluteString {
      // Also handles upgrades where the old manifest still contains a session field.
      self = .telegramWeb
    } else if type == "password", hasFields {
      self = .password
    } else if type == "session", hasFields {
      self = .session
    } else {
      self = .unavailable
    }
  }

  public var usesForm: Bool { self == .password || self == .session }
}

/// No usernames, secrets or server responses are cached in the account list.
public enum SiteAccountState: Equatable, Sendable {
  case unchecked, signedOut, signedIn, expired, unverified, checkFailed

  func checked(_ account: SiteAccount) -> Self {
    if account.loggedIn { return .signedIn }
    return account.configured || self == .signedIn || self == .expired ? .expired : .signedOut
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

  public var method: SiteLoginMethod {
    SiteLoginMethod(type: type, loginUrl: loginUrl, cookieUrl: cookieUrl,
                    usesStorage: localStorageKeys?.isEmpty == false, hasFields: fields?.isEmpty == false)
  }
  public var canOpenWebLogin: Bool { method == .web }

  /// Retry a password form without retaining passwords, OTPs, tokens or unknown fields.
  public func retryValues(_ submitted: [String: String]) -> [String: String] {
    guard method == .password else { return [:] }
    var result: [String: String] = [:]
    for field in fields ?? [] where field.secret != true {
      switch field.key.lowercased() {
      case "username", "user", "email", "account", "login": result[field.key] = submitted[field.key]
      default: continue
      }
    }
    return result
  }

  fileprivate static func webHost(_ url: URL) -> String? {
    guard url.scheme?.lowercased() == "https", (url.port ?? 443) == 443,
          url.user == nil, url.password == nil, let host = url.host?.lowercased(),
          !host.isEmpty else { return nil }
    return host
  }

  /// Identity providers are navigation-only. Only the source grant can authorize import.
  func permitsProvider(_ url: URL) -> Bool {
    guard let host = Self.webHost(url), !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
          let suffix = host.split(separator: ".").last,
          suffix.contains(where: { $0.isLetter }), !host.contains(":") else { return false }
    return (loginDomains ?? []).contains { declared in
      let domain = declared.lowercased()
      return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
        && (host == domain || host.hasSuffix("." + domain))
    }
  }

  /// Keep the entire target session for HTTP requests, but only pass the declared
  /// fields to adapters that must also initialize their own account state.
  func webSubmission(_ cookies: [HTTPCookie], at target: URL, now: Date = Date()) throws
    -> (cookies: [HTTPCookie], fields: [String: String]?) {
    guard canOpenWebLogin, target == URL(string: cookieUrl ?? ""), let host = Self.webHost(target) else {
      throw SourceFailure.LoginRequired
    }
    let scoped = cookies.filter { cookie in
      (cookie.expiresDate.map { $0 > now } ?? true)
        && SiteWindowCookies.matches(cookie, host: host, url: target)
    }
    let usable = scoped.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    let required = Set(requiredCookies ?? [])
    guard !usable.isEmpty, required.isSubset(of: Set(usable.map(\.name))) else {
      throw SourceFailure.LoginRequired
    }
    guard !required.isEmpty, let fields, !fields.isEmpty else { return (scoped, nil) }
    let keys = Set(fields.map(\.key))
    // WebKit returns an unordered store. Prefer the most specific path if a
    // site uses the same cookie name in several sections of its website.
    let candidates = usable.filter { keys.contains($0.name) }.sorted {
      if $0.path.count != $1.path.count { return $0.path.count > $1.path.count }
      if $0.domain.lowercased() == host { return $1.domain.lowercased() != host }
      if $1.domain.lowercased() == host { return false }
      return $0.domain.count > $1.domain.count
    }
    let values = Dictionary(candidates.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
    guard accepts(values) else { throw SourceFailure.LoginRequired }
    return (scoped, values)
  }

  /// A single-page login can finish rendering before WebKit commits all of
  /// its response cookies. Retry the local snapshot only, never the login.
  @MainActor func readWebSubmission(at target: URL, validPage: () -> Bool,
                                   read: () async throws -> [HTTPCookie]) async throws
    -> (cookies: [HTTPCookie], fields: [String: String]?) {
    for delay in [0, 120, 260, 500] {
      if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
      try Task.checkCancellation()
      guard validPage() else { throw WebLoginIssue.pageChanged }
      let cookies = try await read()
      try Task.checkCancellation()
      guard validPage() else { throw WebLoginIssue.pageChanged }
      do {
        return try webSubmission(cookies, at: target)
      } catch SourceFailure.LoginRequired {
        guard let requiredCookies, !requiredCookies.isEmpty else { break }
      }
    }
    throw WebLoginIssue.incompleteSession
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
  public let version: String?
  public let login: SiteLoginForm?
  public let options: [PluginOption]
  public let checksAccount: Bool
  public let state: SiteOptionState
  private let copy: CopyCatalog
  public func localized(_ key: String) -> String { copy.text(key: key, params: [:]) }

  init(manifest raw: String, locale: String, state: SiteOptionState, management: Bool) throws {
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
    version = fields["version"] as? String
    name = manifest.name; login = manifest.account
    options = (manifest.settings ?? []).filter { option in
      // No raw cookie paste or alternate account provisioning in settings.
      guard option.key != "siteCookieImport", option.key != "managedAccount" else { return false }
      return !management || (option.secret != true && option.type != "password")
    }
    self.state = state
    checksAccount = (fields["capabilities"] as? [String: Any])?["status"] as? Bool == true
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

  public func accountState(_ source: String) -> SiteAccountState {
    accountStates[source] ?? .unchecked
  }

  // A display hint only. Never restore authentication, skip an account check
  // or send a request using this file. Sessions themselves belong to the core.
  private var accountHint91: URL { directory.appendingPathComponent("local-account-91.json") }
  private struct AccountHint91: Codable {
    let name: String
    let time: Date
  }

  private func remember91(_ name: String) {
    guard name.isEmpty || name.wholeMatch(of: /[\p{L}\p{N}_-]{1,48}/) != nil else { return }
    do {
      let data = try JSONEncoder().encode(AccountHint91(name: name, time: Date()))
      var url = accountHint91
      #if os(iOS)
      try data.write(to: url, options: [.atomic, .completeFileProtection])
      #else
      try data.write(to: url, options: .atomic)
      #endif
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try url.setResourceValues(values)
    } catch { try? FileManager.default.removeItem(at: accountHint91) }
  }

  private func last91Name() -> String? {
    guard let data = try? Data(contentsOf: accountHint91), data.count < 1024,
          let hint = try? JSONDecoder().decode(AccountHint91.self, from: data),
          (0...86400).contains(-hint.time.timeIntervalSinceNow),
          hint.name.isEmpty || hint.name.wholeMatch(of: /[\p{L}\p{N}_-]{1,48}/) != nil else { return nil }
    return hint.name
  }

  func recordAccountState(_ state: SiteAccountState, source: String) {
    if source == "porn91", state != .signedIn { try? FileManager.default.removeItem(at: accountHint91) }
    accountChecks[source] = nil
    webLoginConfirmedAt[source] = nil
    webAccountNames[source] = nil
    accountStates[source] = state
  }

  func confirmWebAccount(source: String, name: String) -> SiteAccount {
    recordAccountState(.signedIn, source: source)
    webLoginConfirmedAt[source] = .now
    webAccountNames[source] = name
    if source == "porn91" { remember91(name) }
    return SiteAccount(loggedIn: true, name: name, configured: true)
  }

  /// A failed status probe is not evidence of logout. This hint is deliberately
  /// separate from the authenticated result and is never used by content reads.
  public func savedWebAccountName(_ source: String) -> String? {
    guard accountState(source) == .checkFailed else { return nil }
    return webAccountNames[source] ?? (source == "porn91" ? last91Name() : nil)
  }

  public func currentSiteAccount(_ library: SourceLibrary, source: String, automatic: Bool = false) async throws -> SiteAccount {
    // Reopening settings immediately after Done must not repeat the very
    // request that may return a separate verification page. Manual checks
    // and sign-out invalidate the short-lived confirmation immediately.
    if automatic, accountState(source) == .signedIn, let confirmed = webLoginConfirmedAt[source],
       confirmed.duration(to: .now) < .seconds(600) {
      return SiteAccount(loggedIn: true, name: webAccountNames[source] ?? "", configured: true)
    }
    webLoginConfirmedAt[source] = nil
    let root = directory
    let checking = UUID()
    accountChecks[source] = checking
    defer { if accountChecks[source] == checking { accountChecks[source] = nil } }
    do {
      let result = try await run { _, request in
        try library.service(directory: root, request: request).siteAccount(source: source, request: request)
      }
      try Task.checkCancellation()
      guard accountChecks[source] == checking else { throw CancellationError() }
      if source == "porn91", result.loggedIn {
        return confirmWebAccount(source: source, name: result.name)
      }
      recordAccountState(accountState(source).checked(result), source: source)
      return result
    } catch {
      if accountChecks[source] == checking, !Task.isCancelled, !(error is CancellationError) {
        if case SourceFailure.LoginRequired = error {
          recordAccountState(accountState(source).checked(SiteAccount(loggedIn: false, name: "", configured: false)), source: source)
        } else if case SourceFailure.Cancelled = error {
          throw error
        } else {
          accountStates[source] = .checkFailed
        }
      }
      throw error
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
    guard account.loggedIn else { throw SourceFailure.LoginRequired }
    recordAccountState(.signedIn, source: source)
    await MainActor.run { NotificationCenter.default.post(name: .parkSiteAccountChanged, object: source) }
    return account
  }

  public func signOut(_ library: SourceLibrary, source: String) async throws {
    let root = directory
    try await run { _, request in
      try library.service(directory: root, request: request).signOut(source: source, request: request)
    }
    recordAccountState(.signedOut, source: source)
    try await SiteBrowserCookies.clear(source)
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

  /// 91's mobile homepage renders the account bar above the main navigation.
  /// Evaluate in WebKit's isolated world. Only an authenticated display name
  /// may accompany the proof. No login history, mailbox or URLs are returned.
  static let account91Proof = #"""
    (() => {
      if (location.origin !== 'https://91porn.com' || !/^\/(?:index\.php)?$/.test(location.pathname) ||
          shown('form[action*="login.php"], [aria-modal="true"], dialog[open]')) return false;
      let exit = false, mailbox = false;
      const names = new Set();
      for (const el of document.querySelectorAll('a, button, [role="button"]')) {
        if (!el.innerText || el.closest('article, [role="article"], .comments, footer')) continue;
        const label = el.innerText.replace(/\s+/g, '');
        if (!label || label.length > 12 || !visible(el)) continue;
        if (/^(登录|登錄|登入|login|signin)$/i.test(label)) return false;
        if (!/^(退出(?:登录|登錄)?|登出|注销|註銷|logout|signout)$/i.test(label)) continue;
        if (el.protocol && el.protocol !== 'javascript:' && el.origin !== location.origin) continue;
        exit = true;
        const bar = el.parentElement?.innerText ?? '';
        if (bar.length < 160 && /[（(]\s*\d+\s*[）)]/.test(bar)) {
          mailbox = true;
          const found = /^([\p{L}\p{N}_-]{1,48})\s*(?:[✉📧📩]\uFE0F?)?\s*[（(]\s*\d+\s*[）)]\s*(?:退\s*出(?:登[录錄])?|登出|注销|註銷|log\s*out|sign\s*out)$/iu.exec(bar.trim());
          if (found) names.add(found[1]);
        }
      }
      if (!exit) return false;
      const text = document.body.innerText.replace(/\s+/g, '');
      if (/请确认您已满|請確認您已滿|atleast18years/i.test(text)) return false;
      if (!(/最[后後]登[录錄入]本站的?[时時][间間]/.test(text) &&
        /[帐账帳賬][号號]在其[它他][设設][备備]登[录錄入]情[况況]/.test(text) &&
        (mailbox || /[您你]已[经經]?有\d+[个個条條]?新(?:消息|訊息)/.test(text)))) return false;
      for (const node of document.querySelectorAll('h1,h2,h3,h4,h5,h6,.panel-heading,.panel-title,div')) {
        if (node.matches('div:not(.panel-heading):not(.panel-title)') &&
            !/用[户戶][状狀][态態]/.test(node.nextElementSibling?.textContent?.trim().slice(0,24) || '')) continue;
        if (node.closest('article, [role=article], .comments, .comment-body, .video-item, #v_desc, .thumbnail, footer, aside, form, .modal') || !visible(node)) continue;
        const heading = /^(?:欢迎|歡迎|welcome)\s*[,，]\s*([\p{L}\p{N}_-]{1,48})$/iu.exec(node.innerText.trim());
        if (heading) names.add(heading[1]);
      }
      return {name: names.size === 1 ? [...names][0] : ''};
    })()
    """#

  func permits(_ address: URL, subframe: Bool) -> Bool {
    guard grant.active() else { return false }
    if subframe && SitePagePolicy.isInlineFrame(address) { return true }
    guard let host = SiteLoginForm.webHost(address) else { return false }
    if grant.allows(address: address.absoluteString) { return true }
    if subframe && ["challenges.cloudflare.com", "www.google.com", "www.recaptcha.net",
                    "newassets.hcaptcha.com", "hcaptcha.com"].contains(host) { return true }
    return form.permitsProvider(address)
  }

  public func canFinish(at url: URL) -> Bool {
    grant.allows(address: url.absoluteString) && permits(url, subframe: false)
  }

  @MainActor public func prepare(_ view: WKWebView) async throws -> URLRequest {
    guard canFinish(at: start) else { throw SourceFailure.Cancelled }
    guard !view.configuration.websiteDataStore.isPersistent else { throw SourceFailure.Unsupported }
    try SiteWindowCookies.configureProxy(grant.proxyUrl(), in: view)
    view.customUserAgent = grant.userAgent()
    let store = view.configuration.websiteDataStore.httpCookieStore
    for entry in try grant.forWebview() {
      guard let url = URL(string: entry.address), canFinish(at: url) else { continue }
      for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": entry.header], for: url) {
        await store.setCookie(cookie)
      }
    }
    try Task.checkCancellation()
    guard grant.active() else { throw SourceFailure.Cancelled }
    var request = URLRequest(url: start)
    // A sign-in may redirect to a third party. Never attach private API headers.
    for (name, value) in try grant.requestHeaders() where ["accept", "accept-language"].contains(name.lowercased()) {
      request.setValue(value, forHTTPHeaderField: name)
    }
    return request
  }

  /// Called only by the visible window's Done button. No access to Safari, form
  /// contents, provider cookies, JavaScript storage, or other apps' web sessions.
  @MainActor public func finish(in view: WKWebView, session: ProgressSession, library: SourceLibrary) async throws -> SiteAccount? {
    guard !view.isLoading, let page = view.url, canFinish(at: page),
          let host = target.host?.lowercased(), canFinish(at: target),
          !view.configuration.websiteDataStore.isPersistent else {
      throw WebLoginIssue.pageChanged
    }
    func validPage() -> Bool {
      view.url == page && !view.isLoading && canFinish(at: page)
    }
    let store = view.configuration.websiteDataStore.httpCookieStore
    let loginSource = checksAccount && page.host?.lowercased() == host && host == "91porn.com" && target == start
      ? source : nil
    var verifiedName: String?
    let submission = try await form.readWebSubmission(at: target, validPage: validPage) {
      let inspection = try await SiteWindowCookies.inspectDocument(in: view, loginSource: loginSource)
      verifiedName = inspection.signedIn ? inspection.name : nil
      switch inspection.state {
      case .ready: break
      case .login where checksAccount: break
      case .pending: throw SourceFailure.ConfirmationRequired
      case .unavailable: throw WebLoginIssue.pageChanged
      case .login: throw SourceFailure.LoginRequired
      }
      guard validPage() else { throw WebLoginIssue.pageChanged }
      return await withCheckedContinuation { done in
        store.getAllCookies { done.resume(returning: $0) }
      }
    }
    let agent = try await SiteWindowCookies.userAgent(in: view)
    let rows = SiteWindowCookies.headers(submission.cookies, host: host, url: target)
    try Task.checkCancellation()
    guard validPage(), !rows.isEmpty else { throw WebLoginIssue.pageChanged }
    // Account adapters can make authenticated requests during login. Install the
    // matching browser session before those requests, while this grant is active.
    try await session.run { _, _ in
      try grant.finishVerification(address: target.absoluteString, cookies: rows, userAgent: agent)
    }
    // The next account or detail read must use the newly saved site cookies.
    VerifiedSiteSession.discardPreLoginSession(source: source)
    if source == "porn91" { await session.recordAccountState(.unchecked, source: source) }
    try Task.checkCancellation()
    guard validPage() else { throw WebLoginIssue.pageChanged }
    if let values = submission.fields {
      return try await session.signIn(library, source: source, values: values)
    }
    let account: SiteAccount?
    if let verifiedName {
      account = await session.confirmWebAccount(source: source, name: verifiedName)
    } else if checksAccount {
      let result = try await session.currentSiteAccount(library, source: source)
      guard result.loggedIn else { throw SourceFailure.LoginRequired }
      account = result
    } else {
      // The source can use its session but has no endpoint for checking identity.
      account = nil
      await session.recordAccountState(.unverified, source: source)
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
