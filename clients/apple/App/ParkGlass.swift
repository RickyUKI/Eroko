import SwiftUI

// Native menu symbols inherit the control tint, independently of the trigger's
// foreground style. Limit the override to menus, never the surrounding screen.
struct ParkMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View {
        Menu(configuration).tint(nil)
    }
}

/// Let the system put the checkmark in its own column, keeping every title aligned.
/// Some remote lists arrive before a selection, or no longer include its ID.
struct ParkMenuChoices<Item, ID: Hashable, Row: View>: View {
    let items: [Item]
    let id: KeyPath<Item, ID>
    let selected: ID?
    let choose: (Item) -> Void
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        if let selected, items.contains(where: { $0[keyPath: id] == selected }) {
            Picker(selection: Binding(get: { selected }, set: { key in
                if let item = items.first(where: { $0[keyPath: id] == key }) { choose(item) }
            })) {
                ForEach(items, id: id) { item in row(item).tag(item[keyPath: id]) }
            } label: { EmptyView() }
        } else {
            ForEach(items, id: id) { item in
                Button { choose(item) } label: { row(item) }
            }
        }
    }
}

extension View {
    func parkContextMenu<Items: View>(@ViewBuilder items: () -> Items) -> some View {
        contextMenu { items().tint(nil) }
    }
}

// A custom accent must remain distinct from the white thumb.
struct ParkSwitchStyle: ToggleStyle {
    @Environment(\.parkSwitchTint) private var switchTint

    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(switchTint)
    }
}

// Only navigation and floating controls use glass. Content keeps an opaque reading surface.
private struct ParkGlass<S: Shape>: ViewModifier {
    let shape: S
    var interactive = false
    var tint: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            // The system also adapts its glass to Reduce Transparency and Increase Contrast.
            content.glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder private func fallback(_ content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(tint ?? .clear, in: shape)
                .background(ParkPalette.card(scheme), in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.32), lineWidth: 1).allowsHitTesting(false))
        } else {
            content.background(tint ?? .clear, in: shape)
                .background(.regularMaterial, in: shape)
        }
    }
}

#if compiler(>=6.2)
/// Keep the symbol's natural bounding box from changing the height of a peer
/// action. The slot follows Dynamic Type and the title can still wrap.
private struct ParkActionLabelStyle: LabelStyle {
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 21

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.frame(width: side, height: side)
            configuration.title.multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ParkPrimaryButton: ViewModifier {
    @Environment(\.parkActionFill) private var actionFill
    let tint: Color?

    func body(content: Content) -> some View {
        let button = content.font(.body.weight(.semibold)).labelStyle(ParkActionLabelStyle())
        if #available(iOS 26, *) {
            button.buttonStyle(.glassProminent).controlSize(.large).tint(tint ?? actionFill)
        } else {
            button.buttonStyle(.borderedProminent).controlSize(.large).tint(tint ?? actionFill)
        }
    }
}

private struct ParkSecondaryButton: ViewModifier {
    @Environment(\.controlSize) private var size

    func body(content: Content) -> some View {
        let large = size == .large || size == .extraLarge
        let button = Group {
            if large { content.font(.body.weight(.semibold)).labelStyle(ParkActionLabelStyle()) }
            else { content.font(.subheadline.weight(.medium)) }
        }
        if #available(iOS 26, *) {
            button.buttonStyle(.glass)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}
#endif

extension View {
    func parkGlass<S: Shape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(ParkGlass(shape: shape, interactive: interactive, tint: tint))
    }

    func parkFilterPill(active: Bool) -> some View {
        self.frame(minHeight: 44)
            .contentShape(Capsule())
            .parkGlass(in: Capsule(), interactive: true, tint: active ? Color.accentColor.opacity(0.18) : nil)
    }

    func parkGlass(radius: CGFloat = 26, interactive: Bool = false) -> some View {
        parkGlass(in: RoundedRectangle(cornerRadius: radius, style: .continuous), interactive: interactive)
    }

