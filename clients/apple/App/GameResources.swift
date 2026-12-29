import ParkCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor private func copyGameField(_ value: String) {
  #if os(macOS)
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(value, forType: .string)
  #else
  UIPasteboard.general.string = value
  #endif
}

@MainActor struct GameResourcePage: View {
  let session: ProgressSession
  let library: SourceLibrary
  let work: LibraryWork
  let tr: (String) -> String
  let back: () -> Void
  @Environment(DownloadQueue.self) private var queue
  @Environment(\.openURL) private var openURL
  @State private var list: GameResourceList?
  @State private var attempt = 0
  @State private var current: Choice?
  @State private var consent: Choice?
  @State private var resolved: ResolvedGameResource?
  @State private var failure: String?
  @State private var busy = false
  @State private var resolving: Task<Void, Never>?
  @State private var copied: String?
  @State private var openFailed = false
  @State private var search = ""
  @Environment(\.colorScheme) private var scheme

  private func matches(_ resource: SiteGameResource) -> Bool {
    let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
    if term.isEmpty { return true }
    let names = [resource.title, resource.version] + resource.platforms + resource.languages
    return names.contains { $0.localizedStandardContains(term) }
  }

  private struct Choice: Equatable {
    let resource: String
    let channel: SiteGameResource.Channel
    static func == (a: Self, b: Self) -> Bool { a.resource == b.resource && a.channel.id == b.channel.id }
  }
  private func choose(_ choice: Choice) {
    guard !busy, let list else { return }
    if current == choice && resolved != nil && failure == nil {
      current = nil
      resolved = nil
      copied = nil
      openFailed = false
      return
    }
    guard choice.channel.requiresReply else { resolve(choice, list: list); return }
    busy = true
    resolving = Task {
      let remembered = (try? await session.remembersGameReply(source: work.source)) == true
      guard !Task.isCancelled else { return }
      busy = false
      if remembered { resolve(choice, list: list) } else { consent = choice }
    }
  }

