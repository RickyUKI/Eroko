import ParkCore
import SwiftUI

private extension View {
    @ViewBuilder func shelfSheetSize() -> some View {
        self
    }
}

@MainActor struct ShelfCategoryManager: View {
    let session: ProgressSession
    let tr: (String) -> String
    let back: () -> Void
    @State private var rows: [LibraryCategory]?
    @State private var revision = 0
    @State private var editing = false
    @State private var deleting = false
    @State private var target: LibraryCategory?
    @State private var draft = ""
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                ParkBack(tr("返回"), action: back)
                Text(tr("管理分类")).font(.headline)
                Spacer()
                Button { edit(nil) } label: { ParkControlIcon(symbol: "plus") }
                    .parkRoundButton().accessibilityLabel(tr("新建分类")).disabled(rows == nil)
            }.parkHeader()
            if let message { Text(tr(message)).padding(.horizontal) }
            if let rows {
                if rows.isEmpty {
                    ScrollView {
                        ParkEmptyState(icon: "folder.fill", title: tr("还没有分类"),
                            detail: tr("分类用于整理收藏和下载；一部作品可以同时属于多个分类"))
                    }
                } else {
                    List {
                        ForEach(rows, id: \.id) { row in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(row.name).fixedSize(horizontal: false, vertical: true)
                                    Text(tr("{value0} 部作品").replacingOccurrences(of: "{value0}", with: String(row.count)))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Menu {
                                    Button(tr("重命名")) { edit(row) }
                                    Button(tr("上移")) { move(row.id, by: -1) }.disabled(row.id == rows.first?.id)
                                    Button(tr("下移")) { move(row.id, by: 1) }.disabled(row.id == rows.last?.id)
                                    Button(tr("删除"), role: .destructive) { target = row; deleting = true }
                                } label: { ParkControlIcon(symbol: "ellipsis.circle") }
                                .buttonStyle(.plain).menuIndicator(.hidden).foregroundStyle(.secondary)
                                .accessibilityLabel(tr("更多") + " · " + row.name)
                                .accessibilityIdentifier("category-menu-\(row.id)-\(row.name)")
                            }.parkListRow(.large)
                        }
                    }.parkInsetList()
                }
            } else if message == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { Button(tr("重试")) { revision += 1 }.parkSecondary().controlSize(.large).padding(.horizontal, ParkGap.page) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .nextCanvas()
        .disabled(busy)
        .task(id: revision) {
            do {
                let fresh = try await session.shelfCategories()
                try Task.checkCancellation()
                rows = fresh
            } catch { if !Task.isCancelled { message = "加载失败"; rows = nil } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .parkFavoritesChanged)) { _ in revision += 1 }
        .sheet(isPresented: $editing) {
            ErokoSheet(title: tr(target == nil ? "新建分类" : "重命名分类"),
                       closeTitle: tr("取消"), close: { editing = false }) {
                Button(tr("确定"), action: save).keyboardShortcut(.defaultAction)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } content: {
                Form {
                    TextField(tr("分类"), text: $draft).onSubmit(save)
                        .accessibilityIdentifier("shelf-category-name")
                }.formStyle(.grouped).parkListSpacing()
            }
            .parkCompactSheet()
        }
        .alert(tr("删除分类「{value0}」？").replacingOccurrences(of: "{value0}", with: target?.name ?? ""), isPresented: $deleting) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("删除"), role: .destructive) {
                if let id = target?.id { write { try await session.removeShelfCategory(id) } }
            }
        } message: { Text(tr("分类中的作品不会被取消收藏；不再属于任何分类的作品会出现在\"默认\"中。")) }
    }

    private func edit(_ row: LibraryCategory?) {
        target = row; draft = row?.name ?? ""; message = nil; editing = true
    }

    private func save() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = target?.id
        editing = false
        write(conflict: "分类名称为空或已存在") { try await session.nameShelfCategory(name, id: id) }
    }

    private func move(_ id: Int64, by step: Int) {
        guard var order = rows?.map(\.id), let from = order.firstIndex(of: id), order.indices.contains(from + step) else { return }
        order.swapAt(from, from + step)
        write { try await session.reorderShelfCategories(order) }
    }

    private func write(conflict: String = "保存失败，请重试", _ change: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; message = nil
        Task {
            defer { busy = false }
            do { try await change() }
            catch StorageError.Conflict { message = conflict; revision += 1 }
            catch { message = "保存失败，请重试" }
        }
    }
}

@MainActor private struct ShelfMigration: View {
    let work: LibraryWork
    let session: ProgressSession
    let incognito: Bool
    let tr: (String) -> String
    let cancel: () -> Void
    let completed: (String) -> Void
    @State private var prompt = SitePrompt()
    @State private var sites: [InstalledSite]?
    @State private var site: InstalledSite?
    @State private var results: [SiteWork]?
    @State private var choice: SiteWork?
    @State private var term = ""
    @State private var categories = true
    @State private var progress = true
    @State private var busy = false
    @State private var failed = false
    @State private var request = 0

