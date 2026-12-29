import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import ParkCore

/// Build navigation from a single pass. A malformed parent cycle must
/// never lock the reader while restoring the last opened file.
private struct ArchiveIndex {
  let nodes: [String: BundleEntry]
  let children: [String?: [BundleEntry]]
  let inline: Set<String>

  init(_ bundle: LibraryBundle) {
    var nodes: [String: BundleEntry] = [:]
    var children: [String?: [BundleEntry]] = [:]
    for node in bundle.contents.entries where nodes[node.id] == nil {
      nodes[node.id] = node
      children[node.parent, default: []].append(node)
    }
    self.nodes = nodes
    self.children = children
    self.inline = Set(bundle.contents.blocks.compactMap(\.asset))
  }

  func path(to node: BundleEntry) -> [String] {
    var parent = node.parent
    var seen: Set<String> = [node.id]
    var path: [String] = []
    while let id = parent, seen.insert(id).inserted, let folder = nodes[id] {
      path.append(id)
      parent = folder.parent
    }
    return path.reversed()
  }

  func visible(in folder: String?, query: String) -> [BundleEntry] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return (children[folder] ?? []).filter {
      (folder != nil || !inline.contains($0.id)) && (term.isEmpty || $0.name.localizedStandardContains(term))
    }
  }
}

@MainActor struct BundleReaderPage: View {
  let session: ProgressSession
  let work: LibraryWork
  let chapter: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @State private var bundle: LibraryBundle?
  @State private var index: ArchiveIndex?
  @State private var parents: [String] = []
  @State private var voiceTimeline=VoiceSequenceState()
  @State private var playOnOpen = true
  @State private var selected: BundleEntry?
  @State private var attempt = 0
  @State private var failed = false

  var body: some View {
    BundleLevel(depth: 0, path: parents, hasFile: selected != nil, pop: pop) { depth, query in
      directory(depth: depth, query: query)
    } file: {
      if let bundle, let index, let selected {
        VStack {
          asset(selected, bundle: bundle).id(selected.id)
          if selected.kind == "image" || (selected.kind == "video" && bundle.contents.kind != "voice") {
            let media = (index.children[selected.parent] ?? []).filter { ["image", "video"].contains($0.kind) }
            if let position = media.firstIndex(where: { $0.id == selected.id }), media.count > 1 {
              ErokoPager(position: position, count: media.count, tr: tr) { self.selected = media[$0] }
            }
          }
        }
      }
    }.task(id: attempt) {
      guard bundle == nil else { return }
      do {
        failed = false
        let value = try await session.openBundle(work: work, chapter: chapter)
        try Task.checkCancellation()
        let prepared = ArchiveIndex(value)
        if let id = value.selected, let node = prepared.nodes[id] {
          parents = prepared.path(to: node)
          selected = node
        }
        index = prepared
        bundle = value
      } catch { if !Task.isCancelled { failed = true } }
    }
  }

  private func closeFile() {
    selected = nil
    voiceTimeline.clear()
    playOnOpen = true
  }

  private func pop(_ depth: Int) {
    if depth == 0 { back() }
    else if depth == parents.count + 1 { closeFile() }
    else if depth == parents.count { parents.removeLast() }
  }

