import Foundation
import ParkCore
import ParkEngineC

/// A snapshot belongs to one library refresh. No account, title, URL or key crosses the ABI.
struct NextLibraryIndex: Sendable {
    var history: [LibraryWork] = []
    var resumable: [LibraryWork] = []
    var favorites: [LibraryWork] = []
    var downloads: [LibraryWork] = []
    var damaged: [LibraryWork] = []
    var activeCount = 0
    var completeCount = 0
    var failedCount = 0
}

enum NextEngine {
    static func playbackSeconds(_ value: Double, duration: Int64? = nil) -> Int64? {
        let seconds = park_engine_seconds(value, duration ?? 0)
        return seconds < 0 ? nil : seconds
    }

    static func milliseconds(_ seconds: Double) -> Int64? {
        let value = park_engine_milliseconds(seconds)
        return value < 0 ? nil : value
    }

    static func resumeMilliseconds(duration: Int64?, saved: Int64?, exactMS: Int64?) -> Int64 {
        park_engine_resume_ms(duration ?? 0, saved ?? 0, exactMS.map { max(0, $0) } ?? -1)
    }

    static func progress(done: UInt64, total: UInt64) -> Double? {
        let fraction = park_engine_progress(done, total)
        return fraction < 0 ? nil : fraction
    }

    private static func medium(_ media: String) -> UInt8 {
        switch media {
        case "comic": return UInt8(PARK_MEDIA_COMIC)
        case "novel": return UInt8(PARK_MEDIA_NOVEL)
        case "video": return UInt8(PARK_MEDIA_VIDEO)
        case "voice": return UInt8(PARK_MEDIA_VOICE)
        case "bundle": return UInt8(PARK_MEDIA_BUNDLE)
        default: return UInt8(PARK_MEDIA_OTHER)
        }
    }

    static func library(_ works: [LibraryWork], hidden: Set<LibraryWorkID> = []) -> NextLibraryIndex {
        var result = NextLibraryIndex()
        guard !works.isEmpty else { return result }
        let rows = works.map { work in
            ParkEngineRow(
                visited_ms: work.historyMs ?? 0,
                status: work.downloadStatus ?? -1,
                medium: medium(work.media),
                has_history: work.historyMs != nil ? 1 : 0,
                has_chapter: work.historyChapter?.isEmpty == false ? 1 : 0,
                hidden: !hidden.isEmpty && hidden.contains(work.libraryID) ? 1 : 0,
                live: work.contentDomain == "live" ? 1 : 0,
                favorite: work.favorite ? 1 : 0,
                downloaded: work.downloaded ? 1 : 0,
                damaged: work.invalidDownload ? 1 : 0,
                deleting: work.pendingDeletion != nil ? 1 : 0
            )
        }
        var matches = [ParkEngineMatch](repeating: ParkEngineMatch(), count: rows.count)
        var history = [Int](repeating: 0, count: rows.count)
        let counts = park_engine_index(rows, rows.count, &matches, &history)
        result.activeCount = counts.active
        result.completeCount = counts.complete
        result.failedCount = counts.failed
        result.history.reserveCapacity(counts.history)
        result.resumable.reserveCapacity(counts.resumable)
        result.favorites.reserveCapacity(counts.favorites)
        result.downloads.reserveCapacity(counts.downloads)
        result.damaged.reserveCapacity(counts.damaged)
        for i in history.prefix(counts.history) {
            result.history.append(works[i])
            if matches[i].resumable != 0 { result.resumable.append(works[i]) }
        }
        for i in matches.indices {
            if matches[i].favorite != 0 { result.favorites.append(works[i]) }
            if matches[i].download != 0 { result.downloads.append(works[i]) }
            if matches[i].damaged != 0 { result.damaged.append(works[i]) }
        }
        return result
    }