    private func goBack() {
        guard !busy else { return }
        failed = false
        if choice != nil { choice = nil }
        else if site != nil { site = nil; results = nil }
        else { cancel() }
    }

    var body: some View {
        ErokoSheet(title: tr("迁移到其他站点"), closeTitle: tr("取消"), close: cancel, edgeBack: goBack, utilityActions: true) {
            if site != nil { Button(tr("返回"), action: goBack) }
        } content: {
            List {
                Text(work.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                if busy { ProgressView() }
                if failed {
                    Text(tr("加载失败"))
                    if choice == nil { Button(tr("重试")) { request += 1 } }
                }
                if let site, let choice {
                    Section(site.name ?? site.key) {
                        Text(choice.title)
                        Toggle(tr("复制分类"), isOn: $categories)
                        if work.media != "game" {
                            Toggle(tr("复制已读章节"), isOn: $progress).disabled(incognito)
                        }
                    }
                    Section {
                        Button { apply(site, choice, remove: false) } label: {
                            Label(tr("复制"), systemImage: "doc.on.doc")
                        }.parkNeutralRow()
                        Button { apply(site, choice, remove: true) } label: {
                            Label(tr("迁移"), systemImage: "arrow.right.arrow.left")
                        }.parkNeutralRow()
                    }
                } else if let site {
                    Section(site.name ?? site.key) {
                        ParkSearchField(title: tr("搜索"), text: $term, clearTitle: tr("清空"), embedded: true) {
                            if !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { request += 1 }
                        }.parkListRow()
                        Button { request += 1 } label: {
                            Label(tr("搜索"), systemImage: "magnifyingglass")
                        }.parkNeutralRow()
                            .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let results {
                        if results.isEmpty { Text(tr("没有找到")) }
                        ForEach(results) { row in
                            Button(row.title) { choice = row; failed = false }.parkSettingsDisclosure()
                        }
                    }
                } else if let sites {
                    if sites.isEmpty { Text(tr("没有找到")) }
                    ForEach(sites) { target in
                        Button(target.name ?? target.key) {
                            site = target; term = work.title; request += 1
                        }.parkSettingsDisclosure()
                    }
                }
            }.parkInsetList().scrollDismissesKeyboard(.interactively)
        }
        .shelfSheetSize().disabled(busy).interactiveDismissDisabled(busy)
        .siteConfirmation(prompt, tr: tr)
        .task(id: request) {
            busy = true; failed = false
            defer { if !Task.isCancelled { busy = false } }
            do {
                guard let library = InstalledSources.library else { throw SiteReadError.malformed }
                if let site {
                    results = nil
                    let page = try await prompt.perform { confirmation in
                        try await session.sitePage(library, site: site, keyword: term.trimmingCharacters(in: .whitespacesAndNewlines),
                            page: 1, cursor: nil, confirmation: confirmation)
                    }
                    try Task.checkCancellation()
                    results = page.items
                } else {
                    sites = try await session.sites(library).filter {
                        $0.key != work.source && $0.mediaType == work.media && $0.search == true && $0.detail
                    }
                }
            } catch { if !Task.isCancelled { failed = true } }
        }.onAppear { progress = !incognito && work.media != "game" }
    }

    private func apply(_ site: InstalledSite, _ choice: SiteWork, remove: Bool) {
        guard !busy, let library = InstalledSources.library else { return }
        busy = true; failed = false
        Task {
            defer { busy = false }
            do {
                let detail = try await prompt.perform { confirmation in
                    try await session.siteDetail(library, site: site.key, id: choice.id,
                        preview: choice, confirmation: confirmation)
                }
                let removed = try await session.migrateFavorite(from: work, to: site, item: detail,
                    categories: categories, progress: progress && !incognito && work.media != "game", remove: remove)
                if removed {
                    completed(tr("已迁移到 {value0}").replacingOccurrences(of: "{value0}", with: site.name ?? site.key))
                } else {
                    completed(tr(remove ? "已复制到新的站点；未匹配的进度保留在原收藏中" : "已复制到新的站点"))
                }
            } catch { failed = true }
        }
    }
}

@MainActor private struct ShelfMigrationBatch: View {
    let works: [LibraryWork]
    let session: ProgressSession
    let incognito: Bool
    let tr: (String) -> String
    let cancel: () -> Void
    let completed: (String, Bool) -> Void
    @State private var index = 0

    var body: some View {
        let work = works[index]
        ShelfMigration(work: work, session: session, incognito: incognito, tr: tr,
            cancel: cancel, completed: { message in
                let finished = index + 1 == works.count
                if !finished { index += 1 }
                completed(message, finished)
            }).id(work.libraryID)
    }
}

/// A request changes only when membership or ordering changes. Selection,
/// display toggles and geometry updates do not re-sort the whole library.
private struct ShelfRequest: Equatable, Sendable {
    let favorites: [LibraryWork]
    let revision: Int
    let search: String
    let category: String?
    let media: String
    let sources: Set<String>
    let unread: Bool
    let downloaded: Bool
    let sort: String
    let ascending: Bool

    func evaluate(stats: [String: FavoriteCardInfo]) throws -> ShelfResult {
        var matches: [(work: LibraryWork, rank: Int64)] = []
        var available = Set<String>()
        var textOnly = true
        for work in favorites {
            try Task.checkCancellation()
            available.insert(work.source)
            guard (search.isEmpty || work.title.localizedCaseInsensitiveContains(search)),
                  category.map(work.categoryNames.contains) ?? true,
                  media == "all" || media == work.media,
                  sources.isEmpty || sources.contains(work.source) else { continue }
            let info = stats[work.source + ":" + work.workId]
            guard !unread || (info?.unread ?? 0) > 0, !downloaded || info?.downloaded == true else { continue }
            let rank: Int64
            switch sort {
            case "read": rank = work.historyMs ?? 0
            case "updated": rank = info?.updated ?? 0
            default: rank = info?.added ?? 0
            }
            matches.append((work, rank))
            if work.media != "novel" || !(info?.cover ?? "").isEmpty { textOnly = false }
        }
        try matches.sort { a, b in
            try Task.checkCancellation()
            if sort != "title", a.rank != b.rank { return ascending ? a.rank < b.rank : a.rank > b.rank }
            let title = a.work.title.localizedStandardCompare(b.work.title)
            if title != .orderedSame {
                return sort == "title" && !ascending ? title == .orderedDescending : title == .orderedAscending
            }
            return (a.work.source, a.work.workId) < (b.work.source, b.work.workId)
        }
        return ShelfResult(rows: matches.map(\.work), sources: available.sorted(), textOnly: textOnly)
    }
}

private struct ShelfResult: Sendable {
    let rows: [LibraryWork]
    let sources: [String]
    let textOnly: Bool
}

@MainActor @Observable final class ShelfOptions {
    var term = ""
    var searchRequested = false
    var category: Int64?
    var grid = true
    var display = ShelfPreferences()
    private(set) var stats: [String: FavoriteCardInfo] = [:]
    private(set) var categories: [LibraryCategory] = []
    var selected = Set<LibraryWorkID>()
    var selecting = false
    private(set) var failed = false
    @ObservationIgnored private var requestID = 0
    @ObservationIgnored private var layoutVersion = 0
    @ObservationIgnored private var filterVersion = 0
    @ObservationIgnored private var metadataVersion = 0

    func refresh(_ session: ProgressSession) async {
        requestID &+= 1
        let token = requestID
        let layoutToken = layoutVersion, filterToken = filterVersion
        do {
            let info = try await session.favoriteStats()
            let groups = try await session.shelfCategories()
            let prefs = try await session.shelfPreferences()
            let layout = try await session.shelfGrid()
            try Task.checkCancellation()
            guard token == requestID else { return }
            metadataVersion &+= 1
            stats = info
            categories = groups
            if let category, !groups.contains(where: { $0.id == category }) { self.category = nil }
            if filterToken == filterVersion { display = prefs }
            if layoutToken == layoutVersion { grid = layout }
            failed = false
        } catch { if !Task.isCancelled && token == requestID { failed = true } }
    }

    func updateLayout(_ value: Bool, session: ProgressSession) async throws {
        try await session.setShelfGrid(value)
        layoutVersion &+= 1
        grid = value
    }

    func updateFilters(_ preferences: ShelfPreferences, search: String, group: Int64?,
                       session: ProgressSession) async throws {
        try await session.saveShelfOptions(preferences)
        filterVersion &+= 1
        display = preferences
        term = search
        category = group
    }

    fileprivate func request(_ favorites: [LibraryWork]) -> ShelfRequest {
        ShelfRequest(favorites: favorites, revision: metadataVersion,
                     search: term.trimmingCharacters(in: .whitespacesAndNewlines),
                     category: categories.first { $0.id == category }?.name,
                     media: display.libraryFilterKind, sources: Set(display.libraryFilterSources),
                     unread: display.libraryFilterUnread, downloaded: display.libraryFilterDownloaded,
                     sort: display.librarySort, ascending: display.librarySortAsc)
    }

    func setSelected(_ id: LibraryWorkID, to value: Bool) {
        selecting = true
        if value { selected.insert(id) } else { selected.remove(id) }
    }

    func finishSelection() {
        selecting = false
        selected.removeAll()
    }
}

@MainActor private struct ShelfWorkGrid: View {
    @Bindable var options: ShelfOptions
    let result: ShelfResult
    let session: ProgressSession
    let tr: (String) -> String
    let details: (LibraryWork) -> Void
    let open: (LibraryWork, String) -> Void
    let containerWidth: CGFloat
    @Environment(\.sizeCategory) private var size
    @State private var chapters: ChapterTarget?

    private struct ChapterTarget: Identifiable {
        let work: LibraryWork
        var id: LibraryWorkID { work.libraryID }
    }

    private var tiled: Bool { options.grid && !result.textOnly && !size.isAccessibilityCategory }

    var body: some View {
        let fixed = options.display.gridColumns
        let columns = ParkAspect.gridColumns(for: containerWidth, aspect: ParkAspect.portrait,
                                             accessibility: fixed == 0 && size >= .extraExtraLarge, fixed: fixed)
        Group {
            if tiled {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) { entries }
            } else {
                LazyVStack(alignment: .leading, spacing: 12) { entries }
            }
        }
        .sheet(item: $chapters) { target in
            DownloadedChaptersSheet(work: target.work, tr: tr, close: { chapters = nil },
                                    read: { open(target.work, $0) }) { EmptyView() }
        }
    }

    private var entries: some View {
        ForEach(result.rows, id: \.libraryID) { work in
            ShelfEntry(session: session, work: work, info: options.stats[work.source + ":" + work.workId],
                       display: options.display, grid: tiled, selecting: options.selecting,
                       selected: options.selected.contains(work.libraryID), tr: tr,
                       viewChapters: { chapters = ChapterTarget(work: work) },
                       detail: { details(work) },
                       toggle: {
                           ParkHaptics.selection()
                           options.setSelected(work.libraryID, to: !options.selected.contains(work.libraryID))
                       })
        }
    }
}

@MainActor private struct ShelfEntry: View {
    let session: ProgressSession
    let work: LibraryWork
    let info: FavoriteCardInfo?
    let display: ShelfPreferences
    let grid: Bool
    let selecting: Bool
    let selected: Bool
    let tr: (String) -> String
    let viewChapters: () -> Void
    let detail: () -> Void
    let toggle: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sizeCategory) private var size

