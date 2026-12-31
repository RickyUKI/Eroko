import ParkCore
import SwiftUI

/// The field's purpose must stay visible after a saved value replaces its placeholder.
struct TavernTextInput: View {
    let title: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("", text: $text, axis: .vertical)
                .lineLimit(1...8).accessibilityLabel(title)
        }.padding(.vertical, 4)
    }
}

@MainActor struct TavernServicePage:View {
    let session:ProgressSession
    let library:SourceLibrary?
    let tr:(String)->String
    var returnOnSave = false
    @Environment(\.dismiss) private var dismiss
    @State private var form=TavernServiceSettings()
    @State private var key=""
    @State private var temperature=""
    @State private var maxTokens=""
    @State private var contextTokens=""
    @State private var clear=false
    @State private var ready=false
    @State private var saving=false
    @State private var notice:String?
    @State private var choices:[String]=[]
    @State private var job:Task<Void,Never>?
    private func load() async {
        do {
            let settings = try await session.tavernServiceSettings()
            try Task.checkCancellation()
            form = settings
            temperature=String(form.temperature);maxTokens=String(form.maxTokens);contextTokens=String(form.contextTokens)
            key="";clear=false;ready=true;notice=nil
        } catch { if !Task.isCancelled {notice="加载失败"} }
    }
    private func save() async {
        guard !saving, job == nil else { return }
        guard let t = Double(temperature), t.isFinite, let out = Int(maxTokens),
              let ctx = Int(contextTokens) else { notice = "模型配置无效"; return }
        saving=true;defer {saving=false}
        var value=form;value.temperature=t;value.maxTokens=out;value.contextTokens=ctx
        do {
            form = try await session.saveTavernService(value, key: key, clear: clear)
            key = ""; clear = false
            if returnOnSave { dismiss() } else { notice = "已保存" }
        }
        catch { if !Task.isCancelled {notice="保存失败，请重试"} }
    }
    private func models() {
        guard let library, job == nil, !saving else { return }
        choices=[];notice=nil
        job=Task { defer { job=nil }
            do {
                let found=try await session.tavernServiceModels(library,endpoint:form.endpoint,key:key,clear:clear)
                try Task.checkCancellation();choices=found;if found.isEmpty {notice="未找到可用模型"}
            } catch {if !Task.isCancelled {notice="获取模型失败，请检查接口地址和密钥"}}
        }
    }
    private func setting(_ title: String, value: Binding<String>) -> some View {
        HStack(spacing: 12) {
            Text(tr(title)).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            TextField(tr(title), text: value)
                .multilineTextAlignment(.trailing).monospacedDigit()
                .frame(minWidth: 68)
        }
    }