  private func resolve(_ value: Choice, list: GameResourceList, remember: Bool = false) {
    guard !busy else { return }
    copied = nil
    openFailed = false
    resolved = nil
    failure = nil
    current = value
    busy = true
    resolving = Task {
      defer { if !Task.isCancelled { busy = false } }
      do {
        if remember { try await session.rememberGameReply(source: work.source) }
        try Task.checkCancellation()
        let result = try await session.resolveGameChannel(list, resource: value.resource, channel: value.channel,
          confirmedReply: value.channel.requiresReply ? value.channel.replyText : nil)
        try Task.checkCancellation()
        resolved = result
      } catch { if !Task.isCancelled { failure = "加载失败" } }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ParkTitleBar(backTitle: tr("返回"), title: tr("游戏资源"), back: back)
      List {
        HStack(spacing: 14) {
          ParkGlyph(name: "gamecontroller.fill", tint: NextTheme.tint(scheme), size: 50)
          Text(work.title).font(.title3.bold()).lineLimit(4)
        }.padding(.vertical, 8)
        if let list {
          let filtered = list.entries.filter(matches)
          if list.entries.count > 3 || !search.isEmpty {
            ParkSearchField(title: tr("搜索"), text: $search, clearTitle: tr("清空"), submit: {})
              .disabled(busy).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
          }
          if filtered.isEmpty {
            ParkEmptyState(icon: "shippingbox", title: tr(list.entries.isEmpty ? "暂无游戏资源" : "没有匹配的记录"))
          }
          ForEach(filtered) { resource in
            Section {
              VStack(alignment: .leading, spacing: 10) {
              Text(resource.title.isEmpty ? resource.id : resource.title).font(.headline)
              let metadata = ([resource.version,resource.size] + resource.platforms + resource.languages).filter { !$0.isEmpty }
              if !metadata.isEmpty {
                ParkFlowLayout {
                  ForEach(metadata.indices, id: \.self) { i in
                    Text(metadata[i]).font(.footnote.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 5)
                      .background(NextTheme.tint(scheme).opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                  }
                }
              }
              Label(tr(resource.testStatus == "tested" ? "原站标记已测试" : resource.testStatus == "untested" ? "未测试" : "未提供测试状态"),
                    systemImage: resource.testStatus == "tested" ? "checkmark.seal" : "info.circle")
                .font(.footnote).foregroundStyle(.secondary)
              if !resource.notes.isEmpty { Text(resource.notes).font(.subheadline).lineSpacing(4).textSelection(.enabled) }
              if resource.expired { Label(tr("已失效"), systemImage: "exclamationmark.circle").foregroundStyle(.red) }
              }.padding(.vertical, 8)
              ForEach(resource.channels) { channel in
                let choice = Choice(resource: resource.id, channel: channel)
                Button { choose(choice) } label: {
                  HStack(spacing: 12) {
                    Image(systemName: channel.requiresReply ? "bubble.left" : "link")
                      .foregroundStyle(NextTheme.tint(scheme)).frame(width: 30)
                    Text(channel.label.isEmpty ? channel.id : channel.label)
                      .font(.body).multilineTextAlignment(.leading)
                    Spacer()
                    if current == choice && busy { ProgressView() }
                    else { Image(systemName: current == choice && resolved != nil ? "chevron.down" : "chevron.forward")
                      .font(.footnote.bold()).foregroundStyle(.secondary) }
                  }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).parkListRow().disabled(resource.expired || busy)
                if current == Choice(resource:resource.id,channel:channel), let resolved {
                  fields(resolved, resource:resource, channel:channel.id)
                }
              }
            }
          }
          GameQueueRows(session:session, source:work.source, work:work.workId, tr:tr)
        }
        if (busy && current == nil) || (list == nil && failure == nil) { ProgressView().frame(maxWidth: .infinity) }
        if let failure {
          Label(tr(failure), systemImage: "exclamationmark.circle")
          Button(tr("重试")) {
            if let current {
              choose(current)
            } else { attempt += 1 }
          }.parkSecondary()
        }
      }.parkInsetList()
    }.nextCanvas()
    .task(id: attempt) {
      failure = nil
      do {
        let result = try await session.gameResources(library,source:work.source,work:work.workId)
        try Task.checkCancellation()
        list = result
      } catch { if !Task.isCancelled { failure = "加载失败" } }
    }
    .onDisappear { resolving?.cancel(); resolving = nil; busy = false }
    .alert(tr("以你的账号发帖？"), isPresented: Binding(get:{consent != nil}, set:{if !$0 { consent=nil }}), presenting: consent) { choice in
      Button(tr("取消"), role:.cancel) {}
      Button(tr("回复并获取链接")) { if let list { resolve(choice, list: list) } }
      Button(tr("回复并获取链接") + " · " + tr("这个站点不再询问")) {
        if let list { resolve(choice, list: list, remember: true) }
      }
    } message: { choice in
      Text(tr("{site}要求回复后才显示下载链接。继续会用你的账号在下面的帖子里公开回复。")
        .replacingOccurrences(of: "{site}", with: work.source) + "\n" + work.title + "\n" + choice.channel.replyText)
    }
  }

  @ViewBuilder private func fields(_ result: ResolvedGameResource, resource: SiteGameResource, channel: String) -> some View {
    let data = result.fields
    if data.confirmRequired == true {
      Text(tr("请在站点页面中完成确认后继续"))
      if let original=data.original, let url=URL(string:original) { Link(tr("去确认"), destination:url) }
    } else {
      ForEach(Array((data.urls ?? []).enumerated()), id: \.offset) { index, value in
        VStack(alignment: .leading, spacing: 10) {
          Text(value).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            .privacySensitive().padding(.vertical, 6)
          ParkAdaptiveActions {
            if data.direct != true, let url = URL(string: value) {
              Button { openURL(url) { accepted in openFailed = !accepted } } label: {
                Label(tr("打开链接"), systemImage: "safari")
              }
              .accessibilityHint(Text(tr("链接 {number}").replacingOccurrences(of:"{number}", with:String(index + 1))))
              .accessibilityIdentifier("game-link-" + String(index + 1))
            }
            copyButton("复制",value)
          }.buttonStyle(FilePanelButtonStyle())
          let codes=data.extractionCodes ?? []
          let code=codes.indices.contains(index) && !codes[index].isEmpty ? codes[index] : data.extractionCode ?? ""
          if !code.isEmpty {
            Text(tr("提取码")+" · "+code).privacySensitive()
            copyButton("复制提取码",code).buttonStyle(FilePanelButtonStyle())
          }
        }
      }
      if let password=data.archivePassword, !password.isEmpty {
        Text(tr("解压密码")+" · "+password).privacySensitive()
        copyButton("复制解压密码",password).buttonStyle(FilePanelButtonStyle())
      }
      if openFailed { Text(tr("无法打开链接，请复制后手动打开")) }
      copyButton("复制全部", combinedFields(data, title:work.title)).buttonStyle(FilePanelButtonStyle())
      if data.direct == true {
        Button {
          busy=true
          Task {
            defer { busy=false }
            do {
              try await queue.enqueueGame(result,key:[work.source,work.workId,resource.id,channel],title:work.title,fallback:session)
              resolved=nil
            } catch { failure="下载失败" }
          }
        } label: { Label(tr("直链下载"), systemImage: "arrow.down.circle").frame(maxWidth: .infinity) }
          .parkPrimary().disabled(busy)
      }
    }
    Button { resolved=nil;current=nil;copied=nil;openFailed=false } label: {
      Label(tr("完成"), systemImage: "checkmark.circle").frame(maxWidth: .infinity)
    }.parkSecondary().controlSize(.large)
  }
  private func combinedFields(_ fields: ResolvedGameResource.Fields, title: String) -> String {
    var lines = [title]
    let codes = fields.extractionCodes ?? []
    for (index, url) in (fields.urls ?? []).enumerated() {
      let label = tr("链接 {number}").replacingOccurrences(of:"{number}", with:String(index + 1))
      lines += ["",label + ": " + url]
      let code = codes.indices.contains(index) && !codes[index].isEmpty ? codes[index] : fields.extractionCode ?? ""
      if !code.isEmpty { lines.append(tr("提取码") + ": " + code) }
    }
    if let password = fields.archivePassword, !password.isEmpty { lines += ["",tr("解压密码") + ": " + password] }
    return lines.joined(separator:"\n")
  }
  private func copyButton(_ key:String,_ value:String) -> some View {
    Button { copyGameField(value); copied = value } label: {
      Label { Text(tr(copied == value ? "已复制" : key)) } icon: {
        Image(systemName: copied == value ? "checkmark" : "doc.on.doc")
          .foregroundStyle(copied == value ? ParkTone.mint : ParkTone.ocean)
      }
    }
  }
}

@MainActor struct GameQueueRows: View {
  let session: ProgressSession
  var source: String?
  var work: String?
  var media: String?
  var status: Int32?
  var showEmpty = false
  let tr: (String) -> String
  @Environment(DownloadQueue.self) private var queue
  @Environment(\.scenePhase) private var phase
  @State private var records: [GameDownloadRecord]?
  @State private var failed = false
  @State private var retry = 0
  private var visible: [GameDownloadRecord] {
    (records ?? []).filter { (source==nil || $0.item.source==source) && (work==nil || $0.item.id==work) &&
      (media==nil || media=="game") && (status==nil || status==$0.statusCode) }
  }
  private struct Refresh: Equatable { let revision,retry:Int; let active:Bool }
  var body: some View {
    let rows = visible
    Section {
      if records == nil && !failed { ProgressView() }
      ForEach(rows) { row in GameDownloadRow(session:session,row:row,tr:tr) }
      if showEmpty && records != nil && rows.isEmpty && !failed {
        ParkEmptyState(icon: "arrow.down.circle", title: tr("没有下载任务")).frame(maxWidth: .infinity, minHeight: 200)
      }
      if failed {
        Text(tr("加载失败")); Button(tr("重试")) { retry += 1 }
      }
    }.task(id:Refresh(revision:queue.revision,retry:retry,active:phase == .active)) {
      guard phase == .active else { return }
      do {
        while true {
          let next=try await session.gameDownloads()
          try Task.checkCancellation()
          records=next;failed=false
          if !next.contains(where: { $0.active }) { break }
          try await Task.sleep(nanoseconds:750_000_000)
        }
      } catch { if !Task.isCancelled { failed=true } }
    }
  }
}

@MainActor private struct GameDownloadRow: View {
  let session: ProgressSession
  let row: GameDownloadRecord
  let tr: (String) -> String
  @Environment(DownloadQueue.self) private var queue
  @State private var busy=false
  @State private var failed=false
  @State private var copied=false
  @Environment(\.colorScheme) private var scheme
  private var stateLabel: String {
    tr(row.missing ? "本地文件已被删除" : ["queued":"等待下载", "running":"下载中", "paused":"已暂停",
         "failed":"下载失败", "done":"下载完成"][row.status] ?? "下载失败")
  }

