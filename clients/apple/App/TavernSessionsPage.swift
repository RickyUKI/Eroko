import ParkCore
import SwiftUI
import UniformTypeIdentifiers

private struct TurnTarget:Identifiable{
    let id=UUID(),handle:LocalTavernSession,mode:TavernTurnMode,snapshot:TavernConversation
}
@MainActor private struct SessionTurnSheet:View{
    let app:ProgressSession,target:TurnTarget,tr:(String)->String
    let changed:(TavernConversation,String)->Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var endpoint=""
    @State private var model=""
    @State private var turn:TavernTurn?
    @State private var job:Task<Void,Never>?
    @State private var pending:TavernTurnStatus?
    @State private var preview=""
    @State private var errorKey:String?
    @State private var complete=false
    private var action:String{switch target.mode{case .reply:return "发送";case .regenerate:return "重新生成";case .continuation:return "续写"}}
    private func finish(_ live:TavernTurn,_ status:TavernTurnStatus) async {
        do{
            // 取消传输不取消该轮的收尾持久化。若存储失败，保留原 live 与部分文本单独重试。
            let result=try await Task{try await app.finishTavernTurn(live,status:status)}.value
            pending=nil;complete=true;preview=live.preview;changed(result,live.plan)
        }catch{pending=status;errorKey="回复暂存于当前页面，保存失败，请重试"}
    }
    private func generate(){
        guard job==nil,turn==nil else{return}
        guard let library=InstalledSources.library else{errorKey="加载失败";return}
        errorKey=nil
        job=Task{defer{job=nil}
            do{
                let live=try await app.beginTavernTurn(library,endpoint:endpoint,session:target.handle,snapshot:target.snapshot,mode:target.mode,input:target.snapshot.inputDraft ?? "")
                turn=live
                let updates=Task{
                    var ticks=0,last=""
                    while !Task.isCancelled{
                        do{try await Task.sleep(nanoseconds:200_000_000)}catch{return}
                        preview=live.preview;ticks+=1
                        if ticks>=10 && preview != last{
                            do{try await app.checkpointTavernTurn(live);last=preview;ticks=0}
                            catch{if !Task.isCancelled{errorKey="保存失败，请重试"}}
                        }
                    }
                }
                var status=TavernTurnStatus.complete
                do{try await app.streamTavernTurn(live,library:library)}
                catch{status=Task.isCancelled ? .cancelled : .error;if status == .error{errorKey="生成失败，请检查模型连接后重试"}}
                updates.cancel();await updates.value;await finish(live,status)
            }catch{if !Task.isCancelled{errorKey="操作失败，请重试"}}
        }
    }
    var body:some View{
        VStack(spacing: 0) {
            // A pending reply must be persisted before the sheet can be dismissed.
            if job == nil && pending == nil {
                ParkTitleBar(backTitle: tr("返回"), title: tr(action)) { dismiss() }
            } else {
                HStack {
                    Text(tr(action)).font(.headline)
                    Spacer()
                    if job != nil {
                        ProgressView()
                        Button(tr("停止生成")) { job?.cancel() }.parkSecondary()
                    } else if let pending, let live = turn {
                        Button(tr("重试")) { job = Task { await finish(live,pending); job = nil } }.parkSecondary()
                    }
                }.parkHeader()
            }
            Form {
                if let errorKey { Text(tr(errorKey)).foregroundStyle(.red) }
                Section {
                    LabeledContent(tr("接口地址")) { Text(verbatim: endpoint).textSelection(.enabled) }
                    LabeledContent(tr("模型名称")) { Text(verbatim: model) }
                } footer: {
                    Text(tr("消息和角色设定会发送到你配置的 AI 服务。"))
                }
                if target.mode == .reply {
                    Section(tr("草稿")) { Text(verbatim: target.snapshot.inputDraft ?? "").textSelection(.enabled) }
                }
                if let live = turn {
                    DisclosureGroup(tr("本轮提示词")) { Text(verbatim: live.plan).textSelection(.enabled) }
                    if !preview.isEmpty { Text(verbatim: preview).textSelection(.enabled) }
                }
                if job == nil && pending == nil && !complete {
                    Button(tr(action)) { generate() }.disabled(endpoint.isEmpty || model.isEmpty)
                }
            }.formStyle(.grouped).parkListSpacing()
        }.nextCanvas().interactiveDismissDisabled(job != nil || pending != nil)
        .task{
            do{let s=try await app.tavernServiceSettings();endpoint=s.endpoint;model=s.model
                if endpoint.isEmpty || model.isEmpty{errorKey="请先在酒馆设置中配置 AI 服务"}}
            catch{if !Task.isCancelled{errorKey="加载失败"}}
        }.onChange(of:phase){_, p in if p != .active,let live=turn,job != nil {Task{do{try await app.checkpointTavernTurn(live)}catch{if !complete{errorKey="保存失败，请重试"}}}}}
        .onDisappear{job?.cancel()}
        #if os(macOS)
        .frame(minWidth:440,minHeight:360)
        #endif
    }
}