    private var localOnly: Bool { work.source == "local" || work.media == "bundle" }
    private var offline: Bool {
        work.downloaded && !work.invalidDownload && work.pendingDeletion == nil && !work.chapters.isEmpty
    }

    @Environment(\.dataSavingMode) private var savingMode

    private var artwork: some View {
        Group {
            if offline && work.media == "comic" {
                DownloadArtwork(session: session, work: work, allowRemote: !localOnly && savingMode.showsHomeFeeds)
            } else {
                ParkCoverImage(session: session, source: work.source, address: info?.cover ?? "",
                               aspect: ParkAspect.portrait,
                               placeholder: ParkAspect.placeholderSymbol(mediaType: work.media, category: work.contentDomain),
                               maxDecodeSize: grid ? 440 : 240, cornerRadius: grid ? 15 : 10)
            }
        }.frame(width: grid ? nil : 64)
            .overlay(alignment: .topLeading) {
                if selecting { CollectionMark(selected: selected).padding(5) }
                else if display.badgeUnread, let info, !info.oneShot, info.unread > 0 {
                    Text(String(info.unread)).font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 4)
                        .background(NextTheme.accent, in: Capsule()).padding(5)
                        .accessibilityLabel(Text(tr("有未读") + " " + String(info.unread)))
                }
            }
            .clipped().allowsHitTesting(false)
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(work.title).font(grid ? .subheadline.bold() : .headline)
                .lineLimit(size.isAccessibilityCategory ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                if display.badgeSource {
                    ParkSiteAvatar(key: work.source, name: work.source, brandColor: nil, size: 18)
                    Text(work.source == "local" ? tr("本地") : work.source).lineLimit(size.isAccessibilityCategory ? nil : 1)
                }
                if display.badgeDownloaded && info?.downloaded == true {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(ParkTone.Symbol.accent)
                        .accessibilityLabel(Text(tr("已下载")))
                }
            }.font(.caption).foregroundStyle(.secondary)
            if !grid && !work.categoryNames.isEmpty {
                Text(work.categoryNames.prefix(2).joined(separator: " · ")).font(.caption)
                    .foregroundStyle(.secondary).lineLimit(size.isAccessibilityCategory ? nil : 2)
            }
        }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chapterButton: some View {
        Button(action: viewChapters) {
            Image(systemName: "list.bullet.rectangle").font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.primary)
            .accessibilityLabel(Text(tr("下载的章节") + " " + work.title))
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if selecting { toggle() }
                else if localOnly { viewChapters() }
                else { detail() }
            } label: {
                Group {
                    if grid {
                        VStack(alignment: .leading, spacing: 9) { artwork; caption }
                    } else {
                        HStack(spacing: 14) { artwork; caption }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(!selecting && localOnly && !offline)
            if !grid && !selecting && offline && !localOnly { chapterButton }
        }
        .padding(grid ? 0 : 12)
        .background(grid ? Color.clear : NextTheme.paper(scheme),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if grid && !selecting && offline && !localOnly {
                chapterButton.parkGlass(in: Circle(), interactive: true).padding(4)
            }
        }
        .parkContextMenu {
            Button(action: toggle) { Label(tr("批量选择"), systemImage: "checkmark.circle") }
            if offline && !selecting {
                Button(action: viewChapters) { Label(tr("下载的章节"), systemImage: "arrow.down.circle") }
            }
        }
        .accessibilityAction(named: Text(tr("批量选择") + " · " + work.title), toggle)
    }
}

