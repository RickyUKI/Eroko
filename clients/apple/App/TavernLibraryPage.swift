import Foundation
import ParkCore
import SwiftUI

private struct TavernTarget: Identifiable {
    let uid: String?
    let kind: String
    var id: String { uid ?? "new:" + kind }
}

/// A common, locale-aware search policy for resources and conversation
/// titles. The search stays in memory and does not issue AI requests.
enum TavernSearch {
    static func matches(_ entry: TavernEntry, query: String) -> Bool {
        query.isEmpty || entry.title.localizedStandardContains(query)
            || entry.searchTerms.localizedStandardContains(query)
    }
}

struct TavernPickerLabel: View {
    let title: String
    let icon: String

    var body: some View {
        HStack {
            Label(title, systemImage: icon).font(.body).foregroundStyle(.primary).multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
                .foregroundStyle(.secondary).accessibilityHidden(true)
        }.frame(minHeight: 44).contentShape(Rectangle())
    }
}

struct TavernRow: View {
    let entry: TavernEntry
    let icon: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(.secondary)
                    .font(.system(size: 20, weight: .medium)).frame(width: 34, height: 40)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: entry.title).font(.headline)
                        .foregroundStyle(.primary).lineLimit(3).multilineTextAlignment(.leading)
                    if entry.updatedMs > 0 {
                        Text(Date(timeIntervalSince1970: Double(entry.updatedMs) / 1000), style: .date)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if entry.pinned { Image(systemName: "pin.fill").foregroundStyle(ParkTone.Symbol.accent) }
                Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

@MainActor struct TavernLibraryPage: View {
    let session: ProgressSession
    let incognito: Bool
    let tr: (String) -> String
    let back: () -> Void
    @State private var entries: [TavernEntry]?
    @State private var failed = false
    @State private var revision = 0
    @State private var target: TavernTarget?
    @State private var sessions = false
    @State private var serviceSettings = false

    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var scope = "all"

    private func create(_ kind: String) -> some View {
        let card = kind == "character"
        let name = tr(card ? "角色卡" : "世界书")
        let symbol = card ? ParkTone.Symbol.accent : ParkTone.Symbol.ocean
        return Button { target = TavernTarget(uid: nil, kind: kind) } label: {
            HStack(spacing: 8) {
                ParkGlyph(name: card ? "person.text.rectangle.fill" : "books.vertical.fill", tint: card ? NextTheme.accent : ParkTone.ocean, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("新建")).font(.footnote.weight(.medium)).foregroundStyle(NextTheme.tint(scheme))
                    Text(name).font(.headline).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "plus").font(.system(size: 15, weight: .bold)).foregroundStyle(symbol)
            }.padding(12).frame(maxWidth: .infinity, minHeight: 84)
                .contentShape(Rectangle()).parkGlass(radius: 20, interactive: true)
        }.buttonStyle(.plain).accessibilityLabel(tr("新建") + " " + name)
            .accessibilityIdentifier("tavern-new-" + kind)
    }

    @ViewBuilder private func resources(_ entries: [TavernEntry], kind: String) -> some View {
        let rows = entries.filter { $0.kind == kind }
        let card = kind == "character"
        if !rows.isEmpty {
            ErokoHeading(title: tr(card ? "角色卡" : "世界书"), icon: card ? "person.crop.rectangle" : "books.vertical",
                         count: rows.count).padding(.top, 6)
            ForEach(rows, id: \.id) { row in
                TavernRow(entry: row, icon: card ? "person.fill" : "book.fill") {
                    target = TavernTarget(uid: row.id, kind: kind)
                }.erokoPanel(12)
            }
        }
    }

    @ViewBuilder private func contents(_ entries: [TavernEntry]) -> some View {
        let collection = entries.filter { $0.kind == "character" || $0.kind == "lorebook" }
        if collection.isEmpty {
            ParkEmptyState(icon: "books.vertical.fill", title: tr("还没有保存角色卡或世界书"),
                           detail: tr("浏览角色卡和世界书；配置自己的接口后即可开始对话。"))
        } else {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = collection.filter { (scope == "all" || $0.kind == scope) && TavernSearch.matches($0, query: term) }
            ParkSearchField(title: tr("搜索"), text: $query, clearTitle: tr("清空"), submit: {})
            Picker(tr("筛选"), selection: $scope) {
                Text(tr("全部")).tag("all")
                Text(tr("角色卡")).tag("character")
                Text(tr("世界书")).tag("lorebook")
            }.pickerStyle(.segmented)
            if visible.isEmpty {
                ParkEmptyState(icon: "magnifyingglass", title: tr("没有匹配的记录"))
            } else {
                resources(visible, kind: "character")
                resources(visible, kind: "lorebook")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ParkTitleBar(backTitle: tr("返回"), title: tr("角色卡与世界书"), back: back)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ParkAdaptiveActions {
                        Button { sessions = true } label: {
                            ErokoCommand(title: tr("会话"), icon: "bubble.left.and.bubble.right")
                                .frame(maxWidth: .infinity).contentShape(Rectangle())
                        }.accessibilityIdentifier("tavern-sessions")
                        Button { serviceSettings = true } label: {
                            ErokoCommand(title: tr("AI 服务设置"), icon: "slider.horizontal.3")
                                .frame(maxWidth: .infinity).contentShape(Rectangle())
                        }.accessibilityIdentifier("tavern-service-settings")
                    }.buttonStyle(.plain).erokoPanel(8)
                    ParkAdaptiveActions {
                        create("character")
                        create("lorebook")
                    }
                    if failed {
                        ParkEmptyState(icon: "arrow.clockwise", title: tr("加载失败"), actionTitle: tr("重试"),
                                       action: { revision += 1 })
                    } else if let entries {
                        contents(entries)
                    } else { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
                }.erokoColumn()
            }.parkScroll().refreshable { revision += 1 }
        }.nextCanvas()
        .task(id: revision) {
            failed = false
            do { let value = try await session.localTavernEntries(); try Task.checkCancellation(); entries = value }
            catch { if !Task.isCancelled { failed = true } }
        }
        .sheet(item: $target, onDismiss: { revision += 1 }) { selected in
            TavernEditorSheet(session: session, target: selected, incognito: incognito, tr: tr,
                              close: { target = nil }).id(selected.id + String(incognito))
        }
        .sheet(isPresented:$serviceSettings) {TavernServicePage(session:session,library:InstalledSources.library,tr:tr)}
        .sheet(isPresented: $sessions, onDismiss: { revision += 1 }) {
            TavernSessionsPage(session:session,incognito:incognito,tr:tr,close:{ sessions=false }).id(incognito)
        }
    }
}

