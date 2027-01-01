import SwiftUI
import Observation
import UniformTypeIdentifiers
import ParkCore
import ImageIO
import LocalAuthentication
import UIKit

@MainActor private struct ReaderHardwareKeys: UIViewRepresentable {
    let rtl: Bool
    let vertical: Bool
    let showsPageButtons: Bool
    let canAdvance: (Int32) -> Bool
    let advance: (Int32) -> Void

    func makeUIView(context: Context) -> Target { Target() }

    func updateUIView(_ target: Target, context: Context) {
        let horizontal: Int32 = rtl ? 1 : -1
        var steps = [UIKeyCommand.inputLeftArrow: horizontal, UIKeyCommand.inputRightArrow: -horizontal]
        if !showsPageButtons {
            steps[UIKeyCommand.inputPageUp] = -1
            steps[UIKeyCommand.inputPageDown] = 1
        }
        if vertical {
            steps[UIKeyCommand.inputUpArrow] = -1
            steps[UIKeyCommand.inputDownArrow] = 1
        }
        target.advance = advance
        target.updateCommands(steps.filter { canAdvance($0.value) })
    }

    static func dismantleUIView(_ target: Target, coordinator: ()) { target.detach() }

    final class Target: UIView {
        private var steps: [String: Int32] = [:]
        private weak var owner: UIViewController?
        private var commands: [UIKeyCommand] = []
        private let identifier = UUID().uuidString
        var advance: ((Int32) -> Void)?
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

        func updateCommands(_ values: [String: Int32]) {
            guard values != steps || owner == nil else { return }
            steps = values
            install()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            install()
        }

        private func install() {
            detach()
            guard let window, !steps.isEmpty else { return }
            var responder = next
            while let current = responder, !(current is UIViewController) { responder = current.next }
            guard let controller = responder as? UIViewController else { return }
            owner = controller
            NotificationCenter.default.addObserver(self, selector: #selector(turn(_:)),
                                                  name: .parkReaderHardwareKey, object: window)
            for key in steps.keys.sorted() {
                let command = UIKeyCommand(title: "", action: #selector(UIWindow.parkReaderTurn(_:)),
                                           input: key, modifierFlags: [], propertyList: identifier)
                command.wantsPriorityOverSystemBehavior = true
                command.allowsAutomaticMirroring = false
                controller.addKeyCommand(command)
                commands.append(command)
            }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self, name: .parkReaderHardwareKey, object: nil)
            for command in commands { owner?.removeKeyCommand(command) }
            commands.removeAll()
            owner = nil
        }

        @objc private func turn(_ event: Notification) {
            guard window?.isKeyWindow == true, owner?.presentedViewController == nil,
                  let command = event.userInfo?["command"] as? UIKeyCommand,
                  command.propertyList as? String == identifier, let input = command.input,
                  let delta = steps[input] else { return }
            advance?(delta)
        }
    }
}

private extension Notification.Name {
    static let parkReaderHardwareKey = Notification.Name("park.reader.hardwareKey")
}

private extension UIWindow {
    @objc func parkReaderTurn(_ command: UIKeyCommand) {
        NotificationCenter.default.post(name: .parkReaderHardwareKey, object: self, userInfo: ["command": command])
    }
}

/// Keep page pairing stable while progress, controls and gestures change.
@MainActor private final class ComicPagingPlan {
    private struct Input: Equatable {
        let aspects: [Double]
        let dual, coverSingle, splitWide, rtl: Bool
    }

    private var previous: Input?
    private var rows = [ComicSpread]()

    func pages(aspects: [Double], dual: Bool, coverSingle: Bool, splitWide: Bool, rtl: Bool) -> [ComicSpread] {
        let input = Input(aspects: aspects, dual: dual, coverSingle: coverSingle, splitWide: splitWide, rtl: rtl)
        if previous != input {
            previous = input
            rows = NextEngine.spreads(aspects: aspects, dual: dual, coverSingle: coverSingle, splitWide: splitWide, rtl: rtl)
        }
        return rows
    }
}

/// A spread and a lazy strip contain interactive SwiftUI pages. Keep their
/// menus and the strip's own vertical scroller, and use UIKit's live two-finger
/// midpoint in the untransformed viewport instead of a fixed start anchor.
@MainActor private struct CanvasGesture<Recognizer: UIGestureRecognizer>: UIGestureRecognizerRepresentable {
    var enabled = true
    let make: () -> Recognizer
    let handle: (Recognizer, CGPoint) -> Void

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other is UIPinchGestureRecognizer || (other is UIPanGestureRecognizer && !(other is UIScreenEdgePanGestureRecognizer))
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> Recognizer {
        let gesture = make()
        gesture.delegate = context.coordinator
        gesture.isEnabled = enabled
        return gesture
    }

    func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        if recognizer.isEnabled != enabled { recognizer.isEnabled = enabled }
    }

    func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {
        handle(recognizer, recognizer.numberOfTouches > 0 ? context.converter.localLocation : .zero)
    }
}

/// Only the current pinch needs an absolute offset. Page numbers are always
/// taken from visible row geometry, never from the lazy stack's estimated size.
@MainActor @Observable private final class StripZoom {
    @ObservationIgnored var offset: CGFloat = 0
    var position = ScrollPosition()
    var followingScroll = false

    func move(to y: CGFloat) {
        followingScroll = true
        position.scrollTo(y: max(0, y))
    }
}

private struct ReaderCanvasGestures: ViewModifier {
    @Binding var zoomed: Bool
    let vertical: Bool
    var strip: StripZoom? = nil
    private var continuous: Bool { strip != nil }
    let pageTap: (UnitPoint) -> Bool
    let tap: (UnitPoint) -> Void
    var swipe: ((CGFloat) -> Void)? = nil
    var aspect: CGFloat? = nil

    private struct Pose {
        var scale: CGFloat = 1
        var offset: CGSize = .zero

        func adjusted(to proposed: CGFloat, around anchor: UnitPoint = .center, pan: CGSize = .zero,
                      viewport: CGSize, aspect: CGFloat?) -> Pose {
            let next = min(6, max(1, proposed))
            guard next > 1 else { return Pose() }
            var fitted = viewport
            if let aspect, aspect > 0 {
                fitted.width = min(viewport.width, viewport.height * aspect)
                fitted.height = min(viewport.height, viewport.width / aspect)
            }
            // Project the pixel at the starting midpoint onto its live position.
            let ratio = next / scale
            func shift(_ original: CGFloat, _ center: CGFloat, _ drag: CGFloat,
                       _ length: CGFloat, _ content: CGFloat) -> CGFloat {
                let limit = max(0, (content * next - length) / 2)
                let value = original * ratio + (center - 0.5) * length * (1 - ratio) + drag
                return min(limit, max(-limit, value))
            }
            return Pose(scale: next, offset: CGSize(
                width: shift(offset.width, anchor.x, pan.width, viewport.width, fitted.width),
                height: shift(offset.height, anchor.y, pan.height, viewport.height, fitted.height)))
        }
    }

