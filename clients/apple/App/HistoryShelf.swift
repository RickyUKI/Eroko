import ParkCore
import SwiftUI

@MainActor struct HistoryRowMenu: ViewModifier {
    let enabled: Bool
    let work: LibraryWork
    let session: ProgressSession?
    let offersInteractions: Bool
    let tr: (String) -> String
    let detail: () -> Void
    @State private var removing = false
    @State private var categories = false
    @State private var authors = false
    @State private var interactions = false
    @State private var failed = false
    @State private var busy = false
    @ViewBuilder func body(content: Content) -> some View {
        if enabled, let session {
            content.contextMenu {
                Button(tr("详情"), action: detail)
                if offersInteractions { Button(tr("原站互动")) { interactions = true } }
                Button(tr(work.favorite ? "取消应用内收藏" : "应用内收藏")) {
                    run { try await session.setStoredFavorite(work, enabled: !work.favorite) }
                }
                if work.favorite { Button(tr("设置分类")) { categories = true } }
                Button(tr("屏蔽作品")) { run { try await session.blockHistoryWork(work) } }
                Button(tr("屏蔽作者")) { authors = true }
                Button(tr("移除记录"), role: .destructive) { removing = true }
            }.disabled(busy)
            .alert(tr("移除记录"), isPresented: $removing) {
                Button(tr("取消"), role: .cancel) {}
                Button(tr("移除记录"), role: .destructive) { run { try await session.removeHistory([work]) } }
            } message: { Text(work.title + "\n" + tr("从继续阅读与历史中移除，章节的已读状态会保留。")) }
            .alert(tr("操作失败，请重试"), isPresented: $failed) { Button(tr("确定")) {} }
            .sheet(isPresented: $categories) { DownloadCategorySheet(work: work, session: session, tr: tr, favoriteOnly: true) }
            .sheet(isPresented: $authors) { HistoryAuthors(work: work,session: session,tr: tr) }
            .sheet(isPresented: $interactions) {
                if let library = InstalledSources.library { HistorySiteInteractions(work: work,session: session,library: library,tr: tr) }
            }
        } else { content }
    }
    private func run(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { failed = true }
        }
    }
}

