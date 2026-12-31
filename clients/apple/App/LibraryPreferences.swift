import SwiftUI
import Observation
import UniformTypeIdentifiers
import ParkCore
import ImageIO
import LocalAuthentication
#if os(iOS)
import UIKit
#else
import AppKit
#endif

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
    var tint: Color {
        switch id {
        case "gallery", "adult", "tavern": return ParkTone.rose
        case "doujin", "novel", "game": return ParkTone.ocean
        case "feed", "recording", "jav": return ParkTone.tangerine
        case "asmr", "live", "onlineGame", "other": return ParkTone.mint
        default: return ParkTone.iris
        }
    }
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

private struct MissingRestoredSite:Identifiable {
    let source:RestoredSource
    var id:String {source.key}
}

@MainActor private struct RestoredSiteReviewPage:View {
    let item:MissingRestoredSite
    let session:ProgressSession
    let tr:(String)->String
    let close:()->Void
    let resolved:()->Void
    @State private var candidate:BundledRestoreCandidate?
    @State private var review:BundledRestoreReview?
    @State private var loading=true
    @State private var busy=false
    @State private var failed=false
    @State private var confirm=false
    @State private var attempt=0
    @State private var checking:Task<Void,Never>?

    var body: some View {
        VStack(spacing: 0) {
            ParkTitleBar(backTitle: tr("返回"), title: tr("内置站点"), back: close)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label(item.id, systemImage: "shippingbox")
                        .font(.subheadline.monospaced()).textSelection(.enabled)
                    if loading { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
                    else if let review { reviewFields(review) }
                    else if let candidate {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(verbatim: candidate.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            Text(tr("版本") + " · " + candidate.version).foregroundStyle(.secondary)
                            Divider()
                            Text(tr("只在隔离环境中运行内置插件的注册代码；不会安装插件或访问备份中的网址。"))
                                .font(.subheadline).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                        }.erokoPanel()
                        Button { inspect(candidate) } label: {
                            Label(tr("检查内置插件"), systemImage: "checkmark.shield").frame(maxWidth: .infinity)
                        }.parkPrimary()
                    } else if !failed { ParkEmptyState(icon: "shippingbox", title: tr("站点未安装")) }
                    if failed {
                        Label(tr("操作失败，请重试"), systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        if candidate == nil && review == nil {
                            Button { attempt += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }
                                .parkSecondary().controlSize(.large)
                        }
                    }
                    if busy { ProgressView().frame(maxWidth: .infinity) }
                }.erokoColumn(640)
            }
            Button(action: resolved) {
                Text(tr("跳过")).frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.plain).padding(.horizontal, ParkGap.page).padding(.bottom, 6)
        }.nextCanvas().disabled(busy)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
        .interactiveDismissDisabled(busy)
        .task(id:attempt){await previewIndex()}
        .onDisappear{checking?.cancel()}
        .confirmationDialog(tr("安装站点「{value0}」？").replacingOccurrences(of:"{value0}",with:item.id),
            isPresented:$confirm,titleVisibility:.visible) {
            if let review {Button(tr("信任并安装")){install(review)}}
            Button(tr("取消"),role:.cancel){}
        }
    }
    @ViewBuilder private func reviewFields(_ grant: BundledRestoreReview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: grant.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(tr("版本") + " · " + grant.version).foregroundStyle(.secondary)
            Divider()
            ErokoHeading(title: tr("声明的域名"), icon: "globe", count: grant.domains.count)
            ForEach(grant.domains, id: \.self) { domain in
                Text(verbatim: domain).font(.subheadline.monospaced()).textSelection(.enabled)
            }
            Divider()
            Text(verbatim: "SHA-256").font(.subheadline.bold())
            Text(verbatim: grant.sha256).font(.footnote.monospaced())
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.erokoPanel()
        Button { confirm = true } label: {
            Label(tr("安装"), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
        }.parkPrimary()
    }

    private func previewIndex() async {
        candidate=nil;review=nil;failed=false;loading=true
        defer{if !Task.isCancelled{loading=false}}
        do {
            guard let library=InstalledSources.library else{throw SiteReadError.malformed}
            let found=try await session.bundledRestoreCandidate(item.source,library:library)
            try Task.checkCancellation()
            guard found==nil || found?.key==item.id else{throw SiteReadError.malformed}
            candidate=found
        }catch{if !Task.isCancelled{failed=true}}
    }
    private func inspect(_ source:BundledRestoreCandidate) {
        guard !busy,source.key==item.id else{return}
        busy=true;failed=false
        checking=Task{
            defer{if !Task.isCancelled{busy=false}}
            do{
                let result=try await session.inspectBundledRestore(source)
                try Task.checkCancellation()
                guard result.key==item.id else{throw SiteReadError.malformed}
                review=result
            }catch{if !Task.isCancelled{failed=true}}
        }
    }
    private func install(_ grant:BundledRestoreReview) {
        guard !busy,grant.key==item.id else{return}
        busy=true;failed=false
        checking=Task{
            defer{if !Task.isCancelled{busy=false}}
            do{
                try await session.installBundledRestore(grant)
                try Task.checkCancellation();resolved()
            }catch{if !Task.isCancelled{review=nil;failed=true}}
        }
    }
}

/// Preferences and local files are read as one snapshot. Passwords and
/// temporary restore grants stay outside the observable inventory.
@Observable @MainActor private final class BackupInventory {
    private(set) var files: [URL] = []
    private(set) var hours = 24
    private(set) var copies = 3
    var query = ""
    private var revision = 0

