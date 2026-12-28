import Foundation

/// A flat inner display still reports an inactive division. Only use a
/// division when both sides of it are inside this window or viewport.
public struct DisplayFold: Equatable, Sendable {
  public let frame: CGRect
  public let isActive: Bool
  public var isVertical: Bool { frame.height > frame.width }

  public init?(frame: CGRect, isActive: Bool, in bounds: CGRect) {
    guard !frame.isEmpty, bounds.intersects(frame) else { return nil }
    if frame.height > frame.width {
      guard frame.minX > bounds.minX, frame.maxX < bounds.maxX else { return nil }
    } else {
      guard frame.minY > bounds.minY, frame.maxY < bounds.maxY else { return nil }
    }
    self.frame = frame
    self.isActive = isActive
  }
}

/// Only a horizontal fold needs a separate control panel. In book pose the
/// video keeps its full viewport and the overlay avoids the vertical crease.
public struct MoviePaneLayout: Equatable, Sendable {
  public let picture: CGRect
  public let controls: CGRect
  public let verticalGap: CGRect?
  public var isSeparated: Bool { picture != controls }

  public init(bounds: CGRect, fold: DisplayFold?) {
    let gap = fold.flatMap { $0.isActive && bounds.intersects($0.frame) ? bounds.intersection($0.frame) : nil }
    verticalGap = fold?.isVertical == true ? gap : nil
    guard let gap, verticalGap == nil else {
      picture = bounds
      controls = bounds
      return
    }
    let first = bounds.divided(atDistance: gap.minY - bounds.minY, from: .minYEdge).slice
    let second = bounds.divided(atDistance: bounds.maxY - gap.maxY, from: .maxYEdge).slice
    if first.width >= 160, first.height >= 100, second.width >= 300, second.height >= 190 {
      picture = first
      controls = second
    } else {
      picture = first.width * first.height >= second.width * second.height ? first : second
      controls = picture
    }
  }
}

/// A small embedded player can straddle the fold without room for both
/// button groups. In that case only the controls move into the wider side.
public struct MovieOverlayLayout: Equatable, Sendable {
  public let area: CGRect
  public let gap: CGRect?
  public let feedbackArea: CGRect

  public init(safe: CGRect, verticalGap: CGRect) {
    let crease = verticalGap.insetBy(dx: -12, dy: 0).intersection(safe)
    guard !crease.isNull else {
      area = safe
      feedbackArea = safe
      gap = nil
      return
    }
    let left = safe.divided(atDistance: crease.minX - safe.minX, from: .minXEdge).slice
    let right = safe.divided(atDistance: safe.maxX - crease.maxX, from: .maxXEdge).slice
    feedbackArea = left.width >= right.width ? left : right
    // Allow for the three transport buttons and up to five tool buttons.
    if left.width >= 196 && right.width >= 264 {
      area = safe
      gap = crease
    } else {
      area = feedbackArea
      gap = nil
    }
  }
}

/// Both segments represent a single timeline. No playback time is assigned
/// to the gap, so dragging across the fold can't skip part of the movie.
public struct MovieRailScale: Equatable, Sendable {
  public let gap: ClosedRange<CGFloat>?
  private let length: CGFloat

  public init(width: CGFloat, gap: ClosedRange<CGFloat>?) {
    if let gap, gap.lowerBound > 0, gap.upperBound < width {
      self.gap = gap
      length = width - (gap.upperBound - gap.lowerBound)
    } else {
      self.gap = nil
      length = max(0, width)
    }
  }

  public func position(_ fraction: Double) -> CGFloat {
    let x = CGFloat(fraction) * length
    guard let gap, x > gap.lowerBound else { return x }
    return x + (gap.upperBound - gap.lowerBound)
  }

  public func fraction(at x: CGFloat) -> Double {
    let skipped = gap.map { min(max(x, $0.lowerBound), $0.upperBound) - $0.lowerBound } ?? 0
    return Double(min(1, max(0, (x - skipped) / max(1, length))))
  }
}
