import SwiftUI

/// Content rests on an opaque surface. Only the controls above moving media
/// use the platform's glass treatment.
private struct TransportPanel: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let radius: CGFloat

    func body(content: Content) -> some View {
        content.background(NextTheme.paper(scheme),
                           in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

extension View {
    func nextTransportPanel(_ radius: CGFloat = 22) -> some View {
        modifier(TransportPanel(radius: radius))
    }
}

struct TransportIcon: View {
    let symbol: String
    var active = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(active ? NextTheme.tint(scheme) : Color.primary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

/// Shared by the player and the merged transcript. All inputs/outputs are
/// seconds, even when the backing transcript uses integer milliseconds.
@MainActor struct NextTimeRail: View {
    let current: Double
    let duration: Double
    // Keep gesture updates local so the transcript and merged track index
    // stay unchanged while the user drags the thumb.
    @State private var preview: Double?
    let title: String
    var remaining = false
    let commit: (Double) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let valid = duration.isFinite && duration > 0
        let time = current.isFinite ? max(0, current) : 0
        let position = valid ? min(duration, max(0, preview ?? time)) : time
        VStack(spacing: 0) {
            ParkScrubber(value: valid ? min(time, duration) : 0, limit: valid ? duration : 1,
                         preview: $preview, title: title, describe: voiceTime) { target in
                guard valid, target.isFinite else { return }
                commit(min(duration, max(0, target)))
            }
            .disabled(!valid).tint(NextTheme.tint(scheme)).frame(minHeight: 44)
            HStack {
                Text(voiceTime(position)).foregroundStyle(preview == nil ? Color.primary : NextTheme.tint(scheme))
                Spacer(minLength: 8)
                if valid {
                    Text(remaining ? "−" + voiceTime(duration - position) : voiceTime(duration))
                } else { Text(verbatim: "–:––") }
            }
            .font(.footnote.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.72)
        }
    }
}

struct NextReadingProgress: View {
    let progress: Double
    let chapter: Int?
    let total: Int
    let title: String
    let seek: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sizeCategory) private var size

    var body: some View {
        Button(action: seek) {
            HStack(spacing: 12) {
                if let chapter, total > 1, !size.isAccessibilityCategory {
                    Label(String(chapter + 1) + " / " + String(total), systemImage: "book")
                        .labelStyle(.titleAndIcon).fixedSize()
                }
                ProgressView(value: progress).progressViewStyle(.linear).tint(NextTheme.tint(scheme))
                Text(progress, format: .percent.precision(.fractionLength(0))).fixedSize()
                Image(systemName: "slider.horizontal.3").foregroundStyle(NextTheme.tint(scheme))
            }
            .font(.footnote.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(Text(title))
        .accessibilityValue(Text(progress, format: .percent))
        .accessibilityIdentifier("novel-seek")
    }
}