    static func spreads(aspects: [Double], dual: Bool, coverSingle: Bool,
                        splitWide: Bool, rtl: Bool) -> [ComicSpread] {
        guard !aspects.isEmpty, aspects.count <= Int32.max else { return [] }
        let capacity = aspects.count * (splitWide && !dual ? 2 : 1)
        var pages = [ParkEngineSpread](repeating: ParkEngineSpread(), count: capacity)
        let written = park_engine_spreads(
            aspects, aspects.count, dual ? 1 : 0, coverSingle ? 1 : 0,
            splitWide ? 1 : 0, rtl ? 1 : 0, &pages, capacity
        )
        return pages.prefix(written).map { row in
            let half: ComicSpread.Half? = row.half == 1 ? .left : row.half == 2 ? .right : nil
            return ComicSpread(first: row.first, second: row.second < 0 ? nil : row.second, half: half)
        }
    }
}

/// IDs stay with their owning work. Rust sees only positive durations in playback order.
struct VoiceTimelineGeometry: Sendable {
    private let ids: [String]
    private let offsets: [String: Int]
    private let ends: [Int64]
    let duration: Int64

    init?(_ ids: [String], durations: [String: Int64]) {
        guard !ids.isEmpty else { return nil }
        var offsets = [String: Int](minimumCapacity: ids.count)
        var ends = [Int64]()
        ends.reserveCapacity(ids.count)
        for (index, id) in ids.enumerated() {
            guard let length = durations[id], offsets.updateValue(index, forKey: id) == nil else { return nil }
            ends.append(length)
        }
        let duration = park_engine_clock(&ends, ids.count)
        guard duration > 0 else { return nil }
        self.ids = ids
        self.offsets = offsets
        self.ends = ends
        self.duration = duration
    }

    func target(_ value: Int64) -> (id: String, ms: Int64) {
        let result = park_engine_target(ends, ends.count, value)
        return (ids[result.track], result.milliseconds)
    }

    func position(_ id: String, _ ms: Int64) -> Int64? {
        guard let index = offsets[id] else { return nil }
        let at = park_engine_position(ends, ends.count, index, ms)
        return at < 0 ? nil : at
    }
}

/// Owns a single chapter's prefix sums. Geometry callbacks may run outside
/// the main actor. No buffer or lock escapes these short synchronous calls.
final class ComicColumn: @unchecked Sendable {
    private let lock = NSLock()
    private var tree = [Double]()
    private var width: CGFloat = 0
    private var gap: CGFloat = 0
    private var fallback: Double?

    func prepare(count: Int, width: CGFloat, gap: CGFloat, fallback: Double,
                 pageHeight: (Int) -> CGFloat) {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { tree = []; return }
        guard tree.count != count || self.width != width || self.gap != gap || self.fallback != fallback else { return }
        self.width = width
        self.gap = gap
        self.fallback = fallback
        tree = (0..<count).map { Double(pageHeight($0) + gap) }
        if park_engine_strip_build(&tree, count) == 0 { tree = [] }
    }

    func update(page: Int, aspect: Double) {
        guard aspect.isFinite && aspect > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let height = max(1, width / CGFloat(max(0.001, aspect))) + gap
        let count = tree.count
        guard tree.indices.contains(page) else { return }
        if park_engine_strip_replace(&tree, count, page, Double(height)) == 0 { tree = [] }
    }

    private func offset(_ page: Int32, viewport: CGFloat) -> CGFloat {
        let index = min(max(0, Int(page)), max(0, tree.count - 1))
        let total = CGFloat(park_engine_strip_prefix(tree, tree.count, tree.count)) - gap
        let start = CGFloat(park_engine_strip_prefix(tree, tree.count, index))
        return min(start, max(total - viewport, 0))
    }

    func scrollOffset(of page: Int32, viewport: CGFloat) -> CGFloat {
        lock.lock()
        defer { lock.unlock() }
        return offset(page, viewport: viewport)
    }

    func visiblePage(top: CGFloat, viewport: CGFloat, waitingFor target: Int32?) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard viewport > 0, !tree.isEmpty, top.isFinite else { return nil }
        if let target {
            return abs(top + offset(target, viewport: viewport)) <= 2 ? target : nil
        }
        let page = park_engine_strip_visible(tree, tree.count, Double(gap), -Double(top), Double(viewport))
        return page < 0 ? nil : page
    }
}
