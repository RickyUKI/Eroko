import SwiftUI

@MainActor struct AppleOnboardingPanel: View {
    @ObservedObject var access: LibraryAccess
    let confirmingAge: Bool
    @State private var choosingInterests = false
    @State private var categories: Set<String>
    @ScaledMetric(relativeTo: .body) private var columnWidth: CGFloat = 152
    @Environment(\.sizeCategory) private var textSize
    @Environment(\.colorScheme) private var scheme
    private var allSelected: Bool { categories.count == appleCategoryOptions.count }

    init(access: LibraryAccess, confirmingAge: Bool = false) {
        self.access = access
        self.confirmingAge = confirmingAge
        let all = Set(appleCategoryOptions.map(\.id))
        let saved = all.intersection(access.privacy?.homeCategories ?? [])
        _categories = State(initialValue: saved.isEmpty ? all : saved)
    }

    private func complete(_ selected: Set<String>) {
        Task {
            await access.finishOnboarding(categories: selected, secureScreen: access.privacy?.secureScreen == true,
                                          blurCovers: access.privacy?.blurCovers == true)
        }
    }

    private func privacyIcon(_ name: String) -> some View {
        Image(systemName: name).font(.headline)
            .foregroundStyle(NextTheme.tint(scheme))
            .frame(width: 38, height: 38)
            .background(NextTheme.tint(scheme).opacity(0.12), in: Circle())
            .accessibilityHidden(true)
    }

