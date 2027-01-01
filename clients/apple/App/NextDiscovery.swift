import ParkCore
import SwiftUI

extension SiteWork {
    static func sameCard(_ lhs: SiteWork, _ rhs: SiteWork) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.subtitle == rhs.subtitle &&
        lhs.cover == rhs.cover && lhs.coverBlurred == rhs.coverBlurred &&
        lhs.badge == rhs.badge && lhs.badgeColor == rhs.badgeColor &&
        lhs.duration == rhs.duration && lhs.pageCount == rhs.pageCount &&
        lhs.uploaded == rhs.uploaded && lhs.rating == rhs.rating && lhs.views == rhs.views
    }
}

/// One committed page window. A failed request never advances the cursor; a retry
/// therefore asks for the same page. Repeated opaque cursors cannot loop forever.
struct DiscoveryWindow {
    private(set) var works: [SiteWork] = []
    // Compare first pages even after the user has scrolled through later pages.
    private var firstPageCount = 0
    var firstPage: ArraySlice<SiteWork> { works.prefix(firstPageCount) }
    private(set) var hasNext = false
    private(set) var nextPage = 1
    private(set) var cursor: String?
    private(set) var paused = false
    private var consecutiveEmpty = 0
    private var retainingSnapshot = false
    private var identities = Set<String>()
    private var cursors = Set<String>()

    mutating func useSnapshot(_ items: [SiteWork]) {
        self = DiscoveryWindow()
        for item in items where identities.insert(item.id).inserted { works.append(item) }
        firstPageCount = works.count
    }

    mutating func remove(_ id: String) {
        // Keep the identity reserved to avoid resurrecting a blocked work on a later page.
        guard let index = works.firstIndex(where: { $0.id == id }) else { return }
        if index < firstPageCount { firstPageCount -= 1 }
        works.remove(at: index)
    }

    mutating func resume() {
        paused = false
        consecutiveEmpty = 0
    }

    mutating func accept(_ items: [SiteWork], page: SiteWorkPage, replacing: Bool, emptyLimit: Int,
                         preserveEmpty: Bool = false) {
        if replacing {
            if preserveEmpty && items.isEmpty && !works.isEmpty {
                cursors.removeAll()
                nextPage = 1
                consecutiveEmpty = 0
                retainingSnapshot = true
            } else { self = DiscoveryWindow() }
        }
        if retainingSnapshot && !items.isEmpty {
            works.removeAll()
            identities.removeAll()
            retainingSnapshot = false
        }
        let before = works.count
        for item in items where identities.insert(item.id).inserted { works.append(item) }
        consecutiveEmpty = before == works.count ? consecutiveEmpty + 1 : 0
        cursor = page.cursor
        let repeated = page.cursor.map { !cursors.insert($0).inserted } ?? false
        hasNext = page.hasNext && !repeated
        if !hasNext && retainingSnapshot {
            works.removeAll()
            identities.removeAll()
            retainingSnapshot = false
        }
        if nextPage == 1 { firstPageCount = works.count }
        paused = hasNext && consecutiveEmpty >= emptyLimit
        nextPage += 1
    }
}

/// Build the per-domain index only on catalog or sort changes. Tapping a disclosure
/// never runs the plugin catalog, measures endpoints, or filters every installed site.
private struct DiscoveryIndex {
    struct Group: Identifiable {
        let category: AppleCategoryOption
        let sources: [InstalledSite]
        let catalogs: [InstalledSite]
        var id: String { category.id }
    }
    let byID: [String: Group]

    init(ordered sites: [InstalledSite]) {
        let browsable = Dictionary(grouping: sites.filter(\.isBrowsableSite)) { $0.category ?? "" }
        var index: [String: Group] = [:]
        for item in appleCategoryOptions {
            let sources = browsable[item.id] ?? []
            let catalogs = sites.filter { $0.offersReference(in: item.id) }
            if !sources.isEmpty || !catalogs.isEmpty {
                index[item.id] = Group(category: item, sources: sources, catalogs: catalogs)
            }
        }
        byID = index
    }
}

private struct DiscoveryScope: Equatable {
    var dimension = "all"
    var media = "all"
}

/// UI choices are optimistic. The core may hold a read lock while a site is
/// loading; serialize writes but never serialize interaction behind that lock.
@MainActor @Observable private final class DiscoverySelection {
    private(set) var expanded = Set<String>()
    private(set) var scope = DiscoveryScope()
    private(set) var failed = false
    private var savedDomains = Set<String>()
    private var savedScope = DiscoveryScope()
    private var writing = false
    private(set) var revision = 0

    func restore(domains: [String], scope: DiscoveryScope, revision: Int) {
        guard revision == self.revision, !writing else { return }
        savedDomains = Set(domains)
        savedScope = scope
        if expanded != savedDomains { expanded = savedDomains }
        if self.scope != scope { self.scope = scope }
        failed = false
    }

    func toggle(_ domain: String, session: ProgressSession) {
        expanded.formSymmetricDifference([domain])
        flush(session)
    }

    func set(_ key: WritableKeyPath<DiscoveryScope, String>, value: String, session: ProgressSession) {
        guard scope[keyPath: key] != value else { return }
        scope[keyPath: key] = value
        flush(session)
    }

    private func flush(_ session: ProgressSession) {
        revision &+= 1
        failed = false
        guard !writing else { return }
        writing = true
        Task {
            defer { writing = false; revision &+= 1 }
            while true {
                if scope != savedScope {
                    let target = scope
                    do {
                        try await session.setDiscoveryScope(dimension: target.dimension, media: target.media)
                        savedScope = target
                    } catch {
                        if scope == target { scope = savedScope; failed = true }
                    }
                } else if let id = expanded.symmetricDifference(savedDomains).first {
                    let target = expanded.contains(id)
                    do {
                        _ = try await session.setHomeDomain(id, expanded: target)
                        if target { savedDomains.insert(id) } else { savedDomains.remove(id) }
                    } catch {
                        if expanded.contains(id) == target {
                            expanded.formSymmetricDifference([id])
                            failed = true
                        }
                    }
                } else { return }
            }
        }
    }
}

enum DiscoveryLayout: String, CaseIterable {
    case standard, compact
    static let preferenceKey = "eroko.discovery.layout"
    var label: String { self == .compact ? "紧凑" : "标准" }
}

