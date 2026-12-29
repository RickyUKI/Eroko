import ParkCore
import SwiftUI

/// A stable projection keeps a filter change separate from navigation and
/// thumbnail updates. Each attachment remains owned by its original entry.
private struct AlbumGroup: Identifiable {
    let entry: AlbumEntry
    let attachments: [AlbumAttachment]
    var id: String { entry.id }
}

@MainActor struct SiteAlbumPage: View {
    let session: ProgressSession
    let library: SourceLibrary
    let site: InstalledSite
    let scope: Data
    let locale: String
    let incognito: Bool
    let tr: (String) -> String
    let close: () -> Void
    @State private var prompt = SitePrompt()
    @State private var album = SiteAlbum()
    @State private var groups: [AlbumGroup] = []
    @State private var expanded = Set<String>()
    @State private var layoutVersion = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var media = "all"
    @State private var columns = 3
    @State private var collapsed = false
    @State private var saving = false
    @State private var dates: ClosedRange<Date>?
    @State private var pickingDates = false
    @State private var selected: AlbumEntry?
    @State private var failure: String?
    @State private var settingsFailed = false
    @State private var loading = false
    @State private var reset = true
    @State private var generation = 0

    private func matching(_ entry: AlbumEntry) -> [AlbumAttachment] {
        guard entry.matches(from: dates?.lowerBound, through: dates?.upperBound) else { return [] }
        return entry.media.filter { media == "all" || $0.kind == media }
    }

    private func fetch(reset: Bool) {
        self.reset = reset
        generation += 1
    }

    private func project(_ source: SiteAlbum) -> [AlbumGroup] {
        source.entries.compactMap { entry in
            let matches = matching(entry)
            return matches.isEmpty ? nil : AlbumGroup(entry: entry, attachments: matches)
        }
    }

    private func filterChanged() {
        expanded.removeAll()
        groups = project(album)
        if album.cursor != nil && !loading && groups.isEmpty { fetch(reset: false) }
    }

