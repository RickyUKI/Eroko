import Foundation
import CryptoKit

public struct SiteFilterPreset: Codable, Sendable {
  public var filters: [String: PluginOptionValue]
  public var common: [String: [String: PluginOptionValue]]
  public var start: String?
  public var end: String?

  public init(filters: [String: PluginOptionValue], common: [String: [String: PluginOptionValue]],
              dates: ClosedRange<Date>?) {
    self.filters = filters
    self.common = common
    if let dates {
      let format = Self.dayFormat()
      start = format.string(from: dates.lowerBound)
      end = format.string(from: dates.upperBound)
    }
  }

  // Flutter stores local calendar days, with an optional ISO timestamp suffix.
  fileprivate static func dayFormat() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }

  public var dates: ClosedRange<Date>? {
    guard let start, let end else { return nil }
    let format = Self.dayFormat()
    guard let lower = format.date(from: String(start.prefix(10))),
          let upper = format.date(from: String(end.prefix(10))), lower <= upper else { return nil }
    return lower...upper
  }

  public func boundaries(_ rules: [String: SiteCommonRule]) -> [String: [String: String]] {
    var result: [String: [String: String]] = [:]
    for dimension in SiteCommonRule.dimensions {
      guard let rule = rules[dimension], let fields = common[dimension] else { continue }
      var row: [String: String] = [:]
      for key in rule.range {
        switch fields[key] {
        case .number(let n): row[key] = NSDecimalNumber(decimal: n).stringValue
        case .text(let text): row[key] = text
        default: break
        }
      }
      if case .text(let order) = fields["order"], rule.sort.contains(order) { row["order"] = order }
      if !row.isEmpty {
        var candidate = result
        candidate[dimension] = row
        if (try? SiteCommonRule.validated(candidate, rules: rules)) != nil { result = candidate }
      }
    }
    return result
  }

  @MainActor
  public func restored(source: String, feed: String?, keyword: String, definitions: [PluginOption],
                       preferred: DiscoveryFeedSelection? = nil,
                       directoryValues: [String: PluginOptionValue] = [:],
                       load: (SiteFilterQuery) async throws -> [PluginOption.Choice]) async throws -> [String: PluginOptionValue] {
    var pending = definitions
    var resolved = Set<String>()
    var result: [String: PluginOptionValue] = [:]
    let defaults = SiteBrowseOptions.defaults(definitions, feed: feed, preferred: preferred)
    while let index = pending.firstIndex(where: { resolved.isSuperset(of: $0.dependsOn ?? []) }) {
      try Task.checkCancellation()
      let option = pending.remove(at: index)
      let key = option.key
      resolved.insert(key)
      guard (option.dependsOn ?? []).allSatisfy({ name in
        guard let value = result[name] else { return false }
        return value != .none && value != .text("") && value != .list([])
      }) else { continue }
      if let pinned = directoryValues[key], option.secret != true, option.type != "password" {
        result[key] = pinned
        continue
      }
      result[key] = defaults[key]
      guard let previous = filters[key], option.secret != true, option.type != "password" else { continue }
      if previous == .none { result[key] = nil; continue }
      var choices = option.values ?? []
      if let query = SiteFilterQuery(source: source, feed: feed, keyword: keyword, option: option,
                                     values: result, definitions: definitions) {
        do { choices = try await load(query) }
        catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation() }
      }
      let offered = Set(choices.map(\.value))
      switch (option.type ?? "select", previous) {
      case ("number", .number(let value)):
        var n = value, integer = Decimal()
        NSDecimalRound(&integer, &n, 0, .down)
        if value >= (option.min ?? 0), option.max.map({ value <= $0 }) ?? true,
           (option.step ?? 1) < 1 || integer == value { result[key] = previous }
      case ("switch", .flag), ("text", .text): result[key] = previous
      case ("multi", .list(let values)):
        if values.allSatisfy(offered.contains) { result[key] = previous }
      case ("select", _) where offered.contains(previous): result[key] = previous
      default:
        if option.dynamic == true, let fallback = option.defaultValue, !offered.contains(fallback) {
          result[key] = nil
        }
      }
    }
    return result
  }
}

extension SiteWork {
  public static func withinDays(_ rows: [SiteWork], _ dates: ClosedRange<Date>?) -> [SiteWork] {
    guard let dates else { return rows }
    let calendar = Calendar(identifier: .gregorian)
    let format = SiteFilterPreset.dayFormat()
    return rows.filter { item in
      if let n = item.listingTimestamp {
        let seconds = abs(n) > 99_999_999_999 ? n / 1000 : n
        guard abs(seconds) <= 8_640_000_000_000 else { return false }
        return dates.contains(calendar.startOfDay(for: Date(timeIntervalSince1970: seconds)))
      }
      guard let raw = item.listingDate ?? item.uploaded,
            let date = format.date(from: String(raw.prefix(10))) else { return false }
      return dates.contains(date)
    }
  }
}

