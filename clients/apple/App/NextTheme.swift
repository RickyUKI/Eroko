import SwiftUI
import ParkCore

extension EnvironmentValues {
    @Entry var parkActionFill: Color = NextTheme.accent
    @Entry var parkSwitchTint: Color = .green
}

/// Solid surfaces under content, glass only under controls that float above it.
enum NextTheme {
    // Use a deeper blue for white-on-blue buttons and small labels on light surfaces.
    static let accent = Color(parkRGB: 0x0064D6)
    static let ink = Color(parkRGB: 0x192330)
    static func controlTint(_ scheme: ColorScheme, seed: UInt32?) -> Color {
        guard let seed else { return tint(scheme) }
        return Color(parkRGB: ParkContrast.readableAccent(seed, dark: scheme == .dark))
    }
    static func surface(_ scheme: ColorScheme) -> Color {
        Color(uiColor: .systemGroupedBackground)
    }
    static func paper(_ scheme: ColorScheme) -> Color {
        Color(uiColor: .secondarySystemGroupedBackground)
    }
    static func muted(_ scheme: ColorScheme) -> Color {
        Color(parkRGB: scheme == .dark ? 0xC7C7CC : 0x58585D)
    }
    static func tint(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(parkRGB: 0x78C4FF) : accent
    }
}

private struct ReadingCanvas: ViewModifier {
    @Environment(\.colorScheme) var scheme
    func body(content: Content) -> some View {
        content.background(NextTheme.surface(scheme).ignoresSafeArea())
    }
}
extension View {
    func nextCanvas() -> some View { modifier(ReadingCanvas()) }
}

struct LibraryMark: View {
    var size: CGFloat = 52
    var body: some View {
        Image("ErokoMark")
            .resizable().interpolation(.high)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.245, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A single landscape shared by all three thumbnails. Clip the same paths for
/// the automatic option so the horizon continues across the day/night split.
private struct AppearanceSample: View {
    let mode: Int
    let color: Color

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let bounds = CGRect(origin: .zero, size: size)
            for night in [false, true] where mode == 0 || (mode == 2) == night {
                var layer = context
                if mode == 0 {
                    layer.clip(to: Path(CGRect(x: night ? w / 2 : 0, y: 0, width: w / 2, height: h)))
                }
                let base = night ? Color(parkRGB: 0x101620) : Color.white
                layer.fill(Path(bounds), with: .color(base))
                layer.fill(Path(bounds), with: .linearGradient(
                    Gradient(colors: [color.opacity(night ? 0.22 : 0.6), color.opacity(night ? 0.86 : 0.06)]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: h * 0.72)))
                let disk = CGRect(x: (night ? 0.60 : 0.16) * w, y: h * 0.18, width: w * 0.24, height: w * 0.24)
                var sky = Path(ellipseIn: disk)
                if night {
                    let cutout = disk.offsetBy(dx: w * 0.078, dy: -w * 0.054)
                    sky = sky.subtracting(Path(ellipseIn: cutout))
                }
                layer.fill(sky, with: .color(.white))
                for foreground in [false, true] {
                    var hill = Path()
                    hill.move(to: CGPoint(x: 0, y: h * (foreground ? 0.62 : 0.78)))
                    hill.addCurve(to: CGPoint(x: w, y: h * (foreground ? 0.82 : 0.43)),
                                  control1: CGPoint(x: w * 0.40, y: h * (foreground ? 0.45 : 0.79)),
                                  control2: CGPoint(x: w * 0.61, y: h * (foreground ? 0.89 : 0.39)))
                    hill.addLine(to: CGPoint(x: w, y: h))
                    hill.addLine(to: CGPoint(x: 0, y: h))
                    hill.closeSubpath()
                    layer.fill(hill, with: .color(color))
                    layer.fill(hill, with: .color(base.opacity(foreground ? (night ? 0.65 : 0) : 0.38)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct DiscoveryLayoutPicker: View {
    @Binding var selection: DiscoveryLayout
    let tr: (String) -> String
    var inSettings = false

    var body: some View {
        let picker = Picker(selection: $selection) {
            ForEach(DiscoveryLayout.allCases, id: \.self) { layout in
                Text(tr(layout.label)).tag(layout)
            }
        } label: {
            Text(tr("发现页布局")).fixedSize(horizontal: false, vertical: true)
        }
        if inSettings {
            picker.parkSettingPicker()
        } else {
            picker
        }
    }
}

struct AppearanceSettings: View {
    let access: LibraryAccess
    @AppStorage(DiscoveryLayout.preferenceKey) private var discoveryLayout = DiscoveryLayout.standard
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme

    private var seed: UInt32? { access.privacy?.seedColor }
    private var color: Color { seed.map { Color(parkRGB: $0) } ?? ParkTone.Symbol.accent }
    private var control: Color { NextTheme.controlTint(scheme, seed: seed) }
    private var columns: Int { typeSize.isAccessibilitySize ? 1 : (typeSize >= .xxLarge ? 2 : 4) }

    var body: some View {
        Section {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                theme(0, "跟随系统")
                theme(1, "浅色")
                theme(2, "深色")
            }
            .padding(.vertical, 12).parkListRow()
        } header: { Text(access.tr("主题")) }

        Section {
            Button { choose(nil) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "circle.lefthalf.filled")
                        .symbolRenderingMode(.palette).foregroundStyle(NextTheme.accent, NextTheme.tint(.dark))
                        .font(.title2).accessibilityHidden(true)
                    Text(access.tr("跟随系统")).foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    if seed == nil { Image(systemName: "checkmark").bold().foregroundStyle(control).accessibilityHidden(true) }
                }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
            }
            .buttonStyle(.plain).parkListRow()
            .accessibilityAddTraits(seed == nil ? .isSelected : [])
            .accessibilityIdentifier("settings-accent-system")

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 14) {
                ForEach(ParkAccent.choices, id: \.seed) { choice in
                    swatch(choice)
                }
            }
            .padding(.vertical, 12).parkListRow()
        } header: {
            HStack {
                Text(access.tr("强调色"))
                // Preserve any previously saved custom ARGB value until the user chooses a replacement.
                if let seed, !ParkAccent.choices.contains(where: { $0.seed == seed }) {
                    Spacer()
                    Text(access.tr("当前"))
                    Circle().fill(color).frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.18)))
                        .accessibilityLabel(Text(verbatim: String(format: "#%06X", seed & 0xFFFFFF)))
                }
            }
        }

        Section {
            DiscoveryLayoutPicker(selection: $discoveryLayout, tr: access.tr, inSettings: true)
                .accessibilityIdentifier("settings-discovery-layout")
        }
    }