/// Use the actual shelf width (including in split view), never a device model.
/// Portrait and square covers share a grid. Wide video artwork needs more space.
struct DiscoveryShelfMetrics {
    let columns: Int
    let spacing: CGFloat
    let width: CGFloat

    init(available: CGFloat, aspect: CGFloat, compact: Bool, accessibility: Bool) {
        let room = max(1, available)
        let wide = aspect >= 1.15
        spacing = compact ? 8 : 10
        let minimum: CGFloat
        if accessibility {
            minimum = wide ? 244 : 156
        } else if wide {
            minimum = compact ? 148 : 156
        } else {
            minimum = compact ? 92 : 100
        }
        let capacity = max(1, Int((room + spacing) / (minimum + spacing)))
        // Keep three balanced covers on phones, even on the largest Max.
        let phoneLimit = wide ? 2 : (compact ? 4 : 3)
        let target: CGFloat = wide ? (compact ? 200 : 244) : (compact ? 122 : 154)
        let preferred = room < 600 ? phoneLimit : max(phoneLimit, Int((room / target).rounded()))
        columns = min(capacity, preferred)
        width = (room - CGFloat(columns - 1) * spacing) / CGFloat(columns)
    }
}

/// Independent lazy rows keep each preview's identity stable as other categories expand.
private enum DiscoveryRow: Identifiable {
    case heading(DiscoveryIndex.Group)
    case shelf(InstalledSite, DiscoveryIndex.Group?)

    var id: String {
        switch self {
        case .heading(let group): return "group/" + group.id
        case .shelf(let site, _): return "site/" + site.key
        }
    }
}

/// A user refresh waits for the catalog and only the shelves on screen at
/// the time of the gesture. Scrolling can remove work but never adds to it.
struct DiscoveryRefresh {
    enum Result { case changed, unchanged, failed, cancelled }
    let revision: Int
    private var pending: Set<String>
    private var catalogOK: Bool?
    private var changed = false
    private var succeeded = false
    private var failed = false

    init(revision: Int, visible: Set<String>) {
        self.revision = revision
        pending = visible
    }

    mutating func catalog(_ success: Bool) { catalogOK = success }

    mutating func settle(_ site: String, revision: Int, result: Result) {
        guard revision == self.revision, pending.remove(site) != nil else { return }
        switch result {
        case .changed: changed = true; succeeded = true
        case .unchanged: succeeded = true
        case .failed: failed = true
        case .cancelled: break
        }
    }

    var message: String? {
        guard let catalogOK, pending.isEmpty else { return nil }
        if !catalogOK { return "刷新失败，请重试" }
        if failed { return succeeded ? "部分站点未能刷新" : "刷新失败，请重试" }
        if !succeeded { return "站点列表已刷新" }
        return changed ? "发现页已刷新" : "已刷新，暂无变化"
    }
}

/// Directory reads are owned by SwiftUI tasks. A delayed refresh must never undo
/// a more recent sort, visibility change, or user selection.
@MainActor @Observable private final class DiscoveryDirectory {
    let selection = DiscoverySelection()
    private(set) var catalog: DiscoveryIndex?
    private(set) var order: [String] = []
    private(set) var hidden = Set<String>()
    private(set) var reload = 0
    private(set) var previews = 0
    private(set) var refreshing = false
    @ObservationIgnored private var visible = Set<String>()
    @ObservationIgnored private var progress: DiscoveryRefresh?
    @ObservationIgnored private var completion: AsyncStream<String>.Continuation?
    private var loadError: String?
    private var saveError: String?
    var problem: String? { saveError ?? loadError }

    @ObservationIgnored private var sites: [InstalledSite] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var visibilityVersion = 0
    @ObservationIgnored private var saving = false

    func refresh(previews refreshPreviews: Bool = true) {
        cancelRefresh()
        generation &+= 1
        saveError = nil
        if refreshPreviews { previews &+= 1 }
        reload &+= 1
    }

    func userRefresh() async -> String? {
        guard !refreshing, !Task.isCancelled else { return nil }
        refresh()
        let (stream, continuation) = AsyncStream<String>.makeStream()
        progress = DiscoveryRefresh(revision: previews, visible: visible)
        completion = continuation
        refreshing = true
        let revision = previews
        defer { if progress?.revision == revision { cancelRefresh() } }
        for await message in stream { return message }
        return nil
    }

    func cancelRefresh() {
        completion?.finish()
        completion = nil
        progress = nil
        refreshing = false
    }

    func show(_ site: String) { visible.insert(site) }

    func hide(_ site: String) {
        visible.remove(site)
        settle(site, revision: previews, result: .cancelled)
    }

    func settle(_ site: String, revision: Int, result: DiscoveryRefresh.Result) {
        progress?.settle(site, revision: revision, result: result)
        finishIfReady()
    }

    private func finishIfReady() {
        guard let message = progress?.message else { return }
        completion?.yield(message)
        cancelRefresh()
    }

    func reorder(_ displayOrder: SiteDisplayOrder) {
        guard catalog != nil else { return }
        catalog = DiscoveryIndex(ordered: displayOrder.ordered(sites))
    }