private struct SummaryTarget:Identifiable {let id=UUID(),handle:LocalTavernSession;let snapshot:TavernConversation}

@MainActor private struct SessionSummarySheet:View{
    let app:ProgressSession,target:SummaryTarget,tr:(String)->String,accepted:(TavernConversation)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint=""
    @State private var preview:String?
    @State private var error:String?
    @State private var job:Task<Void,Never>?
    var body:some View{
        ErokoSheet(title: tr("生成会话摘要"), closeTitle: tr("关闭"), close: { job?.cancel(); dismiss() }) {
            if job != nil { ProgressView() }
        } content: {
          Form {
            Section {
                LabeledContent(tr("接口地址")) { Text(verbatim: endpoint).textSelection(.enabled) }
            } footer: {
                Text(tr("酒馆需要自行配置兼容 OpenAI 的 AI 服务；对话内容会发送到所选服务。"))
            }
            DisclosureGroup(tr("内容")) { Text(verbatim: target.snapshot.summaryInput).textSelection(.enabled) }
            if let error{Text(tr(error)).foregroundColor(.red)}
            if job != nil { Button(tr("停止生成")) { job?.cancel() } }
            else{
                Button(tr("生成草稿")){
                    guard let lib=InstalledSources.library else{return}
                    error=nil;preview=nil
                    job=Task{defer{job=nil};do{
                        let result=try await app.summarizeTavern(lib,endpoint:endpoint,session:target.handle,snapshot:target.snapshot)
                        try Task.checkCancellation();preview=result
                    }catch{if !Task.isCancelled{self.error="生成失败，请检查模型连接后重试"}}}
                }.disabled(endpoint.isEmpty || target.snapshot.summaryInput.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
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
          }.formStyle(.grouped).parkListSpacing().scrollDismissesKeyboard(.interactively)
        }.task{
            do{endpoint=try await app.tavernServiceSettings().endpoint;if endpoint.isEmpty{error="请先在酒馆设置中配置 AI 服务"}}
            catch{if !Task.isCancelled{self.error="加载失败"}}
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
    @State private var turnTarget:TurnTarget?
    @State private var lastPlan=""
    @State private var visibleMessage:String?
    private func startTurn(_ mode:TavernTurnMode,_ handle:LocalTavernSession,_ current:TavernConversation){
        perform{try await save();guard let latest=doc,latest.id==current.id else{return}
            turnTarget=TurnTarget(handle:handle,mode:mode,snapshot:latest)}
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

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                ParkBack(tr("返回"), allowsSwipe: !dirty || initialSessionID == nil) {
                    if selected == nil { close() }
                    else { perform { try await save();if initialSessionID != nil{close();return};try await reload();selected=nil;doc=nil } }
                }
                Text(tr("会话")).font(.headline).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
                if selected != nil {
                    Button { perform { try await save() } } label: {
                        Text(tr("保存")).font(.subheadline.weight(.semibold)).padding(.horizontal, 14)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Capsule())
                    }.buttonStyle(.plain).parkFilterPill(active: false).disabled(!dirty)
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
            }.parkHeader()
            if let failure {
                Text(tr(failure)).foregroundColor(.red).padding(.horizontal, ParkGap.page)
                    .accessibilityIdentifier("tavern-session-error")
            }
            if let model=doc, let handle=selected {
                ScrollViewReader { proxy in
                let last=model.id+":"+String(model.messages.count-1)
                if !busy && !model.messages.isEmpty && visibleMessage != last {
                    Button { withAnimation { proxy.scrollTo(last, anchor: .bottom) } } label: { Label(tr("回到底部"), systemImage: "arrow.down") }
                        .parkSecondary().padding(.horizontal, ParkGap.page)
                }
                List {
                    Section(header: Text(model.title)) {
                        ForEach(model.messages.indices, id: \.self) { i in
                            let msg = model.messages[i]
                            VStack(alignment: .leading, spacing: 8) {
                                Label(msg.name?.isEmpty == false ? (msg.name ?? "") : msg.role,
                                      systemImage: msg.role == "user" ? "person.circle" : "bubble.left")
                                    .font(.subheadline.bold()).foregroundStyle(NextTheme.tint(scheme))
                                Text(verbatim: msg.content).textSelection(.enabled).lineSpacing(4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                ParkAdaptiveActions {
                                Menu {
                                    Button(tr("编辑消息")) { choose(.edit(""),i,model) }
                                    if !(model.alternatives?[String(i)]?.isEmpty ?? true) {
                                        Button(tr("切换候选回复")) { perform {
                                            try await save()
                                            guard let latest=doc,latest.id==model.id else {return}
                                            apply(try await session.cycleTavernAlternative(handle,from:latest,at:i))
                                        } }
                                    }
                                    Button(tr("删除"),role:.destructive) { choose(.deleteFromHere,i,model) }
                                    if i+1<model.messages.count { Button(tr("回滚到此处")) { choose(.rollbackHere,i,model) } }
                                } label: {
                                    ErokoCommand(title: tr("编辑"), icon: "square.and.pencil")
                                        .frame(maxWidth: .infinity).contentShape(Rectangle())
                                }
                                Button { perform {
                                    try await save()
                                    let branch=try await session.branchTavernSession(handle,at:i)
                                    let next=try branch.document();selected=branch;apply(next);editor=false;lastPlan=""
                                } } label: {
                                    ErokoCommand(title: tr("从此处分支"), icon: "arrow.turn.up.right")
                                        .frame(maxWidth: .infinity).contentShape(Rectangle())
                                }
                                }.buttonStyle(.plain)
                            }.padding(.vertical, 4)
                            .listRowBackground(msg.role == "user" ? NextTheme.tint(scheme).opacity(0.08) : NextTheme.paper(scheme))
                            .id(model.id+":"+String(i))
                            .onAppear{if i==model.messages.count-1{visibleMessage=model.id+":"+String(i)}}
                            .onDisappear{if visibleMessage==model.id+":"+String(i){visibleMessage=nil}}
                        }
                    }
                    Section(header: Text(tr("草稿"))) {
                        HStack(alignment: .bottom, spacing: 8) {
                            TextField(tr("草稿"), text: $draft, axis: .vertical).lineLimit(2...8)
                                .accessibilityIdentifier("tavern-session-input")
                            Button { startTurn(.reply, handle, model) } label: {
                                ParkControlIcon(symbol: "arrow.up.circle.fill")
                            }.parkRoundButton().accessibilityLabel(tr("发送"))
                                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if model.messages.last?.role == "assistant" {
                            ParkAdaptiveActions {
                                Button { startTurn(.continuation, handle, model) } label: {
                                    ErokoCommand(title: tr("续写"), icon: "pencil")
                                        .frame(maxWidth: .infinity).contentShape(Rectangle())
                                }
                                Button { startTurn(.regenerate, handle, model) } label: {
                                    ErokoCommand(title: tr("重新生成"), icon: "arrow.clockwise")
                                        .frame(maxWidth: .infinity).contentShape(Rectangle())
                                }
                            }.buttonStyle(.plain).parkListRow()
                        }
                        if !lastPlan.isEmpty{DisclosureGroup(tr("本轮提示词")){Text(lastPlan).textSelection(.enabled)}}
                    }
                    DisclosureGroup(isExpanded:$editor) {
                        if let entries {
                            Menu {
                                ForEach(entries.filter{$0.kind=="character"},id:\.id) {row in
                                    Button {perform{try await save();apply(try await session.selectTavernSpeaker(handle,resourceID:row.id))}} label:{
                                        let selectedID=model.speaker.flatMap{$0.isEmpty ? nil : $0} ?? model.resourceUid
                                        if row.id==selectedID {Label(row.title,systemImage:"checkmark")} else{Text(row.title)}
                                    }
                                }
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
                    } label: { Text(tr("编辑")) }
                    Button(tr("导出会话")) { perform {
                        try await save()
                        file=SessionFile(try await session.exportTavernSession(handle));exporting=true
                    } }.accessibilityIdentifier("tavern-session-export")
                    if !handle.isPrivate { Button(tr("删除"),role:.destructive) { deleting=true } }
                }.parkInsetList().scrollDismissesKeyboard(.interactively)
                }
            } else if let entries {
                sessionList(entries)
            } else if failure == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .nextCanvas()
        .disabled(busy).interactiveDismissDisabled(busy || dirty)
        .sheet(item:$messageTarget) { editPanel($0) }
        .sheet(item:$summaryTarget){target in SessionSummarySheet(app:session,target:target,tr:tr,accepted:apply)}
        .sheet(item:$turnTarget){target in SessionTurnSheet(app:session,target:target,tr:tr){updated,plan in
            if updated.id==doc?.id{apply(updated);lastPlan=plan}
        }}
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
                    let handle=try await session.resumeTavernHistory(id:id,incognito:incognito)
                    try Task.checkCancellation();selected=handle;lastPlan="";apply(try handle.document())
                    try await reload()
                }else{try await reload()}
            }catch{if !Task.isCancelled{failure="加载失败"}}
        }
        .fileExporter(isPresented:$exporting,document:file,contentType:.json,defaultFilename:"tavern-session") { result in
            if case .failure(let error)=result, (error as NSError).code != NSUserCancelledError { failure="保存失败，请重试" }
            file=nil
        }
        .alert(tr("删除会话？"),isPresented:$deleting) {
            Button(tr("取消"),role:.cancel) {}
            Button(tr("删除"),role:.destructive) { if let handle=selected {
                perform { try await session.deleteTavernSession(handle);doc=nil;selected=nil;try await reload() }
            } }
        }
        #if os(macOS)
        .frame(minWidth:460,minHeight:400)
        #endif
    }
}