    func parkBar() -> some View {
        self.font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).frame(minHeight: 48)
            .parkGlass().padding(.horizontal, 12).padding(.vertical, 5)
    }

    @ViewBuilder func parkPrimary(tint: Color? = nil) -> some View {
        #if compiler(>=6.2)
        modifier(ParkPrimaryButton(tint: tint))
        #else
        self.buttonStyle(.borderedProminent).tint(tint ?? NextTheme.accent)
        #endif
    }

    @ViewBuilder func parkSecondary(tint: Color = Color(uiColor: .label)) -> some View {
        #if compiler(>=6.2)
        modifier(ParkSecondaryButton()).tint(tint)
        #else
        self.buttonStyle(.bordered).tint(tint)
        #endif
    }

    @ViewBuilder func parkRoundButton() -> some View {
        self.buttonStyle(.plain).frame(width: 44, height: 44)
            .contentShape(Circle()).parkGlass(in: Circle(), interactive: true)
    }

    @ViewBuilder func parkScroll() -> some View {
        self.scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder func parkTabs(prefersSidebar: Bool) -> some View {
        // Keep the TabView and its stacks alive when a split window changes width.
        let placement: AdaptableTabBarPlacement = prefersSidebar ? .sidebar : .automatic
        let tabs = self.tabViewStyle(.sidebarAdaptable)
        #if canImport(SwiftUI, _version: 8.1)
        if #available(iOS 27.1, *) {
            tabs.defaultTabBarPlacement(placement).tabBarMinimizeBehavior(.never)
        } else if #available(iOS 26, *) {
            tabs.defaultAdaptableTabBarPlacement(placement).tabBarMinimizeBehavior(.never)
        } else {
            tabs.defaultAdaptableTabBarPlacement(placement)
        }
        #elseif compiler(>=6.2)
        if #available(iOS 26, *) {
            tabs.defaultAdaptableTabBarPlacement(placement).tabBarMinimizeBehavior(.never)
        } else {
            tabs.defaultAdaptableTabBarPlacement(placement)
        }
        #else
        tabs.defaultAdaptableTabBarPlacement(placement)
        #endif
    }
}

struct ParkGlassGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 8) { content() }
        } else { content() }
        #else
        content()
        #endif
    }
}

import UIKit

private struct ParkStackKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var parkStack: Bool {
        get { self[ParkStackKey.self] }
        set { self[ParkStackKey.self] = newValue }
    }
}

extension View {
    @ViewBuilder func parkStackPage(navigationBar: Visibility = .hidden) -> some View {
        // Each nested destination supplies its own bar visibility to SwiftUI.
        self.toolbar(navigationBar, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .environment(\.parkStack, true)
    }

    func parkModalRoot() -> some View { environment(\.parkStack, false) }
}

struct ParkPush<Root: View, Destination: View>: View {
    let isPresented: Bool
    let back: () -> Void
    @ViewBuilder let root: () -> Root
    @ViewBuilder let destination: () -> Destination

    @Environment(\.parkStack) private var inStack

    private var pages: some View {
        root().parkStackPage().navigationDestination(isPresented: Binding(
            get: { isPresented }, set: { if !$0 && isPresented { back() } }
        )) { destination().parkStackPage() }
    }

    var body: some View {
        if inStack { pages }
        else { NavigationStack { pages } }
    }
}

/// SwiftUI disables the native edge recognizer with a hidden navigation bar.
/// Keep UIKit's original recognizer and transition driver. This controller
/// only decides whether the visible page currently allows a pop.
private struct ParkBackAnchor: UIViewControllerRepresentable {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.privacyObscured) private var obscured
    @Environment(\.layoutDirection) private var direction
    let action: () -> Void

    func makeUIViewController(context: Context) -> Anchor { Anchor() }

    func updateUIViewController(_ controller: Anchor, context: Context) {
        controller.action = action
        controller.available = enabled && !obscured
        let edge: UIRectEdge = direction == .rightToLeft ? .right : .left
        if controller.pan.edges != edge { controller.pan.edges = edge }
    }

    static func dismantleUIViewController(_ controller: Anchor, coordinator: ()) { controller.detach() }

