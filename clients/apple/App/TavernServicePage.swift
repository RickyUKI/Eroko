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
        do { form=try await session.saveTavernService(value,key:key,clear:clear);key="";clear=false;notice="已保存" }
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
            Text(tr(title)).fixedSize(horizontal: false, vertical: true)
            TextField(tr(title), text: value)
                .multilineTextAlignment(.trailing).monospacedDigit()
                .frame(minWidth: 68)
        }
    }

    var body:some View {
        VStack(alignment:.leading) {
            ParkTitleBar(backTitle: tr("返回"), title: tr("AI 服务设置")) { job?.cancel(); dismiss() }
            if ready {
                Form {
                    Section {
                        TextField(tr("接口地址"), text: $form.endpoint)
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
        .nextCanvas().task {await load()}.onDisappear {job?.cancel();key=""}
        .onChange(of: form.endpoint) { choices = []; notice = nil }
        .onChange(of: key) { choices = [] }
        .onChange(of: clear) { choices = [] }
        #if os(macOS)
        .frame(minWidth:480,minHeight:520)
        #endif
    }
}

@MainActor struct TavernFieldPanel:View {
    let session:ProgressSession
    let original:String
    let tr:(String)->String
    let accept:(String)->Bool
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint=""
    @State private var direction=""
    @State private var preview:String?
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    private func generate(){
        guard task==nil,let library=InstalledSources.library else{return}
        preview=nil;failure=nil
        task=Task {defer{task=nil}
            do {
                let text=try await session.generateTavernField(library,endpoint:endpoint,original:original,direction:direction)
                try Task.checkCancellation();preview=text
            }catch{if !Task.isCancelled{failure="生成失败，请检查模型连接后重试"}}
        }
    }
    var body:some View {
        VStack(alignment:.leading){
            ParkTitleBar(backTitle: tr("返回"), title: tr("AI 创作")) { task?.cancel(); dismiss() }
            ScrollView {
              VStack(alignment: .leading, spacing: 14) {
              if !endpoint.isEmpty {
                Label(endpoint, systemImage: "network").font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(tr("酒馆需要自行配置兼容 OpenAI 的 AI 服务；对话内容会发送到所选服务。")).font(.caption)
                DisclosureGroup(tr("内容")) { Text(verbatim: original).textSelection(.enabled) }.erokoPanel()
                TextField(tr("描述你想创作的内容"), text: $direction, axis: .vertical).lineLimit(3...10).erokoPanel().disabled(task != nil)
                if task != nil {
                    Button { task?.cancel() } label: {
                        HStack { ProgressView(); Text(tr("停止生成")) }.frame(maxWidth: .infinity)
                    }.parkSecondary().controlSize(.large)
                } else {
                    Button(action: generate) {
                        Label(tr("生成草稿"), systemImage: "sparkles").frame(maxWidth: .infinity)
                    }.parkPrimary().disabled(direction.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
                if let text=preview{
                    Text(verbatim: text).lineSpacing(5).textSelection(.enabled).erokoPanel()
                    Button {
                        if accept(text){dismiss()}else{failure="保存失败，请重试"}
                    } label: {
                        Label(tr("应用"), systemImage: "checkmark").frame(maxWidth: .infinity)
                    }.parkPrimary()
                }
              }
              if let failure { Text(tr(failure)).foregroundColor(.red) }
              }.erokoColumn()
            }
        }.nextCanvas().task {
            do {endpoint=try await session.tavernServiceSettings().endpoint
                if endpoint.isEmpty {failure="请先在酒馆设置中配置 AI 服务"}
            }catch{if !Task.isCancelled{failure="加载失败"}}
        }.onChange(of: direction) { preview = nil }.onDisappear{task?.cancel()}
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
    @State private var endpoint=""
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
    var body:some View {
        VStack(alignment:.leading){
            ParkTitleBar(backTitle: tr("返回"), title: tr("AI 创作酒馆资源")) { job?.cancel(); dismiss() }
            Form{
                Text(tr("酒馆需要自行配置兼容 OpenAI 的 AI 服务；对话内容会发送到所选服务。"))
                Text(tr("接口地址")+": "+endpoint)
                DisclosureGroup(tr("内容")){Text(original).font(.caption).textSelection(.enabled)}
                Picker(tr("内容"),selection:$structured){Text(tr("自然语言")).tag(false);Text(tr("结构化输入")).tag(true)}.pickerStyle(.segmented)
                if structured{
                    ForEach(names,id:\.self) { n in
                        TavernTextInput(title: tr(n), text: Binding(get: { fields[n] ?? "" }, set: { fields[n] = $0 }))
                    }
                }else{TextField(tr("描述你想创作的内容"), text: $free, axis: .vertical).lineLimit(3...12)}
                if kind=="lorebook"{
                    Button(tr("生成世界书大纲")){
                        guard let library=InstalledSources.library else{return}
                        outline=nil;reset();error=nil
                        let input=brief
                        job=Task{defer{job=nil}
                            do{let text=try await session.generateTavernOutline(library,endpoint:endpoint,brief:input)
                                try Task.checkCancellation();outline=text
                            }catch{if !Task.isCancelled{self.error="生成失败，请检查模型连接后重试"}}
                        }
                    }.disabled(brief.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || endpoint.isEmpty)
                    if outline != nil{
                        TextEditor(text:Binding(get:{outline ?? ""},set:{outline=$0})).frame(minHeight:90)
                        ParkAdaptiveActions {
                            Button {
                                guard let selected=outline else{return};free=selected;structured=false;outline=nil
                            } label: {
                                ErokoCommand(title: tr("应用"), icon: "checkmark")
                                    .frame(maxWidth: .infinity).contentShape(Rectangle())
                            }.disabled((outline ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                            Button { outline=nil } label: {
                                ErokoCommand(title: tr("取消"), icon: "xmark")
                                    .frame(maxWidth: .infinity).contentShape(Rectangle())
                            }
                        }.buttonStyle(.plain).parkListRow()
                    }
                }
                Button(tr("生成草稿")){
                    guard let library=InstalledSources.library else{return}
                    reset();error=nil
                    job=Task{defer{job=nil}
                        do{
                            let result=try await session.proposeTavernResource(library,endpoint:endpoint,kind:kind,original:original,brief:brief)
                            try Task.checkCancellation();rows=try result.changes();proposal=result
                        }catch{if !Task.isCancelled{self.error="生成失败，请检查模型连接后重试"}}
                    }
                }.disabled(brief.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || endpoint.isEmpty || outline != nil)
                if let proposal{
                    ForEach(rows){row in
                        Toggle(isOn:Binding(get:{!omitted.contains(row.id)},set:{chosen in if chosen{omitted.remove(row.id)}else{omitted.insert(row.id)}})){
                            VStack(alignment:.leading){Text(row.label);Text(row.value).font(.caption).lineLimit(4)}
                        }
                    }
                    Button(tr("应用")){if accept(proposal,omitted){dismiss()}else{error="保存失败，请重试"}}
                        .disabled(rows.allSatisfy{omitted.contains($0.id)})
                }
            }.formStyle(.grouped).parkListSpacing().disabled(job != nil)
            if job != nil{HStack{ProgressView();Button(tr("取消")){job?.cancel()}}}
            if let error{Text(tr(error)).foregroundColor(.red)}
        }.nextCanvas().task{
            do{endpoint=try await session.tavernServiceSettings().endpoint;if endpoint.isEmpty{error="请先在酒馆设置中配置 AI 服务"}}
            catch{if !Task.isCancelled{self.error="加载失败"}}
        }.onChange(of: brief) { outline = nil; reset() }.onDisappear{job?.cancel()}
        #if os(macOS)
        .frame(minWidth:480,minHeight:440)
        #endif
    }
}
