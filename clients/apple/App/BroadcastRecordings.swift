import ParkCore
import SwiftUI
#if os(iOS)
import UIKit
import Photos
#endif

@MainActor @Observable final class BroadcastRecorder {
  private struct Job {
    let task: Task<Void, Never>
    var stopping = false
  }

  private var jobs: [LibraryWorkID: Job] = [:]
  private(set) var failures: Set<LibraryWorkID> = []
  private(set) var revision = 0
  var isBusy: Bool { !jobs.isEmpty }
  func contains(_ id: LibraryWorkID) -> Bool { jobs[id] != nil }
  func isStopping(_ id: LibraryWorkID) -> Bool { jobs[id]?.stopping == true }

  func start(_ library: SourceLibrary, work: LibraryWork) {
    let id = work.libraryID
    guard jobs[id] == nil else { return }
    failures.remove(id)
    let task = Task {
      #if os(iOS)
      let allowance = UIApplication.shared.beginBackgroundTask(withName: "ParkRecording") {
        Task { @MainActor in self.stop(id) }
      }
      #endif
      var session: ProgressSession?
      do {
        try Task.checkCancellation()
        let opened = try await ProgressSession.openApplicationLibrary()
        session = opened
        try Task.checkCancellation()
        try await opened.captureBroadcast(library, work: work)
      } catch {
        if !Task.isCancelled { failures.insert(id) }
      }
      await session?.close()
      #if os(iOS)
      if allowance != .invalid { UIApplication.shared.endBackgroundTask(allowance) }
      #endif
      jobs.removeValue(forKey: id)
      revision += 1
    }
    jobs[id] = Job(task: task)
    revision += 1
  }

  func stop(_ id: LibraryWorkID) {
    guard let job = jobs[id], !job.stopping else { return }
    jobs[id]?.stopping = true
    job.task.cancel()
  }

  func stopAll() {
    for id in Array(jobs.keys) { stop(id) }
  }
}

@MainActor struct LiveCapturePanel<Actions: View>: View {
  let active: Bool
  let stopping: Bool
  let failed: Bool
  let tr: (String) -> String
  let play: () -> Void
  let toggle: () -> Void
  let manage: () -> Void
  @ViewBuilder let actions: () -> Actions

  private var command: String {
    tr(stopping ? "正在结束录制" : active ? "停止录制" : "开始录制")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ParkAdaptiveActions(maxColumns: 2) {
        Button(action: play) {
          Label(tr("播放直播"), systemImage: "play.fill").frame(maxWidth: .infinity)
        }.parkPrimary().accessibilityIdentifier("live-play")

        Button(action: toggle) {
          Label {
            Text(command)
          } icon: {
            if stopping { ProgressView().controlSize(.small) }
            else { Image(systemName: active ? "stop.fill" : "record.circle") }
          }.frame(maxWidth: .infinity)
        }.parkSecondary().controlSize(.large).foregroundStyle(active ? Color.red : Color.primary)
          .disabled(stopping)
          .accessibilityValue(active && !stopping ? tr("正在录制") : command)
          .accessibilityIdentifier("live-record-toggle")

        Button(action: manage) {
          Label(tr("录制分卷"), systemImage: "rectangle.stack").frame(maxWidth: .infinity)
        }.parkSecondary().controlSize(.large).accessibilityIdentifier("live-recordings")
        actions()
      }
      if failed {
        Label(tr("录制失败，已保存已有内容"), systemImage: "exclamationmark.triangle")
          .font(.footnote).foregroundStyle(.secondary)
      }
    }
  }
}

/// Group and format once per refresh, not every time a save dialog changes.
/// Each item retains its real volume numbers, including gaps after deletion.
private struct RecordingCatalog {
  struct Item: Identifiable {
    let row: RecordedBroadcast
    let detail: String?
    var id: String { row.id }
  }
  let active: [Item]
  let archived: [Item]
  var empty: Bool { active.isEmpty && archived.isEmpty }

