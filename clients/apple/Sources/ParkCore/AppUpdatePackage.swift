import CryptoKit
import Foundation
import Observation

/// Keeps the verified file alive while the user can export it. It is never part of the library or a backup.
public final class AppUpdatePackage: Sendable {
    public let url: URL

    private init(url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    enum Failure: Error { case integrity }

    static func verify(_ file: URL, release: AppRelease) throws -> AppUpdatePackage {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        guard try reader.seekToEnd() == release.size else { throw Failure.integrity }
        try reader.seek(toOffset: 0)
        var hash = SHA256()
        while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == release.sha256 else {
            throw Failure.integrity
        }
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let package = AppUpdatePackage(url: folder.appendingPathComponent(release.downloadURL.lastPathComponent))
        try files.moveItem(at: file, to: package.url)
        return package
    }

    static func fetch(_ release: AppRelease, proxy: String?,
                      progress: @escaping @Sendable (Int64) -> Void) async throws -> AppUpdatePackage {
        let config = try AppUpdateFeed.configuration(proxy: proxy)
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 15 * 60
        let (result, completion) = AsyncThrowingStream<AppUpdatePackage, Error>.makeStream()
        let delegate = PackageTransfer(release: release, progress: progress, completion: completion)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        session.downloadTask(with: release.downloadURL).resume()
        for try await package in result { return package }
        throw CancellationError()
    }
}

final class PackageTransfer: NSObject, URLSessionDownloadDelegate {
    private let release: AppRelease
    private let progress: @Sendable (Int64) -> Void
    private let completion: AsyncThrowingStream<AppUpdatePackage, Error>.Continuation

    init(release: AppRelease, progress: @escaping @Sendable (Int64) -> Void,
         completion: AsyncThrowingStream<AppUpdatePackage, Error>.Continuation) {
        self.release = release
        self.progress = progress
        self.completion = completion
    }

    // GitHub sends release downloads to a short-lived, signed asset URL. Never forward site credentials.
    static func permitsRedirect(to url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host, url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return ["release-assets.githubusercontent.com", "objects.githubusercontent.com",
                "github-releases.githubusercontent.com"].contains(host)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.permitsRedirect) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten total: Int64,
                    totalBytesExpectedToWrite expected: Int64) {
        let size = release.size
        guard total <= size, expected <= size else {
            completion.finish(throwing: AppUpdatePackage.Failure.integrity)
            downloadTask.cancel()
            return
        }
        let step = max(1, size / 100)
        if (total - bytesWritten) / step != total / step || total == size {
            progress(total)
        }
    }

    // URLSession owns the temporary file until this delegate callback returns.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
              let url = http.url, url == release.downloadURL || Self.permitsRedirect(to: url) else {
            completion.finish(throwing: URLError(.badServerResponse))
            return
        }
        do {
            let package = try AppUpdatePackage.verify(location, release: release)
            completion.yield(package)
            completion.finish()
        } catch {
            completion.finish(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { completion.finish(throwing: error) }
    }
}

@MainActor @Observable public final class AppUpdateDownload {
    public enum State {
        case idle, downloading(Int64), ready(AppUpdatePackage), failed, invalid
    }
    public private(set) var state: State = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    public var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    public func start(_ release: AppRelease, proxy: String?) {
        start { progress in try await AppUpdatePackage.fetch(release, proxy: proxy, progress: progress) }
    }

    @discardableResult
    func start(load: @escaping @Sendable (@escaping @Sendable (Int64) -> Void) async throws -> AppUpdatePackage) -> Task<Void, Never>? {
        guard task == nil else { return nil }
        generation += 1
        let id = generation
        state = .downloading(0)
        let progress: @Sendable (Int64) -> Void = { [weak self] bytes in
            Task { @MainActor in
                guard let self, id == self.generation, case let .downloading(current) = self.state, bytes > current else { return }
                self.state = .downloading(bytes)
            }
        }
        task = Task { [weak self] in
            defer { if self?.generation == id { self?.task = nil } }
            do {
                let file = try await load(progress)
                guard self?.generation == id else { return }
                self?.state = .ready(file)
            } catch {
                guard self?.generation == id else { return }
                self?.state = error is AppUpdatePackage.Failure ? .invalid : .failed
            }
        }
        return task
    }

    public func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        state = .idle
    }

    deinit { task?.cancel() }
}