    final class Anchor: UIViewController, UIGestureRecognizerDelegate {
        var action: (() -> Void)?
        var available = true
        private weak var native: UIGestureRecognizer?
        private weak var original: UIGestureRecognizerDelegate?
        private var wasEnabled = false
        private var sign: CGFloat { pan.edges == .right ? -1 : 1 }
        lazy var pan: UIScreenEdgePanGestureRecognizer = {
            let gesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handle))
            gesture.maximumNumberOfTouches = 1
            gesture.delegate = self
            return gesture
        }()

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let owner = parent else { return }
            if let nav = navigationController, nav.viewControllers.count > 1 {
                guard let pop = nav.interactivePopGestureRecognizer,
                      let top = nav.topViewController, view.isDescendant(of: top.view),
                      nav.isNavigationBarHidden, pop.delegate !== self else { return }
                native = pop
                original = pop.delegate
                wasEnabled = pop.isEnabled
                pop.delegate = self
                pop.isEnabled = true
            } else {
                // Modal roots do not have a previous page in their own stack.
                owner.view.addGestureRecognizer(pan)
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            detach()
        }

        func detach() {
            pan.view?.removeGestureRecognizer(pan)
            if let native, native.delegate === self {
                native.delegate = original
                if native.state == .possible { native.isEnabled = wasEnabled }
            }
            native = nil
            original = nil
        }

        private var visible: Bool {
            guard available, let window = viewIfLoaded?.window,
                  window.windowScene?.activationState == .foregroundActive,
                  parent?.presentedViewController == nil, transitionCoordinator == nil else { return false }
            if let nav = navigationController, let top = nav.topViewController {
                guard nav.presentedViewController == nil, nav.transitionCoordinator == nil,
                      view.isDescendant(of: top.view) else { return false }
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var target = touch.view
            while let view = target {
                if let media = view as? AttachmentZoomView, media.magnified || media.isZooming { return false }
                target = view.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard visible else { return false }
            if gestureRecognizer === native { return (navigationController?.viewControllers.count ?? 0) > 1 }
            let v = pan.velocity(in: pan.view)
            return v.x * sign > abs(v.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let host = gestureRecognizer.view, let target = other.view, target.isDescendant(of: host),
                  !(other is UIScreenEdgePanGestureRecognizer), !(other is UIPinchGestureRecognizer) else { return false }
            return true
        }

        @objc private func handle() {
            guard pan.state == .ended, visible, let host = pan.view else { return }
            let delta = pan.translation(in: host)
            let distance = delta.x * sign
            let speed = pan.velocity(in: host).x * sign
            if speed > -250, distance > abs(delta.y),
               distance >= host.bounds.width * 0.35 || (distance >= 36 && speed > 650) { action?() }
        }
    }
}

extension View {
    @ViewBuilder func parkEdgeBack(enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        background { if enabled { ParkBackAnchor(action: action) } }
    }
}

struct ParkBack: View {
    let title: String
    var symbol = "chevron.backward"
    let allowsSwipe: Bool
    let action: () -> Void

    init(_ title: String, symbol: String = "chevron.backward", allowsSwipe: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.allowsSwipe = allowsSwipe
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44, alignment: .center).contentShape(Circle())
        }
        .parkRoundButton().frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(Text(title)).accessibilityAction(.escape, action)
        .parkEdgeBack(enabled: allowsSwipe, action)
    }
}

struct ParkSearchSubmit: View {
    @Environment(\.parkActionFill) private var actionFill
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ParkControlIcon(symbol: "arrow.forward").foregroundStyle(.white)
        }.buttonStyle(.plain).contentShape(Circle())
            .parkGlass(in: Circle(), interactive: true, tint: actionFill)
            .accessibilityLabel(Text(title))
    }
}

struct ParkSearchField: View {
    let title: String
    @Binding var text: String
    let clearTitle: String
    var embedded = false
    let submit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium)).frame(width: 22, height: 24)
                .foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(title, text: $text).textFieldStyle(.plain).submitLabel(.search).onSubmit(submit)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(Text(clearTitle))
            }
        }
        .font(.body).padding(.leading, 14).padding(.trailing, 8)
        .frame(minHeight: 44)
        .modifier(SearchSurface(embedded: embedded))
    }

    private struct SearchSurface: ViewModifier {
        let embedded: Bool
        func body(content: Content) -> some View {
            if embedded { content.background(.background, in: Capsule()) }
            else { content.parkGlass(in: Capsule()) }
        }
    }
}

extension View {
    func parkTargets() -> some View {
        scrollTargetLayout()
    }

