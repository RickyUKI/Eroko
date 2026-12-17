import SwiftUI

/// Solid surfaces under content, glass only under controls that float above it.
enum NextTheme {
    static let accent = Color(parkRGB: 0x5144CE)
    static let ink = Color(parkRGB: 0x201B4C)
    static func surface(_ scheme: ColorScheme) -> Color {
        Color(parkRGB: scheme == .dark ? 0x11111A : 0xF4F4FB)
    }
    static func paper(_ scheme: ColorScheme) -> Color {
        Color(parkRGB: scheme == .dark ? 0x1E1D2B : 0xFFFFFF)
    }
    static func muted(_ scheme: ColorScheme) -> Color {
        Color(parkRGB: scheme == .dark ? 0xC4C2D9 : 0x595971)
    }
    static func tint(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(parkRGB: 0xB5ABFF) : accent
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
