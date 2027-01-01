import SwiftUI
import Observation
import UniformTypeIdentifiers
import ParkCore
import ImageIO
import LocalAuthentication
import UIKit

struct AppleCategoryOption: Identifiable {
    let id: String
    let label: String

    var symbol: String {
        switch id {
        case "feed": return "newspaper.fill"
        case "doujin": return "book.closed.fill"
        case "anime": return "film.fill"
        case "aiDrama": return "tv.fill"
        case "jav": return "video.fill"
        case "adult": return "play.rectangle.fill"
        case "shortvideo": return "rectangle.portrait.on.rectangle.portrait.fill"
        case "recording": return "record.circle.fill"
        case "gallery": return "photo.on.rectangle.angled"
        case "illustration": return "paintpalette.fill"
        case "game": return "gamecontroller.fill"
        case "onlineGame": return "globe"
        case "other": return "person.2.fill"
        case "live": return "dot.radiowaves.left.and.right"
        case "novel": return "book.fill"
        case "tavern": return "bubble.left.and.bubble.right.fill"
        default: return "headphones"
        }
    }
    private var palette: (fill: Color, symbol: Color) {
        switch id {
        case "gallery", "adult", "tavern": return (ParkTone.rose, ParkTone.Symbol.rose)
        case "doujin", "novel", "game": return (ParkTone.ocean, ParkTone.Symbol.ocean)
        case "feed", "recording", "jav": return (ParkTone.tangerine, ParkTone.Symbol.tangerine)
        case "asmr", "live", "onlineGame", "other": return (ParkTone.mint, ParkTone.Symbol.mint)
        default: return (ParkTone.iris, ParkTone.Symbol.iris)
        }
    }
    var tint: Color { palette.fill }
    var symbolTint: Color { palette.symbol }
}

let appleCategoryOptions: [AppleCategoryOption] = [
    AppleCategoryOption(id: "feed", label: "吃瓜"), AppleCategoryOption(id: "doujin", label: "本子"),
    AppleCategoryOption(id: "anime", label: "里番"), AppleCategoryOption(id: "aiDrama", label: "AI短剧"),
    AppleCategoryOption(id: "jav", label: "JAV"), AppleCategoryOption(id: "adult", label: "成人视频"),
    AppleCategoryOption(id: "shortvideo", label: "短视频"), AppleCategoryOption(id: "recording", label: "录播"),
    AppleCategoryOption(id: "gallery", label: "三次元美图"), AppleCategoryOption(id: "illustration", label: "二次元美图"),
    AppleCategoryOption(id: "game", label: "游戏资源"), AppleCategoryOption(id: "onlineGame", label: "在线游戏"),
    AppleCategoryOption(id: "other", label: "创作社区"), AppleCategoryOption(id: "live", label: "直播"),
    AppleCategoryOption(id: "novel", label: "小说"), AppleCategoryOption(id: "tavern", label: "酒馆"),
    AppleCategoryOption(id: "asmr", label: "音声")
]

extension Notification.Name {
    static let parkComicImageOptions = Notification.Name("park.comic.image-options.changed")
}
@MainActor private struct AppleReaderImageSettings:View {
    let session:ProgressSession
    let tr:(String)->String
    @State private var concurrency=6
    @State private var preload=4
    @State private var clean=false
    @State private var confirm=false
    @State private var busy=false
    @State private var ready=false
    @State private var failed=false
    @State private var retry=0
    private enum Change {case concurrency(Int),preload(Int),deleteRead(Bool)}
    private func save(_ change:Change) {
        guard ready,!busy else{return}
        busy=true
        Task {
            defer {busy=false}
            do{
                switch change {
                case .concurrency(let n):try await session.setReaderImageConcurrency(n);concurrency=n
                case .preload(let n):try await session.setReaderPreloadPages(n);preload=n
                case .deleteRead(let b):try await session.setDeleteAfterRead(b);clean=b
                }
                failed=false
                NotificationCenter.default.post(name:.parkComicImageOptions,object:nil)
            }catch{failed=true}
        }
    }
    var body:some View {
        Section {
            ParkCountPicker(title: tr("每个站点的图片并发数"), value: concurrency, range: 2...12) {
                save(.concurrency($0))
            }.disabled(busy || !ready).accessibilityIdentifier("reader-image-concurrency")
            ParkCountPicker(title: tr("预加载页数"), value: preload, range: 0...10) {
                save(.preload($0))
            }.disabled(busy || !ready).accessibilityIdentifier("reader-preload")
            Toggle(tr("读完后删除"),isOn:Binding(get:{clean},set:{value in
                if value {confirm=true} else{save(.deleteRead(false))}
            })).disabled(busy || !ready)
            if failed {Button(tr("重试")){retry += 1}}
        } footer: {
            Text(tr("章节被标记为已读后删除它的下载（本地导入的作品除外）"))
        }.confirmationDialog(tr("读完后删除"),isPresented:$confirm,titleVisibility:.visible) {
            Button(tr("读完后删除"),role:.destructive){save(.deleteRead(true))}
            Button(tr("取消"),role:.cancel){}
        }message:{Text(tr("章节被标记为已读后删除它的下载（本地导入的作品除外）"))}
        .onReceive(NotificationCenter.default.publisher(for:.parkComicImageOptions)){_ in retry += 1}
        .task(id:retry){
            do{let opt=try await session.readerImageOptions();try Task.checkCancellation()
                concurrency=opt.concurrency;preload=opt.preload;clean=opt.deleteAfterRead;ready=true;failed=false
            }catch{if !Task.isCancelled{failed=true}}
        }
    }
}

