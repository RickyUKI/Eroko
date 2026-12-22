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
