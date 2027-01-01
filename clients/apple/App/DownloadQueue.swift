import Network
import ParkCore
import SwiftUI
import UniformTypeIdentifiers
  import UIKit

@MainActor @Observable final class DownloadQueue {
  let exports = ComicExportJobs()
  let recordings = BroadcastRecorder()
  private(set) var revision = 0
  private(set) var failed = false
  private(set) var activeWorks = Set<LibraryWorkID>()
  @ObservationIgnored private var windows = Set<UUID>()
  @ObservationIgnored private var monitor: NWPathMonitor?
  private(set) var wifi: Bool?
  private(set) var ruleRevision = 0
  @ObservationIgnored private var foreground = true
  @ObservationIgnored private var requested = false
  @ObservationIgnored private var worker: Task<Void, Never>?
  @ObservationIgnored private var queueChanges: AsyncStream<Void>.Continuation?
  @ObservationIgnored private var session: ProgressSession?
  @ObservationIgnored private var gameGrants: [[String]: GameLinks] = [:]
  @ObservationIgnored private var grantTimers: [[String]: Task<Void, Never>] = [:]
    @ObservationIgnored private var allowance = UIBackgroundTaskIdentifier.invalid

  func attach(_ window: UUID) {
    guard windows.insert(window).inserted, monitor == nil else { return }
    let monitor = NWPathMonitor()
    self.monitor = monitor
    monitor.pathUpdateHandler = { [weak self, weak monitor] path in
      let network = path.status == .satisfied ? path.usesInterfaceType(.wifi) : nil
      Task { @MainActor in
        guard let self, let monitor, self.monitor === monitor, self.wifi != network else { return }
        self.wifi = network
        self.worker?.cancel()
        self.refresh()
      }
    }
    monitor.start(queue: DispatchQueue(label: "park.download.network"))
  }

  func detach(_ window: UUID) {
    windows.remove(window)
    guard windows.isEmpty else { return }
    recordings.stopAll()
    monitor?.cancel()
    monitor = nil
    wifi = nil
    requested = false
    pendingRefresh?.cancel()
    pendingRefresh = nil
    grantTimers.values.forEach { $0.cancel() }
    grantTimers.removeAll()
    gameGrants.removeAll()
    queueChanges?.finish()
    queueChanges = nil
    worker?.cancel()
  }

  func transition(_ phase: ScenePhase) {
    if phase == .active {
      foreground = true
        endAllowance()
      refresh()
    } else if phase == .background {
      foreground = false
        if worker != nil {
          beginAllowanceIfNeeded()
        }
        if allowance == .invalid { worker?.cancel() }
    }
  }

  func toggle(_ work: LibraryWork, resume: Bool, fallback: ProgressSession) async {
    do {
      try await (session ?? fallback).setDownloadQueued(work, resume: resume)
      revision += 1
      refresh()
    } catch { failed = true }
  }

  func change(_ works: [LibraryWork], resume: Bool, fallback: ProgressSession) async throws {
    try await (session ?? fallback).changeQueue(works, resume: resume)
    revision += 1
    refresh()
  }

  func refresh() {
    requested = true
    queueChanges?.yield(())
    startIfNeeded()
  }

  private func changesWhileDownloading() -> AsyncStream<Void> {
    queueChanges?.finish()
    return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { queueChanges = $0 }
  }

  func importComic(_ url: URL, chapterTitle: String, fallback: ProgressSession) async throws {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    try await (session ?? fallback).importComic(from: url, chapterTitle: chapterTitle)
    revision += 1
  }

  func remove(_ work: LibraryWork, fallback: ProgressSession) async throws {
    defer { revision += 1 }
    try await (session ?? fallback).removeDownload(work)
  }

  func recoverRecord(_ work: LibraryWork, remove: Bool, fallback: ProgressSession) async throws {
    let library = session ?? fallback
    defer { revision += 1 }
    if remove { try await library.removeInvalidDownloadRecord(work) }
    else {
      try await library.retryDownloadRecord(work)
      refresh()
    }
  }

  func removeRead(fallback: ProgressSession) async throws -> UInt64 {
    let count = try await (session ?? fallback).deleteReadDownloads()
    if count > 0 { revision += 1 }
    return count
  }

  func didEnqueue() {
    revision += 1
    refresh()
  }

  func changeWiFiRule() {
    ruleRevision &+= 1
    // A worker that was admitted on cellular must stop before re-evaluating its new admission rule.
    worker?.cancel()
    refresh()
  }

  func enqueueGame(_ resolved: ResolvedGameResource, key: [String], title: String, fallback: ProgressSession) async throws {
    let grant = resolved.links
    grantTimers.removeValue(forKey: key)?.cancel()
    gameGrants[key] = grant
    do { try await (session ?? fallback).enqueueGame(grant, title: title) }
    catch {
      if gameGrants[key] === grant { gameGrants.removeValue(forKey: key) }
      throw error
    }
    if gameGrants[key] === grant {
      grantTimers[key] = Task { [weak self, weak grant] in
        do { try await Task.sleep(for: .seconds(120)) } catch { return }
        guard let self, let grant, self.gameGrants[key] === grant else { return }
        self.gameGrants.removeValue(forKey: key)
        self.grantTimers.removeValue(forKey: key)
      }
    }
    didEnqueue()
  }

  func changeGame(_ item: GameDownloadRecord, action: String, fallback: ProgressSession) async throws {
    try await (session ?? fallback).changeGameDownload(item.key, action: action)
    if action != "resume" { _ = takeGameGrant(item.key) }
    didEnqueue()
  }

  private func startIfNeeded() {
    guard requested, !windows.isEmpty, foreground, let wifi, worker == nil,
      let library = InstalledSources.library else { return }
    requested = false
    failed = false
    worker = Task {
      do {
        try Task.checkCancellation()
        let opened = try await ProgressSession.openApplicationLibrary()
        session = opened
        try Task.checkCancellation()
        try await opened.processDownloads(library, wifi: wifi, gameGrant: { key in
          await self.takeGameGrant(key)
        }, observeQueue: { await self.changesWhileDownloading() }, activity: { id, active in
          await self.markActive(id, active: active)
        }) {
          await self.downloadChanged()
        }
      } catch { if !Task.isCancelled { failed = true } }
      let finished = session
      session = nil
      queueChanges?.finish()
      queueChanges = nil
      await finished?.close()
      worker = nil
        endAllowance()
      startIfNeeded()
    }
  }

  private func markActive(_ id: LibraryWorkID, active: Bool) {
    if active { activeWorks.insert(id) }
    else { activeWorks.remove(id) }
  }