    func load(_ session: ProgressSession, library: SourceLibrary, incognito: Bool,
              displayOrder: SiteDisplayOrder) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let request = generation, visibility = visibilityVersion
        defer {
            if request == generation, !Task.isCancelled {
                progress?.catalog(loadError == nil)
                finishIfReady()
            }
        }
        let capturedRevision = selection.revision
        do {
            let settings = try await session.privacySettings()
            try Task.checkCancellation()
            guard request == generation else { return }
            let scope = DiscoveryScope(dimension: settings.homeDimension ?? "all", media: settings.homeMedia ?? "all")
            selection.restore(domains: settings.homeExpandedDomains ?? [], scope: scope, revision: capturedRevision)
            order = settings.domainOrder ?? []
            if visibility == visibilityVersion { hidden = Set(settings.homeHiddenSources ?? []) }
            if sites.isEmpty, !incognito, let cached = await session.cachedSiteDirectory(library) {
                try Task.checkCancellation()
                guard request == generation else { return }
                sites = cached
                catalog = DiscoveryIndex(ordered: displayOrder.ordered(cached))
            }
            let values = try await session.installedSites(library, rememberDirectory: !incognito)
            try Task.checkCancellation()
            guard request == generation else { return }
            if sites != values || catalog == nil {
                sites = values
                catalog = DiscoveryIndex(ordered: displayOrder.ordered(values))
            }
            loadError = nil
        } catch {
            if !Task.isCancelled && request == generation { loadError = "站点加载失败，请重试" }
        }
    }

    func setVisible(_ site: String, visible: Bool, session: ProgressSession) {
        update {
            let values = try await session.setHomeSite(site, visible: visible)
            self.visibilityVersion &+= 1
            self.hidden = Set(values)
        }
    }

    func feature(_ key: String, before anchor: String, session: ProgressSession,
                 library: SourceLibrary, displayOrder: SiteDisplayOrder) {
        guard key != anchor else { return }
        update {
            try await session.moveSite(library, key: key, anchor: anchor, after: false)
            displayOrder.clear()
            NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
        }
    }

    // Complete accepted writes even when a navigation transition hides the list.
    private func update(_ change: @escaping @MainActor () async throws -> Void) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do { try await change(); saveError = nil }
            catch { if !Task.isCancelled { saveError = "保存失败，请重试" } }
        }
    }
}

@MainActor struct HomeSiteGroups<Shortcuts: View>: View {
    @Environment(SiteDisplayOrder.self) private var displayOrder
    @Environment(\.dataSavingMode) private var savingMode
    @Environment(\.sizeCategory) private var textSize
    @Environment(\.colorScheme) private var scheme

    let session: ProgressSession
    let library: SourceLibrary
    let interests: [String]
    let locale: String
    let incognito: Bool
    let revision: Int
    let refreshRequest: Int
    let tr: (String) -> String
    let find: () -> Void
    let search: (String) -> Void
    let references: (String, [InstalledSite]) -> Void
    let open: (InstalledSite, HomeFeedStart?) -> Void
    let preview: (InstalledSite, SiteWork) -> Void
    @ViewBuilder let shortcuts: () -> Shortcuts

    @AppStorage(DiscoveryLayout.preferenceKey) private var layout = DiscoveryLayout.standard
    @AppStorage(DiscoveryOrder.preferenceKey) private var discoveryOrder = DiscoveryOrder.legacyDefault()
    @State private var directory = DiscoveryDirectory()
    @State private var translation = TranslationPage()
    private var selection: DiscoverySelection { directory.selection }
    @State private var optionsSite: InstalledSite?
    @State private var position: String?
    @State private var visibility = 0

    private var rows: [DiscoveryRow] {
        guard let catalog = directory.catalog else { return [] }
        var rows: [DiscoveryRow] = []
        let active = Set(interests)
        let ids = discoveryDomains(order: directory.order, dimension: selection.scope.dimension, media: selection.scope.media)
        for id in ids where active.isEmpty || active.contains(id) {
            guard let group = catalog.byID[id] else { continue }
            let expanded = selection.expanded.contains(id)
            let combined = !expanded && !group.sources.isEmpty && textSize <= .extraLarge
            if !combined { rows.append(.heading(group)) }
            for site in group.sources.prefix(expanded ? group.sources.count : 1) {
                rows.append(.shelf(site, combined ? group : nil))
            }
        }
        return rows
    }