    @Environment(\.layoutDirection) private var direction
    @State private var settled = Pose()
    @State private var live: Pose?
    @State private var pinch: (base: Pose, start: CGPoint, top: CGFloat)?
    @State private var panStart: CGPoint?

    private func commit(_ pose: Pose) {
        let scale = settledImageScale(pose.scale, maximum: 6)
        live = nil
        panStart = nil
        pinch = nil
        settled = scale == 1 ? Pose() : pose
        zoomed = scale > 1
    }

    private func magnify(_ gesture: UIPinchGestureRecognizer, point: CGPoint, size: CGSize, base: Pose) {
        if gesture.state == .began {
            pinch = (live ?? base, point, strip?.offset ?? 0)
            panStart = nil
        }
        guard let pinch else { return }
        switch gesture.state {
        case .began, .changed:
            guard gesture.numberOfTouches >= 2 else { return }
            let anchor = UnitPoint(x: pinch.start.x / max(1, size.width), y: pinch.start.y / max(1, size.height))
            let delta = CGSize(width: point.x - pinch.start.x, height: point.y - pinch.start.y)
            let next = pinch.base.adjusted(to: pinch.base.scale * gesture.scale, around: anchor,
                                          pan: delta, viewport: size, aspect: aspect)
            live = next
            strip?.move(to: pinch.top + pinch.start.y / pinch.base.scale - point.y / next.scale)
        case .ended:
            // Once either finger lifts, the remaining touch is not a midpoint.
            commit(live ?? pinch.base)
        case .cancelled, .failed:
            strip?.move(to: pinch.top)
            commit(pinch.base)
        default: break
        }
    }

    private func pan(_ gesture: UIPanGestureRecognizer, point: CGPoint, size: CGSize, base: Pose) {
        guard pinch == nil else { return }
        let delta = gesture.translation(in: gesture.view)
        if gesture.state == .began { panStart = CGPoint(x: point.x - delta.x, y: point.y - delta.y) }
        guard let start = panStart else { return }
        if gesture.state == .cancelled || gesture.state == .failed {
            panStart = nil
            live = nil
            return
        }
        if base.scale > 1 {
            let pose = base.adjusted(to: base.scale, pan: CGSize(width: delta.x, height: delta.y),
                                     viewport: size, aspect: aspect)
            if gesture.state == .ended { commit(pose) } else { live = pose }
        } else if gesture.state == .ended {
            panStart = nil
            guard !vertical, abs(delta.x) >= 35, abs(delta.x) > abs(delta.y) else { return }
            let rtl = direction == .rightToLeft
            let distanceToEdge = rtl ? size.width - start.x : start.x
            if distanceToEdge < 24, rtl ? delta.x < 0 : delta.x > 0 { return }
            swipe?(delta.x)
        }
    }

    func body(content: Content) -> some View {
        GeometryReader { area in
            let base = zoomed ? settled : Pose()
            let display = live ?? base
            // The strip keeps its native scroll view and row coordinates.
            // Its visible height in *unscaled* points shrinks with zoom so
            // the last row and the reading progress reach the same stop.
            content
                .frame(height: continuous ? area.size.height / display.scale : nil)
                .scaleEffect(display.scale, anchor: continuous ? .top : .center)
                .offset(x: display.offset.width, y: continuous ? 0 : display.offset.height)
                .frame(width: area.size.width, height: area.size.height, alignment: continuous ? .top : .center)
                .clipped().contentShape(Rectangle())
                .modifier(ReaderTaps(immediate: { !zoomed && pageTap($0) }, tap: { point in
                    if live == nil { tap(point) }
                }, doubleTap: { point in
                    let next = base.adjusted(to: zoomed ? 1 : 2, around: point, viewport: area.size, aspect: aspect)
                    if let strip { strip.move(to: strip.offset + point.y * area.size.height * (1 / base.scale - 1 / next.scale)) }
                    commit(next)
                }))
                .gesture(CanvasGesture<UIPinchGestureRecognizer>(make: { UIPinchGestureRecognizer() }) { gesture, point in
                    magnify(gesture, point: point, size: area.size, base: base)
                })
                .gesture(CanvasGesture<UIPanGestureRecognizer>(enabled: !vertical || zoomed, make: {
                    let pan = UIPanGestureRecognizer()
                    pan.maximumNumberOfTouches = 1
                    return pan
                }) { gesture, point in
                    pan(gesture, point: point, size: area.size, base: base)
                })
                .onChange(of: area.size) { old, next in
                    if old.width != next.width || continuous { commit(Pose()) }
                }
        }
    }
}

private struct ReaderImageContext: Sendable {
    let source: String
    let library: SourceLibrary
    let previews: [SiteThumbnail]
}

private struct ReaderImageKey: EnvironmentKey {
    static let defaultValue: ReaderImageContext? = nil
}

private extension EnvironmentValues {
    var readerImages: ReaderImageContext? {
        get { self[ReaderImageKey.self] }
        set { self[ReaderImageKey.self] = newValue }
    }
}

// Only a failed visible page can offer a visit. Never prompt from prefetch,
// or use a different page's URL just because its host happens to match.
@MainActor private struct ComicImageRetry: View {
    let session: ProgressSession
    let index: Int32
    let tr: (String) -> String
    let retry: () -> Void
    @Environment(\.readerImages) private var context
    @Environment(\.privacyObscured) private var obscured
    @State private var gate: ImageHostVisit?
    @State private var showing = false

    var body: some View {
        Group {
            if let gate, gate.active {
                Button {
                    if gate.active { showing = true } else { retry() }
                } label: { Label(tr("去确认"), systemImage: "checkmark.shield") }
                    .sheet(isPresented: $showing) {
                        SiteVisit(image: gate, tr: tr) { success in
                            showing = false
                            if success, let context { ParkArtwork.shared.verified(source: context.source) }
                        }.opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
                    }
            } else {
                Button(tr("重试"), action: retry)
            }
        }
        .onChange(of: obscured) { _, value in if value { showing = false } }
        .onChange(of: context.map { ParkArtwork.shared.revision(for: $0.source) }) { showing = false; gate = nil }
        .onChange(of: context.map { ParkArtwork.shared.verificationID($0.source) }) { retry() }
        .task(id: index) {
            gate = nil
            guard let context, context.previews.indices.contains(Int(index)) else { return }
            let item = context.previews[Int(index)]
            guard item.index == nil || item.index == Int(index) else { return }
            let visit = await session.pendingImageVisit(context.library, source: context.source, address: item.url)
            if !Task.isCancelled { gate = visit }
        }
    }
}

