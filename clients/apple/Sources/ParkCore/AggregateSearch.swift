import Foundation
import CoreFoundation

public struct SiteQuerySuggestion: Sendable {
  public let keyword, label, subtitle: String
}

extension SiteWork {
  public var onlyPreviews: Bool {
    func marked(_ value:Any?) -> Bool {
      guard let n=value as? NSNumber,CFGetTypeID(n)==CFBooleanGetTypeID() else{return false}
      return n.boolValue
    }
    if marked(listingField("previewOnly")) {return true}
    let media=(listingField("media") as? [Any] ?? []).compactMap { $0 as? [String:Any] }
    return !media.isEmpty && media.allSatisfy { marked($0["previewOnly"]) }
  }
}

public struct SearchScope: Sendable {
  public let sites: [InstalledSite]
  public let excluded: Set<String>
  fileprivate let referenceDomains: [String: String]
}

extension ProgressSession {
  public static let searchLanguages = ["zh-CN","zh-TW","en","ja","ko","es","ru","ar"]
  public func searchTranslationTargets() async throws -> [String] {
    struct Selected: Decodable,Sendable {let translateTargets: [String]?}
    let stored=try await preferences(Selected.self).translateTargets
    return Self.searchLanguages.filter {stored?.contains($0) ?? true}
  }
  public func setSearchTranslationTargets(_ values:[String]) async throws {
    guard values.allSatisfy(Self.searchLanguages.contains) else{throw SiteReadError.malformed}
    let canonical=Self.searchLanguages.filter(values.contains)
    let raw=String(decoding:try JSONEncoder().encode(canonical),as:UTF8.self)
    try await run {store,_ in try store.savePreference(name:"translateTargets",json:raw)}
  }
  public func querySuggestions(_ library:SourceLibrary,site:InstalledSite,keyword:String,locale:String)async throws->[SiteQuerySuggestion]{
    let word=keyword.trimmingCharacters(in:.whitespacesAndNewlines)
    guard site.searchSuggestions,!word.isEmpty,word.utf8.count<=4096 else{return []}
    var dictionary:[Any]=[]
    for language in locale=="zh-Hans" ? [locale] : [locale,"zh-Hans"] {
      if let pack=try await tagDictionary(source:site.key,locale:language),
         let rows=try JSONSerialization.jsonObject(with:Data(pack.suggestions(query:word).utf8)) as? [Any],!rows.isEmpty {dictionary=rows;break}
    }
    let args=try JSONSerialization.data(withJSONObject:[word,["dictionary":dictionary]])
    let raw=try await siteRead(library,site:site.key,method:.searchSuggestions,arguments:String(decoding:args,as:UTF8.self),confirmation:nil)
    guard let rows=try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [[String:Any]] else{throw SiteReadError.malformed}
    var seen=Set<String>(),found=[SiteQuerySuggestion]()
    for row in rows {
      guard let k=row["keyword"] as? String,!k.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,seen.insert(k).inserted else{continue}
      found.append(SiteQuerySuggestion(keyword:k,label:row["label"] as? String ?? k,subtitle:row["subtitle"] as? String ?? ""))
      if found.count==20 {break}
    }
    return found
  }
  public func suggestQueries(_ library:SourceLibrary,site:InstalledSite,keyword:String,locale:String)async throws->[String]{
    try await querySuggestions(library,site:site,keyword:keyword,locale:locale).map(\.keyword)
  }
  public func searchHistory(_ scope: [String], edit: KeywordHistoryEdit = .read) async throws -> [String] {
    try await run { store, _ in try store.keywordHistory(scope: scope, edit: edit) }
  }


  public func searchScope(_ library: SourceLibrary, category: String? = nil, preferred: String? = nil, metadataOnly: Bool = false) async throws -> SearchScope {
    struct Scope: Decodable, Sendable {
      let aggregateExcluded: [String]?
      let domainOrder: [String]?
      let homeDimension: String?
      let homeMedia: String?
    }
    let settings = try await preferences(Scope.self)
    let domains = discoveryDomains(order: settings.domainOrder ?? [],
                                   dimension: settings.homeDimension ?? "all", media: settings.homeMedia ?? "all")
    let referenceCategories = category.map { [$0] } ?? domains
    var referenceDomains = [String: String]()
    let available = try await installedSites(library).filter { site in
      if metadataOnly {
        guard site.search == true || site.metadataSearch,
              let domain = referenceCategories.first(where: { site.offersReference(in: $0) }) else { return false }
        referenceDomains[site.key] = domain
        return true
      }
      return site.search == true && site.isBrowsableSite
        && (category.map { allowed in site.category == allowed } ?? domains.contains(site.category ?? ""))
    }
    if let preferred {
      let selected = preferred == "preferred" ? available.first : available.first { $0.key == preferred }
      return SearchScope(sites: selected.map { [$0] } ?? [], excluded: [], referenceDomains: referenceDomains)
    }
    return SearchScope(sites: available, excluded: Set(settings.aggregateExcluded ?? []), referenceDomains: referenceDomains)
  }

