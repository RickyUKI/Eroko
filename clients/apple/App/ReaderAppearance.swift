import ParkCore
import SwiftUI
import Observation
import ImageIO
import Photos
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Page turns are immediate, including two rapid turns in the same region.
/// Only a non-navigation tap needs to wait for a possible zoom gesture.
struct ReaderTaps: ViewModifier {
    var immediate: (UnitPoint) -> Bool
    let tap: (UnitPoint) -> Void
    let doubleTap: (UnitPoint) -> Void
    @State private var size: CGSize = .zero
    @State private var pending: Task<Void, Never>?
    @State private var lastLocation: CGPoint?

    private func cancel() {
        pending?.cancel()
        pending = nil
        lastLocation = nil
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0; cancel() }
            .simultaneousGesture(SpatialTapGesture().onEnded { event in
                let location = event.location
                let anchor = UnitPoint(x: min(1, max(0, location.x / max(1, size.width))),
                                       y: min(1, max(0, location.y / max(1, size.height))))
                let previous = lastLocation
                cancel()
                if immediate(anchor) {
                    tap(anchor)
                } else if let previous, hypot(location.x - previous.x, location.y - previous.y) < 28 {
                    doubleTap(anchor)
                } else {
                    lastLocation = location
                    pending = Task { @MainActor in
                        do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
                        lastLocation = nil
                        pending = nil
                        tap(anchor)
                    }
                }
            })
            .onDisappear { cancel() }
    }
}

#if os(macOS)
@MainActor struct ReaderKeyboard: NSViewRepresentable {
    let handle: (UInt16) -> Bool
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.handle = handle }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.stop() }
    final class Monitor: NSView {
        var handle: ((UInt16) -> Bool)?
        private var token: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window === event.window, window.isKeyWindow,
                      window.attachedSheet == nil, !(window.firstResponder is NSTextView),
                      event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty else { return event }
                return self.handle?(event.keyCode) == true ? nil : event
            }
        }
        func stop() { if let token { NSEvent.removeMonitor(token); self.token = nil } }
    }
}
#endif

#if os(iOS)
@MainActor struct ReaderSceneOrientation: UIViewRepresentable {
    let preference: String
    let report: (Bool) -> Void

    final class Monitor: UIView {
        static let owners = NSMapTable<UIWindowScene, Monitor>.weakToWeakObjects()
        weak var scene: UIWindowScene?
        private(set) var requestedOrientations: UIInterfaceOrientationMask?
        var preferred = "auto"
        var report: ((Bool) -> Void)?
        private var revision = 0
        private var geometryRejected = false
        private var lastDenial: Bool?
        private let hinge = DisplayHingeMonitor()

        override func layoutSubviews() {
            super.layoutSubviews()
            if requestedOrientations != nil || preferred != "auto" { apply() }
            if geometryRejected { reportGeometry() }
        }