  // A burst of worker completions only needs one library refresh. Keep
  // direct user actions immediate and always deliver the trailing change.
  @ObservationIgnored private var pendingRefresh: Task<Void, Never>?
  func downloadChanged() {
    guard pendingRefresh == nil, !windows.isEmpty else { return }
    pendingRefresh = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.pendingRefresh = nil
      self.revision += 1
    }
  }
  private func takeGameGrant(_ key: [String]) -> GameLinks? {
    grantTimers.removeValue(forKey: key)?.cancel()
    return gameGrants.removeValue(forKey: key)
  }

    private func beginAllowanceIfNeeded() {
      guard allowance == .invalid else { return }
      allowance = UIApplication.shared.beginBackgroundTask(withName: "Download") { [weak self] in
        Task { @MainActor [weak self] in
          self?.worker?.cancel()
          self?.endAllowance()
        }
      }
    }

    private func endAllowance() {
      if allowance != .invalid { UIApplication.shared.endBackgroundTask(allowance) }
      allowance = .invalid
    }
}

@MainActor @Observable final class DownloadSelection {
  var status: Int32?
  var kind: String?
  private var siteKinds: [String: String] = [:]
  var selecting = false
  var selected = Set<LibraryWorkID>()

  func rows(_ works: [LibraryWork]) -> [LibraryWork] {
    filtered(works.filter { $0.downloaded && !$0.invalidDownload })
  }

  /// The shared Rust index has already removed invalid and non-download rows.
  func filtered(_ downloads: [LibraryWork]) -> [LibraryWork] {
    guard kind != nil || status != nil else { return downloads }
    return downloads.filter { work in
      (status == nil || work.downloadStatus == status) &&
        (kind == nil || kind == (work.itemKind ?? siteKinds[work.source]))
    }
  }

  func toggle(_ id: LibraryWorkID) {
    guard selecting else { return }
    if !selected.insert(id).inserted { selected.remove(id) }
  }

  func replaceFilter(status: Int32?, kind: String?) {
    guard self.status != status || self.kind != kind else { return }
    finish()
    self.status = status
    self.kind = kind
  }

  func loadSiteKinds(_ session: ProgressSession, sources: Set<String>) async throws {
    guard let library = InstalledSources.library else { return }
    let kinds = try await session.librarySourceKinds(library, sources: sources)
    try Task.checkCancellation()
    siteKinds = sources.reduce(into: [:]) { $0[$1] = kinds[$1] ?? "comic" }
  }

  func finish() {
    selected.removeAll()
    selecting = false
  }
}

@MainActor struct DownloadRowSelectionMenu: ViewModifier {
  let enabled: Bool
  let work: LibraryWork
  let selection: DownloadSelection
  let tr: (String) -> String

  @ViewBuilder func body(content: Content) -> some View {
    if enabled && !selection.selecting {
      content.parkContextMenu {
        Button(tr("批量选择")) {
          selection.selected = [work.libraryID]
          selection.selecting = true
        }
      }
    } else { content }
  }
}

@MainActor struct InvalidDownloadRow: View {
  let work: LibraryWork
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(DownloadQueue.self) private var queue
  @State private var confirming = false
  @State private var busy = false
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(tr("下载记录恢复失败"), systemImage: "exclamationmark.triangle.fill").font(.headline)
      Text(work.title.isEmpty ? work.source : work.title).font(.subheadline.weight(.medium))
      Text(tr("原始记录和本地文件已保留，可以重试或仅移除记录。")).font(.subheadline).foregroundStyle(.secondary)
      if let error { Text(tr(error)).foregroundStyle(.secondary) }
      ParkAdaptiveActions {
        Button { recover(remove: false) } label: {
          Label(tr("重试"), systemImage: "arrow.clockwise")
        }
        Button(role: .destructive) { confirming = true } label: {
          Label(tr("移除记录"), systemImage: "trash").foregroundStyle(.red)
        }
      }.buttonStyle(FilePanelButtonStyle()).disabled(busy)
    }
    .padding(16).background(ParkTone.tangerine.opacity(0.10), in: RoundedRectangle(cornerRadius: 18))
    .alert(tr("移除损坏的下载记录？"), isPresented: $confirming) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("移除记录"), role: .destructive) { recover(remove: true) }
    } message: { Text(tr("只移除无法恢复的下载记录，保留本地文件。")) }
  }

  private func recover(remove: Bool) {
    guard !busy else { return }
    busy = true
    error = nil
    Task {
      defer { busy = false }
      do {
        try await queue.recoverRecord(work, remove: remove, fallback: session)
      } catch { self.error = remove ? "删除失败，请重试" : "下载记录恢复失败，请前往下载页处理" }
    }
  }
}

@MainActor struct DownloadControls: View {
  let selection: DownloadSelection
  @Environment(DownloadQueue.self) private var queue
  let allWorks: [LibraryWork]
  let session: ProgressSession
  let tr: (String) -> String
  @State private var busy = false
  @State private var failed = false
  @State private var catalogFailed = false
  @State private var catalogRetry = 0
  @State private var showLimits = false
  @State private var onlyWiFi = false
  @State private var showImport = false
  @State private var importMessage: String?
  let showExports: () -> Void
  let manageCategories: () -> Void

  let showRecordings: () -> Void
  @State private var loadingKinds = false
  private let kinds = [("comic", "漫画"), ("video", "视频"), ("voice", "音声"), ("novel", "小说"),
                       ("tavern", "酒馆"), ("game", "游戏"), ("article", "吃瓜"), ("mixed", "混合"), ("unknown", "未知")]
  private let states = ["等待下载", "下载中", "已暂停", "下载完成", "下载失败"]