  public func setSearchExcluded(_ keys: Set<String>) async throws {
    let json = String(decoding: try JSONEncoder().encode(keys.sorted()), as: UTF8.self)
    try await run { store, _ in try store.savePreference(name: "aggregateExcluded", json: json) }
  }
}

public struct SiteSearchSection: Identifiable, Sendable {
  public let site: InstalledSite
  public var id: String { site.key }
  public fileprivate(set) var items: [SiteWork] = []
  public fileprivate(set) var terms: [String] = []
  public fileprivate(set) var bestMatch = 3
  public fileprivate(set) var bestNonPreviewMatch = 3

  // Rank once per received page, never during SwiftUI body updates.
  fileprivate mutating func rankResults() {
    let result = Self.ranked(items, terms: terms)
    items = result.items
    bestMatch = result.bestMatch
    bestNonPreviewMatch = result.bestNonPreviewMatch
  }

  static func ranked(_ items: [SiteWork], terms words: [String]) -> (items: [SiteWork], bestMatch: Int, bestNonPreviewMatch: Int) {
    let ranked = items.map { item -> (SiteWork, Int) in
      if words.contains(where: { term in
        [item.id, item.title, item.workCode ?? ""].contains { $0.caseInsensitiveCompare(term) == .orderedSame }
      }) { return (item, 0) }
      if words.contains(where: { term in
        item.title.localizedCaseInsensitiveContains(term) ||
          item.tags?.contains(where: { $0.localizedCaseInsensitiveContains(term) }) == true
      }) { return (item, 1) }
      return (item, 2)
    }.sorted { $0.1 < $1.1 }
    return (ranked.map { $0.0 }, ranked.first?.1 ?? 3,
            ranked.first(where: { !$0.0.onlyPreviews })?.1 ?? 3)
  }
  public fileprivate(set) var page = 0
  fileprivate var cursor: String?
  public fileprivate(set) var hasNext = true
  public fileprivate(set) var busy = true
  public fileprivate(set) var error: Error?
  public fileprivate(set) var total: Int?
}