    var body:some View {
        VStack(alignment:.leading) {
            ParkTitleBar(backTitle: tr("返回"), title: tr("AI 服务设置")) { job?.cancel(); dismiss() }
                .disabled(saving)
            if ready {
                Form {
                    Section {
                        TextField(tr("接口地址"), text: $form.endpoint)
                            .accessibilityIdentifier("tavern-service-endpoint")
                            .textContentType(.URL).autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            #endif
                        SecureField("API Key", text: $key).privacySensitive().autocorrectionDisabled()
                        if form.hasKey { Toggle(tr("清除已保存的密钥"), isOn: $clear) }
                    } header: {
                        Label(tr("接口地址"), systemImage: "network")
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(tr("留空保留已保存的密钥；更换服务地址时需重新填写。"))
                            Text(tr("酒馆需要自行配置兼容 OpenAI 的 AI 服务；对话内容会发送到所选服务。"))
                        }
                    }
                    Section {
                        TextField(tr("模型名称"), text: $form.model).autocorrectionDisabled()
                            .accessibilityIdentifier("tavern-service-model")
                        Button(action: models) {
                            Label(tr("获取模型"), systemImage: "arrow.down.circle")
                        }.disabled(form.endpoint.isEmpty || library == nil)
                        if !choices.isEmpty {
                            Menu {
                                ForEach(choices,id: \.self) { name in
                                    Button(name) { form.model = name; choices = [] }
                                }
                            } label: {
                                TavernPickerLabel(title: tr("选择模型"), icon: "cpu")
                            }.buttonStyle(.plain).menuIndicator(.hidden).parkListRow()
                        }
                    } header: { Label(tr("模型名称"), systemImage: "cpu") }
                    Section(tr("系统 Prompt")) {
                        TextField(tr("系统 Prompt"), text: $form.prompt, axis: .vertical).lineLimit(3...12)
                        setting("温度", value: $temperature)
                        setting("最大输出 Token 数", value: $maxTokens)
                        setting("上下文 Token 数", value: $contextTokens)
                    }
                }.formStyle(.grouped).parkListSpacing().disabled(saving || job != nil)
                Button { Task { await save() } } label: {
                    Label(tr("保存"), systemImage: "checkmark").frame(maxWidth: .infinity)
                }.parkPrimary().tint(NextTheme.accent).disabled(saving || job != nil)
                    .erokoColumn()
            } else if notice != nil {
                Button(tr("重试")) { Task { await load() } }.parkSecondary().padding(.horizontal, ParkGap.page)
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            if job != nil { HStack { ProgressView(); Button(tr("取消")) { job?.cancel() } }.padding(.horizontal, ParkGap.page) }
            if let notice { Text(tr(notice)).font(.footnote).padding(.horizontal, ParkGap.page) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .nextCanvas().interactiveDismissDisabled(saving).task {await load()}.onDisappear {job?.cancel();key=""}
        .onChange(of: form.endpoint) { choices = []; notice = nil }
        .onChange(of: key) { choices = [] }
        .onChange(of: clear) { choices = [] }
        #if os(macOS)
        .frame(minWidth:480,minHeight:520)
        #endif
    }
}

/// The calling panel owns its draft. Returning from settings only reloads the service.
@MainActor struct TavernAIForm<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let session: ProgressSession
    let tr: (String) -> String
    let locked: Bool
    let disclosure: String
    @ViewBuilder let content: (String) -> Content
    @State private var service: TavernServiceSettings?
    @State private var showingSettings = false
    @State private var failed = false
    @State private var revision = 0

    private func reload() {
        service = nil
        failed = false
        revision += 1
    }

    var body: some View {
        Group {
            if failed {
                ScrollView {
                    ParkEmptyState(icon: "arrow.clockwise", title: tr("加载失败"),
                                   actionTitle: tr("重试"), action: reload).tint(NextTheme.accent)
                }
            } else if let service {
                if service.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScrollView {
                        ParkEmptyState(icon: "sparkles", title: tr("请先配置 AI 服务"),
                                       detail: tr("请设置兼容 OpenAI 的接口地址和模型，再开始创作或对话。"),
                                       actionTitle: tr("AI 服务设置"), action: { showingSettings = true })
                            .tint(NextTheme.accent)
                    }
                } else {
                    Form {
                        Section {
                            Button { showingSettings = true } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: service.model).font(.body)
                                        Text(verbatim: service.endpoint).font(.footnote).foregroundStyle(.secondary)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                    Image(systemName: "slider.horizontal.3").foregroundStyle(NextTheme.tint(scheme))
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).parkListRow(.large).disabled(locked)
                                .accessibilityLabel(tr("AI 服务设置"))
                                .accessibilityValue(service.model + " " + service.endpoint)
                        } header: {
                            Text(tr("AI 服务设置"))
                        } footer: {
                            Text(tr(disclosure).replacingOccurrences(of: "{host}",
                                with: URL(string: service.endpoint)?.host ?? tr("你配置的 AI 服务")))
                        }
                        content(service.endpoint)
                    }.formStyle(.grouped).parkListSpacing().scrollDismissesKeyboard(.interactively)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: revision) {
            guard service == nil, !failed else { return }
            do {
                let value = try await session.tavernServiceSettings()
                try Task.checkCancellation()
                service = value
            } catch { if !Task.isCancelled { failed = true } }
        }
        .sheet(isPresented: $showingSettings, onDismiss: reload) {
            TavernServicePage(session: session, library: InstalledSources.library, tr: tr, returnOnSave: true)
        }
    }
}