        private func reportGeometry() {
            guard let scene, let requestedOrientations else { return }
            let orientation = scene.interfaceOrientation
            let aligned = requestedOrientations == .landscape ? orientation.isLandscape : orientation.isPortrait
            let denied = geometryRejected && (scene.traitCollection.userInterfaceIdiom != .phone || !aligned)
            guard lastDenial != denied else { return }
            lastDenial = denied
            notify(denied, attempt: revision)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if scene !== window?.windowScene {
                release()
                scene = window?.windowScene
                guard window != nil else { return }
                hinge.observe(in: self) { [weak self] in self?.apply() }
                apply()
            }
        }
        func apply() {
            guard let scene else { return }
            // Keep the stored preference for the outer display. A geometry
            // request on the inner display can persist across posture changes.
            if hinge.isInner(in: self) {
                if requestedOrientations != nil { release(restoring: nil) }
                return
            }
            let next: UIInterfaceOrientationMask? = preferred == "landscape" ? .landscape : preferred == "portrait" ? .portrait : nil
            guard next != requestedOrientations else { return }
            guard let next else { release(); return }
            requestedOrientations = next
            Self.owners.setObject(self, forKey: scene)
            revision += 1
            let attempt = revision
            geometryRejected = false
            lastDenial = nil
            reportGeometry()
            if #available(iOS 16, *) {
                invalidate()
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: next)) { [weak self] _ in
                    guard let self, self.revision == attempt else { return }
                    self.geometryRejected = true
                    self.reportGeometry()
                }
            } else { UIViewController.attemptRotationToDeviceOrientation() }
        }
        func release() {
            release(restoring: Self.systemMask(scene))
        }
        func release(restoring mask: UIInterfaceOrientationMask?) {
            guard let scene, Self.owners.object(forKey: scene) === self else { requestedOrientations = nil; return }
            Self.owners.removeObject(forKey: scene);requestedOrientations = nil;revision += 1
            geometryRejected = false
            lastDenial = nil
            notify(false, attempt: revision)
            if #available(iOS 16, *) {
                invalidate()
                if let mask { scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in } }
            } else { UIViewController.attemptRotationToDeviceOrientation() }
        }
        static func systemMask(_ scene: UIWindowScene?) -> UIInterfaceOrientationMask {
            if scene?.traitCollection.userInterfaceIdiom == .pad { return .all }
            if let window = scene?.keyWindow, DisplayHingeMonitor.isInner(in: window) { return .all }
            return .allButUpsideDown
        }
        @available(iOS 16, *) private func invalidate() {
            var controller = scene?.keyWindow?.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
        private func notify(_ denied: Bool, attempt: Int) {
            Task { @MainActor [weak self] in
                guard let self, revision == attempt else { return }
                report?(denied)
            }
        }
    }
    func makeUIView(context: Context) -> Monitor {
        let monitor = Monitor()
        monitor.isUserInteractionEnabled = false
        return monitor
    }
    func updateUIView(_ view: Monitor, context: Context) {
        view.report = report
        view.preferred = preference
        view.apply()
    }
    static func dismantleUIView(_ view: Monitor, coordinator: ()) {
        view.report = nil;view.release()
    }
}
#endif

@MainActor final class ReaderDisplayActivity {
    #if os(iOS)
    private static var readers = Set<UUID>()
    private static var previous = false
    private let id = UUID()
    #else
    private var activity: NSObjectProtocol?
    #endif

    func set(_ enabled: Bool) {
        #if os(iOS)
        if enabled {
            guard !Self.readers.contains(id) else { return }
            if Self.readers.isEmpty { Self.previous = UIApplication.shared.isIdleTimerDisabled }
            Self.readers.insert(id)
            UIApplication.shared.isIdleTimerDisabled = true
        } else if Self.readers.remove(id) != nil && Self.readers.isEmpty {
            UIApplication.shared.isIdleTimerDisabled = Self.previous
        }
        #else
        if enabled && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "Reading")
        } else if !enabled, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        #endif
    }
}

/// The preview and the reader share the filter order and numeric ranges.
/// This preview never opens a recent work or decodes a private page.
private struct ReadingFilters: ViewModifier {
    let appearance: ComicAppearance?
    func body(content: Content) -> some View {
        Group {
            if appearance?.inverted == true { content.colorInvert() } else { content }
        }
        .saturation(appearance?.gray == true ? 0 : 1)
        .overlay(Color.orange.opacity(appearance?.warmth ?? 0).allowsHitTesting(false))
        .overlay(Color.black.opacity(appearance?.dim ?? 0).allowsHitTesting(false))
    }
}

struct ReaderArtwork: View {
    let image: CGImage
    let appearance: ComicAppearance?

    var body: some View {
        Image(decorative: image, scale: 1).resizable().scaledToFit()
            .modifier(ReadingFilters(appearance: appearance))
    }
}

@Observable @MainActor private final class AppearanceEditor {
    let original: ComicAppearance
    var value: ComicAppearance
    private(set) var saving = false
    private(set) var failed = false

    init(_ appearance: ComicAppearance) {
        original = appearance
        value = appearance
    }

    func commit(to session: ProgressSession) async -> Bool {
        guard !saving else { return false }
        saving = true
        failed = false
        defer { saving = false }
        do {
            try await session.saveComicAppearance(value, from: original)
            return true
        } catch {
            failed = true
            return false
        }
    }
}