  var body: some View {
    let untyped: Set<String> = selection.kind == nil ? [] :
      Set(allWorks.lazy.filter { $0.itemKind == nil }.map(\.source))
    VStack(alignment: .leading, spacing: 12) {
      if !selection.selecting {
        commands
        if let importMessage { Text(tr(importMessage)).font(.subheadline) }
      }
      filters
      if onlyWiFi && queue.wifi == false && allWorks.contains(where: {
        $0.pendingDeletion == nil && ($0.downloadStatus == 0 || $0.downloadStatus == 1)
      }) {
        Label(tr("已开启\"仅在 Wi-Fi 下下载\"，连接 Wi-Fi 后自动继续"), systemImage: "wifi.slash")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      if busy || loadingKinds { ProgressView().frame(maxWidth: .infinity) }
      if failed { Text(tr("操作失败，请重试")).font(.subheadline).foregroundStyle(.secondary) }
      if catalogFailed {
        Button { catalogRetry += 1 } label: {
          Label(tr("站点加载失败，请重试"), systemImage: "arrow.clockwise")
        }.parkSecondary().controlSize(.large)
      }
    }
    .task(id: queue.ruleRevision) {
      let enabled = try? await session.downloadsOnlyOnWiFi()
      if !Task.isCancelled { onlyWiFi = enabled == true }
    }
    .task(id: CatalogRequest(sources: untyped, retry: catalogRetry)) {
      catalogFailed = false
      loadingKinds = !untyped.isEmpty
      guard !untyped.isEmpty else { return }
      do { try await selection.loadSiteKinds(session, sources: untyped) }
      catch { if !Task.isCancelled { catalogFailed = true } }
      if !Task.isCancelled { loadingKinds = false }
    }
    .disabled(busy)
    .sheet(isPresented: $showLimits) {
      DownloadLimitSettings(session: session, tr: tr, changed: queue.refresh, wifiChanged: queue.changeWiFiRule)
    }
    .fileImporter(isPresented: $showImport, allowedContentTypes: [.zip, UTType(filenameExtension: "cbz") ?? .archive],
                  onCompletion: importComic)
  }

  private var commands: some View {
    CollectionCommands {
      Button { showImport = true } label: {
        CollectionCommand(title: tr("导入"), icon: "square.and.arrow.down")
      }.accessibilityLabel(Text(tr("导入本地漫画")))
      Button(action: showExports) {
        CollectionCommand(title: tr("导出文件"), icon: "folder")
      }
      Button(action: showRecordings) {
        CollectionCommand(title: tr("录制分卷"), icon: "record.circle", tint: ParkTone.Symbol.rose)
      }
      Menu {
        if !allWorks.isEmpty {
          queueButton(resume: false)
          queueButton(resume: true)
          Divider()
        }
        Button { showLimits = true } label: { Label(tr("下载并发设置"), systemImage: "slider.horizontal.3") }
          .accessibilityIdentifier("download-limits")
        Button(action: manageCategories) { Label(tr("管理分类"), systemImage: "folder.badge.gearshape") }
      } label: {
        CollectionCommand(title: tr("更多"), icon: "ellipsis.circle")
      }
    }
  }

  private var filters: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 18) {
        Menu {
          Picker(tr("媒体类型"), selection: Binding(get: { selection.kind }, set: {
            selection.replaceFilter(status: selection.status, kind: $0)
          })) {
            Text(tr("全部")).tag(nil as String?)
            ForEach(kinds, id: \.0) { pair in Text(tr(pair.1)).tag(Optional(pair.0)) }
          }
        } label: {
          CollectionFilter(title: tr(kinds.first { $0.0 == selection.kind }?.1 ?? "媒体类型"),
                           icon: "square.stack", active: selection.kind != nil)
        }.buttonStyle(.plain).accessibilityLabel(Text(tr("媒体类型")))
        Divider().frame(height: 18)
        CollectionScope(name: tr("全部"), chosen: selection.status == nil) {
          selection.replaceFilter(status: nil, kind: selection.kind)
        }
        ForEach([1, 3, 2, 4, 0], id: \.self) { raw in
          CollectionScope(name: tr(states[raw]), chosen: selection.status == Int32(raw)) {
            selection.replaceFilter(status: Int32(raw), kind: selection.kind)
          }
        }
      }.fixedSize()
    }.fixedSize(horizontal: false, vertical: true)
      .collectionScopeBar()
      .accessibilityElement(children: .contain).accessibilityLabel(Text(tr("下载状态")))
  }

  private func importComic(_ result: Result<URL, Error>) {
    switch result {
    case .failure(let error):
      let cause = error as NSError
      if cause.domain != NSCocoaErrorDomain || cause.code != NSUserCancelledError {
        importMessage = "无法读取文件，请重试"
      }
    case .success(let url):
      busy = true
      importMessage = nil
      Task {
        defer { busy = false }
        do {
          try await queue.importComic(url, chapterTitle: tr("全本"), fallback: session)
          importMessage = "已导入"
        } catch { importMessage = "导入失败，请检查文件格式" }
      }
    }
  }

  private func queueButton(resume: Bool) -> some View {
    let scope = allWorks
    let eligible = scope.filter { work in
      guard work.downloaded, !work.invalidDownload, work.pendingDeletion == nil, let state = work.downloadStatus else { return false }
      return resume ? state == 2 || state == 4 : state == 0 || state == 1
    }
    let label = resume ? "全部继续" : "全部暂停"
    return Button {
      guard !busy else { return }
      busy = true
      failed = false
      Task {
        defer { busy = false }
        do {
          try await queue.change(eligible, resume: resume, fallback: session)
        } catch { failed = true }
      }
    } label: {
      Label(tr(label), systemImage: resume ? "play.fill" : "pause.fill")
    }.disabled(busy || eligible.isEmpty)
  }

  private struct CatalogRequest: Equatable {
    let sources: Set<String>
    let retry: Int
  }
}

@MainActor struct DownloadRemovalMenu: View {
  let work: LibraryWork
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(DownloadQueue.self) private var queue
  @State private var editing = false
  @State private var confirming = false
  @State private var working = false
  @Binding var failed: Bool
  @State private var choosingLine = false
  let videoInfo: DownloadRowInfo?
  let editCategory: () -> Void
  @State private var shareEpisode: OfflineChapter?

  var body: some View {
    if let pending = work.pendingDeletion {
      Button { remove(pending) } label: {
        ParkControlIcon(symbol: "arrow.clockwise")
      }.buttonStyle(.plain).accessibilityLabel(tr("重试")).disabled(working)
    } else {
      Menu {
        Button(action: editCategory) { Label(tr("分类"), systemImage: "folder") }
        if work.media == "video", videoInfo.map({ info in info.chapters.contains { !info.completed.contains($0.id) } }) ?? true {
          Button(tr("选择下载线路"), systemImage: "network") { choosingLine = true }
        }
        if work.media == "video", let info = videoInfo, info.chapters.count == 1, let chapter = info.chapters.first, info.completed.contains(chapter.id) {
          Button(tr("导出视频文件"), systemImage: "square.and.arrow.up") { shareEpisode = chapter }
        }
        if !work.chapters.isEmpty && work.media != "bundle" {
          Button(tr("管理章节"), systemImage: "list.bullet") { editing = true }
        }
        Divider()
        Button(role: .destructive) { confirming = true } label: { Label(tr("删除下载"), systemImage: "trash") }
      } label: { ParkControlIcon(symbol: "ellipsis") }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(tr("更多") + " · " + work.title))
      .disabled(working)
      .sheet(isPresented: $choosingLine) {
        DownloadLinePicker(session: session, work: work, tr: tr)
      }
      .sheet(isPresented: Binding(get: { shareEpisode != nil }, set: { if !$0 { shareEpisode = nil } })) {
        if let chapter = shareEpisode {
          VideoEpisodeShare(session: session, work: work, chapter: chapter, tr: tr)
        }
      }
      .sheet(isPresented: $editing) {
        ChapterRemovalSheet(work: work, session: session, tr: tr)
      }
      .alert(tr("删除下载？"), isPresented: $confirming) {
        Button(tr("取消"), role: .cancel) {}
        Button(tr("删除"), role: .destructive) { remove([]) }
      } message: {
        Text(work.title + "\n" + tr(work.source == "local" ? "将删除书库中的导入副本，原始归档会保留。" : "已下载的文件也会一并删除。"))
      }
    }
  }

  private func remove(_ chapters: [String]) {
    guard !working else { return }
    working = true
    failed = false
    Task {
      defer { working = false }
      do {
        if chapters.isEmpty { try await queue.remove(work, fallback: session) }
        else {
          defer { queue.downloadChanged() }
          try await session.removeDownloadedChapters(Set(chapters), from: work)
        }
      } catch { failed = true }
    }
  }
}

