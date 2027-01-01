import SwiftUI
import UIKit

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

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.headline)
                .foregroundStyle(.secondary).accessibilityHidden(true)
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

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.body.weight(.medium))
                .frame(minWidth: 25).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(destructive ? Color.red : Color.primary)
            .frame(minHeight: 44).contentShape(Rectangle())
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

/// Only the fitted media lives in the zooming coordinate space. UIKit tracks
/// both fingers, including a moving midpoint, and provides deceleration.
@MainActor final class AttachmentZoomView: UIScrollView, UIScrollViewDelegate {
    let surface: UIView
    var mediaSize: CGSize = .zero { didSet { if oldValue != mediaSize { setNeedsLayout() } } }
    var onSwipe: ((CGFloat) -> Void)? {
        didSet { turn.isEnabled = onSwipe != nil && !magnified && !isZooming }
    }
    var onZoom: ((Bool) -> Void)?
    var visibleAreaChanged: (() -> Void)?
    var magnified: Bool { zoomScale > minimumZoomScale + 0.001 }
    private var viewport: CGSize = .zero
    private var fitted: CGSize = .zero
    private let turn = UIPanGestureRecognizer()

    init(surface: UIView) {
        self.surface = surface
        super.init(frame: .zero)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        maximumZoomScale = 5
        clipsToBounds = true
        // Both images and player layers are passive. A hit on the rendered
        // frame must go through the same gesture arbitration as its margins.
        surface.isUserInteractionEnabled = false
        addSubview(surface)
        turn.isEnabled = false
        turn.maximumNumberOfTouches = 1
        turn.addTarget(self, action: #selector(swipe(_:)))
        addGestureRecognizer(turn)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        guard mediaSize.width > 0, mediaSize.height > 0 else {
            // A player layer needs a drawable area before the item reports its dimensions.
            if viewport == .zero { surface.frame = CGRect(origin: .zero, size: size) }
            return
        }
        let fit = min(size.width / mediaSize.width, size.height / mediaSize.height)
        let next = CGSize(width: mediaSize.width * fit, height: mediaSize.height * fit)
        guard viewport != size || fitted != next else { return }
        // A higher resolution image may arrive between two pinch events.
        // Do not interrupt the live gesture by resetting its transform.
        if isZooming && viewport == size { return }
        // Retain the same point in the picture through rotation, presentation
        // size updates, and replacement of a thumbnail by its full image.
        let scale = zoomScale
        let x = (contentOffset.x + viewport.width / 2 - surface.frame.minX) / max(1, surface.frame.width)
        let y = (contentOffset.y + viewport.height / 2 - surface.frame.minY) / max(1, surface.frame.height)
        viewport = size
        fitted = next
        zoomScale = 1
        surface.frame = CGRect(origin: .zero, size: next)
        contentSize = next
        zoomScale = scale
        centerSurface()
        func offset(_ fraction: CGFloat, _ length: CGFloat, _ visible: CGFloat) -> CGFloat {
            max(0, min(length - visible, length * fraction - visible / 2))
        }
        contentOffset = CGPoint(x: offset(x, contentSize.width, size.width),
                                y: offset(y, contentSize.height, size.height))
    }

    private func centerSurface() {
        surface.center = CGPoint(x: max(contentSize.width, bounds.width) / 2,
                                 y: max(contentSize.height, bounds.height) / 2)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { surface }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerSurface()
        visibleAreaChanged?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { visibleAreaChanged?() }

    func resetZoom() {
        guard zoomScale != 1 || isZooming || isDecelerating else { return }
        setZoomScale(1, animated: false)
        setContentOffset(.zero, animated: false)
        finishZoom()
    }

    override var accessibilityValue: String? {
        get { Double(zoomScale).formatted(.percent.precision(.fractionLength(0))) }
        set { super.accessibilityValue = newValue }
    }

    override func accessibilityIncrement() { adjustZoom(1) }
    override func accessibilityDecrement() { adjustZoom(-1) }

    private func adjustZoom(_ step: CGFloat) {
        let next = max(minimumZoomScale, min(maximumZoomScale, zoomScale + step))
        guard zoomScale != next else { return }
        let animated = !UIAccessibility.isReduceMotionEnabled
        setZoomScale(next, animated: animated)
        if !animated { finishZoom() }
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        turn.isEnabled = false
        onZoom?(true)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if settledImageScale(scale, maximum: maximumZoomScale) == 1 { zoomScale = 1 }
        finishZoom()
    }

    private func finishZoom() {
        turn.isEnabled = onSwipe != nil && !magnified
        onZoom?(magnified)
        setNeedsLayout()
    }

    func toggleZoom(at point: CGPoint? = nil) {
        guard fitted.width > 0, fitted.height > 0 else { return }
        let animated = !UIAccessibility.isReduceMotionEnabled
        if magnified {
            setZoomScale(1, animated: animated)
        } else {
            let fill = max(bounds.width / fitted.width, bounds.height / fitted.height)
            let scale = min(maximumZoomScale, point == nil ? fill : 2)
            let focus = point ?? CGPoint(x: fitted.width / 2, y: fitted.height / 2)
            let width = bounds.width / scale, height = bounds.height / scale
            zoom(to: CGRect(x: focus.x - width / 2, y: focus.y - height / 2,
                            width: width, height: height), animated: animated)
        }
        if !animated { finishZoom() }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === turn {
            let v = turn.velocity(in: self)
            return onSwipe != nil && !magnified && !isZooming && !isZoomBouncing
                && turn.numberOfTouches == 1 && abs(v.x) > 2 * abs(v.y)
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @objc private func swipe(_ sender: UIPanGestureRecognizer) {
        let delta = sender.translation(in: self)
        if sender.state == .ended, !magnified, !isZooming,
           abs(delta.x) > 55, abs(delta.x) > 2 * abs(delta.y) {
            onSwipe?(delta.x)
        }
    }
}

@MainActor struct ZoomablePhoto: UIViewRepresentable {
    let pixels: CGImage
    var maximumZoom: CGFloat = 5
    var label: String?
    var swipe: ((CGFloat) -> Void)?
    var zoomed: ((Bool) -> Void)?

    func makeUIView(context: Context) -> AttachmentZoomView {
        let scroll = AttachmentZoomView(surface: UIImageView())
        let twice = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        twice.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(twice)
        return scroll
    }

    func updateUIView(_ scroll: AttachmentZoomView, context: Context) {
        scroll.maximumZoomScale = maximumZoom
        scroll.accessibilityLabel = label
        scroll.isAccessibilityElement = label != nil
        scroll.accessibilityTraits = [.image, .adjustable]
        scroll.onSwipe = swipe
        scroll.onZoom = zoomed
        guard let image = scroll.surface as? UIImageView, image.image?.cgImage !== pixels else { return }
        image.image = UIImage(cgImage: pixels)
        scroll.mediaSize = CGSize(width: pixels.width, height: pixels.height)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    @MainActor final class Coordinator {
        @objc func doubleTap(_ sender: UITapGestureRecognizer) {
            guard let scroll = sender.view as? AttachmentZoomView else { return }
            scroll.toggleZoom(at: sender.location(in: scroll.surface))
        }
    }
}

/// Keep thumbnails passive. Only a dedicated viewer owns pan and magnify
/// gestures so that inline media never intercept vertical page scrolling.
struct ErokoPicture: View {
    let pixels: CGImage
    let title: String
    let open: (() -> Void)?
    var maximumZoom: CGFloat = 5
    @State private var zoomed = false

    var body: some View {
        if let open {
            Button(action: open) {
                Image(decorative: pixels, scale: 1).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 14)).contentShape(Rectangle())
                    .accessibilityLabel(title)
            }.buttonStyle(.plain)
        } else {
            ZoomablePhoto(pixels: pixels, maximumZoom: maximumZoom, label: title, zoomed: { zoomed = $0 })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .interactiveDismissDisabled(zoomed)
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