    var body: some View {
        GeometryReader { size in
            let inline = layout == .compact && textSize <= .extraLarge && size.size.width >= 360
            VStack(spacing: 0) {
                LibraryRootHeader(tab: 0, tr: tr, find: find) {
                    if inline { compactTools }
                }
                feed(width: size.size.width, inline: inline)
            }
        }
        .onDisappear { directory.cancelRefresh() }
        .onChange(of: discoveryOrder) { directory.cancelRefresh() }
        .onChange(of: revision) { directory.refresh() }
        .onChange(of: refreshRequest) { Task { await refreshDiscovery() } }
        .onChange(of: displayOrder.revision) { directory.reorder(displayOrder) }
        .onReceive(NotificationCenter.default.publisher(for: .parkSiteOrderChanged)) { _ in
            directory.refresh(previews: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .parkSiteAccountChanged)) { event in
            guard let key = event.object as? String else { return }
            HomePreviewCache.clear(site: key)
            visibility &+= 1
            directory.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .parkHomeSiteVisibilityChanged)) { event in
            if let site = event.object as? String { HomePreviewCache.clear(site: site) }
            else if let keys = event.object as? [String] { keys.forEach { HomePreviewCache.clear(site: $0) } }
            else { HomePreviewCache.clearAll() }
            visibility &+= 1
            directory.refresh()
        }
        .task(id: directory.reload) {
            await directory.load(session, library: library, incognito: incognito, displayOrder: displayOrder)
        }
        .sheet(item: $optionsSite) { site in
            SiteSettingsPage(session: session, library: library, site: site, locale: locale, tr: tr,
                             signedIn: { optionsSite = nil })
        }
    }

    private func feed(width: CGFloat, inline: Bool) -> some View {
        let visible = rows, catalog = directory.catalog, problem = directory.problem
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                shortcuts()
                if !inline {
                    filters.padding(.horizontal, ParkGap.page).padding(.top, 8).padding(.bottom, 2)
                }
                if !incognito && catalog != nil {
                    DiscoverySourceUpdates(session: session, library: library, revision: directory.reload, tr: tr)
                }
                if !savingMode.showsHomeFeeds {
                    Text(tr(savingMode.searchOnlySources ?
                        "主页和域页仅显示站点入口；站点页不自动加载作品，只响应搜索" :
                        "主页和域页仅显示站点入口，进入站点后再加载作品"))
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, ParkGap.page).padding(.bottom, 12)
                }
                if let problem {
                    Button { directory.refresh() } label: {
                        Label(tr(problem), systemImage: "arrow.clockwise").frame(minHeight: 44)
                    }.parkSecondary().padding(.horizontal, ParkGap.page)
                }
                if selection.failed { Text(tr("保存失败，请重试")).font(.footnote).padding(.horizontal, ParkGap.page) }
                if catalog == nil && problem == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                } else if catalog != nil && visible.isEmpty {
                    ParkEmptyState(icon: "rectangle.stack", title: tr("暂无内容"))
                }
                ForEach(visible) { row in
                    switch row {
                    case .heading(let group):
                        categoryHeader(group)
                    case .shelf(let site, let group):
                        shelf(site, width: width, group: group)
                    }
                }
            }.parkTargets().padding(.bottom, 26)
        }.parkPosition($position).parkScroll().refreshable { await refreshDiscovery() }
    }

    private func refreshDiscovery() async {
        guard let message = await directory.userRefresh(), !Task.isCancelled else { return }
        ParkToastCenter.shared.show(tr(message))
    }

    private let dimensions = [("all", "全部"), ("twoD", "二次元"), ("threeD", "三次元")]
    private let mediaTypes = [("all", "全部"), ("image", "图片"), ("video", "视频"), ("voice", "音频"), ("other", "其他")]

    private var translate: some View {
        TranslationControls(page: translation, tr: tr, compact: true).parkRoundButton()
    }

    private var refresh: some View {
        Group {
            if directory.refreshing {
                ProgressView().tint(Color.primary).frame(width: 44, height: 44)
                    .accessibilityLabel(Text(tr("正在刷新…")))
            } else {
                Button { Task { await refreshDiscovery() } } label: {
                    ParkControlIcon(symbol: "arrow.clockwise")
                }.accessibilityLabel(Text(tr("刷新")))
            }
        }.parkRoundButton().accessibilityIdentifier("discovery-refresh")
    }

    private var compactTools: some View {
        let filtered = selection.scope.dimension != "all" || selection.scope.media != "all"
        return ParkGlassGroup {
            HStack(spacing: 6) {
                Menu {
                    scopePicker("内容范围", key: \.dimension, labels: dimensions).pickerStyle(.menu)
                    scopePicker("媒体类型", key: \.media, labels: mediaTypes).pickerStyle(.menu)
                    orderPicker.pickerStyle(.menu)
                    Divider()
                    layoutPicker
                } label: {
                    ParkControlIcon(symbol: filtered ? "line.3.horizontal.decrease.circle.fill" : "slider.horizontal.3")
                }.parkRoundButton().accessibilityLabel(tr("筛选"))
                    .accessibilityIdentifier("discovery-filter")
                translate
                refresh
            }
        }
    }

    private var filters: some View {
        let dimension = scopeMenu(title: "内容范围", key: \.dimension, labels: dimensions)
        let media = scopeMenu(title: "媒体类型", key: \.media, labels: mediaTypes)
        return ParkGlassGroup {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    ParkAdaptiveActions(spacing: 8) { dimension; media }
                    translate
                    refresh
                }
                VStack(spacing: 10) {
                    HStack(spacing: 10) { dimension; translate }
                    HStack(spacing: 10) { media; refresh }
                }
            }
        }
    }

    private func scopePicker(_ title: String, key: WritableKeyPath<DiscoveryScope, String>,
                             labels: [(String, String)]) -> some View {
        Picker(tr(title), selection: Binding(get: { selection.scope[keyPath: key] },
            set: { selection.set(key, value: $0, session: session) })) {
            ForEach(labels, id: \.0) { item in Text(tr(item.1)).tag(item.0) }
        }
    }

    private var orderPicker: some View {
        Picker(tr("排序"), selection: $discoveryOrder) {
            Text(tr("优先最新")).tag(DiscoveryOrder.latest)
                .accessibilityIdentifier("discovery-prefer-latest")
            Text(tr("优先热门")).tag(DiscoveryOrder.popular)
                .accessibilityIdentifier("discovery-prefer-popular")
            Text(tr("站点默认")).tag(DiscoveryOrder.siteDefault)
                .accessibilityIdentifier("discovery-prefer-default")
        }
    }

    private var layoutPicker: some View {
        DiscoveryLayoutPicker(selection: $layout, tr: tr).pickerStyle(.menu)
    }

    private func scopeMenu(title: String, key: WritableKeyPath<DiscoveryScope, String>,
                           labels: [(String, String)]) -> some View {
        let active = selection.scope[keyPath: key]
        let name = active == "all" ? title : (labels.first { $0.0 == active }?.1 ?? title)
        return Menu {
            scopePicker(title, key: key, labels: labels)
            if key == \.dimension {
                Divider()
                orderPicker
                Divider()
                layoutPicker
            }
        } label: {
            HStack(spacing: 5) {
                Text(tr(name)).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down").font(.caption2.bold())
            }.padding(.horizontal, 12).padding(.vertical, 6)
                .foregroundStyle(active == "all" ? Color.primary : NextTheme.tint(scheme))
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
        }.buttonStyle(.plain).menuIndicator(.hidden)
            .parkFilterPill(active: active != "all")
            .accessibilityLabel(tr(title)).accessibilityValue(tr(name))
    }

    private func categoryHeader(_ group: DiscoveryIndex.Group) -> some View {
        VStack(spacing: 5) {
            Divider()
            categoryLine(group)
        }.padding(.horizontal, ParkGap.page).padding(.top, 6).padding(.bottom, 2)
    }

    private func categoryLine(_ group: DiscoveryIndex.Group) -> some View {
        HStack(spacing: 6) {
            categoryLabel(group)
            if !group.sources.isEmpty { domainActions(group) }
        }
    }

    @ViewBuilder private func categoryLabel(_ group: DiscoveryIndex.Group) -> some View {
        let category = group.category
        let heading = HStack(spacing: 6) {
            Image(systemName: category.symbol).font(.headline)
                .foregroundStyle(.primary).accessibilityHidden(true)
            Text(tr(category.label)).font(.headline.bold()).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        if group.sources.count == 1 {
            heading.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home-domain-" + group.id)
        } else if group.sources.isEmpty {
            Button { references(group.id, group.catalogs) } label: {
                HStack {
                    heading
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(tr(category.label) + " · " + tr("搜索作品资料"))
                .accessibilityIdentifier("domain-references:" + group.id)
        } else {
            let expanded = selection.expanded.contains(group.id)
            Button { selection.toggle(group.id, session: session) } label: {
                HStack(spacing: 6) {
                    heading
                    Text(String(group.sources.count)).font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary).fixedSize()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.bold()).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(tr(category.label))
                .accessibilityHint(tr(expanded ? "收起" : "展开"))
                .accessibilityIdentifier("home-domain-" + group.id)
        }
    }

    private func domainActions(_ group: DiscoveryIndex.Group) -> some View {
        Menu {
            Button { search(group.id) } label: { Label(tr("搜索"), systemImage: "magnifyingglass") }
                .accessibilityIdentifier("domain-search:" + group.id)
            if !group.catalogs.isEmpty {
                Button { references(group.id, group.catalogs) } label: {
                    Label(tr("搜索作品资料"), systemImage: "doc.text.magnifyingglass")
                }.accessibilityIdentifier("domain-references:" + group.id)
            }
            if let first = group.sources.first, group.sources.count > 1 {
                Menu(tr("选择展示站点"), systemImage: "rectangle.stack") {
                    ParkMenuChoices(items: group.sources, id: \.key, selected: first.key, choose: { site in
                        directory.feature(site.key, before: first.key, session: session,
                                          library: library, displayOrder: displayOrder)
                    }) { site in
                        Text(verbatim: site.name ?? site.key).accessibilityIdentifier("featured-site:" + site.key)
                    }
                }.accessibilityIdentifier("choose-featured-site:" + group.id)
            }
        } label: { ParkControlIcon(symbol: "ellipsis") }
        .parkRoundButton().accessibilityLabel(tr("更多") + " · " + tr(group.category.label))
        .accessibilityIdentifier("domain-actions-" + group.id)
    }

    private func siteButton(_ site: InstalledSite, hasPreview: Bool, start: HomeFeedStart?, inline: Bool = false) -> some View {
        Button { open(site, start) } label: {
            HStack(spacing: inline ? 5 : 9) {
                ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: inline ? 20 : 27)
                Text(site.name ?? site.key).font(.subheadline.weight(inline ? .medium : .semibold))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                if !inline { Spacer(minLength: 6) }
                if !inline && hasPreview && !textSize.isAccessibilityCategory {
                    Text(tr("查看全部")).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("home-site-" + site.key)
            .parkContextMenu {
                Button { optionsSite = site } label: { Label(tr("站点设置"), systemImage: "gearshape") }
                Toggle(isOn: Binding(get: { !directory.hidden.contains(site.key) }, set: { value in
                    directory.setVisible(site.key, visible: value, session: session)
                })) { Label(tr("显示该站点的作品并自动加载"), systemImage: "photo.on.rectangle") }
            }
    }

    @ViewBuilder private func shelfHeader(_ site: InstalledSite, group: DiscoveryIndex.Group?,
                                          hasPreview: Bool, start: HomeFeedStart?) -> some View {
        if let group {
            VStack(spacing: 4) {
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        categoryLabel(group).fixedSize()
                        Spacer(minLength: 0)
                        siteButton(site, hasPreview: hasPreview, start: start, inline: true).fixedSize()
                        domainActions(group)
                    }
                    VStack(spacing: 0) {
                        categoryLine(group)
                        siteButton(site, hasPreview: hasPreview, start: start)
                    }
                }
            }.padding(.horizontal, ParkGap.page).padding(.top, 6)
        } else {
            siteButton(site, hasPreview: hasPreview, start: start).padding(.horizontal, ParkGap.page)
        }
    }

    private func shelf(_ site: InstalledSite, width: CGFloat, group: DiscoveryIndex.Group?) -> some View {
        let hasPreview = savingMode.showsHomeFeeds && site.entryFeed != nil && !directory.hidden.contains(site.key)
        return VStack(alignment: .leading, spacing: group == nil ? 8 : 4) {
            if hasPreview {
                HomeFeedPreview(session: session, library: library, site: site, locale: locale,
                                incognito: incognito, discoveryOrder: discoveryOrder, tr: tr, translation: translation,
                                directory: directory, visibility: visibility, viewport: width, layout: layout,
                                open: { open(site, nil) }, preview: { preview(site, $0) }) { start in
                    shelfHeader(site, group: group, hasPreview: true, start: start)
                }
            } else {
                shelfHeader(site, group: group, hasPreview: false, start: nil)
            }
        }.padding(.bottom, hasPreview ? 8 : 4)
    }
}

/// Existing installations keep their scripts until the user reviews an update.
/// Do not check remote repositories or load individual scripts on first paint.
@MainActor private struct DiscoverySourceUpdates: View {
    let session: ProgressSession
    let library: SourceLibrary
    let revision: Int
    let tr: (String) -> String
    @State private var keys: [String] = []
    @State private var reviews: [ProgressSession.SiteReview] = []
    @State private var reviewing = false
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !keys.isEmpty {
                Button {
                    busy = true
                    failed = false
                    Task { await prepare() }
                } label: {
                    HStack {
                        Label(tr("内置站点") + " · " + tr("更新") + " (\(keys.count))",
                              systemImage: "arrow.down.circle")
                        Spacer()
                        if busy { ProgressView() }
                        else { Image(systemName: "chevron.right").font(.caption) }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .parkSecondary().disabled(busy)
                .accessibilityIdentifier("discovery-bundled-updates")
                if failed { Text(tr("部分站点更新失败")).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .padding(.horizontal, ParkGap.page)
        .task(id: revision) {
            guard !busy, let available = try? await session.bundledUpdateKeys(library),
                  !Task.isCancelled else { return }
            keys = available
        }
        .alert(tr("内置站点"), isPresented: $reviewing) {
            Button(tr("取消"), role: .cancel) { reviews = [] }
            Button(tr("更新全部")) {
                busy = true
                Task { await install() }
            }.accessibilityIdentifier("discovery-confirm-updates")
        } message: {
            Text(reviews.map { $0.name + " " + $0.version + " · " + $0.domains.joined(separator: ", ") }
                .joined(separator: "\n"))
        }
    }

    private func prepare() async {
        defer { busy = false }
        var available = [ProgressSession.SiteReview]()
        for key in keys {
            do {
                if let review = try await session.bundledSiteUpdate(library, key: key, builtinOnly: true) {
                    available.append(review)
                }
            } catch { failed = true }
        }
        reviews = available
        if !available.isEmpty { reviewing = true }
        else if !failed { keys = [] }
    }

    private func install() async {
        var changed = [String]()
        for review in reviews {
            do {
                try await session.installSite(library, review: review)
                keys.removeAll { $0 == review.id }
                changed.append(review.id)
            } catch { failed = true }
        }
        reviews = []
        busy = false
        if !changed.isEmpty { NotificationCenter.default.post(name: .parkHomeSiteVisibilityChanged, object: changed) }
    }
}

/// Automatic previews leave network and runtime capacity available for explicit
/// navigation. A cancelled row releases its slot only when its request returns.
private actor PreviewReads {
    static let shared = PreviewReads()
    private struct Waiting {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var available = 3
    private var waiting: [Waiting] = []

    private func enter() async throws {
        try Task.checkCancellation()
        if available > 0 { available -= 1; return }
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { next in
                waiting.append(Waiting(id: id, continuation: next))
            }
        }, onCancel: {
            Task { await self.cancel(id) }
        })
    }

    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func leave() {
        if waiting.isEmpty { available += 1 }
        else { waiting.removeFirst().continuation.resume() }
    }

    func partition(_ session: ProgressSession, library: SourceLibrary, site: InstalledSite) async -> String? {
        do { try await enter() } catch { return nil }
        defer { leave() }
        guard !Task.isCancelled else { return nil }
        return try? await session.previewPartition(library, source: site.key)
    }

    func preference(_ session: ProgressSession, library: SourceLibrary, site: InstalledSite,
                    order: DiscoveryOrder) async throws -> DiscoveryFeedSelection? {
        guard order != .siteDefault, let entry = site.entryFeed else { return nil }
        try await enter()
        defer { leave() }
        try Task.checkCancellation()
        return try await session.discoverySelection(library, site: site.key, defaultKey: entry.key, order: order)
    }

    func read(_ session: ProgressSession, library: SourceLibrary, site: InstalledSite,
              page: Int, cursor: String?, selection: DiscoveryFeedSelection?, refresh: Bool) async throws -> SiteWorkPage {
        try await enter()
        defer { leave() }
        try Task.checkCancellation()
        return try await session.sitePage(library, site: site, keyword: "", page: page, cursor: cursor,
                                          feedKey: selection?.key, values: selection?.values, refresh: refresh)
    }
}

/// Only the shelf the user tapped is carried into its destination. No shared
/// result cache or browser credentials. A disk snapshot has no continuation.
struct HomeFeedStart {
    let identity: String
    let incognito: Bool
    let selection: DiscoveryFeedSelection?
    let window: DiscoveryWindow
    let loadedAt: ContinuousClock.Instant?
    let needsConfirmation: Bool

    static func source(_ site: InstalledSite, locale: String, order: DiscoveryOrder) -> String {
        [order.rawValue + "-v3", site.key, site.entryFeed?.previewIdentity ?? "", locale].joined(separator: "|")
    }
}

@MainActor private struct HomeFeedPreview<Header: View>: View {
    let session: ProgressSession
    let library: SourceLibrary
    let site: InstalledSite
    let locale: String
    let incognito: Bool
    let discoveryOrder: DiscoveryOrder
    let tr: (String) -> String
    let translation: TranslationPage
    let directory: DiscoveryDirectory
    let visibility: Int
    let viewport: CGFloat
    let layout: DiscoveryLayout
    let open: () -> Void
    let preview: (SiteWork) -> Void
    @ViewBuilder let header: (HomeFeedStart?) -> Header

    @Environment(\.sizeCategory) private var size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.privacyObscured) private var obscured
    @Environment(\.scenePhase) private var phase
    @State private var prompt = SitePrompt()
    @State private var window = DiscoveryWindow()
    @State private var badges: [String: WorkCardStatus] = [:]
    @State private var badgeRevision = 0
    @State private var activeRead: UUID?
    private var loading: Bool { activeRead != nil }
    @State private var problem: String?
    @State private var more = false
    @State private var challenge: (key: Request, read: ManualRead)?
    @State private var retry: (key: Request, read: ManualRead?)?
    @State private var request = 0
    @State private var delivered: Request?
    @State private var source: String?
    @State private var cachedIdentity: String?
    @State private var continuation = false
    @State private var login = false
    @State private var selection: DiscoveryFeedSelection?
    @State private var loadedAt: ContinuousClock.Instant?

    private struct Request: Hashable {
        let source: String
        let revision: Int
        let visibility: Int
        let request: Int
        let incognito: Bool
    }

    private var key: Request {
        Request(source: HomeFeedStart.source(site, locale: locale, order: discoveryOrder),
                revision: directory.previews, visibility: visibility, request: request, incognito: incognito)
    }

    private var active: Bool { phase == .active && !obscured && !login }

    private struct BadgeRequest: Equatable {
        let ids: [String]
        let revision: Int
    }
    private var badgeRequest: BadgeRequest? {
        guard active, !incognito, !window.works.isEmpty else { return nil }
        return BadgeRequest(ids: window.works.map(\.id), revision: badgeRevision)
    }

    private var pendingRead: ManualRead? {
        guard let challenge, challenge.key == key, challenge.read.canReadAgain() else { return nil }
        return challenge.read
    }
    private var aspect: CGFloat {
        site.mediaType == "voice" ? 1 : ParkAspect.defaultAspect(mediaType: site.mediaType, category: site.category)
    }
    private var metrics: DiscoveryShelfMetrics {
        DiscoveryShelfMetrics(available: viewport - ParkGap.page * 2, aspect: aspect,
                              compact: layout == .compact, accessibility: size.isAccessibilityCategory)
    }
    private var width: CGFloat { metrics.width }

    private var start: HomeFeedStart? {
        guard site.key == "konachan", let cachedIdentity, source == key.source,
              !window.works.isEmpty, (delivered?.incognito ?? false) == incognito
        else { return nil }
        return HomeFeedStart(identity: cachedIdentity, incognito: incognito, selection: selection,
                             window: window, loadedAt: loadedAt, needsConfirmation: pendingRead != nil && !continuation)
    }

    var body: some View {
        header(start)
        VStack(alignment: .leading, spacing: 6) {
            if window.works.isEmpty && (loading || delivered == nil && problem == nil) {
                placeholder
            } else if !window.works.isEmpty || window.hasNext {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: metrics.spacing) {
                        ForEach(window.works) { item in
                            tile(item)
                        }
                        if problem == nil && window.hasNext {
                            ParkAutoLoadFooter(hasNext: true, loading: loading, paused: window.paused,
                                               error: nil, totalLoaded: window.works.count, tr: tr) {
                                guard window.hasNext, !loading, !more else { return }
                                window.resume()
                                more = true
                                request &+= 1
                            }.frame(width: 120, height: width / aspect)
                        }
                    }.scrollTargetLayout()
                }.scrollTargetBehavior(.viewAligned)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ParkGap.page)
            } else if problem == nil {
                Label(tr("暂无内容"), systemImage: "tray")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, ParkGap.page)
            }
            if let problem {
                HStack(spacing: 12) {
                    Text(tr(problem)).font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if site.offersLogin(for: problem) {
                        Button { login = true } label: {
                            Label(tr("去登录"), systemImage: "person.crop.circle")
                        }.parkSecondary()
                    } else {
                        let needsVerification = pendingRead != nil
                        Button {
                            guard !loading, retry == nil else { return }
                            let read = pendingRead
                            more = continuation
                            request &+= 1
                            retry = (key, read)
                        } label: {
                            Label(tr(needsVerification ? "去确认" : "重试"), systemImage: needsVerification ? "safari" : "arrow.clockwise")
                        }.parkSecondary().disabled(loading || retry != nil)
                    }
                }.padding(.horizontal, ParkGap.page)
            }
        }
        .onAppear { directory.show(site.key) }
        .onDisappear { directory.hide(site.key) }
        .onChange(of: visibility) {
            // Reset stale results without destroying an open detail presentation.
            window = DiscoveryWindow()
            more = false
            retry = nil
            challenge = nil
            problem = nil
            source = nil
            cachedIdentity = nil
            loadedAt = nil
            selection = nil
            delivered = nil
        }
        .task(id: active ? key : nil) { [key] in
            guard active else {
                directory.settle(site.key, revision: key.revision, result: .cancelled)
                return
            }
            guard key != delivered else { return }
            await fetch(key)
        }
        .siteConfirmation(prompt, tr: tr)
        .sheet(isPresented: $login) {
            SiteSettingsPage(session: session, library: library, site: site, locale: locale, tr: tr,
                             openLogin: true, signedIn: { login = false })
        }
        .onReceive(NotificationCenter.default.publisher(for: .parkFavoritesChanged)) { _ in badgeRevision &+= 1 }
        .onReceive(NotificationCenter.default.publisher(for: .parkHistoryChanged)) { _ in badgeRevision &+= 1 }
        .task(id: badgeRequest) { [badgeRequest] in
            guard let badgeRequest else { badges = [:]; return }
            // One local lookup per visible shelf, including restored previews.
            let result = try? await session.workCardStatuses(source: site.key, works: badgeRequest.ids, includeHistory: true)
            guard !Task.isCancelled, badgeRequest == self.badgeRequest else { return }
            badges = result ?? [:]
        }
    }

    private var placeholder: some View {
        HStack(spacing: metrics.spacing) {
            ForEach(0..<metrics.columns, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .frame(width: width, height: width / aspect)
                    Capsule().frame(width: width * 0.72, height: 10)
                    Capsule().frame(width: width * 0.46, height: 10)
                }
            }
        }.foregroundStyle(NextTheme.muted(scheme).opacity(0.12))
            .padding(.horizontal, ParkGap.page)
            .accessibilityElement(children: .ignore).accessibilityLabel(tr("加载中…")).allowsHitTesting(false)
    }

    private func tile(_ item: SiteWork) -> some View {
        ParkWorkCard(session: session, library: library, site: site, work: item, aspect: aspect,
                     locale: locale, tr: tr, translationPage: translation,
                     status: incognito ? nil : badges[item.id], isLive: site.category == "live",
                     framed: site.category == "live", fitMetadata: true, onOpen: {
                         if site.detail || item.isListingPost { preview(item) } else { open() }
                     }, onBlocked: { window.remove(item.id) })
            .frame(width: width, alignment: .topLeading)
            .accessibilityIdentifier("home-preview-" + site.key + "-" + item.id)
    }

    private func fetch(_ current: Request) async {
        guard !Task.isCancelled, current == key else { return }
        // A preview may only open a window for an explicit tap on this exact request.
        // Consume that tap before suspension so reappearing rows stay passive.
        let manual = retry?.key == current
        let original = manual ? retry?.read : nil
        retry = nil
        challenge = nil
        let append = more && window.hasNext && delivered?.revision == current.revision &&
                     delivered?.source == current.source && delivered?.incognito == current.incognito
        let first = source != current.source || delivered?.incognito != current.incognito
        let token = UUID()
        let cacheGeneration = HomePreviewCache.generation
        var result = DiscoveryRefresh.Result.cancelled
        activeRead = token
        problem = nil
        if first {
            window = DiscoveryWindow()
            source = current.source
            cachedIdentity = nil
            selection = nil
            loadedAt = nil
            delivered = nil
        }
        defer {
            if activeRead == token {
                activeRead = nil
                if !Task.isCancelled, key == current { more = false }
                if !append { directory.settle(site.key, revision: current.revision, result: result) }
            }
        }
        do {
            // A stored projection is only safe in the originating account, site and block context.
            // It is never used to reconstruct a cursor or supply a private detail payload.
            if !append && site.detail && (!incognito || site.key == "konachan") {
                let partition = await PreviewReads.shared.partition(session, library: library, site: site)
                try Task.checkCancellation()
                guard key == current else { return }
                let identity = partition.map { current.source + "|" + $0 }
                if identity != cachedIdentity { window = DiscoveryWindow() }
                cachedIdentity = identity
                if !incognito, let identity {
                    if first && !manual {
                        let snapshot = await HomePreviewCache.load(site: site.key, identity: identity)
                        try Task.checkCancellation()
                        guard key == current else { return }
                        if let snapshot { window.useSnapshot(snapshot) }
                    }
                } else if !incognito {
                    HomePreviewCache.clear(site: site.key)
                }
            }
            if !append && !manual && !directory.refreshing {
                // Show cached tiles immediately. Delay only the network side of the refresh.
                try await Task.sleep(for: .milliseconds(155))
                guard key == current else { return }
            }
            let number = append ? window.nextPage : 1
            let cursor = append ? window.cursor : nil
            // Pin the same feed and filters for all subsequent pages and verification retries.
            if !append && original == nil {
                let preferred = try await PreviewReads.shared.preference(session, library: library, site: site, order: discoveryOrder)
                try Task.checkCancellation()
                guard key == current else { return }
                selection = preferred
            }
            let plan = selection
            let page: SiteWorkPage
            if manual {
                page = try await prompt.perform { ticket in
                    try Task.checkCancellation()
                    guard key == current else { throw CancellationError() }
                    if let original, ticket == nil { throw SiteReadError.confirmation(original) }
                    return try await session.sitePage(library, site: site, keyword: "", page: number, cursor: cursor,
                                                      feedKey: plan?.key, values: plan?.values, confirmation: ticket,
                                                      refresh: !append && original == nil)
                }
            } else {
                page = try await PreviewReads.shared.read(session, library: library, site: site, page: number, cursor: cursor,
                                                          selection: plan, refresh: !append && directory.refreshing)
            }
            try Task.checkCancellation()
            guard key == current else { return }
            let previous = append ? nil : window.firstPage
            window.accept(page.items, page: page, replacing: !append, emptyLimit: 3)
            if let previous {
                result = previous.elementsEqual(window.firstPage, by: SiteWork.sameCard) ? .unchanged : .changed
                loadedAt = .now
            }
            delivered = current
            if !incognito, site.detail, cacheGeneration == HomePreviewCache.generation, let identity = cachedIdentity {
                if window.works.isEmpty { HomePreviewCache.clear(site: site.key) }
                else if !append || window.works.count - page.items.count < 40 {
                    await HomePreviewCache.save(works: window.works, site: site.key, identity: identity)
                }
            }
        } catch {
            guard !Task.isCancelled, key == current else { return }
            result = .failed
            if case SiteReadError.confirmation(let read) = error, read.canReadAgain() {
                challenge = (current, read)
                // Keep the pending read when this row reappears. A tap or
                // refresh changes the request key and can still retry it.
                delivered = current
            }
            problem = site.accessMessage(siteMessage(error))
            switch error {
            case SourceFailure.LoginRequired, SourceFailure.LoginUnavailable, SourceFailure.AccessDenied,
                 SourceFailure.FirewallBlocked, SourceFailure.SubscriptionRequired,
                 SourceFailure.DirectoryLocked, SourceFailure.UnlockRequired:
                window = DiscoveryWindow()
                cachedIdentity = nil
                delivered = current
                continuation = false
                if !incognito { HomePreviewCache.clear(site: site.key) }
            default:
                // Retain the exact continuation on transient failure for a manual retry.
                continuation = append
            }
        }
    }
}