enum DownloadTileAction: Equatable {
    case resume(String), details, unavailable
    static func resolve(grid: Bool, cover: Bool, canShowDetail: Bool, canRead: Bool,
                        saved: String?, chapters: [String]) -> Self {
        if grid == cover {
            guard canRead, let first = chapters.first else { return .unavailable }
            if let saved, chapters.contains(saved) { return .resume(saved) }
            return .resume(first)
        }
        return canShowDetail ? .details : .unavailable
    }
}

@MainActor struct DownloadArtwork: View {
    let session: ProgressSession
    let work: LibraryWork
    let allowRemote: Bool
    var aspect: CGFloat = ParkAspect.portrait
    @Environment(\.blurCovers) private var globalBlur
    @Environment(\.colorScheme) private var scheme
    @State private var descriptor: (String, Bool)?
    @State private var offlinePixels: CGImage?

    private var placeholder: String {
        ParkAspect.placeholderSymbol(mediaType: work.media, category: work.contentDomain)
    }

    var body: some View {
        Group {
            if let offlinePixels {
                Color.clear
                    .aspectRatio(aspect, contentMode: .fit)
                    .overlay {
                        ZStack {
                            ParkPalette.surfaceHigh(scheme)
                            Image(decorative: offlinePixels, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .blur(radius: globalBlur ? 14 : 0)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: ParkRadii.small, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: ParkRadii.small, style: .continuous)
                            .stroke(ParkPalette.outlineVariant(scheme), lineWidth: 0.5)
                    )
            } else if allowRemote, let descriptor {
                ParkCoverImage(
                    session: session,
                    source: work.source,
                    address: descriptor.0,
                    aspect: aspect,
                    placeholder: placeholder,
                    coverBlurred: descriptor.1,
                    maxDecodeSize: 360
                )
            } else {
                ParkCoverImage(
                    session: session,
                    source: work.source,
                    address: "",
                    aspect: aspect,
                    placeholder: placeholder
                )
            }
        }
        .accessibilityHidden(true)
        .task(id: [session.artworkID.uuidString, work.source, work.workId, String(allowRemote), work.chapters.first?.id ?? "", String(work.downloadStatus ?? -1)]) {
            descriptor = nil
            offlinePixels = nil
            if work.downloaded && !work.invalidDownload && work.media == "comic" {
                let cache = ParkArtwork.shared
                let key = ParkImageKey(session: session.artworkID, source: work.source,
                    address: "download:" + String(reflecting: [work.workId, work.chapters.first?.id ?? ""]),
                    size: 360, revision: cache.revision(for: work.source))
                if let decoded = try? await cache.image(for: key, load: {
                    guard let asset = try await session.offlineCoverAsset(work) else { throw SiteReadError.malformed }
                    return try await decodedPage(asset, maxSize: 360)
                }) {
                    if !Task.isCancelled {
                        offlinePixels = decoded
                        return
                    }
                }
            }
            guard allowRemote, !Task.isCancelled else { return }
            do {
                let value = try await session.downloadCoverDescriptor(work)
                try Task.checkCancellation()
                descriptor = value
            } catch { }
        }
    }
}

@MainActor struct DownloadSelectionGesture: ViewModifier {
    let grid: Bool
    let work: LibraryWork
    let selection: DownloadSelection
    let tr: (String) -> String