    private var mediaPicker: some View {
        Picker(tr("媒体类型"), selection: $media) {
            Text(tr("全部")).tag("all")
            Text(tr("照片")).tag("image")
            Text(tr("视频")).tag("video")
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                ParkBack(tr("返回"), action: close).keyboardShortcut(.cancelAction)
                Text((site.name ?? site.key) + " · " + tr("相册")).font(.headline).lineLimit(2).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { fetch(reset: true) } label: { ParkControlIcon(symbol: "arrow.clockwise") }.parkRoundButton().accessibilityLabel(Text(tr("刷新"))).keyboardShortcut("r", modifiers: .command)
            }
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        mediaPicker.pickerStyle(.segmented)
                    }
                    mediaPicker.pickerStyle(.menu).labelsHidden().parkSecondary().controlSize(.large)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button { pickingDates = true } label: {
                    TransportIcon(symbol: "calendar", active: dates != nil)
                }.parkRoundButton().accessibilityLabel(tr("日期范围"))
                Menu {
                    Picker(tr("相册列数"), selection: Binding(get: { columns }, set: { number in
                        save { try await session.saveAlbumColumns(number); columns = number }
                    })) { ForEach(1...6, id: \.self) { Text(String($0)).tag($0) } }
                      .pickerStyle(.menu)
                    Toggle(tr("收起同一作品的媒体"), isOn: Binding(get: { collapsed }, set: { value in
                        save { try await session.saveAlbumCollapsed(value); collapsed = value; expanded.removeAll() }
                    }))
                } label: { ParkControlIcon(symbol: "ellipsis") }.parkRoundButton().accessibilityLabel(Text(tr("更多"))).disabled(saving)
            }
            if let dates {
                HStack {
                    Text(dates.lowerBound.formatted(date: .abbreviated, time: .omitted) + " – " +
                         dates.upperBound.formatted(date: .abbreviated, time: .omitted)).font(.subheadline)
                    Spacer()
                    Button { self.dates = nil } label: { ParkControlIcon(symbol: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(tr("清除日期"))
                }
            }
            if settingsFailed { Text(tr("保存失败，请重试")) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(groups) { group in
                        groupView(group)
                    }
                    if let failure {
                        ParkEmptyState(icon: "photo", title: tr(failure), actionTitle: tr("重试"),
                                       action: { fetch(reset: reset) })
                    } else if loading { ProgressView().frame(maxWidth: .infinity, minHeight: 80) }
                    else {
                        if groups.isEmpty { ParkEmptyState(icon: "photo.on.rectangle", title: tr("当前筛选下没有媒体")) }
                        if album.cursor != nil {
                            Button(tr("加载更多")) { fetch(reset: false) }
                                .parkSecondary().controlSize(.large).frame(maxWidth: .infinity)
                        }
                    }
                }
            }.parkScroll().refreshable { fetch(reset: true) }
        }.erokoColumn(1020).nextCanvas()
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 720, minHeight: 400, idealHeight: 540)
        #endif
        .task {
            let version = layoutVersion
            do {
                let layout = try await session.albumLayout()
                try Task.checkCancellation()
                guard version == layoutVersion else { return }
                columns = min(6, max(1, layout.albumColumns ?? 3))
                collapsed = layout.albumCollapsed ?? false
            } catch { if !Task.isCancelled { settingsFailed = true } }
        }
        .task(id: generation) {
            loading = true; failure = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                var previous = reset ? SiteAlbum() : album
                for _ in 0..<4 {
                    let result = try await prompt.perform { ticket in
                        try await session.albumPage(library, site: site, scope: scope, prior: previous, confirmation: ticket)
                    }
                    try Task.checkCancellation()
                    let projected = project(result)
                    if reset { expanded.removeAll() }
                    album = result
                    groups = projected
                    previous = result
                    reset = false
                    if result.cursor == nil || !projected.isEmpty { break }
                }
            } catch { if !Task.isCancelled { failure = siteMessage(error) } }
        }
        .onChange(of: dates) { filterChanged() }.onChange(of: media) { filterChanged() }
        .siteConfirmation(prompt, tr: tr)
        .sheet(isPresented: $pickingDates) {
            AlbumDates(dates: dates, tr: tr) { dates = $0; pickingDates = false }
        }
        .sheet(item: $selected) { entry in
            AlbumDestination(session: session, library: library, site: site, entry: entry, locale: locale,
                             incognito: incognito, tr: tr, close: { selected = nil }).parkModalRoot()
        }
    }
    private func groupView(_ group: AlbumGroup) -> some View {
        let entry = group.entry
        let folded = collapsed && group.attachments.count > 1 && !expanded.contains(entry.id)
        return VStack(alignment: .leading, spacing: 10) {
            Button { selected = entry } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title).font(.headline).multilineTextAlignment(.leading).lineLimit(3)
                        if let date = entry.date { Text(date, style: .date).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if entry.locked { Image(systemName: "lock").foregroundStyle(.secondary) }
                    Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if folded, let first = group.attachments.first {
                HStack(spacing: 14) {
                    tile(first, entry: entry).frame(width: 90)
                    Button { expanded.insert(entry.id) } label: {
                        ErokoCommand(title: tr("已收起 {count} 项").replacingOccurrences(of: "{count}",
                                     with: String(group.attachments.count - 1)), icon: "rectangle.stack")
                    }.buttonStyle(.plain).accessibilityHint(tr("展开"))
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 16), spacing: 6), count: columns), spacing: 6) {
                    ForEach(group.attachments) { tile($0, entry: entry) }
                }
                if collapsed && group.attachments.count > 1 {
                    Button { expanded.remove(entry.id) } label: {
                        ErokoCommand(title: tr("收起"), icon: "chevron.up")
                    }.buttonStyle(.plain)
                }
            }
        }.erokoPanel(12)
    }

    private func tile(_ attachment: AlbumAttachment, entry: AlbumEntry) -> some View {
        AlbumPreviewTile(session: session, library: library, site: site.key,
                         attachment: attachment, title: entry.title, tr: tr) { selected = entry }
    }

    private func save(_ action: @escaping () async throws -> Void) {
        guard !saving else { return }
        saving = true
        layoutVersion &+= 1
        Task {
            defer { saving = false }
            do { try await action(); settingsFailed = false } catch { settingsFailed = true }
        }
    }
}