private struct HomePreviewCacheEntry: Codable {
    let id: String
    let title: String
    let cover: String?
    let coverAspect: Double?
    let coverBlurred: Bool?
    let mediaKind: String?
    let badge: String?
    let badgeColor: String?
    let uploaded: String?
}

private struct HomePreviewCacheRecord<Item> {
    let savedAt: Date
    let identity: String
    let items: [Item]
}

extension HomePreviewCacheRecord: Encodable where Item: Encodable {}
extension HomePreviewCacheRecord: Decodable where Item: Decodable {}

enum HomePreviewCache {
    // An older encoder cannot reintroduce a cleared or replaced shelf.
    @MainActor private static var writes: [String: UUID] = [:]
    @MainActor private(set) static var generation = 0
    private static let prefix = "eroko.home-preview."

    private static func key(_ site: String) -> String {
        prefix + site.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
    }

    // The shelves are stored as encoded Data outside the file cache. Count
    // only that payload, not the preferences file shared with other settings.
    static func storedBytes(in defaults: UserDefaults = .standard) -> UInt64 {
        defaults.dictionaryRepresentation().reduce(into: UInt64(0)) { total, pair in
            if pair.key.hasPrefix(prefix), let snapshot = pair.value as? Data {
                total += UInt64(snapshot.count)
            }
        }
    }

