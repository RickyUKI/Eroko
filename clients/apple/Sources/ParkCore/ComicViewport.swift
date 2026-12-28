import Foundation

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

    public init(size: CGSize, fold: DisplayFold? = nil) {
        landscape = size.width > size.height
        guard let fold else {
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
