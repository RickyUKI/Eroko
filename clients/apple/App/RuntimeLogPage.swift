import ParkCore
import SwiftUI
import UniformTypeIdentifiers

private struct RuntimeText: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let data: Data
    init(_ text: String) { data = Data(text.utf8) }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents:data) }
}
@MainActor @Observable private final class RuntimeLogModel {
    private(set) var report: AppleRuntimeReport?
    private(set) var presentedText = ""
    private(set) var busy = false
    var failed = false
    @ObservationIgnored private var job: Task<Void, Never>?

    enum Edit { case reload, redacted(Bool), retention(Bool), scope(AppleDebugScope) }

    func update(_ session: ProgressSession, _ edit: Edit = .reload) {
        guard !busy else { return }
        busy = true
        failed = false
        job = Task {
            defer { job = nil; busy = false }
            do {
                switch edit {
                case .reload: break
                case .scope(let scope): try await session.setDebugScope(scope)
                case .redacted(let value):
                    // Do not leave an old, less restricted export visible after a mode change.
                    presentedText = ""
                    report = nil
                    try await session.setRedactedLogs(value)
                case .retention(let value): try await session.setLogRetention(value)
                }
                let next = try await session.runtimeReport()
                try Task.checkCancellation()
                report = next
                presentedText = next.presentedText
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    func stop() { job?.cancel() }
}

@MainActor struct AppleRuntimeLogPage: View {
    let session: ProgressSession
    let tr: (String) -> String
    @Environment(\.dismiss) private var dismiss
    @State private var model = RuntimeLogModel()
    @State private var exporting = false
    @State private var document: RuntimeText?

    var body: some View {
        ErokoSheet(title: tr("运行日志"), closeTitle: tr("关闭"), close: { dismiss() }, utilityActions: true) {
            if model.busy { ProgressView() }
            else {
                Button { model.update(session) } label: { Label(tr("刷新"), systemImage: "arrow.clockwise") }
                Button {
                    document = RuntimeText(model.presentedText)
                    exporting = true
                } label: { Label(tr("导出诊断日志"), systemImage: "square.and.arrow.up") }
                .disabled(model.report == nil)
            }
        } content: {
            List {
                if model.failed {
                    Label(tr("操作失败，请重试"), systemImage: "exclamationmark.triangle")
                }
                if let report = model.report {
                    Section {
                        Menu {
                            Button(tr("仅本次开启")) { model.update(session, .scope(.currentLaunch)) }
                            Button(tr("仅下次开启")) { model.update(session, .scope(.nextLaunch)) }
                            Button(tr("关闭")) { model.update(session, .scope(.off)) }
                        } label: {
                            LabeledContent(tr("日志模式")) {
                                HStack(spacing: 6) {
                                    Text(tr(report.active ? "已开启，仅本次运行有效" : (report.scheduled ? "将在下次启动时开启" : "已关闭")))
                                        .fixedSize(horizontal: false, vertical: true)
                                    Image(systemName: "chevron.up.chevron.down").font(.footnote.bold()).accessibilityHidden(true)
                                }.foregroundStyle(.secondary)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).menuIndicator(.hidden).parkListRow()
                        .accessibilityIdentifier("runtime-log-mode")
                        Toggle(tr("脱敏模式"), isOn: Binding(get: { report.redacted },
                            set: { model.update(session, .redacted($0)) }))
                        Toggle(tr("长效日志"), isOn: Binding(get: { report.persistent },
                            set: { model.update(session, .retention($0)) }))
                    } footer: {
                        Text(tr("追加保存运行日志，达到 100 MiB 后淘汰最早记录；关闭后立即覆盖历史，仅保留本次运行的最近日志。"))
                    }
                    Section {
                        Text(verbatim: model.presentedText)
                            .font(.callout.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.parkInsetList().disabled(model.busy)
        }
        .onAppear { model.update(session) }
        .onDisappear { model.stop() }
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: "eroko-diagnostics") { result in
            if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError { model.failed = true }
            document = nil
        }
    }
}