/// Private to the open chapter. The original file is still used for export.
@MainActor private final class PagedImages {
    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.countLimit = 4
        cache.totalCostLimit = min(48 << 20, ErokoBudget.artworkBytes)
    }

    func clear() { cache.removeAllObjects() }

    func page(_ index: Int32, in chapter: ChapterImages, session: ProgressSession,
              crop: Bool, size: Int) async throws -> CGImage {
        try Task.checkCancellation()
        let key = "\(index)/\(crop)/\(size)" as NSString
        if let pixels = cache.object(forKey: key) { return pixels }
        let asset = try await session.pageImage(chapter, index: index, crop: crop)
        let pixels = try await decodedPage(asset, maxSize: size)
        try Task.checkCancellation()
        let cost = pixels.bytesPerRow * pixels.height
        if cost <= cache.totalCostLimit, !ErokoBudget.constrained {
            cache.setObject(pixels, forKey: key, cost: cost)
        }
        return pixels
    }
}

@MainActor struct PageReader: View {
    let incognito:Bool
    let tr:(String)->String
    let session: ProgressSession
    let key: ChapterKey
    let work: LibraryWork
    let showBack: Bool
    let back: () -> Void
    var library:SourceLibrary? = nil
    var initialPage: Int? = nil
    var imagePreviews: [SiteThumbnail] = []
    var changeChapter: ((ChapterKey) -> Void)?
    @State private var images: ChapterImages?
    @State private var pagedImages = PagedImages()
    @State private var pageSize = 2560
    @State private var decodedSize = 0
    @Environment(\.displayScale) private var pixelScale
    @State private var image: CGImage?
    @State private var current: Int32 = 0
    @State private var count: Int32 = 0
    @State private var sliderPage: Double?
    @State private var requested: Int32?
    @State private var retry = 0
    @State private var failedIndex: Int32 = 0
    @State private var busy = true
    @State private var failed = false