@MainActor private struct HistoryAuthors: View {
    let work: LibraryWork
    let session: ProgressSession
    let tr: (String)->String
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = SitePrompt()
    @State private var authors: [String]?
    @State private var chosen: String?
    @State private var failed = false
    @State private var busy = false
    @State private var revision = 0
    var body: some View {
        ErokoSheet(title: tr("屏蔽作者"), closeTitle: tr("取消"), close: { dismiss() }) {
            Button(tr("确定")) {
                guard let chosen else { return }
                busy = true
                Task {
                    defer { busy = false }
                    do { try await session.blockHistoryWork(work, author: chosen); dismiss() } catch { failed = true }
                }
            }.keyboardShortcut(.defaultAction).disabled(chosen == nil)
        } content: {
            Form {
                Text(work.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                if let authors {
                    if authors.isEmpty { Text(tr("本站未提供作者信息")) }
                    else {
                        Section(tr("作者")) {
                            Picker(tr("作者"), selection: $chosen) {
                                ForEach(authors, id: \.self) { Text($0).tag(Optional($0)) }
                            }.pickerStyle(.inline).labelsHidden()
                        }
                    }
                } else if !failed { ProgressView() }
                if failed { Button(tr("操作失败，请重试")) { revision += 1 } }
            }.formStyle(.grouped).parkListSpacing()
        }.disabled(busy).interactiveDismissDisabled(busy)
        .task(id: revision) {
            failed = false
            do {
                var values = try await session.storedAuthors(work)
                if values.isEmpty, let library = InstalledSources.library,
                   let site = try await session.installedSites(library).first(where: { $0.key == work.source }), site.detail {
                    let item = try await prompt.perform { try await session.siteDetail(library,site:work.source,id:work.workId,confirmation:$0) }
                    values = item.authors ?? []
                }
                try Task.checkCancellation()
                var seen = Set<String>()
                authors = values.map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
                chosen = authors?.first
            } catch { if !Task.isCancelled { failed = true } }
        }.siteConfirmation(prompt,tr:tr)
    }
}

@MainActor struct HistorySiteInteractions: View {
    let work: LibraryWork
    let session: ProgressSession
    let library: SourceLibrary
    let tr: (String)->String
    @Environment(\.dismiss) private var dismiss
    @State private var interactions: [ProgressSession.Interaction]?
    @State private var error: String?
    @State private var busy = false
    @State private var rating = 3.0
    @State private var target: InstalledSite?
    @State private var folders: [ProgressSession.SiteFolder] = []
    @State private var choosing = false
    @State private var folderError = false
    @State private var reload = 0
    @State private var folderPrompt = SitePrompt()
    var body: some View {
        ErokoSheet(title: tr("原站互动"), closeTitle: tr("关闭"), close: { if !busy { dismiss() } }) {
            if busy { ProgressView() }
        } content: {
            Form {
                HStack(spacing: 12) {
                    ParkGlyph(name: "bubble.left.and.bubble.right.fill", tint: ParkTone.iris, size: 42)
                    Text(work.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                }.parkListRow(.large)
                if let interactions {
                    ForEach(interactions) { item in
                        if item.type == "rating" {
                            Stepper(value:$rating,in:0.5...5,step:0.5) { Text(tr("原站评分") + " · " + String(rating)) }
                            Button { update(.rating(stars: rating)) } label: {
                                Label(tr("原站评分"), systemImage: "star.fill")
                            }
                        } else if item.type == "favorite", let target {
                            Button { choosing = true } label: {
                                Label(tr("原站收藏"), systemImage: item.value == .flag(true) ? "heart.fill" : "heart")
                            }
                                .confirmationDialog(tr("选择原站收藏夹"), isPresented: $choosing, titleVisibility: .visible) {
                                    ForEach(folders) { folder in
                                        Button(folder.name) { update(.favoriteIn(folder: folder.id)) }
                                    }
                                    if item.value == .flag(true) && item.canUnset != false {
                                        Button(tr("取消原站收藏"), role: .destructive) { update(.favorite(enabled: false)) }
                                    }
                                    Button(tr("取消"), role: .cancel) {}
                                }
                                .task(id: reload) {
                                    folderError = false
                                    do {
                                        let response = try await folderPrompt.perform {
                                            try await session.siteFavoriteFolders(library, site: target, confirmation: $0)
                                        }
                                        try Task.checkCancellation()
                                        folders = response
                                        folderError = response.isEmpty
                                    } catch { if !Task.isCancelled { folderError = true } }
                                }
                                .disabled(folders.isEmpty && (item.value != .flag(true) || item.canUnset == false))
                            if folderError {
                                Button(tr("操作失败，请重试")) { reload += 1 }
                            } else if folders.isEmpty { ProgressView() }
                        } else {
                            let active = item.value == .flag(true)
                            Toggle(tr(item.type == "like" ? "原站点赞" : "原站收藏"), isOn: Binding(get: { active },set: { on in
                                update(item.type == "like" ? .like(enabled:on) : .favorite(enabled:on))
                            })).disabled(active && item.canUnset == false)
                        }
                    }
                }
                if let error {
                    Text(tr(error))
                    if error != "本站未提供原站互动" { Button(tr("重试")) { reload += 1 } }
                }
            }.formStyle(.grouped).parkListSpacing().scrollContentBackground(.hidden)
        }.disabled(busy).interactiveDismissDisabled(busy)
        .siteConfirmation(folderPrompt, tr: tr)
        .task(id: reload) { await perform(nil) }
        .onReceive(NotificationCenter.default.publisher(for: .parkSiteAccountChanged)) { event in
            if event.object as? String == work.source { dismiss() }
        }
    }
    private func update(_ change: SitePreference) { guard !busy else { return }; Task { await perform(change) } }
    private func perform(_ change: SitePreference?) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            if change == nil {
                let sites = try await session.installedSites(library)
                target = sites.first { $0.key == work.source && $0.favoriteTarget }
            }
            let next = try await session.siteInteractions(library,work:work,change:change)
            try Task.checkCancellation()
            interactions = next
            if case .number(let value) = next.first(where: { $0.type == "rating" })?.value { rating = NSDecimalNumber(decimal:value).doubleValue }
        } catch SourceFailure.Unsupported { self.error = "本站未提供原站互动" }
        catch SourceFailure.LoginRequired {
            folders = []
            interactions = nil
            self.error = "登录后可使用原站收藏"
        }
        catch { if !Task.isCancelled { self.error = "操作失败，请重试" } }
    }
}