    private func theme(_ mode: Int, _ title: String) -> some View {
        let selected = (access.privacy?.themeMode ?? 0) == mode
        let layout = typeSize.isAccessibilitySize ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 9))
        return Button {
            if !selected { Task { await access.updatePreference("themeMode", json: String(mode)) } }
        } label: {
            layout {
                AppearanceSample(mode: mode, color: color)
                    .aspectRatio(0.82, contentMode: .fit)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? 46 : 84)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .padding(4)
                    .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .strokeBorder(selected ? control : Color.clear, lineWidth: 2.5))
                Text(access.tr(title)).font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: typeSize.isAccessibilitySize ? .leading : .center)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("settings-theme-\(mode)")
    }

    private func swatch(_ choice: ParkAccent) -> some View {
        let selected = seed == choice.seed
        let paint = Color(parkRGB: choice.seed)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 5))
        return Button { choose(choice.seed) } label: {
            layout {
                Circle().fill(paint.gradient)
                    .frame(width: 42, height: 42)
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark").font(.body.bold())
                                .foregroundStyle(ParkContrast.prefersBlack(rgb: choice.seed) ? Color.black : Color.white)
                        }
                    }
                    .padding(5)
                    .overlay(Circle().strokeBorder(selected ? control : Color.clear, lineWidth: 2.5))
                    .accessibilityHidden(true)
                Text(access.tr(choice.name)).font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: typeSize.isAccessibilitySize ? .leading : .center)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("settings-accent-\(choice.seed)")
    }

    private func choose(_ value: UInt32?) {
        guard seed != value else { return }
        Task { await access.updatePreference("seedColor", json: value.map { String($0) } ?? "null") }
    }
}