@MainActor @Observable private final class LocalCardDraft {
    let session: ProgressSession
    let target: TavernTarget
    let incognito: Bool
    let key: String
    var content: String {
        didSet { parsed = nil }
    }
    // The same JSON document backs every editor field. Decode it once per
    // edit instead of parsing the whole card for each binding and row.
    @ObservationIgnored private var parsed: [String: Any]?
    var root: [String: Any] {
        let content = self.content // Observe the document even when it is already parsed.
        if let parsed { return parsed }
        let object = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any] ?? [:]
        parsed = object
        return object
    }
    var recovered: Bool
    var failure: String?
    var previewBase: String?
    private(set) var pending = false
    @ObservationIgnored private var previous: String?
    @ObservationIgnored private var written: String
    @ObservationIgnored private var worker: Task<Void, Never>?

    init(session: ProgressSession, target: TavernTarget, incognito: Bool, initial: TavernEditor) {
        self.session = session
        self.target = target
        self.incognito = incognito
        key = initial.key
        content = initial.content
        written = initial.content
        recovered = initial.recovered
        previous = initial.recovered ? initial.content : nil
    }

    func change(path: [String], value: Any) {
        do {
            let data = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
            content = try editTavernField(content: content, path: path, value: String(decoding: data, as: UTF8.self))
            schedule()
        } catch { failure = "保存失败，请重试" }
    }

    func remove(path: [String]) {
        // 本地编辑仍完全独立于任何服务请求。
        do { content = try removeTavernField(content: content, path: path); schedule() }
        catch { failure = "保存失败，请重试" }
    }

    func applyGenerated(_ text:String,path:[String],baseline:String)->Bool {
        do {content=try ProgressSession.applyingTavernField(text,path:path,original:baseline,current:content);failure=nil;schedule();return true}
        catch {failure="保存失败，请重试";return false}
    }
    func adopt(_ value:String){content=value;failure=nil;schedule()}
    private func schedule() {
        // 只将使用者明确采纳的内容加入原有草稿写入序列。
        guard worker == nil, !incognito, previewBase == nil, written != content else { return }
        pending = true
        worker = Task {
            defer { worker = nil }
            do {
                while written != content, previewBase == nil {
                    let next = content
                    try await session.writeTavernDraft(key: key, content: next, previous: previous)
                    written = next
                    previous = next
                }
                pending = false
                failure = nil
            } catch { failure = "草稿保存不可用" }
        }
    }

    func flush() async throws {
        schedule()
        await worker?.value
        if !incognito && previewBase == nil && written != content { throw CocoaError(.fileWriteUnknown) }
    }

    func save(copy: Bool) async throws {
        try await flush()
        _ = try await session.commitTavernEditor(uid: target.uid, kind: target.kind, key: key,
                  content: content, incognito: incognito, copy: copy, previous: previewBase)
    }
}