  private func directory(depth: Int, query: Binding<String>) -> some View {
    let parent = parents.indices.contains(depth - 1) ? parents[depth - 1] : nil
    return VStack(alignment: .leading) {
      ParkTitleBar(backTitle: tr("返回"), title: tr("目录"), back: { pop(depth) })
      if let bundle, let index {
        let children = index.visible(in: parent, query: query.wrappedValue)
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 12) {
            ErokoHeading(title: parent.flatMap { index.nodes[$0]?.name } ?? work.title,
                         icon: (parent == nil) ? "archivebox" : "folder", count: children.count)
            if !bundle.contents.complete { Label(tr("未完成"), systemImage: "clock") }
            if bundle.contents.previewOnly { Label(tr("受限内容，仅展示原站公开预览"), systemImage: "lock") }
            if (index.children[parent]?.count ?? 0) > 4 || !query.wrappedValue.isEmpty {
              ParkSearchField(title: tr("搜索"), text: query, clearTitle: tr("清空"), submit: {})
            }
            if parent == nil {
              ForEach(bundle.contents.blocks.indices, id: \.self) { position in
                let block = bundle.contents.blocks[position]
                if block.kind == "text", let text = block.text {
                  Text(verbatim: text).lineSpacing(5).textSelection(.enabled)
                } else if let id = block.asset, let node = index.nodes[id] {
                  if node.kind == "image" {
                    BundlePicture(session: session, key: bundle.key, node: node, maximum: 1200, tr: tr,
                                  open: { selected = node })
                  } else { button(node) }
                }
              }
            }
            ForEach(children, id: \.id) { node in button(node) }
            if children.isEmpty && (parent != nil || bundle.contents.blocks.isEmpty || !query.wrappedValue.isEmpty) {
              ParkEmptyState(icon: "folder", title: tr(query.wrappedValue.isEmpty ? "暂无内容" : "没有匹配的记录"))
            }
          }.erokoColumn()
        }.parkScroll()
      } else if failed {
        ScrollView {
          ParkEmptyState(icon: "externaldrive.badge.exclamationmark", title: tr("离线文件不可用，请检查存储位置后重试"),
            actionTitle: tr("重试"), action: { attempt += 1 })
        }.parkScroll()
      } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
    }.nextCanvas()
  }

  private func button(_ node: BundleEntry) -> some View {
    Button {
      if node.kind == "directory" { guard !parents.contains(node.id) else { return }; parents.append(node.id) }
      else { selected = node }
    } label: { MediaFileLabel(name: node.name, kind: node.kind, tr: tr).erokoPanel(12).contentShape(Rectangle()) }
      .buttonStyle(.plain)
  }

  @ViewBuilder private func asset(_ node: BundleEntry, bundle: LibraryBundle) -> some View {
    let key = ChapterKey(source: work.source, workId: work.workId, chapterId: node.id)
    if node.kind == "audio" || node.kind == "video" {
      let siblings = bundle.siblings(of: node)
      let captions = siblings.entries.first(where: { $0.id == node.id }).map { siblings.subtitles(for: $0) } ?? []
      MovieReader(key: key, title: node.name, incognito: incognito || bundle.contents.kind != "voice",
        showBack: true, tr: tr, back: closeFile, bundle: bundle.key, captions: captions,
        tracks: bundle.contents.kind == "voice" ? siblings.entries.filter(\.playable) : [],
        playOnOpen: playOnOpen, voiceInfo:bundle.contents.kind=="voice" ? VoiceWorkInformation(title:work.title):nil,
        voiceTimeline:voiceTimeline,voiceCaptions:{siblings.subtitles(for:$0)},selectTrack: { track, resume in
          playOnOpen = resume
          selected = index?.nodes[track.id]
        }).id(key)
    } else if node.kind == "subtitle", let caption = bundle.siblings(of: node).entries.first(where: { $0.id == node.id }) {
      VoiceCaptionPage(session: session, library: nil, key: bundle.key, node: caption, tr: tr, dismiss: closeFile, seek: nil)
    } else {
      VStack(alignment: .leading) {
        HStack(spacing: 12) {
          ParkBack(tr("返回"), action: closeFile)
          Text(node.name).font(.headline).lineLimit(2).truncationMode(.middle)
          Spacer()
        }.parkHeader()
        if node.kind == "image" {
          BundlePicture(session: session, key: bundle.key, node: node, maximum: 4096, tr: tr).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if node.kind == "script" {
          BundleScript(session: session, key: bundle.key, node: node, tr: tr).padding(.horizontal, ParkGap.page)
        } else {
          BundleExport(session: session, key: bundle.key, node: node, tr: tr)
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).nextCanvas()
    }
  }
}

/// Each directory keeps its own filter and scroll position during a push.
@MainActor private struct BundleLevel<Directory: View, File: View>: View {
  let depth: Int
  let path: [String]
  let hasFile: Bool
  let pop: (Int) -> Void
  @ViewBuilder let directory: (Int, Binding<String>) -> Directory
  @ViewBuilder let file: () -> File
  @State private var query = ""

  var body: some View {
    ParkPush(isPresented: depth < path.count || hasFile, back: { pop(depth + 1) }) {
      directory(depth, $query)
    } destination: {
      if depth < path.count {
        BundleLevel(depth: depth + 1, path: path, hasFile: hasFile, pop: pop,
                    directory: directory, file: file).id(path[depth])
      } else if hasFile { file() }
    }
  }
}

@MainActor private struct BundlePicture: View {
  let session: ProgressSession
  let key: ChapterKey
  let node: BundleEntry
  let maximum: Int
  let tr: (String) -> String
  var open: (() -> Void)? = nil
  @State private var pixels: CGImage?
  @State private var retry = 0
  @State private var failed = false
  var body: some View {
    Group {
      if let pixels {
        ErokoPicture(pixels: pixels, title: node.name, open: open).id(node.id)
      }
      else if failed { Button(tr("重试")) { retry += 1 }.parkSecondary() }
      else { ProgressView() }
    }.task(id: [node.id, String(maximum), String(retry)]) {
      do {
        failed = false
        pixels = nil
        let url = try await session.bundleAsset(key, node: node.id)
        let size = maximum
        let image = try await Task.detached { try thumbnail(at: url, maxSize: size) }.value
        try Task.checkCancellation()
        pixels = image
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor private struct BundleScript: View {
  let session: ProgressSession
  let key: ChapterKey
  let node: BundleEntry
  let tr: (String) -> String
  @State private var text: String?
  @State private var failed = false
  @State private var attempt = 0

  var body: some View {
    Group {
      if let text { ScrollView { Text(verbatim: text).lineSpacing(6).textSelection(.enabled).frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity) } }
      else if failed { Button(tr("重试")) { attempt += 1 }.parkSecondary() }
      else { ProgressView() }
    }.task(id: attempt) {
      do {
        failed = false
        let url = try await session.bundleAsset(key, node: node.id)
        let value = try await Task.detached {
          let file = try FileHandle(forReadingFrom: url)
          defer { try? file.close() }
          let limit = 2 * 1024 * 1024
          let data = try file.read(upToCount: limit + 1) ?? Data()
          guard data.count <= limit, let decoded = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
          }
          return decoded
        }.value
        try Task.checkCancellation()
        text = value
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

private struct ExportedAsset: FileDocument {
  static var readableContentTypes: [UTType] { [.data] }
  private let contents: Data
  init(url: URL) throws {
    contents = try Data(contentsOf: url, options: .alwaysMapped)
  }
  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
    contents = data
  }
  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: contents)
  }
}

@MainActor private struct BundleExport: View {
  let session: ProgressSession
  let key: ChapterKey
  let node: BundleEntry
  let tr: (String) -> String
  @State private var shareURL: URL?
  @State private var shareAttempt = 0
  @State private var shareFailed = false
  @State private var document: ExportedAsset?
  @State private var presenting = false
  @State private var busy = false
  @State private var failed = false

  var body: some View {
    ScrollView {
      VStack(spacing: 18) {
      ParkGlyph(name: "doc.fill", tint: NextTheme.accent, size: 66)
      Text(node.name).font(.headline).multilineTextAlignment(.center)
      if let shareURL { FileShareButton(url: shareURL, label: tr("分享")).buttonStyle(FilePanelButtonStyle()) }
      else if shareFailed { Button(tr("重试")) { shareAttempt += 1 }.buttonStyle(FilePanelButtonStyle()) }
      Button {
        guard !busy else { return }
        busy = true
        failed = false
        Task {
          defer { busy = false }
          do {
            let url = try await session.bundleAsset(key, node: node.id)
            document = try await Task.detached { try ExportedAsset(url: url) }.value
            presenting = true
          } catch { if !Task.isCancelled { failed = true } }
        }
      } label: { Label(tr("导出"), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity) }
        .parkPrimary().disabled(busy)
      if busy { ProgressView() }
      if failed { Text(tr("导出失败，请重试")) }
      }.erokoPanel(22).frame(maxWidth: 480).padding(ParkGap.page).frame(maxWidth: .infinity)
    }.task(id: shareAttempt) {
      do {
        shareFailed = false
        let url = try await session.bundleAsset(key, node: node.id)
        try Task.checkCancellation()
        shareURL = url
      } catch { if !Task.isCancelled { shareFailed = true } }
    }.fileExporter(isPresented: $presenting, document: document, contentType: .data,
      defaultFilename: URL(fileURLWithPath: node.name).lastPathComponent) { result in
        document = nil
        if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError { failed = true }
      }
  }
}