    func parkPosition(_ id: Binding<String?>) -> some View {
        scrollPosition(id: id, anchor: .top)
    }

    func parkFullScreen<Screen: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Screen) -> some View {
        fullScreenCover(isPresented: isPresented, content: content)
    }
}

// A single icon box keeps SF Symbols with different aspect ratios optically aligned.
struct ParkGlyph: View {
    let name: String
    let tint: Color
    var size: CGFloat = 34
    var body: some View {
        Image(systemName: name)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size, alignment: .center)
            .background(tint, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

enum ParkTone {
    // Symbols on a surface need different contrast from solid tiles with white glyphs.
    enum Symbol {
        private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
            let day = UIColor(Color(parkRGB: light))
            let night = UIColor(Color(parkRGB: dark))
            return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? night : day })
        }
        // Standalone symbols keep their hue across appearances. Small text and
        // menus on translucent material use the higher-contrast control tint.
        static let accent = Color(uiColor: .systemBlue)
        static let ocean = accent
        static let tangerine = pair(0xE66404, 0xFF9F0A)
        static let iris = Color(uiColor: .systemIndigo)
        static let mint = pair(0x008678, 0x30D69B)
        static let rose = Color(uiColor: .systemPink)
        static let slate = Color(uiColor: .systemGray)
    }

    static let ocean = Color(uiColor: .systemBlue)
    static let tangerine = Color(uiColor: .systemOrange)
    static let iris = Color(uiColor: .systemIndigo)
    static let mint = Color(uiColor: .systemTeal)
    static let rose = Color(uiColor: .systemPink)
    static let slate = Color(uiColor: .systemGray)
}

extension View {
    /// Native rows keep their own content padding. Custom controls already include
    /// their touch target, so give them one inset and let multiline text grow.
    @ViewBuilder func parkListRow(_ size: ParkListRowSize = .compact) -> some View {
        let row = padding(.vertical, ParkGap.xs).frame(minHeight: size.rawValue)
        if #available(iOS 26, *) {
            row.listRowInsets(.vertical, 0)
        } else {
            row.listRowInsets(EdgeInsets(top: 0, leading: ParkGap.page, bottom: 0, trailing: ParkGap.page))
        }
    }

    @ViewBuilder func parkListSpacing() -> some View {
        environment(\.defaultMinListRowHeight, ParkListRowSize.compact.rawValue)
            .toggleStyle(ParkSwitchStyle())
            .listSectionSpacing(ParkGap.l)
            .contentMargins(.horizontal, ParkGap.page, for: .scrollContent)
            .contentMargins(.top, ParkGap.s, for: .scrollContent)
    }

    @ViewBuilder func parkInsetList() -> some View {
        listStyle(.insetGrouped).scrollContentBackground(.hidden).parkListSpacing()
    }

    func parkHeader() -> some View {
        self.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, ParkGap.page).padding(.vertical, 8)
    }
}

struct ParkControlIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
            .frame(width: 44, height: 44, alignment: .center).contentShape(Rectangle())
    }
}

struct ParkTitleBar: View {
    let backTitle: String
    let title: String
    let back: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            ParkBack(backTitle, action: back)
            Text(title).font(.headline).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
            Color.clear.frame(width: 44, height: 1).accessibilityHidden(true)
        }.parkHeader()
    }
}

extension View {
    // Form gives both Button and Label a tint. Keep the native hit target,
    // disabled state and role, and scope both colours to this row only.
    func parkNeutralRow() -> some View {
        tint(Color(uiColor: .label)).foregroundStyle(.primary)
    }

    func parkDestructiveRow() -> some View {
        tint(Color.red).foregroundStyle(.red)
    }

    func parkSettingsList() -> some View {
        listStyle(.insetGrouped)
            .environment(\.defaultMinListRowHeight, ParkListRowSize.compact.rawValue)
            .toggleStyle(ParkSwitchStyle())
            .frame(maxWidth: 760).frame(maxWidth: .infinity)
            .nextCanvas()
    }
}

extension Picker {
    // Only the current value and menu indicator take the secondary tint.
    func parkSettingPicker() -> some View {
        pickerStyle(.menu).tint(Color(uiColor: .secondaryLabel))
    }
}