    @ViewBuilder func body(content: Content) -> some View {
        if grid, !selection.selecting {
            content.simultaneousGesture(LongPressGesture().onEnded { _ in select() })
                .accessibilityAction(named: Text(tr("批量选择"))) { select() }
        } else {
            content.modifier(DownloadRowSelectionMenu(enabled: !grid, work: work, selection: selection, tr: tr))
        }
    }

    private func select() {
        guard !selection.selecting else { return }
        ParkHaptics.selection()
        selection.selected = [work.libraryID]
        selection.selecting = true
    }
}

@MainActor struct ShelfCover: View {
    let session: ProgressSession
    let source: String
    let address: String
    var placeholder = "book"
    var aspect: CGFloat = ParkAspect.portrait

    var body: some View {
        ParkCoverImage(
            session: session,
            source: source,
            address: address,
            aspect: aspect,
            placeholder: placeholder
        )
    }
}

@MainActor struct NextFavorites: View {
    @Environment(\.colorScheme) private var scheme
    private enum Panel: Identifiable {
        case filters, categories
        case migration([LibraryWork])
        var id: String {
            switch self {
            case .filters: return "filters"
            case .categories: return "categories"
            case .migration: return "migration"
            }
        }
    }
    @Bindable var options: ShelfOptions
    let works: [LibraryWork]
    let index: NextLibraryIndex
    let session: ProgressSession
    let incognito: Bool
    let locale: String
    let tr: (String) -> String
    let manageCategories: () -> Void
    let openUpdates: () -> Void
    let openPlaylists: () -> Void
    let details: (LibraryWork) -> Void
    let open: (LibraryWork, String) -> Void

