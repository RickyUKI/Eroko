import Foundation
import ImageIO
import Observation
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
                let image = try autoreleasepool {
                    let pixels = size(url)
                    try Task.checkCancellation()
                    return try thumbnail(at: url, maxSize: pixels)
                }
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
    var sprite = false

    // Share the largest available representation within a 2× range. Never
    // retain a detail-sized image for a small icon, or upscale a smaller one.
    fileprivate var cacheSlot: Self {
        if sprite { return self }
        let edge: Int = switch size {
        case 80...160: 160
        case 161...320: 320
        case 321...640: 640
        case 641...1280: 1280
        default: size
        }
        return Self(session: session, source: source, address: address, size: edge, revision: revision)
    }
}

// Coalesce duplicate cells. A disappearing cell removes only its own subscription.
// Per-source observable tokens prevent invalidating covers of unrelated sites.
@MainActor final class ParkArtwork {
    static let shared = ParkArtwork()

    @MainActor @Observable final class SourceToken {
        var revision: Int
        var verification = 0
        init(revision: Int) { self.revision = revision }
    }

    private var globalRevision = 0
    private var tokens: [String: SourceToken] = [:]
    private var sequence = 0

    private func token(for source: String) -> SourceToken {
        if let existing = tokens[source] { return existing }
        let created = SourceToken(revision: globalRevision)
        tokens[source] = created
        return created
    }

    func revision(for source: String) -> Int { token(for: source).revision }

    func verified(source: String) {
        token(for: source).verification &+= 1
    }

    func verificationID(_ source: String) -> Int { token(for: source).verification }
    private final class CacheKey: NSObject {
        let value: ParkImageKey
        init(_ value: ParkImageKey) { self.value = value }
        override var hash: Int { value.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.value == value }
    }
    private struct Bitmap: Sendable {
        let pixels: CGImage
        let original: CGSize?
    }
    private final class CachedImage {
        let image: Bitmap
        let requestedSize: Int
        init(_ image: Bitmap, size: Int) {
            self.image = image
            requestedSize = size
        }
    }
    private final class Job {
        let key: ParkImageKey
        let load: () async throws -> Bitmap
        var subscribers: [UUID: CheckedContinuation<Bitmap, Error>] = [:]
        var task: Task<Void, Never>?
        weak var previous: Job?
        var next: Job?

        init(key: ParkImageKey, load: @escaping () async throws -> Bitmap) {
            self.key = key
            self.load = load
        }
    }
    private let cache = NSCache<CacheKey, CachedImage>()
    private let cacheKeys = NSHashTable<CacheKey>.weakObjects()
    private var jobs: [ParkImageKey: Job] = [:]
    private var first: Job?
    private var last: Job?
    private var active: [ObjectIdentifier: Job] = [:]
    private var pressureUntil: ContinuousClock.Instant?
    private var pressure: Task<Void, Never>?

