/// A snapshot of the displayed timeline and the legal seek targets at that instant.
public struct MovieTimeline: Equatable, Sendable {
  public let bounds: ClosedRange<Double>
  public let live: Bool
  private let targets: [ClosedRange<Double>]

  public init?(now: Double, duration: Double, seekable: [ClosedRange<Double>]) {
    let onDemand = duration.isFinite && duration > 0
    let windows = seekable.compactMap { range -> ClosedRange<Double>? in
      guard range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
      let start = onDemand ? max(0, range.lowerBound) : range.lowerBound
      let end = onDemand ? min(duration, range.upperBound) : range.upperBound
      guard end > start, (end - start).isFinite else { return nil }
      return start...end
    }

    live = !onDemand
    if onDemand {
      bounds = 0...duration
      // Local files can play before the first seekable range is reported.
      guard seekable.isEmpty || !windows.isEmpty else { return nil }
      targets = seekable.isEmpty ? [bounds] : windows
    } else {
      // Live DVR windows can slide past the playhead or contain discontinuities.
      guard now.isFinite, let window = Self.nearest(to: now, in: windows) else { return nil }
      bounds = window
      targets = [window]
    }
  }

  /// Inline players share the edges with system navigation. A parent page
  /// controller can reserve the full width for gallery navigation.
  public static func acceptsPan(startX: Double, width: Double, fullscreen: Bool, inMediaPager: Bool) -> Bool {
    guard width > 0 else { return false }
    return fullscreen || (!inMediaPager && startX >= 24 && startX <= width - 24)
  }

  public enum PanRegion: Equatable, Sendable {
    case standalone, gallery, attachment(insidePicture: Bool)
  }

  public enum PanAction: Sendable { case seek, page }

  /// Choose once at touch-down. Moving from the picture into a black bar
  /// during a seek must never switch attachments.
  public static func horizontalPan(startX: Double, width: Double, fullscreen: Bool,
                                   region: PanRegion) -> PanAction? {
    if region == .attachment(insidePicture: false), !fullscreen, width > 0 { return .page }
    return acceptsPan(startX: startX, width: width, fullscreen: fullscreen, inMediaPager: region == .gallery) ? .seek : nil
  }

  /// A full-width swipe covers up to two minutes, relative to touch-down.
  public func panTarget(from start: Double, translation: Double, width: Double) -> Double {
    let span = min(120, bounds.upperBound - bounds.lowerBound)
    return clamped(start + translation / max(1, width) * span)
  }

  /// Drawing stays proportional to the complete duration, even across seek gaps.
  public func fraction(_ seconds: Double) -> Double {
    guard seconds > bounds.lowerBound else { return 0 }
    guard seconds < bounds.upperBound else { return 1 }
    return (seconds - bounds.lowerBound) / (bounds.upperBound - bounds.lowerBound)
  }

  public func time(_ fraction: Double) -> Double {
    guard fraction > 0 else { return clamped(bounds.lowerBound) }
    guard fraction < 1 else { return clamped(bounds.upperBound) }
    return clamped(bounds.lowerBound + fraction * (bounds.upperBound - bounds.lowerBound))
  }

  public func clamped(_ seconds: Double) -> Double {
    let value = seconds.isNaN ? bounds.lowerBound : min(bounds.upperBound, max(bounds.lowerBound, seconds))
    let window = Self.nearest(to: value, in: targets) ?? bounds
    return min(window.upperBound, max(window.lowerBound, value))
  }

  private static func nearest(to value: Double, in windows: [ClosedRange<Double>]) -> ClosedRange<Double>? {
    func distance(_ window: ClosedRange<Double>) -> Double {
      max(0, window.lowerBound - value, value - window.upperBound)
    }
    return windows.min { lhs, rhs in
      let left = distance(lhs), right = distance(rhs)
      return left == right ? lhs.lowerBound < rhs.lowerBound : left < right
    }
  }
}

/// Only upcoming items may start a new load. Recently visited items can stay in
/// memory, but scrolling back must not fetch a discarded item speculatively.
public struct ShortMoviePlan<Row: Identifiable> where Row.ID == String {
  public let selected: Row
  public let upcoming: [Row]
  public let keep: Set<String>

  public init?(rows: [Row], focus: String, recent: [String], preload: Int, retained: Int, constrained: Bool) {
    guard let index = rows.firstIndex(where: { $0.id == focus }) else { return nil }
    selected = rows[index]
    var ids: Set<String> = [focus]
    let limit = constrained ? 0 : min(20, max(0, preload))
    upcoming = rows.dropFirst(index + 1).prefix(limit).filter { ids.insert($0.id).inserted }
    if !constrained {
      for id in recent.lazy.filter({ $0 != focus }).prefix(min(5, max(0, retained)))
          where rows.contains(where: { $0.id == id }) {
        ids.insert(id)
      }
    }
    keep = ids
  }
}
