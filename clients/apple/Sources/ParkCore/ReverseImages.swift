import Foundation

public struct AppleReverseImage: Decodable, Sendable {
    public let url: String
    public let label: String?
    public let similarity: Double?
}
private struct ReverseFact: Decodable, Sendable {
    let text: String
    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        let value: String
        if box.decodeNil() { value = "" }
        else if let s = try? box.decode(String.self) { value = s }
        else if let n = try? box.decode(Decimal.self) { value = String(describing: n) }
        else if let b = try? box.decode(Bool.self) { value = b ? "true" : "false" }
        else if let rows = try? box.decode([Self].self) {
            value = rows.prefix(24).map(\.text).joined(separator: ", ")
        } else {
            let object = try box.decode([String: Self].self)
            value = object.keys.sorted().prefix(24).compactMap { key in object[key].map { key + ": " + $0.text } }.joined(separator: "; ")
        }
        text = String(value.prefix(512))
    }
}
public struct AppleReverseResult: Decodable, Sendable {
    public let title: String
    public let keyword, url, description: String?
    public let similarity: Double?
    public let uncertain: Bool?
    public let from, to: Double?
    private let installment: ReverseFact?
    private let metadata: [String: ReverseFact]?
    public var episode: String? { installment?.text }
    public var details: [String: String] {
        guard let metadata else { return [:] }
        return metadata.keys.sorted().prefix(48).reduce(into: [:]) { $0[$1] = metadata[$1]?.text }
    }
    private let matchedImages: [AppleReverseImage]?
    public var images: [AppleReverseImage] { matchedImages ?? [] }
    private enum CodingKeys: String, CodingKey {
        case title, keyword, url, description, similarity, uncertain, from, to
        case matchedImages = "images", installment = "episode", metadata = "details"
    }
}
public struct AppleReverseBatch: Sendable {
    fileprivate let query: ReverseQuery
    public let source: String
    public let rows: [AppleReverseResult]
    public let hasMore: Bool
    public var browserURL: URL? { query.browserUrl().flatMap(URL.init(string:)) }
}
public struct AppleReverseHistoryEntry: Decodable, Identifiable, Sendable {
    public let id, time: String
    public let sources: [String]
}

public extension ProgressSession {
    func reverseEngines(_ library: SourceLibrary) async throws -> [InstalledSite] {
        try await installedSites(library).filter(\.supportsReverseImage)
    }
    /// 选图、裁剪或更改引擎不应调用此方法；只在用户确认目标后提交。
    func submitReverseImage(_ library: SourceLibrary, source: String, png: Data) async throws -> AppleReverseBatch {
        let root = directory
        return try await run { _, request in
            let query = try library.service(directory: root, request: request).reverseImage(source: source, png: png, request: request)
            let rows = try JSONDecoder().decode([AppleReverseResult].self, from: Data(query.preview().utf8))
            return AppleReverseBatch(query: query, source: source, rows: rows, hasMore: query.hasMore())
        }
    }
    func expandReverseImage(_ batch: AppleReverseBatch) async throws -> [AppleReverseResult] {
        try await run { _, request in
            try JSONDecoder().decode([AppleReverseResult].self, from: Data(batch.query.all(request: request).utf8))
        }
    }
    func reverseHistoryEntries() async throws -> [AppleReverseHistoryEntry] {
        try await run { store, _ in
            try JSONDecoder().decode([AppleReverseHistoryEntry].self, from: Data(store.reverseHistory().entries().utf8))
        }
    }
    func reverseHistoryPicture(_ id: String) async throws -> Data {
        try await run { store, _ in try store.reverseHistory().picture(id: id) }
    }
    func rememberReverseImage(png: Data, sources: [String]) async throws {
        guard !png.isEmpty, !sources.isEmpty else { throw SiteReadError.malformed }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try await run { store, _ in try store.rememberReverseImage(bytes: png, sources: sources, time: stamp) }
    }
    func removeReverseHistory(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await run { store, _ in try store.removeReverseImages(ids: ids) }
    }
}

/// Only the audited Google Lens browser contract is accepted. A different
/// source cannot turn a manifest-provided URL or field into an upload target.
public struct AppleLensPlan: Sendable {
    public let start: URL
    public let upload: URL

    init?(source: String, start: String?, upload: String?, field: String?, path: String?, query: String?) {
        guard source == "google_lens", field == "encoded_image", path == "/search", query == "vsrid",
              let start, start == "https://www.google.com/?hl=en", let home = URL(string: start),
              let upload, upload.utf8.count < 256,
              upload.range(of: #"\Ahttps://lens\.google\.com/v3/upload\?hl=en&re=df&stcs=[0-9]{10,16}&vpw=1920&vph=1080&ep=subb\z"#,
                           options: .regularExpression) != nil,
              let destination = URL(string: upload), destination.absoluteString == upload else { return nil }
        self.start = home
        self.upload = destination
    }

    public static func matches(_ url: URL) -> Bool {
        guard url.absoluteString.utf8.count <= 4096,
              url.absoluteString.hasPrefix("https://www.google.com/search?"),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.host == "www.google.com", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.fragment == nil, parts.percentEncodedPath == "/search" else { return false }
        let identifiers = (parts.queryItems ?? []).filter { $0.name == "vsrid" }
        return identifiers.count == 1 && !(identifiers.first?.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public static func searchID(_ url: URL) -> String? {
        guard matches(url) else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "vsrid" })?.value
    }

    /// Preserve the opaque result session. The only overrides are the two
    /// exact-match parameters declared by the built-in Lens integration.
    public static func exactResults(_ url: URL) -> URL? {
        guard matches(url), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = parts.queryItems ?? []
        if items.filter({ $0.name == "udm" }).map(\.value) == ["48"],
           items.filter({ $0.name == "hl" }).map(\.value) == ["en"] { return url }
        var raw = parts.percentEncodedQueryItems ?? []
        raw.removeAll { item in
            guard let name = item.name.removingPercentEncoding else { return false }
            return name == "udm" || name == "hl"
        }
        raw += [URLQueryItem(name: "udm", value: "48"), URLQueryItem(name: "hl", value: "en")]
        parts.percentEncodedQueryItems = raw
        guard let result = parts.url, matches(result) else { return nil }
        return result
    }
}

public extension AppleReverseBatch {
    var lensPlan: AppleLensPlan? {
        AppleLensPlan(source: source, start: query.browserUrl(), upload: query.browserUploadUrl(),
                      field: query.browserFileField(), path: query.browserResultPath(), query: query.browserResultQuery())
    }
}

public extension ProgressSession {
    func finishLens(_ pending: AppleReverseBatch, resultURL: URL, html: String) async throws -> AppleReverseBatch {
        guard pending.lensPlan != nil, AppleLensPlan.matches(resultURL),
              !html.isEmpty, html.utf8.count <= 4 * 1024 * 1024 else { throw SiteReadError.malformed }
        return try await run { _, request in
            let query = try pending.query.browserResult(url: resultURL.absoluteString, html: html, request: request)
            let rows = try JSONDecoder().decode([AppleReverseResult].self, from: Data(query.preview().utf8))
            return AppleReverseBatch(query: query, source: pending.source, rows: rows, hasMore: query.hasMore())
        }
    }
}
