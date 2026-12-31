import Foundation

/// Only the rows crossing a reading boundary need to report a change. Lazy
/// stacks estimate the heights of off-screen rows, so an absolute scroll
/// offset cannot identify the row on screen.
public struct ComicStripReading: Equatable, Sendable {
    private var line: Int32?
    private var firstStart: Int32?
    private var aligned: Int32?
    private var end: Int32?

    public init() {}

    public init(index: Int32, count: Int32, frame: CGRect, viewport: CGFloat, gap: CGFloat) {
        guard index >= 0, index < count, viewport > 0, frame.height > 0,
              frame.maxY + gap > 0, frame.minY < viewport else { return }
        if frame.minY >= -2 { firstStart = index }
        if abs(frame.minY) <= 2 { aligned = index }
        let y = viewport * 0.1
        if frame.minY <= y && frame.maxY + gap > y { line = index }
        if index == count - 1 && frame.maxY <= viewport + 2 { end = index }
    }

    public mutating func merge(_ other: Self) {
        line = other.line ?? line
        if let start = other.firstStart { firstStart = min(firstStart ?? start, start) }
        aligned = other.aligned ?? aligned
        end = other.end ?? end
    }

    /// All these top-aligned destinations collapse to one physical stop.
    /// A tall final page can start above the viewport even at the very end.
    public var endPages: ClosedRange<Int32>? {
        guard let end else { return nil }
        return (firstStart ?? end)...end
    }

    public func isAligned(to target: Int32) -> Bool {
        aligned == target || endPages?.contains(target) == true
    }

    public var page: Int32? {
        // Don't mark a short chapter read just because it fits on one screen.
        if firstStart == 0 { return end == nil ? 0 : nil }
        return end ?? line
    }
}

/// The physical fold can be off-center in a reader with a sidebar or an
/// asymmetric safe area. All measurements are in the reader's own coordinates.
public struct ComicViewport: Equatable, Sendable {
    private let landscape: Bool
    private let innerDisplay: Bool
    public let canPair: Bool
    public let gutter: CGFloat
    public let leftWidth: CGFloat?
    public let singlePane: CGRect?
    public let excludedWidth: CGFloat
    /// The lower pane is separate from the artwork in tabletop posture.
    public let lowerPane: CGRect?
    public var reservedBottom: CGFloat { lowerPane.map { $0.maxY - (singlePane?.maxY ?? $0.maxY) } ?? 0 }

    /// A facing pair must use equal line lengths for reversible page turns.
    /// Center each column on its own side of an off-center crease.
    public func bookColumns(in size: CGSize) -> [CGRect]? {
        guard let leftWidth, singlePane != nil, canPair else { return nil }
        let right = size.width - leftWidth - gutter
        let width = min(leftWidth, right)
        return [CGRect(x: (leftWidth - width) / 2, y: 0, width: width, height: size.height),
                CGRect(x: leftWidth + gutter + (right - width) / 2, y: 0, width: width, height: size.height)]
    }

    public init(size: CGSize, fold: DisplayFold? = nil) {
        landscape = size.width > size.height
        guard let fold else {
            lowerPane = nil
            innerDisplay = false
            canPair = false
            gutter = 0
            leftWidth = nil
            singlePane = nil
            excludedWidth = 0
            return
        }
        innerDisplay = true
        let book = fold.isVertical
        lowerPane = fold.isActive && !book
            ? CGRect(x: 0, y: fold.frame.maxY, width: size.width, height: size.height - fold.frame.maxY)
            : nil
        let left = book ? fold.frame.minX : size.width / 2
        let right = book ? size.width - fold.frame.maxX : size.width / 2
        // Avoid forcing a second page into a sliver at the edge of a window.
        canPair = (book || !fold.isActive) && min(left, right) >= 240
        gutter = book && canPair ? fold.frame.width : 0
        leftWidth = book && canPair ? left : nil
        excludedWidth = fold.isActive && book ? size.width - max(left, right) : 0
        if fold.isActive && book {
            let width = max(left, right)
            singlePane = CGRect(x: left >= right ? 0 : fold.frame.maxX, y: 0, width: width, height: size.height)
        } else if fold.isActive {
            singlePane = CGRect(x: 0, y: 0, width: size.width, height: fold.frame.minY)
        } else {
            singlePane = nil
        }
    }

    public func dual(appearance: ComicAppearance, mode: ComicReadingMode, override: Bool?) -> Bool {
        guard mode != .vertical else { return false }
        guard innerDisplay else {
            return appearance.dual == "always" || (appearance.dual == "landscape" && landscape)
        }
        return canPair && (override ?? appearance.defaultInnerDual)
    }
}

extension ComicSpread {
    /// A layout change can put the selected page on either side of a spread.
    /// Resolve the row from the source page, never from the previous row number.
    public static func ordinal(containing page: Int32, trailingHalf: Bool, in rows: [Self]) -> Int? {
        guard let first = rows.firstIndex(where: { $0.first == page || $0.second == page }) else { return nil }
        if trailingHalf, rows[first].half != nil, first + 1 < rows.count, rows[first + 1].first == page {
            return first + 1
        }
        return first
    }
}