  init(_ records: [RecordedBroadcast]) {
    let iso = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let entries = records.map { row -> Item in
      var parts: [String] = []
      if let raw = row.startedAt, let date = fractional.date(from: raw) ?? iso.date(from: raw) {
        parts.append(date.formatted(date: .numeric, time: .shortened))
      }
      if let seconds = row.seconds, let n = Int(exactly: seconds.rounded(.down)), n >= 0 {
        parts.append(String(format: "%02ld:%02ld:%02ld", n / 3600, n / 60 % 60, n % 60))
      }
      if let bytes = row.bytes { parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
      return Item(row: row, detail: parts.isEmpty ? nil : parts.joined(separator: "  ·  "))
    }
    active = entries.filter { $0.row.active }
    archived = entries.filter { !$0.row.active }
  }
}

@MainActor struct BroadcastRecordings: View {
  let session: ProgressSession
  let tr: (String) -> String
  let back: () -> Void
  var liveLocale: String?
  var incognito = false
  @State private var liveSites = false
  private var openLive: (() -> Void)? {
    guard liveLocale != nil else { return nil }
    return { liveSites = true }
  }
  @Environment(BroadcastRecorder.self) private var recorder
  @Environment(\.sizeCategory) private var textSize: ContentSizeCategory
  @State private var catalog: RecordingCatalog?
  @State private var query = ""
  @Environment(\.scenePhase) private var phase
  @Environment(\.colorScheme) private var scheme
  @State private var selection: RecordingVolume?
  @State private var failed = false
  @State private var retry = 0
  private struct Removal: Identifiable {
    let id = UUID()
    let row: RecordedBroadcast
    let part: RecordingVolume?
  }
  @State private var removal: Removal?
  @State private var toPhotos = false
  @State private var committing = false
  @State private var deleting: String?
  @State private var saving: RecordingVolume?
  @State private var staged: RecordingExport?
  @State private var picking = false
  @State private var notice: String?

  private var busy: Bool { saving != nil || deleting != nil || staged != nil }

  private func closeRecording() { selection = nil; liveSites = false }

  var body: some View {
    ParkPush(isPresented: selection != nil || liveSites, back: closeRecording) {
      VStack(spacing: 0) {
        ParkTitleBar(backTitle: tr("返回"), title: tr("录制分卷"), back: back)
        if let notice {
          Text(tr(notice)).font(.subheadline).multilineTextAlignment(.center)
            .padding(.horizontal, ParkGap.page).padding(.vertical, 8)
        }
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 14) {
            if failed {
              ParkEmptyState(icon: "exclamationmark.triangle", title: tr("无法读取录制文件"),
                             actionTitle: tr("重试"), action: { retry += 1 })
            }
            if let catalog {
              if !catalog.active.isEmpty {
                ErokoHeading(title: tr("正在录制"), icon: "waveform", count: catalog.active.count)
                ForEach(catalog.active) { recordingCard($0) }
              }
              if catalog.empty && !failed {
                ParkEmptyState(icon: "record.circle", title: tr("暂无内容"),
                               detail: [tr("直播"), tr("作品详情"), tr("开始录制")].joined(separator: "  ›  "),
                               actionTitle: tr("直播"), action: openLive)
                  .padding(.top, 46).frame(maxWidth: .infinity)
              } else if !catalog.archived.isEmpty {
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let items = term.isEmpty ? catalog.archived : catalog.archived.filter {
                  $0.row.title.localizedStandardContains(term) || $0.row.source.localizedStandardContains(term)
                }
                ErokoHeading(title: tr("录制分卷"), icon: "rectangle.stack", count: items.count)
                if catalog.archived.count > 3 || !query.isEmpty {
                  ParkSearchField(title: tr("搜索"), text: $query, clearTitle: tr("清空"), submit: {})
                }
                if items.isEmpty { ParkEmptyState(icon: "magnifyingglass", title: tr("没有匹配的记录")) }
                ForEach(items) { recordingCard($0) }
              }
            } else if !failed { ProgressView().frame(maxWidth: .infinity, minHeight: 160) }
          }.erokoColumn()
        }.parkScroll().refreshable { retry += 1 }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .nextCanvas()
      .task(id: [retry, recorder.revision, phase == .active && selection == nil && !liveSites ? 1 : 0]) {
        if phase == .active && selection == nil && !liveSites { await reload() }
      }
      .task(id: saving.map { [$0.recording.id, String($0.number)] }) {
        if let saving { await prepare(saving) }
      }
      .alert(item: $removal) { selection in
        let name = selection.part.map { tr("录制分卷") + " " + String(UInt64($0.number) + 1) }
        return Alert(title: Text(name.map { tr("删除") + " · " + $0 } ?? tr("删除录制")),
              message: Text(name == nil ? selection.row.title + "\n" + tr("删除这次录制及其全部文件？") : selection.row.title),
              primaryButton: .destructive(Text(tr("删除"))) { remove(selection) },
              secondaryButton: .cancel(Text(tr("取消"))))
      }
      .sheet(isPresented: $picking, onDismiss: clearFile) {
        if let staged {
          #if os(iOS)
          RecordingPicker(url: staged.file) { saved in
            if saved { notice = "已保存" }
            picking = false
          }
          #else
          VStack(spacing: 16) {
            SavedFileExportButton(url: staged.file, filename: staged.file.lastPathComponent,
                                  label: tr("保存到本地"), tr: tr)
            Button(tr("完成")) { picking = false }
          }.padding()
          #endif
        }
      }
    } destination: {
      if let selection {
        let row = selection.recording
        MovieReader(key: ChapterKey(source: row.source, workId: row.work, chapterId: "_"),
          title: row.title, incognito: true, showBack: true, tr: tr, back: closeRecording,
          recording: selection)
      } else if liveSites, let liveLocale {
        SourceDirectory(session: session, locale: liveLocale, incognito: incognito,
                        tr: tr, liveOnly: true, close: closeRecording)
      }
    }
  }

