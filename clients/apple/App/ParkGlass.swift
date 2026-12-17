import SwiftUI

// Only navigation and floating controls use glass. Content keeps an opaque reading surface.
private struct ParkGlass<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(ParkPalette.card(scheme), in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.32), lineWidth: 1).allowsHitTesting(false))
        } else {
            #if os(iOS) && compiler(>=6.2)
            if #available(iOS 26, *) {
                content.glassEffect(.regular, in: shape)
            } else {
                content.background(.regularMaterial, in: shape)
            }
            #else
            content.background(.regularMaterial, in: shape)
            #endif
        }
    }
}

extension View {
    func parkGlass(radius: CGFloat = 26) -> some View {
        modifier(ParkGlass(shape: RoundedRectangle(cornerRadius: radius, style: .continuous)))
    }

    func parkBar() -> some View {
        self.font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).frame(minHeight: 48)
            .parkGlass().padding(.horizontal, 12).padding(.vertical, 5)
    }

    @ViewBuilder func parkPrimary() -> some View {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26, *) {
            self.font(.body.weight(.semibold)).buttonStyle(.glassProminent).controlSize(.large)
        } else {
            self.buttonStyle(.borderedProminent).controlSize(.large)
        }
        #else
        self.buttonStyle(.borderedProminent)
        #endif
    }

    @ViewBuilder func parkSecondary() -> some View {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26, *) {
            self.font(.subheadline.weight(.medium)).buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
        #else
        self.buttonStyle(.bordered)
        #endif
    }

    @ViewBuilder func parkRoundButton() -> some View {
        #if os(iOS)
        self.buttonStyle(.plain).frame(width: 44, height: 44)
            .contentShape(Circle()).modifier(ParkGlass(shape: Circle()))
        #else
        self
        #endif
    }

    @ViewBuilder func parkScroll() -> some View {
        #if os(iOS)
        self.scrollDismissesKeyboard(.interactively)
        #else
        self
        #endif
    }

    @ViewBuilder func parkTabs() -> some View {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26, *) {
            self.tabBarMinimizeBehavior(.never)
        } else { self }
        #else
        self
        #endif
    }
}

struct ParkGlassGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 8) { content() }
        } else { content() }
        #else
        content()
        #endif
    }
}

struct ParkBack: View {
    let title: String
    var symbol = "chevron.backward"
    let action: () -> Void

    init(_ title: String, symbol: String = "chevron.backward", action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.action = action
    }

    var body: some View {
        #if os(iOS)
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44, alignment: .center).contentShape(Circle())
        }
        .parkRoundButton().frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(Text(title)).accessibilityAction(.escape, action)
        #else
        Button(title, action: action)
        #endif
    }
}

struct ParkSearchSubmit: View {
    let title: String
    let action: () -> Void

    var body: some View {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26, *) {
            Button(action: action) {
                Image(systemName: "arrow.forward").font(.system(size: 18, weight: .semibold))
            }.buttonStyle(.glassProminent).buttonBorderShape(.circle).controlSize(.large)
                .accessibilityLabel(Text(title))
        } else {
            Button(title, action: action).parkPrimary()
        }
        #else
        Button(title, action: action).parkPrimary()
        #endif
    }
}

struct ParkSearchField: View {
    let title: String
    @Binding var text: String
    let clearTitle: String
    let submit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium)).frame(width: 22, height: 24).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            TextField(title, text: $text).textFieldStyle(.plain).submitLabel(.search).onSubmit(submit)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(.secondary)
                        .frame(minWidth: 40, minHeight: 44)
                }.buttonStyle(.plain).accessibilityLabel(Text(clearTitle))
            }
        }
        .font(.body).padding(.leading, 14).padding(.trailing, 8).frame(minHeight: 48).parkGlass()
    }
}

extension View {
    @ViewBuilder func parkTargets() -> some View {
        if #available(iOS 17, macOS 14, *) { scrollTargetLayout() }
        else { self }
    }

    @ViewBuilder func parkPosition(_ id: Binding<String?>) -> some View {
        if #available(iOS 17, macOS 14, *) { scrollPosition(id: id, anchor: .top) }
        else { self }
    }

    @ViewBuilder func parkFullScreen<Screen: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Screen) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented, content: content)
        #else
        sheet(isPresented: isPresented, content: content)
        #endif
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
            .background(LinearGradient(colors: [tint, tint.opacity(0.85)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            .accessibilityHidden(true)
    }
}

enum ParkTone {
    static let ocean = Color(parkRGB: 0x4F59CD)
    static let tangerine = Color(parkRGB: 0xEF731E)
    static let iris = Color(parkRGB: 0x7651DE)
    static let mint = Color(parkRGB: 0x079B89)
    static let rose = Color(parkRGB: 0xDB416F)
    static let slate = Color(parkRGB: 0x566486)
}

private struct ParkCanvas: View {
    let tint: Color
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack(alignment: .top) {
            ParkPalette.surface(scheme)
            if contrast != .increased {
                LinearGradient(colors: [tint.opacity(scheme == .dark ? 0.12 : 0.07), .clear],
                               startPoint: .topLeading, endPoint: .bottomLeading)
                    .frame(height: 420)
                RadialGradient(colors: [NextTheme.accent.opacity(scheme == .dark ? 0.12 : 0.07), .clear],
                               center: .topTrailing, startRadius: 0, endRadius: 310)
            }
        }.ignoresSafeArea().allowsHitTesting(false)
    }
}

extension View {
    func parkCanvas(_ tint: Color = ParkTone.ocean) -> some View {
        background(ParkCanvas(tint: tint))
    }

    func parkGrouped(_ tint: Color = ParkTone.ocean) -> some View {
        parkInsetList().parkCanvas(tint)
    }

    @ViewBuilder func parkInsetList() -> some View {
        #if os(iOS)
        listStyle(.insetGrouped).scrollContentBackground(.hidden)
            .contentMargins(.horizontal, ParkGap.page, for: .scrollContent)
        #else
        self
        #endif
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

struct ParkActionRow: View {
    let name: String
    let symbol: String
    let tint: Color
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                ParkGlyph(name: symbol, tint: tint)
                Text(name).font(.body.weight(.medium)).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward").font(.footnote.bold())
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(Text(name))
    }
}


struct ReaderStep: View {
    let title: String
    let next: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 6) {
            if !next { Image(systemName: "chevron.backward") }
            Text(title).lineLimit(1).minimumScaleFactor(0.75)
            if next { Image(systemName: "chevron.forward") }
        }.font(.subheadline.weight(.semibold)).foregroundStyle(enabled ? Color.accentColor : Color.secondary)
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
        #if os(iOS)
        NativeScrubber(model: self).frame(height: 36)
        #else
        Slider(value: Binding(get: { preview ?? value }, set: { preview = $0 }),
               in: 0...limit, onEditingChanged: { editing in
            if !editing, let preview {
                self.preview = nil
                commit(preview)
            }
        }).accessibilityLabel(Text(title)).accessibilityValue(Text(describe(preview ?? value)))
        #endif
    }
}

#if os(iOS)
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
#endif