@MainActor private struct AppleStorageSettings: View {
    private enum CacheKind: String, CaseIterable, Identifiable {
        case home, media
        var id: String { rawValue }
        var title: String { self == .home ? "主页数据缓存" : "媒体缓存" }
        var question: String { self == .home ? "清除主页数据缓存？" : "清除媒体缓存？" }
    }
    private enum Usage: Equatable {
        case measuring, bytes(UInt64), failed
    }

    let session: ProgressSession
    let tr: (String) -> String
    @Environment(DownloadQueue.self) private var downloads
    @Environment(\.scenePhase) private var scene
    @State private var usage: [CacheKind: Usage] = [:]
    @State private var measureID = 0
    @State private var pendingCache: CacheKind?
    @State private var clearing: CacheKind?
    @State private var confirming = false
    @State private var choosingSite = false
    @State private var sites: [ProgressSession.ManagedSite] = []
    @State private var chosen = ""
    @State private var siteQuery = ""
    @State private var busy = false
    @State private var feedback = ""

    private func measure(_ kind: CacheKind) async -> Usage {
        do {
            let files = try await session.cacheBytes(home: kind == .home)
            guard kind == .home else { return .bytes(files) }
            let previews = await Task.detached(priority: .utility) { HomePreviewCache.storedBytes() }.value
            return .bytes(files + previews)
        } catch { return .failed }
    }

    private func size(_ bytes: UInt64) -> String {
        bytes == 0 ? "0 B" : ParkAspect.formatBytes(bytes)
    }

    private func clear(_ kind: CacheKind) {
        guard !busy, case .bytes(let before) = usage[kind], before > 0 else { return }
        clearing = kind
        perform {
            defer { clearing = nil }
            do {
                try await session.clearCache(home: kind == .home)
                if kind == .home { HomePreviewCache.clearAll() } else { ParkArtwork.shared.reset() }
            } catch {
                usage[kind] = await measure(kind)
                return tr("清除缓存失败，请重试")
            }
            let remaining = await measure(kind)
            usage[kind] = remaining
            guard case .bytes(let after) = remaining, after < before else { return tr("缓存已清除") }
            return tr("已清除 {value0} 缓存").replacingOccurrences(of: "{value0}", with: size(before - after))
        }
    }

    private func cacheRow(_ kind: CacheKind) -> some View {
        let amount = usage[kind] ?? .measuring
        return Button {
            if amount == .failed { measureID &+= 1 }
            else { pendingCache = kind }
        } label: {
            LabeledContent {
                if clearing == kind || amount == .measuring {
                    ProgressView().controlSize(.small).accessibilityLabel(tr("计算中…"))
                } else if case .bytes(let bytes) = amount {
                    HStack {
                        Text(verbatim: size(bytes)).monospacedDigit().foregroundStyle(.secondary)
                        if bytes > 0 { Image(systemName: "trash").font(.body).foregroundStyle(.secondary).accessibilityLabel(tr("清除")) }
                    }
                } else {
                    Text(tr("无法计算，点按重试")).multilineTextAlignment(.trailing)
                }
            } label: {
                Label(tr(kind.title), systemImage: kind == .home ? "house" : "photo")
            }.contentShape(Rectangle())
        }.parkNeutralRow().disabled(amount == .measuring || amount == .bytes(0))
            .accessibilityIdentifier("storage-cache-" + kind.rawValue)
    }

    private func perform(_ operation: @escaping () async throws -> String) {
        guard !busy else { return }
        busy = true
        feedback = ""
        Task {
            defer { busy = false }
            do { feedback = try await operation() }
            catch { feedback = tr("保存失败，请重试") }
        }
    }