    private struct VisibleRead { let token:UUID;let turn:PageTurn }
    @State private var visibleRead:VisibleRead?
    @State private var renderedPages = Set<Int32>()
    @State private var settingsLoaded = false
    private var vertical: Bool { readingSettings?.effective == .vertical }
    // Even in continuous mode a single image uses the fitted, zoomable canvas.
    private var usesStrip: Bool { vertical && count > 1 }
    @State private var stripEnd: ClosedRange<Int32>?
    private var hasPageStops: Bool { count > 1 && !(usesStrip && stripEnd?.lowerBound == 0) }
    private var hasPageActions: Bool {
        hasPageStops || (count > 0 && (canAdvance(-1) || canAdvance(1)))
    }
    @State private var headerHeight: CGFloat = 50
    @State private var footerHeight: CGFloat = 54
    @State private var prefetch:Task<Void,Never>?
    @State private var appearance: ComicAppearance?
    @State private var showAppearance = false
    @State private var showingDirectory = false
    @State private var orientationBeforeAppearance: String?
    @State private var controlsVisible = true
    @State private var display = ReaderDisplayActivity()
    @State private var orientationDenied = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.privacyObscured) private var obscured
    @State private var readingSettings: ComicReadingSettings?
    @State private var savingMode = false
    @State private var modeError = false
    @State private var settingsRevision = 0
    @State private var scrollTarget: Int32?
    @State private var pageAspects = [Double]()
    @State private var viewport = ComicViewport(size: .zero)
    @AppStorage("eroko.reader.innerDual") private var innerDual: Bool?
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var trailingHalf = false
    @State private var zoomed = false
    @State private var stripZoom = StripZoom()
    private struct OriginalSelection: Identifiable { let id: Int32 }
    @State private var originalSelection: OriginalSelection?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var pagingPlan = ComicPagingPlan()

    private var useSpreads: Bool {
        guard let appearance, let readingSettings else { return false }
        return viewport.dual(appearance: appearance, mode: readingSettings.effective, override: innerDual)
    }

    private var spreads: [ComicSpread] {
        // A single image is always one complete canvas, even with wide-page splitting enabled.
        pagingPlan.pages(aspects: pageAspects, dual: useSpreads, coverSingle: appearance?.coverSingle != false,
                         splitWide: count > 1 && appearance?.splitWide == true,
                         rtl: readingSettings?.effective == .rightToLeft)
    }

    private func ordinal(in pages: [ComicSpread]) -> Int? {
        ComicSpread.ordinal(containing: current, trailingHalf: trailingHalf, in: pages)
    }

    private var currentSpread: ComicSpread? {
        let pages = spreads
        return ordinal(in: pages).map { pages[$0] }
    }

    private var pageLabel: Text {
        if let sliderPage { return Text("\(Int(sliderPage.rounded()) + 1) / \(count)") }
        if viewport.canPair, !vertical, let spread = currentSpread, let other = spread.second {
            return Text("\(spread.first + 1)–\(other + 1) / \(count)")
        }
        return Text("\(current + 1) / \(count)")
    }

    // A folded book can have unequal sides. Keep single-page artwork,
    // continuous strips and interactive bars clear of the physical hinge.
    private var excludedEdge: Edge.Set {
        let rightPane = (viewport.singlePane?.minX ?? 0) > 0
        return rightPane != (layoutDirection == .rightToLeft) ? .leading : .trailing
    }

    private var innerDualSetting: Binding<Bool>? {
        guard viewport.canPair, let appearance else { return nil }
        return Binding(get: { innerDual ?? appearance.defaultInnerDual }, set: { innerDual = $0 })
    }

    private func changeMode(_ operation: @escaping () async throws -> Void) {
        guard !savingMode else { return }
        savingMode = true
        Task {
            defer { savingMode = false }
            do { try await operation(); modeError = false }
            catch { modeError = true }
        }
    }

    private var modeMenu: some View {
        Menu {
            if let appearance {
                Button(tr("外观")) {
                    orientationBeforeAppearance = appearance.orientation
                    showAppearance = true
                }
            }
            if let settings = readingSettings {
                if let innerDualSetting, !vertical {
                    Toggle(tr("展开时双页显示"), isOn: innerDualSetting)
                }
                Picker(tr("阅读模式（仅本作）"), selection: Binding(
                    get: { settings.effective },
                    set: { value in changeMode { try await session.setComicMode(key, mode: value) } }
                )) {
                    ForEach(ComicReadingMode.allCases, id: \.self) { mode in
                        let dualHint = vertical && mode != .vertical && innerDualSetting?.wrappedValue == true
                        Text(tr(mode.label) + (dualHint ? " · " + tr("双页显示") : "")).tag(mode)
                    }
                }
                if settings.workMode != nil {
                    if settings.workMode != settings.defaultMode {
                        Button(tr("设为默认")) { changeMode { try await session.promoteComicMode(key) } }
                    }
                    Button(tr("跟随默认")) { changeMode { try await session.setComicMode(key, mode: nil) } }
                }
            } else {
                Button(tr("重试")) { settingsRevision += 1 }
            }
        } label: {
            ParkControlIcon(symbol: "slider.horizontal.3")
        }.buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(tr("阅读设置")).disabled(savingMode)
    }

    var body: some View {
        VStack(spacing: 0) {
            if failed {
                VStack(spacing: 16) {
                    Image(systemName: "photo.badge.exclamationmark").font(.largeTitle).foregroundStyle(.secondary)
                    Text(tr("加载失败")).font(.headline)
                    ComicImageRetry(session: session, index: failedIndex, tr: tr) { retry += 1 }.parkPrimary()
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(excludedEdge, viewport.excludedWidth)
                .padding(.bottom, viewport.reservedBottom)
            } else if usesStrip, let images {
                ComicPageStrip(zoom: stripZoom, session: session, images: images, appearance: appearance, count: count, aspects: pageAspects,
                               initial: current, jump: scrollTarget, tr: tr,
                               original: { originalSelection = OriginalSelection(id: $0) },
                               rendered: { page, ready in
                                   if ready {
                                       renderedPages.insert(page)
                                       if page == current { recheckVisiblePage() }
                                   } else { renderedPages.remove(page) }
                               },
                               measured: { page, aspect in
                                   if pageAspects.indices.contains(Int(page)), pageAspects[Int(page)] == 0 {
                                       pageAspects[Int(page)] = aspect
                                   }
                               }, visible: trackStrip)
                .background(readerBackground)
                .task(id:visibleRead?.token){await saveVisiblePage()}
                .modifier(ReaderCanvasGestures(zoomed: $zoomed, vertical: true, strip: stripZoom,
                                               pageTap: isPageTap, tap: tapped))
                .padding(excludedEdge, viewport.excludedWidth)
                .padding(.bottom, viewport.reservedBottom)
                .background(readerBackground)
            } else if let image {
                GeometryReader { area in
                    let spread = vertical ? nil : currentSpread
                    let pane = spread?.second == nil ? viewport.singlePane : nil
                    let bounds = pane?.size ?? area.size
                    // Match the zoom viewport to the visible artwork area. Symmetric
                    // clearance keeps the centre fixed when the controls disappear.
                    let bar = max(headerHeight, viewport.lowerPane == nil && hasPageActions ? footerHeight : 0)
                    let inset = count == 1 && controlsVisible ? min(bar + 8, bounds.height / 2) : 0
                    let bottom = viewport.lowerPane == nil ? inset : 0
                    let size = CGSize(width: bounds.width, height: max(0, bounds.height - inset - bottom))
                    HStack(spacing: viewport.gutter) {
                        if let spread, let other = spread.second, let images {
                            let pair = readingSettings?.effective == .rightToLeft ? [other, spread.first] : [spread.first, other]
                            let left = viewport.leftWidth ?? size.width / 2
                            let right = max(0, size.width - left - viewport.gutter)
                            ForEach(pair, id: \.self) { page in
                                let isLeft = page == pair.first
                                let spine: Alignment = isLeft ? .trailing : .leading
                                Group {
                                    if page == current { ReaderArtwork(image: image, appearance: appearance) }
                                    else {
                                        ComicStripImage(session: session, chapter: images, index: page, tr: tr, appearance: appearance,
                                                        pagedImages: pagedImages, pageSize: zoomed ? 4096 : pageSize) { aspect in
                                            if pageAspects.indices.contains(Int(page)), pageAspects[Int(page)] == 0 {
                                                pageAspects[Int(page)] = aspect
                                            }
                                        }
                                    }
                                }
                                // Unequal safe areas must not change the scale of facing pages.
                                .frame(width: min(left, right), height: size.height,
                                       alignment: viewport.leftWidth == nil ? .center : spine)
                                .frame(width: isLeft ? left : right, alignment: spine)
                                .accessibilityIdentifier("reader-page-" + String(page + 1))
                                .contentShape(Rectangle()).parkContextMenu { originalButton(page) }
                            }
                        } else {
                            ZStack {
                                ReaderArtwork(image: halfImage(image, spread?.half), appearance: appearance)
                                    .id(current)
                                    .transition(.opacity)
                            }
                            .frame(width: size.width, height: size.height)
                            .contentShape(Rectangle()).parkContextMenu { originalButton(current) }
                        }
                    }.environment(\.layoutDirection, .leftToRight)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("reading-canvas")
                    .modifier(ReaderCanvasGestures(zoomed: $zoomed, vertical: vertical, pageTap: isPageTap, tap: tapped,
                        swipe: { delta in
                            guard !busy else { return }
                            let next = (delta < 0) != (readingSettings?.effective == .rightToLeft)
                            advance(next ? 1 : -1)
                        }, aspect: spread?.second == nil
                            ? CGFloat(image.width) / CGFloat(image.height) * (spread?.half == nil ? 1 : 0.5)
                            : nil))
                    .padding(.top, inset).padding(.bottom, bottom)
                    .padding(excludedEdge, pane == nil ? 0 : viewport.excludedWidth)
                    .padding(.bottom, max(0, area.size.height - bounds.height))
                    .background(readerBackground)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("reader-viewport")
                .task(id:visibleRead?.token){await saveVisiblePage()}
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(excludedEdge, viewport.excludedWidth).padding(.bottom, viewport.reservedBottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(readerBackground.ignoresSafeArea())
        .overlay(alignment: .bottom) { tabletopGestures }
        .environment(\.readerImages, library.map { ReaderImageContext(source: key.source, library: $0, previews: imagePreviews) })
        .parkEdgeBack(enabled: showBack && !controlsVisible && !failed && !zoomed, back)
        .overlay(alignment: .top) {
            if controlsVisible || failed {
                ParkGlassGroup {
                    HStack(spacing: 8) {
                        if showBack { ParkBack(tr("返回"), allowsSwipe: !zoomed, action: back) }
                        HStack(spacing: 10) {
                            Text(work.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            Spacer(minLength: 0)
                            if count > 0 {
                                pageLabel
                                    .font(.caption.monospacedDigit()).fixedSize().accessibilityIdentifier("comic-position")
                            }
                            modeMenu
                        }.padding(.leading, 14).padding(.trailing, 6).frame(minHeight: 46).parkGlass()
                    }.padding(.horizontal, 12).padding(.top, 4)
                }.padding(excludedEdge, viewport.excludedWidth)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            }
        }
        .overlay(alignment: .bottom) {
            if controlsVisible && !failed && hasPageActions {
                VStack(spacing: 0) {
                if hasPageStops {
                    ParkScrubber(value: Double(current), limit: Double(count - 1), preview: $sliderPage,
                                 title: tr("页码"), describe: { String(Int($0.rounded()) + 1) }) {
                        turn(Int32($0.rounded()))
                    }.accessibilityIdentifier("reader-progress").padding(.horizontal)
                }
                HStack {
                    Button { advance(-1) } label: { ReaderStep(title: tr("上一页"), next: false) }.buttonStyle(.plain).disabled(busy || !canAdvance(-1))
                        .keyboardShortcut(.pageUp, modifiers: [])
                    Spacer()
                    if changeChapter != nil && work.chapters.count > 1 {
                        Menu {
                            Button(tr("章节目录")) { showingDirectory = true }
                            Divider()
                            Button(tr("上一章")) { openAdjacent(-1) }.disabled(adjacent(-1) == nil)
                            Button(tr("下一章")) { openAdjacent(1) }.disabled(adjacent(1) == nil)
                        } label: {
                            ViewThatFits(in: .horizontal) {
                                Label(tr("章节"), systemImage: "list.bullet")
                                    .font(.subheadline.weight(.semibold)).fixedSize()
                                ParkControlIcon(symbol: "list.bullet")
                            }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(tr("章节")).disabled(busy)
                        Spacer()
                    }
                    Button { advance(1) } label: { ReaderStep(title: tr("下一页"), next: true) }.buttonStyle(.plain).disabled(busy || !canAdvance(1))
                        .keyboardShortcut(.pageDown, modifiers: [])
                }.environment(\.layoutDirection, readingSettings?.effective == .rightToLeft ? .rightToLeft : .leftToRight)
                 .padding(.horizontal, 16).frame(minHeight: 44)
                }
                .padding(.top, 6).parkGlass().padding(.horizontal, 12).padding(.bottom, 4)
                .padding(excludedEdge, viewport.excludedWidth)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
            } else if !controlsVisible && !failed && appearance?.showPageNumber != false && count > 1 {
                pageLabel.font(.caption).monospacedDigit().padding(8).parkGlass().allowsHitTesting(false)
                    .padding(excludedEdge, viewport.excludedWidth)
            }
        }
        .preferredColorScheme(appearance?.background == "white" || appearance?.background == "gray" ? .light : .dark)
        .statusBar(hidden: !controlsVisible)
        .background {
            if phase == .active, !obscured, originalSelection == nil, !showAppearance, !showingDirectory, !zoomed {
                ReaderHardwareKeys(rtl: readingSettings?.effective == .rightToLeft,
                                   vertical: readingSettings?.effective == .vertical,
                                   showsPageButtons: controlsVisible,
                                   canAdvance: { !busy && canAdvance($0) }, advance: { advance($0) })
            }
        }
        .background(ReaderSceneOrientation(preference: obscured ? "auto" : orientationBeforeAppearance ?? appearance?.orientation ?? "auto") { orientationDenied = $0 })
        .overlay(alignment: .top) {
            VStack(spacing: 6) {
                if modeError {
                    Button { modeError = false; settingsRevision += 1 } label: {
                        Text(tr("保存失败，请重试")).padding(.horizontal, 12)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).parkGlass(interactive: true)
                }
                if controlsVisible && orientationDenied {
                    Text(tr("当前窗口的方向由系统管理")).font(.caption).padding(8).parkGlass()
                        .allowsHitTesting(false)
                }
            }.padding(.top, controlsVisible || failed ? headerHeight + 4 : 4)
                .padding(excludedEdge, viewport.excludedWidth)
        }
        .background(GeometryReader { area in
            let next = ComicViewport(size: area.size, fold: DisplayFold.read(in: area))
            let pane = next.singlePane?.size ?? area.size
            let edge = max(pane.width, pane.height) * pixelScale
            let bucket = min(4096, max(1024, Int((edge / 256).rounded(.up)) * 256))
            Color.clear.onChange(of: bucket, initial: true) { _, value in
                if edge > 0 { pageSize = value }
            }.onChange(of: next, initial: true) { _, value in
                // Changing display never turns a source page or commits a read.
                viewport = value
            }
        })
        .onChange(of: useSpreads) { zoomed = false }
        .task(id: retry) { if settingsLoaded { await load() } }
        .task(id: [Int(current), zoomed ? 4096 : pageSize, busy ? 1 : 0]) {
            let size = zoomed ? 4096 : pageSize
            guard !busy, !failed, image != nil, let images, !usesStrip, size > decodedSize else { return }
            // Allow resize and zoom gestures to settle. A failed upgrade must
            // leave the current image, position and progress untouched.
            do {
                try await Task.sleep(for: .milliseconds(180))
                let pixels = try await pagedImages.page(current, in: images, session: session,
                                                       crop: appearance?.crop == true, size: size)
                try Task.checkCancellation()
                image = pixels
                decodedSize = size
            } catch {}
        }
        .onChange(of: ParkArtwork.shared.revision(for: key.source)) { pagedImages.clear() }
         .task(id: settingsRevision) {
            defer {
                if !Task.isCancelled && !settingsLoaded { settingsLoaded = true; retry += 1 }
            }
            do {
                let settings = try await session.comicReadingSettings(key)
                let view = try await session.comicAppearance()
                try Task.checkCancellation()
                let cropChanged = (appearance?.crop ?? false) != view.crop
                let layoutChanged = vertical != (settings.effective == .vertical)
                appearance = view
                readingSettings = settings
                if settingsLoaded && (cropChanged || layoutChanged) {
                    zoomed = false
                    renderedPages.removeAll()
                    scrollTarget = nil
                    stripEnd = nil
                    requested = current
                    retry += 1
                }
                modeError = false
            } catch { if !Task.isCancelled { modeError = true } }
         }
         .onReceive(NotificationCenter.default.publisher(for: .parkReaderModeChanged)) { _ in settingsRevision += 1 }
         .sheet(isPresented: $showingDirectory) {
            ReaderChapterDirectory(chapters: work.chapters, currentID: key.chapterId, tr: tr,
                                   close: { showingDirectory = false }) { next in
                showingDirectory = false
                guard next != key.chapterId, !busy else { return }
                changeChapter?(ChapterKey(source: key.source, workId: key.workId, chapterId: next))
            }
         }
         .sheet(isPresented: $showAppearance, onDismiss: { orientationBeforeAppearance = nil }) {
            if let appearance {
                ReaderAppearanceForm(original: appearance, vertical: vertical, session: session, tr: tr, innerDual: innerDualSetting)
            }
         }
         .sheet(item: $originalSelection) { selection in
             if let images { OriginalPageActions(session: session, images: images, index: selection.id, tr: tr) }
         }
         .onAppear { display.set(holdingDisplay) }
         .onChange(of: holdingDisplay) { _, value in display.set(value) }
         .onDisappear { display.set(false); stopPrefetch(); pagedImages.clear() }
         .onChange(of:phase){ _, state in if state != .active {stopPrefetch()} else {recheckVisiblePage()}}
         .onChange(of:obscured){ _, hidden in if hidden {stopPrefetch()} else {recheckVisiblePage()}}
         .onChange(of:incognito){ visibleRead=nil;stopPrefetch()}
         .onReceive(NotificationCenter.default.publisher(for:.parkComicImageOptions)){_ in
             stopPrefetch()
             if !busy,!failed,(image != nil || vertical),let images {startPrefetch(images,after:current)}
         }
    }

    private func saveVisiblePage() async {
        guard let ticket=visibleRead, (usesStrip ? renderedPages.contains(current) : image != nil),
              !failed,!busy,!incognito,!obscured,phase == .active,
              Int64(current)==ticket.turn.pageIndex,ticket.turn.key==key else{return}
        do{
            if usesStrip { try await Task.sleep(nanoseconds: 160_000_000) }
            try Task.checkCancellation()
            guard visibleRead?.token == ticket.token, !usesStrip || renderedPages.contains(current) else { return }
            _ = try await session.turnReaderPage(ticket.turn)
            if visibleRead?.token==ticket.token {visibleRead=nil}
        }catch{if !Task.isCancelled && visibleRead?.token==ticket.token {requested=current;failed=true}}
    }
    private func recheckVisiblePage() {
        if let pending=visibleRead {visibleRead=VisibleRead(token:UUID(),turn:pending.turn)}
    }
    private func stopPrefetch(){prefetch?.cancel();prefetch=nil}
    private func startPrefetch(_ chapter:ChapterImages,after index:Int32) {
        stopPrefetch()
        guard !ErokoBudget.constrained, phase == .active,!obscured,!incognito,index+1<chapter.count() else{return}
        let crop=appearance?.crop == true
        prefetch = Task {
            if vertical { try? await Task.sleep(nanoseconds: 200_000_000) }
            guard !Task.isCancelled else { return }
            try? await session.prefetchComicPages(chapter, after: index, crop: crop)
        }
    }

    private var holdingDisplay: Bool { phase == .active && !obscured && appearance?.keepAwake == true }
    private func originalButton(_ index: Int32) -> some View {
        Button { originalSelection = OriginalSelection(id: index) } label: {
            Label(tr("第 {value0} 页").replacingOccurrences(of: "{value0}", with: String(index + 1)) + " · " + tr("导出"),
                  systemImage: "square.and.arrow.up")
        }
    }
    private var readerBackground: Color {
        switch appearance?.background { case "white": return .white; case "gray": return .gray; default: return .black }
    }

    private func adjacent(_ offset: Int) -> OfflineChapter? {
        guard changeChapter != nil, let index = work.chapters.firstIndex(where: { $0.id == key.chapterId }),
              work.chapters.indices.contains(index + offset) else { return nil }
        return work.chapters[index + offset]
    }

    private func openAdjacent(_ offset: Int) {
        guard !busy, let next = adjacent(offset) else { return }
        changeChapter?(ChapterKey(source: key.source, workId: key.workId, chapterId: next.id))
    }

    private func trackStrip(_ reading: ComicStripReading, following: Bool) {
        let end = reading.endPages
        if stripEnd != end { stripEnd = end }
        // A jump can reach the physical end before the requested row reaches
        // the top. Ignore stale geometry when jumping back out of that range.
        guard !busy, let page = reading.page, current != page,
              following || end?.contains(current) == true else { return }
        turn(page, scroll: false)
    }

    private func pageAfterStep(_ delta: Int32) -> Int32? {
        if usesStrip, let stripEnd, stripEnd.contains(current) {
            return delta < 0 && stripEnd.lowerBound > 0 ? stripEnd.lowerBound - 1 : nil
        }
        let next = current + delta
        return (0..<count).contains(next) ? next : nil
    }

    private func canAdvance(_ delta: Int32) -> Bool {
        if readingSettings?.effective != .vertical {
            let pages = spreads
            if let i = ordinal(in: pages) { return pages.indices.contains(i + Int(delta)) || adjacent(Int(delta)) != nil }
        }
        return pageAfterStep(delta) != nil || adjacent(Int(delta)) != nil
    }

    @ViewBuilder private var tabletopGestures: some View {
        if let lower = viewport.lowerPane, !failed {
            Color.clear.frame(height: lower.height).contentShape(Rectangle())
                .onTapGesture { controlsVisible.toggle() }
                .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
                    guard !zoomed, !busy else { return }
                    let delta = drag.translation
                    if abs(delta.width) > abs(delta.height) {
                        let rtl = layoutDirection == .rightToLeft
                        let edge = rtl ? lower.width - drag.startLocation.x : drag.startLocation.x
                        if edge < 24, rtl ? delta.width < 0 : delta.width > 0 { return }
                        advance((delta.width < 0) != (readingSettings?.effective == .rightToLeft) ? 1 : -1)
                    } else if vertical {
                        advance(delta.height < 0 ? 1 : -1)
                    }
                })
                .accessibilityHidden(true)
        }
    }

    private func isPageTap(_ point: UnitPoint) -> Bool {
        guard hasPageActions, let appearance else { return false }
        return appearance.tap(x: Double(point.x), y: Double(point.y),
                              mode: readingSettings?.effective ?? .leftToRight) != .controls
    }

    private func tapped(_ point: UnitPoint) {
        if zoomed {
            if (1.0/3...2.0/3).contains(point.x) { controlsVisible.toggle() }
            return
        }
        if !hasPageActions {
            controlsVisible.toggle()
            return
        }
        switch appearance?.tap(x: Double(point.x), y: Double(point.y), mode: readingSettings?.effective ?? .leftToRight) {
        case .next: if !busy { advance(1) }
        case .previous: if !busy { advance(-1) }
        default: controlsVisible.toggle()
        }
    }

    private func halfImage(_ image: CGImage, _ half: ComicSpread.Half?) -> CGImage {
        guard let half, image.width >= 2 else { return image }
        let mid = image.width / 2
        let x = half == .left ? 0 : mid
        return image.cropping(to: CGRect(x: x, y: 0, width: half == .left ? mid : image.width - mid, height: image.height)) ?? image
    }

    private func advance(_ delta: Int32) {
        if readingSettings?.effective != .vertical {
            let pages = spreads
            if let i = ordinal(in: pages) {
                let target = i + Int(delta)
                guard pages.indices.contains(target) else { openAdjacent(Int(delta)); return }
                let next = pages[target]
                let lastHalf = next.half != nil && target > 0 && pages[target - 1].first == next.first
                if next.first == current { zoomed = false; trailingHalf = lastHalf }
                else { turn(next.first, trailing: lastHalf) }
                return
            }
        }
        if let next = pageAfterStep(delta) { turn(next) }
        else { openAdjacent(Int(delta)) }
    }

    private func turn(_ index: Int32, scroll: Bool = true, trailing: Bool = false) {
        guard (0..<count).contains(index) else { return }
        // Scrubbing between rows already at the same stop should not call
        // scrollTo again (it can push the last row past the safe area).
        if scroll, usesStrip, let stripEnd, stripEnd.contains(current), stripEnd.contains(index) { return }
        stopPrefetch();visibleRead=nil
        trailingHalf = trailing
        if scroll || !usesStrip { zoomed = false }
        scrollTarget = scroll ? index : nil
        // The strip already owns its image. Scrolling must never start a second
        // full-resolution read or replace the entire strip on a single failed page.
        if usesStrip, let images {
            current = index
            requested = nil
            if !incognito { enqueueRead(index, total: count) }
            startPrefetch(images, after: index)
            return
        }
        busy = true
        requested = index
        retry += 1
    }

    private func enqueueRead(_ index: Int32, total: Int32) {
        let turn = PageTurn(key: key, historyChapterId: key.chapterId,
            chapterTitle: work.chapters.first(where: { $0.id == key.chapterId })?.title,
            pageIndex: Int64(index), pageCount: Int64(total), updatedMs: Int64(Date().timeIntervalSince1970 * 1000))
        visibleRead = VisibleRead(token: UUID(), turn: turn)
    }

    @MainActor private func load() async {
        stopPrefetch();visibleRead=nil
        busy = true
        failed = false
        defer { if !Task.isCancelled { busy = false } }
        do {
            let chapter: ChapterImages
            if let images { chapter = images }
            else if let library {
                chapter=try await session.comicPages(library,key:key)
                images=chapter
            }
            else {
                let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                chapter = try await session.chapterImages(key, cache: cache)
                images = chapter
            }
            let total = chapter.count()
            guard total > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let index: Int32
            if let requested { index = requested }
            else if let initialPage, count == 0 { index = Int32(clamping: min(max(initialPage, 0), Int(total - 1))) }
            else {
                let previous = try await session.read(key)
                let history = work.historyChapter == key.chapterId ? work.historyPage : 0
                index = Int32(max(0, min(Int64(total - 1), previous?.pageIndex ?? history)))
            }
            try Task.checkCancellation()
            let pixels: CGImage?
            if vertical && total > 1 { pixels = nil }
            else {
                failedIndex = index
                let size = pageSize
                pixels = try await pagedImages.page(index, in: chapter, session: session,
                                                    crop: appearance?.crop == true, size: size)
                decodedSize = size
            }
            try Task.checkCancellation()
            if (requested != nil || count == 0 && (initialPage != nil || work.historyChapter != key.chapterId)) && !incognito {
                enqueueRead(index, total: total)
            }
            zoomed = false
            if pageAspects.count != total { pageAspects = chapter.aspects() }
            if let pixels, pageAspects.indices.contains(Int(index)), pageAspects[Int(index)] == 0 {
                pageAspects[Int(index)] = Double(pixels.width) / Double(pixels.height)
            }
            withAnimation(!reduceMotion && appearance?.animated != false && requested != nil && readingSettings?.effective != .vertical ? .easeOut(duration: 0.18) : nil) {
                image = pixels
                current = index
            }
            count = total
            requested = nil
            startPrefetch(chapter,after:index)
        } catch { if !Task.isCancelled { failed = true } }
    }
}

private struct ComicStripLocation: PreferenceKey {
    struct Value: Equatable {
        var reading = ComicStripReading()
        var top: CGFloat?
    }
    static var defaultValue: Value { Value() }
    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.reading.merge(next.reading)
        value.top = next.top ?? value.top
    }
}

@MainActor private struct ComicPageStrip: View {
    @Bindable var zoom: StripZoom
    let session: ProgressSession
    let images: ChapterImages
    let appearance: ComicAppearance?
    let count: Int32
    let aspects: [Double]
    let initial: Int32
    let jump: Int32?
    let tr: (String) -> String
    let original: (Int32) -> Void
    let rendered: (Int32, Bool) -> Void
    let measured: (Int32, Double) -> Void
    let visible: (ComicStripReading, Bool) -> Void
    @State private var initialized = false
    @State private var aligningTo: Int32?
    @State private var openingAspect: Double?

    @State private var lastTop: CGFloat?
    /// Aspects of decoded pages, which differ from the source's sizes when white margins are cropped.
    @State private var loaded = [Int: Double]()
    @Namespace private var viewport
    @Environment(\.displayScale) private var displayScale
    private var gap: CGFloat { CGFloat(appearance?.gap ?? 0) }

    private var needsLegacyTracker: Bool {
        if #available(iOS 18, *) { return false }
        return true
    }

    private func knownAspect(_ index: Int) -> Double? {
        guard aspects.indices.contains(index), aspects[index].isFinite, aspects[index] > 0 else { return nil }
        return aspects[index]
    }

    // initial follows the current page. Keep the placeholder stable throughout a reading session.
    private var placeholderAspect: Double { openingAspect ?? knownAspect(Int(initial)) ?? 0.72 }

    private func pageHeight(_ n: Int, width: CGFloat) -> CGFloat {
        let aspect = CGFloat(loaded[n] ?? knownAspect(n) ?? placeholderAspect)
        return max(1, width / max(0.001, aspect))
    }

    @State private var column = ComicColumn()

    private func layout(width: CGFloat) -> ComicColumn {
        column.prepare(count: Int(count), width: width, gap: gap, fallback: placeholderAspect) {
            pageHeight($0, width: width)
        }
        return column
    }

    private func align(_ page: Int32, positions: ComicColumn?, height: CGFloat, using reader: ScrollViewProxy) {
        zoom.followingScroll = false
        if let positions {
            let offset = positions.scrollOffset(of: page, viewport: height)
            aligningTo = abs((lastTop ?? 0) + offset) <= 2 ? nil : page
        }
        reader.scrollTo(Int(page), anchor: .top)
    }

    private func stripPage(_ n: Int, size: CGSize, positions: ComicColumn?) -> some View {
        let width = max(0, size.width)
        let index = Int32(n)
        // Quantize the decode width to avoid reloading on every resize step.
        let fitWidth = width > 0 ? Int((width * displayScale / 256).rounded(.up)) * 256 : nil
        return ComicStripImage(session: session, chapter: images, index: index, tr: tr, appearance: appearance,
                               measured: { aspect in
                                   if loaded[n] != aspect {
                                       positions?.update(page: n, aspect: aspect)
                                       loaded[n] = aspect
                                   }
                                   measured(index, aspect)
                               },
                               onReady: { rendered(index, $0) }, fitWidth: fitWidth)
            .frame(width: width, height: pageHeight(n, width: width))
            .background {
                GeometryReader { row in
                    let reading = ComicStripReading(index: index, count: count, frame: row.frame(in: .named(viewport)),
                                                    viewport: size.height, gap: gap)
                    Color.clear.preference(key: ComicStripLocation.self, value: .init(reading: reading))
                }
            }
            .accessibilityIdentifier("reader-page-" + String(n + 1))
            .contentShape(Rectangle()).parkContextMenu {
                Button { original(index) } label: {
                    Label(tr("第 {value0} 页").replacingOccurrences(of: "{value0}", with: String(n + 1)) + " · " + tr("导出"),
                          systemImage: "square.and.arrow.up")
                }
            }
    }

    var body: some View {
        GeometryReader { area in
            let positions = needsLegacyTracker ? layout(width: area.size.width) : nil
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: gap) {
                        ForEach(0..<Int(count), id: \.self) { n in
                            stripPage(n, size: area.size, positions: positions)
                        }
                    }
                    .background {
                        if needsLegacyTracker {
                            GeometryReader { content in
                                Color.clear.preference(key: ComicStripLocation.self,
                                    value: .init(top: content.frame(in: .named(viewport)).minY))
                            }
                        }
                    }
                }
                .coordinateSpace(name: viewport)
                .scrollPosition($zoom.position)
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top
                } action: { _, y in zoom.offset = y }
                .accessibilityIdentifier("reader-scroll-viewport")
                .onAppear {
                    if openingAspect == nil { openingAspect = placeholderAspect }
                    initialized = true
                    align(initial, positions: positions, height: area.size.height, using: reader)
                }
                .onChange(of: jump) { _, value in
                    if let value {
                        align(value, positions: positions, height: area.size.height, using: reader)
                    }
                }
                // A height-only change includes pinch zoom. Keep the native
                // scroll offset rather than snapping to the row's beginning.
                .onChange(of: area.size.width) {
                    align(aligningTo ?? jump ?? initial, positions: positions, height: area.size.height, using: reader)
                }
                .onChange(of: gap) {
                    align(aligningTo ?? jump ?? initial, positions: positions, height: area.size.height, using: reader)
                }
                .onChange(of: aspects) {
                    if let aligningTo { align(aligningTo, positions: positions, height: area.size.height, using: reader) }
                }
                .onChange(of: loaded) {
                    if let aligningTo { align(aligningTo, positions: positions, height: area.size.height, using: reader) }
                }
                .modifier(ComicScrollProgress(positions: positions, height: area.size.height,
                                              target: initial, reader: reader,
                                              initialized: initialized, aligningTo: $aligningTo,
                                              lastTop: $lastTop, followingScroll: $zoom.followingScroll, visible: visible))
            }
        }
    }
}