private let presetLock = NSLock()

extension ProgressSession {
  private static func presetKey(source: String, feed: String?) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return String(decoding: try encoder.encode([source, feed] as [String?]), as: UTF8.self)
  }

  private static func readPresets(_ file: URL) throws -> [String: Any] {
    do {
      let data = try Data(contentsOf: file)
      guard let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw SiteReadError.malformed
      }
      return settings["rememberedFilters"] as? [String: Any] ?? [:]
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
  }

  public func filterPreset(source: String, feed: String?) async throws -> SiteFilterPreset? {
    let file = directory.appendingPathComponent("park/settings.json")
    let key = try Self.presetKey(source: source, feed: feed)
    return try await run { _, _ in
      guard let value = try Self.readPresets(file)[key] as? [String: Any] else { return nil }
      return try? JSONDecoder().decode(SiteFilterPreset.self, from: JSONSerialization.data(withJSONObject: value))
    }
  }

  public func saveFilterPreset(source: String, feed: String?, value: SiteFilterPreset?) async throws {
    let file = directory.appendingPathComponent("park/settings.json")
    let key = try Self.presetKey(source: source, feed: feed)
    try await run { store, _ in
      presetLock.lock()
      defer { presetLock.unlock() }
      var scopes = try Self.readPresets(file)
      if let value {
        scopes[key] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
      } else if scopes.removeValue(forKey: key) == nil { return }
      let data = try JSONSerialization.data(withJSONObject: scopes)
      try store.savePreference(name: "rememberedFilters", json: String(decoding: data, as: UTF8.self))
    }
  }
}

public enum DiscoveryOrder: String, Sendable {
  case latest, popular
  case siteDefault = "default"

  public static let preferenceKey = "eroko.discovery.order"

  /// AppStorage uses this fallback only until the user chooses an order.
  public static func legacyDefault(in defaults: UserDefaults = .standard) -> Self {
    (defaults.object(forKey: "eroko.discovery.preferLatest") as? Bool) == false ? .siteDefault : .latest
  }
}

/// A complete feed request, including the selected feed's typed default filters.
public struct DiscoveryFeedSelection: Sendable {
  public let key: String
  public let values: [String: PluginOptionValue]
}

/// Discovery previews need only the local feed definitions. In particular they
/// don't need localized copy, search options, dynamic choices or account state.
private struct DiscoveryCatalog: Decodable, Sendable {
  let key: String?
  let anonymousDefaultFeed: String?
  let metadataOnly, rankingOnly: Bool?
  let feeds: [SiteBrowseOptions.Feed]?

  private static let recentFeeds = ["uploads", "recent", "latest", "new"]
  private static let popularFeeds = ["popular", "hot", "today-hot", "trending", "ranking", "rank", "toplist"]
  private static let recentSorts = ["latest", "recent", "date", "dateDescending", "newest", "new", "最新上傳"]

  func selection(defaultKey: String, order: DiscoveryOrder) -> DiscoveryFeedSelection? {
    guard order != .siteDefault, metadataOnly != true, rankingOnly != true, !defaultKey.isEmpty,
          defaultKey != anonymousDefaultFeed, let feeds,
          let entry = feeds.first(where: { $0.key == defaultKey }) else { return nil }

    if order == .popular {
      // Prefer the site's own chart to an approximation such as all-time score.
      // A "daily" feed alone could just be a list of today's uploads.
      let available = feeds.filter { $0.directory?.mode != "page" && $0.key != anonymousDefaultFeed }
      let chart = Self.popularFeeds.lazy.compactMap { name in available.first { $0.key == name } }.first
        ?? available.first { $0.key == "daily" && $0.label == "日榜" }
      let selected = chart ?? entry
      guard selected.directory?.mode != "page" else { return nil }
      return selection(for: selected, changedFeed: selected.key != entry.key, order: order, isChart: chart != nil)
    }

    // Uploads and updates take precedence over release dates. Hanime1 uses
    // "latest" for releases and AV123 uses "new" for the same thing.
    var selected = entry
    for name in Self.recentFeeds {
      guard let feed = feeds.first(where: { $0.key == name }),
            feed.directory?.mode != "page", feed.label != "最新上市" else { continue }
      selected = feed
      break
    }

    // Literotica's unfiltered category list uses /stories/new. Other sources
    // with category feeds may require choosing a single, narrower category.
    if selected.key == entry.key, key == "literotica", entry.key == "rank",
       let feed = feeds.first(where: { $0.key == "categories" }),
       let options = feed.options,
       options.contains(where: { $0.key == "category" && $0.defaultValue == .text("") }) {
      selected = feed
    }

    // The latest feed can still default to resource updates. Resolve its own
    // sort after switching feeds, without borrowing search or category options.
    return selection(for: selected, changedFeed: selected.key != entry.key, order: order)
  }