@MainActor struct SiteFavoritesEntry: View {
    let session: ProgressSession
    let library: SourceLibrary
    let locale: String
    let incognito: Bool
    let tr: (String) -> String
    @State private var sites: [InstalledSite] = []
    @State private var selected: InstalledSite?
    @State private var login = false
    @State private var revision = 0
    @State private var failed = false
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            if failed {
                Button(tr("站点加载失败，请重试")) { revision += 1 }.parkSecondary().controlSize(.large)
            } else if !loaded {
                ProgressView()
            } else if let selected {
                SiteFavoritesSheet(session: session, library: library, site: selected,
                    locale: locale, incognito: incognito, tr: tr, login: $login,
                    chooseSite: { self.selected = nil })
                    .id(selected.key)
            } else if sites.isEmpty {
                ParkEmptyState(icon: "star", title: tr("没有支持原站收藏的站点"))
            } else {
                List(sites) { site in
                    Button { selected = site } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "star").foregroundStyle(.tint)
                            Text(site.name ?? site.key).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).parkListRow()
                }
                .parkInsetList()
                #if os(macOS)
                .scrollContentBackground(.hidden)
                #endif
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(NotificationCenter.default.publisher(for: .parkHomeSiteVisibilityChanged)) { event in
            // Our own login invalidates site caches before its success callback.
            // Keep this sheet so it can refresh once the browser has closed.
            if !login || event.object as? String != selected?.key { selected = nil }
            revision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .parkSiteOrderChanged)) { _ in
            selected = nil
            revision += 1
        }
        .task(id: revision) {
            do {
                let result = try await session.installedSites(library)
                try Task.checkCancellation()
                sites = result.filter { $0.favorites && $0.detail }
                failed = false
                loaded = true
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

@MainActor private struct SiteFavoritesSheet: View {
    let session: ProgressSession
    let library: SourceLibrary
    let site: InstalledSite
    let locale: String
    let incognito: Bool
    let tr: (String) -> String
    @State private var folders: [ProgressSession.SiteFolder] = []
    @State private var folder: String?
    @State private var items: [SiteWork] = []
    @State private var selected: SiteWork?
    @State private var page = 0
    @State private var cursor: String?
    @State private var next = false
    @State private var revision = 0
    @State private var append = false
    @State private var loading = true
    @State private var error: String?
    @Binding var login: Bool
    let chooseSite: () -> Void
    @State private var reloadAfterLogin = false
    @State private var prompt = SitePrompt()
    @State private var translationPage = TranslationPage()

    var body: some View {
        VStack {
            HStack {
                ParkBack(tr("返回"), action: chooseSite)
                Text(site.name ?? site.key).font(.headline)
                Spacer()
                Button { request() } label: { ParkControlIcon(symbol: "arrow.clockwise") }
                    .parkRoundButton().accessibilityLabel(tr("刷新")).disabled(loading)
            }.parkHeader()
            List {
                Picker(tr("站点收藏"), selection: $folder) {
                    Text(tr("全部收藏")).tag(String?.none)
                    ForEach(folders) { Text($0.name).tag(Optional($0.id)) }
                }.pickerStyle(.menu).disabled(folders.isEmpty)
                ForEach(items) { item in
                    ParkWorkRow(session: session, library: library, site: site, work: item,
                                locale: locale, tr: tr, translationPage: translationPage,
                                onOpen: { selected = item })
                }
                if loading {
                    ProgressView()
                } else if let error {
                    Text(tr(error))
                    if site.canSignIn && error == "登录后可使用原站收藏" {
                        Button(tr("去登录")) { login = true }
                    }
                    Button(tr("重试")) { request(append: append) }
                } else if next {
                    Button(tr("加载更多")) { request(append: true) }
                } else if items.isEmpty { Text(tr("暂无内容")) }
            }.parkInsetList()
        }
        .onChange(of: folder) {
            clearPage()
            request()
        }
        .sheet(item: $selected) { work in
            SiteDetails(session: session, library: library, site: site, workId: work.id, preview: work,
                        locale: locale, incognito: incognito, tr: tr, close: { selected = nil }).parkModalRoot()
        }
        .sheet(isPresented: $login, onDismiss: {
            guard reloadAfterLogin else { return }
            reloadAfterLogin = false
            resetAccount()
        }) {
            SiteSettingsPage(session: session, library: library, site: site, locale: locale,
                             tr: tr, openLogin: true, signedIn: { reloadAfterLogin = true; login = false })
        }
        .onReceive(NotificationCenter.default.publisher(for: .parkSiteAccountChanged)) { event in
            guard event.object as? String == site.key else { return }
            if login { reloadAfterLogin = true } else { resetAccount() }
        }
        .task(id: selected == nil ? revision : nil) {
            guard selected == nil, loading else { return }
            await load()
        }
        .siteConfirmation(prompt, tr: tr)
    }

    private func resetAccount() {
        selected = nil
        folders = []
        clearPage()
        // Changing a selected folder already requests the first page.
        if folder != nil { folder = nil } else { request() }
    }

    private func clearPage() {
        items = []
        page = 0
        next = false
        cursor = nil
    }

    private func request(append: Bool = false) {
        self.append = append
        loading = true
        error = nil
        revision += 1
    }

    private func load() async {
        let epoch = revision
        let number = append ? page + 1 : 1
        let current = folder
        let token = append ? cursor : nil
        defer { if epoch == revision, !Task.isCancelled { loading = false } }
        do {
            if !append {
                let result = try await prompt.perform {
                    try await session.siteFavoriteFolders(library, site: site, confirmation: $0)
                }
                guard epoch == revision, !Task.isCancelled else { return }
                folders = result
                if let current, !result.contains(where: { $0.id == current }) {
                    folder = nil
                    return
                }
            }
            let result = try await prompt.perform {
                try await session.siteFavorites(library, site: site, folder: current,
                                                page: number, cursor: token, confirmation: $0)
            }
            guard epoch == revision, !Task.isCancelled else { return }
            var merged = append ? items : []
            var seen = Set(merged.map(\.id))
            merged.append(contentsOf: result.items.filter { seen.insert($0.id).inserted })
            items = merged
            cursor = result.cursor
            next = result.hasNext
            page = number
        } catch {
            guard epoch == revision, !Task.isCancelled else { return }
            if case SourceFailure.LoginRequired = error { self.error = "登录后可使用原站收藏" }
            else { self.error = siteMessage(error) }
        }
    }
}

enum HistoryVisible {
    static func filter(_ works: [LibraryWork], source: String?, query: String) -> [LibraryWork] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return works.filter { (source == nil || $0.source == source) && (term.isEmpty || $0.title.localizedCaseInsensitiveContains(term)) }
    }
    static func all(_ ids: Set<LibraryWorkID>, selected: Set<LibraryWorkID>) -> Bool {
        !ids.isEmpty && ids.isSubset(of: selected)
    }
    static func toggleAll(_ ids: Set<LibraryWorkID>, selected: Set<LibraryWorkID>) -> Set<LibraryWorkID> {
        all(ids, selected: selected) ? [] : ids
    }
}

private struct HistoryDay: Identifiable {
    let id: Date
    var rows: [LibraryWork]

    func label(_ tr: (String) -> String) -> String {
        if Calendar.current.isDateInToday(id) { return tr("今天") }
        if Calendar.current.isDateInYesterday(id) { return tr("昨天") }
        return id.formatted(date: .abbreviated, time: .omitted)
    }
}

/// History has a wider visibility policy than the continue-reading strip.
/// Keep the last committed snapshot during refresh; never use a position
/// from another visit to resume or delete a newer record.
@MainActor @Observable private final class HistoryIndex {
    struct Snapshot {
        var works: [LibraryWork] = []
        var cards: [LibraryWorkID: WorkCardHistory] = [:]
        var siteNames: [String: String] = [:]
        var domains: [String: String] = [:]
        var availableDomains: Set<String> = []
    }

    private(set) var snapshot = Snapshot()
    private(set) var days: [HistoryDay] = []
    private(set) var grid = false
    private(set) var loading = true
    private(set) var failed = false
    private(set) var sources: [String] = []
    private(set) var filtered: [LibraryWork] = []
    private(set) var ids: Set<LibraryWorkID> = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var layoutGeneration = 0

    func refresh(_ session: ProgressSession) async -> Bool {
        generation &+= 1
        let token = generation
        let layoutToken = layoutGeneration
        defer { if generation == token && !Task.isCancelled { loading = false } }
        do {
            let raw = try await session.libraryWorks()
            try Task.checkCancellation()
            let rows = NextEngine.library(raw).history
            let cards = try await session.workCardHistoryByWork()
            let layout = try await session.historyGrid()
            var domains = [String: String](), names = [String: String]()
            if let library = InstalledSources.library, let sites = try? await session.installedSites(library) {
                for site in sites {
                    domains[site.key] = site.category
                    names[site.key] = site.name
                }
            }
            try Task.checkCancellation()
            guard generation == token else { return false }
            let available = Set(rows.compactMap { domains[$0.source] ?? $0.contentDomain })
            snapshot = Snapshot(works: rows, cards: cards, siteNames: names, domains: domains,
                                availableDomains: available)
            if layoutToken == layoutGeneration { grid = layout }
            failed = false
            return true
        } catch {
            if generation == token && !Task.isCancelled { failed = true }
            return false
        }
    }

    func changeLayout(_ session: ProgressSession) async throws {
        let requested = !grid
        try await session.setHistoryGrid(requested)
        layoutGeneration &+= 1
        grid = requested
    }

    func rebuild(scope: HistoryShelf.Scope, source: String?, query: String) {
        let subset: [LibraryWork]
        switch scope {
        case .all: subset = snapshot.works
        case .domain(let domain):
            subset = snapshot.works.filter { (snapshot.domains[$0.source] ?? $0.contentDomain) == domain }
        }
        sources = Set(subset.map(\.source)).sorted()
        filtered = HistoryVisible.filter(subset, source: source, query: query)
        ids = Set(filtered.map(\.libraryID))
        let calendar = Calendar.current
        var groups: [HistoryDay] = []
        for work in filtered {
            guard let ms = work.historyMs else { continue }
            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
            let day = calendar.startOfDay(for: date)
            if groups.last?.id == day { groups[groups.count - 1].rows.append(work) }
            else { groups.append(HistoryDay(id: day, rows: [work])) }
        }
        days = groups
    }

    func card(_ work: LibraryWork) -> WorkCardHistory? {
        guard let card = snapshot.cards[work.libraryID], card.history.timeMs == work.historyMs else { return nil }
        return card
    }
}

@MainActor struct HistoryShelf: View {
    enum Scope: Hashable, Identifiable {
        case all, domain(String)
        var id: Self { self }
    }

    let session: ProgressSession
    let locale: String
    let incognito: Bool
    let tr: (String) -> String
    let discover: () -> Void
    let resume: (LibraryWork, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sizeCategory) private var size
    @Environment(\.colorScheme) private var scheme
    @State private var history = HistoryIndex()
    @FocusState private var searching: Bool
    @State private var scope: Scope
    @State private var source: String?
    @State private var query = ""
    @State private var busy = false
    @State private var failed = false
    @State private var selecting = false
    @State private var selected = Set<LibraryWorkID>()
    @State private var target: LibraryWork?
    @State private var removal = [LibraryWork]()
    @State private var confirming = false
    @State private var revision = 0

    init(session: ProgressSession, locale: String, incognito: Bool, tr: @escaping (String) -> String,
         scope: Scope = .all, discover: @escaping () -> Void, resume: @escaping (LibraryWork, String) -> Void) {
        self.session = session
        self.locale = locale
        self.incognito = incognito
        self.tr = tr
        self._scope = State(initialValue: scope)
        self.discover = discover
        self.resume = resume
    }

    var body: some View {
        ParkPush(isPresented: target != nil, back: { target = nil }) {
                VStack(spacing: 0) {
                    header
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if !history.snapshot.works.isEmpty { filters }
                            if history.failed || failed {
                                Button { revision += 1 } label: {
                                    Label(tr("操作失败，请重试"), systemImage: "arrow.clockwise")
                                }.parkSecondary().controlSize(.large)
                            }
                            content
                        }
                        .padding(.horizontal, ParkGap.page).padding(.top, 8).padding(.bottom, 24)
                        .frame(maxWidth: 980).frame(maxWidth: .infinity)
                    }.parkScroll()
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if selecting { selectionBar }
                }
                .nextCanvas()
                .libraryShortcuts(tr: tr, find: history.snapshot.works.isEmpty ? nil : { searching = true },
                                  refresh: { revision += 1 })
        } destination: {
            if let work = target {
                StoredSiteDetails(session: session, source: work.source, workId: work.workId, title: work.title,
                                  locale: locale, incognito: incognito, tr: tr, back: { target = nil })
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 560, minHeight: 320, idealHeight: 440)
        #endif
        .disabled(busy)
        .interactiveDismissDisabled(selecting || busy || target != nil)
        .onReceive(NotificationCenter.default.publisher(for: .parkHistoryChanged)) { _ in revision += 1 }
        .task(id: revision) {
            if await history.refresh(session) {
                failed = false
                history.rebuild(scope: scope, source: source, query: query)
                selected.formIntersection(history.ids)
                if history.ids.isEmpty { clearSelection() }
            }
        }
        .alert(tr(selecting ? "删除选中的历史记录？" : "清空历史记录？"), isPresented: $confirming) {
            Button(tr("取消"), role: .cancel) { removal.removeAll() }
            Button(tr("删除"), role: .destructive) { remove() }
        } message: {
            Text(tr("从继续阅读与历史中移除，章节的已读状态会保留。") + "\n" +
                 tr("已选择 {value0} 项").replacingOccurrences(of: "{value0}", with: String(removal.count)))
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ParkBack(tr("返回"), allowsSwipe: !selecting) { if selecting { clearSelection() } else { dismiss() } }
                .keyboardShortcut(.cancelAction)
            Text(tr("浏览历史")).font(.headline).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if selecting {
                Button(tr("取消"), action: clearSelection).parkSecondary().controlSize(.large)
            } else if !history.snapshot.works.isEmpty {
                CollectionLayoutButton(grid: history.grid, tr: tr, change: changeLayout)
                    .accessibilityIdentifier("history-layout")
                Menu {
                    Button { selecting = true } label: { Label(tr("批量选择"), systemImage: "checkmark.circle") }
                        .disabled(history.filtered.isEmpty)
                    Button(role: .destructive) { propose(history.filtered) } label: {
                        Label(tr("清空历史"), systemImage: "trash")
                    }.disabled(history.filtered.isEmpty || !query.isEmpty)
                } label: { ParkControlIcon(symbol: "ellipsis") }
                    .parkRoundButton().accessibilityLabel(tr("更多")).accessibilityIdentifier("history-more")
            }
        }.parkHeader()
    }

    private var scopeTitle: String {
        if case .domain(let category) = scope, let option = appleCategoryOptions.first(where: { $0.id == category }) {
            return tr(option.label)
        }
        return tr("全部分类")
    }

    private var filters: some View {
        VStack(spacing: 6) {
            ParkSearchField(title: tr("搜索历史"), text: $query, clearTitle: tr("清空"), submit: { searching = false })
                .focused($searching)
                .onChange(of: query) { changedFilter() }
            ParkAdaptiveActions(spacing: 8) {
                Menu {
                    Picker(tr("内容范围"), selection: Binding(get: { scope }, set: {
                        scope = $0
                        source = nil
                        changedFilter()
                    })) {
                        Text(tr("全部分类")).tag(Scope.all)
                        ForEach(appleCategoryOptions.filter {
                            scope == .domain($0.id) || history.snapshot.availableDomains.contains($0.id)
                        }) { option in Text(tr(option.label)).tag(Scope.domain(option.id)) }
                    }
                } label: { CollectionFilter(title: scopeTitle, icon: "square.grid.2x2", active: scope != .all) }
                    .accessibilityIdentifier("history-domain")
                Menu {
                    Picker(tr("站点"), selection: Binding(get: { source }, set: {
                        source = $0
                        changedFilter()
                    })) {
                        Text(tr("全部站点")).tag(String?.none)
                        ForEach(history.sources, id: \.self) { key in
                            Text(history.snapshot.siteNames[key] ?? key).tag(Optional(key))
                        }
                    }
                } label: {
                    CollectionFilter(title: source.map { history.snapshot.siteNames[$0] ?? $0 } ?? tr("全部站点"),
                                     icon: "globe", active: source != nil)
                }.accessibilityIdentifier("history-source")
                if source != nil || scope != .all || !query.isEmpty {
                    Button(action: reset) {
                        Label(tr("重置"), systemImage: "arrow.counterclockwise")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }.foregroundStyle(NextTheme.tint(scheme))
                }
            }.buttonStyle(.plain).menuIndicator(.hidden)
        }
    }

    @ViewBuilder private var content: some View {
        if history.loading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 50)
        } else if history.filtered.isEmpty {
            if !history.failed {
                let empty = history.snapshot.works.isEmpty
                ParkEmptyState(icon: "clock.arrow.circlepath", title: tr(empty ? "暂无浏览记录" : "没有匹配的记录"),
                    actionTitle: tr(empty ? "发现" : "重置"),
                    action: { if empty { discover() } else { reset() } })
                    .padding(.top, 36)
            }
        } else {
            ForEach(history.days) { day in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(day.label(tr)).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text(String(day.rows.count)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                if history.grid {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: size >= .extraExtraLarge ? 232 : 151),
                                                spacing: 12, alignment: .top)], spacing: 12) {
                        entries(day.rows)
                    }
                } else {
                    entries(day.rows)
                }
            }
        }
    }

    private func entries(_ rows: [LibraryWork]) -> some View {
        ForEach(rows, id: \.libraryID) { work in
            let saved = history.card(work)
            let chapter = ProgressSession.historyResumeChapter(work, saved?.history)
            HistoryEntry(session: session, work: work, card: saved,
                         site: history.snapshot.siteNames[work.source] ?? work.source,
                         grid: history.grid, marked: selected.contains(work.libraryID), selecting: selecting,
                         tr: tr, chapter: chapter,
                         primary: {
                             if selecting { mark(work) }
                             // Local files and conversations have no site detail route.
                             else if let chapter, work.source == "tavern-session" || work.source == "local" {
                                 resume(work, chapter)
                             } else { target = work }
                         },
                         toggle: { mark(work) }, details: { target = work },
                         open: { if let chapter { resume(work, chapter) } })
        }
    }

    private var selectionBar: some View {
        CollectionSelectionHeader(count: tr("已选择 {value0} 项").replacingOccurrences(of: "{value0}", with: String(selected.count))) {
            Button {
                selected = HistoryVisible.toggleAll(history.ids, selected: selected)
            } label: {
                Text(tr(HistoryVisible.all(history.ids, selected: selected) ? "取消全选" : "全选"))
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.disabled(history.ids.isEmpty)
        } trailing: {
            Button(role: .destructive) {
                propose(history.filtered.filter { selected.contains($0.libraryID) })
            } label: { ParkControlIcon(symbol: "trash").foregroundStyle(.red) }
                .accessibilityLabel(tr("删除")).disabled(selected.isEmpty)
        }.collectionSelectionBar()
    }

    private func clearSelection() {
        selected.removeAll()
        selecting = false
    }

    private func changedFilter() {
        clearSelection()
        history.rebuild(scope: scope, source: source, query: query)
    }

    private func reset() {
        query = ""
        scope = .all
        source = nil
        changedFilter()
    }

    private func mark(_ work: LibraryWork) {
        selecting = true
        if !selected.insert(work.libraryID).inserted { selected.remove(work.libraryID) }
    }

    private func changeLayout() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await history.changeLayout(session); failed = false }
            catch { failed = true }
        }
    }

    private func propose(_ rows: [LibraryWork]) {
        guard !rows.isEmpty else { return }
        removal = rows
        confirming = true
    }

    private func remove() {
        guard !busy, !removal.isEmpty else { return }
        let snapshot = removal
        busy = true
        Task {
            defer { busy = false; removal.removeAll() }
            do { try await session.removeHistory(snapshot); clearSelection() }
            catch { failed = true }
        }
    }
}