/// Use inside Form or List so the setting name stays visible beside the current value.
struct ParkCountPicker: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    let change: (Int) -> Void

    var body: some View {
        Picker(selection: Binding(get: { value }, set: { if $0 != value { change($0) } })) {
            ForEach(range, id: \.self) { Text(String($0)).tag($0) }
        } label: {
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
        .parkSettingPicker()
    }
}

/// The symbol carries the colour in dark mode, the tile in light mode.
struct ParkSettingsGlyph: View {
    let symbol: String
    let tint: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let tile = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Image(systemName: symbol)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(dark ? tint : .white)
            .frame(width: 28, height: 28)
            .background {
                if dark {
                    tile.fill(LinearGradient(colors: [Color(white: 0.10), Color(white: 0.045)],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay(tile.strokeBorder(.white.opacity(0.09), lineWidth: 0.5))
                } else {
                    tile.fill(tint)
                }
            }
            .accessibilityHidden(true)
    }
}

struct ParkSettingsLabel: View {
    let name: String
    let symbol: String
    let tint: Color
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 14) {
            ParkSettingsGlyph(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.body).foregroundStyle(.primary)
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Rows that open another settings screen share the same disclosure affordance.
private struct SettingsDisclosureStyle: ButtonStyle {
    var indicator = "chevron.forward"

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Image(systemName: indicator).font(.footnote.bold())
                .foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

extension Link {
    @MainActor func parkSettingsLink() -> some View {
        buttonStyle(SettingsDisclosureStyle(indicator: "arrow.up.forward")).parkListRow()
    }
}

extension Button {
    @MainActor func parkSettingsDisclosure() -> some View {
        buttonStyle(SettingsDisclosureStyle()).parkListRow()
    }
}

struct ParkActionRow: View {
    let name: String
    let symbol: String
    let tint: Color
    var detail: String? = nil
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            ParkSettingsLabel(name: name, symbol: symbol, tint: tint, detail: detail)
        }.parkSettingsDisclosure().accessibilityLabel(Text(name)).accessibilityValue(Text(detail ?? ""))
    }
}

struct ReaderStep: View {
    let title: String
    let next: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            if !next { Image(systemName: "chevron.backward") }
            Text(title).lineLimit(1).minimumScaleFactor(0.75)
            if next { Image(systemName: "chevron.forward") }
        }.font(.subheadline.weight(.semibold)).foregroundStyle(enabled ? NextTheme.tint(scheme) : Color.secondary)
            .padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(title))
    }
}


/// The displayed value follows the finger. Only committed changes should navigate or seek.
@MainActor struct ParkScrubber: View {
    let value: Double
    let limit: Double
    @Binding var preview: Double?
    let title: String
    let describe: (Double) -> String
    let commit: (Double) -> Void

    var body: some View {
        NativeScrubber(model: self).frame(height: 44)
    }
}

/// UIKit sends one valueChanged on release with isContinuous off, including when
/// the surrounding SwiftUI timeline updates many times during a single drag.
@MainActor private struct NativeScrubber: UIViewRepresentable {
    let model: ParkScrubber
    @Environment(\.isEnabled) private var enabled

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider()
        slider.isContinuous = false
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.drag(_:)), for: [.touchDragInside, .touchDragOutside])
        slider.addTarget(context.coordinator, action: #selector(Coordinator.finish(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.clear), for: [.touchCancel, .touchUpInside, .touchUpOutside])
        return slider
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.model = model
        slider.isEnabled = enabled
        slider.accessibilityLabel = model.title
        guard !slider.isTracking else { return }
        slider.maximumValue = Float(model.limit)
        slider.value = Float(min(model.limit, max(0, model.value)))
        slider.accessibilityValue = model.describe(model.value)
    }

    @MainActor final class Coordinator: NSObject {
        var model: ParkScrubber
        init(_ model: ParkScrubber) { self.model = model }

        @objc func drag(_ slider: UISlider) {
            model.preview = Double(slider.value)
        }
        @objc func clear() { model.preview = nil }
        @objc func finish(_ slider: UISlider) {
            let value = min(model.limit, max(0, Double(slider.value)))
            model.preview = nil
            model.commit(value)
        }
    }
}
