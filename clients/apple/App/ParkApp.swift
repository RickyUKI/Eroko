import SwiftUI
import UniformTypeIdentifiers
import ParkCore
import ImageIO
import LocalAuthentication
import UIKit

private struct PrivacyObscuredKey: EnvironmentKey { static let defaultValue = false }
private struct CoverBlurKey: EnvironmentKey { static let defaultValue = false }
private struct DataSavingModeKey: EnvironmentKey { static let defaultValue = DataSavingMode.off }
private struct WindowSceneIdentifierKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    var windowSceneIdentifier: String? {
        get { self[WindowSceneIdentifierKey.self] }
        set { self[WindowSceneIdentifierKey.self] = newValue }
    }
    var dataSavingMode: DataSavingMode {
        get { self[DataSavingModeKey.self] }
        set { self[DataSavingModeKey.self] = newValue }
    }
    var blurCovers: Bool {
        get { self[CoverBlurKey.self] }
        set { self[CoverBlurKey.self] = newValue }
    }
    var privacyObscured: Bool {
        get { self[PrivacyObscuredKey.self] }
        set { self[PrivacyObscuredKey.self] = newValue }
    }
}

@main
@MainActor
struct ErokoApp: App {
    @UIApplicationDelegateAdaptor(ParkAppDelegate.self) private var delegate
    @State private var access = LibraryAccess()
    @State private var downloads = DownloadQueue()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ProtectedWindow(access: access).environment(downloads).environment(downloads.recordings)
                .preferredColorScheme(access.colorScheme)
        }
            .onChange(of: phase) { _, value in downloads.transition(value) }
            .onChange(of: phase) { _, value in access.transition(value) }
    }
}

@MainActor @Observable final class LibraryAccess {
    let appUpdates = AppUpdateModel()
    private(set) var privacy: LibraryPrivacy?
    private var protection = LibraryLockState()
    var locked: Bool { protection.locked }
    private(set) var failed = false
    private(set) var busy = false
    private var authentication: LAContext?
    @ObservationIgnored private var writeTail: Task<Void, Never>?
    @ObservationIgnored private var activeOperations = 0
    @ObservationIgnored private var translations: [String: String] = [:]

    private func enqueueOperation(_ work: @escaping @MainActor () async -> Void) async {
        let previous = writeTail
        activeOperations += 1
        busy = true
        let next = Task { @MainActor in
            await previous?.value
            defer {
                self.activeOperations -= 1
                self.busy = self.activeOperations > 0
            }
            await work()
        }
        writeTail = next
        await next.value
    }
    private var copy = try? CopyCatalog(locale: Locale.preferredLanguages.first ?? "en", pluginJson: nil) {
        didSet { translations.removeAll(keepingCapacity: true) }
    }
    func tr(_ key: String) -> String {
        let catalog = copy // Observe language changes even on translation cache hits.
        if let hit = translations[key] { return hit }
        let text = (catalog?.text(key: key, params: [:]) ?? key)
            .replacingOccurrences(of: "HentaiPark", with: "Eroko")
        // Avoid retaining unknown runtime text or a growing list of dynamic keys.
        if text != key && translations.count < 4096 { translations[key] = text }
        return text
    }
    var locale: String { copy?.locale() ?? "en" }
    var colorScheme: ColorScheme? {
        switch privacy?.themeMode { case 1: return .light; case 2: return .dark; default: return nil }
    }

    func load(confirmAge: Bool = false, afterRestore: Bool = false) async {
        if !afterRestore && !confirmAge && (busy || privacy != nil) { return }
        await enqueueOperation {
            guard self.privacy == nil || confirmAge || afterRestore else { return }
            self.failed = false
            do {
                let session = try await ProgressSession.openApplicationLibrary()
                let settings: LibraryPrivacy
                do {
                    if confirmAge { try await session.confirmAge() }
                    settings = try await session.privacySettings()
                } catch { await session.close(); throw error }
                await session.close()
                try Task.checkCancellation()
                let language = settings.language.flatMap { $0.isEmpty || $0 == "system" ? nil : $0 }
                self.copy = try CopyCatalog(locale: language ?? Locale.preferredLanguages.first ?? "en", pluginJson: nil)
                self.protection.load(enabled: settings.appLock == true)
                self.privacy = settings
                await SubscriptionScheduler.shared.schedule(hours: settings.subscriptionHours)
            } catch {
                if !Task.isCancelled {
                    if afterRestore { self.privacy = nil }
                    self.failed = true
                }
            }
        }
    }

