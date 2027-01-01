import Foundation

public struct SiteChart: Sendable, Identifiable {
  public let site: InstalledSite
  public let key, label, category, section, kind, metric: String
  public let feed: String?
  let domains: [String]
  let declared: [PluginOption]
  let copy: CopyCatalog
  public var id: String { site.key + ":" + key }
  public func localized(_ label: String) -> String { copy.text(key: label, params: [:]) }

  public func owns(_ link: URL) -> Bool {
    guard let host = link.host?.lowercased(), link.scheme?.lowercased() == "https",
          link.user == nil, link.password == nil, (link.port ?? 443) == 443 else { return false }
    return domains.contains { value in
      let suffix = value.lowercased()
      return !suffix.isEmpty && (host == suffix || host.hasSuffix("." + suffix))
    }
  }

  public func workID(for row: SiteWork) -> String? {
    guard kind == "work", let feed, !feed.isEmpty else { return nil }
    let id = row.rankFields?.workID.flatMap { $0.isEmpty ? nil : $0 } ?? row.id
    return site.detail || (row.isListingPost && id == row.id) ? id : nil
  }
}

extension SiteWork {
  public var rankingKeyword: String {
    let keyword = rankFields?.keyword?.trimmingCharacters(in: .whitespacesAndNewlines)
    return keyword.flatMap { $0.isEmpty ? nil : $0 } ?? title
  }
  public var rankingPosition: Int? { rankFields?.position }
  public var rankingWorkCount: Int? {
    guard let count = rankFields?.count, count >= 0 else { return nil }
    return count
  }
  public var rankingLink: URL? {
    guard let link = rankFields?.link, let url = URL(string: link),
          url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
    return url
  }
}

public struct ChartSettings: Codable, Sendable {
  public var category, section, kind, selected: String?
  public var navigation, searchSources, detailSources: [String: String]?
  public var options: [String: [String: PluginOptionValue]]?

  public func board(in boards: [SiteChart], category newCategory: String? = nil,
                    section newSection: String? = nil, kind newKind: String? = nil) -> SiteChart? {
    guard let first = boards.first else { return nil }
    let cats = boards.filter { $0.category == (newCategory ?? category ?? "jav") }
    let rows = cats.isEmpty ? boards.filter { $0.category == first.category } : cats
    let cat = rows[0].category
    let group = [newSection, navigation?["section-" + cat], section, "market", "site"].compactMap { $0 }
      .first { value in rows.contains { $0.section == value } } ?? rows[0].section
    let within = rows.filter { $0.section == group }
    let kinds = [newKind, navigation?["kind-" + cat + "-" + group], kind, "work", "actress", "genre", "seller"]
    let type = kinds.compactMap { $0 }.first { value in within.contains { $0.kind == value } } ?? within[0].kind
    let matching = within.filter { $0.kind == type }
    let preferred = navigation?["board-" + cat + "-" + group + "-" + type] ?? selected
    return matching.first { $0.id == preferred } ?? matching.first
  }

  public func values(for board: SiteChart, definitions: [PluginOption]) -> [String: PluginOptionValue] {
    var result = [String: PluginOptionValue]()
    for option in definitions { result[option.key] = option.selection(options?[board.id]?[option.key]) }
    return result
  }

  mutating func select(_ board: SiteChart) {
    category = board.category; section = board.section; kind = board.kind; selected = board.id
    var nav = navigation ?? [:]
    nav["section-" + board.category] = board.section
    nav["kind-" + board.category + "-" + board.section] = board.kind
    nav["board-" + board.category + "-" + board.section + "-" + board.kind] = board.id
    navigation = nav
  }
}

private struct ChartPreferences: Decodable, Sendable { let rankingSelection: ChartSettings? }
private let chartWriteLock = NSLock()

extension ProgressSession {
  public func chartSettings() async throws -> ChartSettings {
    try await preferences(ChartPreferences.self).rankingSelection ?? ChartSettings()
  }

