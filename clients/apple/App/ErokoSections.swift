import SwiftUI

/// Detail screens share spacing and semantic colors while retaining native
/// lists, menus, document pickers and the reader's own security boundaries.
private struct DetailPanel: ViewModifier {
    let inset: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.padding(inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

extension View {
    func erokoPanel(_ inset: CGFloat = 16) -> some View { modifier(DetailPanel(inset: inset)) }

    func erokoColumn(_ width: CGFloat = 760) -> some View {
        padding(.horizontal, ParkGap.page).padding(.vertical, 10)
            .frame(maxWidth: width).frame(maxWidth: .infinity)
    }

    func erokoDock() -> some View {
        buttonStyle(.plain).padding(.horizontal, 12).padding(.vertical, 4)
            .parkGlass(radius: 24).frame(maxWidth: 580)
            .padding(.horizontal, ParkGap.page).padding(.vertical, 6)
    }
}

struct ErokoHeading: View {
    let title: String
    let icon: String
    var count: Int? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.headline)
                .foregroundStyle(NextTheme.tint(scheme)).accessibilityHidden(true)
            Text(title).font(.title3.bold()).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            if let count {
                Text(String(count)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading).textCase(nil)
    }
}

struct ErokoCommand: View {
    let title: String
    let icon: String
    var destructive = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 17, weight: .medium))
                .frame(width: 25).foregroundStyle(destructive ? Color.red : NextTheme.tint(scheme))
            Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                .foregroundStyle(destructive ? Color.red : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }.frame(minHeight: 44).contentShape(Rectangle())
    }
}

struct ErokoPager: View {
    let position: Int
    let count: Int
    let tr: (String) -> String
    let jump: (Int) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button { move(-1) } label: { ParkControlIcon(symbol: "chevron.backward") }
                .accessibilityLabel(tr("上一页")).disabled(position <= 0)
                .keyboardShortcut(.leftArrow, modifiers: [])
            Spacer(minLength: 0)
            Text(String(position + 1) + " / " + String(count))
                .font(.subheadline.bold().monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: move(1)
                    case .decrement: move(-1)
                    @unknown default: break
                    }
                }
            Spacer(minLength: 0)
            Button { move(1) } label: { ParkControlIcon(symbol: "chevron.forward") }
                .accessibilityLabel(tr("下一页")).disabled(position + 1 >= count)
                .keyboardShortcut(.rightArrow, modifiers: [])
        }.erokoDock()
    }

    private func move(_ delta: Int) {
        let next = position + delta
        guard (0..<count).contains(next) else { return }
        jump(next)
    }
}

// Avoid trapping a swipe on a picture that's only a few pixels larger than its viewport.
func settledImageScale(_ proposed: CGFloat, maximum: CGFloat) -> CGFloat {
    proposed <= 1.04 ? 1 : min(maximum, proposed)
}

/// Keep thumbnails passive. Only a dedicated viewer owns pan and magnify
/// gestures so that inline media never intercept vertical page scrolling.
struct ErokoPicture: View {
    let pixels: CGImage
    let title: String
    let open: (() -> Void)?
    var maximumZoom: CGFloat = 5
    @State private var zoom: CGFloat = 1
    @GestureState private var scale: CGFloat = 1

    private var image: some View {
        Image(decorative: pixels, scale: 1).resizable().scaledToFit().accessibilityLabel(title)
    }

    var body: some View {
        if let open {
            Button(action: open) {
                image.clipShape(RoundedRectangle(cornerRadius: 14)).contentShape(Rectangle())
            }.buttonStyle(.plain)
        } else {
            GeometryReader { area in
                let factor = min(maximumZoom, max(1, zoom * scale))
                // The scrollable extent is the scaled photograph. Scaling
                // the letterbox too lets a drag move the entire photo offscreen.
                let fit = min(area.size.width / CGFloat(pixels.width), area.size.height / CGFloat(pixels.height))
                ScrollView(factor > 1 ? [.horizontal, .vertical] : [], showsIndicators: false) {
                    image.frame(width: CGFloat(pixels.width) * fit * factor, height: CGFloat(pixels.height) * fit * factor)
                        .frame(minWidth: area.size.width, minHeight: area.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { zoom = factor > 1 ? 1 : 2 }
                }.frame(width: area.size.width, height: area.size.height)
                    // At fit scale the parent pager owns horizontal swipes.
                    .scrollDisabled(factor <= 1)
                    .defaultScrollAnchor(.center)
                    .simultaneousGesture(MagnifyGesture()
                        .updating($scale) { value, scale, _ in scale = value.magnification }
                        .onEnded { zoom = settledImageScale(zoom * $0.magnification, maximum: maximumZoom) })
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(Text(Double(factor), format: .percent))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: zoom = min(maximumZoom, zoom + 1)
                        case .decrement: zoom = max(1, zoom - 1)
                        @unknown default: break
                        }
                    }
            }
        }
    }
}

/// A thumbnail in a scrolling form has no fixed viewport for zooming.
struct ErokoInlinePicture: View {
    let pixels: CGImage
    let title: String
    let tr: (String) -> String
    @State private var presented = false

    var body: some View {
        ErokoPicture(pixels: pixels, title: title, open: { presented = true })
            .accessibilityLabel(tr("查看图片"))
            .sheet(isPresented: $presented) {
                ErokoSheet(title: title, closeTitle: tr("关闭"), close: { presented = false }, actions: {}) {
                    ErokoPicture(pixels: pixels, title: title, open: nil)
                }
            }
    }
}
