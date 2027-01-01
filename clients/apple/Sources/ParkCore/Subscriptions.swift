import Foundation

/// Short-lived list metadata. Detail continues to use the original post and attachment data.
public struct SubscriptionPostPreview: Sendable {
  public let excerpt: String
  public let mediaCount: Int
  public let thumbnail: String?
  public let date: Date?
  public let repostAuthor: String?
  fileprivate let redacted: Bool

  init(_ post: [String: Any], locked: Bool, coverBlurred: Bool, onlyPreview: Bool) {
    let media = post["media"] as? [[String: Any]] ?? []
    let attachments = media.filter { item in
      let type = item["type"] as? String
      return type == "image" || type == "video"
    }
    mediaCount = attachments.count
    date = Self.timestamp(post["date"]) ?? Self.timestamp(post["uploaded"])
    // A caption can describe a masked attachment. Do not expose it via the
    // excerpt or the title synthesized from the first line of the post.
    redacted = locked || coverBlurred || onlyPreview || Self.restricted(post)
      || media.contains(where: Self.restricted)
    guard !redacted else {
      excerpt = ""
      thumbnail = nil
      repostAuthor = nil
      return
    }
    repostAuthor = Self.handle(post["repostedBy"]) == nil ? nil : Self.handle(post["uploader"])
    thumbnail = attachments.lazy.compactMap { Self.httpsPreview($0["preview"]) }.first
    var words = (post["text"] as? String ?? "").split(whereSeparator: \.isWhitespace)
    // X appends a short link for media. Preserve ordinary links and text-only posts.
    if !attachments.isEmpty {
      let links = Set(attachments.flatMap { [$0["url"] as? String, $0["preview"] as? String] }.compactMap { $0 })
      while let last = words.last, last.hasPrefix("https://t.co/") || last.hasPrefix("http://t.co/")
              || links.contains(String(last)) {
        words.removeLast()
      }
    }
    excerpt = String(words.joined(separator: " ").prefix(220))
  }

  private static func restricted(_ item: [String: Any]) -> Bool {
    ["locked", "blurred", "coverBlurred", "previewOnly", "sensitive", "possibly_sensitive"]
      .contains { item[$0] as? Bool == true }
  }

  private static func handle(_ value: Any?) -> String? {
    guard let value = value as? String, (1...15).contains(value.utf8.count),
          value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
    return value
  }

  private static func httpsPreview(_ value: Any?) -> String? {
    guard let address = value as? String, address.utf8.count <= 16_384,
          !address.contains("\\"), !address.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
          }),
          let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
          url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
    return address
  }

  private static func timestamp(_ value: Any?) -> Date? {
    if let raw = value as? String {
      if raw.count == 10 { return try? Date(raw, strategy: .iso8601.year().month().day()) }
      let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains("."))
      return try? iso.parse(raw)
    }
    guard !(value is Bool), let n = (value as? NSNumber)?.doubleValue else { return nil }
    let seconds = n > 99_999_999_999 ? n / 1000 : n
    guard (1...9_999_999_999).contains(seconds) else { return nil }
    return Date(timeIntervalSince1970: seconds)
  }
}

public struct SubscriptionPostSummary:Identifiable,Sendable {
  public let id,title:String
  public let preview: SubscriptionPostPreview
  public let mediaKinds:Set<String>
  public let videoIDs:[String]
  public let videoAttachments: [String: Data]
  public let hasText,onlyPreview,hasMedia:Bool
  fileprivate let origin:String
  fileprivate let raw:Data
  public func matches(_ mode:String)->Bool{
    switch mode {case "image","video":return mediaKinds.contains(mode);case "text":return !hasMedia && hasText;case "media":return hasMedia;default:return true}
  }
}
public struct SubscriptionPostBatch:Sendable {
  public let rows:[SubscriptionPostSummary]
  public let next:String?
  public let repostsUnavailable: Bool
}
public struct SubscriptionJoinedSource:Identifiable,Sendable {
  public let id,name:String
  public let creators, communities: Bool
}
public struct SubscriptionJoinedRow:Identifiable,Decodable,Sendable{
  public let id:String
  public let label:String?
}
public struct SubscriptionJoinedPage:Sendable{
  public let rows:[SubscriptionJoinedRow]
  public let next:String?