  public func rememberChart(_ board: SiteChart, values: [String: PluginOptionValue]? = nil,
                            searchSite: String? = nil, detailSite: String? = nil) async throws -> ChartSettings {
    let file = directory.appendingPathComponent("park/settings.json")
    return try await run { store, _ in
      chartWriteLock.lock()
      defer { chartWriteLock.unlock() }
      var settings: ChartSettings
      do { settings = try JSONDecoder().decode(ChartPreferences.self, from: Data(contentsOf: file)).rankingSelection ?? ChartSettings() }
      catch let error as CocoaError where error.code == .fileReadNoSuchFile { settings = ChartSettings() }
      settings.select(board)
      if let values { var map = settings.options ?? [:]; map[board.id] = values; settings.options = map }
      if let searchSite { var map = settings.searchSources ?? [:]; map[board.category] = searchSite; settings.searchSources = map }
      if let detailSite { var map = settings.detailSources ?? [:]; map[board.category] = detailSite.isEmpty ? nil : detailSite; settings.detailSources = map }
      let json = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
      try store.savePreference(name: "rankingSelection", json: json)
      return settings
    }
  }

  public func charts(_ library: SourceLibrary, locale: String) async throws -> [SiteChart] {
    let sites = try await installedSites(library)
    return try await charts(library, locale: locale, sites: sites)
  }

  public func charts(_ library: SourceLibrary, locale: String, sites: [InstalledSite]) async throws -> [SiteChart] {
    let sources = sites.filter(\.rankings)
    let root = directory
    return try await run { _, request in
      let service = try library.service(directory: root, request: request)
      var charts = [SiteChart]()
      for site in sources {
        let raw = try service.sourceManifest(source: site.key, request: request)
        guard let manifest = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let rows = manifest["rankings"] as? [[String: Any]] else { throw SiteReadError.malformed }
        let words = try manifest["i18n"].map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        let copy = try CopyCatalog(locale: locale, pluginJson: words)
        for row in rows {
          guard let key = row["key"] as? String, !key.isEmpty,
                let category = (row["category"] as? String) ?? site.category else { throw SiteReadError.malformed }
          let section = row["section"] as? String ?? (site.rankingOnly == true ? "market" : "site")
          let kind = row["kind"] as? String ?? "work"
          guard ["market","site"].contains(section), ["work","seller","actress","genre"].contains(kind) else { continue }
          let definitions = try JSONSerialization.data(withJSONObject: row["options"] ?? [])
          let options = try JSONDecoder().decode([PluginOption].self, from: definitions)
          let label = copy.text(key: row["label"] as? String ?? key, params: [:])
          let metric = copy.text(key: row["metric"] as? String ?? "", params: [:])
          charts.append(SiteChart(site: site, key: key, label: label, category: category, section: section,
                                  kind: kind, metric: metric, feed: row["feed"] as? String, domains: manifest["domains"] as? [String] ?? [], declared: options, copy: copy))
        }
      }
      return charts
    }
  }

  public func chartOptions(_ library: SourceLibrary, chart: SiteChart, confirmation: ManualRead? = nil) async throws -> [PluginOption] {
    guard chart.declared.contains(where: { $0.dynamic == true }) else { return chart.declared }
    let args = String(decoding: try JSONEncoder().encode([chart.key]), as: UTF8.self)
    let raw = try await siteRead(library, site: chart.site.key, method: .rankingOptions, arguments: args, confirmation: confirmation)
    return try JSONDecoder().decode([PluginOption].self, from: Data(raw.utf8))
  }

  public func chartPage(_ library: SourceLibrary, chart: SiteChart, page: Int, offset: Int, cursor: String?,
                        values: [String: PluginOptionValue], confirmation: ManualRead? = nil, revealBlocked: Bool = false) async throws -> SiteWorkPage {
    var request: [String: Any] = ["page": page, "offset": offset,
      "options": try JSONSerialization.jsonObject(with: JSONEncoder().encode(values))]
    request["cursor"] = cursor
    let data = try JSONSerialization.data(withJSONObject: [chart.key, request])
    let raw = try await siteRead(library, site: chart.site.key, method: .ranking,
                                 arguments: String(decoding: data, as: UTF8.self), confirmation: confirmation)
    return try await decodeSitePage(raw, source: chart.site.key, cursor: cursor, revealBlocked: revealBlocked, ranking: true)
  }
}