@MainActor private struct ComicScrollProgress: ViewModifier {
    let positions: ComicColumn?
    let height: CGFloat
    let target: Int32
    let reader: ScrollViewProxy
    let initialized: Bool
    @Binding var aligningTo: Int32?
    @Binding var lastTop: CGFloat?
    @Binding var followingScroll: Bool
    let visible: (ComicStripReading, Bool) -> Void
    @State private var observed: ComicStripReading?
    @State private var correction: Int32?

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content
                .onPreferenceChange(ComicStripLocation.self) { location in
                    observed = location.reading
                    // Decoding replaces placeholder heights. If that displaces
                    // a restored page, re-anchor once per loss of alignment.
                    correction = !followingScroll && !location.reading.isAligned(to: target) ? target : nil
                    if initialized { visible(location.reading, followingScroll) }
                }
                .task(id: correction) {
                    guard let correction, initialized, !followingScroll, target == correction,
                          !Task.isCancelled else { return }
                    reader.scrollTo(Int(correction), anchor: .top)
                }
                .onScrollPhaseChange { _, phase in
                    // Keep following final layout corrections after deceleration.
                    // A button, scrub or restore owns the page until the next gesture.
                    guard initialized, !followingScroll, phase == .interacting || phase == .decelerating else { return }
                    followingScroll = true
                    correction = nil
                    if let observed { visible(observed, true) }
                }
        } else { measured(content) }
    }

    private func measured(_ content: Content) -> some View {
        content.task(id: aligningTo) {
            // Lazy stacks can settle outside the tolerance. Resume tracking on the next scroll.
            guard let target = aligningTo else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled && aligningTo == target { aligningTo = nil }
        }.onPreferenceChange(ComicStripLocation.self) { location in
            lastTop = location.top
            guard initialized, let top = location.top, let positions else { return }
            if let target = aligningTo {
                if location.reading.endPages?.contains(target) == true ||
                    positions.visiblePage(top: top, viewport: height, waitingFor: target) != nil { aligningTo = nil }
                visible(location.reading, false)
            } else {
                visible(location.reading, true)
            }
        }
    }
}