    var matching: [URL] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? files : files.filter { $0.lastPathComponent.localizedStandardContains(term) }
    }

    func refresh(_ session: ProgressSession) async throws {
        revision &+= 1
        let ticket = revision
        let prefs = try await session.backupPreferences()
        let local = try await session.localBackups()
        try Task.checkCancellation()
        guard revision == ticket else { return }
        hours = prefs.autoBackupHours ?? 24
        copies = prefs.autoBackupKeep ?? 3
        files = local
    }
}

@MainActor private struct AppleBackupSettings: View {
    let session: ProgressSession
    let tr: (String) -> String
    let didRestore: () async -> Void
    @Environment(DownloadQueue.self) private var downloads
    @State private var open = false
    @State private var creating = false
    @State private var picking = false
    @State private var selectedBackup: URL?
    @State private var retryBackup: URL?
    @State private var restored = false
    @State private var missingSites = [MissingRestoredSite]()
    @State private var reviewingSite:MissingRestoredSite?
    @State private var removing: URL?
    @State private var inventory = BackupInventory()
    @State private var siteFilter = ""
    @State private var library = true
    @State private var settings = true
    @State private var sources = true
    @State private var credentials = false
    @State private var encrypt = true
    @State private var password = ""
    @State private var confirmation = ""
    @State private var message: String?
    @State private var busy = false
    @State private var failed = false

    private func restore(_ url: URL, password: String?) {
        guard !busy else { return }
        busy = true; failed = false; message = nil; restored = false; siteFilter = ""; retryBackup = nil; missingSites = []; reviewingSite=nil
        Task {
            defer { busy = false }
            do {
                guard let siteLibrary = InstalledSources.library else { throw SiteReadError.malformed }
                let missing = try await session.restoreBackup(from: url, library: siteLibrary, password: password)
                var keys=Set<String>()
                missingSites=missing.filter{!$0.key.isEmpty && keys.insert($0.key).inserted}
                    .sorted{$0.key<$1.key}.map{MissingRestoredSite(source:$0)}
            } catch StorageError.InvalidBackup {
                message = "密码或本机密钥不匹配，或备份文件无效。"
                retryBackup = url
                return
            } catch {
                failed = true; retryBackup = url
                return
            }
            // 导入已提交，不因后续刷新失败而提示再次导入同一文件。
            selectedBackup = nil
            restored = true
            downloads.refresh()
            await didRestore()
            do { try await refresh() } catch { failed = true }
        }
    }

    private func refresh() async throws {
        try await inventory.refresh(session)
    }