private func normalizedChartIdentity(_ value: String) -> String {
      value.lowercased().unicodeScalars.filter {
        !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0)
      }.map(String.init).joined()
    }

extension SiteWork {
  public func matchesChartWork(_ row: SiteWork) -> Bool {
    let titleKey = normalizedChartIdentity(title), query = normalizedChartIdentity(row.rankingKeyword)
    return (!titleKey.isEmpty && titleKey == normalizedChartIdentity(row.title)) ||
      (!query.isEmpty && (normalizedChartIdentity(id) == query ||
        listingCode.map(normalizedChartIdentity) == query))
  }
}

public struct ChartReference: Decodable, Sendable, Identifiable {
  public let id, title: String
  public let code, description: String?
  public let formattedDescription: ChartDescription
  public fileprivate(set) var originalURL:URL?
  public struct Preview: Sendable, Equatable {
    public let url: URL
    public let thumbnail: URL
  }
  public let cover: URL?
  public let previews: [Preview]
  public var imageURLs: [URL] { previews.map(\.url) }
  fileprivate let requestedURL:URL?
  private enum Keys:String,CodingKey{case id,title,code,description,url,images,cover}
  private struct Image:Decodable{
    let value:String
    let thumbnail: String?
    private enum Keys:String,CodingKey{case url,thumbnail}
    init(from decoder:Decoder)throws{
      if let single = try? decoder.singleValueContainer().decode(String.self) {
        value = single
        thumbnail = nil
      } else {
        let fields = try decoder.container(keyedBy: Keys.self)
        value = try fields.decode(String.self, forKey: .url)
        thumbnail = try? fields.decode(String.self, forKey: .thumbnail)
      }
    }
  }
  private static func image(_ address: String?) -> URL? {
    guard let address, let url = try? web(address), url.fragment == nil else { return nil }
    return url
  }

  // Fall back to the same work's cover only when the source offers no samples.
  public func gallery(fallbackCover: String? = nil) -> [Preview] {
    if !previews.isEmpty { return previews }
    guard let url = cover ?? Self.image(fallbackCover) else { return [] }
    return [Preview(url: url, thumbnail: url)]
  }

  fileprivate static func web(_ raw:String)throws->URL{
    guard raw.utf8.count<=16384,!raw.contains("\\"),!raw.unicodeScalars.contains(where:{CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)}),
          let c=URLComponents(string:raw),c.scheme=="https",c.user==nil,c.password==nil,c.port==nil,let host=c.host?.lowercased(),
          host.utf8.count<=253,host.range(of:#"^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$"#,options:.regularExpression) != nil,
          !host.hasSuffix(".local"),!host.hasSuffix(".localhost"),let url=c.url else{throw SiteReadError.malformed}
    return url
  }
  public init(from decoder:Decoder)throws{
    let c=try decoder.container(keyedBy:Keys.self)
    id=try c.decode(String.self,forKey:.id);title=try c.decode(String.self,forKey:.title)
    code=try c.decodeIfPresent(String.self,forKey:.code);description=try c.decodeIfPresent(String.self,forKey:.description)
    formattedDescription = ChartDescription(description ?? "")
    cover = Self.image(try? c.decode(String.self, forKey: .cover))
    let origin=try c.decodeIfPresent(String.self,forKey:.url) ?? ""
    requestedURL=origin.isEmpty ? nil : try Self.web(origin);originalURL=nil
    let rows=try c.decodeIfPresent([Image].self,forKey:.images) ?? []
    guard rows.count<=100 else{throw SiteReadError.malformed}
    var seen = Set<URL>()
    previews = try rows.compactMap { row in
      let url = try Self.web(row.value)
      guard url.fragment == nil, seen.insert(url).inserted else { return nil }
      return Preview(url: url, thumbnail: Self.image(row.thumbnail) ?? url)
    }
  }
  public func matches(_ row: SiteWork) -> Bool {
    let name = normalizedChartIdentity(title), keyword = normalizedChartIdentity(row.rankingKeyword)
    return (!name.isEmpty && name == normalizedChartIdentity(row.title)) ||
      (!keyword.isEmpty && code.map(normalizedChartIdentity) == keyword)
  }
}