  private var stateIcon: String {
    if row.missing || row.status == "failed" { return "exclamationmark.circle" }
    if row.active { return "arrow.down.circle" }
    return row.status == "done" ? "checkmark.circle" : "pause.circle"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        Label(stateLabel, systemImage: stateIcon)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(row.missing || row.status == "failed" ? Color.red : NextTheme.tint(scheme))
        Spacer(minLength: 0)
        if busy { ProgressView() }
        else if let bytes = row.bytes {
          Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))
            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
      }
      Text(row.item.title ?? row.item.id).font(.headline).lineLimit(3)
      Text(row.filename).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
      if row.active, let total = row.total, let fraction = NextEngine.progress(done: row.bytes ?? 0, total: total) {
        ProgressView(value: fraction).progressViewStyle(.linear).tint(NextTheme.tint(scheme))
      }
      if let code = row.extractionCode, !code.isEmpty {
        Text(tr("提取码") + " · " + code).textSelection(.enabled).privacySensitive()
      }
      if let password = row.archivePassword, !password.isEmpty {
        Text(tr("解压密码") + " · " + password).textSelection(.enabled).privacySensitive()
      }
      Divider()
      ParkAdaptiveActions(maxColumns: 2) {
        if row.active {
          Button { change("pause") } label: { Label(tr("取消下载"), systemImage: "pause.circle") }
        } else {
          if row.status == "done", !row.missing, let file = row.file {
            Button { copyGameField(file); copied = true } label: {
              Label(tr(copied ? "已复制" : "复制文件路径"), systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            VStack {
              SavedFileExportButton(url: URL(fileURLWithPath: file), filename: row.filename, label: tr("导出游戏文件"), tr: tr)
            }
            FileShareButton(url: URL(fileURLWithPath: file), label: tr("分享"))
          } else {
            Button { change("resume") } label: { Label(tr("重新下载"), systemImage: "arrow.clockwise") }
          }
          Button { change("remove") } label: {
            Label(tr("移除任务（保留文件）"), systemImage: "minus.circle").foregroundStyle(.red)
          }
        }
      }.buttonStyle(FilePanelButtonStyle())
      if failed { Text(tr("操作失败，请重试")).foregroundStyle(.red) }
    }.erokoPanel().buttonStyle(.borderless).disabled(busy)
  }
  private func change(_ action:String) {
    guard !busy else { return }
    busy=true
    Task {
      defer { busy=false }
      do { try await queue.changeGame(row,action:action,fallback:session);failed=false } catch { failed=true }
    }
  }
}

