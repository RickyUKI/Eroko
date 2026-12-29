import Foundation
import Network
import Observation

/// Only the official app feed is trusted. A sideloaded copy may have a different local bundle ID.
public struct AppRelease: Equatable, Sendable {
    public static let latestPage = URL(string: "https://github.com/RickyUKI/Eroko/releases/latest")!
    public let version: String
    public let downloadURL: URL
    public let size: Int64
    let sha256: String
    public let minimumOS: String
    private let description: String
    private let minimumOSParts: [Int]

    public var releasePage: URL {
        Self.latestPage.deletingLastPathComponent().appendingPathComponent("tag/v" + version)
    }

    public func supportsIOS(_ os: OperatingSystemVersion) -> Bool {
        ![os.majorVersion, os.minorVersion, os.patchVersion].lexicographicallyPrecedes(minimumOSParts)
    }

    public func notes(locale: String) -> String {
        let text = description.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("中文\n"), let split = text.range(of: "\nEnglish\n") else { return text }
        let local = locale.hasPrefix("zh") ? text[..<split.lowerBound].dropFirst(3) : text[split.upperBound...]
        let notes = local.trimmingCharacters(in: .whitespacesAndNewlines)
        return notes.isEmpty ? text : notes
    }

    private struct Feed: Decodable {
        let identifier: String
        let apps: [App]
        struct App: Decodable {
            let bundleIdentifier: String
            let versions: [Version]
        }
        struct Version: Decodable {
            let version, downloadURL, minOSVersion, sha256: String
            let localizedDescription: String?
            let size: Int64
        }
    }

    enum Invalid: Error { case metadata }

    private static func parts(_ value: String, minimum: Int = 3) throws -> [Int] {
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (minimum...3).contains(fields.count) else { throw Invalid.metadata }
        return try fields.map {
            guard let number = Int($0), number >= 0, String(number) == $0 else { throw Invalid.metadata }
            return number
        }
    }

    static func newer(in data: Data, than installed: String) throws -> AppRelease? {
        guard let feed = try? JSONDecoder().decode(Feed.self, from: data),
              feed.identifier == "app.eroko.source", feed.apps.count == 1,
              let app = feed.apps.first, app.bundleIdentifier == "app.eroko.reader",
              let latest = app.versions.first, latest.size > 0,
              latest.sha256.wholeMatch(of: #/[a-fA-F0-9]{64}/#) != nil else { throw Invalid.metadata }

        // The publisher puts the latest stable version first. Accept only its two official IPA names.
        let version = latest.version
        let remote = try parts(version)
        let minimum = try parts(latest.minOSVersion, minimum: 2)
        let prefix = "https://github.com/RickyUKI/Eroko/releases/download/v\(version)/Eroko-\(version)"
        let suffix = latest.downloadURL.dropFirst(prefix.count)
        guard latest.downloadURL.hasPrefix(prefix),
              suffix == ".ipa" || suffix.wholeMatch(of: #/-[0-9]+-ios-arm64-unsigned\.ipa/#) != nil,
              let url = URL(string: latest.downloadURL) else { throw Invalid.metadata }
        guard try parts(installed).lexicographicallyPrecedes(remote) else { return nil }
        return AppRelease(version: version, downloadURL: url, size: latest.size,
                          sha256: latest.sha256.lowercased(), minimumOS: latest.minOSVersion,
                          description: latest.localizedDescription ?? "", minimumOSParts: minimum)
    }
}

final class AppUpdateFeed: NSObject, URLSessionTaskDelegate {
    static let address = URL(string: "https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json")!

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func configuration(proxy: String?) throws -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        if let proxy, !proxy.isEmpty {
            guard ProgressSession.proxySummary(proxy) != nil,
                  let url = URL(string: proxy.contains("://") ? proxy : "http://" + proxy),
                  let configuration = SiteWindowCookies.proxyConfiguration(for: url) else { throw URLError(.badURL) }
            config.proxyConfigurations = [configuration]
        }
        return config
    }

    static func fetch(proxy: String?) async throws -> Data {
        let session = URLSession(configuration: try configuration(proxy: proxy), delegate: AppUpdateFeed(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: address)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == address else {
            throw URLError(.badServerResponse)
        }
        let limit = 2 * 1024 * 1024
        guard response.expectedContentLength <= limit else { throw AppRelease.Invalid.metadata }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw AppRelease.Invalid.metadata }
            data.append(byte)
        }
        return data
    }
}

@MainActor @Observable public final class AppUpdateModel {
    public enum Status: Equatable { case idle, checking, current, available, invalid, failed }
    public private(set) var status: Status = .idle
    public private(set) var available: AppRelease?
    public let download = AppUpdateDownload()
    public let installed: String
    @ObservationIgnored private var checkedThisLaunch = false

    public init(installed: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") {
        self.installed = installed
    }

    public func check(automatic: Bool, proxy: String?) async {
        await check(automatic: automatic) { try await AppUpdateFeed.fetch(proxy: proxy) }
    }

    func check(automatic: Bool, load: () async throws -> Data) async {
        guard status != .checking, !Task.isCancelled, !automatic || !checkedThisLaunch else { return }
        let previous = status
        status = .checking
        do {
            let data = try await load()
            try Task.checkCancellation()
            let release = try AppRelease.newer(in: data, than: installed)
            if available != release { download.cancel() }
            available = release
            status = available == nil ? .current : .available
        } catch {
            if Task.isCancelled || error is CancellationError {
                status = previous
                return
            }
            // An automatic failure shouldn't interrupt browsing. Manual checks always allow a retry.
            status = automatic ? previous : (error is AppRelease.Invalid ? .invalid : .failed)
        }
        checkedThisLaunch = true
    }
}