extension ProgressSession {
  public func chartDetailSites(_ library: SourceLibrary, chart: SiteChart, charts: [SiteChart]) async throws -> [InstalledSite] {
    let sites = try await installedSites(library)
    return Self.chartDetailSites(sites, chart: chart, charts: charts)
  }

  public static func chartDetailSites(_ sites: [InstalledSite], chart: SiteChart, charts: [SiteChart]) -> [InstalledSite] {
    let sameCategory = Set(charts.lazy.filter { $0.category == chart.category }.map { $0.site.key })
    return sites.filter { site in
      (site.category == chart.category || sameCategory.contains(site.key)) &&
        ((site.metadataDetail && (site.key == chart.site.key || site.metadataSearch)) ||
          (site.rankingOnly != true && site.search == true && site.detail))
    }
  }

  public func chartReferences(_ library: SourceLibrary, site: InstalledSite, chart: SiteChart,
                              row: SiteWork, confirmation: ManualRead? = nil) async throws -> [ChartReference] {
    guard site.metadataSearch else { throw SiteReadError.malformed }
    let data = try JSONSerialization.data(withJSONObject: [row.rankingKeyword, ["category": chart.category]])
    let raw = try await siteRead(library, site: site.key, method: .metadataSearch,
                                 arguments: String(decoding: data, as: UTF8.self), confirmation: confirmation)
    return try JSONDecoder().decode([ChartReference].self, from: Data(raw.utf8))
  }

  public func chartReference(_ library: SourceLibrary, site: InstalledSite, chart: SiteChart,
                             row: SiteWork, referenceID: String, confirmation: ManualRead? = nil) async throws -> ChartReference {
    var origin: [String: String]?
    if site.key == chart.site.key && referenceID == row.id {
      var context = ["board": chart.key]
      context["url"] = row.rankingLink?.absoluteString
      origin = context
    }
    return try await referenceDetail(library, site: site, referenceID: referenceID, origin: origin, confirmation: confirmation)
  }

