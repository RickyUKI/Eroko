import Foundation
import ImageIO
import ParkCore
import SwiftUI

// A corrupt disk entry must be removed before fetching the same URL again.
// The Rust handle owns the file and conditionally invalidates only its own digest.
func readPage(_ asset: PageImage, size: @escaping @Sendable (URL) -> Int) async throws -> CGImage {
    let decode = Task.detached(priority: Task.currentPriority) {
        try Task.checkCancellation()
        return try withExtendedLifetime(asset) {
            let url = URL(fileURLWithPath: try asset.path())
            do {
                let image = try thumbnail(at: url, maxSize: size(url))
                try Task.checkCancellation()
                return image
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                try Task.checkCancellation()
                asset.invalidate()
                throw error
            }
        }
    }
    return try await withTaskCancellationHandler {
        try await decode.value
    } onCancel: { decode.cancel() }
}

struct ParkImageKey: Hashable {
    let session: UUID
    let source: String
    let address: String
    let size: Int
    let revision: Int
}

// Coalesce duplicate cells. A disappearing cell removes only its own subscription.
@MainActor final class ParkArtwork: ObservableObject {
    static let shared = ParkArtwork()
    @Published private(set) var revision = 0
    private final class CacheKey: NSObject {
        let value: ParkImageKey
        init(_ value: ParkImageKey) { self.value = value }
        override var hash: Int { value.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.value == value }
    }
    private final class Job {
        let load: () async throws -> CGImage
        var subscribers: [UUID: CheckedContinuation<CGImage, Error>] = [:]
        var task: Task<Void, Never>?
        init(_ load: @escaping () async throws -> CGImage) { self.load = load }
    }
    private let cache = NSCache<CacheKey, CGImage>()
    private var jobs: [ParkImageKey: Job] = [:]
    private var waiting: [ParkImageKey] = []
    private var active = 0
    private var pressure: Task<Void, Never>?

    init() {
        cache.countLimit = 160
        cache.totalCostLimit = ErokoBudget.artworkBytes
        #if os(iOS)
        pressure = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                guard let self else { return }
                // Only trim offscreen images. A revision bump would trigger a burst of downloads.
                cache.removeAllObjects()
            }
        }
        #endif
    }

    deinit { pressure?.cancel() }

    func reset() {
        cache.removeAllObjects()
        let previous = jobs
        jobs.removeAll()
        waiting.removeAll()
        for job in previous.values {
            job.task?.cancel()
            for waiter in job.subscribers.values { waiter.resume(throwing: CancellationError()) }
            job.subscribers.removeAll()
        }
        revision &+= 1
    }

    func image(for key: ParkImageKey, load: @escaping () async throws -> CGImage) async throws -> CGImage {
        try Task.checkCancellation()
        guard key.revision == revision else { throw CancellationError() }
        if let cached = cache.object(forKey: CacheKey(key)) { return cached }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let job = jobs[key] { job.subscribers[token] = continuation }
                else {
                    let job = Job(load)
                    job.subscribers[token] = continuation
                    jobs[key] = job
                    waiting.append(key)
                    pump()
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(key, token) }
        }
    }

    private func cancel(_ key: ParkImageKey, _ token: UUID) {
        guard let job = jobs[key], let waiter = job.subscribers.removeValue(forKey: token) else { return }
        waiter.resume(throwing: CancellationError())
        if job.subscribers.isEmpty {
            jobs[key] = nil
            waiting.removeAll { $0 == key }
            job.task?.cancel()
        }
    }

    private func pump() {
        while active < (ErokoBudget.constrained ? 2 : 5), !waiting.isEmpty {
            let key = waiting.removeFirst()
            guard let job = jobs[key] else { continue }
            active += 1
            job.task = Task {
                defer { active -= 1; pump() }
                let result: Result<CGImage, Error>
                do {
                    try Task.checkCancellation()
                    result = .success(try await job.load())
                } catch { result = .failure(error) }
                guard jobs[key] === job else { return }
                jobs[key] = nil
                if case .success(let image) = result {
                    let bytes = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
                    if !bytes.overflow && bytes.partialValue <= cache.totalCostLimit / 3 {
                        cache.setObject(image, forKey: CacheKey(key), cost: bytes.partialValue)
                    }
                }
                for waiter in job.subscribers.values { waiter.resume(with: result) }
                job.subscribers.removeAll()
            }
        }
    }
}

func remoteImage(_ session: ProgressSession, library: SourceLibrary, source: String,
                 address: String, size: Int) async throws -> CGImage {
    func fetch() async throws -> CGImage {
        try Task.checkCancellation()
        let asset = try await session.siteImage(library, site: source, address: address)
        return try await decodedPage(asset, maxSize: size)
    }
    do { return try await fetch() }
    catch {
        switch error {
        case CocoaError.fileReadCorruptFile, SourceFailure.Network, SourceFailure.Connection,
             SourceFailure.Timeout, SourceFailure.ReceiveTimeout:
            try await Task.sleep(nanoseconds: 350_000_000)
            return try await fetch()
        default: throw error
        }
    }
}