private struct ReadingSample: View {
    let appearance: ComicAppearance
    private var background: Color {
        switch appearance.background {
        case "white": .white
        case "gray": .gray
        default: .black
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            LibraryMark(size: 52)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "Eroko").font(.title3.bold()).foregroundStyle(NextTheme.ink)
                HStack(spacing: 5) {
                    ForEach([0xDF8468, 0xD9B862, 0x439786, 0x5665BD, 0x7354A3], id: \.self) { value in
                        RoundedRectangle(cornerRadius: 5).fill(Color(parkRGB: UInt32(value))).frame(height: 13)
                    }
                }
            }
        }
        .padding(14).background(Color.white).modifier(ReadingFilters(appearance: appearance))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(14).background(background, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityHidden(true).allowsHitTesting(false)
    }
}

@MainActor struct ReaderAppearanceForm: View {
    let session: ProgressSession
    let tr: (String) -> String
    let vertical: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var editor: AppearanceEditor
    @State private var innerDual: Binding<Bool>?
    @State private var draftDual: Bool

    init(original: ComicAppearance, vertical: Bool, session: ProgressSession, tr: @escaping (String) -> String,
         innerDual: Binding<Bool>? = nil) {
        self.vertical = vertical
        self.session = session
        self.tr = tr
        _editor = State(initialValue: AppearanceEditor(original))
        // Keep editing the same display's settings even if the sheet moves
        // between displays. Cancel must discard the local switch as well.
        _innerDual = State(initialValue: innerDual)
        _draftDual = State(initialValue: innerDual?.wrappedValue ?? false)
    }

    var body: some View {
        NavigationStack {
            Form {
                layout
                tapTargets
                colors
            }
            .formStyle(.grouped).parkListSpacing().scrollContentBackground(.hidden)
            .nextCanvas().navigationTitle(tr("外观"))
            .parkEdgeBack { dismiss() }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("取消"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            guard await editor.commit(to: session) else { return }
                            if let innerDual, draftDual != innerDual.wrappedValue {
                                innerDual.wrappedValue = draftDual
                            }
                            dismiss()
                        }
                    } label: {
                        if editor.saving { ProgressView() } else { Text(tr("保存")).fontWeight(.semibold) }
                    }.keyboardShortcut(.defaultAction)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if editor.failed {
                    Label(tr("保存失败，请重试"), systemImage: "exclamationmark.circle")
                        .font(.subheadline).padding().parkGlass().padding()
                }
            }
        }.disabled(editor.saving).interactiveDismissDisabled(editor.saving)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    private var layout: some View {
        @Bindable var editor = editor
        return Section {
            if vertical {
                slider("页间距", value: $editor.value.gap, max: 100, step: 1, identifier: "reader-gap")
            } else {
                if innerDual != nil {
                    Toggle(tr("展开时双页显示"), isOn: $draftDual)
                } else {
                    Picker(tr("双页显示"), selection: $editor.value.dual) {
                        Text(tr("关闭")).tag("off")
                        Text(tr("横屏时")).tag("landscape")
                        Text(tr("总是")).tag("always")
                    }
                }
                Toggle(tr("首页单独显示"), isOn: $editor.value.coverSingle)
                    .disabled(innerDual == nil ? editor.value.dual == "off" : !draftDual)
                Toggle(tr("拆分宽页"), isOn: $editor.value.splitWide)
                Toggle(tr("翻页动画"), isOn: $editor.value.animated)
            }
            Toggle(tr("裁剪白边"), isOn: $editor.value.crop)
            #if os(iOS)
            Picker(tr("屏幕方向"), selection: $editor.value.orientation) {
                Text(tr("跟随系统")).tag("auto")
                Text(tr("竖屏")).tag("portrait")
                Text(tr("横屏")).tag("landscape")
            }
            #endif
            Toggle(tr("显示页码"), isOn: $editor.value.showPageNumber)
            Toggle(tr("保持屏幕常亮"), isOn: $editor.value.keepAwake)
        } header: { ErokoHeading(title: tr("阅读模式"), icon: "book") }
    }

    private var tapTargets: some View {
        @Bindable var editor = editor
        let modes = ["自动（随阅读模式）", "左右分区", "L 形", "Kindle 式", "边缘", "已关闭"]
        return Section {
            Toggle(tr("点击翻页"), isOn: $editor.value.tapEnabled).accessibilityIdentifier("reader-tap-enabled")
            Picker(tr("点击区域"), selection: $editor.value.tapLayout) {
                ForEach(modes.indices, id: \.self) { index in Text(tr(modes[index])).tag(index) }
            }.accessibilityIdentifier("reader-tap-layout").disabled(!editor.value.tapEnabled)
            Toggle(tr("左右反转点击区域"), isOn: $editor.value.invertH)
                .disabled(!editor.value.tapEnabled)
            Toggle(tr("上下反转点击区域"), isOn: $editor.value.invertV)
                .disabled(!editor.value.tapEnabled)
        } header: { ErokoHeading(title: tr("点击翻页"), icon: "hand.tap") }
    }

    private var colors: some View {
        @Bindable var editor = editor
        return Section {
            ReadingSample(appearance: editor.value)
            Picker(tr("背景颜色"), selection: $editor.value.background) {
                Text(tr("黑")).tag("black")
                Text(tr("灰")).tag("gray")
                Text(tr("白")).tag("white")
            }.accessibilityIdentifier("reader-background")
            slider("调暗", value: $editor.value.dim, max: 0.8, step: 0.05, identifier: "reader-dim")
            slider("护眼（暖色）", value: $editor.value.warmth, max: 0.5, step: 0.05, identifier: "reader-warmth")
            Toggle(tr("灰度"), isOn: $editor.value.gray)
            Toggle(tr("反色"), isOn: $editor.value.inverted)
            Button { editor.value.resetFilters() } label: {
                Label(tr("重置滤镜"), systemImage: "arrow.counterclockwise")
            }
        } header: { ErokoHeading(title: tr("外观"), icon: "paintpalette") }
    }

    private func slider(_ label: String, value: Binding<Double>, max: Double, step: Double,
                        identifier: String) -> some View {
        let formatted = step == 1 ? value.wrappedValue.formatted(.number.precision(.fractionLength(0)))
            : value.wrappedValue.formatted(.percent.precision(.fractionLength(0)))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr(label)).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Text(formatted).font(.body.monospacedDigit()).foregroundStyle(NextTheme.tint(scheme))
            }.accessibilityHidden(true)
            Slider(value: value, in: 0...max, step: step) { Text(tr(label)) }
                .labelsHidden().frame(minHeight: 44).tint(NextTheme.tint(scheme))
                .accessibilityValue(Text(formatted)).accessibilityIdentifier(identifier)
        }
    }
}

