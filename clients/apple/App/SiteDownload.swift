import ParkCore
import SwiftUI

@MainActor struct SiteDownload: View {
  let session: ProgressSession
  let library: SourceLibrary
  let detail: SiteWork
  let work: LibraryWork
  let tr: (String) -> String
  @Environment(\.dismiss) private var dismiss
  @Environment(DownloadQueue.self) private var queue
  @State private var selected: Set<String>
  @State private var pickingLine = false
  @State private var grant: VideoLines?
  @State private var options: [VideoLine] = []
  @State private var message: String?
  @State private var retry = 0
  @State private var saving = false

  init(session: ProgressSession, library: SourceLibrary, detail: SiteWork, work: LibraryWork,
       tr: @escaping (String) -> String, initialSelection: Set<String> = []) {
    self.session = session; self.library = library; self.detail = detail; self.work = work; self.tr = tr
    _selected = State(initialValue: initialSelection.intersection(work.chapters.map(\.id)))
  }

  private var chapters: [OfflineChapter] {
    work.chapters.count == 1 ? work.chapters : work.chapters.filter { selected.contains($0.id) }
  }

  private var selectedCount: Int {
    work.chapters.count == 1 ? 1 : selected.count
  }

  var body: some View {
    ErokoSheet(
      title: tr("选择要下载的章节（{count}）").replacingOccurrences(of: "{count}", with: String(selectedCount)),
      closeTitle: tr("取消"), close: { dismiss() }, closeID: "download-dismiss"
    ) {
      if work.chapters.count > 1 {
        Button(tr(selectedCount == work.chapters.count ? "取消全选" : "全选")) {
          selected = selectedCount == work.chapters.count ? [] : Set(work.chapters.map(\.id))
        }
      }
    } content: {
      List {
        Section {
          if work.chapters.count == 1, let only = work.chapters.first {
            Label(only.title, systemImage: work.media == "video" ? "film" : "book")
              .frame(maxWidth: .infinity, alignment: .leading)
          } else {
            ForEach(work.chapters, id: \.id) { row in
              ChapterSelectionRow(row: row, selected: $selected)
            }
          }
        } header: {
          Text(detail.title).textCase(nil).font(.headline).lineLimit(3).foregroundStyle(.primary)
        }
      }.parkInsetList()
        .safeAreaInset(edge: .bottom) {
          VStack(spacing: 12) {
            if let message, !pickingLine { Text(tr(message)).font(.callout).foregroundStyle(.secondary) }
            Button {
              if work.media == "video" {
                message = nil; grant = nil; options = []
                pickingLine = true
              } else { save(index: nil) }
            } label: {
              if saving { ProgressView() }
              else {
                Label(tr(work.media == "video" ? "选择下载线路" : "开始下载"), systemImage: "arrow.down.circle.fill")
                  .frame(maxWidth: .infinity)
              }
            }.parkPrimary().disabled(selectedCount == 0)
          }.padding(ParkGap.page)
        }
        .navigationDestination(isPresented: $pickingLine) { lines }
    }.disabled(saving).interactiveDismissDisabled(saving)
  }

  private var lines: some View {
    List {
      if grant == nil && message == nil || saving {
        ProgressView().frame(maxWidth: .infinity, minHeight: 80)
      }
      if let message { Text(tr(message)).foregroundStyle(.secondary) }
      ForEach(Array(options.enumerated()), id: \.offset) { index, line in
        Button { save(index: UInt32(index)) } label: {
          HStack(spacing: 12) {
            Text(line.label).font(.body.weight(.medium))
            Spacer()
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint).font(.title2)
          }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain).parkListRow(.regular)
      }
      if options.isEmpty && message != nil {
        Button { retry += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }
      }
    }.parkInsetList().nextCanvas().navigationTitle(tr("选择下载线路"))
    .task(id: retry) {
      guard let episode = chapters.first?.id else { return }
      grant = nil
      options = []
      message = nil
      do {
        let found = try await session.videoChoices(library,
          key: ChapterKey(source: work.source, workId: work.workId, chapterId: episode))
        try Task.checkCancellation()
        grant = found
        options = found.options()
        if options.isEmpty { message = "此影片暂无可用播放地址" }
      } catch { if !Task.isCancelled { message = siteMessage(error) } }
    }
    .onDisappear { message = nil; grant = nil; options = [] }
  }

  private func save(index: UInt32?) {
    guard !saving, selectedCount > 0 else { return }
    let chosen = chapters, authorization = grant
    saving = true
    message = nil
    Task {
      defer { saving = false }
      do {
        try await session.enqueueDownload(work: work, detail: detail, chapters: chosen, lines: authorization, index: index)
        queue.didEnqueue()
        dismiss()
      } catch { message = "保存失败，请重试" }
    }
  }
}