  func tabSelection(key: String, order: DiscoveryOrder) -> DiscoveryFeedSelection? {
    // A user-selected tab never navigates to another feed or changes an explicit order.
    guard order != .siteDefault, metadataOnly != true, rankingOnly != true, !key.isEmpty, key != anonymousDefaultFeed,
          !Self.popularFeeds.contains(key), !["recommended", "recommend"].contains(key),
          let selected = feeds?.first(where: { $0.key == key }) else { return nil }
    if order == .popular && (Self.recentFeeds.contains(key) || selected.directory?.mode == "page") { return nil }
    return selection(for: selected, changedFeed: false, order: order)
  }

  private func selection(for selected: SiteBrowseOptions.Feed, changedFeed: Bool,
                         order: DiscoveryOrder, isChart: Bool = false) -> DiscoveryFeedSelection? {
    let options = selected.options ?? []
    var sort: PluginOptionValue?
    if let field = options.first(where: { $0.key == "sort" }),
       field.dynamic != true, field.secret != true, field.keywordDependent != true,
       field.dependsOn?.isEmpty != false, (field.type ?? "select") == "select",
       let choices = field.values {
      let choice: PluginOptionValue?
      if order == .popular {
        var priority = ["popular", "popularity", "hot", "most-popular", "trending", "new-and-popular"]
        // A native popular feed may use an empty sort for its own ranking.
        // Only substitute views or score if it actually defaults to recent posts.
        let chronological = Self.recentSorts.contains { field.defaultValue == .text($0) }
        if !isChart || chronological {
          priority += ["views", "viewsDescending", "most-viewed", "video_viewed", "most-read",
                       "likes", "likesDescending", "score", "top-rated"]
        }
        choice = priority.first(where: { value in choices.contains { $0.value == .text(value) } }).map(PluginOptionValue.text)
      } else {
        choice = choices.first { item in Self.recentSorts.contains { item.value == .text($0) } }?.value
      }
      if choice != field.defaultValue { sort = choice }
    }
    guard changedFeed || sort != nil else { return nil }
    var values = SiteBrowseOptions.defaults(options)
    if let sort { values["sort"] = sort }
    return DiscoveryFeedSelection(key: selected.key, values: values)
  }
}

public struct SiteBrowseOptions: Sendable {
  public struct Directory: Decodable, Sendable {
    public let option: String
    public let mode: String
  }

  public struct Feed: Decodable, Sendable, Identifiable {
    public let directory: Directory?
    public let album: Bool?
    public var directoryOption: PluginOption? {
      guard let directory, ["page", "shortcut"].contains(directory.mode) else { return nil }
      return options?.first { $0.key == directory.option && $0.secret != true && ["select", "multi"].contains($0.type ?? "select") }
    }
    public var directoryKeys: Set<String> {
      guard let directoryOption else { return [] }
      var keys: Set<String> = [directoryOption.key]
      var queue = [directoryOption]
      while let option = queue.popLast() {
        for parent in option.dependsOn ?? [] where keys.insert(parent).inserted {
          if let field = options?.first(where: { $0.key == parent }) { queue.append(field) }
        }
      }
      return keys
    }

    public let key: String
    public let label: String?
    public let options: [PluginOption]?
    public let commonFilters: [String: SiteCommonRule]?
    public var id: String { key }
  }

  public let feeds: [Feed]
  public let searchFilters: [PluginOption]
  public let searchCommonFilters: [String: SiteCommonRule]
  public let hasSettings: Bool
  public let browseLayout: String?
  public let brandColor: String?
  private let copy: CopyCatalog
  private let discovery: DiscoveryCatalog