    func transition(_ phase: ScenePhase) {
        if phase == .active {
            guard privacy?.appLock == true else { return }
            protection.resume(at: ProcessInfo.processInfo.systemUptime, grace: privacy?.appLockAfter ?? 0)
        } else {
            if phase != .background { return }
            if privacy?.appLock == true { protection.leave(at: ProcessInfo.processInfo.systemUptime) }
            authentication?.invalidate()
            authentication = nil
        }
    }

    func setIncognito(_ enabled: Bool) async {
        await enqueueOperation {
            guard self.privacy?.adultConfirmed == true, !self.locked else { return }
            self.failed = false
            do {
                let session = try await ProgressSession.openApplicationLibrary()
                do {
                    try await session.setIncognito(enabled)
                    self.privacy = try await session.privacySettings()
                } catch { await session.close(); throw error }
                await session.close()
            } catch { self.failed = true }
        }
    }

    func updatePrivacy(_ name: String, enabled: Bool) async {
        guard name != "appLock", name != "secureScreen" else { return }
        await savePrivacy { session in
            try await session.setPrivacyPreference(name, enabled: enabled)
        }
    }

    func updateScreenPrivacy(_ mode: ScreenPrivacyMode) async {
        await enqueueOperation {
            guard let current = self.privacy, current.screenPrivacy != mode, !self.locked else { return }
            let changesLock = (current.screenPrivacy == .locked) != (mode == .locked)
            let reason = mode == .locked ? "验证身份以开启应用锁" : "验证身份以关闭应用锁"
            await self.performPrivacySave(authenticationReason: changesLock ? reason : nil) { session in
                try await session.setScreenPrivacy(mode, from: current)
            }
        }
    }

    private func savePrivacy(authenticationReason: String? = nil,
                             _ save: @escaping @MainActor (ProgressSession) async throws -> Void) async {
        await enqueueOperation {
            await self.performPrivacySave(authenticationReason: authenticationReason, save)
        }
    }

    private func performPrivacySave(authenticationReason: String? = nil,
                                    _ save: (ProgressSession) async throws -> Void) async {
        failed = false
        do {
            if let authenticationReason {
                guard try await authenticateOwner(reason: authenticationReason) else { failed = true; return }
            }
            let session = try await ProgressSession.openApplicationLibrary()
            do {
                try await save(session)
                privacy = try await session.privacySettings()
            } catch {
                // Re-read both flags in case only the first write succeeded.
                if authenticationReason != nil { privacy = try? await session.privacySettings() }
                await session.close()
                throw error
            }
            await session.close()
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            return
        } catch { failed = true }
    }

    func updatePreference(_ name: String, json: String) async {
        await enqueueOperation {
            self.failed = false
            do {
                let session = try await ProgressSession.openApplicationLibrary()
                do {
                    try await session.setPreference(name, json: json)
                    let settings = try await session.privacySettings()
                    if name == "language" {
                        let language = settings.language.flatMap { $0.isEmpty || $0 == "system" ? nil : $0 }
                        self.copy = try CopyCatalog(locale: language ?? Locale.preferredLanguages.first ?? "en", pluginJson: nil)
                    }
                    self.privacy = settings
                } catch { await session.close(); throw error }
                await session.close()
            } catch { self.failed = true }
        }
    }

    func finishOnboarding(categories: Set<String>, secureScreen: Bool, blurCovers: Bool) async {
        await enqueueOperation {
            self.failed = false
            do {
                let session = try await ProgressSession.openApplicationLibrary()
                do {
                    try await session.completeOnboarding(categories: categories.sorted(), secureScreen: secureScreen, blurCovers: blurCovers)
                    self.privacy = try await session.privacySettings()
                } catch { await session.close(); throw error }
                await session.close()
            } catch { self.failed = true }
        }
    }
    private func authenticateOwner(reason: String) async throws -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        authentication = context
        defer { if authentication === context { authentication = nil } }
        let accepted = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: tr(reason))
        guard authentication === context, !Task.isCancelled else { throw LAError(.appCancel) }
        return accepted
    }

    func unlockWhenActive() async {
        guard !busy, locked, protection.takeAutomaticPrompt() else { return }
        await unlock()
    }

    func unlock() async {
        guard locked, !busy else { return }
        failed = false
        busy = true
        defer { busy = false }
        do {
            if try await authenticateOwner(reason: "验证身份以解锁 Eroko") { protection.authenticated() }
            else { failed = true }
        } catch let error as LAError where error.code == .userCancel || error.code == .systemCancel || error.code == .appCancel {
            return
        } catch { failed = true }
    }
}

@MainActor private struct ProtectedWindow: View {
    let access: LibraryAccess
    @Environment(DownloadQueue.self) private var downloads
    @State private var windowID = UUID()
    @State private var group = 0
    @State private var tabDestinations: [Int: LibraryDestination] = [:]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    private var inactive: Bool { phase != .active }
    @State private var captured = false
    @State private var sceneIdentifier: String?
    private func tryAutomaticUnlock() {
        guard phase == .active else { return }
        Task { await access.unlockWhenActive() }
    }