struct ChapterSelectionRow: View {
  let row: OfflineChapter
  @Binding var selected: Set<String>
  var body: some View {
    let included = selected.contains(row.id)
    Button {
      if included { selected.remove(row.id) } else { selected.insert(row.id) }
    } label: {
      HStack(spacing: 12) {
        Image(systemName: included ? "checkmark.circle.fill" : "circle").font(.title3)
          .foregroundStyle(included ? Color.accentColor : Color.secondary)
        Text(row.title).multilineTextAlignment(.leading)
        Spacer()
      }.frame(minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain).parkListRow().accessibilityAddTraits(included ? .isSelected : [])
  }
}

@MainActor struct SiteChapterDirectory: View {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.dynamicTypeSize) private var typeSize
  let session: ProgressSession
  let library: SourceLibrary
  let detail: SiteWork
  let work: LibraryWork
  let tr: (String) -> String
  let canDownload: Bool
  var resumeID: String? = nil
  @State private var playback: ChapterProgress?
  let open: (OfflineChapter) -> Void
  @State private var descending = false
  @State private var editing = false
  @State private var selected = Set<String>()
  @State private var readIDs = Set<String>()
  @State private var downloading = false
  @State private var saving = false
  @State private var saveFailed = false
  @State private var loadFailed = false
  @State private var revision = 0

  private var rows: [OfflineChapter] { descending ? Array(work.chapters.reversed()) : work.chapters }


  var body: some View {
    if !work.chapters.isEmpty {
      Group {
        if work.media == "video" && work.contentDomain == "aiDrama" {
          DramaEpisodes(episodes: work.chapters, current: resumeID, progress: playback,
                        tr: tr, manage: choose, play: open)
            .task(id: resumeID) {
              guard let resumeID else { playback = nil; return }
              let value = try? await session.read(ChapterKey(source: work.source, workId: work.workId, chapterId: resumeID))
              if !Task.isCancelled { playback = value }
            }
        } else {
          LazyVStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
              Text(tr("章节")).font(.title3.bold())
              Text(String(work.chapters.count)).monospacedDigit().font(.subheadline.bold()).foregroundStyle(.secondary)
              Spacer(minLength: 0)
              Button { descending.toggle() } label: {
                ParkControlIcon(symbol: descending ? "arrow.up" : "arrow.down")
              }.parkRoundButton().accessibilityLabel(tr(descending ? "正序" : "倒序"))
              ViewThatFits(in: .horizontal) {
                if !typeSize.isAccessibilitySize {
                  Button { choose([]) } label: {
                    Label(tr("管理章节"), systemImage: "checklist")
                  }.parkSecondary().controlSize(.large).fixedSize()
                }
                Button { choose([]) } label: { ParkControlIcon(symbol: "checklist") }
                  .parkRoundButton().accessibilityLabel(tr("管理章节"))
              }.accessibilityIdentifier("detail-manage")
            }
            if loadFailed { Button { revision += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkSecondary() }
            ForEach(rows, id: \.id) { row in
              let current = row.id == resumeID
              Button { open(row) } label: {
                HStack(spacing: 12) {
                  Image(systemName: work.media == "video" ? "play.circle.fill" : "book.fill")
                    .foregroundStyle(current ? Color.accentColor : NextTheme.accent).font(.title3).frame(width: 25)
                  Text(row.title).font(.body.weight(current ? .bold : .medium)).multilineTextAlignment(.leading)
                  Spacer(minLength: 0)
                  if readIDs.contains(row.id) { Image(systemName: "checkmark.circle.fill").foregroundStyle(ParkTone.mint).accessibilityLabel(tr("已读")) }
                  Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
                }.padding(.horizontal, 15).padding(.vertical, 8).frame(minHeight: 56)
                 .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 17))
                 .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(current ? Color.accentColor : .clear))
                 .contentShape(Rectangle())
              }.buttonStyle(.plain).contextMenu {
                Button { choose([row.id]) } label: { Label(tr("管理章节"), systemImage: "checklist") }
              }
            }
          }
        }
      }
      .task(id: revision) {
        guard work.media != "video" else { return }
        do {
          let saved = try await session.readChapterIDs(source: work.source, work: work.workId)
          try Task.checkCancellation()
          readIDs = saved; loadFailed = false
        } catch { if !Task.isCancelled { loadFailed = true } }
      }
      .sheet(isPresented: $editing) {
        ErokoSheet(
          title: tr("已选 {count}").replacingOccurrences(of: "{count}", with: String(selected.count)),
          closeTitle: tr("取消"), close: { editing = false }
        ) {
          Button(tr(selected.count == work.chapters.count ? "取消全选" : "全选")) {
            selected = selected.count == work.chapters.count ? [] : Set(work.chapters.map(\.id))
          }
        } content: {
          VStack(spacing: 10) {
          List(rows, id: \.id) { row in
            ChapterSelectionRow(row: row, selected: $selected)
          }.parkInsetList()
          if saveFailed { Text(tr("保存失败，请重试")) }
          let actions = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
          actions {
            if work.media != "video" {
              Menu {
                Button(tr("标为已读")) { mark(work.chapters.filter { selected.contains($0.id) }, read: true) }
                Button(tr("标为未读")) { mark(work.chapters.filter { selected.contains($0.id) }, read: false) }
                if selected.count == 1, let id = selected.first {
                  let earlier = Array(work.chapters.prefix { $0.id != id })
                  Button(tr("之前的章节标为已读")) { mark(earlier, read: true) }.disabled(earlier.isEmpty)
                }
              } label: {
                Label(tr("管理"), systemImage: "checklist").frame(maxWidth: .infinity)
              }.parkSecondary().controlSize(.large).disabled(selected.isEmpty)
            }
            if canDownload {
              Button { downloading = true } label: { Label(tr("下载"), systemImage: "arrow.down.circle").frame(maxWidth: .infinity) }.parkPrimary().disabled(selected.isEmpty)
            }
          }.padding(.horizontal, ParkGap.page).padding(.bottom, 12)
          }
        }
        #if os(macOS)
        .frame(minWidth: 320, minHeight: 300)
        #endif
        .disabled(saving).interactiveDismissDisabled(saving)
        .sheet(isPresented: $downloading) {
          SiteDownload(session: session, library: library, detail: detail, work: work, tr: tr, initialSelection: selected)
        }
      }
    }
  }

  private func choose(_ ids: Set<String>) {
    selected = ids; saveFailed = false; editing = true
  }

  private func mark(_ chapters: [OfflineChapter], read: Bool) {
    guard !saving, !chapters.isEmpty else { return }
    saving = true; saveFailed = false
    Task {
      defer { saving = false }
      do {
        try await session.markChapters(chapters, source: work.source, work: work.workId, read: read)
        revision += 1; editing = false
      } catch { saveFailed = true }
    }
  }
}