  init(manifest: String, locale: String) throws {
    struct Fields: Decodable {
      let feeds: [Feed]?
      let searchFilters: [PluginOption]?
      let searchCommonFilters: [String: SiteCommonRule]?
      let browseLayout: String?
      let color: String?
    }
    let data = Data(manifest.utf8)
    let fields = try JSONDecoder().decode(Fields.self, from: data)
    feeds = fields.feeds ?? []
    searchFilters = fields.searchFilters ?? []
    searchCommonFilters = fields.searchCommonFilters ?? [:]
    browseLayout = fields.browseLayout
    brandColor = fields.color
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    discovery = DiscoveryCatalog(key: object?["key"] as? String,
                                 anonymousDefaultFeed: object?["anonymousDefaultFeed"] as? String,
                                 metadataOnly: object?["metadataOnly"] as? Bool,
                                 rankingOnly: object?["rankingOnly"] as? Bool, feeds: feeds)
    hasSettings = object?["account"] is [String: Any] || !(object?["settings"] as? [Any] ?? []).isEmpty
    let words = try object?["i18n"].map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
    copy = try CopyCatalog(locale: locale, pluginJson: words)
  }

  public func localized(_ key: String) -> String { copy.text(key: key, params: [:]) }

  public func allowsAlbum(feed: String?, searching: Bool, filters: [String: PluginOptionValue]) -> Bool {
    if filters["content"] == .text("novel") { return false }
    if searching { return true }
    guard let feed, let selected = feeds.first(where: { $0.key == feed }) else { return false }
    return selected.album != false
  }

  /// nil preserves the site's own entry and filters.
  public func discoverySelection(defaultKey: String, order: DiscoveryOrder = .latest) -> DiscoveryFeedSelection? {
    discovery.selection(defaultKey: defaultKey, order: order)
  }

  public func tabSelection(key: String, order: DiscoveryOrder = .latest) -> DiscoveryFeedSelection? {
    discovery.tabSelection(key: key, order: order)
  }

  public static func defaults(_ options: [PluginOption], feed: String? = nil,
                              preferred: DiscoveryFeedSelection? = nil) -> [String: PluginOptionValue] {
    // Search and explicitly selected sibling feeds have their own schemas.
    if let preferred, preferred.key == feed { return preferred.values }
    return options.reduce(into: [:]) { values, option in values[option.key] = option.defaultValue }
  }

  public static func reset(_ keys: Set<String>, in options: [PluginOption], values: inout [String: PluginOptionValue]) {
    var affected = keys
    for _ in options {
      let children = options.filter { !affected.isDisjoint(with: $0.dependsOn ?? []) }.map(\.key)
      let prior = affected.count
      affected.formUnion(children)
      if prior == affected.count { break }
    }
    for option in options where affected.contains(option.key) { values[option.key] = option.defaultValue }
  }
}

public struct SiteCommonRule: Decodable, Sendable, Equatable {
  public let range, sort: Set<String>
  private enum Fields: String, CodingKey { case range, sort }

  public init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Fields.self)
    func supported(_ key: Fields, _ allowed: Set<String>) throws -> Set<String> {
      if let flag = try? fields.decode(Bool.self, forKey: key) { return flag ? allowed : [] }
      return allowed.intersection(try fields.decodeIfPresent([String].self, forKey: key) ?? [])
    }
    range = try supported(.range, ["min", "max"])
    sort = try supported(.sort, ["asc", "desc"])
  }

  public static let dimensions = ["pages", "likes", "duration", "score", "favorites"]

  public static func number(_ text: String) throws -> Decimal {
    let scanner = Scanner(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    scanner.locale = Locale(identifier: "en_US_POSIX")
    guard let n = scanner.scanDecimal(), scanner.isAtEnd, !n.isNaN else { throw SiteReadError.malformed }
    return n
  }

  public static func validated(_ draft: [String: [String: String]], rules: [String: SiteCommonRule]) throws -> [String: [String: PluginOptionValue]] {
    var result: [String: [String: PluginOptionValue]] = [:]
    var ordered = false
    for dimension in dimensions {
      guard let rule = rules[dimension], let fields = draft[dimension] else { continue }
      var record: [String: PluginOptionValue] = [:]
      for bound in rule.range {
        guard let input = fields[bound], !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
        let n = try number(input)
        guard dimension == "score" || n >= 0 else { throw SiteReadError.malformed }
        if dimension != "duration" {
          var original = n, integer = Decimal()
          NSDecimalRound(&integer, &original, 0, .down)
          guard integer == n, n >= -9_007_199_254_740_991, n <= 9_007_199_254_740_991 else { throw SiteReadError.malformed }
        }
        record[bound] = .number(n)
      }
      if case .number(let low) = record["min"], case .number(let high) = record["max"], low > high { throw SiteReadError.malformed }
      if let order = fields["order"], !order.isEmpty {
        guard !ordered, rule.sort.contains(order) else { throw SiteReadError.malformed }
        ordered = true
        record["order"] = .text(order)
      }
      if !record.isEmpty { result[dimension] = record }
    }
    return result
  }
}