    private var privacyShield: some View {
        VStack(spacing: 12) {
            Image(systemName: "eye.slash.fill").font(.largeTitle).accessibilityHidden(true)
            Text(access.tr("内容已隐藏")).font(.headline)
        }.parkFoldSafePane().background(.background)
    }

    var body: some View {
        Group {
            if let settings = access.privacy {
                if settings.adultConfirmed != true {
                    AppleOnboardingPanel(access: access, confirmingAge: true)
                } else if access.locked {
                    VStack {
                        Image(systemName: "lock.fill").font(.largeTitle).padding(22).parkGlass()
                        Text(access.tr("HentaiPark 已锁定")).font(.title2.bold()).padding()
                        if access.busy { ProgressView() }
                        if access.failed {
                            Text(access.tr("身份验证未通过，请重试")).font(.callout).foregroundStyle(.secondary)
                        }
                        Button(access.tr(access.failed ? "重试" : "解锁")) { Task { await access.unlock() } }.parkPrimary().disabled(access.busy)
                    }
                    .parkFoldSafePane()
                    .onAppear { tryAutomaticUnlock() }
                    .onChange(of: phase) { tryAutomaticUnlock() }
                    .onChange(of: access.busy) { tryAutomaticUnlock() }
                } else if settings.onboarded != true {
                    let obscured = (inactive || captured) && settings.screenPrivacy != .off
                    AppleOnboardingPanel(access: access)
                        .opacity(obscured ? 0 : 1).accessibilityHidden(obscured).allowsHitTesting(!obscured)
                        .overlay { if obscured { privacyShield } }
                } else {
                    let hide = (inactive || captured) && settings.screenPrivacy != .off
                    LibraryWindow(access: access, group: $group, tabDestinations: $tabDestinations)
                        .parkToastHost(onTabRoot: tabDestinations[group] == nil)
                        .environment(\.blurCovers, settings.blurCovers == true)
                        .environment(\.autoTranslateContent, settings.autoTranslateContent == true)
                        .environment(\.dataSavingMode, settings.savingMode)
                        .environment(\.privacyObscured,hide)
                        .opacity(hide ? 0 : 1).accessibilityHidden(hide).allowsHitTesting(!hide)
                        .overlay { if hide { privacyShield } }
                }
            } else if access.failed {
                ParkEmptyState(icon: "exclamationmark.triangle", title: access.tr("加载失败"),
                               actionTitle: access.tr("重试"), action: { Task { await access.load() } })
            } else { ProgressView() }
        }
        .menuStyle(ParkMenuStyle())
        .tint(NextTheme.controlTint(scheme, seed: access.privacy?.seedColor))
        .environment(\.parkActionFill, NextTheme.controlTint(.light, seed: access.privacy?.seedColor))
        .environment(\.parkSwitchTint, access.privacy?.seedColor.map { NextTheme.controlTint(.light, seed: $0) } ?? .green)
        .environment(\.windowSceneIdentifier, sceneIdentifier)
        .background(ScreenCapture(captured: $captured, sceneIdentifier: $sceneIdentifier)
            .allowsHitTesting(false).accessibilityHidden(true))
        .onAppear {
            if access.privacy?.adultConfirmed == true { downloads.attach(windowID) }
            Task { await access.load() }
        }
        .onChange(of: access.privacy?.incognito) {
            HomePreviewCache.clearAll()
            ParkArtwork.shared.reset()
        }
        .onChange(of: access.privacy?.adultConfirmed) { _, confirmed in
            if confirmed == true { downloads.attach(windowID) } else { downloads.detach(windowID) }
        }
        .onDisappear { downloads.detach(windowID) }
    }
}

private struct ScreenCapture: UIViewRepresentable {
    @Binding var captured: Bool
    @Binding var sceneIdentifier: String?
    final class ScreenView: UIView {
        var changed: ((Bool, String?) -> Void)?
        func observeScene() {
            registerForTraitChanges([UITraitSceneCaptureState.self]) { (view: ScreenView, _: UITraitCollection) in
                view.refresh()
            }
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            refresh()
        }
        private func refresh() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                let scene = self.window?.windowScene?.session.persistentIdentifier
                self.changed?(self.traitCollection.sceneCaptureState != .inactive, scene)
            }
        }
    }
    func makeUIView(context: Context) -> ScreenView {
        let view = ScreenView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.changed = { captured = $0; sceneIdentifier = $1 }
        view.observeScene()
        return view
    }
    func updateUIView(_ view: ScreenView, context: Context) { view.changed = { captured = $0; sceneIdentifier = $1 } }
}