    @State private var result: ShelfResult?
    @State private var lastQuery: String?
    @State private var pendingRemoval: [LibraryWork] = []
    @State private var panel: Panel?
    @State private var draft = ShelfPreferences()
    @State private var searchDraft = ""
    @State private var categoryDraft: Int64?
    @State private var removing = false
    @State private var working = false
    @State private var failed = false
    @State private var name = ""
    @State private var outcome = ""

    private var targets: [LibraryWork] { (result?.rows ?? []).filter { options.selected.contains($0.libraryID) } }
    private var hasActiveFilters: Bool {
        options.display.libraryFilterKind != "all"
            || !options.display.libraryFilterSources.isEmpty
            || options.display.libraryFilterUnread
            || options.display.libraryFilterDownloaded
    }

    @State private var showSiteFavorites = false
    @FocusState private var searching: Bool
    @Namespace private var searchAnchor

    var body: some View {
        VStack(spacing: 0) {
            if !options.selecting, InstalledSources.library != nil {
                Picker(tr("收藏"), selection: $showSiteFavorites) {
                    Text(tr("本地收藏")).tag(false)
                    Text(tr("原站收藏")).tag(true)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 540)
                .padding(.horizontal, ParkGap.page)
                .padding(.vertical, 8)
                .accessibilityIdentifier("shelf-favorite-source")
            }
            if showSiteFavorites, let library = InstalledSources.library {
                SiteFavoritesEntry(session: session, library: library, locale: locale,
                                   incognito: incognito, tr: tr)
            } else {
                localShelf
            }
        }
        .onChange(of: options.searchRequested) { if options.searchRequested { showSiteFavorites = false } }
        .onChange(of: options.selecting) { _, active in
            if active { showSiteFavorites = false }
        }
    }