@MainActor struct TavernFieldPanel:View {
    let session:ProgressSession
    let original:String
    let tr:(String)->String
    let accept:(String)->Bool
    @Environment(\.dismiss) private var dismiss
    @State private var direction=""
    @State private var preview:String?
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    private func generate(_ endpoint: String){
        guard task == nil else { return }
        guard let library = InstalledSources.library else { failure = "加载失败"; return }
        preview=nil;failure=nil
        task=Task {defer{task=nil}
            do {
                let text=try await session.generateTavernField(library,endpoint:endpoint,original:original,direction:direction)
                try Task.checkCancellation();preview=text
            }catch{if !Task.isCancelled{failure="生成失败，请检查模型连接后重试"}}
        }
    }
    var body: some View {
        ErokoSheet(title: tr("AI 创作"), closeTitle: tr("关闭"), close: { task?.cancel(); dismiss() }) {
            EmptyView()
        } content: {
            TavernAIForm(session: session, tr: tr, locked: task != nil,
                         disclosure: "生成时，创作要求和编辑中的内容会发送给 {host}。") { endpoint in
                Section {
                    if !original.isEmpty {
                        DisclosureGroup(tr("当前编辑内容")) {
                            Text(verbatim: original).textSelection(.enabled)
                        }
                    }
                    TextField(tr("描述你想创作的内容"), text: $direction, axis: .vertical)
                        .lineLimit(3...10).disabled(task != nil)
                    if task != nil {
                        Button { task?.cancel() } label: {
                            HStack { ProgressView(); Text(tr("停止生成")) }
                        }
                    } else {
                        Button { generate(endpoint) } label: {
                            Label(tr("生成草稿"), systemImage: "sparkles")
                        }.disabled(direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let failure { Text(tr(failure)).foregroundStyle(.red) }
                }
                if let text = preview {
                    Section(tr("草稿")) {
                        Text(verbatim: text).lineSpacing(5).textSelection(.enabled)
                        Button(tr("应用")) {
                            if accept(text) { dismiss() } else { failure = "保存失败，请重试" }
                        }
                    }
                }
            }
        }.onChange(of: direction) { preview = nil; failure = nil }.onDisappear { task?.cancel() }
        #if os(macOS)
        .frame(minWidth:440,minHeight:340)
        #endif
    }
}

@MainActor struct TavernProposalPanel:View {
    let session:ProgressSession
    let kind,original:String
    let tr:(String)->String
    let accept:(TavernProposalDraft,Set<String>)->Bool
    @Environment(\.dismiss) private var dismiss
    @State private var free=""
    @State private var structured=false
    @State private var fields:[String:String]=[:]
    @State private var outline:String?
    @State private var proposal:TavernProposalDraft?
    @State private var rows:[TavernProposalDraft.Row]=[]
    @State private var omitted=Set<String>()
    @State private var job:Task<Void,Never>?
    @State private var error:String?
    private var names:[String] {kind=="character" ? ["名称","作者","标签","描述","性格","场景","系统提示词","后置指令","开场白","示例对话","其他开场白"] : ["名称","描述","世界书词条"]}
    private var brief:String {
        structured ? names.compactMap {n in let v=(fields[n] ?? "").trimmingCharacters(in:.whitespacesAndNewlines);return v.isEmpty ? nil : tr(n)+"："+v }.joined(separator:"\n\n") : free
    }
    private func reset(){proposal=nil;rows=[];omitted=[]}
    private var hasBrief: Bool {
        !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func generate(_ endpoint: String, outlineOnly: Bool) {
        guard job == nil, hasBrief else { return }
        guard let library = InstalledSources.library else { error = "加载失败"; return }
        let input = brief
        reset()
        error = nil
        job = Task {
            defer { job = nil }
            do {
                if outlineOnly {
                    let text = try await session.generateTavernOutline(library, endpoint: endpoint, brief: input)
                    try Task.checkCancellation()
                    outline = text
                } else {
                    let result = try await session.proposeTavernResource(
                        library, endpoint: endpoint, kind: kind, original: original, brief: input)
                    try Task.checkCancellation()
                    rows = try result.changes()
                    proposal = result
                }
            } catch { if !Task.isCancelled { self.error = "生成失败，请检查模型连接后重试" } }
        }
    }

    private var editor: some View {
        Section(tr(kind == "character" ? "角色卡" : "世界书")) {
            DisclosureGroup(tr("当前编辑内容")) {
                Text(verbatim: original).font(.caption).textSelection(.enabled)
            }
            Picker(tr("输入方式"), selection: $structured) {
                Text(tr("自然语言")).tag(false)
                Text(tr("结构化输入")).tag(true)
            }.pickerStyle(.segmented)
            if structured {
                ForEach(names, id: \.self) { name in
                    TavernTextInput(title: tr(name), text: Binding(
                        get: { fields[name] ?? "" }, set: { fields[name] = $0 }))
                }
            } else {
                TextField(tr("描述你想创作的内容"), text: $free, axis: .vertical).lineLimit(3...12)
            }
        }.disabled(job != nil)
    }

    private var outlineEditor: some View {
        Section(tr("生成世界书大纲")) {
            TextEditor(text: Binding(get: { outline ?? "" }, set: { outline = $0 }))
                .frame(minHeight: 90).accessibilityLabel(tr("生成世界书大纲"))
            ParkAdaptiveActions {
                Button {
                    guard let selected = outline else { return }
                    free = selected
                    structured = false
                    outline = nil
                } label: {
                    ErokoCommand(title: tr("应用"), icon: "checkmark")
                        .frame(maxWidth: .infinity).contentShape(Rectangle())
                }.disabled((outline ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button { outline = nil } label: {
                    ErokoCommand(title: tr("取消"), icon: "xmark")
                        .frame(maxWidth: .infinity).contentShape(Rectangle())
                }
            }.buttonStyle(.plain).parkListRow()
        }
    }

    private func actions(_ endpoint: String) -> some View {
        Section {
            if job != nil {
                Button { job?.cancel() } label: {
                    HStack { ProgressView(); Text(tr("停止生成")) }
                }
            } else {
                Button { generate(endpoint, outlineOnly: false) } label: {
                    Label(tr("生成草稿"), systemImage: "sparkles")
                }.disabled(!hasBrief)
                if kind == "lorebook" {
                    Button { generate(endpoint, outlineOnly: true) } label: {
                        Label(tr("生成世界书大纲"), systemImage: "list.bullet")
                    }.disabled(!hasBrief)
                }
            }
            if let error, proposal == nil { Text(tr(error)).foregroundStyle(.red) }
        } footer: {
            if kind == "lorebook" { Text(tr("生成大纲时仅发送创作要求。")) }
        }
    }

    private func review(_ draft: TavernProposalDraft) -> some View {
        Section(tr("草稿")) {
            ForEach(rows) { row in
                Toggle(isOn: Binding(get: { !omitted.contains(row.id) }, set: { chosen in
                    if chosen { omitted.remove(row.id) } else { omitted.insert(row.id) }
                })) {
                    VStack(alignment: .leading) {
                        Text(verbatim: row.label)
                        Text(verbatim: row.value).font(.caption).lineLimit(4)
                    }
                }
            }
            Button(tr("应用")) {
                if accept(draft, omitted) { dismiss() } else { error = "保存失败，请重试" }
            }.disabled(rows.allSatisfy { omitted.contains($0.id) })
            if let error { Text(tr(error)).foregroundStyle(.red) }
        }
    }

    var body: some View {
        ErokoSheet(title: tr("AI 创作酒馆资源"), closeTitle: tr("关闭"), close: { job?.cancel(); dismiss() }) {
            EmptyView()
        } content: {
            TavernAIForm(session: session, tr: tr, locked: job != nil,
                         disclosure: "生成时，创作要求和编辑中的内容会发送给 {host}。") { endpoint in
                editor
                if outline != nil { outlineEditor } else { actions(endpoint) }
                if let proposal { review(proposal) }
            }
        }
        .onChange(of: brief) { outline = nil; reset(); error = nil }
        .onDisappear { job?.cancel() }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 440)
        #endif
    }
}