@MainActor struct DramaEpisodes: View {
  let episodes: [OfflineChapter]
  let current: String?
  let progress: ChapterProgress?
  let tr: (String) -> String
  let manage: (Set<String>) -> Void
  let play: (OfflineChapter) -> Void
  @State private var reverse = false
  @State private var chosenGroup: Int?
  @Environment(\.colorScheme) private var scheme
  @Environment(\.sizeCategory) private var size
  private let batch = 24
  private var resumeIndex: Int? { episodes.firstIndex { $0.id == current } }
  private var ranges: [Int] {
    let starts = Array(stride(from: 0, to: episodes.count, by: batch))
    return reverse ? Array(starts.reversed()) : starts
  }
  private var start: Int {
    if let chosenGroup, episodes.indices.contains(chosenGroup) { return chosenGroup }
    if let resumeIndex { return resumeIndex / batch * batch }
    return ranges.first ?? 0
  }
  private var indices: [Int] {
    let range = start..<min(start + batch, episodes.count)
    return reverse ? Array(range.reversed()) : Array(range)
  }

  private func shortTitle(_ index: Int) -> String {
    let title = episodes[index].title.trimmingCharacters(in: .whitespaces)
    let normalized = title.replacingOccurrences(of: " ", with: "")
    if title.isEmpty { return String(index + 1) }
    if normalized.hasPrefix("第") && normalized.hasSuffix("集") {
      let digits = normalized.dropFirst().dropLast()
      if !digits.isEmpty && digits.allSatisfy(\.isNumber) { return String(digits) }
    }
    return title
  }

  private func rangeTitle(_ index: Int) -> String {
    "\(index + 1)–\(min(index + batch, episodes.count))"
  }