@MainActor private struct VideoEpisodeShare: View {
  private final class ExportedEpisode {
    let url: URL
    init(_ url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  }
  let session: ProgressSession
  let work: LibraryWork
  let chapter: OfflineChapter
  let tr: (String) -> String
  @Environment(\.dismiss) private var dismiss
  @State private var file: ExportedEpisode?
  @State private var failed = false
  @State private var attempt = 0

  var body: some View {
    ErokoSheet(title: tr("分享"), closeTitle: tr("关闭"), close: { dismiss() }) {
      EmptyView()
    } content: {
      List {
        Section {
          Text(work.title).font(.headline)
          if chapter.title != work.title { Text(chapter.title) }
        }
        if let file {
          FileShareButton(url: file.url, label: tr("分享")).parkListRow()
        } else if failed {
          Text(tr("无法读取文件，请重试"))
          Button(tr("重试")) { attempt += 1 }
        } else { ProgressView().frame(maxWidth: .infinity) }
      }.parkInsetList()
    }.parkCompactSheet()
    .task(id: attempt) {
      failed = false
      do {
        guard file == nil else { return }
        let url = try await session.exportedVideoEpisode(ChapterKey(source: work.source, workId: work.workId, chapterId: chapter.id))
        let copy = ExportedEpisode(url)
        try Task.checkCancellation()
        file = copy
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor private struct DownloadLinePicker: View {
  let session: ProgressSession
  let work: LibraryWork
  let tr: (String) -> String
  @Environment(\.dismiss) private var dismiss
  @Environment(DownloadQueue.self) private var queue
  @State private var episode: OfflineChapter?
  @State private var grant: VideoLines?
  @State private var failed = false
  @State private var saving = false
  @State private var attempt = 0

  var body: some View {
    ErokoSheet(title: tr("选择下载线路"), closeTitle: tr("取消"), close: { dismiss() }) {
      if saving { ProgressView() }
    } content: {
      List {
        Section {
          Text(work.title).font(.headline)
          if let episode, episode.title != work.title { Text(episode.title) }
        }
        if let grant, let episode {
          ForEach(Array(grant.options().enumerated()), id: \.offset) { index, line in
            DownloadLineButton(title: line.label) {
              guard !saving else { return }
              saving = true
              Task {
                defer { saving = false }
                let key = ChapterKey(source: work.source, workId: work.workId, chapterId: episode.id)
                do {
                  try await session.chooseVideoDownloadLine(key: key, lines: grant, index: UInt32(index))
                  queue.didEnqueue()
                  dismiss()
                } catch { self.grant = nil; failed = true }
              }
            }
          }
        } else if failed {
          Text(tr("加载失败"))
          Button(tr("重试")) { attempt += 1 }
        } else { ProgressView().frame(maxWidth: .infinity) }
      }.parkInsetList()
    }.disabled(saving).interactiveDismissDisabled(saving)
    .task(id: attempt) {
      failed = false
      do {
        let info = try await session.videoDownloadInfo(work)
        guard let next = info.chapters.first(where: { !info.completed.contains($0.id) }),
              let library = InstalledSources.library else { throw SiteReadError.malformed }
        let lines = try await session.videoChoices(library, key: ChapterKey(source: work.source, workId: work.workId, chapterId: next.id))
        try Task.checkCancellation()
        guard !lines.options().isEmpty else { throw SiteReadError.malformed }
        episode = next
        grant = lines
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor private struct ChapterRemovalSheet: View {
  let work: LibraryWork
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(DownloadQueue.self) private var queue
  @Environment(\.dismiss) private var dismiss
  @State private var selected = Set<String>()
  @State private var confirming = false
  @State private var working = false
  @State private var failed = false

  var body: some View {
    ErokoSheet(title: tr("管理章节"), closeTitle: tr("取消"), close: { dismiss() }, utilityActions: true) {
      Button(role: .destructive) { confirming = true } label: {
        Label(tr("删除下载"), systemImage: "trash").labelStyle(.iconOnly).foregroundStyle(.red)
      }.disabled(selected.isEmpty)
    } content: {
      List {
        if failed { Text(tr("删除失败，请重试")) }
        Section {
          ForEach(work.chapters, id: \.id) { chapter in
            ChapterSelectionRow(row: chapter, selected: $selected)
          }
        } header: { Text(work.title).textCase(nil) }
      }.parkInsetList()
    }.disabled(working).interactiveDismissDisabled(working)
    .alert(tr("删除下载？"), isPresented: $confirming) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("删除"), role: .destructive) {
        guard !working, !selected.isEmpty else { return }
        working = true
        failed = false
        Task {
          defer { working = false; queue.downloadChanged() }
          do { try await session.removeDownloadedChapters(selected, from: work); dismiss() }
          catch { failed = true }
        }
      }
    } message: {
      Text(work.chapters.filter { selected.contains($0.id) }.map(\.title).joined(separator: "\n"))
    }
  }
}

@MainActor struct DownloadCategoryButton: View {
  let work: LibraryWork
  let session: ProgressSession
  let tr: (String) -> String
  @State private var editing = false

  var body: some View {
    Button(tr("分类")) { editing = true }.buttonStyle(.borderless)
      .accessibilityHint(Text(work.title))
      .accessibilityIdentifier("category:" + work.source + ":" + work.workId)
      .sheet(isPresented: $editing) { DownloadCategorySheet(work: work, session: session, tr: tr) }
  }
}

@MainActor struct DownloadCategorySheet: View {
  let work: LibraryWork
  let session: ProgressSession
  let tr: (String) -> String
  var favoriteOnly = false
  @Environment(\.dismiss) private var dismiss
  @State private var groups: [LibraryCategory]?
  @State private var selected = Set<Int64>()
  @State private var saving = false
  @State private var failed = false
  @State private var reload = 0

  var body: some View {
    ErokoSheet(title: tr("分类"), closeTitle: tr("取消"), close: { dismiss() }) {
      Button(tr("确定")) {
        guard let groups, !saving else { return }
        let original = Set(groups.filter(\.selected).map(\.id))
        let added = Array(selected.subtracting(original)), removed = Array(original.subtracting(selected))
        if added.isEmpty && removed.isEmpty { dismiss(); return }
        saving = true
        Task {
          defer { saving = false }
          do {
            if favoriteOnly { try await session.editStoredFavoriteCategories(work, added: added, removed: removed) }
            else { try await session.editDownloadCategories(work, added: added, removed: removed) }
            dismiss()
          }
          catch { failed = true }
        }
      }.keyboardShortcut(.defaultAction).disabled(groups?.isEmpty != false)
    } content: {
      List {
        Section {
          if let groups {
            if groups.isEmpty { Text(tr("还没有分类")).foregroundStyle(.secondary) }
            ForEach(groups, id: \.id) { row in
              let chosen = selected.contains(row.id)
              Button {
                if chosen { selected.remove(row.id) } else { selected.insert(row.id) }
              } label: {
                HStack(spacing: 12) {
                  Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(chosen ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                  Text(row.name).multilineTextAlignment(.leading)
                  Spacer(minLength: 0)
                }.frame(minHeight: 44).contentShape(Rectangle())
              }.buttonStyle(.plain).parkListRow().accessibilityAddTraits(chosen ? .isSelected : [])
            }
          } else if !failed { ProgressView().frame(maxWidth: .infinity) }
        } header: { Text(work.title).textCase(nil) }
        if failed {
          Text(tr("操作失败，请重试"))
          if groups == nil { Button(tr("重试")) { reload += 1 } }
        }
      }.parkInsetList()
    }.disabled(saving).interactiveDismissDisabled(saving)
    .task(id: reload) {
      do {
        let rows = try await session.downloadCategories(work)
        try Task.checkCancellation()
        selected = Set(rows.filter(\.selected).map(\.id)); groups = rows; failed = false
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor private struct DownloadLimitSettings: View {
  let session: ProgressSession
  let tr: (String) -> String
  let changed: () -> Void
  let wifiChanged: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var values: [DownloadLimit: Int] = [:]
  @State private var wifiOnly: Bool?
  @State private var saving = false
  @State private var failed = false
  @State private var reload = 0

  private func label(_ limit: DownloadLimit) -> String {
    switch limit {
    case .sites: return tr("同时下载站点数")
    case .works: return tr("每站同时下载作品数")
    case .pages: return tr("每个下载任务的并发页数")
    }
  }

  var body: some View {
    ErokoSheet(title: tr("下载并发设置"), closeTitle: tr("关闭"), close: { if !saving { dismiss() } }) {
      if saving { ProgressView() }
    } content: {
      Form {
        if let current = wifiOnly {
          Section {
            Toggle(tr("仅在 Wi-Fi 下下载"), isOn: Binding(get: { current }, set: { value in
              guard value != current else { return }
              save {
                try await session.setDownloadsOnlyOnWiFi(value)
                wifiChanged()
                wifiOnly = value
              }
            })).accessibilityIdentifier("download-wifi")
          }
          Section {
            ForEach(DownloadLimit.allCases, id: \.self) { limit in
              if let current = values[limit] {
                limitPicker(limit, current: current)
              }
            }
          } footer: {
            Text(tr("站点与作品并发适用于漫画、视频、小说和游戏直链。并发页数仅用于漫画图片。调低上限不会中断正在下载的任务。"))
          }
        } else if !failed {
          ProgressView().frame(maxWidth: .infinity)
        }
        if failed {
          Label(tr("操作失败，请重试"), systemImage: "exclamationmark.triangle")
          Button(tr("重试")) { reload += 1 }
        }
      }.formStyle(.grouped).parkListSpacing().scrollContentBackground(.hidden)
        .disabled(saving)
    }
    .parkCompactSheet()
    .interactiveDismissDisabled(saving)
    .task(id: reload) {
      do {
        let limits = try await session.downloadLimits()
        let wifi = try await session.downloadsOnlyOnWiFi()
        try Task.checkCancellation()
        values = limits
        wifiOnly = wifi
        failed = false
      } catch { if !Task.isCancelled { failed = true } }
    }
  }

  private func limitPicker(_ limit: DownloadLimit, current: Int) -> some View {
    ParkCountPicker(title: label(limit), value: current, range: 1...8) { value in
      save {
        try await session.setDownloadLimit(limit, to: value)
        changed()
        values = try await session.downloadLimits()
      }
    }
    .accessibilityIdentifier("download-limit-" + limit.rawValue)
  }

  private func save(_ action: @escaping @MainActor () async throws -> Void) {
    guard !saving else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        try await action()
        failed = false
      } catch { failed = true }
    }
  }
}

@MainActor @Observable final class ComicExportJobs {
  struct Job: Identifiable {
    enum State { case running, done(Int), failed }
    let id = UUID()
    let work: LibraryWorkID
    let title: String
    let pdf: Bool
    var state: State = .running
  }
  private(set) var jobs: [Job] = []
  private(set) var revision = 0

  func running(_ work: LibraryWorkID, pdf: Bool) -> Bool {
    jobs.contains { job in
      guard job.work == work && job.pdf == pdf else { return false }
      if case .running = job.state { return true }
      return false
    }
  }

  func start(_ work: LibraryWork, pdfPages: Int32?) {
    let pdf = pdfPages != nil
    guard !running(work.libraryID, pdf: pdf) else { return }
    let job = Job(work: work.libraryID, title: work.title, pdf: pdf)
    jobs.insert(job, at: 0)
    let operation = Task {
      // 用户离开详情或关闭本窗口后，由独立会话完成已经接受的文件导出。
      let session = try await ProgressSession.openApplicationLibrary()
      do {
        let files = try await session.exportComic(work, pdfPages: pdfPages)
        await session.close()
        return files.count
      } catch {
        await session.close()
        throw error
      }
    }
    let allowance = UIApplication.shared.beginBackgroundTask(withName: "Comic export") { operation.cancel() }
    Task {
      defer { if allowance != .invalid { UIApplication.shared.endBackgroundTask(allowance) } }
      let result = await operation.result
      guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
      switch result {
      case .success(let count): jobs[index].state = .done(count)
      case .failure: jobs[index].state = .failed
      }
      revision += 1
    }
  }

  func dismiss(_ id: UUID) {
    jobs.removeAll { job in
      if case .running = job.state { return false }
      return job.id == id
    }
  }

  func fileRemoved() { revision += 1 }
}

@MainActor struct ComicExportActions: View {
  let jobs: ComicExportJobs
  let work: LibraryWork
  let session: ProgressSession
  let tr: (String) -> String
  @State private var choosing = false
  @State private var limit: Int32 = 300
  @State private var failed = false
  private let choices: [Int32] = [100,300,1000,0]

  var body: some View {
    Menu {
      Button(tr("导出为 CBZ")) { jobs.start(work, pdfPages: nil) }.disabled(jobs.running(work.libraryID, pdf: false))
      Button(tr("导出为 PDF")) {
        Task {
          do {
            let saved = try await session.comicPdfLimit()
            limit = choices.contains(saved) ? saved : 300
            failed = false
            choosing = true
          } catch { failed = true }
        }
      }.disabled(jobs.running(work.libraryID, pdf: true))
    } label: {
      HStack(spacing: 8) {
        Label(tr("导出"), systemImage: "square.and.arrow.up")
        Spacer(minLength: 0)
        Image(systemName: "chevron.up.chevron.down").font(.caption.bold()).foregroundStyle(.secondary).accessibilityHidden(true)
      }.frame(minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain).menuIndicator(.hidden).foregroundStyle(.primary).parkListRow()
    .sheet(isPresented: $choosing) {
      ErokoSheet(title: tr("导出 PDF"), closeTitle: tr("取消"), close: { choosing = false }) {
        Button(tr("导出")) { choosing = false; jobs.start(work, pdfPages: limit) }
      } content: {
        Form {
          Section {
            Picker(tr("每个文件最多页数"), selection: $limit) {
              ForEach(choices, id: \.self) { value in
                Text(value == 0 ? tr("不限") : tr("{value0} 页").replacingOccurrences(of: "{value0}", with: String(value))).tag(value)
              }
            }.parkSettingPicker()
          } footer: {
            Text(tr("超过页数或单个文件过大时自动分成多个文件；导出在后台进行。"))
          }
        }.formStyle(.grouped).parkListSpacing().scrollContentBackground(.hidden)
      }.parkCompactSheet()
    }
    if jobs.running(work.libraryID, pdf: false) || jobs.running(work.libraryID, pdf: true) { ProgressView(tr("正在导出…")) }
    if failed { Text(tr("加载失败")) }
  }
}

@MainActor struct ComicExportShelf: View {
  private struct Removal: Identifiable {
    let id: URL
    let modified: Date
    let size: Int
  }
  let jobs: ComicExportJobs
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(\.dismiss) private var dismiss
  @State private var files: [URL] = []
  @State private var retry = 0
  @State private var failed = false
  @State private var removal: Removal?
  @State private var removeFailed = false
  var body: some View {
    let names = Dictionary(grouping: files, by: \.lastPathComponent)
    ErokoSheet(title: tr("导出文件"), closeTitle: tr("关闭"), close: { dismiss() }) {
      EmptyView()
    } content: {
      List {
        if !jobs.jobs.isEmpty {
          Section(header: Text(tr("导出任务"))) {
            ForEach(jobs.jobs) { job in
              VStack(alignment: .leading) {
                Text(job.title + (job.pdf ? " · PDF" : " · CBZ"))
                switch job.state {
                case .running: ProgressView(tr("正在导出…"))
                case .failed:
                  Text(tr("导出失败，请重试"))
                  Button(tr("移除记录")) { jobs.dismiss(job.id) }
                case .done(let count):
                  Text(tr("已导出 {value0} 个文件").replacingOccurrences(of: "{value0}", with: String(count)))
                  Button(tr("移除记录")) { jobs.dismiss(job.id) }
                }
              }
            }
          }
        }
        Section {
          if failed { Text(tr("加载失败")); Button(tr("重试")) { retry += 1 } }
          else if files.isEmpty && jobs.jobs.isEmpty {
            ParkEmptyState(icon: "folder", title: tr("还没有导出文件"))
              .listRowBackground(Color.clear).listRowSeparator(.hidden)
          }
          ForEach(files, id: \.self) { file in
            VStack(alignment: .leading) {
              SavedFileExportButton(url: file, filename: file.lastPathComponent, label: file.lastPathComponent, tr: tr)
              if (names[file.lastPathComponent]?.count ?? 0) > 1 { Text(verbatim: file.deletingLastPathComponent().path).font(.caption) }
              ParkAdaptiveActions {
                FileShareButton(url: file, label: tr("分享"))
                  .accessibilityHint(Text(verbatim: file.lastPathComponent))
                  .accessibilityIdentifier("export-share:" + file.lastPathComponent)
                if ["pdf", "cbz"].contains(file.pathExtension.lowercased()) {
                  Button(role: .destructive) {
                    do {
                      let current = URL(fileURLWithPath: file.path)
                      let stat = try current.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                      guard let size = stat.fileSize, let modified = stat.contentModificationDate else { throw CocoaError(.fileReadUnknown) }
                      removal = Removal(id: current, modified: modified, size: size)
                      removeFailed = false
                    } catch { removeFailed = true }
                  } label: { Label(tr("删除"), systemImage: "trash").foregroundStyle(.red) }
                  .accessibilityHint(Text(file.lastPathComponent))
                  .accessibilityIdentifier("export-delete:" + file.lastPathComponent)
                }
              }.buttonStyle(FilePanelButtonStyle())
            }
          }
          if removeFailed { Text(tr("操作失败，请重试")) }
        } header: {
          if !files.isEmpty { Text(tr("已导出")) }
        }
      }.parkInsetList().buttonStyle(.borderless)
    }
    .alert(item: $removal) { item in
      Alert(title: Text(tr("删除导出文件？")),
            message: Text(verbatim: (names[item.id.lastPathComponent]?.count ?? 0) > 1 ? item.id.path : item.id.lastPathComponent),
            primaryButton: .destructive(Text(tr("删除"))) {
              Task {
                do {
                  try await session.removeExportedComic(item.id, modified: item.modified, size: item.size)
                  jobs.fileRemoved()
                } catch { removeFailed = true; retry += 1 }
              }
            }, secondaryButton: .cancel(Text(tr("取消"))))
    }
    .task(id: jobs.revision + retry) {
      do { files = try await session.exportedComics(); failed = false }
      catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor struct DownloadBatchBar: View {
  @Environment(\.colorScheme) private var scheme
  let selection: DownloadSelection
  let works: [LibraryWork]
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(DownloadQueue.self) private var queue
  @State private var targets: [LibraryWork] = []
  @State private var confirm = false
  @State private var busy = false
  @State private var failed = false
  @State private var photos: DownloadPhotoRequest?

  var body: some View {
    let picked = works.filter { selection.selected.contains($0.libraryID) }
    let all = !works.isEmpty && picked.count == works.count
    VStack(spacing: 8) {
      CollectionSelectionHeader(count: tr("已选择 {value0} 项").replacingOccurrences(of: "{value0}", with: String(picked.count))) {
        Button {
          selection.selected = all ? [] : Set(works.map(\.libraryID))
        } label: {
          Text(tr(all ? "取消全选" : "全选")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.disabled(works.isEmpty).accessibilityIdentifier("download-select-all")
      } trailing: {
        Button { selection.finish() } label: {
          Text(tr("取消")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
      }
      HStack(spacing: 12) {
        let images = picked.filter(DownloadPhotoRequest.eligible)
        Button { photos = DownloadPhotoRequest(works: images) } label: {
          Label(tr("保存到相册"), systemImage: "photo.badge.plus").font(.body.weight(.semibold))
            .foregroundStyle(NextTheme.tint(scheme)).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(images.isEmpty).accessibilityIdentifier("download-save-many")
         .sheet(item: $photos) { request in DownloadPhotoSheet(session: session, works: request.works, tr: tr) }
        Menu {
          queueAction(picked, resume: false)
          queueAction(picked, resume: true)
          Divider()
          Button(role: .destructive) { targets = picked; confirm = true } label: {
            Label(tr("删除下载"), systemImage: "trash")
          }
        } label: { ParkControlIcon(symbol: "ellipsis") }
          .buttonStyle(.plain).accessibilityLabel(tr("更多")).disabled(picked.isEmpty)
      }
      if failed { Text(tr("操作失败，请重试")).font(.footnote) }
    }.collectionSelectionBar()
     .disabled(busy)
     .alert(tr("删除下载？"), isPresented: $confirm) {
       Button(tr("删除"), role: .destructive) {
         busy = true; failed = false
         Task {
           defer { busy = false }
           do {
             for work in targets {
               try await queue.remove(work, fallback: session)
               selection.selected.remove(work.libraryID)
             }
             selection.finish()
           } catch { failed = true }
         }
       }
       Button(tr("取消"), role: .cancel) {}
     } message: {
       Text(tr("从下载列表移除「{title}」并删除已下载内容？")
         .replacingOccurrences(of: "{title}", with: targets.map(\.title).joined(separator: "\n")))
     }
  }

  private func queueAction(_ items: [LibraryWork], resume: Bool) -> some View {
    let eligible = items.filter { work in
      guard work.pendingDeletion == nil, let state = work.downloadStatus else { return false }
      return resume ? state == 2 || state == 4 : state == 0 || state == 1
    }
    return Button(tr(resume ? "继续下载" : "暂停下载"), systemImage: resume ? "play.fill" : "pause.fill") {
      busy = true; failed = false
      Task {
        defer { busy = false }
        do { try await queue.change(eligible, resume: resume, fallback: session); selection.finish() }
        catch { failed = true }
      }
    }.disabled(eligible.isEmpty)
  }
}

@MainActor struct DownloadTaskCard: View {
  let session: ProgressSession
  let work: LibraryWork
  let grid: Bool
  let allowRemote: Bool
  let selection: DownloadSelection
  let tr: (String) -> String
  let follow: (DownloadTileAction) -> Void
  let read: (String) -> Void
  @Environment(DownloadQueue.self) private var queue
  @Environment(\.sizeCategory) private var size
  @Environment(\.colorScheme) private var scheme
  @State private var chapters = false
  @State private var category = false
  @State private var info: DownloadRowInfo?
  @Environment(\.scenePhase) private var phase
  @State private var changing = false
  @State private var photos: DownloadPhotoRequest?
  @State private var removalFailed = false
  private var selected: Bool { selection.selected.contains(work.libraryID) }
  private var status: Int32 { info?.status ?? work.downloadStatus ?? 0 }
  private var complete: Bool { status == 3 }
  private var tint: Color {
    switch status {
    case 1: return ParkTone.Symbol.ocean
    case 2: return ParkTone.Symbol.tangerine
    case 3: return ParkTone.Symbol.mint
    case 4: return ParkTone.Symbol.rose
    default: return ParkTone.Symbol.slate
    }
  }
  private var symbol: String {
    switch status {
    case 1: return "arrow.down.circle.fill"
    case 2: return "pause.circle.fill"
    case 3: return "checkmark.circle.fill"
    case 4: return "exclamationmark.circle.fill"
    default: return "clock.fill"
    }
  }
  private var statusTitle: String {
    tr([0:"等待下载",1:"下载中",2:"已暂停",3:"下载完成",4:"下载失败"][status] ?? "等待下载")
  }
  private var detail: String {
    if let info, info.bytes > 0 {
      return ByteCountFormatter.string(fromByteCount: Int64(clamping: info.bytes), countStyle: .file)
    }
    return ""
  }

  private func action(_ cover: Bool) -> DownloadTileAction {
    DownloadTileAction.resolve(grid: grid, cover: cover, canShowDetail: work.source != "local" && work.media != "bundle",
      canRead: work.pendingDeletion == nil && work.downloadStatus == 3 && ["comic","novel","video","bundle"].contains(work.media),
      saved: work.historyChapter, chapters: work.chapters.map(\.id))
  }

  private var artwork: some View {
    let ratio: CGFloat = grid ? 0.9 : 0.78
    return DownloadArtwork(session: session, work: work, allowRemote: allowRemote, aspect: ratio)
      .aspectRatio(ratio, contentMode: .fit)
      .frame(width: grid ? nil : 80)
      .frame(maxWidth: grid ? .infinity : nil)
      .overlay(alignment: .topLeading) {
        if selection.selecting {
          CollectionMark(selected: selected).padding(6)
        }
      }.clipped().contentShape(Rectangle())
  }

  private var headline: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(work.title)
        .font(grid ? .subheadline.bold() : .headline)
        .foregroundStyle(.primary).multilineTextAlignment(.leading)
        .lineLimit(size.isAccessibilityCategory ? nil : grid ? 2 : 3)
        .fixedSize(horizontal: false, vertical: true)
      let state = HStack(spacing: 6) {
        Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
        Text(statusTitle)
      }.foregroundStyle(.secondary).font(.caption.weight(.medium))
      let bytes = detail
      if bytes.isEmpty {
        state
      } else {
        CollectionMetadata {
          state
        } trailing: {
          Text(bytes).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
      }
      if let info, !complete, let ratio = NextEngine.progress(done: info.done, total: info.total) {
        ProgressView(value: ratio).tint(tint).accessibilityLabel(Text(tr("下载")))
        HStack(spacing: 4) {
          Text("\(info.done) / \(info.total)")
          Spacer(minLength: 0)
          Text(ratio, format: .percent.precision(.fractionLength(0)))
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
  }

  @ViewBuilder private func label(_ cover: Bool) -> some View {
    if cover { artwork } else { headline }
  }
  @ViewBuilder private func link(_ cover: Bool) -> some View {
    let target = action(cover)
    if target == .unavailable { label(cover) }
    else {
      Button { follow(target) } label: { label(cover) }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tr(target == .details ? "作品详情" : work.media == "video" ? "继续播放" : "继续阅读") + " " + work.title))
        .accessibilityValue(Text(cover ? "" : statusTitle))
        .accessibilityIdentifier((cover ? "download-cover:" : "download-title:") + work.source + ":" + work.workId)
    }
  }

  @ViewBuilder private var content: some View {
    if grid { link(true); link(false) }
    else { HStack(spacing: 12) { link(true); link(false) } }
  }
  private var selectable: some View {
    Button {
      selection.toggle(work.libraryID)
      ParkHaptics.selection()
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        if grid { artwork; headline }
        else { HStack(spacing: 12) { artwork; headline } }
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(work.title).accessibilityAddTraits(selected ? [.isSelected] : [])
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if selection.selecting { selectable }
      else {
        content
        actions
        if removalFailed {
          Text(tr("删除失败，请重试")).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .padding(grid ? 0 : 14)
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .background(grid ? Color.clear : NextTheme.paper(scheme),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay {
      if selection.selecting && selected && !grid {
        RoundedRectangle(cornerRadius: 20).strokeBorder(NextTheme.tint(scheme), lineWidth: 2)
          .allowsHitTesting(false)
      }
    }
    .modifier(DownloadSelectionGesture(grid: grid, work: work, selection: selection, tr: tr))
    .task(id: ProgressKey(session: session.artworkID, id: work.libraryID, status: work.downloadStatus,
                          chapters: work.chapters.count, active: phase == .active,
                          running: queue.activeWorks.contains(work.libraryID))) {
      guard phase == .active else { return }
      await observeProgress()
    }
    .sheet(isPresented: $chapters) { chapterSheet }
    .sheet(isPresented: $category) { DownloadCategorySheet(work: work, session: session, tr: tr) }
    .sheet(item: $photos) { request in DownloadPhotoSheet(session: session, works: request.works, tr: tr) }
  }

  private struct ProgressKey: Equatable {
    let session: UUID
    let id: LibraryWorkID
    let status: Int32?
    let chapters: Int
    let active: Bool
    let running: Bool
  }

  /// Display one snapshot for queued rows. Only the worker's active transfers
  /// need live progress; finishing a transfer triggers a final snapshot.
  private func observeProgress() async {
    if info?.status != work.downloadStatus { info = nil }
    while !Task.isCancelled {
      do {
        let result = try await session.downloadRowInfo(work)
        try Task.checkCancellation()
        if result != info { info = result }
        let state = result.status
        guard queue.activeWorks.contains(work.libraryID), state == 0 || state == 1 else { return }
        try await Task.sleep(nanoseconds: state == 0 ? 5_000_000_000 : 1_000_000_000)
      } catch {
        guard !Task.isCancelled, queue.activeWorks.contains(work.libraryID),
              work.downloadStatus == 0 || work.downloadStatus == 1 else { return }
        do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
      }
    }
  }

  private var actions: some View {
    HStack(spacing: 0) {
      if !work.chapters.isEmpty {
        Button { chapters = true } label: {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
              Image(systemName: "list.bullet.rectangle")
              if !grid && !size.isAccessibilityCategory { Text(tr("章节")) }
              Text(String(work.chapters.count)).monospacedDigit()
            }.font(.subheadline.weight(.medium)).fixedSize()
            ParkControlIcon(symbol: "list.bullet.rectangle")
          }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(tr("下载的章节"))
          .accessibilityValue(Text(String(work.chapters.count)))
          .accessibilityIdentifier("download-chapters")
      }
      Spacer(minLength: 0)
      if work.pendingDeletion == nil {
        if !complete {
          let resume = status == 2 || status == 4
          Button {
            changing = true
            Task { await queue.toggle(work, resume: resume, fallback: session); changing = false }
          } label: {
            ParkControlIcon(symbol: status == 4 ? "arrow.clockwise" : resume ? "play.fill" : "pause.fill")
          }.buttonStyle(.plain).disabled(changing).foregroundStyle(tint)
            .accessibilityLabel(tr(status == 4 ? "重试" : resume ? "继续" : "暂停"))
            .accessibilityIdentifier("download-toggle:" + work.source + ":" + work.workId)
        }
        if complete && DownloadPhotoRequest.eligible(work) {
          Button { photos = DownloadPhotoRequest(works: [work]) } label: {
            ParkControlIcon(symbol: "photo.badge.plus")
          }.buttonStyle(.plain).foregroundStyle(ParkTone.Symbol.mint).accessibilityLabel(tr("保存到相册"))
           .accessibilityIdentifier("download-save-one")
        }
      }
      DownloadRemovalMenu(work: work, session: session, tr: tr, failed: $removalFailed, videoInfo: info, editCategory: { category = true })
    }
  }

  private var chapterSheet: some View {
    DownloadedChaptersSheet(work: work, tr: tr, close: { chapters = false }, read: read) {
      if work.media == "comic" { ComicExportActions(jobs: queue.exports, work: work, session: session, tr: tr) }
    }
  }
}

@MainActor struct DownloadedChaptersSheet<Actions: View>: View {
  let work: LibraryWork
  let tr: (String) -> String
  let close: () -> Void
  let read: (String) -> Void
  @ViewBuilder let actions: () -> Actions

  var body: some View {
    ErokoSheet(title: tr("下载的章节"), closeTitle: tr("关闭"), close: close) {
      EmptyView()
    } content: {
      List {
        Section {
          Text(work.title).font(.headline).fixedSize(horizontal: false, vertical: true)
          actions()
        }
        ForEach(work.chapters, id: \.id) { chapter in
          Button {
            close()
            read(chapter.id)
          } label: {
            HStack(spacing: 10) {
              Image(systemName: work.historyChapter == chapter.id ? "bookmark.fill" : "doc.text").foregroundStyle(ParkTone.Symbol.mint)
              Text(chapter.title).multilineTextAlignment(.leading)
              Spacer()
              Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
            }.frame(minHeight: 44).contentShape(Rectangle())
          }.buttonStyle(.plain).parkListRow()
        }
      }.parkInsetList()
    }
  }
}