  private func recordingCard(_ item: RecordingCatalog.Item) -> some View {
    let row = item.row
    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        ParkGlyph(name: row.active ? "waveform" : "video.fill", tint: row.active ? .red : NextTheme.tint(scheme), size: 38)
        VStack(alignment: .leading, spacing: 4) {
          Text(row.title).font(.headline).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
          Text(tr(status(row))).font(.subheadline).foregroundStyle(row.active ? Color.red : Color.secondary)
        }
        Spacer(minLength: 0)
        if !row.active && (row.volumes.count != 1 || row.unavailable == true) {
          Menu {
            Button(role: .destructive) { removal = Removal(row: row, part: nil) } label: {
              Label(tr("删除录制"), systemImage: "trash")
            }
          } label: { ParkControlIcon(symbol: "ellipsis") }
            .parkRoundButton().disabled(busy)
            .accessibilityLabel(tr("更多")).accessibilityIdentifier("record-more-" + row.id)
        }
      }
      if let metadata = item.detail {
        Text(metadata).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
      }
      if row.active && recorder.contains(row.libraryID) {
        Button { recorder.stop(row.libraryID) } label: {
          Label(tr(recorder.isStopping(row.libraryID) ? "正在结束录制" : "停止录制"), systemImage: "stop.fill")
            .frame(maxWidth: .infinity, minHeight: 30)
        }.parkSecondary().tint(.red).disabled(recorder.isStopping(row.libraryID))
      } else if !row.active && row.unavailable != true {
        if row.volumes.isEmpty { Text(tr("暂无内容")).font(.subheadline).foregroundStyle(.secondary) }
        ForEach(row.volumes, id: \.self) { number in
          Divider()
          volumeRow(RecordingVolume(row, number: number))
        }
      }
    }.erokoPanel()
  }

  @ViewBuilder private func volumeRow(_ part: RecordingVolume) -> some View {
    ViewThatFits(in: .horizontal) {
      if textSize < .extraExtraExtraLarge {
        HStack(spacing: 8) { volumeActions(part) }
      }
      VStack(alignment: .leading, spacing: 8) { volumeActions(part) }
    }
  }

  @ViewBuilder private func volumeActions(_ part: RecordingVolume) -> some View {
    let title = tr("录制分卷") + " " + String(UInt64(part.number) + 1)
    let id = part.recording.id + "-" + String(part.number)
    Button { selection = part } label: {
      HStack(spacing: 8) {
        Image(systemName: "play.circle.fill").font(.system(size: 26)).foregroundStyle(NextTheme.tint(scheme))
        Text(title).font(.body.weight(.medium)).multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(busy).accessibilityIdentifier("record-play-" + id)
    HStack(spacing: 4) {
      if saving?.recording.id == part.recording.id && saving?.number == part.number {
        ProgressView().accessibilityLabel(tr("正在导出…"))
        if !committing { Button(tr("取消")) { saving = nil }.parkSecondary() }
      } else {
        #if os(iOS)
        Menu {
          Button { beginSave(part, photos: true) } label: {
            Label(tr("保存到相册") + " · MP4", systemImage: "photo.on.rectangle")
          }.accessibilityIdentifier("record-to-photos")
          Button { beginSave(part, photos: false) } label: {
            Label(tr("文件") + " · MP4", systemImage: "folder")
          }.accessibilityIdentifier("record-to-files")
        } label: {
          Label(tr("保存"), systemImage: "square.and.arrow.down")
            .font(.subheadline.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 4)
            .frame(minHeight: 44).contentShape(Capsule())
        }.buttonStyle(.plain).parkFilterPill(active: false).disabled(busy).accessibilityHint(tr("导出视频文件"))
          .accessibilityIdentifier("record-save-" + id)
        #else
        Button(tr("保存")) { beginSave(part, photos: false) }.parkSecondary().disabled(busy)
        #endif
      }
      Button(role: .destructive) { removal = Removal(row: part.recording, part: part) } label: {
        ParkControlIcon(symbol: "trash").foregroundStyle(Color.red)
      }.buttonStyle(.borderless).disabled(busy)
        .accessibilityLabel(tr("删除") + " " + title).accessibilityIdentifier("record-delete-" + id)
    }
  }

  private func beginSave(_ part: RecordingVolume, photos: Bool) {
    guard !busy else { return }
    notice = nil
    toPhotos = photos
    saving = part
  }

  private func prepare(_ part: RecordingVolume) async {
    defer { if !Task.isCancelled { saving = nil } }
    let photos = toPhotos
    do {
      #if os(iOS)
      if photos {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        try Task.checkCancellation()
        guard status == .authorized || status == .limited else {
          notice = "需要存储权限才能保存视频"
          return
        }
      }
      #endif
      let file = try await session.exportRecording(part)
      guard !Task.isCancelled else { file.discard(); return }
      #if os(iOS)
      if photos {
        committing = true
        defer { committing = false; file.discard() }
        try await PHPhotoLibrary.shared().performChanges {
          PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file.file, options: nil)
        }
        notice = "已保存到相册"
        return
      }
      #endif
      staged = file
      picking = true
    } catch { if !Task.isCancelled { notice = "导出失败，请重试" } }
  }

  private func clearFile() {
    staged?.discard()
    staged = nil
  }

  private func remove(_ selection: Removal) {
    let row = selection.row
    guard !busy, !row.active else { return }
    deleting = row.id
    notice = nil
    Task {
      defer { deleting = nil; retry += 1 }
      do {
        if let part = selection.part { try await session.deleteVolume(part) }
        else { try await session.deleteRecording(row) }
      }
      catch { notice = "删除失败，请重试" }
    }
  }

  private func reload() async {
    repeat {
      do {
        let current = try await session.recordings()
        try Task.checkCancellation()
        catalog = RecordingCatalog(current)
        failed = false
        if recorder.isBusy { try await Task.sleep(nanoseconds: 1_000_000_000) }
      } catch {
        if !Task.isCancelled { failed = true }
        return
      }
    } while recorder.isBusy && !Task.isCancelled
  }

  private func status(_ row: RecordedBroadcast) -> String {
    if row.unavailable == true { return "无法读取录制文件" }
    if row.active && recorder.isStopping(row.libraryID) { return "正在结束录制" }
    switch row.status {
    case "recording": return "正在录制"
    case "stopping": return "正在结束录制"
    case "finished": return "录制已完成"
    case "interrupted": return "录制已中断，已保存已有内容"
    default: return "录制失败，已保存已有内容"
    }
  }
}

#if os(iOS)
private struct RecordingPicker: UIViewControllerRepresentable {
  let url: URL
  let finished: (Bool) -> Void

  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let finished: (Bool) -> Void
    init(_ finished: @escaping (Bool) -> Void) { self.finished = finished }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished(false) }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      finished(!urls.isEmpty)
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(finished) }
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    picker.delegate = context.coordinator
    return picker
  }
  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
#endif