private final class OriginalPageFile: @unchecked Sendable {
    let url: URL
    private let folder: URL

    convenience init(asset: PageImage, index: Int32) throws {
        defer { withExtendedLifetime(asset) {} }
        try self.init(original: URL(fileURLWithPath: try asset.path()), index: index)
    }

    init(original: URL, index: Int32) throws {
        guard let image = CGImageSourceCreateWithURL(original as CFURL, nil),
              let type = CGImageSourceGetType(image),
              let ext = UTType(type as String)?.preferredFilenameExtension else { throw CocoaError(.fileReadCorruptFile) }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = folder.appendingPathComponent("page-\(index + 1)").appendingPathExtension(ext)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try FileManager.default.copyItem(at: original, to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        }
        catch { try? FileManager.default.removeItem(at: folder); throw error }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

@MainActor struct OriginalPageActions: View {
    let session: ProgressSession
    let images: ChapterImages
    let index: Int32
    let tr: (String) -> String
    @Environment(\.dismiss) private var dismiss
    @State private var file: OriginalPageFile?
    @State private var preview: CGImage?
    @State private var retry = 0
    @State private var message: String?
    @State private var saving = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ParkGlyph(name: "photo.fill", tint: ParkTone.ocean)
                Text(tr("第 {value0} 页").replacingOccurrences(of: "{value0}", with: String(index + 1))).font(.headline)
                Spacer()
                Button { dismiss() } label: { ParkControlIcon(symbol: "checkmark") }.parkRoundButton()
                    .accessibilityLabel(Text(tr("完成"))).keyboardShortcut(.cancelAction).parkEdgeBack { dismiss() }
            }.parkHeader()
            ScrollView {
                VStack(spacing: 12) {
                    if let file {
                        if let preview {
                            ErokoInlinePicture(pixels: preview, title: tr("预览图"), tr: tr)
                                .frame(maxHeight: 260).padding(.bottom, 6)
                        }
                        Button { savePhoto(file) } label: {
                            Label(tr("保存到相册"), systemImage: "photo.on.rectangle.angled")
                                .frame(maxWidth: .infinity)
                        }.parkPrimary()
                        SavedFileExportButton(url: file.url, filename: file.url.lastPathComponent, label: tr("另存为副本"), tr: tr)
                            .buttonStyle(FilePanelButtonStyle())
                        FileShareButton(url: file.url, label: tr("分享")).buttonStyle(FilePanelButtonStyle())
                    }
                    if saving || (file == nil && message == nil) { ProgressView() }
                    if let message {
                        Text(tr(message)).font(.subheadline).multilineTextAlignment(.center)
                        if file == nil {
                            Button { retry += 1 } label: {
                                Label(tr("重试"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                            }.parkSecondary().controlSize(.large)
                        }
                    }
                }.padding(ParkGap.page).frame(maxWidth: 480).frame(maxWidth: .infinity)
            }
        }.nextCanvas()
        .disabled(saving).interactiveDismissDisabled(saving)
        .task(id: retry) {
            message = nil
            do {
                let asset = try await session.pageImage(images, index: index)
                let copy = try await Task.detached { try OriginalPageFile(asset: asset, index: index) }.value
                try Task.checkCancellation()
                file = copy
                let url = copy.url
                let thumbnailImage = await Task.detached(priority: .utility) {
                    try? thumbnail(at: url, maxSize: 720)
                }.value
                if !Task.isCancelled { preview = thumbnailImage }
            } catch { if !Task.isCancelled { message = "加载失败" } }
        }
    }

    private func savePhoto(_ file: OriginalPageFile) {
        saving = true
        Task {
            defer { saving = false }
            let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard access == .authorized || access == .limited else { message = "需要相册权限才能保存图片"; return }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file.url, options: nil)
                }
                message = "已保存到相册"
            } catch { message = "保存失败，请重试" }
        }
    }
}