    @ViewBuilder private var localShelf: some View {
        let request = options.request(index.favorites)
        ScrollViewReader { scroll in
            GeometryReader { geometry in
                let width = min(geometry.size.width, 1060)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if !options.selecting {
                            shortcuts
                            searchBar.id(searchAnchor)
                            categoryBar
                        }
                        if options.failed {
                            Button { Task { await options.refresh(session) } } label: {
                                Label(tr("加载失败") + " · " + tr("重试"), systemImage: "arrow.clockwise")
                            }.parkSecondary().controlSize(.large)
                        }
                        if failed { Text(tr("保存失败，请重试")).foregroundStyle(.red) }
                        if !outcome.isEmpty { Text(outcome).font(.subheadline).foregroundStyle(.secondary) }
                        if let result {
                            if result.rows.isEmpty {
                                empty
                            } else {
                                ShelfWorkGrid(options: options, result: result, session: session, tr: tr,
                                              details: details, open: open, containerWidth: width)
                            }
                        } else { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 50) }
                    }
                    .padding(.horizontal, ParkGap.page).padding(.top, 8).padding(.bottom, 28)
                    .frame(maxWidth: 1060).frame(maxWidth: .infinity)
                }.parkScroll()
            }
            .onChange(of: options.searchRequested, initial: true) {
                if options.searchRequested { scroll.scrollTo(searchAnchor, anchor: .top) }
            }
        }
        .nextCanvas()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if options.selecting { selectionBar }
        }
        .task(id: request) { await update(request) }
        .disabled(working)
        .sheet(item: $panel) { sheet in
            switch sheet {
            case .filters: filterPanel
            case .categories: categoryPanel
            case .migration(let works):
                ShelfMigrationBatch(works: works, session: session, incognito: incognito, tr: tr,
                    cancel: { panel = nil }, completed: { message, finished in
                        outcome = message
                        if finished { options.finishSelection(); panel = nil }
                    })
            }
        }
        .alert(tr("取消收藏 {value0} 部作品？").replacingOccurrences(of: "{value0}", with: String(pendingRemoval.count)),
               isPresented: $removing) {
            Button(tr("取消"), role: .cancel) { pendingRemoval.removeAll() }
            Button(tr("取消收藏"), role: .destructive) {
                apply(.remove, to: pendingRemoval)
                pendingRemoval.removeAll()
            }
        }
    }

    private func update(_ request: ShelfRequest) async {
        do {
            if let lastQuery, request.search != lastQuery, !request.search.isEmpty {
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            try Task.checkCancellation()
            let metadata = options.stats
            let worker = Task.detached(priority: .userInitiated) { try request.evaluate(stats: metadata) }
            let output = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            try Task.checkCancellation()
            lastQuery = request.search
            result = output
            if options.selecting {
                options.selected.formIntersection(output.rows.map(\.libraryID))
                if output.rows.isEmpty { options.finishSelection() }
            }
        } catch is CancellationError {
            return
        } catch { failed = true }
    }

    private var shortcuts: some View {
        CollectionCommands(columns: 2) {
            Button(action: openUpdates) {
                CollectionCommand(title: tr("书库更新"), icon: "arrow.triangle.2.circlepath", inline: true)
            }
            Button(action: openPlaylists) {
                CollectionCommand(title: tr("播放列表"), icon: "play.square.stack", inline: true)
            }.accessibilityIdentifier("saved-author-playlists")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            ParkSearchField(title: tr("搜索书架"), text: $options.term, clearTitle: tr("清空"), submit: { searching = false })
                .focused($searching).accessibilityIdentifier("shelf-search")
                .task(id: options.searchRequested) {
                    guard options.searchRequested else { return }
                    searching = true
                    options.searchRequested = false
                }
            Button(action: editFilters) {
                ParkControlIcon(symbol: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "slider.horizontal.3")
                    .foregroundStyle(hasActiveFilters ? NextTheme.tint(scheme) : Color.primary)
            }.parkRoundButton().accessibilityLabel(Text(tr("筛选与排序")))
            Menu {
                Button { options.selecting = true } label: {
                    Label(tr("批量选择"), systemImage: "checkmark.circle")
                }.disabled(result?.rows.isEmpty != false)
                Button(action: manageCategories) { Label(tr("管理分类"), systemImage: "folder.badge.gearshape") }
            } label: { ParkControlIcon(symbol: "ellipsis") }
                .parkRoundButton().accessibilityLabel(Text(tr("更多")))
        }
    }

    private var categoryBar: some View {
        HStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 15) {
                    CollectionScope(name: tr("全部分类"), chosen: options.category == nil) {
                        options.category = nil
                    }
                    ForEach(options.categories, id: \.id) { category in
                        CollectionScope(name: category.name, chosen: options.category == category.id) {
                            options.category = category.id
                        }
                    }
                }.fixedSize()
            }.fixedSize(horizontal: false, vertical: true)
            if let count = result?.rows.count {
                Text(String(count)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel(Text(tr("{value0} 部作品").replacingOccurrences(of: "{value0}", with: String(count))))
            }
            CollectionLayoutButton(grid: options.grid, tr: tr) {
                let next = !options.grid
                working = true
                Task {
                    defer { working = false }
                    do {
                        try await options.updateLayout(next, session: session)
                        failed = false
                        ParkHaptics.selection()
                    } catch { failed = true }
                }
            }
        }.collectionScopeBar()
    }

    private var selectionBar: some View {
        let selected = targets
        let visible = result?.rows ?? []
        let all = !visible.isEmpty && visible.count == selected.count
        return VStack(spacing: 8) {
            CollectionSelectionHeader(count: tr("已选择 {value0} 项").replacingOccurrences(of: "{value0}", with: String(selected.count))) {
                Button {
                    options.selected = all ? [] : Set(visible.map(\.libraryID))
                } label: {
                    Text(tr(all ? "取消全选" : "全选")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.disabled(visible.isEmpty)
            } trailing: {
                Button(action: options.finishSelection) {
                    Text(tr("取消")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
            }
            HStack(spacing: 12) {
                Button { name = ""; panel = .categories } label: {
                    Label(tr("分类"), systemImage: "folder").font(.body.weight(.semibold))
                        .foregroundStyle(NextTheme.tint(scheme)).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Menu {
                    Button { apply(.markRead) } label: { Label(tr("标为已读"), systemImage: "checkmark.circle") }
                    Button { panel = .migration(selected) } label: {
                        Label(tr("迁移到其他站点"), systemImage: "arrow.right.arrow.left")
                    }
                    Divider()
                    Button(role: .destructive) {
                        pendingRemoval = selected
                        removing = true
                    } label: { Label(tr("取消收藏"), systemImage: "heart.slash") }
                } label: { ParkControlIcon(symbol: "ellipsis") }
                    .buttonStyle(.plain).accessibilityLabel(Text(tr("更多")))
            }.disabled(selected.isEmpty)
        }.collectionSelectionBar()
    }

    @ViewBuilder private var empty: some View {
        if index.favorites.isEmpty {
            ParkEmptyState(icon: "heart", title: tr("还没有收藏"))
        } else {
            ParkEmptyState(icon: "magnifyingglass", title: tr("没有匹配的记录"),
                           actionTitle: tr("筛选与排序"), action: editFilters)
        }
    }

    private func editFilters() {
        draft = options.display
        searchDraft = options.term
        categoryDraft = options.category
        failed = false
        panel = .filters
    }

    private var filterPanel: some View {
        let sources = Set((result?.sources ?? []) + draft.libraryFilterSources).sorted()
        return ErokoSheet(title: tr("筛选与排序"), closeTitle: tr("取消"), close: { panel = nil }) {
            if working { ProgressView() }
            else { Button(tr("完成"), action: applyFilters).keyboardShortcut(.defaultAction) }
        } content: {
            Form {
                if failed { Text(tr("保存失败，请重试")).foregroundStyle(.red) }
                TextField(tr("搜索书架"), text: $searchDraft)
                Picker(tr("分类"), selection: $categoryDraft) {
                    Text(tr("全部分类")).tag(nil as Int64?)
                    ForEach(options.categories, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                }.parkSettingPicker().accessibilityIdentifier("shelf-category")
                Picker(tr("媒体类型"), selection: $draft.libraryFilterKind) {
                    ForEach(["all","comic","novel","video","voice","game","article"], id: \.self) { key in
                        Text(tr(["all":"全部","comic":"漫画","novel":"小说","video":"视频","voice":"音声","game":"游戏","article":"文章"][key] ?? key)).tag(key)
                    }
                }.parkSettingPicker()
                if !sources.isEmpty {
                    Section(header: Text(tr("站点"))) {
                        ForEach(sources, id: \.self) { source in
                            Toggle(source, isOn: Binding(get: { draft.libraryFilterSources.contains(source) }, set: { selected in
                                draft.libraryFilterSources.removeAll { $0 == source }
                                if selected { draft.libraryFilterSources.append(source) }
                            }))
                        }
                    }
                }
                Section {
                    Toggle(tr("有未读"), isOn: $draft.libraryFilterUnread)
                    Toggle(tr("已下载"), isOn: $draft.libraryFilterDownloaded)
                    Picker(tr("排序"), selection: $draft.librarySort) {
                        ForEach(["added","title","read","updated"], id: \.self) { key in
                            Text(tr(["added":"添加时间","title":"标题","read":"最近阅读","updated":"最近更新"][key] ?? "")).tag(key)
                        }
                    }.parkSettingPicker()
                    Toggle(tr("升序"), isOn: $draft.librarySortAsc)
                }
                Section {
                    Picker(tr("每行封面数"), selection: $draft.gridColumns) {
                        Text(tr("自动")).tag(0)
                        ForEach([2, 3, 4], id: \.self) { Text(String($0)).tag($0) }
                    }.parkSettingPicker().accessibilityIdentifier("shelf-grid-columns")
                    Toggle(tr("站点图标"), isOn: $draft.badgeSource)
                    Toggle(tr("未读数徽标"), isOn: $draft.badgeUnread)
                    Toggle(tr("已下载徽标"), isOn: $draft.badgeDownloaded)
                }
                Button {
                    searchDraft = ""
                    categoryDraft = nil
                    draft.libraryFilterDownloaded = false
                    draft.libraryFilterUnread = false
                    draft.libraryFilterKind = "all"
                    draft.libraryFilterSources = []
                    draft.librarySort = "added"
                    draft.librarySortAsc = false
                } label: {
                    Label(tr("重置"), systemImage: "arrow.counterclockwise")
                }.parkNeutralRow()
            }.formStyle(.grouped).parkListSpacing().scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
        }.shelfSheetSize().disabled(working).interactiveDismissDisabled()
    }

    private func applyFilters() {
        guard !working else { return }
        let saved = draft, term = searchDraft, group = categoryDraft
        working = true
        Task {
            defer { working = false }
            do {
                try await options.updateFilters(saved, search: term, group: group, session: session)
                failed = false; panel = nil
            } catch { failed = true }
        }
    }
    private var categoryPanel: some View {
        ErokoSheet(title: tr("收藏到"), closeTitle: tr("取消"), close: { panel = nil }) {
            if working { ProgressView() }
        } content: {
            List {
                Section {
                    TextField(tr("新建分类"), text: $name)
                    Button {
                        working = true
                        Task {
                            defer { working = false }
                            do { try await session.nameShelfCategory(name); await options.refresh(session); name = ""; failed = false }
                            catch { failed = true }
                        }
                    } label: {
                        Label(tr("新建分类"), systemImage: "folder.badge.plus")
                    }.parkNeutralRow().disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if failed { Text(tr("保存失败，请重试")).foregroundStyle(.red) }
                }
                if !options.categories.isEmpty {
                    Section {
                        ForEach(options.categories, id: \.id) { row in
                            Button { apply(.addCategory(id: row.id)) } label: {
                                Label(row.name, systemImage: "folder")
                            }.parkNeutralRow().parkListRow()
                        }
                    }
                }
            }.parkInsetList().scrollDismissesKeyboard(.interactively)
        }.shelfSheetSize().disabled(working).interactiveDismissDisabled(working)
    }

    private func apply(_ action: FavoriteEdit, to snapshot: [LibraryWork]? = nil) {
        let selected = snapshot ?? targets
        guard !working, !selected.isEmpty else { return }
        working = true
        Task {
            defer { working = false }
            do {
                try await session.editFavorites(selected, action: action)
                failed = false
                panel = nil
                options.finishSelection()
            } catch { failed = true }
        }
    }
}
