import ImageIO
import ParkCore
import SwiftUI
import UniformTypeIdentifiers

private struct SummaryTarget:Identifiable {let id=UUID(),handle:LocalTavernSession;let snapshot:TavernConversation}

@MainActor private struct SessionSummarySheet:View{
    let app:ProgressSession,target:SummaryTarget,tr:(String)->String,accepted:(TavernConversation)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var preview:String?
    @State private var error:String?
    @State private var job:Task<Void,Never>?
    var body:some View{
        ErokoSheet(title: tr("生成会话摘要"), closeTitle: tr("关闭"), close: { job?.cancel(); dismiss() }) {
            if job != nil { ProgressView() }
        } content: {
          TavernAIForm(session: app, tr: tr, locked: job != nil,
                       disclosure: "酒馆需要自行配置兼容 OpenAI 的 AI 服务；对话内容会发送到所选服务。") { endpoint in
            DisclosureGroup(tr("内容")) { Text(verbatim: target.snapshot.summaryInput).textSelection(.enabled) }
            if let error{Text(tr(error)).foregroundStyle(.red)}
            if job != nil { Button(tr("停止生成")) { job?.cancel() } }
            else{
                Button(tr("生成草稿")){
                    guard let lib=InstalledSources.library else{error="加载失败";return}
                    error=nil;preview=nil
                    job=Task{defer{job=nil};do{
                        let result=try await app.summarizeTavern(lib,endpoint:endpoint,session:target.handle,snapshot:target.snapshot)
                        try Task.checkCancellation();preview=result
                    }catch{if !Task.isCancelled{self.error="生成失败，请检查模型连接后重试"}}}
                }.disabled(target.snapshot.summaryInput.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                if preview != nil{
                    Section(tr("草稿")) {
                        TextEditor(text:Binding(get:{preview ?? ""},set:{preview=$0})).frame(minHeight:150)
                            .accessibilityLabel(tr("草稿"))
                    }
                    Button(tr("应用")){
                        guard let value=preview else{return}
                        job=Task{defer{job=nil};do{
                            let result=try await app.applyTavernSummary(value,session:target.handle,snapshot:target.snapshot)
                            accepted(result);dismiss()
                        }catch{if !Task.isCancelled{self.error="保存失败，请重试"}}}
                    }.disabled((preview ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
            }
          }
        }.onDisappear{job?.cancel()}
    }
}

private struct SessionFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: bytes) }
}

/// 显式选中角色才新建，已有会话按稳定 ID 继续。无痕只使用独立的临时句柄。
private struct ConversationFollow: ViewModifier {
    @Binding var following: Bool
    private struct Position: Equatable {
        let offset, remaining: CGFloat
    }

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            content.onScrollGeometryChange(for: Position.self) { geometry in
                Position(offset: geometry.contentOffset.y, remaining: geometry.contentSize.height - geometry.visibleRect.maxY)
            } action: { old, next in
                // Growing content alone must not stop following a streamed reply.
                if next.remaining <= 36 { following = true }
                else if old.offset - next.offset > 1 { following = false }
            }
        } else {
            content.simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { value in
                if value.translation.height > 10 { following = false }
            })
        }
    }
}

@MainActor struct TavernSessionsPage: View {
    let session: ProgressSession
    let incognito: Bool
    let tr: (String) -> String
    let close: () -> Void
    var initialSessionID:String?=nil
    @State private var entries: [TavernEntry]?
    @State private var selected: LocalTavernSession?
    @State private var doc: TavernConversation?
    @State private var draft = ""
    @State private var title = ""
    @State private var notes = ""
    @State private var memory = ""
    @State private var tags = ""
    @State private var persona = ""
    @State private var failure: String?
    @State private var busy = false
    @State private var deleting = false
    @State private var exporting = false
    @State private var importing = false
    @State private var importPermission:AuthorPlaylistPermission?
    @State private var file: SessionFile?
    @State private var editor = false
    @State private var tree = false
    @State private var query = ""
    @Environment(\.colorScheme) private var scheme
    private struct Target: Identifiable {
        let id=UUID()
        let original:TavernConversation
        let index:Int
        let action:TavernMessageChange
    }
    @State private var messageTarget:Target?
    @State private var summaryTarget:SummaryTarget?
    @State private var lastPlan = ""
    @State private var preview = ""
    @State private var turn: TavernTurn?
    @State private var job: Task<Void, Never>?
    @State private var pending: TavernTurnStatus?
    @State private var leaving = false
    @State private var mode: TavernTurnMode?
    @State private var service: TavernServiceSettings?
    @State private var configuring = false
    @State private var portrait: CGImage?
    @State private var following = true
    @State private var serviceRevision = 0
    @Environment(\.scenePhase) private var phase
    private var generating: Bool { job != nil || pending != nil }
    private var configured: Bool {
        guard let service else { return false }
        return !service.endpoint.isEmpty && !service.model.isEmpty
    }