#if os(iOS)
struct DownloadPhotoRequest: Identifiable {
    let id = UUID()
    let works: [LibraryWork]
    static func eligible(_ work: LibraryWork) -> Bool {
        work.downloaded && !work.invalidDownload && work.pendingDeletion == nil &&
        !work.chapters.isEmpty && (work.media == "comic" || (work.media == "bundle" && work.itemKind != "voice"))
    }
}

private struct OfflinePhotoGroup: Identifiable {
    let id: ChapterKey
    let title: String
    let subtitle: String
    let count: Int
    let attachments: [String]?
    var selection: IndexSet
    var saved = IndexSet()
    var failed = IndexSet()
    var available: IndexSet { IndexSet(integersIn: 0..<count).subtracting(saved) }
}

private struct LocalPhoto: @unchecked Sendable {
    let index: Int
    let url: URL
    let owner: PageImage?

    static func load(_ index: Int, group: OfflinePhotoGroup, images: ChapterImages?,
                     session: ProgressSession) async throws -> LocalPhoto {
        if let images {
            let page = try await session.pageImage(images, index: Int32(index))
            return Self(index: index, url: URL(fileURLWithPath: try page.path()), owner: page)
        }
        guard let entries = group.attachments, entries.indices.contains(index) else { throw SiteReadError.malformed }
        let url = try await session.bundleAsset(group.id, node: entries[index])
        return Self(index: index, url: url, owner: nil)
    }

    // Offline files may have opaque names. Stage a bounded number of
    // originals with the extension inferred from ImageIO, without transcoding.
    static func insert(_ batch: [LocalPhoto]) async throws {
        guard !batch.isEmpty else { return }
        defer { withExtendedLifetime(batch) {} }
        let files = try batch.map { try OriginalPageFile(original: $0.url, index: Int32($0.index)) }
        defer { withExtendedLifetime(files) {} }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            for file in files {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file.url, options: nil)
            }
        }
    }
}

