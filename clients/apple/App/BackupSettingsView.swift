import Observation
import ParkCore
import SwiftUI
import UniformTypeIdentifiers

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

@MainActor struct AppleBackupSettings: View {
    let session: ProgressSession
    let tr: (String) -> String
    let didRestore: () async -> Void
    @Environment(DownloadQueue.self) private var downloads
    @Environment(\.dynamicTypeSize) private var typeSize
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
                    .font(.subheadline).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.9).truncationMode(.head).textSelection(.enabled)
            } icon: { Image(systemName: "doc").foregroundStyle(.secondary) }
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
                        Text(verbatim: item.id).font(.body.monospaced())
                    }.parkSettingsDisclosure().accessibilityIdentifier("backup-review-" + item.id)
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
            } label: { Label(tr("备份与恢复"), systemImage: "externaldrive") }.parkSettingsDisclosure()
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
                        .parkSettingsDisclosure()
                        .accessibilityIdentifier("backup-create")
                    Button { picking = true } label: {
                        Label(tr("从文件恢复"), systemImage: "folder")
                    }.parkSettingsDisclosure().accessibilityIdentifier("backup-import")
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
                    }.parkSettingPicker()
                    Picker(tr("保留份数"), selection: Binding(get: { inventory.copies }, set: { value in
                        change { try await session.updateBackupRetention(value) }
                    })) {
                        ForEach([1, 2, 3, 5, 10], id: \.self) { Text(String($0)).tag($0) }
                    }.parkSettingPicker().accessibilityIdentifier("backup-retention")
                } footer: {
                    Text(tr("新自动备份使用本机密钥加密，仅可在本机恢复。"))
                }
                backupFiles
            }
        }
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
                    if let selectedBackup {
                        Text(verbatim: selectedBackup.lastPathComponent)
                            .font(.headline).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    Text(tr("备份会与当前数据合并：收藏与进度保留合并规则，设置会被覆盖；如果包含登录与确认状态，也会替换对应站点的当前会话。"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    SecureField(tr("备份密码"), text: $password).privacySensitive()
                    if busy { ProgressView() }
                    else if let retryBackup, retryBackup == selectedBackup {
                        Text(tr(message ?? "操作失败，请重试")).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                } footer: {
                    Text(tr("备份密码（本机或未加密备份留空）"))
                }
            }
        }.disabled(busy).interactiveDismissDisabled(busy)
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