@MainActor private struct TavernEditorSheet: View {
    let session: ProgressSession
    let target: TavernTarget
    let incognito: Bool
    let tr: (String) -> String
    let close: () -> Void
    @State private var draft: LocalCardDraft?
    @State private var failed = false
    @State private var revision = 0
    var body: some View {
        Group {
            if let draft {
                TavernEditorForm(draft: draft, tr: tr, close: close, reload: { self.draft = nil; revision += 1 })
            } else {
                ErokoSheet(title: tr(target.kind == "character" ? "角色卡" : "世界书"),
                           closeTitle: tr("关闭"), close: close) {
                    EmptyView()
                } content: {
                    ScrollView {
                        if failed {
                            ParkEmptyState(icon: "exclamationmark.triangle", title: tr("加载失败"),
                                           actionTitle: tr("重试"), action: { revision += 1 })
                        } else {
                            ProgressView().frame(maxWidth: .infinity).padding()
                        }
                    }
                }
            }
        }
        .task(id: revision) {
            failed = false
            do {
                let saved = try await session.openTavernEditor(uid: target.uid, kind: target.kind, incognito: incognito)
                try Task.checkCancellation()
                draft = LocalCardDraft(session: session, target: target, incognito: incognito, initial: saved)
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

@MainActor private struct TavernEditorForm: View {
    let draft: LocalCardDraft
    let tr: (String) -> String
    let close: () -> Void
    let reload: () -> Void
    @State private var busy = false
    @State private var discard = false
    @State private var versions: [TavernTextRevision]?
    @State private var selectedRevision: Int?
    private struct FieldTarget:Identifiable {
        let id=UUID()
        let path:[String],value:String,baseline:String
    }
    @State private var fieldTarget:FieldTarget?
    @State private var proposal:FieldTarget?
    private func rewrite(_ path:[String],_ value:String){
        fieldTarget=FieldTarget(path:prefix+path,value:value,baseline:draft.content)
    }

    private var card: Bool { draft.target.kind == "character" }
    private func leaveEditor() {
        if let base = draft.previewBase { draft.content = base; draft.previewBase = nil }
        else { action { try await draft.flush(); close() } }
    }
    private var root: [String: Any] { draft.root }
    private var nested: Bool { root["data"] is [String: Any] && (card || root["entries"] == nil) }
    private var prefix: [String] { nested ? ["data"] : [] }
    private var fields: [String: Any] { nested ? (root["data"] as? [String: Any] ?? [:]) : root }

    private func bound(_ value: String, _ path: [String]) -> Binding<String> {
        Binding(get: { value }, set: { draft.change(path: prefix + path, value: $0) })
    }

    private func action(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() }
            catch { draft.failure = "保存失败，请重试" }
        }
    }
    private var entries: [(String, [String: Any])] {
        if let array = fields["entries"] as? [Any] {
            return array.enumerated().compactMap { index, value in
                (value as? [String: Any]).map { (String(index), $0) }
            }
        }
        return (fields["entries"] as? [String: Any] ?? [:]).sorted { $0.key < $1.key }
            .compactMap { key, value in (value as? [String: Any]).map { (key, $0) } }
    }
    var body: some View {
        NavigationStack {
            Form {
                if let error = draft.failure { Text(tr(error)).foregroundStyle(.red) }
                Button { proposal = FieldTarget(path: [], value: "", baseline: draft.content) } label: {
                    Label(tr("AI 创作酒馆资源"), systemImage: "sparkles")
                }.parkSettingsDisclosure()
                if draft.recovered && draft.previewBase == nil {
                    Section {
                        Text(tr("已恢复编辑草稿"))
                        Button(tr("删除"), role: .destructive) { discard = true }.parkDestructiveRow()
                    }
                }
                Section(tr("名称")) {
                    TextField(tr("名称"), text: bound(fields["name"] as? String ?? "", ["name"]))
                        .accessibilityIdentifier("tavern-name")
                }
                if card {
                    Section(tr("描述")) {
                        TextField(tr("描述"), text: bound(fields["description"] as? String ?? "", ["description"]), axis: .vertical)
                            .lineLimit(3...14).accessibilityIdentifier("tavern-description")
                        Button { rewrite(["description"], fields["description"] as? String ?? "") } label: {
                            Label(tr("AI 创作"), systemImage: "sparkles")
                        }
                    }
                    Section(tr("开场白")) {
                        TextField(tr("开场白"), text: bound(fields["first_mes"] as? String ?? "", ["first_mes"]), axis: .vertical)
                            .lineLimit(2...10).accessibilityIdentifier("tavern-greeting")
                    }
                    Section(tr("其他开场白")) {
                        let greetings = fields["alternate_greetings"] as? [String] ?? []
                        ForEach(greetings.indices, id: \.self) { index in
                            let label = tr("开场白") + " " + String(index + 2)
                            HStack {
                                TextField(label, text: bound(greetings[index], ["alternate_greetings", String(index)]), axis: .vertical).lineLimit(1...8)
                                Button(role: .destructive) {
                                    draft.remove(path: prefix + ["alternate_greetings", String(index)])
                                } label: { ParkControlIcon(symbol: "trash").foregroundStyle(.red) }
                                    .buttonStyle(.borderless).accessibilityLabel(tr("移除") + " " + label)
                            }.parkListRow()
                        }
                        Button(tr("新增")) {
                            if fields["alternate_greetings"] is [Any] {
                                draft.change(path: prefix + ["alternate_greetings", "-"], value: "")
                            } else { draft.change(path: prefix + ["alternate_greetings"], value: [""]) }
                        }
                    }
                } else {
                    Section(tr("世界书词条")) {
                        ForEach(entries, id: \.0) { key, entry in
                            VStack(alignment: .leading, spacing: 8) {
                                TextField(tr("世界书词条"), text: bound(entry["content"] as? String ?? "", ["entries",key,"content"]), axis: .vertical)
                                    .lineLimit(2...12).accessibilityIdentifier("tavern-entry-" + key)
                                ParkAdaptiveActions {
                                    Button { rewrite(["entries",key,"content"], entry["content"] as? String ?? "") } label: {
                                        ErokoCommand(title: tr("AI 创作"), icon: "sparkles")
                                            .frame(maxWidth: .infinity).contentShape(Rectangle())
                                    }
                                    Button(role: .destructive) { draft.remove(path: prefix + ["entries",key]) } label: {
                                        ErokoCommand(title: tr("移除"), icon: "trash", destructive: true)
                                            .frame(maxWidth: .infinity).contentShape(Rectangle())
                                    }
                                }.buttonStyle(.plain)
                            }
                        }
                        Button(tr("新世界书词条")) {
                            let entry: [String: Any] = ["keys": [], "content": "", "enabled": true]
                            if let map = fields["entries"] as? [String: Any] {
                                var i = 0
                                while map[String(i)] != nil { i += 1 }
                                draft.change(path: prefix + ["entries",String(i)], value: entry)
                            } else if fields["entries"] is [Any] {
                                draft.change(path: prefix + ["entries","-"], value: entry)
                            } else { draft.change(path: prefix + ["entries"], value: [entry]) }
                        }
                    }
                }
                if let uid = draft.target.uid, draft.previewBase == nil {
                    Section {
                        Button(tr("另存为副本")) { action { try await draft.save(copy: true); close() } }
                        if !draft.incognito {
                            Button(tr("文本版本历史")) {
                                action { try await draft.flush(); selectedRevision = nil; versions = try await draft.session.localTavernVersions(uid: uid) }
                            }.parkSettingsDisclosure()
                        }
                    }
                }
            }
            .formStyle(.grouped).parkListSpacing().disabled(busy)
            .navigationTitle(tr(card ? "编辑角色卡" : "编辑世界书"))
            .parkEdgeBack(enabled: !busy, leaveEditor)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: leaveEditor) {
                        Label(tr("返回"), systemImage: "chevron.backward").labelStyle(.iconOnly)
                    }.tint(Color(uiColor: .label)).disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("保存")) { action { try await draft.save(copy: false); close() } }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy || draft.pending || draft.previewBase != nil || draft.failure != nil)
        .sheet(item:$fieldTarget){ target in
            TavernFieldPanel(session:draft.session,original:target.value,tr:tr){ generated in
                draft.applyGenerated(generated,path:target.path,baseline:target.baseline)
            }
        }
        .sheet(item:$proposal){snapshot in
            TavernProposalPanel(session:draft.session,kind:draft.target.kind,original:snapshot.baseline,tr:tr){result,omitted in
                do {
                    let accepted=try result.apply(omitting:omitted,current:draft.content)
                    draft.adopt(accepted);return true
                }catch{draft.failure="保存失败，请重试";return false}
            }
        }
        .alert(tr("丢弃编辑草稿？"), isPresented: $discard) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("删除"), role: .destructive) { action {
                try await draft.flush()
                try await draft.session.discardTavernDraft(key: draft.key, expected: draft.content)
                reload()
            } }
        }
        .sheet(isPresented: Binding(get: { versions != nil }, set: { if !$0 { versions = nil } })) {
            ErokoSheet(title: tr("文本版本历史"), closeTitle: tr("关闭"), close: { versions = nil }) {
                EmptyView()
            } content: {
                List(Array((versions ?? []).enumerated()), id: \.offset) { index, revision in
                    Button {
                        selectedRevision = selectedRevision == index ? nil : index
                    } label: {
                        HStack {
                            Text(Date(timeIntervalSince1970: Double(revision.savedAt) / 1000).formatted())
                            Spacer(minLength: 4)
                            Image(systemName: selectedRevision == index ? "chevron.up" : "chevron.down")
                                .font(.footnote.bold()).foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                    }.parkNeutralRow().parkListRow()
                        .accessibilityAddTraits(selectedRevision == index ? .isSelected : [])
                        .accessibilityIdentifier("tavern-revision-" + String(index))
                    if selectedRevision == index {
                        Text((try? tavernTextChanges(current: draft.content, prior: revision.content)) ?? tr("加载失败"))
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        Button(tr("应用")) {
                            draft.previewBase = draft.content
                            draft.content = revision.content
                            versions = nil
                        }.parkListRow()
                    }
                }.parkInsetList().overlay {
                    if versions?.isEmpty == true {
                        ScrollView { ParkEmptyState(icon: "clock", title: tr("没有找到")) }
                    }
                }
            }
        }
    }
}