/// File actions also appear as inline controls in download and backup rows.
/// Only standalone action stacks should expand the button across the panel.
struct FilePanelButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.body.weight(.semibold)).multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.horizontal, 16).padding(.vertical, 3)
      .frame(maxWidth: .infinity, minHeight: 50)
      .contentShape(Capsule())
      .parkFilterPill(active: configuration.isPressed)
  }
}

#if os(macOS)
@MainActor struct FileShareButton: NSViewRepresentable {
  let url: URL
  let label: String
  final class Coordinator: NSObject {
    var url: URL
    init(url: URL) { self.url = url }
    @MainActor @objc func show(_ button: NSButton) {
      NSSharingServicePicker(items: [url]).show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator(url: url) }
  func makeNSView(context: Context) -> NSButton {
    NSButton(title: label, target: context.coordinator, action: #selector(Coordinator.show(_:)))
  }
  func updateNSView(_ button: NSButton, context: Context) {
    button.title = label
    context.coordinator.url = url
  }
}
#else
@MainActor struct FileShareButton: View {
  let url: URL
  let label: String
  @State private var sharing = false
  var body: some View {
    Button { sharing = true } label: {
      Label(label, systemImage: "square.and.arrow.up").frame(minHeight: 44).contentShape(Rectangle())
    }.sheet(isPresented: $sharing) { FileActivityView(url: url) { sharing = false } }
  }
}
private struct FileActivityView: UIViewControllerRepresentable {
  let url: URL
  let finished: () -> Void
  func makeUIViewController(context: Context) -> UIActivityViewController {
    let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    controller.completionWithItemsHandler = { _, _, _, _ in finished() }
    return controller
  }
  func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif

@MainActor struct SavedFileExportButton: View {
  let url: URL
  let filename: String
  let label: String
  let tr: (String) -> String
  @State private var busy = false
  @State private var failed = false
  @State private var exporting = false
  var body: some View {
    Button { export(url) } label: {
      Label(label, systemImage: "folder").fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 44).contentShape(Rectangle())
    }.disabled(busy)
      #if os(iOS)
      .sheet(isPresented: $exporting) { GameExportPicker(url: url) }
      #endif
    if failed { Text(tr("操作失败，请重试")) }
  }
  private func export(_ url:URL) {
    #if os(macOS)
    guard let window=NSApp.keyWindow else {failed=true;return}
    let panel=NSSavePanel()
    panel.nameFieldStringValue=filename
    panel.beginSheetModal(for:window) { response in
      guard response == .OK, let destination=panel.url else { return }
      busy=true
      Task {
        defer { busy=false }
        do {
          try await Task.detached {
            if url.standardizedFileURL == destination.standardizedFileURL { return }
            let files=FileManager.default
            let temp=try files.url(for:.itemReplacementDirectory,in:.userDomainMask,appropriateFor:destination,create:true)
            defer { try? files.removeItem(at:temp) }
            let copy=temp.appendingPathComponent("export")
            try files.copyItem(at:url,to:copy)
            if files.fileExists(atPath:destination.path) { _=try files.replaceItemAt(destination,withItemAt:copy) }
            else { try files.moveItem(at:copy,to:destination) }
          }.value
          failed=false
        } catch { failed=true }
      }
    }
    #else
    exporting=true
    #endif
  }
}
#if os(iOS)
private struct GameExportPicker: UIViewControllerRepresentable {
  let url:URL
  func makeUIViewController(context:Context) -> UIDocumentPickerViewController {
    UIDocumentPickerViewController(forExporting:[url],asCopy:true)
  }
  func updateUIViewController(_ controller:UIDocumentPickerViewController,context:Context) {}
}
#endif