    init() {
        cache.countLimit = 160
        cache.totalCostLimit = ErokoBudget.artworkBytes
        pressure = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                guard let self else { return }
                trimForMemoryPressure()
            }
        }
    }

    deinit { pressure?.cancel() }

    // Keep visible covers and the revision intact. Limit refilling the cache
    // during the next few scroll gestures without installing a periodic timer.
    func trimForMemoryPressure() {
        cache.removeAllObjects()
        pressureUntil = .now.advanced(by: .seconds(30))
        cache.totalCostLimit = ErokoBudget.artworkBytes / 2
    }

    func reset(source: String) {
        ImageHostVisit.reset(source: source)
        sequence &+= 1
        let sourceToken = token(for: source)
        sourceToken.verification = 0
        sourceToken.revision = sequence
        for key in cacheKeys.allObjects where key.value.source == source {
            cache.removeObject(forKey: key)
        }
        for (key, job) in jobs where key.source == source {
            if let task = job.task { task.cancel() } else { dequeue(job) }
            finish(job, .failure(CancellationError()))
        }
    }

    func reset() {
        ImageHostVisit.reset()
        cache.removeAllObjects()
        let previous = jobs
        jobs.removeAll()
        first = nil
        last = nil
        for job in previous.values {
            job.next = nil
            job.task?.cancel()
            for waiter in job.subscribers.values { waiter.resume(throwing: CancellationError()) }
            job.subscribers.removeAll()
        }
        sequence &+= 1
        globalRevision = sequence
        for sourceToken in tokens.values {
            sourceToken.verification = 0
            sourceToken.revision = sequence
        }
    }

    private func cachedImage(_ key: ParkImageKey) -> Bitmap? {
        guard let entry = cache.object(forKey: CacheKey(key.cacheSlot)),
              entry.requestedSize >= key.size else { return nil }
        return entry.image
    }

    /// Synchronous in-memory cache hit for already-decoded covers so scrolling
    /// back onto a cell renders immediately without a placeholder flash.
    func cached(for key: ParkImageKey) -> CGImage? {
        guard key.size > 0, !key.address.isEmpty,
              key.revision == revision(for: key.source) else { return nil }
        return cachedImage(key)?.pixels
    }

    /// A visible listing thumbnail is a temporary placeholder, never a
    /// successful full-size cache hit. Keep the same identity and partition.
    func preview(for key: ParkImageKey) -> CGImage? {
        guard revision(for: key.source) == key.revision else { return nil }
        for edge in [1280, 640, 320, 160] where edge <= key.cacheSlot.size {
            let slot = ParkImageKey(session: key.session, source: key.source, address: key.address,
                                    size: edge, revision: key.revision)
            if let entry = cache.object(forKey: CacheKey(slot)) { return entry.image.pixels }
        }
        return nil
    }

    func image(for key: ParkImageKey, load: @escaping () async throws -> CGImage) async throws -> CGImage {
        try await bitmap(for: key) { Bitmap(pixels: try await load(), original: nil) }.pixels
    }

    // All cells of a contact sheet share one fetch, decode and cache entry.
    // Keep the source dimensions so downsampling doesn't shift the crop.
    func tile(for key: ParkImageKey, box: CGRect, load: @escaping () async throws -> PageImage) async throws -> CGImage {
        var sheet = key
        sheet.sprite = true
        let result = try await bitmap(for: sheet) {
            let asset = try await load()
            // The scheduler halves this limit under pressure. Leave room for
            // aligned scanlines below the per-entry admission ceiling (1/3).
            let budget = Double(self.cache.totalCostLimit) / 4
            let decode = Task.detached(priority: Task.currentPriority) {
                try Task.checkCancellation()
                return try withExtendedLifetime(asset) {
                    let url = URL(fileURLWithPath: try asset.path())
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                          let width = info[kCGImagePropertyPixelWidth] as? Int, width > 0,
                          let height = info[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let original = CGSize(width: width, height: height)
                    let ratio = min(1, (budget / (Double(width) * Double(height) * 4)).squareRoot())
                    let edge = max(1, Int(Double(max(width, height)) * ratio))
                    // Source offsets are in unrotated pixels.
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: edge
                    ]
                    guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return Bitmap(pixels: pixels, original: original)
                }
            }
            return try await withTaskCancellationHandler {
                do { return try await decode.value }
                catch let error as CocoaError where error.code == .fileReadCorruptFile {
                    try Task.checkCancellation()
                    asset.invalidate()
                    throw error
                }
            } onCancel: { decode.cancel() }
        }
        guard let original = result.original else { throw CocoaError(.fileReadCorruptFile) }
        let region = box.intersection(CGRect(origin: .zero, size: original))
        guard !region.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let sx = CGFloat(result.pixels.width) / original.width
        let sy = CGFloat(result.pixels.height) / original.height
        let scaled = region.applying(CGAffineTransform(scaleX: sx, y: sy))
        guard let tile = result.pixels.cropping(to: scaled) else { throw CocoaError(.fileReadCorruptFile) }
        return tile
    }

    private func bitmap(for key: ParkImageKey, load: @escaping () async throws -> Bitmap) async throws -> Bitmap {
        try Task.checkCancellation()
        guard key.revision == revision(for: key.source) else { throw CancellationError() }
        if let cached = cachedImage(key) { return cached }
        let token = UUID()
        // Only scan live requests (at most five), never the whole pending list.
        let slot = key.cacheSlot
        let shared = jobs[key] ?? active.values.first {
            !$0.subscribers.isEmpty && $0.key.size >= key.size && $0.key.cacheSlot == slot
        }
        let job = shared ?? Job(key: key, load: load)
        let taskKey = job.key
        let image: Bitmap = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job.subscribers[token] = continuation
                if shared == nil {
                    jobs[key] = job
                    job.previous = last
                    last?.next = job
                    if first == nil { first = job }
                    last = job
                    pump()
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(taskKey, token) }
        }
        // A cancellation or library change can race with continuation delivery.
        try Task.checkCancellation()
        guard key.revision == revision(for: key.source) else { throw CancellationError() }
        return image
    }

    // Remove a queued request in constant time, including during fast scrolling.
    private func dequeue(_ job: Job) {
        if first === job { first = job.next }
        if last === job { last = job.previous }
        job.previous?.next = job.next
        job.next?.previous = job.previous
        job.previous = nil
        job.next = nil
    }

    private func cancel(_ key: ParkImageKey, _ token: UUID) {
        guard let job = jobs[key], let waiter = job.subscribers.removeValue(forKey: token) else { return }
        waiter.resume(throwing: CancellationError())
        if job.subscribers.isEmpty {
            jobs[key] = nil
            if let task = job.task { task.cancel() }
            else { dequeue(job) }
        }
    }

    private func finish(_ job: Job, _ result: Result<Bitmap, Error>) {
        jobs[job.key] = nil
        for waiter in job.subscribers.values { waiter.resume(with: result) }
        job.subscribers.removeAll()
    }

    private func pump() {
        guard first != nil else { return }
        let underPressure = pressureUntil.map { ContinuousClock.now < $0 } ?? false
        let constrained = underPressure || ErokoBudget.constrained
        let limit = constrained ? ErokoBudget.artworkBytes / 2 : ErokoBudget.artworkBytes
        if cache.totalCostLimit != limit { cache.totalCostLimit = limit }
        while active.count < (constrained ? 2 : 5), let job = first {
            dequeue(job)
            let key = job.key
            // A larger variant may have completed while this request waited.
            if let image = cachedImage(key) {
                finish(job, .success(image))
                continue
            }
            let id = ObjectIdentifier(job)
            active[id] = job
            let started = verificationID(key.source)
            job.task = Task {
                defer {
                    active[id] = nil
                    job.task = nil
                    pump()
                }
                let result: Result<Bitmap, Error>
                do {
                    try Task.checkCancellation()
                    result = .success(try await job.load())
                } catch SourceFailure.ConfirmationRequired where started != verificationID(key.source) && !Task.isCancelled {
                    // A cell that joined a pre-verification request must not
                    // display a stale challenge after the sheet closes.
                    do { result = .success(try await job.load()) }
                    catch { result = .failure(error) }
                } catch { result = .failure(error) }
                guard jobs[key] === job else { return }
                if case .success(let image) = result {
                    let bytes = image.pixels.bytesPerRow.multipliedReportingOverflow(by: image.pixels.height)
                    if !bytes.overflow && bytes.partialValue <= cache.totalCostLimit / 3 && cachedImage(key) == nil {
                        let slot = CacheKey(key.cacheSlot)
                        cacheKeys.add(slot)
                        cache.setObject(CachedImage(image, size: key.size), forKey: slot, cost: bytes.partialValue)
                    }
                }
                finish(job, result)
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