@MainActor struct DownloadPhotoSheet: View {
    let session: ProgressSession
    let works: [LibraryWork]
    let tr: (String) -> String
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [OfflinePhotoGroup] = []
    @State private var preparing = true
    @State private var unavailable = 0
    @State private var message: String?
    @State private var saving = false
    @State private var progress = 0
    @State private var goal = 0
    @State private var writer: Task<Void, Never>?
    @State private var preview: Int?
    @State private var reload = 0

    private var selected: Int { groups.reduce(0) { $0 + $1.selection.count } }
    private var remaining: Int { groups.reduce(0) { $0 + $1.count - $1.saved.count } }
    private var saved: Int { groups.reduce(0) { $0 + $1.saved.count } }
    private var failed: Int { groups.reduce(0) { $0 + $1.failed.count } }

    var body: some View {
        ErokoSheet(title: tr("保存到相册"), closeTitle: tr("完成"),
                   close: { if !saving { dismiss() } }, closeID: "photos-done") {
            EmptyView()
        } content: {
            if preparing {
                ProgressView(tr("加载中…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groups.isEmpty {
                ScrollView {
                    ParkEmptyState(icon: "photo.on.rectangle.angled", title: tr(unavailable == 0 ? "这一章没有图片" : "离线文件不可用，请检查存储位置后重试"),
                        actionTitle: tr("重试"), action: { reload += 1 })
                }.parkScroll()
            } else {
                chapters.safeAreaInset(edge: .bottom, spacing: 0) {
                    if saving {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(progress) / \(goal)").monospacedDigit()
                                ProgressView(value: Double(progress), total: Double(max(1, goal)))
                            }
                            Button(tr("取消")) { writer?.cancel() }.parkSecondary().controlSize(.large)
                                .accessibilityIdentifier("photos-stop")
                        }.font(.subheadline).erokoColumn().background(.bar)
                    } else if remaining > 0 && (saved == 0 || selected > 0) {
                        Button { start() } label: {
                            Label(tr("保存到相册") + " · \(selected)", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }.parkPrimary().disabled(selected == 0).accessibilityIdentifier("photos-save")
                            .erokoColumn().background(.bar)
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let i = preview, groups.indices.contains(i) {
                OfflinePhotoPicker(session: session, group: $groups[i], tr: tr)
            }
        }
        .task(id: reload) { await prepare() }
        .onDisappear { writer?.cancel() }
    }

    private var selectionHeader: some View {
        HStack {
            Text(tr("已选择 {value0} 项").replacingOccurrences(of: "{value0}", with: String(selected)))
                .font(.subheadline.weight(.medium))
            Spacer()
            Button(tr(selected == remaining ? "取消全选" : "全选")) {
                let clear = selected == remaining
                for i in groups.indices { groups[i].selection = clear ? [] : groups[i].available }
            }.disabled(saving || remaining == 0).frame(minHeight: 44)
        }
    }

    private var chapters: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    selectionHeader.id("photos-summary")
                    if !saving {
                        if saved > 0 {
                            Label(tr("已保存到相册") + " · \(saved)", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(ParkTone.mint).accessibilityIdentifier("photos-saved")
                        }
                        if let message { Text(tr(message)).foregroundStyle(.secondary) }
                        if failed > 0 { Text(tr("保存失败") + " · \(failed)").foregroundStyle(.orange) }
                    }
                    if unavailable > 0 {
                        Text(tr("离线文件不可用，请检查存储位置后重试") + " · \(unavailable)").foregroundStyle(.secondary)
                    }
                    ForEach(groups.indices, id: \.self) { i in
                        let group = groups[i]
                        HStack(spacing: 6) {
                            Button {
                                groups[i].selection = group.selection == group.available ? [] : group.available
                            } label: {
                                Image(systemName: group.available.isEmpty ? "checkmark.seal.fill" :
                                    group.selection.isEmpty ? "circle" : group.selection == group.available ? "checkmark.circle.fill" : "minus.circle.fill")
                                    .font(.title2).frame(width: 44, height: 44)
                            }.disabled(group.available.isEmpty).accessibilityLabel(group.title + " " + group.subtitle)
                            Button { preview = i } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(group.title).font(.headline).lineLimit(2)
                                        if group.subtitle != group.title { Text(group.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                                        Label(group.saved.count == group.count ? tr("已保存到相册") + " · " + String(group.count) :
                                                "\(group.selection.count) / \(group.count)", systemImage: "photo.stack")
                                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                    Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
                                }.multilineTextAlignment(.leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityIdentifier("photos-chapter-" + String(i))
                        }.padding(.vertical, 12).padding(.leading, 5).padding(.trailing, 15)
                         .erokoPanel(0)
                    }
                }.disabled(saving).erokoColumn()
            }.parkScroll()
            .onChange(of: saving) { _, active in
                if !active { proxy.scrollTo("photos-summary", anchor: .top) }
            }
        }
    }

    private func prepare() async {
        preparing = true
        var result: [OfflinePhotoGroup] = []
        var missing = 0
        var seen = Set<ChapterKey>()
        for work in works where DownloadPhotoRequest.eligible(work) {
            for chapter in work.chapters {
                guard !Task.isCancelled else { return }
                let key = ChapterKey(source: work.source, workId: work.workId, chapterId: chapter.id)
                guard seen.insert(key).inserted else { continue }
                do {
                    let count: Int
                    var attachments: [String]?
                    if work.media == "comic" {
                        count = Int(try await offlinePages(session, key).count())
                    } else {
                        let bundle = try await session.openBundle(work: work, chapter: chapter.id)
                        let ids = bundle.contents.entries.filter { $0.kind == "image" }.map(\.id)
                        count = ids.count
                        attachments = ids
                    }
                    guard count > 0 else { continue }
                    result.append(OfflinePhotoGroup(id: key, title: work.title, subtitle: chapter.title, count: count,
                                                   attachments: attachments, selection: IndexSet(integersIn: 0..<count)))
                } catch { missing += 1 }
            }
        }
        guard !Task.isCancelled else { return }
        unavailable = missing
        groups = result
        preparing = false
    }

    private func start() {
        guard !saving, selected > 0 else { return }
        saving = true
        goal = selected
        progress = 0
        message = nil
        writer = Task {
            defer { writer = nil; saving = false }
            let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard access == .authorized || access == .limited else { message = "需要相册权限才能保存图片"; return }
            for i in groups.indices where !groups[i].selection.isEmpty {
                if Task.isCancelled { break }
                let group = groups[i]
                let pages: ChapterImages?
                do { pages = group.attachments == nil ? try await offlinePages(session, group.id) : nil }
                catch {
                    if Task.isCancelled { break }
                    groups[i].failed.formUnion(group.selection)
                    progress += group.selection.count
                    continue
                }
                var batch: [LocalPhoto] = []
                for index in group.selection {
                    if Task.isCancelled { break }
                    do { batch.append(try await LocalPhoto.load(index, group: group, images: pages, session: session)) }
                    catch {
                        if Task.isCancelled { break }
                        groups[i].failed.insert(index)
                        progress += 1
                    }
                    if batch.count == 8 {
                        await commit(batch, group: i)
                        batch.removeAll(keepingCapacity: true)
                    }
                }
                await commit(batch, group: i)
            }
            if Task.isCancelled && selected > 0 { message = "已取消" }
        }
    }

    private func commit(_ batch: [LocalPhoto], group: Int) async {
        guard !Task.isCancelled, !batch.isEmpty else { return }
        do {
            try await LocalPhoto.insert(batch)
            for item in batch {
                groups[group].saved.insert(item.index)
                groups[group].selection.remove(item.index)
                groups[group].failed.remove(item.index)
            }
            progress += batch.count
        } catch {
            // A failed Photos transaction commits nothing. Isolate a damaged
            // file so one unsupported format doesn't drop the rest of the batch.
            if batch.count == 1 {
                groups[group].failed.insert(batch[0].index)
                progress += 1
            } else {
                for item in batch where !Task.isCancelled { await commit([item], group: group) }
            }
        }
    }
}

private func offlinePages(_ session: ProgressSession, _ key: ChapterKey) async throws -> ChapterImages {
    let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return try await session.chapterImages(key, cache: cache)
}

@MainActor private struct OfflinePhotoPicker: View {
    let session: ProgressSession
    @Binding var group: OfflinePhotoGroup
    let tr: (String) -> String
    @Environment(\.dismiss) private var dismiss
    @State private var images: ChapterImages?
    @Environment(\.dynamicTypeSize) private var size
    @State private var failed = false
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                let selectionTitle = tr(group.selection == group.available ? "取消全选" : "全选")
                Button {
                    group.selection = group.selection == group.available ? [] : group.available
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text(selectionTitle).font(.subheadline.weight(.semibold)).fixedSize().padding(.horizontal, 12)
                        ParkControlIcon(symbol: group.selection == group.available ? "minus.circle" : "checkmark.circle")
                    }.frame(minWidth: 44, minHeight: 44).contentShape(Capsule())
                }.buttonStyle(.plain).parkFilterPill(active: false)
                    .accessibilityLabel(selectionTitle).disabled(group.available.isEmpty)
                Text("\(group.selection.count) / \(group.count)").font(.headline.monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity)
                Button { dismiss() } label: { ParkControlIcon(symbol: "checkmark") }
                    .parkRoundButton().accessibilityLabel(tr("完成"))
                    .accessibilityIdentifier("photo-picker-done").parkEdgeBack { dismiss() }
            }.parkHeader()
            if failed {
                ScrollView {
                    ParkEmptyState(icon: "exclamationmark.triangle", title: tr("离线文件不可用，请检查存储位置后重试"))
                }.parkScroll()
            } else if images != nil || group.attachments != nil {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: size.isAccessibilitySize ? 152 : 96), spacing: 8)], spacing: 8) {
                        ForEach(0..<group.count, id: \.self) { index in
                            let saved = group.saved.contains(index)
                            let selected = group.selection.contains(index)
                            Button {
                                if selected { group.selection.remove(index) } else { group.selection.insert(index) }
                            } label: {
                                OfflinePhotoThumb(session: session, group: group, index: index, images: images)
                                    .overlay(alignment: .topTrailing) {
                                        Image(systemName: saved ? "checkmark.seal.fill" : selected ? "checkmark.circle.fill" : "circle")
                                            .font(.title3).foregroundStyle(.white).padding(5)
                                            .background(selected || saved ? Color.accentColor : .black.opacity(0.45), in: Circle()).padding(5)
                                    }.overlay(alignment: .bottomLeading) {
                                        Text(String(index+1)).font(.caption.bold()).foregroundStyle(.white).padding(5)
                                            .background(.black.opacity(0.6), in: Capsule()).padding(5)
                                    }
                            }.buttonStyle(.plain).disabled(saved).accessibilityIdentifier("photo-page-" + String(index))
                             .accessibilityLabel(tr("第 {value0} 页").replacingOccurrences(of: "{value0}", with: String(index+1)))
                             .accessibilityAddTraits(selected ? [.isSelected] : [])
                        }
                    }.padding(ParkGap.page)
                }
            } else { ProgressView().frame(maxHeight: .infinity) }
        }.nextCanvas().task {
            if group.attachments == nil {
                do { images = try await offlinePages(session, group.id) }
                catch { if !Task.isCancelled { failed = true } }
            }
        }
    }
}

@MainActor private struct OfflinePhotoThumb: View {
    let session: ProgressSession
    let group: OfflinePhotoGroup
    let index: Int
    let images: ChapterImages?
    @Environment(\.blurCovers) private var blur
    @State private var pixels: CGImage?
    var body: some View {
        Color.secondary.opacity(0.1).aspectRatio(0.78, contentMode: .fit).overlay {
            if let pixels { Image(decorative: pixels, scale: 1).resizable().scaledToFill().blur(radius: blur ? 14 : 0) }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.clipShape(RoundedRectangle(cornerRadius: 13)).task {
            let cache = ParkArtwork.shared
            let key = ParkImageKey(session: session.artworkID, source: group.id.source,
                address: "offline:" + String(reflecting: [group.id.workId, group.id.chapterId, String(index)]),
                size: 320, revision: cache.revision(for: group.id.source))
            pixels = try? await cache.image(for: key) {
                let file = try await LocalPhoto.load(index, group: group, images: images, session: session)
                return try await Task.detached(priority: .utility) {
                    try withExtendedLifetime(file) { try thumbnail(at: file.url, maxSize: 320) }
                }.value
            }
        }.onDisappear { pixels = nil }
    }
}
#endif