    private var sitePicker: some View {
        let term = siteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = term.isEmpty ? sites : sites.filter {
            $0.name.localizedStandardContains(term) || $0.id.localizedStandardContains(term)
        }
        let target = visible.first { $0.id == chosen }
        return VStack(spacing: 8) {
            ParkTitleBar(backTitle: tr("取消"), title: tr("清除哪个站点的 Cookie？"), back: { choosingSite = false })
            ParkSearchField(title: tr("搜索"), text: $siteQuery, clearTitle: tr("清空"), submit: {})
                .padding(.horizontal, ParkGap.page)
            List {
                if visible.isEmpty { Text(tr("没有匹配的记录")).foregroundStyle(.secondary) }
                ForEach(visible) { site in
                    Button { chosen = site.id } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: site.name)
                                Text(verbatim: site.id).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: chosen == site.id ? "checkmark.circle.fill" : "circle")
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).parkListRow(.large).accessibilityAddTraits(chosen == site.id ? [.isSelected] : [])
                }
            }.parkInsetList().scrollDismissesKeyboard(.interactively)
            Button(role: .destructive) {
                guard let target, let library = InstalledSources.library else { return }
                choosingSite = false
                perform {
                    try await session.clearCookies(library, source: target.id)
                    return tr("已清除 {value0} 的 Cookie").replacingOccurrences(of: "{value0}", with: target.name)
                }
            } label: {
                Text(tr("清除") + (target.map { " · " + $0.name } ?? "")).frame(maxWidth: .infinity)
            }.parkPrimary(tint: .red).disabled(target == nil).padding(.horizontal, ParkGap.page).padding(.bottom, 8)
        }.nextCanvas()
    }

    var body: some View {
        Section {
            ForEach(CacheKind.allCases) { kind in cacheRow(kind) }
            Button(role: .destructive) { confirming = true } label: {
                Label(tr("删除已读章节的下载"), systemImage: "trash")
            }.parkDestructiveRow()
                .alert(tr("删除已读章节的下载"), isPresented: $confirming) {
                    Button(tr("取消"), role: .cancel) {}
                    Button(tr("删除"), role: .destructive) {
                        perform {
                            let count = try await downloads.removeRead(fallback: session)
                            return tr("已删除 {value0} 个章节").replacingOccurrences(of: "{value0}", with: String(count))
                        }
                    }
                } message: { Text(tr("只删除标记为已读的漫画章节，本地导入不受影响")) }
            Button {
                perform {
                    guard let library = InstalledSources.library else { throw SiteReadError.malformed }
                    sites = try await session.managedSites(library)
                    chosen = ""
                    siteQuery = ""
                    choosingSite = true
                    return ""
                }
            } label: {
                Label(tr("清除某个站点的 Cookie"), systemImage: "globe")
            }.parkSettingsDisclosure()
            .sheet(isPresented: $choosingSite) {
                sitePicker
            }
            if !feedback.isEmpty { Text(feedback) }
        }.disabled(busy)
        .alert(tr(pendingCache?.question ?? "清除"), isPresented: Binding(
            get: { pendingCache != nil }, set: { if !$0 { pendingCache = nil } }
        ), presenting: pendingCache) { kind in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("清除"), role: .destructive) { clear(kind) }
        } message: { kind in
            if case .bytes(let bytes) = usage[kind] {
                Text(tr("将清除约 {value0} 的缓存，不影响下载、收藏和登录状态。")
                    .replacingOccurrences(of: "{value0}", with: size(bytes)))
            }
        }
        .onChange(of: scene) { _, phase in
            if phase == .active && !busy && pendingCache == nil { measureID &+= 1 }
        }
        .task(id: measureID) {
            usage.removeAll()
            for kind in CacheKind.allCases {
                let value = await measure(kind)
                guard !Task.isCancelled else { return }
                usage[kind] = value
            }
        }
    }
}

struct AppleSettingsForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form(content: content)
            .formStyle(.grouped)
            .environment(\.defaultMinListRowHeight, ParkListRowSize.compact.rawValue)
            .toggleStyle(ParkSwitchStyle())
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: 760).frame(maxWidth: .infinity)
            .nextCanvas()
    }
}

/// Navigation text is ephemeral. Proxy fields, passphrases and other user
/// input never become search tokens or persisted navigation state.
@Observable @MainActor private final class PreferenceSearch {
    var overview = ""
    var interests = ""

    func matches(_ text: String, labels: [String], translate: (String) -> String) -> Bool {
        let terms = text.split(whereSeparator: { $0.isWhitespace })
        guard !terms.isEmpty else { return true }
        let translated = labels.map(translate)
        return terms.allSatisfy { term in
            translated.contains { $0.localizedStandardContains(String(term)) }
        }
    }
}

/// Store only the validated device preference. Keep the unsaved URL and the
/// endpoint's path out of settings search, row summaries and diagnostics.
@MainActor private struct SiteDohSettings: View {
    let access: LibraryAccess
    @AppStorage("siteDoh") private var savedEndpoint = ""
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        Button {
            draft = savedEndpoint
            editing = true
        } label: {
            LabeledContent(access.tr("自定义 DoH")) {
                Text(URL(string: savedEndpoint)?.host ?? access.tr("关闭"))
                    .privacySensitive().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.parkSettingsDisclosure()
        .accessibilityIdentifier("network-doh")
        .sheet(isPresented: $editing) {
            editor.onDisappear { draft = "" }
        }
    }

    private var editor: some View {
        let endpoint = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = validSiteDoh(endpoint: endpoint)
        return ErokoSheet(title: access.tr("自定义 DoH"), closeTitle: access.tr("取消"), close: { editing = false }) {
            Button(access.tr("保存")) {
                guard configureSiteDoh(endpoint: endpoint) else { return }
                savedEndpoint = endpoint
                editing = false
            }.disabled(!valid || endpoint == savedEndpoint)
        } content: {
            AppleSettingsForm {
                Section {
                    TextField("https://1.1.1.1/dns-query", text: $draft)
                        .accessibilityIdentifier("doh-address")
                        .accessibilityLabel(access.tr("自定义 DoH"))
                        .privacySensitive().autocorrectionDisabled()
                        .textInputAutocapitalization(.never).keyboardType(.URL)
                    if !valid {
                        Text(access.tr("请输入有效的公网 HTTPS DoH 地址"))
                            .font(.footnote).foregroundStyle(.red)
                    }
                } footer: {
                    Text(access.tr("优先通过此服务解析站点和媒体域名，失败时不回退。留空恢复默认。"))
                }
            }
        }
        .parkCompactSheet()
    }
}

@MainActor private struct AppUpdateSection: View {
    let access: LibraryAccess
    @State private var requested = false
    private var updates: AppUpdateModel { access.appUpdates }
    private var failed: Bool { updates.status == .failed || updates.status == .invalid }