  public func referenceDetail(_ library: SourceLibrary, site: InstalledSite, referenceID: String,
                              origin: [String: String]? = nil, confirmation: ManualRead? = nil) async throws -> ChartReference {
    guard site.metadataDetail else { throw SiteReadError.malformed }
    var args: [Any] = [referenceID]
    if let origin { args.append(origin) }
    let data = try JSONSerialization.data(withJSONObject: args)
    let raw = try await siteRead(library, site: site.key, method: .metadataDetail,
                                 arguments: String(decoding: data, as: UTF8.self), confirmation: confirmation)
    var item = try JSONDecoder().decode(ChartReference.self, from: Data(raw.utf8))
    guard item.id == referenceID else { throw SiteReadError.malformed }
    if let url=item.requestedURL {
      let root=directory
      let manifest=try await run{_,r in try library.service(directory:root,request:r).sourceManifest(source:site.key,request:r)}
      guard let obj=try JSONSerialization.jsonObject(with:Data(manifest.utf8)) as? [String:Any],let domains=obj["domains"] as? [String],let host=url.host?.lowercased(),
            domains.contains(where:{let d=$0.lowercased();return !d.isEmpty && (host==d || host.hasSuffix("."+d))}) else{throw SiteReadError.malformed}
      item.originalURL=url
    }
    return item
  }
  public func referenceMagnets(_ library:SourceLibrary,site:InstalledSite,referenceID:String,confirmation:ManualRead?=nil)async throws->[ChartReferenceMagnet]{
    guard site.metadataMagnets,!referenceID.isEmpty else{throw SiteReadError.malformed}
    let args=String(decoding:try JSONEncoder().encode([referenceID]),as:UTF8.self)
    let raw=try await siteRead(library,site:site.key,method:.metadataMagnets,arguments:args,confirmation:confirmation)
    return try ChartReferenceMagnet.parse(raw)
  }
}
public struct ChartReferenceMagnet:Identifiable,Sendable{
  public let id,name:String
  public let url:URL
  public let info:String,tags:[String]
  static func parse(_ raw:String)throws->[Self]{
    guard let rows=try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [[String:Any]],rows.count<=500 else{throw SiteReadError.malformed}
    func text(_ obj:Any?,required:Bool=false,max:Int=4096)throws->String{
      if !required && (obj==nil || obj is NSNull){return ""}
      guard let s=obj as? String,s.utf8.count<=max,!s.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0) && $0.value != 10 && $0.value != 9 && $0.value != 13}) else{throw SiteReadError.malformed}
      let v=s.trimmingCharacters(in:.whitespacesAndNewlines);guard !required || !v.isEmpty else{throw SiteReadError.malformed};return v
    }
    var seen=Set<String>(),result:[Self]=[]
    for row in rows {
      let uri=try text(row["url"],required:true,max:16384),name=try text(row["name"],required:true)
      guard uri.lowercased().hasPrefix("magnet:?"),!uri.unicodeScalars.contains(where:{CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)}),let c=URLComponents(string:uri),c.fragment==nil,let url=c.url else{throw SiteReadError.malformed}
      let topics=(c.queryItems ?? []).filter{$0.name=="xt"}
      guard topics.count==1,let xt=topics.first?.value?.uppercased(),xt.hasPrefix("URN:BTIH:") else{throw SiteReadError.malformed}
      let value=String(xt.dropFirst(9)),id:String
      if value.count==40,value.utf8.allSatisfy({(48...57).contains($0)||(65...70).contains($0)}){id=value}
      else{
        let alphabet=Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        guard value.utf8.count==32 else{throw SiteReadError.malformed}
        var buffer:UInt32=0,bits=0,hex=""
        for byte in value.utf8{
          guard let pos=alphabet.firstIndex(of:byte) else{throw SiteReadError.malformed}
          buffer=(buffer &<< 5)|UInt32(pos);bits+=5
          if bits>=8{bits-=8;hex+=String(format:"%02X",(buffer>>bits)&255)}
        }
        id=hex
      }
      let info=try ["size","date"].map{try text(row[$0])}.filter{!$0.isEmpty}.joined(separator:" · ")
      let rawTags=row["tags"] ?? NSNull();guard rawTags is NSNull || rawTags is [Any] else{throw SiteReadError.malformed}
      let values=rawTags as? [Any] ?? [];guard values.count<=100 else{throw SiteReadError.malformed}
      let tags=try values.map{try text($0,required:true)}
      if seen.insert(id).inserted {result.append(Self(id:id,name:name,url:url,info:info,tags:tags))}
    }
    return result
  }
}

/// Layout for a catalog's text. Keep the source order, spelling and line breaks.
public struct ChartDescription: Equatable, Sendable {
  public enum Block: Equatable, Sendable {
    case heading(String), tags([String]), paragraph(String), quote(String), note(String)
  }
  public let blocks: [Block]