    private func fileRow(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(verbatim: url.lastPathComponent)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } icon: { Image(systemName: "doc") }
            ParkAdaptiveActions(spacing: 8) {
                Button { selectedBackup = url } label: {
                    Label(tr("恢复"), systemImage: "arrow.counterclockwise")
                }.accessibilityLabel(tr("从此备份恢复")).accessibilityIdentifier("backup-restore-" + url.lastPathComponent)
                FileShareButton(url: url, label: tr("分享"))
                Button(role: .destructive) { removing = url } label: {
                    Label(tr("删除"), systemImage: "trash").foregroundStyle(.red)
                }.accessibilityIdentifier("backup-delete-" + url.lastPathComponent)
            }.labelStyle(.titleOnly).buttonStyle(FilePanelButtonStyle())
        }.padding(.vertical, 5)
    }

    @ViewBuilder private var pendingSites: some View {
        if !missingSites.isEmpty {
            let term = siteFilter.trimmingCharacters(in: .whitespacesAndNewlines)
            let filtered = term.isEmpty ? missingSites : missingSites.filter { $0.id.localizedStandardContains(term) }
            Section {
                Text(tr("未安装站点的设置已保留，安装后自动恢复")).font(.subheadline).foregroundStyle(.secondary)
                if missingSites.count > 4 || !siteFilter.isEmpty {
                    ParkSearchField(title: tr("搜索"), text: $siteFilter, clearTitle: tr("清空"), embedded: true, submit: {})
                }
                ForEach(filtered) { item in
                    Button { reviewingSite = item } label: {
                        HStack(spacing: 12) {
                            Text(verbatim: item.id).font(.body.monospaced()).foregroundStyle(.primary)
                            Spacer()
                            Label(tr("查看"), systemImage: "chevron.forward").font(.subheadline)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.parkListRow().accessibilityIdentifier("backup-review-" + item.id)
                }
                if filtered.isEmpty { Text(tr("没有匹配的记录")).foregroundStyle(.secondary) }
            } header: { ErokoHeading(title: tr("内置站点"), icon: "shippingbox", count: missingSites.count) }
        }
    }

    @ViewBuilder private var backupFiles: some View {
        Section {
            if inventory.files.count > 3 || !inventory.query.isEmpty {
                ParkSearchField(title: tr("搜索"), text: $inventory.query, clearTitle: tr("清空"), embedded: true, submit: {})
            }
            if inventory.matching.isEmpty {
                Text(tr(inventory.files.isEmpty ? "暂无内容" : "没有匹配的记录")).foregroundStyle(.secondary)
            }
            ForEach(inventory.matching, id: \.self) { fileRow($0) }
        } header: { ErokoHeading(title: tr("本机备份"), icon: "externaldrive", count: inventory.files.count) }
    }

    private func change(_ operation: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        failed = false
        message = nil
        Task {
            defer { busy = false }
            do { try await operation(); try await refresh() }
            catch StorageError.InvalidBackup { message = "密码或本机密钥不匹配，或备份文件无效。" }
            catch { failed = true }
        }
    }

    var body: some View {
        Section {
            Button {
                restored = false; failed = false; message = nil; retryBackup = nil
                missingSites = []; reviewingSite = nil; inventory.query = ""; siteFilter = ""; open = true
            } label: { Label(tr("备份与恢复"), systemImage: "externaldrive") }
        }
        .sheet(isPresented: $open) { backupSheet }
    }

    private var backupSheet: some View {
        ErokoSheet(title: tr("备份与恢复"), closeTitle: tr("完成"), close: { if !busy { open = false } }) {
            if busy { ProgressView() }
        } content: {
            AppleSettingsForm {
                Section {
                    Button {
                        library = true; settings = true; sources = true; credentials = false
                        encrypt = true; password = ""; confirmation = ""
                        creating = true
                    } label: { Label(tr("创建备份"), systemImage: "plus.circle") }
                        .accessibilityIdentifier("backup-create")
                    Button { picking = true } label: {
                        Label(tr("从文件恢复"), systemImage: "folder")
                    }.accessibilityIdentifier("backup-import")
                }
                if failed { Text(tr("操作失败，请重试")).foregroundStyle(.red) }
                if let message { Text(tr(message)).foregroundStyle(.red) }
                if let url = retryBackup {
                    Button(tr("重试")) { selectedBackup = url }
                        .accessibilityIdentifier("backup-restore-retry")
                }
                if restored { Text(tr("恢复完成")).accessibilityIdentifier("backup-restored") }
                pendingSites
                Section {
                    Picker(tr("自动备份"), selection: Binding(get: { inventory.hours }, set: { value in
                        change { try await session.updateBackupInterval(value) }
                    })) {
                        ForEach([0, 12, 24, 72, 168], id: \.self) { value in
                            Text(tr([0:"关闭", 12:"每 12 小时", 24:"每天", 72:"每 3 天", 168:"每周"][value]!)).tag(value)
                        }
                    }.pickerStyle(.menu)
                    Picker(tr("保留份数"), selection: Binding(get: { inventory.copies }, set: { value in
                        change { try await session.updateBackupRetention(value) }
                    })) {
                        ForEach([1, 2, 3, 5, 10], id: \.self) { Text(String($0)).tag($0) }
                    }.pickerStyle(.menu).accessibilityIdentifier("backup-retention")
                } footer: {
                    Text(tr("新自动备份使用本机密钥加密，仅可在本机恢复。"))
                }
                backupFiles
            }
        }
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 430)
        #endif
        .disabled(busy).interactiveDismissDisabled(busy)
        .sheet(item:$reviewingSite){item in
            RestoredSiteReviewPage(item:item,session:session,tr:tr,close:{reviewingSite=nil},
              resolved:{missingSites.removeAll{$0.id==item.id};reviewingSite=nil}).id(item.id)
        }
        .task { do { try await refresh() } catch { if !Task.isCancelled { failed = true } } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "parkbak") ?? .data]) { result in
            switch result {
            case .success(let url): selectedBackup = url
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { failed = true }
            }
        }
        .alert(tr("删除备份？"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { url in
            Button(tr("删除"), role: .destructive) { change { try await session.deleteBackup(url) } }
            Button(tr("取消"), role: .cancel) {}
        } message: { Text($0.lastPathComponent) }
        .sheet(isPresented: Binding(get: { selectedBackup != nil }, set: { if !$0 { selectedBackup = nil } }),
               onDismiss: { password = "" }) { restoreSheet }
        .sheet(isPresented: $creating, onDismiss: { password = ""; confirmation = "" }) { createSheet }
    }

    private var restoreSheet: some View {
        ErokoSheet(title: tr("恢复备份？"), closeTitle: tr("取消"), close: { selectedBackup = nil }) {
            Button(tr("恢复")) {
                guard let url = selectedBackup, !busy else { return }
                restore(url, password: password.isEmpty ? nil : password)
                password = ""
            }.accessibilityIdentifier("backup-restore-confirm")
        } content: {
            AppleSettingsForm {
                Section {
                    Text(verbatim: selectedBackup?.lastPathComponent ?? "")
                        .font(.headline).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Text(tr("备份会与当前数据合并：收藏与进度保留合并规则，设置会被覆盖；如果包含登录与确认状态，也会替换对应站点的当前会话。"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    SecureField(tr("备份密码"), text: $password).privacySensitive()
                    if busy { ProgressView() }
                    else if retryBackup == selectedBackup {
                        Text(tr(message ?? "操作失败，请重试")).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                } footer: {
                    Text(tr("备份密码（本机或未加密备份留空）"))
                }
            }
        }.disabled(busy).interactiveDismissDisabled(busy)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 380)
        #endif
    }

    private var createSheet: some View {
        let matching = password.utf8.elementsEqual(confirmation.utf8)
        let canCreate = (library || settings || sources) && (!credentials || (sources && encrypt))
            && (!encrypt || (!password.isEmpty && matching))
        return ErokoSheet(title: tr("备份内容"), closeTitle: tr("取消"), close: { creating = false }) {
            Button(tr("创建备份")) {
                let secret = encrypt ? password : nil
                creating = false
                change { try await session.createBackup(library: library, settings: settings, sources: sources,
                                                         credentials: credentials, password: secret) }
            }.disabled(!canCreate).accessibilityIdentifier("backup-create-confirm")
        } content: {
            AppleSettingsForm {
                Section {
                    Toggle(tr("书库"), isOn: $library)
                    Toggle(tr("应用设置"), isOn: $settings)
                    Toggle(isOn: $sources) {
                        Text(tr("站点列表与站点设置")).fixedSize(horizontal: false, vertical: true)
                    }
                    Toggle(isOn: $credentials) {
                        Text(tr("站点登录与确认状态")).fixedSize(horizontal: false, vertical: true)
                    }.disabled(!sources)
                } footer: {
                    if credentials {
                        Text(tr("包括 Cookie、令牌、私有数据和敏感请求头。部分站点可能需要重新验证。"))
                    }
                }
                Section {
                    Toggle(tr("密码加密"), isOn: $encrypt).disabled(credentials)
                    if encrypt {
                        SecureField(tr("备份密码"), text: $password).privacySensitive()
                        SecureField(tr("确认备份密码"), text: $confirmation).privacySensitive()
                        if !confirmation.isEmpty && !matching {
                            Text(tr("两次输入的密码不一致")).foregroundStyle(.red)
                        }
                    }
                } footer: {
                    if encrypt {
                        Text(tr("请妥善保管密码，遗失后无法恢复备份。"))
                    } else {
                        Text(tr("未加密的备份可被他人直接读取。")).foregroundStyle(.red)
                    }
                }
            }
        }
        .onChange(of: sources) { _, value in if !value { credentials = false } }
        .onChange(of: credentials) { _, value in if value { encrypt = true } }
        .disabled(busy).interactiveDismissDisabled(busy)
    }
}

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
                        if bytes > 0 { Image(systemName: "trash").foregroundStyle(.tint).accessibilityLabel(tr("清除")) }
                    }
                } else {
                    Text(tr("无法计算，点按重试")).multilineTextAlignment(.trailing)
                }
            } label: {
                Label(tr(kind.title), systemImage: kind == .home ? "house" : "photo")
                    .foregroundStyle(.primary, .tint)
            }.contentShape(Rectangle())
        }.disabled(amount == .measuring || amount == .bytes(0))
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
            }.parkPrimary().tint(.red).disabled(target == nil).padding(.horizontal, ParkGap.page).padding(.bottom, 8)
        }.nextCanvas()
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 380)
        #endif
    }

    var body: some View {
        Section {
            ForEach(CacheKind.allCases) { kind in cacheRow(kind) }
            Button(role: .destructive) { confirming = true } label: {
                Label(tr("删除已读章节的下载"), systemImage: "trash")
            }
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
            }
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

private struct AppleSettingsForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form(content: content)
            .formStyle(.grouped).parkListSpacing()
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
        }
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
                        #if os(iOS)
                        .textInputAutocapitalization(.never).keyboardType(.URL)
                        #endif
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
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 290)
        #endif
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
                #if os(iOS)
                if release.supportsIOS(ProcessInfo.processInfo.operatingSystemVersion) {
                    AppUpdateActions(access: access, release: release)
                        .id(release.downloadURL)
                }
                #endif
                releaseLink(release.releasePage)
            } footer: {
                #if os(iOS)
                if release.supportsIOS(ProcessInfo.processInfo.operatingSystemVersion) {
                    if AppUpdateHost.liveContainerURL == nil {
                        Text(access.tr("升级前请备份书库。下载后需自行签名安装。"))
                    }
                } else {
                    Text(access.tr("需要 iOS 或 iPadOS {version} 或更高版本")
                        .replacingOccurrences(of: "{version}", with: release.minimumOS))
                }
                #endif
            }
        }
    }

    private func releaseLink(_ url: URL) -> some View {
        Link(destination: url) {
            Label(access.tr("官方发布页"), systemImage: "arrow.up.right.square")
        }
    }
}