  static func decode(_ raw: String, query: String, cursor: String?) throws -> Self {
    struct Page: Decodable {
      let targets: [SubscriptionJoinedRow]
      let cursor: String?
      let hasNext, queryApplied: Bool?
    }
    let data = Data(raw.utf8)
    let decoder = JSONDecoder()
    let page: Page
    if let rows = try? decoder.decode([SubscriptionJoinedRow].self, from: data) {
      page = Page(targets: rows, cursor: nil, hasNext: false, queryApplied: false)
    } else {
      page = try decoder.decode(Page.self, from: data)
    }
    let token = page.hasNext == false ? nil : page.cursor.flatMap { $0.isEmpty ? nil : $0 }
    guard page.targets.count <= 2000, page.hasNext != true || token != nil,
          token == nil || token != cursor else { throw SiteReadError.malformed }
    var needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if needle.first == "@" || needle.first == "＠" { needle.removeFirst() }
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
    var seen = Set<String>()
    let rows = page.targets.filter { row in
      guard !row.id.isEmpty, seen.insert(row.id).inserted else { return false }
      return page.queryApplied == true || needle.isEmpty || row.id.range(of: needle, options: options) != nil
        || row.label?.range(of: needle, options: options) != nil
    }
    // The cursor advances through the source list, including pages with zero matches.
    return Self(rows: rows, next: token)
  }
}
extension ProgressSession{
  public func hasSubscriptionShorts(_ library:SourceLibrary,source:String)async throws->Bool{
    let base=directory
    return try await run{_,request in
      let manifest=try library.service(directory:base,request:request).sourceManifest(source:source,request:request)
      guard let fields=try JSONSerialization.jsonObject(with:Data(manifest.utf8)) as? [String:Any] else{throw SiteReadError.malformed}
      return fields["postShortVideos"] as? Bool==true
    }
  }
  public func joinedSources(_ library:SourceLibrary)async throws->[SubscriptionJoinedSource]{
    let base=directory
    return try await run{_,request in
      let svc=try library.service(directory:base,request:request)
      let entries = try library.discoveryRows(svc.discoverySources(request: request)) {
        try svc.pluginRegistry(request: request)
      }
      var out=[SubscriptionJoinedSource]()
      for entry in entries where entry["subscription"] as? Bool==true && entry["enabled"] as? Bool != false {
        guard let k=entry["key"] as? String else{continue}
        let raw=try svc.sourceManifest(source:k,request:request)
        guard let manifest=try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [String:Any],let spec=manifest["subscription"] as? [String:Any],spec["joinedTargets"] as? Bool==true else{continue}
        out.append(.init(id: k, name: entry["name"] as? String ?? k,
                         creators: spec["joinedCreators"] as? Bool == true,
                         communities: spec["communities"] as? Bool == true))
      }
      return out
    }
  }
  public func joinedTargets(_ library:SourceLibrary,site:SubscriptionJoinedSource,communities:Bool,query:String,cursor:String?,confirmation:ManualRead?)async throws->SubscriptionJoinedPage{
    guard !communities || site.communities else{throw SiteReadError.malformed}
    var options=["mode":"page"]
    if communities{options["kind"]="community"}
    if !query.isEmpty{options["query"]=query}
    if let cursor{options["cursor"]=cursor}
    let raw=try await siteRead(library,site:site.id,method:.subscriptionTargets,arguments:String(decoding:try JSONEncoder().encode([options]),as:UTF8.self),confirmation:confirmation)
    return try SubscriptionJoinedPage.decode(raw, query: query, cursor: cursor)
  }
  public func subscriptionSearch(_ library:SourceLibrary,site:InstalledSite,dimension:String,target:String,confirmation:ManualRead?)async throws->DetailSearchTag{
    struct Answer:Decodable{let keyword:String;let filters:[String:PluginOptionValue]}
    let arg=String(decoding:try JSONEncoder().encode([["dimension":dimension,"target":target]]),as:UTF8.self)
    let raw=try await siteRead(library,site:site.key,method:.subscriptionQuery,arguments:arg,confirmation:confirmation)
    let reply=try JSONDecoder().decode(Answer.self,from:Data(raw.utf8))
    guard !reply.keyword.isEmpty || !reply.filters.isEmpty else{throw SiteReadError.malformed}
    return DetailSearchTag(name:reply.keyword,keyword:reply.keyword,filters:reply.filters)
  }
  public func subscriptionPosts(_ library:SourceLibrary,site:InstalledSite,target:String,cursor:String?,reveal:Bool,confirmation:ManualRead?)async throws->SubscriptionPostBatch{
    let args:[Any]=[target,["cursor":cursor as Any? ?? NSNull()]]
    let raw=try await siteRead(library,site:site.key,method:.subscriptionPosts,arguments:String(decoding:try JSONSerialization.data(withJSONObject:args),as:UTF8.self),confirmation:confirmation)
    guard let batch=try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [String:Any],let items=batch["items"] as? [[String:Any]],items.count<=2000,let more=batch["hasNext"] as? Bool else{throw SiteReadError.malformed}
    let next=batch["cursor"] as? String
    guard !more || (next?.isEmpty==false && next != cursor) else{throw SiteReadError.malformed}
    var canonical=[[String:Any]]()
    for var item in items{
      guard let id=item["id"] as? String,!id.isEmpty else{throw SiteReadError.malformed}
      if (item["title"] as? String)?.isEmpty != false{item["title"]=(item["text"] as? String)?.split(separator:"\n").first.map{String($0.prefix(120))} ?? id}
      canonical.append(item)
    }
    let doc=try JSONSerialization.data(withJSONObject:["items":canonical,"hasNext":false] as [String:Any])
    let display=try await decodeSitePage(String(decoding:doc,as:UTF8.self),source:site.key,cursor:nil,revealBlocked:reveal)
    var rawByID=[String:[String:Any]]()
    for item in canonical{if let id=item["id"] as? String,rawByID[id]==nil{rawByID[id]=item}}
    var seen=Set<String>()
    let rows=try display.items.filter{seen.insert($0.id).inserted}.map{work in
      guard let obj=rawByID[work.id] else{throw SiteReadError.malformed}
      let media=obj["media"] as? [[String:Any]] ?? []
      let content = try SitePostBody(obj)
      let ids = content.blocks.compactMap { block -> String? in
        if case .video(let id, _) = block { return id }
        return nil
      }
      let preview = SubscriptionPostPreview(obj, locked: content.locked, coverBlurred: work.coverBlurred == true,
                                            onlyPreview: work.onlyPreviews)
      return SubscriptionPostSummary(
        id: work.id, title: preview.redacted ? "" : work.title, preview: preview,
        mediaKinds: Set(media.compactMap { $0["type"] as? String }), videoIDs: ids, videoAttachments: content.videos,
        hasText: !(obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        onlyPreview: work.onlyPreviews, hasMedia: !media.isEmpty, origin: site.key,
        raw: try JSONSerialization.data(withJSONObject: obj))
    }
    return SubscriptionPostBatch(rows: rows, next: more ? next : nil,
                                 repostsUnavailable: site.key == "x" && batch["repostsUnavailable"] as? Bool == true)
  }
  public func openSubscriptionPost(_ row:SubscriptionPostSummary,site:String)async throws->SiteWork{
    guard row.origin==site,let obj=try JSONSerialization.jsonObject(with:row.raw) as? [String:Any],obj["id"] as? String == row.id else{throw SiteReadError.malformed}
    return try await decodeSubscriptionPost(obj,source:site)
  }
}

public struct SubscriptionUpdates: Decodable, Sendable {
  public struct Target: Decodable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let error: String
    public let source: String
    public let target: String
    public let dimension: String
    public let notify: Bool
    public let enabled: Bool