  public init(_ text: String) {
    var result = [Block]()
    var paragraph = [String]()
    var tags = [String]()

    func finishParagraph() {
      guard !paragraph.isEmpty else { return }
      result.append(.paragraph(paragraph.joined(separator: "\n")))
      paragraph.removeAll(keepingCapacity: true)
    }
    func finishTags() {
      guard !tags.isEmpty else { return }
      result.append(.tags(tags))
      tags = []
    }

    for raw in Self.plainText(text).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      // Only treat a whole row of hashtags as metadata. Keep URL fragments and
      // mentions in prose intact, including prose beginning with a hashtag.
      if (line.first == "#" || line.first == "＃"), !line.contains("://"),
         line.wholeMatch(of: #/(?:[#＃][^#＃\s]+\s*)+/#) != nil {
        finishParagraph()
        tags.append(contentsOf: line.matches(of: #/[#＃][^#＃\s]+/#).map { String($0.output) })
        continue
      }
      finishTags()
      if line.isEmpty {
        finishParagraph()
      } else if line.hasPrefix("【") && line.hasSuffix("】") {
        finishParagraph()
        result.append(.heading(line))
      } else if line.hasPrefix("※") {
        finishParagraph()
        result.append(.note(line))
      } else if Self.isDialogue(line) {
        finishParagraph()
        result.append(.quote(line))
      } else {
        paragraph.append(String(raw))
      }
    }
    finishParagraph()
    finishTags()
    blocks = result
  }

  private static func isDialogue(_ line: String) -> Bool {
    switch (line.first, line.last) {
    case ("「", "」"), ("『", "』"), ("“", "”"): true
    case ("\"", "\""): line.utf8.count > 1
    default: false
    }
  }

  // The runtime extracts text from HTML. Handle residual breaks and entities
  // as text only. Decode once, after breaks, so escaped examples stay literal.
  private static func plainText(_ text: String) -> String {
    var result = text
    if text.contains("<") {
      result = text.replacing(#/(?i)<br\s*\/?>/#, with: "\n")
        .replacing(#/(?i)<\/?(?:p|div|li|section|article)\s*>/#, with: "\n\n")
    }
    guard result.contains("&") else { return result }
    let names = ["amp": "&", "quot": "\"", "apos": "'", "lt": "<", "gt": ">", "nbsp": "\u{a0}"]
    return result.replacing(#/&(amp|quot|apos|lt|gt|nbsp|#[0-9]{1,7}|#[xX][0-9A-Fa-f]{1,6});/#) { match in
      if let value = names[String(match.1)] { return value }
      let hex = match.1.hasPrefix("#x") || match.1.hasPrefix("#X")
      guard let code = UInt32(match.1.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
            code >= 32 || code == 9 || code == 10 || code == 13,
            let scalar = Unicode.Scalar(code) else { return String(match.0) }
      return String(scalar)
    }
  }
}

/// The swatch is the persisted ARGB identity. Control colors are tuned
/// separately so a vibrant selection also works as text on glass.
public struct ParkAccent: Sendable {
  public let name: String
  public let seed: UInt32
  let light, dark: UInt32

  public static let choices: [Self] = [
    .init(name: "晴空", seed: 0xFF2585FA, light: 0x0064D6, dark: 0x78C4FF),
    .init(name: "湖青", seed: 0xFF00A6BB, light: 0x007881, dark: 0x46E0EF),
    .init(name: "薄荷", seed: 0xFF16BA86, light: 0x007852, dark: 0x52E5AF),
    .init(name: "琥珀", seed: 0xFFFF9B1F, light: 0xA35100, dark: 0xFFC15D),
    .init(name: "靛蓝", seed: 0xFF635BFF, light: 0x5543E1, dark: 0xB8B3FF),
    .init(name: "紫藤", seed: 0xFFA45AF6, light: 0x8737CC, dark: 0xD6A8FF),
    .init(name: "玫瑰", seed: 0xFFF13E87, light: 0xC21E65, dark: 0xFF9BC8),
    .init(name: "珊瑚", seed: 0xFFFF6355, light: 0xCD302D, dark: 0xFFAB97),
  ]
}

public enum ParkContrast {
  private static func luminance(_ rgb: UInt32) -> Double {
    func linear(_ channel: UInt32) -> Double {
      let c = Double(channel & 255) / 255
      return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb)
  }

  static func ratio(_ lhs: UInt32, _ rhs: UInt32) -> Double {
    let a = luminance(lhs), b = luminance(rhs)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }

  // Keep the selected hue, moving toward white or black only as far as
  // needed for small labels on dark material or light grouped surfaces.
  public static func readableAccent(_ seed: UInt32, dark: Bool) -> UInt32 {
    if let preset = ParkAccent.choices.first(where: { $0.seed == seed }) {
      return dark ? preset.dark : preset.light
    }
    let surface: UInt32 = dark ? 0x4A4955 : 0xF4F4FB
    let target: UInt32 = dark ? 255 : 0
    for step: UInt32 in 0...32 {
      func channel(_ shift: Int) -> UInt32 {
        let value = (seed >> shift) & 255
        return ((value * (32 - step) + target * step + 16) / 32) << shift
      }
      let mixed = channel(16) | channel(8) | channel(0)
      if ratio(mixed, surface) >= 4.5 { return mixed }
    }
    return dark ? 0xFFFFFF : 0
  }

  public static func prefersBlack(rgb: UInt32) -> Bool {
    let luminance = luminance(rgb)
    return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)
  }
}