#if os(iOS)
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
            .accessibilityIdentifier("app-update-cancel")
        case .ready(let file):
            Label {
                Text(access.tr("已下载并校验"))
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            FileShareButton(url: file.url, label: access.tr("保存或分享 IPA"))
                .parkListRow()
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
        .accessibilityIdentifier("app-update-download")
        .disabled(access.appUpdates.status == .checking)
    }

    private func formatSize(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}
#endif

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
        .pickerStyle(.menu)
        .accessibilityIdentifier("screen-privacy-mode")
    }
}

@MainActor struct ScreenPrivacyHint: View {
    let access: LibraryAccess

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            #if os(iOS)
            Text(access.tr("开启后，切换应用、录屏或镜像时会隐藏主界面。普通截图仍可用。"))
            #else
            Text(access.tr("失去焦点时隐藏内容"))
            #endif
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
    #if os(iOS)
    @ObservedObject private var scheduler = SubscriptionScheduler.shared
    @State private var requesting = false
    @State private var notice: String?
    #endif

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
            }.pickerStyle(.menu).accessibilityIdentifier("subscription-interval")
            #if os(iOS)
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
            #else
            Toggle(access.tr("订阅通知"), isOn: Binding(get: { enabled }, set: { value in
                Task { await access.updatePrivacy("subscriptionNotifications", enabled: value) }
            }))
            #endif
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
    let back: () -> Void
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
    #if os(macOS)
    @State private var displaySettingsFailed = false
    #endif

    private let accents: [(UInt32,String)] = [
        (0xFFC96442,"陶土"),(0xFFB8862F,"琥珀"),(0xFF5F8A62,"青苔"),(0xFF4F6FB8,"靛蓝"),(0xFF8A5C9E,"梅紫"),(0xFFC25878,"樱粉")
    ]


    private enum Topic: String, CaseIterable, Identifiable {
        case appearance = "外观", privacy = "隐私与安全", interests = "首页兴趣"
        case reading = "阅读设置", language = "语言", network = "网络"
        case storage = "存储空间", about = "关于"
        var id: String { rawValue }
        var icon: (String, Color) {
            switch self {
            case .appearance: return ("paintpalette.fill", ParkTone.iris)
            case .privacy: return ("lock.shield.fill", NextTheme.accent)
            case .interests: return ("square.grid.2x2.fill", ParkTone.tangerine)
            case .reading: return ("book.fill", ParkTone.ocean)
            case .language: return ("globe", ParkTone.mint)
            case .network: return ("antenna.radiowaves.left.and.right", ParkTone.ocean)
            case .storage: return ("externaldrive.fill", ParkTone.slate)
            case .about: return ("info.circle.fill", ParkTone.slate)
            }
        }
    }

    @State private var search = PreferenceSearch()
    @Environment(\.colorScheme) private var scheme

    private func searchLabels(_ topic: Topic) -> [String] {
        let labels: [String] = switch topic {
        case .appearance: ["强调色", "主题", "跟随系统", "浅色", "深色"] + accents.map { $0.1 }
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

    private func subtitle(_ item: Topic) -> String? {
        switch item {
        case .appearance:
            return access.tr([1: "浅色", 2: "深色"][access.privacy?.themeMode ?? 0] ?? "跟随系统")
        case .interests: return String(categories.count) + " / " + String(allCategories.count)
        case .reading: return access.tr("预加载页数") + " · " + access.tr("短视频设置")
        case .privacy: return access.tr("屏幕隐私保护") + " · " + access.tr("订阅与通知")
        case .language: return access.tr("界面语言") + " · " + access.tr("内容翻译")
        case .network: return [access.tr("省流量模式"), access.tr("HTTP 代理"), access.tr("自定义 DoH")].joined(separator: " · ")
        case .storage: return access.tr("备份与恢复") + " · " + access.tr("媒体缓存")
        case .about:
            if let release = access.appUpdates.available { return access.tr("发现软件新版本") + " · " + release.version }
            return [access.appUpdates.installed, access.tr("软件更新")].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    @ViewBuilder private func group(_ items: [Topic]) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    NavigationLink {
                        settings(item)
                            .navigationTitle(access.tr(item.rawValue))
                            #if os(iOS)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar(.visible, for: .navigationBar)
                            #endif
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: item.icon.0)
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(item.icon.1)
                                .frame(width: 38, height: 38)
                                .background(item.icon.1.opacity(0.11), in: RoundedRectangle(cornerRadius: 12))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(access.tr(item.rawValue)).foregroundStyle(.primary)
                                if let note = subtitle(item) {
                                    Text(note).font(.footnote).foregroundStyle(.secondary)
                                }
                            }.fixedSize(horizontal: false, vertical: true)
                        }.frame(minHeight: 52).contentShape(Rectangle())
                    }
                    .parkListRow(.large).listRowBackground(NextTheme.paper(scheme))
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
        return VStack(spacing: 0) {
            ParkTitleBar(backTitle: access.tr("返回"), title: access.tr("应用设置"), back: back)
            ParkSearchField(title: access.tr("搜索"), text: $search.overview, clearTitle: access.tr("清空"), submit: {})
                .padding(.horizontal, ParkGap.page).accessibilityIdentifier("settings-search")
            List {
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
            }.parkInsetList().scrollDismissesKeyboard(.interactively)
        }.frame(maxWidth: 760).frame(maxWidth: .infinity).nextCanvas()
    }

    var body: some View {
        #if os(macOS)
        NavigationStack { overview }
        #else
        // iOS already pushes this screen in the scene's NavigationStack.
        overview
        #endif
    }

    private func settings(_ selection: Topic) -> some View {
        AppleSettingsForm {
            switch selection {
            case .appearance: appearance
            case .privacy: privacy
            case .network: network
            case .reading:
                if let session {
                    AppleReaderImageSettings(session: session, tr: access.tr)
                    if InstalledSources.library != nil {
                        Section(header: Text(access.tr("短视频"))) {
                            Button { shortVideoSettings = true } label: { Label(access.tr("短视频设置"), systemImage: "play.rectangle") }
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
                        Button { runtimeLog = true } label: { Label(access.tr("运行日志"), systemImage: "list.bullet.rectangle") }
                            .accessibilityIdentifier("settings-runtime-log")
                        Link(destination: repository) {
                            Label(access.tr("获取源代码"), systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                        Link(destination: repository.appendingPathComponent("blob/main/LICENSE")) {
                            Label(access.tr("开源许可证") + " · AGPL-3.0-only", systemImage: "doc.text")
                        }
                        Link(destination: repository.appendingPathComponent("blob/main/NOTICE.md")) {
                            Label("Eroko · Hentai-Park", systemImage: "person.2")
                        }
                    }
                }
            }
            if access.failed { Text(access.tr("保存失败，请重试")).foregroundColor(.red) }
        }
        .accentColor(access.privacy?.seedColor.map { Color(parkRGB: $0) } ?? NextTheme.tint(scheme))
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
                            #if os(iOS)
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            #endif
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

    @ViewBuilder private var appearance: some View {
        Section {
            Picker(access.tr("主题"), selection: Binding(get: { access.privacy?.themeMode ?? 0 }, set: { mode in
                Task { await access.updatePreference("themeMode", json: String(mode)) }
            })) {
                Text(access.tr("跟随系统")).tag(0); Text(access.tr("浅色")).tag(1); Text(access.tr("深色")).tag(2)
            }.pickerStyle(.segmented).accessibilityIdentifier("settings-theme")
            Picker(access.tr("强调色"), selection: Binding(get: { access.privacy?.seedColor }, set: { selected in
                if let selected { Task { await access.updatePreference("seedColor", json: String(selected)) } }
            })) {
                if access.privacy?.seedColor == nil { Text(access.tr("跟随系统")).tag(UInt32?.none) }
                if let saved = access.privacy?.seedColor, !accents.contains(where: { $0.0 == saved }) {
                    Text(access.tr("当前")).tag(Optional(saved))
                }
                ForEach(accents, id: \.0) { color, name in
                    Label { Text(access.tr(name)) } icon: { Circle().fill(Color(parkRGB: color)).frame(width: 12,height: 12) }
                        .tag(Optional(color))
                }
            }.pickerStyle(.menu).accessibilityIdentifier("settings-accent")
        }
        #if os(macOS)
        Section {
            Button(access.tr("屏幕刷新率")) {
                guard let panel = FileManager.default.urls(for: .preferencePanesDirectory, in: .systemDomainMask).first else {
                    displaySettingsFailed = true
                    return
                }
                displaySettingsFailed = !NSWorkspace.shared.open(panel.appendingPathComponent("Displays.prefPane"))
            }
            if displaySettingsFailed { Text(access.tr("无法打开链接")) }
        }
        #endif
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
                }.pickerStyle(.menu)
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
            }.pickerStyle(.menu).disabled(access.busy)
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
            }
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
            }.pickerStyle(.menu).accessibilityIdentifier("settings-language")
        }
        if session != nil, InstalledSources.library != nil {
            Section {
                Button { searchTranslationSettings = true } label: { Label(access.tr("目标语言"), systemImage: "globe") }
                Toggle(access.tr("自动翻译可见内容"), isOn: Binding(get: { access.privacy?.autoTranslateContent == true }, set: { active in
                    Task { await access.updatePreference("autoTranslateContent", json: String(active)) }
                }))
            } header: {
                Text(access.tr("内容翻译"))
            } footer: {
                Text(access.tr("翻译时，所选标题、简介、标签、评论、正文、字幕、弹幕及搜索词会发送给 Google 翻译。已命中当前语言词包的内容不发送；账号凭据、Cookie 和阅读记录不作为翻译数据发送。"))
            }
            Section(header: Text(access.tr("官方标签翻译包"))) {
                Button { dictionaries = true } label: { Label(access.tr("翻译包管理"), systemImage: "books.vertical") }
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
                        Image(systemName: option.symbol).foregroundStyle(option.tint)
                    }
                }.disabled(categories.count == 1 && categories.contains(option.id))
            }
        }
    }
}