    private func startTurn(_ kind: TavernTurnMode, _ handle: LocalTavernSession, _ current: TavernConversation) {
        guard !busy, !generating else { return }
        guard configured, let service else { configuring = true; return }
        guard let library = InstalledSources.library else { failure = "加载失败"; return }
        failure = nil
        following = true
        mode = kind
        job = Task {
            defer { job = nil; if pending == nil { mode = nil } }
            do {
                try await save()
                try Task.checkCancellation()
                guard let latest = doc, latest.id == current.id else { return }
                let live: TavernTurn
                do {
                    live = try await session.beginTavernTurn(library, endpoint: service.endpoint,
                        session: handle, snapshot: latest, mode: kind, input: latest.inputDraft ?? "")
                } catch {
                    // Prompt preparation may fail after the user message was committed.
                    // Only read back after save() succeeded so unsaved edits are safe.
                    if let stored = try? handle.document(), stored.id == latest.id { apply(stored) }
                    throw error
                }
                turn = live
                let updates = Task {
                    var ticks = 0, last = ""
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                        preview = live.preview
                        ticks += 1
                        if ticks >= 10 && preview != last {
                            do { try await session.checkpointTavernTurn(live); last = preview; ticks = 0 }
                            catch { if !Task.isCancelled { failure = "保存失败，请重试" } }
                        }
                    }
                }
                var status = TavernTurnStatus.complete
                do {
                    try Task.checkCancellation()
                    try await session.streamTavernTurn(live, library: library)
                } catch { status = Task.isCancelled ? .cancelled : .error }
                updates.cancel()
                await updates.value
                await finish(live, status)
            } catch { if !Task.isCancelled { failure = "操作失败，请重试" } }
        }
    }

    private func finish(_ live: TavernTurn, _ status: TavernTurnStatus) async {
        preview = live.preview
        do {
            // Cancelling generation must not cancel the final write or retry the network request.
            let result = try await Task { try await session.finishTavernTurn(live, status: status) }.value
            apply(result)
            lastPlan = live.plan
            pending = nil
            turn = nil
            preview = ""
            switch status {
            case .complete: failure = nil
            case .cancelled: failure = "已停止生成"
            case .error: failure = "生成失败，请检查模型连接后重试"
            }
        } catch {
            pending = status
            failure = "回复暂存于当前页面，保存失败，请重试"
        }
    }

    @State private var editedMessage=""
    @State private var messageError=false
    private func choose(_ action:TavernMessageChange,_ index:Int,_ model:TavernConversation) {
        editedMessage=model.messages[index].content;messageError=false
        messageTarget=Target(original:model,index:index,action:action)
    }
    private func editPanel(_ target:Target) -> some View {
        let edit:Bool, title:String, detail:String, actionTitle:String
        switch target.action {
        case .edit: edit=true;title="编辑消息";detail="";actionTitle="保存"
        case .deleteFromHere: edit=false;title="删除消息？";detail="将删除此条及后续消息。";actionTitle="删除"
        case .rollbackHere: edit=false;title="回滚到此处？";detail="保留此条消息，删除后续消息。若要保留原对话，请选择从此处分支。";actionTitle="回滚"
        }
        return ErokoSheet(title: tr(title), closeTitle: tr("取消"), close: { if !busy { messageTarget = nil } }) {
            if busy { ProgressView() }
        } content: {
            Form {
                if edit {
                    TextEditor(text: $editedMessage).frame(minHeight: 180).accessibilityLabel(tr(title))
                } else {
                    Section {
                        Text(verbatim: target.original.messages[target.index].content).textSelection(.enabled)
                    } header: {
                        Text(tr(detail)).textCase(nil)
                    }
                }
                if messageError { Text(tr("保存失败，请重试")).foregroundStyle(.red) }
                Button(tr(actionTitle), role: edit ? nil : .destructive) {
                    guard let handle=selected,!busy else {return}
                    let action=edit ? TavernMessageChange.edit(editedMessage) : target.action
                    busy=true
                    Task {
                        defer { busy=false }
                        do {
                            try await save()
                            let next=try await session.changeTavernMessage(handle,from:target.original,at:target.index,change:action)
                            apply(next);messageTarget=nil
                        } catch { if !Task.isCancelled {messageError=true} }
                    }
                }.disabled(edit && editedMessage.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }.formStyle(.grouped).parkListSpacing().scrollDismissesKeyboard(.interactively)
        }.disabled(busy).interactiveDismissDisabled(busy)
    }

    private var dirty: Bool { doc.map { ($0.inputDraft ?? "") != draft || $0.title != title || ($0.notes ?? "") != notes || ($0.memory ?? "") != memory || ($0.persona ?? "") != persona || ($0.tags ?? "") != tags } ?? false }
    private func apply(_ model: TavernConversation) {
        doc=model; draft=model.inputDraft ?? ""; title=model.title; notes=model.notes ?? ""
        memory=model.memory ?? ""; tags=model.tags ?? ""; persona=model.persona ?? ""
    }
    private func perform(_ body: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy=true;failure=nil
        Task { defer { busy=false }; do { try await body() }
            catch { if !Task.isCancelled { failure="操作失败，请重试" } } }
    }
    private func reload() async throws { entries = try await session.localTavernEntries() }
    private func open(_ entry: TavernEntry, new: Bool) {
        perform {
            let handle = try await session.localTavernSession(id:entry.id,new:new,incognito:incognito)
            let model = try handle.document();selected=handle;editor=false;lastPlan="";apply(model)
        }
    }
    private func save() async throws {
        guard let selected, let original=doc else { return }
        // 每个成功子步骤独立更新比较基准；之后的字段失败不会丢掉仍未提交的输入。
        var model=original
        if draft != (model.inputDraft ?? "") {
            model=try await session.updateTavernInput(selected,text:draft,previous:model.inputDraft ?? "");doc=model
        }
        if title != model.title { model=try await session.renameTavernSession(selected,title:title);doc=model }
        if notes != (model.notes ?? "") || memory != (model.memory ?? "") || tags != (model.tags ?? "") || persona != (model.persona ?? "") {
            model=try await session.editTavernSessionDetails(selected,notes:notes,memory:memory,tags:tags,persona:persona)
        }
        apply(model)
    }
    private func sessionList(_ entries: [TavernEntry]) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cards = entries.filter { $0.kind == "character" && TavernSearch.matches($0, query: term) }
        let branches = orderedTavernSessions(entries, tree: tree).filter { TavernSearch.matches($0.entry, query: term) }
        return List {
            if !entries.isEmpty {
                ParkSearchField(title: tr("搜索"), text: $query, clearTitle: tr("清空"), submit: {})
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            if branches.isEmpty && cards.isEmpty {
                ParkEmptyState(icon: "bubble.left.and.bubble.right.fill", title: tr(term.isEmpty ? "还没有会话" : "没有匹配的记录"),
                               detail: term.isEmpty ? tr("浏览角色卡和世界书；配置自己的接口后即可开始对话。") : nil)
                    .listRowBackground(Color.clear)
            }
            if !branches.isEmpty {
                Section(header: ErokoHeading(title: tr("继续对话"), icon: "bubble.left.and.bubble.right", count: branches.count)) {
                    Toggle(tr("分支会话"), isOn: $tree)
                    ForEach(branches) { branch in
                        let row = branch.entry
                        TavernRow(entry: row, icon: branch.depth > 0 ? "arrow.turn.down.right" : "bubble.left") { open(row, new: false) }
                            .accessibilityIdentifier("tavern-resume-" + row.id)
                            .padding(.leading, CGFloat(min(branch.depth, 6)) * 12)
                            .parkListRow(row.updatedMs > 0 ? .large : .regular)
                    }
                }
            }
            if !cards.isEmpty {
                Section(header: ErokoHeading(title: tr("新建会话"), icon: "plus.bubble", count: cards.count)) {
                    ForEach(cards, id: \.id) { row in
                        TavernRow(entry: row, icon: "person") { open(row, new: true) }
                            .parkListRow(row.updatedMs > 0 ? .large : .regular)
                            .accessibilityIdentifier("tavern-start-" + row.id)
                    }
                }
            }
        }.parkInsetList()
    }

    private func sessionSettings(_ model: TavernConversation, _ handle: LocalTavernSession) -> some View {
        ErokoSheet(title: tr("会话设置"), closeTitle: tr("关闭"), close: { if !busy { editor = false } }) {
            Button(tr("保存")) { perform { try await save(); editor = false } }.disabled(!dirty)
        } content: {
            List {
                if let failure { Text(tr(failure)).foregroundStyle(.red) }
                if !lastPlan.isEmpty {
                    DisclosureGroup(tr("本轮提示词")) { Text(verbatim: lastPlan).textSelection(.enabled) }
                }
                if let entries {
                    Menu {
                        let selectedID = model.speaker.flatMap { $0.isEmpty ? nil : $0 } ?? model.resourceUid
                        ParkMenuChoices(items: entries.filter { $0.kind == "character" }, id: \.id, selected: selectedID, choose: { row in
                            perform {
                                try await save()
                                apply(try await session.selectTavernSpeaker(handle, resourceID: row.id))
                            }
                        }) { row in Text(verbatim: row.title) }
                    } label: {
                        TavernPickerLabel(title: tr("选择发言角色"), icon: "person.crop.circle")
                    }.buttonStyle(.plain).menuIndicator(.hidden).parkListRow()
                }
                TavernTextInput(title: tr("名称"), text: $title)
                TavernTextInput(title: tr("标签"), text: $tags)
                TavernTextInput(title: tr("会话笔记"), text: $notes)
                TavernTextInput(title: tr("会话记忆"), text: $memory)
                Button(tr("生成会话摘要")){perform{
                    try await save()
                    guard let latest=doc,latest.id==model.id else{return}
                    summaryTarget=SummaryTarget(handle:handle,snapshot:latest)
                }}
                TavernTextInput(title: tr("用户人格"), text: $persona)

                Button(tr("导出会话")) { perform {
                    try await save()
                    file=SessionFile(try await session.exportTavernSession(handle));exporting=true
                } }.accessibilityIdentifier("tavern-session-export")
                if !handle.isPrivate {
                    Button(tr("删除"), role: .destructive) { deleting = true }.parkDestructiveRow()
                }
            }.parkInsetList().scrollDismissesKeyboard(.interactively)
        }.disabled(busy).interactiveDismissDisabled(busy)
        .sheet(item: $summaryTarget) { target in
            SessionSummarySheet(app: session, target: target, tr: tr, accepted: apply)
        }
        .fileExporter(isPresented:$exporting,document:file,contentType:.json,defaultFilename:"tavern-session") { result in
            if case .failure(let error)=result, (error as NSError).code != NSUserCancelledError { failure="保存失败，请重试" }
            file=nil
        }
        .alert(tr("删除会话？"),isPresented:$deleting) {
            Button(tr("取消"),role:.cancel) {}
            Button(tr("删除"),role:.destructive) { if let handle=selected {
                perform { try await session.deleteTavernSession(handle);editor=false;doc=nil;selected=nil;try await reload() }
            } }
        }
    }

    @ViewBuilder private func messageActions(_ model: TavernConversation, _ handle: LocalTavernSession, _ i: Int) -> some View {
        Button(tr("编辑消息")) { choose(.edit(""), i, model) }
        if !(model.alternatives?[String(i)]?.isEmpty ?? true) {
            Button(tr("切换候选回复")) { perform {
                try await save()
                guard let latest = doc, latest.id == model.id else { return }
                apply(try await session.cycleTavernAlternative(handle, from: latest, at: i))
            } }
        }
        Button(tr("从此处分支")) { perform {
            try await save()
            let branch = try await session.branchTavernSession(handle, at: i)
            let next = try branch.document()
            selected = branch
            apply(next)
            editor = false
            lastPlan = ""
        } }
        if i + 1 < model.messages.count { Button(tr("回滚到此处")) { choose(.rollbackHere, i, model) } }
        Button(tr("删除"), role: .destructive) { choose(.deleteFromHere, i, model) }
    }

    private func message(_ model: TavernConversation, _ handle: LocalTavernSession, _ i: Int) -> some View {
        let msg = model.messages[i]
        let user = msg.role == "user"
        let speakerID = model.speaker.flatMap { $0.isEmpty ? nil : $0 } ?? model.resourceUid
        let speaker = entries?.first { $0.id == speakerID }?.title
        return VStack(alignment: user ? .trailing : .leading, spacing: 4) {
            HStack(spacing: 8) {
                if user { Spacer(minLength: 0) }
                if !user, let portrait, let speaker, msg.name == speaker || msg.name?.isEmpty != false {
                    Image(decorative: portrait, scale: 1).resizable().scaledToFill()
                        .frame(width: 32, height: 32).clipShape(Circle())
                } else {
                    Image(systemName: user ? "person.circle.fill" : "person.crop.square.fill")
                        .font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                let fallback = user ? tr("你") : (speaker ?? tr("角色"))
                Text(verbatim: msg.name.flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
                    .font(.subheadline.bold()).foregroundStyle(NextTheme.tint(scheme))
                if !user { Spacer(minLength: 0) }
                Menu { messageActions(model, handle, i) } label: {
                    ParkControlIcon(symbol: "ellipsis")
                }.buttonStyle(.plain).accessibilityLabel(tr("更多"))
            }
            Text(verbatim: msg.content).textSelection(.enabled).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true).padding(12)
                .background(user ? Color.secondary.opacity(0.14) : NextTheme.paper(scheme),
                            in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .parkContextMenu { messageActions(model, handle, i) }
        }.padding(user ? .leading : .trailing, 20)
    }

    private func composer(_ model: TavernConversation, _ handle: LocalTavernSession) -> some View {
        VStack(spacing: 6) {
            if let pending, let live = turn {
                Button(tr("重试")) {
                    guard job == nil else { return }
                    job = Task { await finish(live, pending); job = nil; if self.pending == nil { mode = nil } }
                }.parkSecondary().disabled(job != nil)
            } else if generating {
                HStack {
                    ProgressView().accessibilityLabel(tr("正在生成"))
                    Button(tr("停止生成")) { job?.cancel() }.parkSecondary()
                }
            } else {
                Button { configuring = true } label: {
                    let host = service.flatMap { URL(string: $0.endpoint)?.host } ?? tr("你配置的 AI 服务")
                    Label(configured ? tr("生成时，消息、对话历史、角色、人设、记忆和匹配的世界书内容可能发送给 {host}。")
                        .replacingOccurrences(of: "{host}", with: host) : tr("请先在酒馆设置中配置 AI 服务"),
                          systemImage: "slider.horizontal.3")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }.buttonStyle(.plain).accessibilityHint(tr("AI 服务设置"))
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(tr("草稿"), text: $draft, axis: .vertical).lineLimit(1...5)
                        .textFieldStyle(.plain).padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityIdentifier("tavern-session-input")
                    Button { startTurn(.reply, handle, model) } label: {
                        ParkControlIcon(symbol: "arrow.up.circle.fill")
                    }.parkRoundButton().accessibilityLabel(tr("发送"))
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.padding(.horizontal, ParkGap.page).padding(.vertical, 8).background(.bar)
    }

    private func conversation(_ model: TavernConversation, _ handle: LocalTavernSession) -> some View {
        let speaker = model.speaker.flatMap { $0.isEmpty ? nil : $0 } ?? model.resourceUid
        let bottom = model.id + ":end"
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(model.messages.indices, id: \.self) { i in
                        message(model, handle, i).disabled(generating)
                    }
                    if generating {
                        if mode == .reply {
                            Text(verbatim: model.inputDraft ?? "").padding(12)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 15))
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        Text(verbatim: preview.isEmpty ? tr("正在生成") : preview)
                            .lineSpacing(4).textSelection(.enabled)
                    } else if model.messages.last?.role == "assistant" {
                        ParkAdaptiveActions {
                            Button(tr("续写")) { startTurn(.continuation, handle, model) }.parkSecondary()
                            Button(tr("重新生成")) { startTurn(.regenerate, handle, model) }.parkSecondary()
                        }
                    }
                    Color.clear.frame(height: 1).id(bottom)
                        .onGeometryChange(for: Bool.self) { proxy in
                            guard let window = proxy.bounds(of: .scrollView) else { return true }
                            return window.maxY >= -36
                        } action: { atEnd in if atEnd { following = true } }
                }.padding(.horizontal, ParkGap.page)
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(ConversationFollow(following: $following))
            .overlay(alignment: .bottom) {
                if !following {
                    Button { following = true; proxy.scrollTo(bottom, anchor: .bottom) } label: {
                        Label(tr("回到底部"), systemImage: "arrow.down")
                    }.parkSecondary().padding(8)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer(model, handle) }
            .onChange(of: model.id, initial: true) { _, _ in following = true; proxy.scrollTo(bottom, anchor: .bottom) }
            .onChange(of: preview) { _, _ in if following { proxy.scrollTo(bottom, anchor: .bottom) } }
            .onChange(of: generating) { _, _ in if following { proxy.scrollTo(bottom, anchor: .bottom) } }
        }
        .task(id: speaker) {
            portrait = nil
            guard let saved = try? await session.openTavernEditor(uid: speaker, kind: "character", incognito: incognito),
                  let data = saved.portrait, !Task.isCancelled else { return }
            let thumbnail = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 96
                ] as CFDictionary)
            }.value
            if !Task.isCancelled { portrait = thumbnail }
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                ParkBack(tr("返回"), allowsSwipe: !generating && (!dirty || initialSessionID == nil)) {
                    if pending != nil && job == nil { leaving = true; return }
                    guard !generating else { return }
                    if selected == nil { close() }
                    else { perform { try await save();if initialSessionID != nil{close();return};try await reload();selected=nil;doc=nil } }
                }
                Text(doc?.title ?? tr("会话")).font(.headline).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
                if selected != nil {
                    Button { editor = true } label: { ParkControlIcon(symbol: "slider.horizontal.3") }
                        .parkRoundButton().accessibilityLabel(tr("会话设置")).disabled(generating)
                    Button { perform { try await save() } } label: {
                        Text(tr("保存")).font(.subheadline.weight(.semibold)).padding(.horizontal, 14)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Capsule())
                    }.buttonStyle(.plain).parkFilterPill(active: false).disabled(!dirty || generating)
                }
                else {
                    if !incognito {
                        Button { perform {
                            let token=try await session.authorPlaylistPermission()
                            guard try await session.permitsAuthorPlaylistWrite(token) else { throw CocoaError(.userCancelled) }
                            importPermission=token;importing=true
                        } } label: { ParkControlIcon(symbol: "square.and.arrow.down") }
                            .parkRoundButton().accessibilityLabel(tr("导入"))
                    }
                    Button { perform { try await reload() } } label: { ParkControlIcon(symbol: "arrow.clockwise") }
                        .parkRoundButton().accessibilityLabel(tr("刷新"))
                }
            }.parkHeader().disabled(job != nil)
            if let failure {
                Text(tr(failure)).foregroundStyle(.red).padding(.horizontal, ParkGap.page)
                    .accessibilityIdentifier("tavern-session-error")
            }
            if let model=doc, let handle=selected {
                conversation(model, handle)
            } else if let entries {
                sessionList(entries)
            } else if failure == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .nextCanvas()
        .disabled(busy).interactiveDismissDisabled(busy || dirty || generating)
        .alert(tr("离开会话？"), isPresented: $leaving) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("离开"), role: .destructive) {
                guard let live = turn, pending != nil, job == nil else { return }
                busy = true
                Task {
                    await session.abandonUnwrittenTavernTurn(live)
                    turn = nil; pending = nil; mode = nil; preview = ""; busy = false
                    close()
                }
            }
        } message: { Text(tr("未保存的内容和正在生成的回复可能丢失。")) }
        .sheet(item:$messageTarget) { editPanel($0) }
        .sheet(isPresented: $editor) {
            if let model = doc, let handle = selected { sessionSettings(model, handle) }
        }
        .sheet(isPresented: $configuring, onDismiss: { serviceRevision += 1 }) {
            TavernServicePage(session: session, library: InstalledSources.library, tr: tr, returnOnSave: true)
        }
        .onChange(of: phase) { _, next in
            if next != .active, let live = turn, job != nil {
                Task {
                    do { try await session.checkpointTavernTurn(live) }
                    catch { if turn === live { failure = "保存失败，请重试" } }
                }
            }
        }
        .onDisappear { job?.cancel() }
        .task(id: serviceRevision) {
            service = nil
            do { service = try await session.tavernServiceSettings() }
            catch { if !Task.isCancelled { service = nil; failure = "加载失败" } }
        }
        .fileImporter(isPresented:$importing,allowedContentTypes:[.json]) { result in
            defer { importPermission=nil }
            switch result {
            case .success(let url):
                guard let token=importPermission else {return}
                perform { try await session.importTavernSessionFile(url,permission:token);try await reload() }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {failure="操作失败，请重试"}
            }
        }
        .task(id:initialSessionID) {
            do {
                if let id=initialSessionID {
                    guard selected == nil && doc == nil else { return }
                    let handle=try await session.resumeTavernHistory(id:id,incognito:incognito)
                    try Task.checkCancellation();selected=handle;lastPlan="";apply(try handle.document())
                    try await reload()
                }else{try await reload()}
            }catch{if !Task.isCancelled{failure="加载失败"}}
        }
    }
}