    /// The public reader cannot determine whether the separate Web K profile is signed in.
    public var telegramPreviewUnavailable: Bool {
      enabled && source == "telegram" && dimension == "posts"
        && ["LOGIN_REQUIRED", "BLOCKED"].contains(error)
    }

    public var checkStatus: String {
      guard enabled else { return "检查已暂停" }
      if telegramPreviewUnavailable {
        return TelegramWeb.subscriptionUsername(target) == nil
          ? "公开预览不可用，请从已加入的频道中查找。" : "此频道没有公开预览，点按读取消息"
      }
      switch error {
      case "": return "检查已开启"
      case "NOT_FOUND": return "内容不存在或已被删除"
      case "HTTP": return "站点加载失败，请重试"
      case "NETWORK": return "网络连接失败"
      case "UNSUPPORTED": return "这个站点暂不支持更新订阅"
      case "LOGIN_REQUIRED": return "这个站点需要登录后才能浏览"
      case "BLOCKED": return "访问受限，请在原站检查权限"
      case "CLOUDFLARE": return "站点需要在浏览器中确认后访问"
      case "CONFIG": return "请求参数无效"
      case "PARSE": return "站点返回了无效结果"
      case "CANCELLED": return "请求已取消"
      default: return "暂时无法检查"
      }
    }
  }
  public struct Event: Decodable, Identifiable, Sendable {
    public struct Route: Decodable, Sendable {
      public let id: String
      public let workId: String
      public let chapterId: String
      public let kind: String
    }
    public let key: String
    public let title: String
    public let source: String
    public let unread: Bool
    public let createdAt: Int64
    public let route: Route
    public var id: String { key }
  }
  public let targets: [Target]
  public let events: [Event]