  @ViewBuilder private var groupBar: some View {
    if size.isAccessibilityCategory || ranges.count > 12 {
      Menu {
        ForEach(ranges, id: \.self) { index in
          Button { chosenGroup = index } label: {
            if start == index { Label(rangeTitle(index), systemImage: "checkmark") }
            else { Text(rangeTitle(index)) }
          }
        }
      } label: {
        HStack {
          Text(rangeTitle(start)).font(.headline.monospacedDigit())
          Spacer()
          Image(systemName: "chevron.up.chevron.down").font(.subheadline.bold())
        }.padding(.horizontal, 16).padding(.vertical, 10)
          .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
      }.buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityIdentifier("episode-range")
    } else {
      ScrollViewReader { proxy in
        ScrollView(.horizontal, showsIndicators: false) {
          ParkGlassGroup {
            HStack(spacing: 10) {
              ForEach(ranges, id: \.self) { offset in
                Button { chosenGroup = offset } label: {
                  Text(rangeTitle(offset))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 15).padding(.vertical, 8)
                    .foregroundStyle(start == offset ? NextTheme.tint(scheme) : Color.primary)
                    .parkFilterPill(active: start == offset)
                }.buttonStyle(.plain).id(offset)
                  .accessibilityAddTraits(start == offset ? .isSelected : [])
                  .accessibilityIdentifier("episode-group-" + String(offset))
              }
            }
          }.padding(.vertical, 4)
        }.onAppear { proxy.scrollTo(start, anchor: .center) }
         .onChange(of: start) { _, value in proxy.scrollTo(value, anchor: .center) }
      }
    }
  }

  private func cell(_ index: Int) -> some View {
    let row = episodes[index]
    let active = row.id == current
    return Button { play(row) } label: {
      HStack(spacing: 4) {
        if active { Image(systemName: "play.fill").font(.caption2) }
        Text(shortTitle(index)).font(.body.monospacedDigit().weight(.semibold))
          .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      }
      .padding(.horizontal, 5).padding(.vertical, 9)
      .frame(maxWidth: .infinity, minHeight: 48)
      .foregroundStyle(active ? Color.white : Color.primary)
      .background(active ? NextTheme.accent : NextTheme.paper(scheme),
                  in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityIdentifier("episode-" + String(index + 1))
      .accessibilityLabel(row.title).accessibilityAddTraits(active ? .isSelected : [])
      .contextMenu { Button(tr("管理章节")) { manage([row.id]) } }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        ParkGlyph(name: "play.square.stack.fill", tint: NextTheme.accent, size: 34)
        Text(tr("选集 · {count}").replacingOccurrences(of: "{count}", with: String(episodes.count)))
          .font(.headline).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        Spacer(minLength: 0)
        Button {
          reverse.toggle()
          chosenGroup = reverse ? ranges.first : 0
        } label: { ParkControlIcon(symbol: reverse ? "arrow.up" : "arrow.down") }
          .parkRoundButton().accessibilityLabel(tr(reverse ? "正序" : "倒序"))
          .accessibilityIdentifier("episode-sort")
        Button { manage([]) } label: { ParkControlIcon(symbol: "checklist") }
          .parkRoundButton().accessibilityLabel(tr("管理章节"))
          .accessibilityIdentifier("episode-manage")
      }
      if let resumeIndex {
        let episode = episodes[resumeIndex]
        Button { play(episode) } label: {
          HStack(spacing: 12) {
            Image(systemName: "play.circle.fill").font(.title).foregroundStyle(NextTheme.tint(scheme))
            VStack(alignment: .leading, spacing: 5) {
              Text(tr("上次看到这里")).font(.caption).foregroundStyle(NextTheme.muted(scheme))
              Text(episode.title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
              if let progress, progress.key.chapterId == episode.id, progress.durationSeconds > 0 {
                ProgressView(value: min(1, max(0, Double(progress.positionSeconds) / Double(progress.durationSeconds))))
                  .tint(NextTheme.tint(scheme))
              }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.forward").font(.footnote.weight(.bold)).foregroundStyle(.secondary)
          }.padding(12).parkGlass(radius: 16, interactive: true)
        }.buttonStyle(.plain).accessibilityIdentifier("episode-continue")
      }
      if episodes.count > batch { groupBar }
      let long = indices.contains { shortTitle($0).count > 4 }
      let minimum: CGFloat = size.isAccessibilityCategory ? 122 : (long ? 126 : 54)
      LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 9)], spacing: 10) {
        ForEach(indices, id: \.self) { i in cell(i) }
      }
    }.padding(.vertical, 10)
  }
}