/// 每次提交的检索词拥有独立的分页状态与请求。离开或提交新词时取消整个检索。
public actor AggregateSearch {
  private struct Lane {
    var page=0, cursor:String?, more=true, cursors=Set<String>()
  }
  private var lanes=[String:[String:Lane]]()
  public nonisolated let updates: AsyncStream<[SiteSearchSection]>
  private let publish: AsyncStream<[SiteSearchSection]>.Continuation
  private let session: ProgressSession
  private let library: SourceLibrary
  private let keyword: String
  private let words: [String]
  private let autoTranslate: Bool
  private let revealBlocked: Bool
  private let referenceDomains: [String: String]
  private let order: [String]
  private var rows: [String: SiteSearchSection]
  // A confirmation is bound to the exact source and translated keyword that
  // failed. The framework's ManualRead additionally pins the URL, session
  // generation, plugin digest, original arguments and one-shot read scope.
  private struct Gate {
    let word: String
    let ticket: ManualRead
  }

  private struct Pending {
    let source: String
    let gate: Gate?
  }

  private var gates: [String: Gate] = [:]
  private var pending: [Pending]
  private var running: [String: Task<Void, Never>] = [:]
  private var closed = false

  static func searchPlan(keyword: String, translatedKeywords: [String], autoTranslate: Bool) -> (words: [String], autoTranslate: Bool) {
    let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return ([], false) }
    var words = [term]
    var seen: Set<String> = [term.lowercased()]
    for raw in translatedKeywords {
      let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !word.isEmpty, seen.insert(word.lowercased()).inserted { words.append(word) }
      if words.count == 9 { break }
    }
    return (words, autoTranslate && words.count == 1)
  }

  public init(session: ProgressSession, library: SourceLibrary, keyword: String, scope: SearchScope, revealBlocked: Bool = false, translatedKeywords:[String] = [], autoTranslate: Bool = false) {
    let plan = Self.searchPlan(keyword: keyword, translatedKeywords: translatedKeywords, autoTranslate: autoTranslate)
    self.autoTranslate = plan.autoTranslate
    self.session = session
    self.library = library
    self.keyword = plan.words.first ?? ""
    self.words = plan.words
    self.revealBlocked = revealBlocked
    referenceDomains = scope.referenceDomains
    let included = self.keyword.isEmpty ? [] : scope.sites.filter { !scope.excluded.contains($0.key) }
    order = included.map(\.key)
    pending = order.map { Pending(source: $0, gate: nil) }
    rows = Dictionary(uniqueKeysWithValues: included.map { ($0.key, SiteSearchSection(site: $0)) })
    let channel = AsyncStream<[SiteSearchSection]>.makeStream(bufferingPolicy: .bufferingNewest(1))
    updates = channel.stream
    publish = channel.continuation
  }

  public func start() {
    send()
    schedule()
  }

  public func more(site: String) {
    // A generic retry, including an automatic pagination request, must not
    // turn an outstanding verification into a second unauthenticated read.
    guard gates[site] == nil else { return }
    enqueue(site, gate: nil)
  }

  /// Only the UI that completed this exact site's prompt may resume the read.
  @discardableResult
  public func more(site: String, confirmation: ManualRead) -> Bool {
    guard !closed, !Task.isCancelled, let gate = gates[site],
          gate.ticket === confirmation, confirmation.canReadAgain() else { return false }
    return enqueue(site, gate: gate)
  }

  @discardableResult
  private func enqueue(_ site: String, gate: Gate?) -> Bool {
    guard !closed, !Task.isCancelled, var row = rows[site], !row.busy, row.hasNext else { return false }
    row.busy = true
    row.error = nil
    rows[site] = row
    gates[site] = nil
    pending.append(Pending(source: site, gate: gate))
    send()
    schedule()
    return true
  }

  public func close() {
    guard !closed else { return }
    closed = true
    pending.removeAll()
    gates.removeAll()
    running.values.forEach { $0.cancel() }
    running.removeAll()
    publish.finish()
  }

  private func schedule() {
    while !closed && running.count < 6 && !pending.isEmpty {
      let item = pending.removeFirst()
      guard let row = rows[item.source] else { continue }
      running[item.source] = Task { await fetch(row, gate: item.gate) }
    }
  }

  private func fetch(_ previous: SiteSearchSection, gate: Gate?) async {
    var row = previous
    var nextLanes = lanes[row.id] ?? [:]
    var pages = [[SiteWork]]()
    var failure: Error?
    var challenge: Gate?
    // Resumption is a single original call. Do not advance any other keyword,
    // even if it shares the same host or has unconsumed pages.
    if row.terms.isEmpty {
      row.terms = words
      if autoTranslate, !row.site.searchLanguage.isEmpty,
        let translated = try? await session.searchTerms(keyword, language: row.site.searchLanguage, library: library),
        !translated.isEmpty {
        row.terms = translated
      }
    }
    let requestedWords = gate.map { [$0.word] } ?? row.terms
    for word in requestedWords {
      guard !closed, !Task.isCancelled else { return }
      var lane = nextLanes[word] ?? Lane()
      guard lane.more else { continue }
      do {
        let next = try await session.readSitePage(
          library, site: row.site, keyword: word, page: lane.page + 1, cursor: lane.cursor,
          referenceDomain: referenceDomains[row.id], confirmation: gate?.ticket,
          revealBlocked: revealBlocked, strictCursor: true)
        if let cursor = next.cursor, !cursor.isEmpty, next.hasNext, !lane.cursors.insert(cursor).inserted {
          throw SiteReadError.malformed
        }
        if row.terms.count == 1, row.page == 0, let total = next.total { row.total = total }
        lane.page += 1
        lane.cursor = next.cursor
        lane.more = next.hasNext
        nextLanes[word] = lane
        pages.append(next.items)
      } catch SiteReadError.confirmation(let read) {
        // Never launch a browser from a background search. Pause this site,
        // preserving successful lanes and leaving all other sites independent.
        challenge = Gate(word: word, ticket: read)
        break
      } catch {
        failure = error
        if error is CancellationError { break }
      }
    }
    guard !closed, !Task.isCancelled else { return }
    if !pages.isEmpty {
      var ids = Set(row.items.map(\.id))
      for i in 0..<(pages.map(\.count).max() ?? 0) {
        for page in pages where i < page.count && ids.insert(page[i].id).inserted {
          row.items.append(page[i])
        }
      }
      lanes[row.id] = nextLanes
      row.page += 1
      row.rankResults()
      row.hasNext = row.terms.contains { nextLanes[$0]?.more != false }
    }
    if let challenge {
      gates[row.id] = challenge
      row.error = SiteReadError.confirmation(challenge.ticket)
    } else if pages.isEmpty {
      row.error = failure
    }
    row.busy = false
    rows[row.id] = row
    running.removeValue(forKey: row.id)
    send()
    schedule()
  }

  private func send() {
    publish.yield(order.compactMap { rows[$0] })
  }
}