  /// Don't tell users to troubleshoot account access when the affected rows
  /// already offer the web viewer. Other errors still need the warning.
  public var onlyTelegramPreviewFailures: Bool {
    let failures = targets.filter { $0.enabled && !$0.error.isEmpty }
    return !failures.isEmpty && failures.allSatisfy(\.telegramPreviewUnavailable)
  }
}

extension ProgressSession {
  public func subscriptionPostTarget(event: String, source: String) async throws -> String {
    guard let target = try await run({ store, _ in try store.subscriptionPostTarget(key: event, source: source) })
    else { throw SiteReadError.malformed }
    return target
  }

  public func setSubscriptionNotifications(_ enabled: Bool, preview: Bool) async throws {
    let name = preview ? "subscriptionNotificationPreview" : "subscriptionNotifications"
    try await run { store, _ in try store.savePreference(name: name, json: enabled ? "true" : "false") }
  }

  /// 系统授权由宿主核对。提交回执按领取批次写回，旧回调不能完成后来一次领取。
  public func deliverSubscriptionNotifications(
    systemLanguage: String,
    post: @escaping @Sendable (_ id: Int32, _ title: String, _ body: String, _ includesPreview: Bool) async throws -> Void
  ) async throws {
    struct Claim: Decodable { let key: String; let claim: Int64; let id: Int32; let title: String }
    for _ in 0..<500 {
      guard try await privacySettings().permitsSubscriptionNotification else { return }
      let claimed = try await run { store, _ in try store.claimSubscriptionNotification() }
      guard let claimed else { return }
      let event = try JSONDecoder().decode(Claim.self, from: Data(claimed.utf8))
      var delivered = false
      var failure: Error?
      do {
        let settings = try await privacySettings()
        if settings.permitsSubscriptionNotification {
          let language = settings.language.flatMap { $0.isEmpty || $0 == "system" ? nil : $0 }
          let copy = try CopyCatalog(locale: language ?? systemLanguage, pluginJson: nil)
          let preview = settings.permitsNotificationPresentation(includesPreview: true)
          let title = copy.text(key: "订阅内容有更新", params: [:])
          let body = preview ? event.title : copy.text(key: "打开应用查看更新", params: [:])
          try Task.checkCancellation()
          try await post(event.id, title, body, preview)
          delivered = true
        }
      } catch { failure = error }
      let accepted = delivered
      // 系统可能已接收通知；父任务到期时仍要完成这一次数据库回执。
      try await Task {
        try await self.run { store, _ in
          try store.finishSubscriptionNotification(key: event.key, claim: event.claim, delivered: accepted)
        }
      }.value
      if let failure { throw failure }
      if !accepted { return }
    }
  }

  public func setSubscriptionHours(_ hours: Int) async throws {
    guard [0, 1, 3, 6, 12, 24].contains(hours) else { throw SiteReadError.malformed }
    try await run { store, _ in try store.savePreference(name: "subscriptionUpdateHours", json: String(hours)) }
  }

  public func subscriptionSites(_ library: SourceLibrary, locale: String) async throws -> [SubscriptionSite] {
    let root = directory
    return try await run { _, request in
      try library.service(directory: root, request: request).subscriptionSites(locale: locale, request: request)
    }
  }

  public func saveSubscription(_ library: SourceLibrary, original: String?, source: String, dimension: String,
                               input: String, label: String) async throws -> Bool {
    let root = directory
    return try await run { store, request in
      // The storage API also supports replacing an existing target. A new
      // channel from the web picker must not reset its label or notifications.
      if original == nil, source == "telegram", let handle = TelegramWeb.subscriptionUsername(input) {
        let targets = try JSONDecoder().decode([SubscriptionUpdates.Target].self, from: Data(store.subscriptionTargets().utf8))
        if targets.contains(where: {
          $0.source == source && $0.dimension == dimension && TelegramWeb.subscriptionUsername($0.target) == handle
        }) { return false }
      }
      return try library.service(directory: root, request: request).saveSubscription(
        store: store, original: original, source: source, dimension: dimension, input: input, label: label, request: request)
    }
  }