@MainActor private struct ComicStripImage: View {
    let session: ProgressSession
    let chapter: ChapterImages
    let index: Int32
    let tr: (String) -> String
    let appearance: ComicAppearance?
    var pagedImages: PagedImages? = nil
    var pageSize = 2560
    var measured: ((Double) -> Void)? = nil
    var onReady: ((Bool) -> Void)? = nil
    /// Target width in pixels for the vertical strip; nil keeps the long-edge bound used by paged layouts.
    var fitWidth: Int? = nil
    @State private var pixels: CGImage?
    @State private var failed = false
    @State private var attempt = 0
    var body: some View {
        Group {
            if let pixels { ReaderArtwork(image: pixels, appearance: appearance) }
            else if failed { ComicImageRetry(session: session, index: index, tr: tr) { attempt += 1 } }
            else { ProgressView() }
        }.task(id: "\(index)-\(attempt)-\(appearance?.crop == true)-\(fitWidth ?? pageSize)") {
            failed = false
            onReady?(false)
            do {
                let image: CGImage
                if let pagedImages {
                    image = try await pagedImages.page(index, in: chapter, session: session,
                                                       crop: appearance?.crop == true, size: pageSize)
                } else {
                    let asset = try await session.pageImage(chapter, index: index, crop: appearance?.crop == true)
                    image = try await decodedPage(asset, fitWidth: fitWidth ?? pageSize)
                }
                try Task.checkCancellation()
                measured?(Double(image.width) / Double(image.height))
                pixels = image
                onReady?(true)
            } catch { if !Task.isCancelled { pixels = nil; failed = true } }
        }.onDisappear { pixels = nil; onReady?(false) }
    }
}

func decodedPage(_ asset:PageImage,maxSize:Int) async throws -> CGImage {
    try await readPage(asset) { _ in maxSize }
}

func decodedPage(_ asset: PageImage, fitWidth width: Int) async throws -> CGImage {
    try await readPage(asset) { stripPixelSize(at: $0, width: width) }
}

private func stripPixelSize(at url: URL, width: Int) -> Int {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          var w = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          var h = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
          w > 0, h > 0 else { return 4096 }
    if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(orientation) {
        swap(&w, &h)
    }
    let scale = min(1, Double(max(width, 1)) / w, (4096.0 * 4096 / (w * h)).squareRoot())
    return max(1, Int(max(w, h) * scale))
}

func thumbnail(at url: URL, maxSize: Int) throws -> CGImage {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxSize
    ]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw CocoaError(.fileReadCorruptFile) }
    return image
}