@MainActor private struct AlbumDates: View {
    let tr: (String) -> String
    let apply: (ClosedRange<Date>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var start: Date
    @State private var end: Date
    init(dates: ClosedRange<Date>?, tr: @escaping (String)->String, apply: @escaping (ClosedRange<Date>)->Void) {
        self.tr = tr; self.apply = apply
        let today = Calendar.current.startOfDay(for: Date())
        _start = State(initialValue: dates?.lowerBound ?? today)
        _end = State(initialValue: dates?.upperBound ?? today)
    }
    var body: some View {
        ErokoSheet(title: tr("日期范围"), closeTitle: tr("取消"), close: { dismiss() }) {
            Button(tr("确定")) { apply(start...end) }.disabled(start > end).keyboardShortcut(.defaultAction)
        } content: {
            Form {
                DatePicker(tr("开始日期"), selection: $start, displayedComponents: .date)
                    .onChange(of: start) { if end < start { end = start } }
                DatePicker(tr("结束日期"), selection: $end, in: start..., displayedComponents: .date)
            }.formStyle(.grouped).parkListSpacing().scrollContentBackground(.hidden)
        }.parkCompactSheet()
    }
}

@MainActor private struct AlbumDestination: View {
    let session: ProgressSession
    let library: SourceLibrary
    let site: InstalledSite
    let entry: AlbumEntry
    let locale: String
    let incognito: Bool
    let tr: (String) -> String
    let close: () -> Void
    @State private var post: SiteWork?
    @State private var failed = false
    @State private var attempt = 0
    var body: some View {
        Group {
            if entry.presentation == "work" || post != nil {
                SiteDetails(session: session, library: library, site: site, workId: entry.id, preview: nil,
                            locale: locale, incognito: incognito, tr: tr, openedDetail: post, close: close)
            } else {
                VStack(spacing: 0) {
                    ParkTitleBar(backTitle: tr("返回"), title: tr("相册"), back: close)
                    ScrollView {
                        if failed {
                            ParkEmptyState(icon: "photo", title: tr("加载失败"), actionTitle: tr("重试"),
                                           action: { failed = false; attempt += 1 })
                        } else { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
                    }
                }.nextCanvas()
            }
        }.task(id: attempt) {
            guard entry.presentation == "post" else { return }
            do { let value = try await session.albumPost(entry, source: site.key); try Task.checkCancellation(); post = value }
            catch { if !Task.isCancelled { failed = true } }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 320)
        #endif
    }
}

@MainActor private struct AlbumPreviewTile: View {
    let session: ProgressSession
    let library: SourceLibrary
    let site: String
    let attachment: AlbumAttachment
    let title: String
    let tr: (String) -> String
    let open: () -> Void
    @Environment(\.blurCovers) private var blurCovers
    @State private var pixels: CGImage?
    @State private var failure = false
    @State private var attempt = 0
    var body: some View {
        VStack {
            Button(action: open) {
                Color.secondary.opacity(0.1).aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if let pixels {
                            Image(decorative: pixels, scale: 1).resizable().scaledToFill().blur(radius: blurCovers ? 14 : 0).allowsHitTesting(false)
                        } else { Image(systemName: attachment.kind == "video" ? "film" : "photo") }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if attachment.kind == "video" {
                            Image(systemName: "play.fill").font(.caption).padding(7).parkGlass().padding(5)
                        }
                    }
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).contentShape(Rectangle()).accessibilityLabel(Text(title + " · " + attachment.id))
            if failure { Button(tr("重试")) { attempt += 1 } }
        }.task(id: [site, attachment.id, attachment.preview ?? "", String(attempt)]) {
            pixels = nil
            failure = false
            do {
                if let asset = try await session.albumThumbnail(library, site: site, media: attachment) {
                    let image = try await decodedPage(asset, maxSize: 512)
                    try Task.checkCancellation()
                    pixels = image
                }
            } catch { if !Task.isCancelled { failure = true } }
        }.onDisappear { pixels = nil }
    }
}