    var body: some View {
        Section(access.tr("软件更新")) {
            Button { requested = true } label: {
                if updates.status == .checking {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(access.tr("正在检查软件更新…"))
                    }
                } else {
                    Label(access.tr(failed ? "重试" : "检查软件更新"), systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .parkNeutralRow()
            .accessibilityIdentifier("app-update-check")
            .disabled(updates.status == .checking || updates.download.isDownloading)
            .task(id: requested) {
                guard requested else { return }
                await updates.check(automatic: false, proxy: access.privacy?.proxy)
                requested = false
            }
            Toggle(access.tr("启动时检查软件更新"), isOn: Binding(
                get: { access.privacy?.autoAppUpdates == true },
                set: { value in Task { await access.updatePrivacy("autoAppUpdates", enabled: value) } }
            ))
            .accessibilityIdentifier("app-update-automatic")
            if updates.status == .current {
                Label {
                    Text(access.tr("软件已是最新版本")).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            } else if failed {
                Label {
                    Text(access.tr(updates.status == .invalid ? "软件版本信息无效" : "无法检查软件更新，请检查网络后重试"))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            if updates.available == nil {
                releaseLink(AppRelease.latestPage)
            }
        }
        if let release = updates.available {
            Section {
                Label(access.tr("发现软件新版本") + " · " + release.version, systemImage: "arrow.down.circle.fill")
                    .font(.headline)
                let notes = release.notes(locale: access.locale)
                if !notes.isEmpty {
                    DisclosureGroup(access.tr("更新说明")) {
                        Text(verbatim: notes).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if release.supportsIOS(ProcessInfo.processInfo.operatingSystemVersion) {
                    AppUpdateActions(access: access, release: release)
                        .id(release.downloadURL)
                }
                releaseLink(release.releasePage)
            } footer: {
                if release.supportsIOS(ProcessInfo.processInfo.operatingSystemVersion) {
                    if AppUpdateHost.liveContainerURL == nil {
                        Text(access.tr("升级前请备份书库。下载后需自行签名安装。"))
                    }
                } else {
                    Text(access.tr("需要 iOS 或 iPadOS {version} 或更高版本")
                        .replacingOccurrences(of: "{version}", with: release.minimumOS))
                }
            }
        }
    }

    private func releaseLink(_ url: URL) -> some View {
        Link(destination: url) {
            Label(access.tr("官方发布页"), systemImage: "arrow.up.right.square")
        }.parkSettingsLink()
    }
}

@MainActor private struct AppUpdateActions: View {
    let access: LibraryAccess
    let release: AppRelease
    @Environment(\.openURL) private var openURL
    @State private var confirmHandoff = false
    @State private var openedHost: Bool?
    private var download: AppUpdateDownload { access.appUpdates.download }

    var body: some View {
        if let host = AppUpdateHost.liveContainerURL, openedHost != false, case .idle = download.state {
            Button {
                confirmHandoff = true
            } label: {
                Label(access.tr("通过 LiveContainer 更新"), systemImage: "shippingbox")
            }
            .parkNeutralRow()
            .accessibilityIdentifier("app-update-livecontainer")
            .disabled(access.appUpdates.status == .checking)
            .alert(access.tr("通过 LiveContainer 更新"), isPresented: $confirmHandoff) {
                Button(access.tr("复制链接并打开 LiveContainer")) {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: release.downloadURL.absoluteString]],
                                                  options: [.localOnly: true])
                    openURL(host) { accepted in openedHost = accepted }
                }
                .accessibilityIdentifier("app-update-livecontainer-open")
                Button(access.tr("取消"), role: .cancel) {}
            } message: {
                Text(access.tr("在 LiveContainer 中点「+」，选择从网址安装，粘贴链接后选择替换原来的 Eroko。升级前请先备份书库。"))
            }
            if openedHost == true {
                Label(access.tr("已复制 IPA 链接"), systemImage: "doc.on.clipboard")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        } else {
            if openedHost == false {
                Label(access.tr("已复制 IPA 链接，请手动打开 LiveContainer。"), systemImage: "doc.on.clipboard")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            downloadActions
        }
    }

    @ViewBuilder private var downloadActions: some View {
        switch download.state {
        case .downloading(let received):
            VStack(alignment: .leading, spacing: 8) {
                Text(access.tr("正在下载并校验安装包…"))
                ProgressView(value: Double(received), total: Double(release.size))
                Text(verbatim: formatSize(received) + " / " + formatSize(release.size))
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Button { download.cancel() } label: {
                Label(access.tr("取消下载"), systemImage: "xmark.circle")
            }
            .parkNeutralRow()
            .accessibilityIdentifier("app-update-cancel")
        case .ready(let file):
            Label {
                Text(access.tr("已下载并校验"))
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            FileShareButton(url: file.url, label: access.tr("保存或分享 IPA"))
                .parkNeutralRow().parkListRow()
                .accessibilityIdentifier("app-update-share")
        case .idle:
            downloadButton(access.tr("下载 IPA") + " · " + formatSize(release.size))
        case .invalid, .failed:
            Label {
                if case .invalid = download.state {
                    Text(access.tr("安装包校验失败，请重新下载"))
                } else {
                    Text(access.tr("下载失败，请检查网络或存储空间后重试"))
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            downloadButton(access.tr("重新下载"))
        }
    }

    private func downloadButton(_ label: String) -> some View {
        Button { download.start(release, proxy: access.privacy?.proxy) } label: {
            Label(label, systemImage: "arrow.down.to.line")
        }
        .parkNeutralRow()
        .accessibilityIdentifier("app-update-download")
        .disabled(access.appUpdates.status == .checking)
    }

    private func formatSize(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

@MainActor struct ScreenPrivacyPicker: View {
    let access: LibraryAccess

    var body: some View {
        Picker(selection: Binding(
            get: { access.privacy?.screenPrivacy ?? .off },
            set: { value in Task { await access.updateScreenPrivacy(value) } }
        )) {
            Text(access.tr("关闭")).tag(ScreenPrivacyMode.off)
            Text(access.tr("仅隐藏内容")).tag(ScreenPrivacyMode.hidden)
            Text(access.tr("隐藏内容并锁定")).tag(ScreenPrivacyMode.locked)
        } label: {
            Text(access.tr("屏幕隐私保护")).fixedSize(horizontal: false, vertical: true)
        }
        .parkSettingPicker()
        .accessibilityIdentifier("screen-privacy-mode")
    }
}

@MainActor struct ScreenPrivacyHint: View {
    let access: LibraryAccess

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(access.tr("开启后，切换应用、录屏或镜像时会隐藏主界面。普通截图仍可用。"))
            Text(access.tr("锁定后需验证身份才能继续使用。"))
        }.font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor private struct SubscriptionPreferences: View {
    let access: LibraryAccess
    let session: ProgressSession?
    private var hours: Int { access.privacy?.subscriptionHours ?? 0 }
    private var enabled: Bool { access.privacy?.subscriptionNotifications == true }
    private var hidesTitles: Bool { access.privacy?.screenPrivacy != .off }
    private let scheduler = SubscriptionScheduler.shared
    @State private var requesting = false
    @State private var notice: String?

    var body: some View {
        Section {
            Picker(access.tr("自动检查订阅"), selection: Binding(get: { hours }, set: { value in
                Task {
                    await access.updatePreference("subscriptionUpdateHours", json: String(value))
                    if hours == value { await SubscriptionScheduler.shared.schedule(hours: value) }
                }
            })) {
                ForEach(Array(Set([0, 1, 3, 6, 12, 24, hours])).sorted(), id: \.self) { item in
                    Text(item == 0 ? access.tr("关闭") :
                        access.tr("每 {hours} 小时").replacingOccurrences(of: "{hours}", with: String(item))).tag(item)
                }
            }.parkSettingPicker().accessibilityIdentifier("subscription-interval")
            if scheduler.schedulingFailed { Text(access.tr("系统未安排后台刷新，仍可手动检查订阅。")) }
            Toggle(access.tr("订阅系统通知"), isOn: Binding(get: { enabled }, set: { value in
                notice = nil
                if value { requesting = true }
                else { Task { await access.updatePrivacy("subscriptionNotifications", enabled: false) } }
            }))
            .disabled(requesting || session == nil)
            .task(id: requesting) {
                guard requesting, let session else { return }
                defer { requesting = false }
                do {
                    guard try await SubscriptionNotifications.shared.requestPermission() else {
                        notice = "需要通知权限才能发送更新提醒"
                        return
                    }
                    try Task.checkCancellation()
                    await access.updatePrivacy("subscriptionNotifications", enabled: true)
                    if enabled { try await SubscriptionNotifications.shared.deliver(session) }
                } catch {
                    if !Task.isCancelled { notice = siteMessage(error) }
                }
            }
            if let notice { Text(access.tr(notice)).font(.footnote) }
            if enabled {
                Toggle(access.tr("通知中显示内容标题"), isOn: Binding(
                    get: { access.privacy?.showsSubscriptionTitles == true },
                    set: { value in
                        guard !hidesTitles else { return }
                        Task { await access.updatePrivacy("subscriptionNotificationPreview", enabled: value) }
                    }
                )).disabled(hidesTitles)
            }
        } header: {
            Text(access.tr("订阅与通知"))
        } footer: {
            if enabled && hidesTitles {
                Text(access.tr("开启屏幕隐私保护后，订阅通知会隐藏内容标题。"))
            }
        }
    }
}

@MainActor struct AppleSettingsPanel: View {
    let access: LibraryAccess
    let session: ProgressSession?
    let scheduledBackupFailed: Bool
    private let allCategories = Set(appleCategoryOptions.map { $0.id })
    private var categories: Set<String> {
        guard let saved = access.privacy?.homeCategories, !saved.isEmpty else { return allCategories }
        return Set(saved)
    }
    @State private var editProxy = false
    @State private var dictionaries = false
    @State private var searchTranslationSettings=false
    @State private var shortVideoSettings = false
    @State private var runtimeLog = false
    @State private var proxy = ""
    @State private var invalidProxy = false

    private enum Topic: String, CaseIterable, Identifiable {
        case appearance = "外观", privacy = "隐私与安全", interests = "首页兴趣"
        case reading = "阅读设置", language = "语言", network = "网络"
        case storage = "存储空间", about = "关于"
        var id: String { rawValue }
        var icon: (symbol: String, fill: Color) {
            switch self {
            case .appearance: return ("circle.lefthalf.filled", .gray)
            case .interests: return ("square.grid.2x2.fill", .orange)
            case .reading: return ("book.fill", .blue)
            case .language: return ("globe", .gray)
            case .privacy: return ("hand.raised.fill", .blue)
            case .network: return ("antenna.radiowaves.left.and.right", .green)
            case .storage: return ("externaldrive.fill", .gray)
            case .about: return ("info.circle", .gray)
            }
        }
    }

    @State private var search = PreferenceSearch()

    private func searchLabels(_ topic: Topic) -> [String] {
        let labels: [String] = switch topic {
        case .appearance: ["强调色", "主题", "跟随系统", "浅色", "深色", "发现页布局"]
            + DiscoveryLayout.allCases.map(\.label) + ParkAccent.choices.map(\.name)
        case .privacy: ["模糊封面", "屏幕隐私保护", "仅隐藏内容", "隐藏内容并锁定", "安全屏幕", "应用锁",
                        "离开多久后重新锁定", "订阅与通知设置", "自动检查订阅",
                        "订阅系统通知", "订阅通知", "通知显示预览", "通知中显示内容标题"]
        case .reading: ["短视频设置", "每个站点的图片并发数", "预加载页数", "读完后删除"]
        case .language: ["界面语言", "自动翻译可见内容", "内容翻译", "目标语言", "翻译包管理"]
        case .network: ["HTTP 代理", "自定义 DoH", "DNS", "省流量模式", "未设置（使用系统网络 / VPN）"]
        case .storage: ["备份与恢复", "创建备份", "自动备份", "媒体缓存", "主页数据缓存", "清除某个站点的 Cookie", "删除已读章节的下载"]
        case .interests: appleCategoryOptions.map(\.label)
        case .about: ["运行日志", "版本", "获取源代码", "开源许可证", "软件更新", "检查更新", "检查软件更新",
                      "启动时检查软件更新", "官方发布页",
                      AppUpdateHost.liveContainerURL == nil ? "下载 IPA" : "通过 LiveContainer 更新"]
        }
        return [topic.rawValue] + labels
    }

    private func detail(_ item: Topic) -> String? {
        if item == .about, let release = access.appUpdates.available {
            return access.tr("发现软件新版本") + " · " + release.version
        }
        // In search results, explain indirect hits such as DNS under Network.
        let terms = search.overview.split(whereSeparator: { $0.isWhitespace })
        guard !terms.isEmpty else { return nil }
        let title = access.tr(item.rawValue)
        let matches = searchLabels(item).dropFirst().map(access.tr).filter { label in
            terms.contains { !title.localizedStandardContains(String($0)) && label.localizedStandardContains(String($0)) }
        }
        return matches.isEmpty ? nil : matches.prefix(2).joined(separator: " · ")
    }

    @ViewBuilder private func group(_ items: [Topic]) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    NavigationLink {
                        settings(item)
                            .navigationTitle(access.tr(item.rawValue))
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar(.visible, for: .navigationBar)
                            .toolbar(.hidden, for: .tabBar)
                    } label: {
                        ParkSettingsLabel(name: access.tr(item.rawValue), symbol: item.icon.symbol,
                                          tint: item.icon.fill, detail: detail(item))
                    }
                    .parkListRow()
                    .accessibilityIdentifier("settings-" + String(describing: item))
                    .disabled(session == nil && (item == .reading || item == .storage || item == .about))
                }
            }
        }
    }

    private var overview: some View {
        let visible = Set(Topic.allCases.filter {
            search.matches(search.overview, labels: searchLabels($0), translate: access.tr)
        })
        return List {
            group([.appearance, .interests, .reading, .language].filter(visible.contains))
            group([.privacy, .network, .storage].filter(visible.contains))
            if scheduledBackupFailed && visible.contains(.storage) {
                Label(access.tr("自动备份失败，请检查存储空间后重试"), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
            group([.about].filter(visible.contains))
            if visible.isEmpty {
                ParkEmptyState(icon: "magnifyingglass", title: access.tr("没有匹配的记录"))
                    .listRowBackground(Color.clear)
            }
        }.parkSettingsList()
            .contentMargins(.top, ParkGap.l, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private var searchableOverview: some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            overview
                .searchable(text: $search.overview, prompt: Text(access.tr("搜索")))
                .toolbar { DefaultToolbarItem(kind: .search, placement: .bottomBar) }
        } else {
            legacySearch
        }
        #else
        legacySearch
        #endif
    }

    private var legacySearch: some View {
        overview.searchable(text: $search.overview, placement: .navigationBarDrawer(displayMode: .always),
                            prompt: Text(access.tr("搜索")))
    }

    var body: some View {
        searchableOverview
            .navigationTitle(access.tr("应用设置"))
            .navigationBarTitleDisplayMode(.inline)
    }

    private func settings(_ selection: Topic) -> some View {
        AppleSettingsForm {
            switch selection {
            case .appearance: AppearanceSettings(access: access)
            case .privacy: privacy
            case .network: network
            case .reading:
                if let session {
                    AppleReaderImageSettings(session: session, tr: access.tr)
                    if InstalledSources.library != nil {
                        Section(header: Text(access.tr("短视频"))) {
                            Button { shortVideoSettings = true } label: { Text(access.tr("短视频设置")) }.parkSettingsDisclosure()
                        }
                    }
                }
            case .storage:
                if let session {
                    AppleStorageSettings(session: session, tr: access.tr)
                    AppleBackupSettings(session: session, tr: access.tr) { await access.load(afterRestore: true) }
                    if scheduledBackupFailed { Text(access.tr("自动备份失败，请检查存储空间后重试")) }
                }
            case .language: language
            case .interests: interests
            case .about:
                Section {
                    HStack(spacing: 16) {
                        LibraryMark(size: 44)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Eroko").font(.headline)
                            if !access.appUpdates.installed.isEmpty {
                                Text(access.appUpdates.installed).foregroundStyle(.secondary)
                            }
                        }
                    }.parkListRow(.large)
                }
                AppUpdateSection(access: access)
                if let repository = URL(string: "https://github.com/RickyUKI/Eroko") {
                    Section {
                        Button { runtimeLog = true } label: { Text(access.tr("运行日志")) }.parkSettingsDisclosure()
                            .accessibilityIdentifier("settings-runtime-log")
                        Link(destination: repository) {
                            Label(access.tr("获取源代码"), systemImage: "chevron.left.forwardslash.chevron.right")
                        }.parkSettingsLink()
                        Link(destination: repository.appendingPathComponent("blob/main/LICENSE")) {
                            Label(access.tr("开源许可证") + " · AGPL-3.0-only", systemImage: "doc.text")
                        }.parkSettingsLink()
                        Link(destination: repository.appendingPathComponent("blob/main/NOTICE.md")) {
                            Label("Eroko · Hentai-Park", systemImage: "person.2")
                        }.parkSettingsLink()
                    }
                }
            }
            if access.failed { Text(access.tr("保存失败，请重试")).foregroundStyle(.red) }
        }
        .disabled(access.busy)
        .sheet(isPresented:$searchTranslationSettings){
          if let session{SearchTranslationPanel(session:session,library:nil,original:nil,tr:access.tr,close:{searchTranslationSettings=false},accepted:{_ in})}
        }
        .sheet(isPresented: $dictionaries) {
            if let session, let library = InstalledSources.library {
                AppleTagPacks(session: session, library: library, initialLocale: access.locale, tr: access.tr)
            }
        }
        .sheet(isPresented: $shortVideoSettings) {
            if let session { ShortVideoSettings(session: session, tr: access.tr, close: { shortVideoSettings = false }) }
        }
        .sheet(isPresented: $runtimeLog) {
            if let session { AppleRuntimeLogPage(session: session, tr: access.tr) }
        }
        .sheet(isPresented: $editProxy) {
            ErokoSheet(title: access.tr("HTTP 代理"), closeTitle: access.tr("取消"), close: { editProxy = false }) {
                Button(access.tr("保存")) {
                    let value = proxy.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard value.isEmpty || ProgressSession.proxySummary(value) != nil else { invalidProxy = true; return }
                    Task {
                        guard let encoded = try? JSONEncoder().encode(value) else { return }
                        await access.updatePreference("proxy", json: String(decoding: encoded, as: UTF8.self))
                        if !access.failed { editProxy = false }
                    }
                }
            } content: {
                AppleSettingsForm {
                    Section {
                        TextField("127.0.0.1:8080", text: $proxy)
                            .accessibilityLabel(access.tr("HTTP 代理"))
                            .accessibilityIdentifier("proxy-address").privacySensitive().autocorrectionDisabled()
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            .onChange(of: proxy) { invalidProxy = false }
                        if invalidProxy { Text(access.tr("代理地址格式无效，请填写主机:端口")).foregroundStyle(.red) }
                        if access.failed { Text(access.tr("保存失败，请重试")).foregroundStyle(.red) }
                    } footer: {
                        Text(access.tr("填写代理主机:端口，留空表示不使用"))
                    }
                }
            }.disabled(access.busy).interactiveDismissDisabled(access.busy)
                .onDisappear { proxy = "" }
                .parkCompactSheet()
        }
    }

    @ViewBuilder private var privacy: some View {
        Section {
            Toggle(access.tr("模糊封面"), isOn: Binding(
                get: { access.privacy?.blurCovers == true },
                set: { value in Task { await access.updatePrivacy("blurCovers", enabled: value) } }
            ))
            ScreenPrivacyPicker(access: access)
            if access.privacy?.screenPrivacy == .locked {
                Picker(access.tr("离开多久后重新锁定"), selection: Binding(
                    get: { access.privacy?.appLockAfter ?? 0 },
                    set: { seconds in Task { await access.updatePreference("appLockAfter", json: String(seconds)) } }
                )) {
                    Text(access.tr("立即")).tag(0)
                    Text(access.tr("1 分钟")).tag(60)
                    Text(access.tr("5 分钟")).tag(300)
                    Text(access.tr("15 分钟")).tag(900)
                }.parkSettingPicker()
            }
        } footer: {
            ScreenPrivacyHint(access: access)
        }
        SubscriptionPreferences(access: access, session: session)
    }

    @ViewBuilder private var network: some View {
        Section {
            Picker(access.tr("省流量模式"), selection: Binding(
                get: { access.privacy?.savingMode ?? .off },
                set: { (mode: DataSavingMode) in
                    Task { await access.updatePreference("dataSavingMode", json: "\"\(mode.rawValue)\"") }
                })) {
                Text(access.tr("关闭")).tag(DataSavingMode.off)
                Text(access.tr("普通省流")).tag(DataSavingMode.standard)
                Text(access.tr("超级省流")).tag(DataSavingMode.searchOnly)
            }.parkSettingPicker().disabled(access.busy)
            Button {
                proxy = access.privacy?.proxy ?? ""
                invalidProxy = false
                editProxy = true
            } label: {
                let stored = access.privacy?.proxy ?? ""
                LabeledContent(access.tr("HTTP 代理")) {
                    Text(stored.isEmpty ? access.tr("未设置（使用系统网络 / VPN）") :
                        ProgressSession.proxySummary(stored) ?? access.tr("代理地址格式无效，请填写主机:端口"))
                        .foregroundStyle(.secondary).privacySensitive().fixedSize(horizontal: false, vertical: true)
                }
            }.parkSettingsDisclosure()
            SiteDohSettings(access: access)
        }
    }

    @ViewBuilder private var language: some View {
        Section {
            Picker(access.tr("界面语言"), selection: Binding(
                get: { access.privacy?.language.flatMap { $0 == "system" ? nil : $0 } ?? "" },
                set: { value in
                    guard let encoded = try? JSONEncoder().encode(value) else { return }
                    Task { await access.updatePreference("language", json: String(decoding: encoded, as: UTF8.self)) }
                }
            )) {
                Text(access.tr("跟随系统")).tag("")
                Text("简体中文").tag("zh-Hans")
                Text("繁體中文").tag("zh-Hant")
                Text("English").tag("en")
                Text("日本語").tag("ja")
                Text("한국어").tag("ko")
                Text("Español").tag("es")
                Text("Русский").tag("ru")
                Text("العربية").tag("ar")
            }.parkSettingPicker().accessibilityIdentifier("settings-language")
        }
        if session != nil, InstalledSources.library != nil {
            Section {
                Button { searchTranslationSettings = true } label: { Text(access.tr("目标语言")) }.parkSettingsDisclosure()
                Toggle(access.tr("自动翻译可见内容"), isOn: Binding(get: { access.privacy?.autoTranslateContent == true }, set: { active in
                    Task { await access.updatePreference("autoTranslateContent", json: String(active)) }
                }))
            } header: {
                Text(access.tr("内容翻译"))
            } footer: {
                Text(access.tr("翻译时，所选标题、简介、标签、评论、正文、字幕、弹幕及搜索词会发送给 Google 翻译。已命中当前语言词包的内容不发送；账号凭据、Cookie 和阅读记录不作为翻译数据发送。"))
            }
            Section(header: Text(access.tr("官方标签翻译包"))) {
                Button { dictionaries = true } label: { Text(access.tr("翻译包管理")) }.parkSettingsDisclosure()
            }
        }
    }

    @ViewBuilder private var interests: some View {
        let options = appleCategoryOptions.filter {
            search.matches(search.interests, labels: [$0.label], translate: access.tr)
        }
        Section {
            ParkSearchField(title: access.tr("搜索"), text: $search.interests, clearTitle: access.tr("清空"), embedded: true, submit: {})
            if options.isEmpty { Text(access.tr("没有匹配的记录")).foregroundStyle(.secondary) }
        } header: {
            Text(access.tr("已选择 {value0} 项").replacingOccurrences(of: "{value0}", with: String(categories.count)))
        }
        if !options.isEmpty {
            Section {
                ForEach(options) { option in
                    Toggle(isOn: Binding(
                        get: { categories.contains(option.id) },
                        set: { enabled in
                            var selected = categories
                            if enabled { selected.insert(option.id) }
                            else { selected.remove(option.id) }
                            guard !selected.isEmpty,
                                  let data = try? JSONEncoder().encode(selected == allCategories ? [] : selected.sorted()) else { return }
                            Task { await access.updatePreference("homeCategories", json: String(decoding: data, as: UTF8.self)) }
                        }
                    )) {
                        Label {
                            Text(access.tr(option.label)).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: option.symbol).foregroundStyle(option.symbolTint)
                        }
                    }.disabled(categories.count == 1 && categories.contains(option.id))
                }
            }
        }
    }
}
