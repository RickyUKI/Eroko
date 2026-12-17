import Foundation

enum ErokoBudget {
    static var constrained: Bool {
        let system = ProcessInfo.processInfo
        if system.isLowPowerModeEnabled { return true }
        switch system.thermalState {
        case .fair, .nominal: return false
        default: return true
        }
    }

    static let artworkBytes = min(96 << 20, max(24 << 20, Int(ProcessInfo.processInfo.physicalMemory / 96)))

    static func pixels(size: CGSize, scale: CGFloat, limit: Int) -> Int {
        let edge = max(size.width, size.height) * scale
        guard limit > 0, edge.isFinite, edge > 0 else { return 0 }
        // Resize only across buckets, never for fractional changes while scrolling.
        let buckets = [96, 160, 256, 320, 440, 512, 640, 800, 1024, 1280, 1600, 2048]
        return min(limit, buckets.first(where: { CGFloat($0) >= edge }) ?? limit)
    }
}