    @MainActor static func clearAll() {
        generation &+= 1
        writes.removeAll()
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @MainActor static func clear(site: String) {
        writes[site] = nil
        UserDefaults.standard.removeObject(forKey: key(site))
    }

    static func load(site: String, identity: String) async -> [SiteWork]? {
        let cacheKey = key(site)
        guard let data = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
        guard data.count <= 512 * 1024,
              let record = try? JSONDecoder().decode(HomePreviewCacheRecord<SiteWork>.self, from: data),
              record.identity == identity,
              record.items.count <= 40, record.items.allSatisfy({ !$0.id.isEmpty }),
              Set(record.items.map(\.id)).count == record.items.count,
              (0...900).contains(Date().timeIntervalSince(record.savedAt)) else {
            // A newer refresh may already be writing this same site's projection.
            await MainActor.run {
                guard !Task.isCancelled, UserDefaults.standard.data(forKey: cacheKey) == data else { return }
                UserDefaults.standard.removeObject(forKey: cacheKey)
            }
            return nil
        }
        // The persisted subset uses SiteWork's wire keys. Decode the entire
        // shelf once instead of round-tripping each item through JSON.
        return record.items
    }

    @MainActor static func save(works: [SiteWork], site: String, identity: String) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        writes[site] = token
        let snapshot = await Encoder.shared.encode(works, identity: identity)
        guard writes[site] == token else { return }
        writes[site] = nil
        guard !Task.isCancelled, let snapshot else { return }
        guard snapshot.count <= 512 * 1024 else { clear(site: site); return }
        UserDefaults.standard.set(snapshot, forKey: key(site))
    }

    private actor Encoder {
        static let shared = Encoder()

        func encode(_ works: [SiteWork], identity: String) -> Data? {
            guard !Task.isCancelled else { return nil }
            let items = works.prefix(40).map {
                HomePreviewCacheEntry(id: $0.id, title: $0.title, cover: $0.cover,
                    coverAspect: $0.coverAspect, coverBlurred: $0.coverBlurred, mediaKind: $0.mediaKind,
                    badge: $0.badge, badgeColor: $0.badgeColor, uploaded: $0.uploaded)
            }
            return try? JSONEncoder().encode(HomePreviewCacheRecord(savedAt: Date(), identity: identity, items: items))
        }
    }
}