@MainActor private struct HistoryEntry: View {
    @Environment(\.dataSavingMode) private var savingMode
    let session: ProgressSession
    let work: LibraryWork
    let card: WorkCardHistory?
    let site: String
    let grid: Bool
    let marked: Bool
    let selecting: Bool
    let tr: (String) -> String
    let chapter: String?
    let primary: () -> Void
    let toggle: () -> Void
    let details: () -> Void
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sizeCategory) private var size

    private var siteName: some View {
        HStack(spacing: 6) {
            ParkSiteAvatar(key: work.source, name: site, brandColor: nil, size: 22)
            Text(work.source == "local" ? tr("本地") : site)
                .font(.caption.weight(.semibold)).lineLimit(size.isAccessibilityCategory ? nil : 2)
        }
    }

    private var stacked: Bool { grid || size.isAccessibilityCategory }
    private var layout: AnyLayout {
        stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
    }

    var body: some View {
        layout {
            Button(action: primary) {
                layout {
                    let aspect = ParkAspect.defaultAspect(mediaType: work.media, category: work.contentDomain)
                    DownloadArtwork(session: session, work: work, allowRemote: savingMode.showsHomeFeeds, aspect: aspect)
                        .frame(width: grid ? nil : aspect > 1 ? 86 : 64)
                    summary
                }.multilineTextAlignment(.leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(marked ? .isSelected : [])
            if !selecting && chapter != nil && work.source != "local" && work.source != "tavern-session" {
                Button(action: open) {
                    HStack(spacing: 6) {
                        Image(systemName: work.media == "video" || work.media == "voice" ? "play.fill" : "arrow.forward")
                        if stacked { Text(tr("继续")).fixedSize(horizontal: false, vertical: true) }
                    }.font(.subheadline.weight(.semibold)).foregroundStyle(NextTheme.tint(scheme))
                        .frame(minWidth: 44, maxWidth: stacked ? .infinity : 44, minHeight: 44)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(Text(tr("继续") + " " + work.title))
            }
        }
        .padding(grid ? 10 : 15).frame(maxWidth: .infinity, alignment: .leading)
        .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
        .overlay {
            if marked {
                RoundedRectangle(cornerRadius: 19).strokeBorder(NextTheme.tint(scheme), lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            Button(action: toggle) { Label(tr("批量选择"), systemImage: "checkmark.circle") }
            if !selecting && work.source != "tavern-session" && work.source != "local" {
                Button(action: details) { Label(tr("详情"), systemImage: "info.circle") }
            }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !selecting, let ms = work.historyMs {
                CollectionMetadata {
                    siteName
                } trailing: {
                    Text(Date(timeIntervalSince1970: Double(ms) / 1000), style: .time)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    siteName
                    Spacer(minLength: 0)
                    if selecting { CollectionMark(selected: marked) }
                }
            }
            Text(work.title).font(grid ? .subheadline.bold() : .headline)
                .lineLimit(size.isAccessibilityCategory ? nil : grid ? 3 : 2).frame(maxWidth: .infinity, alignment: .leading)
            if let title = card?.history.chapterTitle, !title.isEmpty && title != work.title {
                Text(title).font(.footnote).foregroundStyle(.secondary).lineLimit(size.isAccessibilityCategory ? nil : 2)
            }
            if let card, card.fraction > 0 {
                ProgressView(value: Double(card.fraction)).tint(NextTheme.tint(scheme))
                    .accessibilityLabel(Text(tr("阅读进度")))
            }
        }
    }
}