public struct SiteFilterQuery: Hashable, Sendable {
  let source, scope, filter: String
  let feed, keyword: String?
  let parents: [String: PluginOptionValue]

  public init?(source: String, feed: String?, keyword: String, option: PluginOption, values: [String: PluginOptionValue], definitions: [PluginOption]) {
    guard option.dynamic == true else { return nil }
    var parents: [String: PluginOptionValue] = [:]
    for key in option.dependsOn ?? [] {
      guard let parent = definitions.first(where: { $0.key == key }), let value = values[key] else { return nil }
      let normalized: PluginOptionValue
      switch value {
      case .text(let text) where !text.isEmpty && parent.type == "number":
        guard let number = try? SiteCommonRule.number(text),
              parent.min.map({ number >= $0 }) ?? true, parent.max.map({ number <= $0 }) ?? true else { return nil }
        normalized = .number(number)
      case .text(let text) where !text.isEmpty: normalized = value
      case .number, .flag: normalized = value
      default: return nil
      }
      if parent.dynamic != true, let choices = parent.values, !choices.isEmpty,
         !choices.contains(where: { $0.value == normalized }) { return nil }
      parents[key] = normalized
    }
    self.source = source
    scope = feed == nil ? "search" : "feed"
    self.feed = feed
    self.keyword = feed == nil ? keyword : nil
    filter = option.key
    self.parents = parents
  }
}

extension ProgressSession {
  // The native identity covers plugin state, cookies, proxy and installed script.
  // Add only the local visibility rules. Never persist any of their raw values.
  private static let previewVocabularyDigest = Data(SHA256.hash(data: Data(blockVocabulary().utf8))).base64EncodedString()

  static func previewDigest(context: String, settings: [String: Any]) throws -> String {
    let keys = ["blockedWorks", "blockedAuthors", "blockedTags", "blockedTagAliases", "blockPresets"]
    let filters = settings.filter { keys.contains($0.key) }
    let data = try JSONSerialization.data(withJSONObject: [context, previewVocabularyDigest, filters] as [Any],
                                          options: [.sortedKeys])
    return Data(SHA256.hash(data: data)).base64EncodedString()
  }

  public func previewPartition(_ library: SourceLibrary, source: String) async throws -> String? {
    let root = directory
    return try await run { store, request in
      let service = try library.service(directory: root, request: request)
      guard let context = try service.homeFeedIdentity(store: store, source: source, request: request)
      else { return nil }
      let file = root.appendingPathComponent("park/settings.json")
      let settings: [String: Any]
      do {
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        else { return nil }
        settings = object
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        settings = [:]
      }
      return try Self.previewDigest(context: context, settings: settings)
    }
  }

  public func discoverySelection(_ library: SourceLibrary, site: String,
                                 defaultKey: String, order: DiscoveryOrder = .latest) async throws -> DiscoveryFeedSelection? {
    let root = directory
    return try await run { _, request in
      let service = try library.service(directory: root, request: request)
      let manifest = try service.sourceManifest(source: site, request: request)
      let catalog = try JSONDecoder().decode(DiscoveryCatalog.self, from: Data(manifest.utf8))
      return catalog.selection(defaultKey: defaultKey, order: order)
    }
  }

  public func browseOptions(_ library: SourceLibrary, site: String, locale: String) async throws -> SiteBrowseOptions {
    let root = directory
    return try await run { _, request in
      let service = try library.service(directory: root, request: request)
      return try SiteBrowseOptions(manifest: service.sourceManifest(source: site, request: request), locale: locale)
    }
  }

  public func filterChoices(_ library: SourceLibrary, query: SiteFilterQuery, confirmation: ManualRead? = nil) async throws -> [PluginOption.Choice] {
    var request: [String: Any] = ["scope": query.scope, "filter": query.filter,
      "values": try JSONSerialization.jsonObject(with: JSONEncoder().encode(query.parents))]
    request["feed"] = query.feed
    request["keyword"] = query.keyword
    let data = try JSONSerialization.data(withJSONObject: [request])
    let raw = try await siteRead(library, site: query.source, method: .filterOptions,
                                 arguments: String(decoding: data, as: UTF8.self), confirmation: confirmation)
    return try JSONDecoder().decode([PluginOption.Choice].self, from: Data(raw.utf8))
  }
}