  public func setSubscriptionOption(_ id: String, check: Bool? = nil, notify: Bool? = nil) async throws {
    try await run { store, _ in try store.setSubscriptionOption(id: id, check: check, notify: notify) }
  }

  public func removeSubscription(_ id: String) async throws {
    try await run { store, _ in try store.removeSubscription(id: id) }
  }

  public func subscriptionUpdates(after: SubscriptionUpdates.Event? = nil) async throws -> SubscriptionUpdates {
    try await run { store, _ in
      let targets = try JSONDecoder().decode([SubscriptionUpdates.Target].self, from: Data(store.subscriptionTargets().utf8))
      let events = try JSONDecoder().decode([SubscriptionUpdates.Event].self, from: Data(
        store.subscriptionEventPage(afterTime: after?.createdAt, afterKey: after?.key ?? "", limit: 101).utf8))
      return SubscriptionUpdates(targets: targets, events: events)
    }
  }

  public func readAllSubscriptionEvents() async throws {
    try await run { store, _ in try store.readAllSubscriptionEvents() }
  }

  public func removeSubscriptionEvents(_ key: String?) async throws {
    try await run { store, _ in try store.removeSubscriptionEvents(key: key) }
  }

  public func readSubscriptionEvent(_ id: String) async throws {
    try await run { store, _ in try store.readSubscriptionEvent(key: id) }
  }

  public func checkSubscriptions(_ library: SourceLibrary, force: Bool) async throws -> Bool {
    let settings = try await privacySettings()
    // 后台调度共用此入口。跳过不消耗检查周期，手动检查仍可使用。
    guard settings.adultConfirmed == true, force || (settings.incognito != true && settings.subscriptionHours > 0) else { return true }
    let root = directory
    return try await run { store, request in
      struct Result: Decodable { let failed: Int }
      let result = try library.service(directory: root, request: request)
        .checkSubscriptions(store: store, force: force, request: request)
      return try JSONDecoder().decode(Result.self, from: Data(result.utf8)).failed == 0
    }
  }
}

/// One representation for inline feed posts, albums and subscriptions. Signed
/// attachment URLs stay in the active view and never enter a saved work summary.
struct SitePostBody: Sendable {
  let locked: Bool
  private(set) var hasPreviews = false
  private(set) var videos = [String: Data]()
  private(set) var blocks = [SiteArticleBlock]()

  init(_ post: [String: Any]) throws {
    locked = post["locked"] as? Bool == true
    let previewPost = post["previewOnly"] as? Bool == true
    hasPreviews = previewPost
    if let text = post["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      blocks.append(.text(text))
    }
    func value(_ field: Any?) -> String? {
      guard let text = field as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      return text
    }
    var videoIDs = Set<String>()
    for (index, item) in (post["media"] as? [[String: Any]] ?? []).enumerated() {
      let preview = value(item["preview"])
      let trial = item["previewOnly"] as? Bool == true
      let restricted = locked || item["locked"] as? Bool == true || item["blurred"] as? Bool == true
      hasPreviews = hasPreviews || trial || restricted
      // A restricted original is never handed to the gallery. Its cover can
      // still appear, masked, in the header. An unlocked trial has its own URL.
      if restricted { continue }
      if previewPost && !trial {
        if let preview { blocks.append(.image(preview)) }
        continue
      }
      switch item["type"] as? String {
      case "image":
        if let address = trial ? preview : (value(item["url"]) ?? preview) {
          blocks.append(.image(address))
        }
      case "video":
        let episode = value(item["episodeId"])
        let id = value(item["id"]) ?? episode ?? "media:\(index)"
        let direct = value(item["url"]) != nil
        let resource = item["resource"] is [String: Any]
        if trial && (!direct || resource) {
          if let preview { blocks.append(.image(preview)) }
          continue
        }
        guard direct || episode != nil || resource else {
          // Some adapters expose only an episode ID and resolve it via videos().
          if let key = value(item["id"]) {
            if videoIDs.insert(key).inserted { blocks.append(.video(id: key, preview: preview)) }
          } else if let preview { blocks.append(.image(preview)) }
          continue
        }
        guard videoIDs.insert(id).inserted else { continue }
        videos[id] = try JSONSerialization.data(withJSONObject: item)
        blocks.append(.video(id: id, preview: preview))
      default: continue
      }
    }
  }
}