    private var privacyOptions: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(
                get: { access.privacy?.blurCovers == true },
                set: { value in Task { await access.updatePrivacy("blurCovers", enabled: value) } }
            )) {
                HStack(spacing: 14) {
                    privacyIcon("eye.slash")
                    Text(access.tr("模糊封面")).fixedSize(horizontal: false, vertical: true)
                }
            }.toggleStyle(.switch).tint(NextTheme.accent).frame(minHeight: 58)
            Divider()
            HStack(spacing: 14) {
                privacyIcon("rectangle.on.rectangle.slash")
                let label = Text(access.tr("屏幕隐私保护")).accessibilityHidden(true)
                let picker = ScreenPrivacyPicker(access: access).labelsHidden().frame(minHeight: 44)
                ViewThatFits(in: .horizontal) {
                    HStack { label; Spacer(minLength: 8); picker }
                    VStack(alignment: .leading, spacing: 0) {
                        label.fixedSize(horizontal: false, vertical: true)
                        picker
                    }
                }
            }.frame(minHeight: 58)
            ScreenPrivacyHint(access: access)
        }.padding(16).background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 24))
    }

    private func interests(width: CGFloat) -> some View {
        let available = min(620, max(1, width - 40))
        let columns = textSize.isAccessibilityCategory ? 1 : min(3, max(1, Int((available + 10) / (columnWidth + 10))))
        return VStack(alignment: .leading, spacing: 12) {
            Text(access.tr("发现页会为这些分类放上书架。所有分类仍可在发现页顶部切换。"))
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text(access.tr("已选 {count}").replacingOccurrences(of: "{count}", with: String(categories.count)))
                    .font(.headline).monospacedDigit()
                Spacer(minLength: 0)
                Button(access.tr(allSelected ? "取消全选" : "全选")) {
                    categories = allSelected ? [] : Set(appleCategoryOptions.map(\.id))
                }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                ForEach(appleCategoryOptions) { option in
                    let selected = categories.contains(option.id)
                    Button {
                        ParkHaptics.selection()
                        if selected { categories.remove(option.id) } else { categories.insert(option.id) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: option.symbol).font(.system(size: 18, weight: .medium))
                                .foregroundStyle(option.tint).frame(width: 23, alignment: .center)
                                .accessibilityHidden(true)
                            Text(access.tr(option.label)).font(.subheadline.weight(.medium))
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? NextTheme.tint(scheme) : Color.secondary)
                                .font(.system(size: 19, weight: .medium)).frame(width: 22).accessibilityHidden(true)
                        }
                        .padding(.horizontal, 11).padding(.vertical, 10).frame(minHeight: 54)
                         .background(selected ? NextTheme.tint(scheme).opacity(0.09) : NextTheme.paper(scheme),
                                    in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(selected ? NextTheme.tint(scheme).opacity(0.50) : Color.secondary.opacity(0.2), lineWidth: selected ? 1.5 : 1))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("interest-" + option.id)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func stepHeader(_ choosingInterests: Bool) -> some View {
        let step = confirmingAge ? 1 : (choosingInterests ? 3 : 2)
        let progress = access.tr("第 {value0} 步，共 {value1} 步")
            .replacingOccurrences(of: "{value0}", with: String(step))
            .replacingOccurrences(of: "{value1}", with: "3")
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                if choosingInterests {
                    ParkBack(access.tr("返回")) { self.choosingInterests = false }
                } else {
                    Text(progress).font(.subheadline.weight(.medium)).foregroundStyle(NextTheme.muted(scheme))
                }
                Spacer(minLength: 0)
                if choosingInterests {
                    Button { complete([]) } label: {
                        Text(access.tr("跳过")).font(.subheadline.weight(.semibold)).padding(.horizontal, 14)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Capsule())
                    }.buttonStyle(.plain).parkFilterPill(active: false).accessibilityIdentifier("interest-skip")
                }
            }.frame(minHeight: 44)
            HStack(spacing: 6) {
                ForEach(1...3, id: \.self) { index in
                    Capsule().fill(NextTheme.tint(scheme).opacity(index <= step ? 1 : 0.16)).frame(height: 4)
                }
            }.accessibilityElement().accessibilityLabel(Text(progress))
        }.frame(maxWidth: 620).padding(.horizontal, 20).padding(.vertical, 10)
    }

    private var hero: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [NextTheme.ink, Color(parkRGB: 0x5245C5)],
                           startPoint: .bottomLeading, endPoint: .topTrailing)
            GeometryReader { size in
                let width = size.size.width
                let height = size.size.height
                ForEach(0..<4) { index in
                    let offset = CGFloat(index)
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: height * (0.28 + offset * 0.13)))
                        path.addCurve(to: CGPoint(x: width, y: height * (0.04 + offset * 0.19)),
                            control1: CGPoint(x: width * 0.52, y: height * (1.0 + offset * 0.10)),
                            control2: CGPoint(x: width * 0.56, y: height * (-0.18 + offset * 0.24)))
                        path.addLine(to: CGPoint(x: width, y: height))
                        path.addLine(to: CGPoint(x: 0, y: height))
                        path.closeSubpath()
                    }.fill(Color(parkRGB: 0xB7B3FF).opacity(0.11))
                }
                Circle().fill(Color(parkRGB: 0xFFB38A)).frame(width: 41, height: 41)
                    .position(x: width * 0.82, y: height * 0.29)
            }.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 28) {
                if confirmingAge { LibraryMark(size: 62) }
                else {
                    Image(systemName: "hand.raised.fill").font(.system(size: 28, weight: .medium))
                        .frame(width: 58, height: 58).background(.white.opacity(0.15), in: Circle())
                        .accessibilityHidden(true)
                }
                Text(confirmingAge ? "Eroko" : access.tr("隐私偏好"))
                    .font(.system(.largeTitle, design: .rounded).bold()).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }.foregroundColor(.white).padding(24)
        }.frame(minHeight: 190).clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private func content(width: CGFloat, choosingInterests: Bool) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            if choosingInterests {
                Text(access.tr("感兴趣的分类")).font(.largeTitle.bold())
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                interests(width: width)
            } else {
                hero
                if confirmingAge {
                    Text(access.tr("这里的内容来自第三方站点，可能包含成人内容。继续前请确认：你已年满 18 周岁（或所在地区的法定成年年龄），并且在你所在的地区浏览此类内容是合法的。"))
                        .font(.body).lineSpacing(6).fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle").accessibilityHidden(true)
                        Text(access.tr("应用本身不存放内容，作品都来自你启用的站点。")).fixedSize(horizontal: false, vertical: true)
                    }.font(.subheadline).foregroundStyle(NextTheme.muted(scheme))
                } else {
                    privacyOptions
                }
            }
        }.frame(maxWidth: 620, alignment: .leading).padding(20).frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func primary(_ choosingInterests: Bool) -> some View {
        let button = Button {
            if confirmingAge { Task { await access.load(confirmAge: true) } }
            else if choosingInterests { complete(allSelected ? [] : categories) }
            else { self.choosingInterests = true }
        } label: {
            Text(access.tr(confirmingAge ? "我已成年，继续" : (choosingInterests ? "完成设置" : "下一步")))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .parkPrimary()
        .accessibilityIdentifier("onboarding-next")
        .disabled(choosingInterests && categories.isEmpty)
        #if os(macOS)
        if choosingInterests {
            button.keyboardShortcut(.defaultAction)
        } else {
            button
        }
        #else
        button
        #endif
    }

    private func footer(_ choosingInterests: Bool) -> some View {
        VStack(spacing: 8) {
            if access.failed { Text(access.tr("保存失败，请重试")).foregroundColor(.red) }
            primary(choosingInterests)
        }
        .frame(maxWidth: 620).padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func page(choosingInterests: Bool) -> some View {
        GeometryReader { geometry in
            let compact = geometry.size.height < 460 || textSize.isAccessibilityCategory
            if geometry.size.width >= 720 && geometry.size.height >= 640 {
                // In a wide window the action travels with the form. The user
                // can still scroll the whole surface at large text sizes.
                ScrollView {
                    VStack(spacing: 0) {
                        stepHeader(choosingInterests)
                        content(width: min(660, geometry.size.width - 72), choosingInterests: choosingInterests)
                        footer(choosingInterests)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 22)
                    .frame(maxWidth: 700)
                    .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 36))
                    .overlay(RoundedRectangle(cornerRadius: 36).strokeBorder(.primary.opacity(0.07)).allowsHitTesting(false))
                    .padding(28)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(choosingInterests).accessibilityIdentifier("onboarding-content")
                .background(LinearGradient(colors: [NextTheme.tint(scheme).opacity(0.10),
                    NextTheme.surface(scheme), ParkTone.rose.opacity(0.055)], startPoint: .topLeading,
                    endPoint: .bottomTrailing).ignoresSafeArea()).nextCanvas()
            } else {
                VStack(spacing: 0) {
                    if !compact { stepHeader(choosingInterests) }
                    ScrollView {
                        VStack(spacing: 0) {
                            if compact { stepHeader(choosingInterests) }
                            content(width: geometry.size.width, choosingInterests: choosingInterests)
                            if compact { footer(choosingInterests) }
                        }.frame(maxWidth: .infinity)
                    }.id(choosingInterests).accessibilityIdentifier("onboarding-content")
                    if !compact { footer(choosingInterests) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .nextCanvas()
            }
        }
    }

    var body: some View {
        ParkPush(isPresented: choosingInterests, back: { choosingInterests = false }) {
            page(choosingInterests: false)
        } destination: {
            page(choosingInterests: true)
        }
        .disabled(access.busy)
        .environment(\.layoutDirection, access.locale == "ar" ? .rightToLeft : .leftToRight)
    }
}
